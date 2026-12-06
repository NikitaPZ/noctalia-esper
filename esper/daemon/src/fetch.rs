// fetch.rs - the /fetch route (one whole web_fetch hop: resolve + public gate, pooled client, redirects off, extract by content type, daemon-side chunk selection), the impersonated-curl bot-wall retry, the daemon temp sweep and /store/run. Shared items come from the crate root.
#![allow(unused_imports, dead_code)]
use crate::*;
use std::collections::HashMap;
use std::io::Write;
use std::net::{IpAddr, SocketAddr};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use tokio::io::AsyncReadExt;
use tokio::net::TcpListener;

use axum::body::HttpBody;
use axum::extract::{Request, State};
use axum::http::{header, HeaderMap, HeaderName, HeaderValue, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use axum::body::Bytes;
use base64::Engine;
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

// one body's text is capped by the caller's maxchars param; this bounds the
// PARAM itself, since it decides how much the daemon parses and writes
pub(crate) const FETCH_MAXCHARS_MIN: usize = 1000;
pub(crate) const FETCH_MAXCHARS_MAX: usize = 262144;
// an extraction child (pdftotext) never outlives this
pub(crate) const EXTRACT_TIMEOUT_SECS: u64 = 30;

// ===== stage 5b: selection =====
// Chunk sizing, the batch cap and the delivery cap are POLICY the plugin owns, so
// every number arrives as a request param and these constants are only the sanity
// bands - a malformed request is refused, never silently turned into "no
// selection" (that would put the page back in the delivery callback unassembled).
pub(crate) const SELECT_CHUNK_MIN: usize = 100;
pub(crate) const SELECT_CHUNK_MAX: usize = 8000;
pub(crate) const SELECT_MAXCHUNKS_MIN: usize = 1;
pub(crate) const SELECT_MAXCHUNKS_MAX: usize = 256;
// twin of the plugin's EMBED_INPUT_MAX_CHARS: ONE embeddings input, in chars.
// Every chunk is far below it; the query is the only input that can hit it.
// One accepted-but-not-yet-played chunk. `samples` holds raw s16le PCM only
// (the wav header is stripped by the fetch task), gain NOT yet applied; the
// drain worker applies gain exactly once per byte (gained_bytes cursor) and
// writes in seq order (played_bytes cursor), because the session's rate and
// channel count are fixed by the FIRST chunk in SEQ order while fetches -
// and, for stream=true chunks, the provider's SSE deltas - complete in
// arrival order. `done` means no more bytes will arrive for this chunk.
pub(crate) struct ChunkEntry {
  pub(crate) samples: Option<Vec<u8>>,
  pub(crate) rate: u32,
  pub(crate) channels: u16,
  pub(crate) gain_db: f64,
  pub(crate) played_bytes: usize,
  pub(crate) gained_bytes: usize,
  pub(crate) done: bool,
  pub(crate) failed: Option<String>,
}

// The TTS session: queue, session format, player child and the drain counters.
// The mutex is held only around state transitions, never across a write to the
// player pipe (a full pipe waits on the player, which is exactly when /tts/abort
// has to be able to answer instantly).
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub(crate) enum FetchBucket {
  Html,
  Pdf,
  Text,
  Binary,
}

impl FetchBucket {
  pub(crate) fn name(self) -> &'static str {
    match self {
      FetchBucket::Html => "html",
      FetchBucket::Pdf => "pdf",
      FetchBucket::Text => "text",
      FetchBucket::Binary => "binary",
    }
  }
}

// Content-type -> what the extraction pass does. Mirrors the plugin's
// classifyContentType buckets, but an unknown/absent type is treated as html:
// that is the only bucket where guessing is harmless (the extractor strips tags
// from anything and yields the visible text). Binary is the honest refusal for
// images/audio/video and opaque downloads.
pub(crate) fn fetch_bucket(content_type: &str) -> FetchBucket {
  let lowered = content_type.to_ascii_lowercase();
  let mime = lowered
    .split(';')
    .next()
    .unwrap_or("")
    .trim()
    .to_string();
  if mime.is_empty() {
    return FetchBucket::Html;
  }
  if mime == "application/pdf" {
    return FetchBucket::Pdf;
  }
  if mime.starts_with("image/") || mime.starts_with("video/") || mime.starts_with("audio/") {
    return FetchBucket::Binary;
  }
  if mime == "text/html"
    || mime == "application/xhtml+xml"
    || mime.starts_with("text/xml")
    || mime.ends_with("+xml")
  {
    return FetchBucket::Html;
  }
  if mime == "application/json" || mime.ends_with("+json") || mime.starts_with("text/") {
    return FetchBucket::Text;
  }
  FetchBucket::Html
}

// Addresses are ordered v4-first before they are handed to the connector: a
// machine with no IPv6 egress would otherwise pay the dead-v6 timeout the curl
// tier avoids the same way. Duplicates are dropped so the pin list stays short.
pub(crate) fn order_addrs(mut addrs: Vec<IpAddr>) -> Vec<IpAddr> {
  addrs.sort_by(|a, b| {
    a.is_ipv6()
      .cmp(&b.is_ipv6())
      .then_with(|| a.to_string().cmp(&b.to_string()))
  });
  addrs.dedup();
  addrs
}

// Truncate on a CHAR boundary, reporting whether anything was dropped. The plugin
// caps in characters, so a byte slice here would split a multibyte sequence and
// the readFile on the other side would see a broken tail.
pub(crate) fn truncate_chars(s: &str, max: usize) -> (String, bool) {
  match s.char_indices().nth(max) {
    Some((idx, _)) => (s[..idx].to_string(), true),
    None => (s.to_string(), false),
  }
}

#[derive(Serialize)]
pub(crate) struct FetchEnvelope {
  pub(crate) status: u16,
  pub(crate) location: String,
  pub(crate) content_type: String,
  pub(crate) bucket: &'static str,
  // where the extracted (or, with query=, the SELECTED) text was written; empty
  // when there is no text
  pub(crate) path: String,
  // the page's extracted char count, NOT the delivered length: it is what the
  // plugin's "[selected from a N-char page]" note reports
  pub(crate) chars: usize,
  pub(crate) truncated: bool,
  pub(crate) ms: u128,
  // the selection report (stage 5b). All false/0 when no query= was asked for.
  pub(crate) selected: bool,
  pub(crate) chunks: usize,
  pub(crate) picked: usize,
  pub(crate) capped: bool,
  // machine-readable failure for the plugin to turn into prose, never shown raw
  #[serde(skip_serializing_if = "Option::is_none")]
  pub(crate) error_code: Option<String>,
  #[serde(skip_serializing_if = "Option::is_none")]
  pub(crate) error: Option<String>,
  // set when selection was ASKED FOR and could not run (no key, embed http error,
  // unusable vectors). The text is then the head truncated to the plugin's cap, and
  // the plugin says so instead of implying the excerpts were chosen.
  #[serde(skip_serializing_if = "Option::is_none")]
  pub(crate) select_error: Option<String>,
}

