// chat.rs - /chat/stream (composed request body as a bare data-dir file, read + deleted by the daemon, key injected, provider SSE streamed back) and /embed/batch (vectors or cosine scores; embed_post shared with /fetch selection). Shared items come from the crate root.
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

// stage 6a: /chat/stream. The composed chat request body is a file in the plugin
// data dir (the daemon composes it via /chat/compose, so multi-MB never becomes a
// Luau string); the daemon reads it, deletes it right after reading (it owns the
// lifecycle of every file it is handed) and streams the provider SSE back.
// 24 MiB covers the 8 MiB history-image budget after base64 expansion plus JSON
// overhead, with headroom.
pub(crate) const CHAT_BODY_MAX_BYTES: usize = 24 * 1024 * 1024;
// stage 6b: /embed/batch. The control body carries the inputs, so it is bounded
// by the batch cap times the per-input char cap; vectors mode is additionally
// capped so the RESPONSE stays small enough for a plugin callback (scores mode
// is always small).
pub(crate) const EMBED_BATCH_REQ_MAX_BYTES: usize = 1024 * 1024;
pub(crate) const EMBED_BATCH_MAX_INPUTS: usize = 256;
pub(crate) const EMBED_VECTORS_MAX_INPUTS: usize = 16;
// stage 6c: the /events bus, the reminder clock and the tools-manifest watch.
pub(crate) const EMBED_INPUT_MAX_CHARS: usize = 2000;
// The embeddings round trip of a whole chunk batch: one call, no retry ladder.
// Deliberately SHORTER than the plugin's selecting-hop watchdog
// (defs.SIDECAR_FETCH_BUDGET_SECONDS, 13s) plus the ~2s of hop+extract before it:
// a slow provider must degrade to "the head, truncated, selection unavailable"
// INSIDE the budget the plugin is waiting with, never outlive it - a hop the
// plugin gave up on costs a duplicate curl fetch for the same page.
pub(crate) const EMBED_TIMEOUT_SECS: u64 = 8;
// a 48-chunk batch is 1-2MB of vector JSON; the cap is generous and bounded so a
// hostile/broken endpoint cannot make the daemon hold an arbitrary body
pub(crate) const EMBED_RESPONSE_MAX_BYTES: usize = 32 * 1024 * 1024;

#[derive(Deserialize)]
pub(crate) struct ChatStreamReq {
  pub(crate) url: String,
  pub(crate) bodyfile: String,
}

pub(crate) async fn chat_stream(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::POST {
    return bad_request("chat stream is POST only");
  }
  let raw = match read_capped_body(req.into_body(), BODY_SPLICE_MAX_BYTES).await {
    Some(raw) => raw,
    None => return bad_request("chat stream body is not JSON"),
  };
  let ask: ChatStreamReq = match serde_json::from_slice(&raw) {
    Ok(ask) => ask,
    Err(_) => return bad_request("chat stream body is not JSON"),
  };
  let target = match reqwest::Url::parse(&ask.url) {
    Ok(url) => url,
    Err(_) => return bad_request("invalid url"),
  };
  if target.scheme() != "https" || !target_is_allowed(&target) {
    return bad_request("url must be https");
  }
  let host = target.host_str().unwrap_or("").to_ascii_lowercase();
  let Some(path) = body_file_path(&state.dir, &ask.bodyfile) else {
    return bad_request("bodyfile must name a file in the plugin data dir");
  };
  // read + delete: the file is the daemon's now, so a killed plugin callback can
  // never leave it behind
  let body = match tokio::fs::read(&path).await {
    Ok(raw) if raw.len() <= CHAT_BODY_MAX_BYTES => raw,
    Ok(_) => {
      remove_quietly(&path).await;
      return bad_request("bodyfile is over the size cap");
    }
    Err(_) => {
      remove_quietly(&path).await;
      return bad_request("bodyfile cannot be read");
    }
  };
  remove_quietly(&path).await;
  let mut builder = egress_client().post(target);
  builder = forward_headers(builder, &headers);
  builder = builder.body(reqwest::Body::from(body));
  let keys = read_keys(&state.dir);
  builder = inject_host_key(builder, &host, keys.get(&host));
  let resp = match builder.send().await {
    Ok(resp) => resp,
    Err(e) => {
      // without_url(): the Display form carries the target URL
      let detail = format!("chat stream transport error: {}", e.without_url());
      log_egress(&Method::POST, &host, 0, true);
      return relay_error_response(0, &detail);
    }
  };
  let code = resp.status().as_u16();
  log_egress(&Method::POST, &host, code, true);
  if code >= 400 {
    let (body, _) = read_capped_error(resp).await;
    return relay_error_response(code, &body);
  }
  stream_response(resp, StatusCode::OK)
}

