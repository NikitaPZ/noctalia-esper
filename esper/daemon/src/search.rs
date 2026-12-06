//! PROTOCOL 19: POST /search - the search providers' bytes and parsing, moved
//! out of the plugin's 25 ms callbacks. The plugin keeps every policy decision
//! (provider chain, key presence, fail cache, semantic cache, rerank, markers,
//! delivery scrub) and sends only `{provider, query, count}`; the daemon does
//! the hops with keys injected from keys.json and parses the provider payloads
//! (DDG's HTML, the others' JSON) into small `{title,url,desc}` results.
//!
//! The reply is always HTTP 200 with the provider status carried in the
//! envelope (the /stt/transcribe convention): the plugin unwraps one shape and
//! its failure classification stays in exactly one place. Providers are a
//! fixed set with fixed hosts - the plugin never names a URL, so this route
//! has no SSRF surface beyond the egress policy those hosts already sit
//! under. Keys come only from keys.json via the same inject_host_key used by
//! /egress and the embeddings call.

use std::sync::OnceLock;
use std::time::Duration;

use axum::extract::{Request, State};
use axum::http::{header, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::*;

const QUERY_MAX: usize = 300;
const MAX_COUNT: usize = 10;
// one provider hop is read up to this; a search page is far smaller
const HOP_MAX_BYTES: usize = 256 * 1024;
const TITLE_MAX: usize = 2048;
const DESC_MAX: usize = 4096;
const UA: &str = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36";

#[derive(Deserialize)]
struct SearchReq {
  provider: String,
  #[serde(default)]
  query: String,
  #[serde(default)]
  count: usize,
}

#[derive(Serialize)]
pub(crate) struct SearchHit {
  pub(crate) title: String,
  pub(crate) url: String,
  #[serde(skip_serializing_if = "String::is_empty")]
  pub(crate) desc: String,
}

/// Always HTTP 200; the provider status rides the envelope (the /stt
/// convention), so the plugin unwraps exactly one shape.
#[derive(Serialize)]
struct SearchReply {
  ok: bool,
  status: u16,
  #[serde(skip_serializing_if = "Option::is_none")]
  kind: Option<&'static str>,
  #[serde(skip_serializing_if = "Option::is_none")]
  error: Option<String>,
  #[serde(default)]
  results: Vec<SearchHit>,
}

impl SearchReply {
  fn fail(status: u16, kind: &'static str, error: String) -> Self {
    SearchReply { ok: false, status, kind: Some(kind), error: Some(error), results: Vec::new() }
  }
  fn hits(results: Vec<SearchHit>) -> Self {
    SearchReply { ok: true, status: 200, kind: None, error: None, results }
  }
}

fn search_client() -> &'static reqwest::Client {
  static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
  CLIENT.get_or_init(|| {
    reqwest::Client::builder()
      .connect_timeout(CONNECT_TIMEOUT)
      .timeout(Duration::from_secs(10))
      // a redirect must never re-POST the form (or carry the key) to another host
      .redirect(reqwest::redirect::Policy::none())
      .pool_idle_timeout(POOL_IDLE_TIMEOUT)
      .build()
      .unwrap_or_else(|_| reqwest::Client::new())
  })
}

// ===== percent encoding / decoding (same unreserved set as the plugin) =====

pub(crate) fn percent_encode(s: &str) -> String {
  let mut out = String::with_capacity(s.len());
  for b in s.bytes() {
    if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~') {
      out.push(b as char);
    } else {
      out.push_str(&format!("%{:02X}", b));
    }
  }
  out
}

pub(crate) fn percent_decode(s: &str) -> String {
  let bytes = s.as_bytes();
  let mut out: Vec<u8> = Vec::with_capacity(bytes.len());
  let mut i = 0;
  while i < bytes.len() {
    match bytes.get(i) {
      Some(b'+') => {
        out.push(b' ');
        i += 1;
      }
      Some(b'%') if i + 2 < bytes.len() => {
        let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).ok();
        match hex.and_then(|h| u8::from_str_radix(h, 16).ok()) {
          Some(b) => {
            out.push(b);
            i += 3;
          }
          None => {
            out.push(b'%');
            i += 1;
          }
        }
      }
      Some(&b) => {
        out.push(b);
        i += 1;
      }
      None => break,
    }
  }
  String::from_utf8_lossy(&out).into_owned()
}