// What selection did, in the daemon's own vocabulary (the plugin phrases it).
#[derive(Default, Clone)]
pub(crate) struct SelectReport {
  pub(crate) selected: bool,
  pub(crate) chunks: usize,
  pub(crate) picked: usize,
  pub(crate) capped: bool,
  // machine code, e.g. "nokey" / "embed" / "veto"; never a message
  pub(crate) error: Option<String>,
}

impl SelectReport {
  // "12/48 capped" for the journal line, "skip:fits" when there was nothing to
  // choose, "failed:nokey" when the batch could not run. The plugin gets the bare
  // code in select_error and phrases it itself.
  pub(crate) fn journal(&self) -> String {
    match self.error.as_deref() {
      Some(code) if self.benign() => format!("skip:{}", code),
      Some(code) => format!("failed:{}", code),
      None if !self.selected => "none".to_string(),
      None => {
        if self.capped {
          format!("{}/{} capped", self.picked, self.chunks)
        } else {
          format!("{}/{}", self.picked, self.chunks)
        }
      }
    }
  }

  // "nothing to do" is not a failure: the page fits the plugin's cap (or has one
  // chunk), so the plugin delivers it as it stands.
  pub(crate) fn benign(&self) -> bool {
    matches!(self.error.as_deref(), Some("fits") | Some("single"))
  }
}

// The selection ask, already validated. Query text and sizes come from the
// plugin; the endpoint URL does too - but the KEY for that endpoint's host is
// looked up in keys.json exactly like every other relay, so a caller can never
// aim a provider key at a host of its choosing.
pub(crate) struct SelectArgs {
  pub(crate) query: String,
  // the plugin's delivery cap (defs.OUTPUT_MAX): the excerpts must fit it
  pub(crate) cap: usize,
  pub(crate) chunk: usize,
  pub(crate) overlap: usize,
  pub(crate) maxchunks: usize,
  pub(crate) embed_url: reqwest::Url,
  pub(crate) embed_host: String,
  pub(crate) embed_model: String,
}

// Chunk on CHAR boundaries. The plugin's Luau chunkText slices BYTES, so a
// multi-byte character could be split there; here a split would be invalid UTF-8,
// so this is char-based on purpose. The join is identical (one "\n" between
// chunks), and the delivered text never contained the boundary fragment anyway.
pub(crate) fn fetch_chunk_text(text: &str, size: usize, overlap: usize) -> Vec<String> {
  let chars: Vec<char> = text.chars().collect();
  let mut out = Vec::new();
  if size == 0 || chars.is_empty() {
    return out;
  }
  // a window that does not advance is an infinite loop on BOTH tiers, so the
  // step can never be 0 (`overlap >= size` is refused at parameter validation)
  let step = size.saturating_sub(overlap).max(1);
  let mut pos = 0;
  while pos < chars.len() {
    let end = (pos + size).min(chars.len());
    out.push(chars[pos..end].iter().collect());
    if pos + size >= chars.len() {
      break;
    }
    pos += step;
  }
  out
}

// Cosine similarity, the same measure rerank.py prints for the frozen curl tier.
// A zero/mismatched vector scores 0 rather than dividing by zero.
pub(crate) fn cosine_similarity(a: &[f32], b: &[f32]) -> f64 {
  if a.len() != b.len() || a.is_empty() {
    return 0.0;
  }
  let mut dot = 0.0f64;
  let mut na = 0.0f64;
  let mut nb = 0.0f64;
  for (x, y) in a.iter().zip(b.iter()) {
    let x = *x as f64;
    let y = *y as f64;
    dot += x * y;
    na += x * x;
    nb += y * y;
  }
  if na == 0.0 || nb == 0.0 {
    return 0.0;
  }
  dot / (na.sqrt() * nb.sqrt())
}

// Greedy top-score pick that fits `cap` CHARS, returned in DOCUMENT order (the
// model reads a page, not a ranking). Returns (joined, picked_count). The
// document-order rule matters: rerank used to reverse it and a summary read as
// disconnected fragments.
pub(crate) fn select_excerpts(chunks: &[String], scores: &[f64], cap: usize) -> (String, usize) {
  let mut order: Vec<usize> = (0..chunks.len()).collect();
  // stable enough: equal scores keep document order
  order.sort_by(|a, b| {
    scores[*b]
      .partial_cmp(&scores[*a])
      .unwrap_or(std::cmp::Ordering::Equal)
  });
  let mut picked: Vec<usize> = Vec::new();
  let mut used = 0usize;
  for idx in order {
    let len = chunks[idx].chars().count();
    if used + len + 1 <= cap {
      picked.push(idx);
      used += len + 1;
    }
  }
  picked.sort_unstable();
  let joined = picked
    .iter()
    .map(|idx| chunks[*idx].clone())
    .collect::<Vec<String>>()
    .join("\n");
  (joined, picked.len())
}

// ===== the embeddings call behind selection =====
// One POST, no retry ladder (a failed batch means the plugin delivers the head and
// says the excerpts were not chosen). Redirects are NOT followed: a 30x from the
// embed endpoint would otherwise re-POST the batch to another host while the key
// is still attached.
pub(crate) fn embed_client() -> &'static reqwest::Client {
  static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
  CLIENT.get_or_init(|| {
    reqwest::Client::builder()
      .connect_timeout(CONNECT_TIMEOUT)
      .timeout(Duration::from_secs(EMBED_TIMEOUT_SECS))
      .redirect(reqwest::redirect::Policy::none())
      .pool_idle_timeout(POOL_IDLE_TIMEOUT)
      .build()
      .unwrap_or_else(|_| reqwest::Client::new())
  })
}