// ===== stage 6b: /embed/batch =====
// POST /embed/batch { url, model, input[], scores? }: one embeddings POST through
// the same keys.json host injection as every other relay. Default answers the
// vectors as small JSON (capped at EMBED_VECTORS_MAX_INPUTS so the response
// always fits a plugin callback); scores=true treats input[0] as the query and
// answers one cosine score per remaining input - the replacement for the
// temp-file + spawned rerank.py decode on the relay path. The daemon never sees
// a key from the caller.
#[derive(Deserialize)]
pub(crate) struct EmbedBatchReq {
  pub(crate) url: String,
  pub(crate) model: String,
  #[serde(default, deserialize_with = "de_luau_vec")]
  pub(crate) input: Vec<String>,
  #[serde(default)]
  pub(crate) scores: bool,
}

#[derive(Serialize)]
pub(crate) struct EmbedBatchError {
  pub(crate) error: String,
}

// The batch shape check, pure so the unit test can pin it: scores mode needs a
// query plus at least one input, and vectors mode is capped so its response stays
// callback-sized.
pub(crate) fn embed_batch_check(scores: bool, n: usize) -> Option<&'static str> {
  if n == 0 || n > EMBED_BATCH_MAX_INPUTS {
    return Some("input count out of range");
  }
  if scores && n < 2 {
    return Some("scores mode needs a query plus at least one input");
  }
  if !scores && n > EMBED_VECTORS_MAX_INPUTS {
    return Some("vectors mode is capped at 16 inputs - ask for scores");
  }
  None
}

pub(crate) async fn embed_batch(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::POST {
    return bad_request("embed batch is POST only");
  }
  let raw = match read_capped_body(req.into_body(), EMBED_BATCH_REQ_MAX_BYTES).await {
    Some(raw) => raw,
    None => return bad_request("embed batch body is too large or not JSON"),
  };
  let ask: EmbedBatchReq = match serde_json::from_slice(&raw) {
    Ok(ask) => ask,
    Err(_) => return bad_request("embed batch body is not JSON"),
  };
  if ask.model.is_empty() || ask.model.len() > 128 {
    return bad_request("invalid model");
  }
  if let Some(msg) = embed_batch_check(ask.scores, ask.input.len()) {
    return bad_request(msg);
  }
  let target = match reqwest::Url::parse(&ask.url) {
    Ok(url) => url,
    Err(_) => return bad_request("invalid url"),
  };
  if target.scheme() != "https" || !target_is_allowed(&target) {
    return bad_request("url must be https");
  }
  let host = target.host_str().unwrap_or("").to_ascii_lowercase();
  let vectors = match embed_post(&state, &target, &host, &ask.model, &ask.input).await {
    Ok(vectors) => vectors,
    Err((code, detail)) => {
      eprintln!("embed batch unavailable ({}): {}", code, detail);
      return (StatusCode::BAD_GATEWAY, Json(EmbedBatchError { error: code })).into_response();
    }
  };
  if ask.scores {
    let dim = vectors[0].len();
    if vectors.iter().any(|v| v.len() != dim) {
      // a mixed-dimension batch cannot be scored
      return (
        StatusCode::BAD_GATEWAY,
        Json(EmbedBatchError {
          error: "veto".to_string(),
        }),
      )
        .into_response();
    }
    let scores: Vec<f64> = vectors[1..]
      .iter()
      .map(|v| cosine_similarity(&vectors[0], v))
      .collect();
    return Json(serde_json::json!({ "scores": scores })).into_response();
  }
  let data: Vec<serde_json::Value> = vectors
    .iter()
    .enumerate()
    .map(|(i, v)| serde_json::json!({ "index": i, "embedding": v }))
    .collect();
  Json(serde_json::json!({ "data": data })).into_response()
}

// ===== stage 6c: /events + the reminder clock + the tools-manifest watch =====
// GET /events: the daemon -> plugin SSE bus. A hello event on connect, then one
// `data: <json>` line per published event (rescan/reminder/sweep) - the same
// unfold pattern as /stt/live/events. A lagged subscriber gets a resync line and
// re-polls /reminders/due.