// ===== html -> text (ddg anchor titles only, never whole pages) =====

/// Strip tags, decode the common entities plus numeric references, collapse
/// whitespace and control chars. Note: unlike the plugin's page-level
/// htmlToText this does NOT drop script/style block *content* - an anchor
/// title never carries any, and a snippet goes through the same path.
pub(crate) fn html_to_text(input: &str) -> String {
  let mut out = String::with_capacity(input.len());
  let mut in_tag = false;
  let mut entity: Option<String> = None;
  for c in input.chars() {
    if let Some(ent) = entity.as_mut() {
      // entity accumulates up to &name; / &#123; / &#xAB; (9 chars of name)
      if c == ';' && ent.len() >= 2 {
        match decode_entity(&format!("{ent};")) {
          Some(decoded) => out.push_str(&decoded),
          None => {
            out.push_str(&ent);
            out.push(';');
          }
        }
        entity = None;
      } else if ent.len() >= 9 || !(c.is_ascii_alphanumeric() || c == '#' || c == 'x' || c == 'X') {
        // not an entity after all: emit what we kept, then process c normally
        out.push_str(&ent);
        entity = None;
        match c {
          '<' => in_tag = true,
          '&' => entity = Some("&".to_string()),
          c if c.is_control() => out.push(' '),
          c => out.push(c),
        }
      } else {
        ent.push(c);
      }
      continue;
    }
    if in_tag {
      if c == '>' {
        in_tag = false;
      }
      continue;
    }
    match c {
      '<' => in_tag = true,
      '&' => entity = Some("&".to_string()),
      c if c.is_control() => out.push(' '),
      c => out.push(c),
    }
  }
  if let Some(ent) = entity {
    out.push_str(&ent);
  }
  out.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Decode a complete `&name;` entity. None = not a recognized entity.
fn decode_entity(entity: &str) -> Option<String> {
  let name = entity.strip_prefix('&')?.strip_suffix(';')?;
  let named = match name {
    "amp" => Some("&".to_string()),
    "lt" => Some("<".to_string()),
    "gt" => Some(">".to_string()),
    "quot" => Some("\"".to_string()),
    "apos" => Some("'".to_string()),
    "nbsp" => Some(" ".to_string()),
    _ => None,
  };
  if named.is_some() {
    return named;
  }
  if let Some(hex) = name.strip_prefix("#x").or_else(|| name.strip_prefix("#X")) {
    if !hex.is_empty() && hex.len() <= 8 && hex.bytes().all(|b| b.is_ascii_hexdigit()) {
      return u32::from_str_radix(hex, 16).ok().and_then(char::from_u32).map(|c| c.to_string());
    }
    return None;
  }
  if let Some(dec) = name.strip_prefix('#') {
    if !dec.is_empty() && dec.len() <= 8 && dec.bytes().all(|b| b.is_ascii_digit()) {
      return dec.parse::<u32>().ok().and_then(char::from_u32).map(|c| c.to_string());
    }
  }
  None
}

// ===== provider parses (pure, unit-tested) =====

/// DuckDuckgo's html endpoint marks result anchors with class="result__a"; the
/// real target rides a percent-encoded `uddg` query param.
pub(crate) fn parse_ddg(body: &str, count: usize) -> Vec<SearchHit> {
  let mut hits = Vec::new();
  let mut from = 0usize;
  while hits.len() < count {
    let marker = match body[from..].find("class=\"result__a\"") {
      Some(off) => from + off,
      None => break,
    };
    // anchor open: the nearest '<a' before the marker with no '>' between
    let tag_open = match body[..marker].rfind("<a") {
      Some(p) => p,
      None => {
        from = marker + 1;
        continue;
      }
    };
    if body[tag_open..marker].contains('>') {
      from = marker + 1;
      continue;
    }
    let tag_end = match body[marker..].find('>') {
      Some(off) => marker + off,
      None => break,
    };
    let close = match body[tag_end..].find("</a>") {
      Some(off) => tag_end + off,
      None => break,
    };
    let tag = &body[tag_open..=tag_end];
    let inner = &body[tag_end + 1..close];
    from = close + 4;
    let Some(href) = extract_href(tag) else { continue };
    let url = extract_url(&href);
    if !(url.starts_with("http://") || url.starts_with("https://")) {
      continue;
    }
    let title = html_to_text(inner);
    if title.trim().is_empty() {
      continue;
    }
    hits.push(SearchHit { title: truncate_chars(&title, TITLE_MAX).0, url, desc: String::new() });
  }
  hits
}

fn extract_href(tag: &str) -> Option<String> {
  for q in ['"', '\''] {
    let pat = format!("href={q}");
    if let Some(off) = tag.find(&pat) {
      let rest = &tag[off + pat.len()..];
      let end = rest.find(q)?;
      return Some(rest[..end].to_string());
    }
  }
  None
}

fn extract_url(href: &str) -> String {
  // uddg carries the percent-encoded real target; a plain https href is kept
  // as-is (parity with the Luau parser), relative ones fail the scheme check
  match href.find("uddg=") {
    Some(start) => {
      let rest = &href[start + "uddg=".len()..];
      let end = rest.find('&').unwrap_or(rest.len());
      percent_decode(&rest[..end])
    }
    None => href.to_string(),
  }
}

fn ddg_vqd(body: &str) -> Option<String> {
  if let Some(p) = body.find("vqd=\"") {
    let rest = &body[p + 5..];
    if let Some(end) = rest.find('"') {
      if end > 0 {
        return Some(rest[..end].to_string());
      }
    }
  }
  let p = body.find("vqd=")?;
  let rest = &body[p + 4..];
  let end = rest.find(|c: char| !(c.is_ascii_digit() || c == '-')).unwrap_or(rest.len());
  (end > 0).then(|| rest[..end].to_string())
}

fn hits_from(entries: &[Value], count: usize, desc_field: &str) -> Vec<SearchHit> {
  let mut hits = Vec::new();
  for entry in entries {
    if hits.len() >= count {
      break;
    }
    let (Some(title), Some(url)) = (entry.get("title").and_then(|v| v.as_str()), entry.get("url").and_then(|v| v.as_str())) else {
      continue;
    };
    if title.trim().is_empty() || url.is_empty() {
      continue;
    }
    let desc = entry.get(desc_field).and_then(|v| v.as_str()).unwrap_or("");
    hits.push(SearchHit {
      title: truncate_chars(title, TITLE_MAX).0,
      url: url.to_string(),
      desc: truncate_chars(desc, DESC_MAX).0,
    });
  }
  hits
}

/// Wikipedia generator=search: `query.pages` is an id-keyed object ordered by `index`.
pub(crate) fn parse_wiki(body: &str, count: usize) -> Result<Vec<SearchHit>, &'static str> {
  let parsed: Value = serde_json::from_str(body).map_err(|_| "shape")?;
  let pages = parsed.pointer("/query/pages").and_then(|v| v.as_object()).ok_or("shape")?;
  let mut list: Vec<(u64, &Value)> = pages
    .values()
    .map(|p| (p.get("index").and_then(|v| v.as_u64()).unwrap_or(u64::MAX), p))
    .collect();
  list.sort_by_key(|(index, _)| *index);
  let mut hits = Vec::new();
  for (_, p) in list {
    if hits.len() >= count {
      break;
    }
    let Some(title) = p.get("title").and_then(|v| v.as_str()) else { continue };
    let extract = p.get("extract").and_then(|v| v.as_str()).unwrap_or("");
    let url = format!("https://en.wikipedia.org/wiki/{}", percent_encode(&title.replace(' ', "_")));
    let desc: String = extract.split_whitespace().collect::<Vec<_>>().join(" ");
    hits.push(SearchHit {
      title: truncate_chars(title, TITLE_MAX).0,
      url,
      desc: truncate_chars(&desc, 300).0,
    });
  }
  Ok(hits)
}