// One embeddings POST shared by /fetch selection (stage 5b) and /embed/batch
// (stage 6b): one vector per input, in input order. Errors are machine codes plus
// a short detail - never the body, never the key. The key is keys.json's entry
// for the ENDPOINT'S OWN host, so a caller can never aim a provider key at a
// host of its choosing.
pub(crate) async fn embed_post(
  state: &AppState,
  url: &reqwest::Url,
  host: &str,
  model: &str,
  texts: &[String],
) -> Result<Vec<Vec<f32>>, (String, String)> {
  let keys = read_keys(&state.dir);
  let Some(spec) = keys.get(host) else {
    // no key for the endpoint host: no request at all (a keyless embeddings POST
    // is a guaranteed 401 and would only cost a round trip)
    return Err(("nokey".to_string(), format!("no key for {}", host)));
  };
  let inputs: Vec<String> = texts
    .iter()
    .map(|text| truncate_chars(text, EMBED_INPUT_MAX_CHARS).0)
    .collect();
  let body = serde_json::json!({ "model": model, "input": inputs }).to_string();
  let builder = embed_client()
    .post(url.clone())
    .header(header::CONTENT_TYPE, "application/json")
    .header(header::ACCEPT, "application/json")
    .body(body);
  let builder = inject_host_key(builder, host, Some(spec));
  let resp = match builder.send().await {
    Ok(resp) => resp,
    Err(e) => {
      return Err((
        "embed".to_string(),
        format!("embeddings transport: {}", e.without_url()),
      ))
    }
  };
  let code = resp.status().as_u16();
  if !(200..300).contains(&code) {
    // the body is drained, not read: an error body can name the account/key and
    // the plugin only needs the status
    drain_body(resp).await;
    return Err(("embed".to_string(), format!("embeddings http {}", code)));
  }
  let (raw, _) = read_capped_response(resp, EMBED_RESPONSE_MAX_BYTES).await;
  let parsed: serde_json::Value = match serde_json::from_str(&raw) {
    Ok(value) => value,
    Err(_) => return Err(("embed".to_string(), "embeddings json".to_string())),
  };
  let Some(items) = parsed.get("data").and_then(|value| value.as_array()) else {
    return Err(("embed".to_string(), "embeddings shape".to_string()));
  };
  if items.len() != texts.len() {
    return Err((
      "embed".to_string(),
      format!("embeddings count {} != {}", items.len(), texts.len()),
    ));
  }
  let mut ordered: Vec<(u64, Vec<f32>)> = Vec::with_capacity(items.len());
  for item in items {
    let index = item.get("index").and_then(|value| value.as_u64()).unwrap_or(0);
    let Some(vector) = item.get("embedding").and_then(|value| value.as_array()) else {
      return Err(("embed".to_string(), "embeddings vector".to_string()));
    };
    let mut values: Vec<f32> = Vec::with_capacity(vector.len());
    for value in vector {
      match value.as_f64() {
        Some(number) => values.push(number as f32),
        None => return Err(("embed".to_string(), "embeddings value".to_string())),
      }
    }
    if values.is_empty() {
      return Err(("embed".to_string(), "embeddings value".to_string()));
    }
    ordered.push((index, values));
  }
  ordered.sort_by_key(|(index, _)| *index);
  Ok(ordered.into_iter().map(|(_, vector)| vector).collect())
}

// texts[0] is the query, the rest are chunks; the answer is one vector per input,
// in input order. Errors are machine codes plus a short detail - never the body,
// never the key.
pub(crate) async fn embed_vectors(
  state: &AppState,
  sel: &SelectArgs,
  texts: &[String],
) -> Result<Vec<Vec<f32>>, (String, String)> {
  embed_post(state, &sel.embed_url, &sel.embed_host, &sel.embed_model, texts).await
}

// Embed, score, pick. Some(joined) with a selected report on success; None with the
// report's error set when nothing could be chosen - the caller then writes the
// extracted head, so the page is not lost, it just arrives truncated.
pub(crate) async fn select_text(
  state: &AppState,
  sel: &SelectArgs,
  text: &str,
) -> (Option<String>, SelectReport) {
  let mut chunks = fetch_chunk_text(text, sel.chunk, sel.overlap);
  let mut report = SelectReport::default();
  if chunks.len() <= 1 {
    // nothing to choose between: the head IS the page
    report.error = Some("single".to_string());
    return (None, report);
  }
  // head-biased cap: bounds the batch (and the response), and the plugin's note
  // tells the model a deep hit may be missing
  if chunks.len() > sel.maxchunks {
    chunks.truncate(sel.maxchunks);
    report.capped = true;
  }
  report.chunks = chunks.len();
  let mut texts: Vec<String> = Vec::with_capacity(chunks.len() + 1);
  texts.push(sel.query.clone());
  texts.extend(chunks.iter().cloned());
  let vectors = match embed_vectors(state, sel, &texts).await {
    Ok(vectors) => vectors,
    Err((code, detail)) => {
      eprintln!("fetch select unavailable ({}): {}", code, detail);
      report.error = Some(code);
      return (None, report);
    }
  };
  let dim = vectors[0].len();
  if vectors.iter().any(|vector| vector.len() != dim) {
    // a mixed-dimension batch cannot be scored; deliver the head honestly
    report.error = Some("veto".to_string());
    return (None, report);
  }
  let scores: Vec<f64> = vectors[1..]
    .iter()
    .map(|vector| cosine_similarity(&vectors[0], vector))
    .collect();
  let (joined, picked) = select_excerpts(&chunks, &scores, sel.cap);
  if picked == 0 {
    report.error = Some("veto".to_string());
    return (None, report);
  }
  report.selected = true;
  report.picked = picked;
  (Some(joined), report)
}

