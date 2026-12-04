// events.rs - the /events SSE bus, /reminders + /reminders/due and the daemon-owned reminder clock, plus the tools/*.json mtime watch. Shared items come from the crate root.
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

pub(crate) const EVENTS_BUF: usize = 256;
pub(crate) const REMINDER_BODY_MAX_BYTES: usize = 256 * 1024;
pub(crate) const REMINDERS_MAX: usize = 256;
pub(crate) const REMINDER_FIRED_MAX: usize = 256;
pub(crate) const REMINDER_CLOCK_TICK_SECS: u64 = 1;
pub(crate) const TOOLS_WATCH_SECS: u64 = 5;
pub(crate) const TOOLS_DIR: &str = "tools";
// one TTS chunk response is one sentence-ish of audio (~10s of 24kHz s16 mono is
// well under 1 MiB); 8 MiB is far above any real chunk and still small enough
// that a runaway response cannot fill the daemon's memory (twin of
// defs.SIDECAR_TTS_AUDIO_MAX_BYTES)
// The daemon -> plugin event bus (stage 6c). A slow subscriber gets a resync
// line; reminders are re-delivered by /reminders/due, and the plugin's row
// deletion is the exactly-once guard, so a lost event is never a lost reminder.
pub(crate) struct EventsBus {
  pub(crate) tx: tokio::sync::broadcast::Sender<String>,
}

impl EventsBus {
  pub(crate) fn new() -> Self {
    let (tx, _) = tokio::sync::broadcast::channel(EVENTS_BUF);
    EventsBus { tx }
  }
  pub(crate) fn publish(&self, line: String) {
    let _ = self.tx.send(line); // zero subscribers is fine
  }
}

pub(crate) struct ReminderEntry {
  pub(crate) fire_at: u64,
  pub(crate) text: String,
}

// The daemon-owned reminder clock (stage 6c). The plugin full-syncs its
// reminders table on change (POST /reminders); the clock moves due entries to
// `fired` and publishes them on /events; GET /reminders/due drains `fired` as the
// poll backstop. The daemon only owns the CLOCK - the plugin's sweep stays the
// firing authority, and its delete-the-row-first order is what makes delivery
// exactly-once on the plugin side.
#[derive(Default)]
pub(crate) struct ReminderState {
  pub(crate) map: HashMap<String, ReminderEntry>,
  pub(crate) fired: Vec<(String, u64, String)>,
}

pub(crate) fn now_secs() -> u64 {
  std::time::SystemTime::now()
    .duration_since(std::time::UNIX_EPOCH)
    .map(|d| d.as_secs())
    .unwrap_or(0)
}

// Move every due entry to the fired buffer (capped at REMINDER_FIRED_MAX).
pub(crate) fn collect_due(st: &mut ReminderState, now: u64) {
  let due: Vec<String> = st
    .map
    .iter()
    .filter(|(_, e)| e.fire_at <= now)
    .map(|(id, _)| id.clone())
    .collect();
  for id in due {
    if let Some(e) = st.map.remove(&id) {
      st.fired.push((id, e.fire_at, e.text));
      if st.fired.len() > REMINDER_FIRED_MAX {
        st.fired.remove(0);
      }
    }
  }
}

// A resolved address set is reused for a minute: the plugin's own fetch cache
// already dedupes within 300s, and a longer TTL would keep a stale address after
// a CDN edge moves.
pub(crate) async fn events(State(state): State<AppState>, headers: HeaderMap) -> Response {
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let hello = format!(
    "{{\"type\":\"hello\",\"protocol\":{},\"version\":\"{}\"}}",
    PROTOCOL,
    env!("CARGO_PKG_VERSION")
  );
  let feed = (state.events.tx.subscribe(), Some(hello));
  let body = axum::body::Body::from_stream(futures_util::stream::unfold(
    feed,
    |(mut rx, mut hello)| async move {
      if let Some(line) = hello.take() {
        return Some((
          Ok::<Bytes, std::io::Error>(Bytes::from(format!("data: {}\n\n", line))),
          (rx, None),
        ));
      }
      match rx.recv().await {
        Ok(line) => Some((
          Ok::<Bytes, std::io::Error>(Bytes::from(format!("data: {}\n\n", line))),
          (rx, None),
        )),
        Err(tokio::sync::broadcast::error::RecvError::Lagged(n)) => Some((
          Ok::<Bytes, std::io::Error>(Bytes::from(format!(
            "data: {{\"type\":\"resync\",\"missed\":{}}}\n\n",
            n
          ))),
          (rx, None),
        )),
        Err(tokio::sync::broadcast::error::RecvError::Closed) => None,
      }
    },
  ));
  let mut response = Response::new(body);
  response.headers_mut().insert(
    header::CONTENT_TYPE,
    HeaderValue::from_static("text/event-stream"),
  );
  response
}