/// Jina: `data` is the results array (documented shape) or an object carrying `results`.
pub(crate) fn parse_jina(body: &str, count: usize) -> Result<Vec<SearchHit>, &'static str> {
  let parsed: Value = serde_json::from_str(body).map_err(|_| "shape")?;
  let list = match parsed.get("data") {
    Some(Value::Array(items)) => items.clone(),
    Some(obj @ Value::Object(_)) => obj.get("results").and_then(|v| v.as_array()).cloned().ok_or("shape")?,
    _ => return Err("shape"),
  };
  let mut hits = Vec::new();
  for entry in &list {
    if hits.len() >= count {
      break;
    }
    let (Some(title), Some(url)) = (entry.get("title").and_then(|v| v.as_str()), entry.get("url").and_then(|v| v.as_str())) else {
      continue;
    };
    if title.trim().is_empty() || !(url.starts_with("http://") || url.starts_with("https://")) {
      continue;
    }
    let desc = entry.get("description").and_then(|v| v.as_str()).unwrap_or("");
    hits.push(SearchHit {
      title: truncate_chars(title, TITLE_MAX).0,
      url: url.to_string(),
      desc: truncate_chars(desc, DESC_MAX).0,
    });
  }
  Ok(hits)
}

pub(crate) fn parse_brave(body: &str, count: usize) -> Result<Vec<SearchHit>, &'static str> {
  let parsed: Value = serde_json::from_str(body).map_err(|_| "shape")?;
  let items = parsed.pointer("/web/results").and_then(|v| v.as_array()).ok_or("shape")?;
  Ok(hits_from(items, count, "description"))
}