// Parse + validate the selection params. Ok(None) means the caller did not ask for
// selection (the stage-5a shape); Err is a bad request, because silently ignoring
// a malformed ask would leave the plugin believing the excerpts were chosen.
pub(crate) fn select_params(req_url: &axum::http::Uri) -> Result<Option<SelectArgs>, String> {
  let mut query: Option<String> = None;
  let mut cap_raw: Option<String> = None;
  let mut chunk_raw: Option<String> = None;
  let mut overlap_raw: Option<String> = None;
  let mut maxchunks_raw: Option<String> = None;
  let mut embed_url_raw: Option<String> = None;
  let mut embed_model: Option<String> = None;
  for (key, value) in query_pairs(req_url) {
    match key.as_str() {
      "query" => query = Some(value),
      "selcap" => cap_raw = Some(value),
      "chunk" => chunk_raw = Some(value),
      "overlap" => overlap_raw = Some(value),
      "maxchunks" => maxchunks_raw = Some(value),
      "embedurl" => embed_url_raw = Some(value),
      "embedmodel" => embed_model = Some(value),
      _ => {}
    }
  }
  let Some(query) = query else {
    // a selcap without a query is a caller bug: it would promise selection and
    // do nothing
    if cap_raw.is_some()
      || chunk_raw.is_some()
      || overlap_raw.is_some()
      || maxchunks_raw.is_some()
      || embed_url_raw.is_some()
      || embed_model.is_some()
    {
      return Err("selection params without query".to_string());
    }
    return Ok(None);
  };
  if query.trim().is_empty() {
    return Err("query is empty".to_string());
  }
  let parse_num = |raw: Option<String>, name: &str, min: usize, max: usize| -> Result<usize, String> {
    let Some(raw) = raw else {
      return Err(format!("missing {}", name));
    };
    let value = raw
      .parse::<usize>()
      .map_err(|_| format!("invalid {}", name))?;
    if value < min || value > max {
      return Err(format!("{} out of range", name));
    }
    Ok(value)
  };
  let cap = parse_num(cap_raw, "selcap", FETCH_MAXCHARS_MIN, FETCH_MAXCHARS_MAX)?;
  let chunk = parse_num(chunk_raw, "chunk", SELECT_CHUNK_MIN, SELECT_CHUNK_MAX)?;
  let overlap = parse_num(
    overlap_raw,
    "overlap",
    0,
    SELECT_CHUNK_MAX.saturating_sub(1),
  )?;
  // a window that does not advance is an infinite loop, refused here as well as
  // in the plugin's URL builder
  if overlap >= chunk {
    return Err("overlap must be < chunk".to_string());
  }
  let maxchunks = parse_num(
    maxchunks_raw,
    "maxchunks",
    SELECT_MAXCHUNKS_MIN,
    SELECT_MAXCHUNKS_MAX,
  )?;
  let Some(embed_url_raw) = embed_url_raw else {
    return Err("missing embedurl".to_string());
  };
  let embed_url = reqwest::Url::parse(&embed_url_raw).map_err(|_| "invalid embedurl".to_string())?;
  // https only: the batch carries the user's text and the request carries a key
  if embed_url.scheme() != "https" {
    return Err("embedurl is https only".to_string());
  }
  let Some(embed_host) = embed_url.host_str() else {
    return Err("invalid embedurl".to_string());
  };
  let embed_host = embed_host.to_ascii_lowercase();
  let Some(embed_model) = embed_model else {
    return Err("missing embedmodel".to_string());
  };
  if embed_model.trim().is_empty() {
    return Err("embedmodel is empty".to_string());
  }
  Ok(Some(SelectArgs {
    query,
    cap,
    chunk,
    overlap,
    maxchunks,
    embed_url,
    embed_host,
    embed_model,
  }))
}

pub(crate) fn fetch_log_line(
  host: &str,
  status: u16,
  bytes: u64,
  chars: usize,
  bucket: &str,
  ms: u128,
  error: Option<&str>,
  sel: Option<&SelectReport>,
) -> String {
  // selection rides the same line: "sel=12/48 capped" / "sel=failed:nokey" /
  // "sel=none" when the plugin asked and nothing could be chosen. Absent entirely
  // when no query= was sent (the stage-5a shape).
  let sel_part = match sel {
    Some(report) => format!("sel={}, ", report.journal()),
    None => String::new(),
  };
  match error {
    Some(code) => format!(
      "fetch GET {} -> {} ({}bucket={}, ms={}, error={})",
      host, status, sel_part, bucket, ms, code
    ),
    None => format!(
      "fetch GET {} -> {} (bytes={}, chars={}, {}bucket={}, ms={})",
      host, status, bytes, chars, sel_part, bucket, ms
    ),
  }
}

pub(crate) fn fetch_envelope(
  status: u16,
  location: String,
  content_type: String,
  bucket: FetchBucket,
  path: String,
  chars: usize,
  truncated: bool,
  ms: u128,
  code: Option<&str>,
  error: Option<String>,
  sel: SelectReport,
) -> Response {
  let body = FetchEnvelope {
    status,
    location,
    content_type,
    bucket: bucket.name(),
    path,
    chars,
    truncated,
    ms,
    selected: sel.selected,
    chunks: sel.chunks,
    picked: sel.picked,
    capped: sel.capped,
    error_code: code.map(|value| value.to_string()),
    error,
    select_error: sel.error.clone(),
  };
  (StatusCode::OK, Json(body)).into_response()
}

// A failure the plugin turns into its own message. Always HTTP 200 with
// status 0, the same contract hop mode uses: this shell exposes no response
// headers to a callback, so the envelope IS the reply.
pub(crate) fn fetch_failed(host: &str, started: Instant, code: &str, detail: String) -> Response {
  let ms = started.elapsed().as_millis();
  eprintln!(
    "{}",
    fetch_log_line(host, 0, 0, 0, "none", ms, Some(code), None)
  );
  fetch_envelope(
    0,
    String::new(),
    String::new(),
    FetchBucket::Html,
    String::new(),
    0,
    false,
    ms,
    Some(code),
    Some(detail),
    SelectReport::default(),
  )
}

// Resolve, refuse non-public answers, order v4-first, and remember the answer for
// DNS_CACHE_TTL so a redirect chain on one host resolves once.
pub(crate) async fn resolve_host(
  state: &AppState,
  host: &str,
  port: u16,
) -> Result<Vec<IpAddr>, (String, String)> {
  {
    let cache = state.dns.lock().await;
    if let Some((addrs, at)) = cache.entries.get(host) {
      if at.elapsed() < DNS_CACHE_TTL {
        return Ok(addrs.clone());
      }
    }
  }
  let resolved = tokio::net::lookup_host((host, port)).await;
  let addrs: Vec<IpAddr> = match resolved {
    Ok(iter) => iter.map(|addr| addr.ip()).collect(),
    Err(_) => {
      return Err((
        "dns".to_string(),
        format!("could not resolve host ({})", host),
      ))
    }
  };
  if addrs.is_empty() {
    return Err((
      "dns".to_string(),
      format!("could not resolve host ({})", host),
    ));
  }
  let ordered = order_addrs(addrs);
  // ONE non-public answer refuses the whole host: a resolver that returns a
  // public and a private address for the same name is the rebinding shape
  if let Some(bad) = ordered.iter().find(|ip| !ip_is_public(**ip)) {
    return Err((
      "private".to_string(),
      format!("host resolves to a private address ({})", bad),
    ));
  }
  let mut cache = state.dns.lock().await;
  if cache.entries.len() >= DNS_CACHE_MAX {
    cache.entries.retain(|_, (_, at)| at.elapsed() < DNS_CACHE_TTL);
    if cache.entries.len() >= DNS_CACHE_MAX {
      cache.entries.clear();
    }
  }
  cache.entries.insert(host.to_string(), (ordered.clone(), Instant::now()));
  Ok(ordered)
}