#[derive(Deserialize)]
pub(crate) struct ReminderIn {
  pub(crate) id: String,
  pub(crate) fire_at: u64,
  #[serde(default)]
  pub(crate) text: String,
}

#[derive(Deserialize)]
pub(crate) struct RemindersSyncReq {
  #[serde(default, deserialize_with = "de_luau_vec")]
  pub(crate) reminders: Vec<ReminderIn>,
}

// POST /reminders: full sync of the plugin's reminders table. The daemon owns
// only the clock, never the firing - the plugin's sweep deletes the row first,
// which is what makes delivery exactly-once.
pub(crate) async fn reminders_sync(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::POST {
    return bad_request("reminders is POST only");
  }
  let raw = match read_capped_body(req.into_body(), REMINDER_BODY_MAX_BYTES).await {
    Some(raw) => raw,
    None => return bad_request("reminders body is too large or not JSON"),
  };
  let ask: RemindersSyncReq = match serde_json::from_slice(&raw) {
    Ok(ask) => ask,
    Err(_) => return bad_request("reminders body is not JSON"),
  };
  if ask.reminders.len() > REMINDERS_MAX {
    return bad_request("too many reminders");
  }
  let mut st = state.reminders.lock().await;
  st.map.clear();
  st.fired.clear();
  for r in ask.reminders {
    if r.id.is_empty() || r.id.len() > 128 {
      continue;
    }
    st.map.insert(r.id, ReminderEntry { fire_at: r.fire_at, text: r.text });
  }
  let count = st.map.len();
  Json(serde_json::json!({ "ok": true, "count": count })).into_response()
}

// GET /reminders/due: the poll backstop. Moves what is due to fired (even without
// a clock tick) and drains the fired buffer as JSON.
pub(crate) async fn reminders_due(State(state): State<AppState>, headers: HeaderMap) -> Response {
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let mut st = state.reminders.lock().await;
  collect_due(&mut st, now_secs());
  let due: Vec<serde_json::Value> = st
    .fired
    .drain(..)
    .map(|(id, fire_at, text)| serde_json::json!({ "id": id, "fire_at": fire_at, "text": text }))
    .collect();
  Json(serde_json::json!({ "due": due })).into_response()
}

// The reminder clock: every tick, move due reminders to fired and publish them on
// the bus. The plugin's tick polls /reminders/due as the backstop, so a daemon
// event-loop stall cannot lose a reminder either.
pub(crate) async fn reminder_clock(state: AppState) {
  loop {
    tokio::time::sleep(Duration::from_secs(REMINDER_CLOCK_TICK_SECS)).await;
    let lines = {
      let mut st = state.reminders.lock().await;
      let before = st.fired.len();
      collect_due(&mut st, now_secs());
      st.fired[before.min(st.fired.len())..]
        .iter()
        .map(|(id, fire_at, text)| {
          serde_json::json!({ "type": "reminder", "id": id, "fire_at": fire_at, "text": text })
            .to_string()
        })
        .collect::<Vec<String>>()
    };
    for line in lines {
      state.events.publish(line);
    }
  }
}

// name -> (mtime secs, len) snapshot of <data dir>/tools/*.json. Pure apart from
// the directory read, so the watch loop only compares snapshots.
pub(crate) fn tools_snapshot(dir: &Path) -> HashMap<String, (u64, u64)> {
  let mut out = HashMap::new();
  if let Ok(entries) = std::fs::read_dir(dir) {
    for e in entries.flatten() {
      let name = e.file_name().to_string_lossy().into_owned();
      if !name.ends_with(".json") {
        continue;
      }
      if let Ok(m) = e.metadata() {
        if let Ok(mt) = m.modified() {
          let secs = mt
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
          out.insert(name, (secs, m.len()));
        }
      }
    }
  }
  out
}

// The tools-manifest watch: a changed tools/*.json set publishes a rescan event,
// so the panel's tool roster refreshes without the manual Refresh button.
pub(crate) async fn tools_watch(state: AppState) {
  let dir = sidecar_root(&state.dir).join(TOOLS_DIR);
  let mut last: Option<HashMap<String, (u64, u64)>> = None;
  loop {
    tokio::time::sleep(Duration::from_secs(TOOLS_WATCH_SECS)).await;
    let cur = tools_snapshot(&dir);
    match &last {
      // first pass only records the baseline: no spurious rescan on daemon start
      None => {}
      Some(prev) if prev != &cur => {
        eprintln!("tools watch: manifest change detected");
        state.events.publish("{\"type\":\"rescan\"}".to_string());
      }
      _ => {}
    }
    last = Some(cur);
  }
}