pub(crate) fn parse_tavily(body: &str, count: usize) -> Result<Vec<SearchHit>, &'static str> {
  let parsed: Value = serde_json::from_str(body).map_err(|_| "shape")?;
  let items = parsed.get("results").and_then(|v| v.as_array()).ok_or("shape")?;
  Ok(hits_from(items, count, "content"))
}

pub(crate) fn parse_exa(body: &str, count: usize) -> Vec<SearchHit> {
  let Ok(parsed) = serde_json::from_str::<Value>(body) else {
    return Vec::new();
  };
  let mut hits = Vec::new();
  if let Some(items) = parsed.get("results").and_then(|v| v.as_array()) {
    for entry in items {
      if hits.len() >= count {
        break;
      }
      let (Some(title), Some(url)) = (entry.get("title").and_then(|v| v.as_str()), entry.get("url").and_then(|v| v.as_str())) else {
        continue;
      };
      if title.trim().is_empty() || url.is_empty() {
        continue;
      }
      let desc = entry
        .get("text")
        .and_then(|v| v.as_str())
        .map(|t| truncate_chars(t, 300).0)
        .or_else(|| entry.get("summary").and_then(|v| v.as_str()).map(str::to_string))
        .unwrap_or_default();
      hits.push(SearchHit {
        title: truncate_chars(title, TITLE_MAX).0,
        url: url.to_string(),
        desc,
      });
    }
  }
  hits
}

// ===== the route =====

enum Hop {
  Ok(String),
  Status(u16),
  Transport(String),
}

async fn hop(builder: reqwest::RequestBuilder) -> Hop {
  let resp = match builder.send().await {
    Ok(r) => r,
    Err(e) => return Hop::Transport(format!("{}", e.without_url())),
  };
  let status = resp.status().as_u16();
  if !(200..300).contains(&status) {
    drain_body(resp).await;
    return Hop::Status(status);
  }
  let (raw, _) = read_capped_response(resp, HOP_MAX_BYTES).await;
  Hop::Ok(raw)
}

pub(crate) async fn search_route(state: State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::POST {
    return bad_request("search is POST only");
  }
  let raw = match read_capped_body(req.into_body(), 65536).await {
    Some(b) => b,
    None => return bad_request("search body unreadable"),
  };
  let parsed: SearchReq = match serde_json::from_slice(&raw) {
    Ok(r) => r,
    Err(_) => return bad_request("search body is not JSON"),
  };
  let State(app) = state;
  let reply = run_search(app, parsed).await;
  Json(serde_json::to_value(reply).unwrap_or_else(|_| json!({ "ok": false, "status": 0, "kind": "internal" })))
    .into_response()
}