// One pooled client per (host, port, resolved address set). This is what the hop
// path could not have: it carried its own pins, so every hop had to build a
// client and pay a fresh TLS handshake even for the same host twice in a row.
pub(crate) async fn hop_client(
  state: &AppState,
  host: &str,
  port: u16,
  addrs: &[IpAddr],
) -> Result<reqwest::Client, String> {
  let pins: Vec<String> = addrs.iter().map(|ip| ip.to_string()).collect();
  let key = format!("{}:{}:{}", host, port, pins.join(","));
  {
    let pool = state.hops.lock().await;
    if let Some((client, at)) = pool.clients.get(&key) {
      if at.elapsed() < HOP_POOL_TTL {
        return Ok(client.clone());
      }
    }
  }
  let sockets: Vec<SocketAddr> = addrs
    .iter()
    .map(|ip| SocketAddr::new(*ip, port))
    .collect();
  let client = reqwest::Client::builder()
    .connect_timeout(CONNECT_TIMEOUT)
    .redirect(reqwest::redirect::Policy::none())
    .pool_idle_timeout(POOL_IDLE_TIMEOUT)
    .resolve_to_addrs(host, &sockets)
    .build()
    .map_err(|e| format!("hop client: {}", e))?;
  let mut pool = state.hops.lock().await;
  if pool.clients.len() >= HOP_POOL_MAX {
    pool.clients.retain(|_, (_, at)| at.elapsed() < HOP_POOL_TTL);
    if pool.clients.len() >= HOP_POOL_MAX {
      pool.clients.clear();
    }
  }
  pool.clients.insert(key, (client.clone(), Instant::now()));
  Ok(client)
}

// Drain a body we are not going to keep, so the connection can be reused.
pub(crate) async fn drain_body(mut resp: reqwest::Response) {
  while let Ok(Some(_)) = resp.chunk().await {}
}

// A dropped future deletes nothing: `let _ = tokio::fs::remove_file(..)` compiles,
// warns nothing, and leaves the file behind - which is exactly how a fetch temp
// file would survive its own request. Every quiet delete goes through here.
pub(crate) async fn remove_quietly(path: &Path) {
  let _ = tokio::fs::remove_file(path).await;
}

// hop-*.tmp* : the same glob the plugin's boot and periodic sweeps use, so the
// daemon and the plugin agree on what a daemon temp file is (both the hop body
// hop-<n>.tmp and the extracted text hop-<n>.tmp.txt match).
pub(crate) fn is_daemon_temp_name(name: &str) -> bool {
  name.starts_with("hop-") && name.contains(".tmp")
}

// One sweep pass over the plugin data dir root: delete daemon temp files older
// than min_age as of `now`. Returns how many were removed. `now` is a parameter
// so the unit test can age files without touching the filesystem clock.
pub(crate) async fn sweep_once(root: &Path, min_age: Duration, now: std::time::SystemTime) -> usize {
  let mut removed = 0usize;
  let Ok(entries) = std::fs::read_dir(root) else {
    return 0;
  };
  let cutoff = now.checked_sub(min_age);
  for entry in entries.flatten() {
    let name = entry.file_name();
    let Some(name) = name.to_str() else { continue };
    if !is_daemon_temp_name(name) {
      continue;
    }
    // the age gate: an in-flight hop is seconds old, an orphan is not
    let Ok(meta) = entry.metadata() else { continue };
    let Ok(modified) = meta.modified() else { continue };
    if let Some(cutoff) = cutoff {
      if modified > cutoff {
        continue;
      }
    }
    remove_quietly(&entry.path()).await;
    removed += 1;
  }
  removed
}

// The periodic self-sweep: first pass shortly after boot, then on the interval.
// Only its own hop-*.tmp* artifacts are touched - never the plugin's data files.
pub(crate) async fn sweep_daemon_temps(state: AppState) {
  tokio::time::sleep(Duration::from_secs(SWEEP_FIRST_DELAY_SECS)).await;
  loop {
    let removed = sweep_once(
      &daemon_root(&state.dir),
      Duration::from_secs(SWEEP_MIN_AGE_SECS),
      std::time::SystemTime::now(),
    )
    .await;
    if removed > 0 {
      eprintln!("sweep removed={} daemon temp file(s)", removed);
      // a self-event on the /events bus, so the plugin can log it too
      state
        .events
        .publish(format!("{{\"type\":\"sweep\",\"removed\":{}}}", removed));
    }
    tokio::time::sleep(Duration::from_secs(SWEEP_INTERVAL_SECS)).await;
  }
}

// Read an extractor's output, bounded in BYTES (the char cap is applied after):
// a 500-page PDF would otherwise make the daemon hold the whole book.
pub(crate) async fn read_text_capped(path: &Path, byte_cap: usize) -> Result<String, String> {
  use tokio::io::AsyncReadExt;
  let file = tokio::fs::File::open(path)
    .await
    .map_err(|e| format!("text read: {}", e))?;
  let mut buf: Vec<u8> = Vec::with_capacity(8 * 1024);
  let _ = file
    .take(byte_cap as u64)
    .read_to_end(&mut buf)
    .await
    .map_err(|e| format!("text read: {}", e))?;
  Ok(String::from_utf8_lossy(&buf).into_owned())
}

// Run one extraction child under a hard timeout. kill_on_drop is the timeout: a
// dropped Child is killed, so a wedged extractor cannot outlive the request.
pub(crate) async fn run_extractor(program: &str, args: &[String]) -> Result<(), String> {
  let mut child = tokio::process::Command::new(program)
    .args(args)
    .kill_on_drop(true)
    .spawn()
    .map_err(|e| format!("{} spawn: {}", program, e))?;
  match tokio::time::timeout(Duration::from_secs(EXTRACT_TIMEOUT_SECS), child.wait()).await {
    Ok(Ok(status)) if status.success() => Ok(()),
    Ok(Ok(status)) => Err(format!("{} exited {}", program, status)),
    Ok(Err(e)) => Err(format!("{} wait: {}", program, e)),
    Err(_) => Err(format!("{} timed out", program)),
  }
}