async fn run_search(state: AppState, req: SearchReq) -> SearchReply {
  let query = req.query.trim();
  if query.is_empty() || query.len() > QUERY_MAX {
    return SearchReply::fail(0, "query", "bad query".into());
  }
  let count = req.count.clamp(1, MAX_COUNT);
  match req.provider.as_str() {
    "ddg" => search_ddg(query, count).await,
    "wiki" => search_wiki(query, count).await,
    "jina" | "brave" | "tavily" | "exa" => {
      let host = match req.provider.as_str() {
        "jina" => "s.jina.ai",
        "brave" => "api.search.brave.com",
        "tavily" => "api.tavily.com",
        _ => "api.exa.ai",
      };
      let keys = read_keys(&state.dir);
      let Some(spec) = keys.get(host) else {
        // fail fast: a keyless request is a guaranteed 401/400 round trip
        return SearchReply::fail(0, "nokey", format!("no key for {host}"));
      };
      search_keyed(&req.provider, host, query, count, spec).await
    }
    other => SearchReply::fail(0, "provider", format!("unknown provider {other}")),
  }
}

async fn search_ddg(query: &str, count: usize) -> SearchReply {
  let token_url = format!("https://duckduckgo.com/?q={}&ia=web", percent_encode(query));
  let token_body = match hop(search_client().get(&token_url).header(header::USER_AGENT, UA)).await {
    Hop::Ok(body) => body,
    Hop::Status(s) => return SearchReply::fail(s, "http", format!("token fetch answered HTTP {s}")),
    Hop::Transport(e) => return SearchReply::fail(0, "transport", e),
  };
  let Some(vqd) = ddg_vqd(&token_body) else {
    return SearchReply::fail(200, "token", "no vqd token (bot check?)".into());
  };
  let form = format!("q={}&vqd={}", percent_encode(query), percent_encode(&vqd));
  let results = search_client()
    .post("https://html.duckduckgo.com/html/")
    .header(header::USER_AGENT, UA)
    .header(header::REFERER, "https://html.duckduckgo.com/")
    .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
    .body(form);
  match hop(results).await {
    Hop::Ok(body) => {
      let hits = parse_ddg(&body, count);
      if hits.is_empty() {
        SearchReply::fail(200, "parse", "no parseable results (possibly a bot-check page)".into())
      } else {
        SearchReply::hits(hits)
      }
    }
    Hop::Status(s) if s == 202 || s == 429 => SearchReply::fail(s, "rate_limited", format!("HTTP {s} from DuckDuckGo")),
    Hop::Status(s) => SearchReply::fail(s, "http", format!("HTTP {s} from DuckDuckGo")),
    Hop::Transport(e) => SearchReply::fail(0, "transport", e),
  }
}

async fn search_wiki(query: &str, count: usize) -> SearchReply {
  let url = format!(
    "https://en.wikipedia.org/w/api.php?action=query&generator=search&gsrnamespace=0&format=json&origin=*&gsrlimit={count}&prop=extracts&exintro=1&exlimit={count}&exchars=300&explaintext=1&gsrsearch={}",
    percent_encode(query)
  );
  match hop(search_client().get(url).header(header::USER_AGENT, UA)).await {
    Hop::Ok(body) => match parse_wiki(&body, count) {
      Ok(hits) if hits.is_empty() => SearchReply::fail(200, "parse", "no results".into()),
      Ok(hits) => SearchReply::hits(hits),
      Err(kind) => SearchReply::fail(200, kind, "unexpected response".into()),
    },
    Hop::Status(s) => SearchReply::fail(s, "http", format!("HTTP {s} from Wikipedia")),
    Hop::Transport(e) => SearchReply::fail(0, "transport", e),
  }
}

async fn search_keyed(provider: &str, host: &str, query: &str, count: usize, spec: &KeySpec) -> SearchReply {
  let builder = match provider {
    "jina" => search_client()
      .get(format!("https://s.jina.ai/{}", percent_encode(query)))
      .header(header::ACCEPT, "application/json")
      .header("X-Respond-With", "no-content")
      .header(header::USER_AGENT, UA),
    "brave" => search_client()
      .get(format!("https://api.search.brave.com/res/v1/web/search?q={}&count={}", percent_encode(query), count))
      .header(header::ACCEPT, "application/json")
      .header(header::USER_AGENT, UA),
    "tavily" => {
      let body = json!({ "query": query, "max_results": count, "include_answer": false });
      let body = match splice_api_key(body.to_string().as_bytes(), &spec.key) {
        Some(spliced) => String::from_utf8_lossy(&spliced).into_owned(),
        None => body.to_string(),
      };
      search_client()
        .post("https://api.tavily.com/search")
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::ACCEPT, "application/json")
        .header(header::USER_AGENT, UA)
        .body(body)
    }
    _ => {
      // exa
      let body = json!({ "query": query, "numResults": count, "contents": { "text": { "maxCharacters": 300 } } });
      search_client()
        .post("https://api.exa.ai/search")
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::ACCEPT, "application/json")
        .header(header::USER_AGENT, UA)
        .body(body.to_string())
    }
  };
  let builder = inject_host_key(builder, host, Some(spec));
  match hop(builder).await {
    Hop::Ok(body) => {
      let parsed = match provider {
        "jina" => parse_jina(&body, count),
        "brave" => parse_brave(&body, count),
        "tavily" => parse_tavily(&body, count),
        _ => parse_exa_reply(&body, count),
      };
      match parsed {
        Ok(hits) if hits.is_empty() => SearchReply::fail(200, "parse", "no usable results".into()),
        Ok(hits) => SearchReply::hits(hits),
        Err("shape") => SearchReply::fail(200, "shape", "unexpected response shape".into()),
        Err(_) => SearchReply::fail(200, "parse", "unparseable response".into()),
      }
    }
    Hop::Status(s) if provider == "jina" && s == 429 => SearchReply::fail(s, "rate_limited", format!("Jina rate limit HTTP {s}")),
    Hop::Status(s @ (401 | 403)) => SearchReply::fail(s, "auth", format!("HTTP {s} rejected the key")),
    Hop::Status(s) => SearchReply::fail(s, "http", format!("HTTP {s} from the search provider")),
    Hop::Transport(e) => SearchReply::fail(0, "transport", e),
  }
}

fn parse_exa_reply(body: &str, count: usize) -> Result<Vec<SearchHit>, &'static str> {
  let hits = parse_exa(body, count);
  if serde_json::from_str::<Value>(body).is_err() {
    return Err("shape");
  }
  Ok(hits)
}