// Body -> text for one bucket. Ok(text, truncated_by_the_char_cap) or
// Err(machine code, detail) for the plugin to phrase.
pub(crate) async fn extract_fetch_text(
  body: &Path,
  bucket: FetchBucket,
  maxchars: usize,
) -> Result<(String, bool), (String, String)> {
  let byte_cap = maxchars.saturating_mul(4).min(FETCH_MAXCHARS_MAX * 4);
  match bucket {
    FetchBucket::Binary => Err((
      "binary".to_string(),
      "not readable as text".to_string(),
    )),
    FetchBucket::Text => match tokio::fs::read(body).await {
      Ok(raw) => {
        let text = String::from_utf8_lossy(&raw).into_owned();
        Ok(truncate_chars(&text, maxchars))
      }
      Err(_) => Err(("read".to_string(), "body unreadable".to_string())),
    },
    FetchBucket::Pdf => {
      // pdftotext stays an OPTIONAL system tool, exactly as on the curl tier:
      // without it the plugin says so instead of failing opaquely
      if !command_on_path("pdftotext") {
        return Err((
          "nopdftotext".to_string(),
          "pdftotext is not installed".to_string(),
        ));
      }
      let out = PathBuf::from(format!("{}.txt", body.to_string_lossy()));
      let args = vec![
        body.to_string_lossy().into_owned(),
        out.to_string_lossy().into_owned(),
      ];
      if let Err(detail) = run_extractor("pdftotext", &args).await {
        remove_quietly(&out).await;
        return Err(("parse".to_string(), detail));
      }
      let text = match read_text_capped(&out, byte_cap).await {
        Ok(text) => text,
        Err(_) => {
          remove_quietly(&out).await;
          return Err(("parse".to_string(), "extractor produced nothing".to_string()));
        }
      };
      remove_quietly(&out).await;
      Ok(truncate_chars(&text, maxchars))
    }
    FetchBucket::Html => {
      // In-process Rust extractor (src/html2text.rs), same observable semantics
      // as the plugin's old html2text.py child - no python on the relay path.
      // The source is capped at SOURCE_CHAR_CAP chars like the script's
      // read(400000); 4 bytes/char bounds the read.
      let mut raw: Vec<u8> = Vec::new();
      {
        let f = tokio::fs::File::open(body)
          .await
          .map_err(|_| ("read".to_string(), "body unreadable".to_string()))?;
        let _ = f
          .take((html2text::SOURCE_CHAR_CAP as u64).saturating_mul(4))
          .read_to_end(&mut raw)
          .await
          .map_err(|_| ("read".to_string(), "body unreadable".to_string()))?;
      }
      let lossy = String::from_utf8_lossy(&raw);
      let src: String = lossy.chars().take(html2text::SOURCE_CHAR_CAP).collect();
      let text = html2text::extract(&src);
      Ok(truncate_chars(&text, maxchars))
    }
  }
}

// PROTOCOL 13: every remaining spawned-python utility in the plugin rides the
// daemon now. Each wrapper is auth + method + capped body read, then fs::*.
macro_rules! fs_route {
  ($name:ident, $handler:ident, $cap:expr) => {
    pub(crate) async fn $name(State(state): State<AppState>, req: Request) -> Response {
      let headers = req.headers().clone();
      if !authorized(&state.token, &headers) {
        return StatusCode::UNAUTHORIZED.into_response();
      }
      if req.method() != Method::POST {
        return bad_request("POST only");
      }
      let raw = match read_capped_body(req.into_body(), $cap).await {
        Some(raw) => raw,
        None => return bad_request("body unreadable"),
      };
      fs::$handler(&state, &raw).await
    }
  };
}

fs_route!(fs_cap, cap, 65536);
fs_route!(fs_extract_deep, extract_deep, 65536);
fs_route!(fs_search_history, search_history, 65536);
fs_route!(fs_scan_symlinks, scan_symlinks, 65536);
fs_route!(fs_prune, prune, 65536);
fs_route!(chat_compose, compose, 8 * 1024 * 1024);
fs_route!(clipboard_paste, paste, 65536);
fs_route!(portal_pick, pick, 65536);
fs_route!(portal_pick_result, pick_result, 65536);
fs_route!(voice_clone_body, clone_body, 65536);

// PROTOCOL 18: the plugin's remaining fixed-argv utility spawns, daemon-side
// (stat/ls/head/mkdir/mv/cp/rm/sweep/resolve/xdg-open, clipboard probes)
fs_route!(fs_stat, stat_paths, 65536);
fs_route!(fs_list, list_dir, 65536);
fs_route!(fs_read, read_capped, 65536);
fs_route!(fs_mkdir, mkdir_p, 65536);
fs_route!(fs_mv, mv_path, 65536);
fs_route!(fs_cp, cp_path, 65536);
fs_route!(fs_rm, rm_paths, 65536);
fs_route!(fs_sweep, sweep, 65536);
fs_route!(fs_resolve, resolve_path, 65536);
fs_route!(fs_xdg_open, xdg_open, 65536);
fs_route!(clip_types_route, clip_types, 4096);
fs_route!(clip_size_route, clip_size, 65536);
// PROTOCOL 19: apply search/replace batches to a file here - the string churn
// stays on the data plane; the plugin keeps the path policy and approval.
fs_route!(fs_edit, edit, 2 * 1024 * 1024);

// POST /store/run: the plugin's sqlite store (memory.db, search.db) daemon-side
// (PROTOCOL 12, replaces the python3 bridge). The request body is small JSON;
// write payloads ride as a bare file NAME that the daemon reads from the data
// dir root, so bulk data never crosses the loopback socket.
pub(crate) async fn store_run(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::POST {
    return bad_request("store is POST only");
  }
  let raw = match read_capped_body(req.into_body(), 65536).await {
    Some(raw) => raw,
    None => return bad_request("store body unreadable"),
  };
store::handle(&state, &raw).await
}

// GET /fetch?url=<https url>&maxchars=<n>. https only: unlike /egress there is no
// loopback tier, so this route can never be pointed at the daemon's own host.
pub(crate) async fn fetch(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::GET {
    return bad_request("fetch is GET only");
  }
  let mut target_raw: Option<String> = None;
  let mut maxchars_raw: Option<String> = None;
  // PROTOCOL 11: impersonate=1 fetches through a curl-impersonate wrapper
  // binary (full browser TLS/HTTP2 fingerprint) instead of reqwest - the
  // bot-wall retry tier that used to live only in the plugin's curl fallback.
  // The same pins, the same no-follow, the same extraction tail. An older
  // daemon ignores the unknown key, so the plugin may send it unconditionally.
  let mut impersonate = false;
  for (key, value) in query_pairs(req.uri()) {
    match key.as_str() {
      "url" => target_raw = Some(value),
      "maxchars" => maxchars_raw = Some(value),
      "impersonate" => impersonate = value == "1" || value == "true",
      _ => {}
    }
  }
  let Some(target_raw) = target_raw else {
    return bad_request("missing url");
  };
  let target = match reqwest::Url::parse(&target_raw) {
    Ok(url) => url,
    Err(_) => return bad_request("invalid url"),
  };
  if target.scheme() != "https" {
    return bad_request("fetch is https only");
  }
  if !target_is_allowed(&target) {
    return bad_request("url must be https, or http to 127.0.0.1/localhost");
  }
  let maxchars = maxchars_raw
    .and_then(|value| value.parse::<usize>().ok())
    .unwrap_or(FETCH_MAXCHARS_MAX)
    .clamp(FETCH_MAXCHARS_MIN, FETCH_MAXCHARS_MAX);
  // stage 5b: the selection ask, already validated (a malformed one is a 400, not
  // a silent "no selection")
  let select = match select_params(req.uri()) {
    Ok(select) => select,
    Err(msg) => return bad_request(&msg),
  };
  fetch_hop(&state, target, maxchars, &headers, select.as_ref(), impersonate).await
}

// PROTOCOL 11 impersonated arm: first curl-impersonate wrapper on PATH (same
// candidate order as the plugin's frozen curl tier), spawned with the SAME
// --resolve pins and redirects off - the wrapper only changes the TLS/HTTP2
// fingerprint and the header set. Body to `body_path`, headers to a temp file,
// status via -w. Returns (status, location, content_type, bytes, truncated).
pub(crate) async fn impersonated_hop(
  host: &str,
  port: u16,
  addrs: &[std::net::IpAddr],
  target: &reqwest::Url,
  headers: &HeaderMap,
  body_path: &Path,
) -> Result<(u16, String, String, u64, bool), (String, String)> {
  const CANDIDATES: [&str; 5] = [
    "curl_chrome150",
    "curl_chrome146",
    "curl_chrome142",
    "curl_chrome136",
    "curl_chrome131",
  ];
  let mut bin: Option<PathBuf> = None;
  if let Ok(paths) = std::env::var("PATH") {
    for dir in paths.split(':') {
      for name in CANDIDATES {
        let p = Path::new(dir).join(name);
        if p.is_file() {
          #[cfg(unix)]
          {
            use std::os::unix::fs::PermissionsExt;
            if let Ok(md) = std::fs::metadata(&p) {
              if md.permissions().mode() & 0o111 != 0 {
                bin = Some(p);
                break;
              }
            }
          }
          #[cfg(not(unix))]
          {
            bin = Some(p);
            break;
          }
        }
      }
      if bin.is_some() {
        break;
      }
    }
  }
  let bin = match bin {
    Some(b) => b,
    None => {
      return Err((
        "noimpersonate".to_string(),
        "no curl-impersonate wrapper binary on PATH".to_string(),
      ))
    }
  };
  let hdr_path = body_path.with_extension("hdr.tmp");
  let pins = addrs
    .iter()
    .map(|a| a.to_string())
    .collect::<Vec<_>>()
    .join(",");
  let mut cmd = tokio::process::Command::new(&bin);
  cmd.arg("--resolve")
    .arg(format!("{}:{}:{}", host, port, pins))
    .arg("-sS")
    .arg("--connect-timeout")
    .arg("10")
    .arg("--max-time")
    .arg("25")
    // no -L: redirects stay off, the 30x Location is surfaced via -D and the
    // plugin re-validates the next target before anything connects
    .arg("-D")
    .arg(&hdr_path)
    .arg("-o")
    .arg(body_path)
    .arg("-w")
    .arg("%{http_code}")
    .arg(target.as_str());
  // forwarded page-fetch headers; User-Agent is deliberately NOT forwarded -
  // the wrapper sets the full browser header set itself
  for name in [
    header::ACCEPT,
    header::ACCEPT_LANGUAGE,
    header::REFERER,
    header::CONTENT_TYPE,
    HeaderName::from_static("x-respond-with"),
  ] {
    if let Some(value) = headers.get(&name) {
      if let Ok(v) = value.to_str() {
        cmd.arg("-H").arg(format!("{}: {}", name.as_str(), v));
      }
    }
  }
  let out = cmd.output().await.map_err(|e| {
    (
      "transport".to_string(),
      format!("impersonated spawn failed: {}", e),
    )
  })?;
  let stdout = String::from_utf8_lossy(&out.stdout);
  let status: u16 = stdout.trim().parse().unwrap_or(0);
  let hdr_text = tokio::fs::read_to_string(&hdr_path).await.unwrap_or_default();
  remove_quietly(&hdr_path).await;
  if status == 0 {
    let err_head: String = String::from_utf8_lossy(&out.stderr).chars().take(200).collect();
    return Err((
      "transport".to_string(),
      format!("impersonated curl failed: {}", err_head),
    ));
  }
  let mut location = String::new();
  let mut content_type = String::new();
  for line in hdr_text.lines() {
    let lower = line.to_ascii_lowercase();
    if location.is_empty() && lower.starts_with("location:") {
      location = line[9..].trim().to_string();
    } else if content_type.is_empty() && lower.starts_with("content-type:") {
      content_type = line[13..].trim().to_string();
    }
  }
  // a relative Location is resolved against the request URL by the CALLER (the
  // plugin), same as the reqwest arm
  let resolved_location = if location.is_empty() {
    location
  } else {
    target.join(&location).map(|u| u.to_string()).unwrap_or(location)
  };
  // cap the body exactly like write_hop_body does
  let mut bytes = 0u64;
  let mut truncated = false;
  if let Ok(md) = tokio::fs::metadata(body_path).await {
    bytes = md.len();
    if bytes > HOP_BODY_MAX_BYTES as u64 {
      let data = tokio::fs::read(body_path).await.unwrap_or_default();
      let cap = HOP_BODY_MAX_BYTES;
      tokio::fs::write(body_path, &data[..cap.min(data.len())]).await.ok();
      bytes = cap as u64;
      truncated = true;
    }
  }
  Ok((status, resolved_location, content_type, bytes, truncated))
}