#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn percent_encode_unreserved() {
    assert_eq!(percent_encode("abc XYZ-._~123"), "abc%20XYZ-._~123");
    assert_eq!(percent_encode("a/b?c=d&e"), "a%2Fb%3Fc%3Dd%26e");
  }

  #[test]
  fn percent_decode_roundtrip() {
    assert_eq!(percent_decode("a%20b+c"), "a b c");
    assert_eq!(percent_decode("https%3A%2F%2Fexample.com%2Fpage%3Fq%3D1"), "https://example.com/page?q=1");
    assert_eq!(percent_decode("bad%2"), "bad%2");
  }

  #[test]
  fn html_to_text_strips_and_decodes() {
    assert_eq!(html_to_text("<b>Hello &amp; world</b>"), "Hello & world");
    assert_eq!(html_to_text("a<script>x</script>b"), "axb"); // tags only, content kept
    assert_eq!(html_to_text("A&#39;B"), "A'B");
    assert_eq!(html_to_text("x&#x27;y"), "x'y");
    assert_eq!(html_to_text("many   spaces\t here "), "many spaces here");
    assert_eq!(html_to_text("a < b c > d"), "a d");
    assert_eq!(html_to_text("amp & lone"), "amp & lone");
  }

  #[test]
  fn ddg_parse_extracts_uddg_targets() {
    let body = concat!(
      "<div class=\"result\"><h2 class=\"result__title\">",
      "<a rel=\"nofollow\" class=\"result__a\" href=\"//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fpage%3Fq%3D1&rut=xyz\">Example <em>Site</em> &amp; more</a>",
      "</h2></div>",
      "<a class=\"result__a\" href=\"//duckduckgo.com/l/?uddg=https%3A//two.example/\">Second</a>"
    );
    let hits = parse_ddg(body, 6);
    assert_eq!(hits.len(), 2);
    assert_eq!(hits[0].url, "https://example.com/page?q=1");
    assert_eq!(hits[0].title, "Example Site & more");
    assert_eq!(hits[1].url, "https://two.example/");
    assert_eq!(hits[1].title, "Second");
  }

  #[test]
  fn ddg_parse_caps_and_skips_local() {
    let anchor = |u: &str, t: &str| format!("<a class=\"result__a\" href=\"{u}\">{t}</a>");
    let mut body = String::new();
    for i in 0..12 {
      body.push_str(&anchor(&format!("https://example.com/{i}"), &format!("t{i}")));
    }
    let hits = parse_ddg(&body, 6);
    assert_eq!(hits.len(), 6);
    assert_eq!(hits[5].title, "t5");
    let weird = format!("{}{}", anchor("/local/page", "Local"), anchor("https://ok.example/", "Ok"));
    let hits2 = parse_ddg(&weird, 6);
    assert_eq!(hits2.len(), 1);
    assert_eq!(hits2[0].title, "Ok");
  }

  #[test]
  fn ddg_vqd_patterns() {
    assert_eq!(ddg_vqd("x vqd=\"4-12345\" y").as_deref(), Some("4-12345"));
    assert_eq!(ddg_vqd("vqd=4-12345&x").as_deref(), Some("4-12345"));
    assert_eq!(ddg_vqd("no token here"), None);
  }

  #[test]
  fn wiki_parse_sorts_by_index() {
    let body = r#"{"query":{"pages":{"42":{"title":"B Page","index":2,"extract":"Second extract text"},"7":{"title":"A Page","index":1,"extract":"First  extract"}}}}"#;
    let hits = parse_wiki(body, 6).unwrap();
    assert_eq!(hits.len(), 2);
    assert_eq!(hits[0].title, "A Page");
    assert_eq!(hits[0].desc, "First extract");
    assert_eq!(hits[0].url, "https://en.wikipedia.org/wiki/A_Page");
    assert!(parse_wiki(r#"{"nonsense":true}"#, 6).is_err());
  }

  #[test]
  fn jina_accepts_both_shapes() {
    let a = r#"{"data":[{"title":"T","url":"https://x.example","description":"d"}]}"#;
    let b = r#"{"data":{"results":[{"title":"T","url":"https://x.example","description":"d"}]}}"#;
    assert_eq!(parse_jina(a, 6).unwrap()[0].url, "https://x.example");
    assert_eq!(parse_jina(b, 6).unwrap().len(), 1);
    assert!(parse_jina(r#"{"data":"nope"}"#, 6).is_err());
  }

  #[test]
  fn brave_and_tavily_parse() {
    let brave = r#"{"web":{"results":[{"title":"B","url":"https://b.example","description":"desc"}]}}"#;
    assert_eq!(parse_brave(brave, 6).unwrap()[0].desc, "desc");
    assert!(parse_brave(r#"{"web":{}}"#, 6).is_err());
    let tavily = r#"{"results":[{"title":"T","url":"https://t.example","content":"content here"}]}"#;
    assert_eq!(parse_tavily(tavily, 6).unwrap()[0].desc, "content here");
  }

  #[test]
  fn exa_prefers_capped_text() {
    let body = format!(r#"{{"results":[{{"title":"E","url":"https://e.example","text":"{}"}}]}}"#, "x".repeat(500));
    let hits = parse_exa(&body, 6);
    assert_eq!(hits[0].desc.len(), 300);
    assert!(parse_exa("not json", 6).is_empty());
  }
}