pub(crate) async fn fetch_hop(
  state: &AppState,
  target: reqwest::Url,
  maxchars: usize,
  headers: &HeaderMap,
  select: Option<&SelectArgs>,
  impersonate: bool,
) -> Response {
  let host = target.host_str().unwrap_or("").to_ascii_lowercase();
  let started = Instant::now();
  if host.is_empty() {
    return fetch_failed(&host, started, "refused", "url has no host".to_string());
  }
  let port = target.port_or_known_default().unwrap_or(443);
  let addrs = match resolve_host(state, &host, port).await {
    Ok(addrs) => addrs,
    Err((code, detail)) => return fetch_failed(&host, started, &code, detail),
  };
  let body_path = hop_body_path(&state.dir);
  // PROTOCOL 11: the impersonated arm spawns a curl-impersonate wrapper with the
  // same pins; the reqwest arm is the pooled-client path. Both produce the same
  // (status, location, content_type, bytes, truncated) tuple and share the
  // extraction/selection/envelope tail below - one extractor, both arms.
  let (status, location, content_type, bytes, truncated_body): (u16, String, String, u64, bool);
  if impersonate {
    match impersonated_hop(&host, port, &addrs, &target, headers, &body_path).await {
      Ok(t) => {
        let (s, l, c, b, tr) = t;
        status = s;
        location = l;
        content_type = c;
        bytes = b;
        truncated_body = tr;
      }
      Err((code, detail)) => return fetch_failed(&host, started, &code, detail),
    }
  } else {
    let client = match hop_client(state, &host, port, &addrs).await {
      Ok(client) => client,
      Err(detail) => return fetch_failed(&host, started, "transport", detail),
    };

    // The forwarded set is the same page-fetch allowlist hop mode uses: no key
    // lookup on this path, ever - a hop fetches an arbitrary page, so a provider
    // key injected for that host would be handed to whatever comes back.
    let request_url = target.clone();
    let mut builder = client.get(target);
    for name in [
      header::ACCEPT,
      header::ACCEPT_LANGUAGE,
      header::REFERER,
      header::USER_AGENT,
      header::CONTENT_TYPE,
      HeaderName::from_static("x-respond-with"),
    ] {
      if let Some(value) = headers.get(&name) {
        builder = builder.header(name, value);
      }
    }

    let resp = match builder.send().await {
      Ok(resp) => resp,
      Err(e) => {
        // without_url(): the Display form carries the target URL and its query
        return fetch_failed(
          &host,
          started,
          "transport",
          format!("{}", e.without_url()),
        );
      }
    };
    status = resp.status().as_u16();
    // a relative Location ("/login") is resolved here, NOT followed: the plugin
    // re-validates whatever it receives before connecting anywhere
    location = match header_text(resp.headers(), header::LOCATION) {
      raw if raw.is_empty() => raw,
      raw => request_url
        .join(&raw)
        .map(|url| url.to_string())
        .unwrap_or(raw),
    };
    content_type = header_text(resp.headers(), header::CONTENT_TYPE);
    if (200..300).contains(&status) {
      match write_hop_body(resp, &body_path).await {
        Ok(measured) => {
          bytes = measured.0;
          truncated_body = measured.1;
        }
        Err(e) => {
          remove_quietly(&body_path).await;
          return fetch_failed(&host, started, "write", format!("body write: {}", e));
        }
      }
    } else {
      // no text to produce: drain instead of writing a body nobody reads, so a
      // blocked hop leaves zero temp files behind
      drain_body(resp).await;
      bytes = 0;
      truncated_body = false;
    }
  }
  let bucket = fetch_bucket(&content_type);

  if !(200..300).contains(&status) {
    // the impersonated arm may have written a body for a non-2xx: delete it, a
    // blocked hop leaves zero temp files behind
    remove_quietly(&body_path).await;
    let ms = started.elapsed().as_millis();
    eprintln!(
      "{}",
      fetch_log_line(&host, status, 0, 0, bucket.name(), ms, None, None)
    );
    return fetch_envelope(
      status,
      location,
      content_type,
      bucket,
      String::new(),
      0,
      false,
      ms,
      None,
      None,
      SelectReport::default(),
    );
  }
  let extracted = extract_fetch_text(&body_path, bucket, maxchars).await;
  remove_quietly(&body_path).await;
  let (text, capped) = match extracted {
    Ok(pair) => pair,
    Err((code, detail)) => {
      let ms = started.elapsed().as_millis();
      eprintln!(
        "{}",
        fetch_log_line(&host, status, bytes, 0, bucket.name(), ms, Some(&code), None)
      );
      return fetch_envelope(
        status,
        location,
        content_type,
        bucket,
        String::new(),
        0,
        truncated_body,
        ms,
        Some(&code),
        Some(detail),
        SelectReport::default(),
      );
    }
  };
  let chars = text.chars().count();
  // ===== stage 5b: selection =====
  // The plugin asked for excerpts (query=) AND the page is too big to deliver as
  // it stands: embedding, scoring and picking all happen here, so the delivery
  // callback on the other side only scrubs, wraps and logs. A selection that
  // cannot run is not a lost page - the head is delivered truncated and the
  // report says why.
  let mut out_text = text.clone();
  let mut sel = SelectReport::default();
  if let Some(select) = select {
    if chars > select.cap {
      match select_text(state, select, &text).await {
        (Some(joined), report) => {
          sel = report;
          out_text = joined;
        }
        (None, report) => {
          sel = report;
          out_text = truncate_chars(&text, select.cap).0;
        }
      }
    } else {
      // the page already fits the plugin's cap: no batch to pay for. The plugin
      // reads select_error=none-plus-not-selected as "deliver as it stands".
      sel.error = Some("fits".to_string());
    }
  }
  // the text keeps the hop-*.tmp suffix: that is the glob the plugin's boot and
  // periodic sweeps use, so a text file abandoned by a killed callback is swept
  let text_path = PathBuf::from(format!("{}.txt", body_path.to_string_lossy()));
  if let Err(e) = tokio::fs::write(&text_path, out_text.as_bytes()).await {
    return fetch_failed(&host, started, "write", format!("text write: {}", e));
  }
  let ms = started.elapsed().as_millis();
  eprintln!(
    "{}",
    fetch_log_line(
      &host,
      status,
      bytes,
      chars,
      bucket.name(),
      ms,
      None,
      Some(&sel)
    )
  );
  fetch_envelope(
    status,
    location,
    content_type,
    bucket,
    text_path.to_string_lossy().into_owned(),
    chars,
    truncated_body || capped,
    ms,
    None,
    None,
    sel,
  )
}

// ===== The shared relay request build =====
// /egress and the /tts/chunk fetch both forward a validated provider request, so
// they share these three pieces: the method branch, the forwarded-header
// allowlist and the keys.json host-key injection. Keeping ONE copy is what makes
// "the TTS path authenticates exactly like the relay path" true by construction.

// GET / DELETE / POST-as-default. A DELETE upstream carries no body, and
// collapsing it into a POST would silently hit the wrong Mistral route.
