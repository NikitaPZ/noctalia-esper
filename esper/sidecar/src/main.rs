// Esper sidecar - the loopback transport helper for the Esper Noctalia plugin.
//
// Stage 2: the daemon still binds IPv4 loopback only and still answers the
// auth-protected GET /version, but it now offloads PROVIDER egress. POST/GET
// /egress forwards one request to a validated target URL through a pooled
// keepalive/HTTP2 client, injects the provider key from
// <data dir>/sidecar/keys.json (the plugin never hands the provider key to the
// loopback socket), and streams the provider response straight back.
//
// Stage 3a: keys.json is scheme-shaped (host -> { key, scheme }), so the same
// relay carries providers that authenticate with a custom header or with a JSON
// body field, not just `Authorization: Bearer`.
//
// Stage 3b: the same /egress also carries the FIRST attempt of every web_fetch
// hop (query flag hop=1 + a plugin-supplied DNS pin list). The plugin still
// resolves and validates the addresses; this daemon only pins them for the
// connection, never follows a redirect (each hop returns to the plugin for
// re-validation), streams the page body to a temp file and answers with a small
// metadata envelope. No project key ever rides a hop request.
//
// Stage 4a: TTS sessions ride their own endpoints (/tts/start, /tts/chunk,
// /tts/stop, /tts/abort). The daemon owns the whole playback side: it fetches
// every chunk in parallel through the same keys.json host-keyed injection as
// /egress, parses the response wav (RIFF s16 only, or JSON audio_data base64),
// applies the volume gain as a saturating s16 multiply and streams the samples
// into ONE persistent player child per session - which is what makes playback
// gapless (no process start between chunks). No audio crate: the player is a
// spawned process and the pipe is the buffer. /egress also gained DELETE for
// the voice list/clone/delete calls.
//
// Stage 5a: GET /fetch is one whole web_fetch hop (resolve + pool + extract).
//
// Stage 5b: /fetch also SELECTS. With query= (plus the plugin's chunk sizing,
// batch cap and delivery cap) the daemon embeds the query and the chunks itself
// through the same keys.json host-keyed injection, scores cosine natively and
// answers the excerpts the model should see - so the plugin's delivery callback
// has nothing left but scrub + wrap + deliver. The embed endpoint and model
// still come from the plugin (control plane); the key never does.
//
// IPv4 loopback only: this machine has no IPv6 egress, and a wildcard or v6
// bind would expose the service beyond the local host.

mod fs;
mod html2text;
mod store;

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

const BIND_ADDR: &str = "127.0.0.1:0";
const SIDECAR_DIR: &str = "sidecar";
const TOKEN_FILE: &str = "token.txt";
const PORT_FILE: &str = "port.txt";
// write-through copy of the provider keys, host -> { key, scheme }; the plugin
// writes it, this daemon is the only reader (and the only side that ever puts a
// provider key on the wire)
const KEYS_FILE: &str = "keys.json";
// wire protocol; the plugin compares it against its own SIDECAR_PROTOCOL and
// falls back to the spawned transport when the daemon speaks an older one.
// 1 = the /egress relay exists (stage 2).
// 2 = scheme-shaped keys.json (bearer / header:<NAME> / body), the extended
//     forwarded-header allowlist, and the JSON body key splice (stage 3a).
// 3 = hop mode (hop=1 + pins=<ip list>): plugin-pinned DNS, no redirect follow,
//     the page body streamed to <data dir>/hop-<n>.tmp and answered with a
//     metadata envelope (stage 3b).
// 4 = TTS sessions (/tts/start, /tts/chunk, /tts/stop, /tts/abort) with
//     in-daemon wav parsing, gain and a single persistent player process, plus
//     DELETE on /egress for the voice list/clone/delete calls (stage 4a).
// 5 = /tts/stop answers bounded slices with a done flag instead of one long
//     poll (the shell's noctalia.http caps any request at 30s).
// 6 = /stt/transcribe: the push-to-talk upload. The plugin names a wav inside the
//     plugin data dir plus the form fields, the daemon builds the multipart body
//     and injects the host key, so the plugin writes no key file and builds no
//     multi-MB string in a callback (stage 4b-1).
// 7 = live mic: /stt/live/start captures with pw-record and speaks the realtime
//     transcription websocket daemon-side, /stt/live/events is the SSE feed of the
//     bridge's own event shapes, /stt/live/stop wraps up gracefully and
//     /stt/live/abort kills the session (stage 4b-2).
// 8 = GET /fetch: one web_fetch hop end to end. The daemon resolves the host and
//     refuses non-public answers itself, pools one client per resolved address
//     set, extracts the body to text by content type (in-process Rust for html,
//     pdftotext for pdf, passthrough for text) and answers
//     with a metadata envelope naming the text file. Redirects are still never
//     followed; the plugin re-validates every next hop (stage 5a).
// 9 = /fetch selects: with query= (and the plugin's chunk/cap params) the daemon
//     embeds the query plus the chunks through keys.json injection, scores cosine
//     itself and answers the chosen excerpts, so the plugin's delivery callback
//     has nothing left to assemble (stage 5b).
// 10 = /chat/stream (stage 6a): the chat POST with the composed request body as a
//     data-dir file the daemon reads and deletes, re-emitting the provider SSE
//     with the same in-band relay_error event as /egress; /embed/batch (stage 6b):
//     embeddings answered as vectors or cosine scores in small JSON, so no multi-MB
//     response ever crosses the loopback; /events + /reminders + /reminders/due
//     (stage 6c): the daemon -> plugin SSE bus (hello/rescan/reminder/sweep) and
//     the daemon-owned reminder clock, /reminders/due as the poll backstop.
const PROTOCOL: u32 = 14;
// provider error bodies above this are trimmed before they go into the single
// relay_error event (twin of defs.SIDECAR_RELAY_ERROR_MAX_BYTES)
const RELAY_ERROR_MAX_BYTES: usize = 32768;
// a request body the daemon has to REWRITE (the "body" key scheme) is read into
// memory, so it is bounded: 64 KB is far above any provider request this plugin
// sends and far below anything worth buffering
const BODY_SPLICE_MAX_BYTES: usize = 65536;
// a voice-clone upload is a multi-MB base64 sample the PLUGIN already wrote to its
// data dir (the daemon builds it via /voice/clone-body, so it never becomes a Luau string); the
// daemon streams that file instead. 16 MiB covers the 10 MiB sample cap after
// base64 expansion with headroom, and still bounds what one clone can read.
const BODY_FILE_MAX_BYTES: usize = 16 * 1024 * 1024;
// hop bodies stream to a file, so this cap only bounds disk use: 32 MiB is well
// above any real page and still small enough that a runaway response cannot fill
// the data dir (the envelope reports "truncated" when it is hit)
const HOP_BODY_MAX_BYTES: usize = 32 * 1024 * 1024;
// Daemon-owned temp sweep. The plugin VM's os.remove is a silent no-op, so a
// hop-*.tmp* file abandoned by a killed callback used to survive until the
// plugin's 15-minute sweep; the daemon owns every file it creates, so it sweeps
// its own artifacts in the plugin data dir root on a timer. The age gate keeps
// in-flight hops (seconds old) safe; the plugin's boot/periodic sweeps stay as
// the backstop for everything else. Twin of the plugin's TEMP_SWEEP_MINUTES.
const SWEEP_INTERVAL_SECS: u64 = 300;
const SWEEP_MIN_AGE_SECS: u64 = 15 * 60;
const SWEEP_FIRST_DELAY_SECS: u64 = 60;
// stage 6a: /chat/stream. The composed chat request body is a file in the plugin
// data dir (the daemon composes it via /chat/compose, so multi-MB never becomes a
// Luau string); the daemon reads it, deletes it right after reading (it owns the
// lifecycle of every file it is handed) and streams the provider SSE back.
// 24 MiB covers the 8 MiB history-image budget after base64 expansion plus JSON
// overhead, with headroom.
const CHAT_BODY_MAX_BYTES: usize = 24 * 1024 * 1024;
// stage 6b: /embed/batch. The control body carries the inputs, so it is bounded
// by the batch cap times the per-input char cap; vectors mode is additionally
// capped so the RESPONSE stays small enough for a plugin callback (scores mode
// is always small).
const EMBED_BATCH_REQ_MAX_BYTES: usize = 1024 * 1024;
const EMBED_BATCH_MAX_INPUTS: usize = 256;
const EMBED_VECTORS_MAX_INPUTS: usize = 16;
// stage 6c: the /events bus, the reminder clock and the tools-manifest watch.
const EVENTS_BUF: usize = 256;
const REMINDER_BODY_MAX_BYTES: usize = 256 * 1024;
const REMINDERS_MAX: usize = 256;
const REMINDER_FIRED_MAX: usize = 256;
const REMINDER_CLOCK_TICK_SECS: u64 = 1;
const TOOLS_WATCH_SECS: u64 = 5;
const TOOLS_DIR: &str = "tools";
// one TTS chunk response is one sentence-ish of audio (~10s of 24kHz s16 mono is
// well under 1 MiB); 8 MiB is far above any real chunk and still small enough
// that a runaway response cannot fill the daemon's memory (twin of
// defs.SIDECAR_TTS_AUDIO_MAX_BYTES)
const TTS_AUDIO_MAX_BYTES: usize = 8 * 1024 * 1024;
// a TTS session never outlives this: it is the drain long-poll's internal cap and
// the player worker's own backstop, aligned with the plugin's 300s "tts" ladder
// arm so neither side gives up first
const TTS_SESSION_MAX_SECS: u64 = 300;
// /tts/stop answers bounded SLICES, not one session-long poll: the shell caps any
// noctalia.http request at 30s hard (the plugin's timeout_ms is ignored), so a
// 300s poll is killed mid-drain and the plugin reads "stop: no answer". 25s per
// call leaves margin for loopback latency under that cap; the plugin re-issues
// from its response callback until an answer says done. Twin of
// defs.SIDECAR_TTS_STOP_SLICE_SECONDS.
const TTS_STOP_SLICE_SECS: u64 = 25;
// One push-to-talk recording is 16 kHz mono s16: ~32 KiB/s, so 300s of speech is
// under 10 MiB. 32 MiB bounds what a transcription request can read off disk while
// staying far above any recording the plugin will produce.
const STT_WAV_MAX_BYTES: usize = 32 * 1024 * 1024;
// A transcript is text: a few KB for a minute of speech. 256 KiB is the cap so a
// runaway body cannot grow the daemon, and truncation is reported by the reader.
const STT_REPLY_MAX_BYTES: usize = 256 * 1024;
// Live-mic budgets (stage 4b-2). These are TWINS of the old python bridge's
// watchdogs: the two tiers must give up at the same moments, or the same silence
// produces a different outcome depending on which one ran the session.
const STT_LIVE_EVENT_TIMEOUT_SECS: u64 = 20; // before `ready`: handshake budget
const STT_LIVE_SILENCE_SECS: u64 = 6; // after `ready`: no server event = silence
const STT_LIVE_SESSION_SECS: u64 = 180; // hard cap on one session
const STT_LIVE_DONE_SECS: u64 = 8; // wrap-up window before a partial done
// one input_audio.append carries this much audio: 100ms of s16le mono, the
// bridge's framing, so the server's VAD sees identical chunks on both tiers
const STT_LIVE_CHUNK_MS: u64 = 100;
// a subscriber that never drains must not grow the daemon: past this buffered
// bytes the session ends with an error instead of accumulating
const STT_LIVE_BUF_MAX: usize = 4 * 1024 * 1024;

// ===== stage 4b-2: live mic =====
// The daemon owns BOTH halves: pw-record --raw (headerless s16le straight into a
// pipe, so no AU/WAV sniffing was needed) is the capture child,
// and the realtime transcription websocket lives here too. Events are buffered in
// the exact JSON shapes the bridge printed on stdout, so the plugin's event
// handler is the same code on both tiers.

struct LiveState {
  gen: u64,
  // one pre-serialized JSON object per line, drained by the SSE subscriber
  events: Vec<String>,
  bytes: usize,
  finished: bool,
  stop: bool,
  abort: bool,
}

impl LiveState {
  fn new() -> Self {
    LiveState {
      gen: 0,
      events: Vec::new(),
      bytes: 0,
      finished: true,
      stop: false,
      abort: false,
    }
  }
  // a start always supersedes whatever was running (one voice at a time)
  fn begin(&mut self) -> u64 {
    self.gen += 1;
    self.events.clear();
    self.bytes = 0;
    self.finished = false;
    self.stop = false;
    self.abort = false;
    self.gen
  }
  fn push(&mut self, gen: u64, line: String) {
    if self.gen != gen || self.finished {
      return;
    }
    self.bytes += line.len();
    self.events.push(line);
    if self.bytes > STT_LIVE_BUF_MAX {
      self.events
        .push("{\"type\":\"error\",\"message\":\"event buffer overflow\"}".to_string());
      self.finished = true;
    }
  }
  fn finish(&mut self, gen: u64) {
    if self.gen == gen {
      self.finished = true;
    }
  }
  fn cancelled(&self, gen: u64) -> bool {
    self.gen != gen || self.abort
  }
  fn stop_requested(&self, gen: u64) -> bool {
    self.gen == gen && self.stop
  }
}

#[derive(Deserialize)]
struct SttLiveStartReq {
  url: String,
  #[serde(default)]
  model: String,
  #[serde(default)]
  language: String,
  #[serde(default, deserialize_with = "de_luau_vec")]
  bias: Vec<String>,
  #[serde(default)]
  sample_rate: u32,
  // pulse source name; empty means the default source
  #[serde(default)]
  mic_target: String,
}

#[derive(Serialize)]
struct SttLiveAck {
  ok: bool,
  #[serde(skip_serializing_if = "Option::is_none")]
  error: Option<&'static str>,
}

// What one provider websocket event means for the session. Kept separate from the
// socket loop so the mapping - the part that must stay identical to the old python
// bridge - is unit-tested instead of only exercised live.
#[derive(Default)]
struct MappedEvent {
  // the bridge's stdout line shapes: ready / delta / turn / done / error
  lines: Vec<serde_json::Value>,
  // session.created: the session fields freeze once audio starts, so the update
  // must go out before the first append
  send_update: bool,
  // turn.end (or the mic giving up): stop capture, close the input side
  finalize: bool,
  // transcription.done: the terminal event, with the final text
  done: Option<(String, String)>,
  error: Option<String>,
}

fn map_provider_event(raw: &str, acc: &mut String) -> MappedEvent {
  let mut out = MappedEvent::default();
  let Ok(value) = serde_json::from_str::<serde_json::Value>(raw) else {
    return out; // a frame we cannot read is not a session failure
  };
  let kind = value.get("type").and_then(|t| t.as_str()).unwrap_or("");
  match kind {
    "session.created" => out.send_update = true,
    "session.updated" => {
      out.lines.push(serde_json::json!({
        "type": "ready",
        "session": value.get("session").cloned().unwrap_or(serde_json::Value::Null),
      }));
    }
    "transcription.text.delta" => {
      let text = value
        .get("text")
        .or_else(|| value.get("delta"))
        .and_then(|t| t.as_str())
        .unwrap_or("");
      if !text.is_empty() {
        // deltas are append-only: forwarded as-is and accumulated for the
        // partial-done path, never re-assembled
        acc.push_str(text);
        out.lines
          .push(serde_json::json!({ "type": "delta", "text": text }));
      }
    }
    other if other.starts_with("turn.") => {
      let mut line = serde_json::json!({
        "type": "turn",
        "event": &other["turn.".len()..],
      });
      if let Some(reason) = value.get("end_reason") {
        line["end_reason"] = reason.clone();
      }
      out.finalize = other == "turn.end";
      out.lines.push(line);
    }
    "transcription.done" => {
      out.done = Some((
        value
          .get("text")
          .and_then(|t| t.as_str())
          .unwrap_or("")
          .to_string(),
        value
          .get("language")
          .and_then(|t| t.as_str())
          .unwrap_or("")
          .to_string(),
      ));
    }
    "error" => {
      let detail = value.get("error").unwrap_or(&value).to_string();
      out.error = Some(detail.chars().take(300).collect());
    }
    _ => {}
  }
  out
}

// The capture child: pw-record in RAW mode writes headerless s16le (no container
// to sniff, unlike the bridge's AU handling), arecord is the fallback. kill_on_drop
// so a cancelled session can never orphan a recorder.
fn stt_mic_argv(rate: u32, target: &str) -> Option<Vec<String>> {
  let rate = rate.to_string();
  if command_on_path("pw-record") {
    let mut argv = vec![
      "pw-record".to_string(),
      "--rate".to_string(),
      rate,
      "--channels".to_string(),
      "1".to_string(),
      "--format".to_string(),
      "s16".to_string(),
      "--raw".to_string(),
    ];
    if !target.is_empty() {
      argv.push("--target".to_string());
      argv.push(target.to_string());
    }
    argv.push("-".to_string());
    return Some(argv);
  }
  if command_on_path("arecord") {
    let mut argv = vec![
      "arecord".to_string(),
      "-f".to_string(),
      "S16_LE".to_string(),
      "-r".to_string(),
      rate,
      "-c".to_string(),
      "1".to_string(),
      "-t".to_string(),
      "raw".to_string(),
    ];
    if !target.is_empty() {
      argv.push("-D".to_string());
      argv.push(target.to_string());
    }
    argv.push("-".to_string());
    return Some(argv);
  }
  None
}

fn spawn_mic(rate: u32, target: &str) -> Result<tokio::process::Child, String> {
  let argv = stt_mic_argv(rate, target).ok_or_else(|| "no pw-record/arecord on PATH".to_string())?;
  let mut cmd = tokio::process::Command::new(&argv[0]);
  cmd
    .args(&argv[1..])
    .stdin(std::process::Stdio::null())
    .stdout(std::process::Stdio::piped())
    .stderr(std::process::Stdio::null())
    .kill_on_drop(true);
  cmd.spawn().map_err(|e| format!("mic failed to start: {}", e))
}

async fn push_live(state: &AppState, gen: u64, value: serde_json::Value) {
  let mut live = state.live.lock().await;
  live.push(gen, value.to_string());
}

// POST /stt/live/start: begin a session (its events land in the buffer the SSE
// feed drains). Answers as soon as the worker is spawned - the plugin then
// subscribes, so a slow handshake never blocks a callback.
async fn stt_live_start(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let raw = match read_capped_body(req.into_body(), BODY_SPLICE_MAX_BYTES).await {
    Some(raw) => raw,
    None => return bad_request("stt live body is not JSON"),
  };
  let ask: SttLiveStartReq = match serde_json::from_slice(&raw) {
    Ok(ask) => ask,
    Err(_) => return bad_request("stt live body is not JSON"),
  };
  let Ok(target) = reqwest::Url::parse(&ask.url) else {
    return bad_request("invalid url");
  };
  if !ws_target_allowed(&target) {
    return bad_request("url must be wss, or ws to 127.0.0.1/localhost");
  }
  if stt_mic_argv(16000, "").is_none() {
    return Json(SttLiveAck {
      ok: false,
      error: Some("no mic"),
    })
    .into_response();
  }
  let rate = if ask.sample_rate == 0 { 16000 } else { ask.sample_rate };
  let gen = {
    let mut live = state.live.lock().await;
    live.begin()
  };
  eprintln!("stt live session gen={} start model={}", gen, ask.model);
  tokio::spawn(stt_live_worker(state.clone(), gen, ask, rate));
  Json(SttLiveAck {
    ok: true,
    error: None,
  })
  .into_response()
}

// POST /stt/live/stop: wrap up like turn.end (stop capture, close the input side,
// wait for the final transcript). The events feed delivers `done`, so the plugin
// keeps reading instead of waiting on this call.
async fn stt_live_stop(State(state): State<AppState>, headers: HeaderMap) -> Response {
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let mut live = state.live.lock().await;
  if !live.finished {
    live.stop = true;
  }
  Json(SttLiveAck {
    ok: true,
    error: None,
  })
  .into_response()
}

// POST /stt/live/abort: kill the session now (barge-in, a superseding turn, the
// user closing the panel). Idempotent: the worker sees the flag on its next tick.
async fn stt_live_abort(State(state): State<AppState>, headers: HeaderMap) -> Response {
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let mut live = state.live.lock().await;
  live.abort = true;
  live.finished = true;
  eprintln!("stt live abort gen={}", live.gen);
  Json(SttLiveAck {
    ok: true,
    error: None,
  })
  .into_response()
}

// GET /stt/live/events: the SSE feed. One `data: <json>` line per bridge-shaped
// event, in order, ending when the session finishes - so the plugin's handler sees
// the same sequence the old python bridge used to print on stdout.
async fn stt_live_events(State(state): State<AppState>, headers: HeaderMap) -> Response {
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let feed = (state.live.clone(), 0usize, Instant::now());
  let body = axum::body::Body::from_stream(futures_util::stream::unfold(
    feed,
    |(live, offset, started)| async move {
      loop {
        {
          let guard = live.lock().await;
          if offset < guard.events.len() {
            let line = guard.events[offset].clone();
            drop(guard);
            let frame = format!("data: {}

", line);
            return Some((
              Ok::<Bytes, std::io::Error>(Bytes::from(frame)),
              (live, offset + 1, started),
            ));
          }
          if guard.finished {
            return None;
          }
        }
        // the session cap plus the wrap-up window plus slack: a stuck worker can
        // never pin this response forever
        if started.elapsed() > Duration::from_secs(STT_LIVE_SESSION_SECS + STT_LIVE_DONE_SECS + 15)
        {
          return None;
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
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

async fn stt_live_worker(state: AppState, gen: u64, ask: SttLiveStartReq, rate: u32) {
  let outcome = stt_live_run(&state, gen, &ask, rate).await;
  if let Err(message) = outcome {
    let live = state.live.lock().await;
    if !live.cancelled(gen) {
      drop(live);
      push_live(&state, gen, serde_json::json!({"type": "error", "message": message})).await;
    }
  }
  state.live.lock().await.finish(gen);
  eprintln!("stt live session gen={} ended", gen);
}

async fn stt_live_run(
  state: &AppState,
  gen: u64,
  ask: &SttLiveStartReq,
  rate: u32,
) -> Result<(), String> {
  let url = reqwest::Url::parse(&ask.url).map_err(|_| "invalid url".to_string())?;
  let host = url.host_str().unwrap_or("").to_ascii_lowercase();
  if host.is_empty() {
    return Err("url has no host".to_string());
  }
  let port = url.port_or_known_default().unwrap_or(443);
  // v4 only: this machine has no IPv6 egress, so a v6-first resolve would burn
  // the handshake budget on a connect that can never succeed
  let addr = tokio::net::lookup_host((host.as_str(), port))
    .await
    .map_err(|e| format!("resolve {}: {}", host, e))?
    .find(|addr| addr.is_ipv4())
    .ok_or_else(|| format!("no IPv4 address for {}", host))?;

  // the provider key rides the SAME keys.json injection as /egress: the plugin
  // never hands a provider credential to the loopback socket
  let mut request = ask
    .url
    .as_str()
    .into_client_request()
    .map_err(|e| format!("request: {}", e))?;
  let keys = read_keys(&state.dir);
  if let Some(spec) = keys.get(&host) {
    if spec.scheme == "bearer" {
      match HeaderValue::from_str(&format!("Bearer {}", spec.key)) {
        Ok(value) => {
          request.headers_mut().insert(header::AUTHORIZATION, value);
        }
        Err(_) => return Err("unusable key value".to_string()),
      }
    }
  }

  let tcp = tokio::net::TcpStream::connect(addr)
    .await
    .map_err(|e| format!("connect {}: {}", host, e))?;
  let _ = tcp.set_nodelay(true);
  let mut roots = tokio_rustls::rustls::RootCertStore::empty();
  roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
  let config = tokio_rustls::rustls::ClientConfig::builder()
    .with_root_certificates(roots)
    .with_no_client_auth();
  let connector = tokio_rustls::TlsConnector::from(std::sync::Arc::new(config));
  let server_name = tokio_rustls::rustls::pki_types::ServerName::try_from(host.clone())
    .map_err(|_| "bad server name".to_string())?;
  let tls = connector
    .connect(server_name, tcp)
    .await
    .map_err(|e| format!("tls: {}", e))?;
  let (mut ws, _resp) = tokio_tungstenite::client_async_with_config(request, tls, None)
    .await
    .map_err(|e| format!("websocket handshake: {}", e))?;

  let mut mic = spawn_mic(rate, &ask.mic_target)?;
  let mut pipe = mic
    .stdout
    .take()
    .ok_or_else(|| "mic produced no pipe".to_string())?;
  let want_bytes = (rate as u64 * 2 * STT_LIVE_CHUNK_MS / 1000).max(320) as usize;

  let started = Instant::now();
  let mut last_event = Instant::now();
  let mut ready = false;
  let mut created = false;
  let mut sent_end = false;
  let mut wrapping = false;
  let mut wrap_deadline: Option<Instant> = None;
  let mut acc = String::new();
  let mut terminal: Option<Result<(), String>> = None;

  loop {
    if state.live.lock().await.cancelled(gen) {
      let _ = mic.start_kill();
      return Ok(());
    }
    let now = Instant::now();
    if !wrapping {
      let budget = if ready {
        STT_LIVE_SILENCE_SECS
      } else {
        STT_LIVE_EVENT_TIMEOUT_SECS
      };
      let silent = now.duration_since(last_event).as_secs() >= budget;
      let expired = now.duration_since(started).as_secs() >= STT_LIVE_SESSION_SECS;
      let stop = state.live.lock().await.stop_requested(gen);
      if silent || expired || stop {
        // finalize exactly as turn.end does: stop the mic, close the input side so
        // the server runs turn detection and answers with the final transcript
        let _ = mic.start_kill();
        if !sent_end {
          sent_end = true;
          let msg = serde_json::json!({"type": "input_audio.end"}).to_string();
          let _ = ws.send(Message::Text(msg.into())).await;
        }
        wrapping = true;
        wrap_deadline = Some(now + Duration::from_secs(STT_LIVE_DONE_SECS));
      }
    }
    if wrapping {
      if let Some(deadline) = wrap_deadline {
        if now >= deadline {
          // no transcription.done in time: deliver the streamed-so-far text as a
          // partial done, so the plugin keeps ONE delivery path
          push_live(
            state,
            gen,
            serde_json::json!({"type": "done", "text": acc, "language": "", "partial": true}),
          )
          .await;
          let _ = mic.start_kill();
          return Ok(());
        }
      }
    }

    let want_mic = ready && !sent_end && terminal.is_none();
    tokio::select! {
      biased;
      message = ws.next() => {
        match message {
          None => {
            terminal = Some(Err("server closed the websocket".to_string()));
            break;
          }
          Some(Err(e)) => {
            terminal = Some(Err(format!("websocket: {}", e)));
            break;
          }
          Some(Ok(Message::Text(text))) => {
            last_event = Instant::now();
            let mapped = map_provider_event(text.as_str(), &mut acc);
            if mapped.send_update && !created {
              created = true;
              // session fields freeze once audio starts: this must precede the
              // first input_audio.append
              let mut session = serde_json::json!({
                "audio_format": {"encoding": "pcm_s16le", "sample_rate": rate},
                "turn_detection": {},
              });
              if !ask.language.is_empty() {
                session["language"] = serde_json::json!(ask.language);
              }
              if !ask.bias.is_empty() {
                session["context_bias"] = serde_json::json!(ask.bias);
              }
              let update = serde_json::json!({"type": "session.update", "session": session});
              if ws.send(Message::Text(update.to_string().into())).await.is_err() {
                terminal = Some(Err("websocket closed on session.update".to_string()));
                break;
              }
            }
            for line in mapped.lines {
              if line.get("type").and_then(|t| t.as_str()) == Some("ready") {
                ready = true;
              }
              push_live(state, gen, line).await;
            }
            if mapped.finalize && !wrapping {
              let _ = mic.start_kill();
              if !sent_end {
                sent_end = true;
                let msg = serde_json::json!({"type": "input_audio.end"}).to_string();
                let _ = ws.send(Message::Text(msg.into())).await;
              }
              wrapping = true;
              wrap_deadline = Some(Instant::now() + Duration::from_secs(STT_LIVE_DONE_SECS));
            }
            if let Some((text, language)) = mapped.done {
              push_live(
                state,
                gen,
                serde_json::json!({"type": "done", "text": text, "language": language, "partial": false}),
              )
              .await;
              terminal = Some(Ok(()));
              break;
            }
            if let Some(detail) = mapped.error {
              terminal = Some(Err(detail));
              break;
            }
          }
          Some(Ok(Message::Close(_))) => {
            terminal = Some(Err("server closed the websocket".to_string()));
            break;
          }
          Some(Ok(_)) => {}
        }
      }
      read = read_mic(&mut pipe, want_bytes), if want_mic => {
        match read {
          Some(pcm) => {
            let b64 = base64::engine::general_purpose::STANDARD.encode(&pcm);
            let msg = serde_json::json!({"type": "input_audio.append", "audio": b64}).to_string();
            if ws.send(Message::Text(msg.into())).await.is_err() {
              terminal = Some(Err("websocket closed on input_audio.append".to_string()));
              break;
            }
          }
          None => {
            // mic EOF (killed, or the device went away): close the input side and
            // wrap up like turn.end
            let _ = mic.start_kill();
            if !sent_end {
              sent_end = true;
              let msg = serde_json::json!({"type": "input_audio.end"}).to_string();
              let _ = ws.send(Message::Text(msg.into())).await;
            }
            wrapping = true;
            wrap_deadline = Some(Instant::now() + Duration::from_secs(STT_LIVE_DONE_SECS));
          }
        }
      }
      _ = tokio::time::sleep(Duration::from_millis(250)) => {}
    }
  }

  // never leave the recorder behind, whatever the exit path
  let _ = mic.start_kill();
  let _ = mic.wait().await;
  match terminal {
    Some(Err(detail)) => {
      let live = state.live.lock().await;
      let cancelled = live.cancelled(gen);
      drop(live);
      if !cancelled {
        push_live(state, gen, serde_json::json!({"type": "error", "message": detail})).await;
      }
      Ok(())
    }
    _ => Ok(()),
  }
}

async fn read_mic(pipe: &mut tokio::process::ChildStdout, want: usize) -> Option<Vec<u8>> {
  let mut buf = vec![0u8; want];
  let mut filled = 0usize;
  while filled < want {
    match pipe.read(&mut buf[filled..]).await {
      Ok(0) => return None,
      Ok(n) => filled += n,
      Err(_) => return None,
    }
  }
  Some(buf)
}

// ===== stage 4b-1: push-to-talk transcription =====
// the drain worker's poll interval: the queue is fed by parallel fetch tasks, so
// this is the worst-case delay before a freshly arrived chunk starts playing
// (~one pipe buffer ahead of the player, which is why it is not larger)
const TTS_POLL_MS: u64 = 15;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
// keep pooled connections warm across tool rounds, but shorter than any
// provider idle timeout so a recycled socket is never half-dead
const POOL_IDLE_TIMEOUT: Duration = Duration::from_secs(90);

#[derive(Clone)]
struct AppState {
  // never logged, never echoed: it only ever answers an Authorization compare
  token: String,
  // <plugin data dir>/sidecar, where keys.json lives
  dir: PathBuf,
  // the one TTS session (Esper is single-voice); Arc so AppState stays Clone
  tts: Arc<tokio::sync::Mutex<TtsState>>,
  // the one live-mic session and its event buffer (stage 4b-2)
  live: Arc<tokio::sync::Mutex<LiveState>>,
  // stage 5a: /fetch resolves hosts itself, so it keeps its own short-lived
  // DNS answers and one pooled client per resolved address set
  dns: Arc<tokio::sync::Mutex<DnsCache>>,
  hops: Arc<tokio::sync::Mutex<HopPool>>,
  // stage 6c: the daemon -> plugin event bus (one pre-serialized JSON object per
  // SSE data line) and the daemon-owned reminder clock
  events: Arc<EventsBus>,
  reminders: Arc<tokio::sync::Mutex<ReminderState>>,
  // the plugin's sqlite store (memory.db, search.db), daemon-side since
  // PROTOCOL 12 - replaced the python3 bridge in store.luau
  store: Arc<store::Store>,
  // PROTOCOL 13: async portal file-picker jobs (id -> result slot)
  pickers: Arc<tokio::sync::Mutex<HashMap<u64, Arc<tokio::sync::Mutex<Option<fs::PickResult>>>>>>,
  pick_seq: Arc<AtomicU64>,
}

// The daemon -> plugin event bus (stage 6c). A slow subscriber gets a resync
// line; reminders are re-delivered by /reminders/due, and the plugin's row
// deletion is the exactly-once guard, so a lost event is never a lost reminder.
struct EventsBus {
  tx: tokio::sync::broadcast::Sender<String>,
}

impl EventsBus {
  fn new() -> Self {
    let (tx, _) = tokio::sync::broadcast::channel(EVENTS_BUF);
    EventsBus { tx }
  }
  fn publish(&self, line: String) {
    let _ = self.tx.send(line); // zero subscribers is fine
  }
}

struct ReminderEntry {
  fire_at: u64,
  text: String,
}

// The daemon-owned reminder clock (stage 6c). The plugin full-syncs its
// reminders table on change (POST /reminders); the clock moves due entries to
// `fired` and publishes them on /events; GET /reminders/due drains `fired` as the
// poll backstop. The daemon only owns the CLOCK - the plugin's sweep stays the
// firing authority, and its delete-the-row-first order is what makes delivery
// exactly-once on the plugin side.
#[derive(Default)]
struct ReminderState {
  map: HashMap<String, ReminderEntry>,
  fired: Vec<(String, u64, String)>,
}

fn now_secs() -> u64 {
  std::time::SystemTime::now()
    .duration_since(std::time::UNIX_EPOCH)
    .map(|d| d.as_secs())
    .unwrap_or(0)
}

// Move every due entry to the fired buffer (capped at REMINDER_FIRED_MAX).
fn collect_due(st: &mut ReminderState, now: u64) {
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
const DNS_CACHE_TTL: Duration = Duration::from_secs(60);
// bounded so a long browsing session cannot grow the daemon
const DNS_CACHE_MAX: usize = 256;
const HOP_POOL_TTL: Duration = Duration::from_secs(90);
const HOP_POOL_MAX: usize = 32;
// one body's text is capped by the caller's maxchars param; this bounds the
// PARAM itself, since it decides how much the daemon parses and writes
const FETCH_MAXCHARS_MIN: usize = 1000;
const FETCH_MAXCHARS_MAX: usize = 262144;
// an extraction child (pdftotext) never outlives this
const EXTRACT_TIMEOUT_SECS: u64 = 30;

// ===== stage 5b: selection =====
// Chunk sizing, the batch cap and the delivery cap are POLICY the plugin owns, so
// every number arrives as a request param and these constants are only the sanity
// bands - a malformed request is refused, never silently turned into "no
// selection" (that would put the page back in the delivery callback unassembled).
const SELECT_CHUNK_MIN: usize = 100;
const SELECT_CHUNK_MAX: usize = 8000;
const SELECT_MAXCHUNKS_MIN: usize = 1;
const SELECT_MAXCHUNKS_MAX: usize = 256;
// twin of the plugin's EMBED_INPUT_MAX_CHARS: ONE embeddings input, in chars.
// Every chunk is far below it; the query is the only input that can hit it.
const EMBED_INPUT_MAX_CHARS: usize = 2000;
// The embeddings round trip of a whole chunk batch: one call, no retry ladder.
// Deliberately SHORTER than the plugin's selecting-hop watchdog
// (defs.SIDECAR_FETCH_BUDGET_SECONDS, 13s) plus the ~2s of hop+extract before it:
// a slow provider must degrade to "the head, truncated, selection unavailable"
// INSIDE the budget the plugin is waiting with, never outlive it - a hop the
// plugin gave up on costs a duplicate curl fetch for the same page.
const EMBED_TIMEOUT_SECS: u64 = 8;
// a 48-chunk batch is 1-2MB of vector JSON; the cap is generous and bounded so a
// hostile/broken endpoint cannot make the daemon hold an arbitrary body
const EMBED_RESPONSE_MAX_BYTES: usize = 32 * 1024 * 1024;

#[derive(Default)]
struct DnsCache {
  entries: HashMap<String, (Vec<IpAddr>, Instant)>,
}

#[derive(Default)]
struct HopPool {
  clients: HashMap<String, (reqwest::Client, Instant)>,
}

// One accepted-but-not-yet-played chunk. `pcm` holds the provider's wav bytes
// with the session gain already applied; the drain worker - not the fetch task -
// extracts the samples, because the session's rate/channels are fixed by the
// FIRST chunk in SEQ order, while fetches complete in arrival order.
struct ChunkEntry {
  pcm: Option<Vec<u8>>,
  failed: Option<String>,
}

// The TTS session: queue, session format, player child and the drain counters.
// The mutex is held only around state transitions, never across a write to the
// player pipe (a full pipe waits on the player, which is exactly when /tts/abort
// has to be able to answer instantly).
struct TtsState {
  active: bool,
  // bumped on every reset: a drain worker whose gen no longer matches exits
  gen: u64,
  player: Option<tokio::process::Child>,
  stdin: Option<tokio::process::ChildStdin>,
  next_seq_to_play: u64,
  chunks: HashMap<u64, ChunkEntry>,
  played: u64,
  failed_seqs: Vec<u64>,
  // fixed by the first chunk's wav header
  sample_rate: Option<u32>,
  channels: Option<u16>,
  // the ladder entry that was found on PATH when the session started
  player_name: String,
  // /tts/stop was called: the queue may finish (until then an empty queue just
  // means the reply is still streaming in)
  stopping: bool,
  // when the CURRENT stop chain issued its first slice. The chain is polled in
  // bounded slices, so the 300s overall cap has to be measured from here and not
  // from the call that happens to be waiting (twin of the plugin's
  // SIDECAR_TTS_STOP_BUDGET_SECONDS).
  stop_started: Option<Instant>,
  // the drain worker finished the queue and the player exited
  drained: bool,
}

impl TtsState {
  fn new() -> Self {
    TtsState {
      active: false,
      gen: 0,
      player: None,
      stdin: None,
      next_seq_to_play: 1,
      chunks: HashMap::new(),
      played: 0,
      failed_seqs: Vec::new(),
      sample_rate: None,
      channels: None,
      player_name: String::new(),
      stopping: false,
      stop_started: None,
      drained: true,
    }
  }

  // Drop every bit of session state and hand the player child back. The caller
  // kills it: killing is an await and must not happen under the lock. Dropping
  // the stdin handle closes the pipe, so the player also sees EOF on its own.
  fn take_session(&mut self) -> Option<tokio::process::Child> {
    self.active = false;
    self.gen += 1;
    self.stdin = None;
    self.chunks.clear();
    self.next_seq_to_play = 1;
    self.played = 0;
    self.failed_seqs.clear();
    self.sample_rate = None;
    self.channels = None;
    self.player_name.clear();
    self.stopping = false;
    self.stop_started = None;
    self.drained = true;
    self.player.take()
  }
}

#[derive(Serialize)]
struct VersionBody {
  name: &'static str,
  version: &'static str,
  protocol: u32,
}

fn die(msg: String) -> ! {
  eprintln!("esper-sidecar: {}", msg);
  std::process::exit(1);
}

// 0600 so no other local user can read the token or the port
fn write_private(path: &Path, data: &str) -> std::io::Result<()> {
  let mut file = std::fs::OpenOptions::new()
    .write(true)
    .create(true)
    .truncate(true)
    .mode(0o600)
    .open(path)?;
  file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
  file.write_all(data.as_bytes())
}

// Custody: a token written by an earlier run is reused, so a sidecar restart
// does not invalidate the copy the plugin already read.
fn read_or_create_token(dir: &Path) -> String {
  let path = dir.join(TOKEN_FILE);
  if let Ok(raw) = std::fs::read_to_string(&path) {
    let token = raw.trim().to_string();
    if !token.is_empty() {
      return token;
    }
  }
  // no rand crate: 16 bytes of /dev/urandom hex-encoded is the token
  let mut bytes = [0u8; 16];
  let mut urandom = std::fs::File::open("/dev/urandom")
    .unwrap_or_else(|e| die(format!("cannot open /dev/urandom: {}", e)));
  std::io::Read::read_exact(&mut urandom, &mut bytes)
    .unwrap_or_else(|e| die(format!("cannot read /dev/urandom: {}", e)));
  let mut token = String::with_capacity(32);
  for byte in bytes.iter() {
    token.push_str(&format!("{:02x}", byte));
  }
  write_private(&path, &token).unwrap_or_else(|e| {
    die(format!("cannot write {}: {}", path.display(), e))
  });
  token
}

// One provider client for the life of the process: connection pooling is the
// whole point (La Plateforme over keepalive + HTTP/2 via rustls ALPN).
// connect_timeout only - no read or total timeout, because Esper's own idle
// watchdog owns stream death and the plugin drops the loopback connection,
// which drops this handle. A relay read timeout would cut a long reasoning
// stream that the provider is still legitimately filling.
static EGRESS_CLIENT: OnceLock<reqwest::Client> = OnceLock::new();

fn egress_client() -> &'static reqwest::Client {
  EGRESS_CLIENT.get_or_init(|| {
    reqwest::Client::builder()
      .connect_timeout(CONNECT_TIMEOUT)
      .pool_idle_timeout(POOL_IDLE_TIMEOUT)
      // a redirect is a NEW target: the same https / loopback-http gate applies,
      // otherwise a 30x would walk the daemon off the validated scheme
      .redirect(reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 10 || !target_is_allowed(attempt.url()) {
          attempt.stop()
        } else {
          attempt.follow()
        }
      }))
      .build()
      .unwrap_or_else(|e| die(format!("cannot build the egress client: {}", e)))
  })
}

pub(crate) fn authorized(token: &str, headers: &HeaderMap) -> bool {
  let expected = format!("Bearer {}", token);
  headers
    .get(header::AUTHORIZATION)
    .and_then(|value| value.to_str().ok())
    .map(|value| value == expected)
    .unwrap_or(false)
}

async fn version(State(state): State<AppState>, headers: HeaderMap) -> Response {
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  Json(VersionBody {
    name: "esper-sidecar",
    version: env!("CARGO_PKG_VERSION"),
    protocol: PROTOCOL,
  })
  .into_response()
}

// One host's provider credential plus HOW it rides the request. The plugin
// writes this shape (defs.SIDECAR_PROVIDER_AUTH): "bearer" for the chat endpoint,
// "header:<NAME>" for Brave/Exa, "body" for Tavily (the key is a JSON field).
#[derive(Deserialize)]
struct KeySpec {
  key: String,
  scheme: String,
}

// host -> key spec. Read per request on purpose: the plugin rewrites the file
// when the user changes a key, and a cached copy would outlive that edit.
fn read_keys(dir: &Path) -> HashMap<String, KeySpec> {
  let path = dir.join(KEYS_FILE);
  let raw = match std::fs::read_to_string(&path) {
    Ok(raw) => raw,
    // not written yet (no key configured): nothing to inject, not an error
    Err(_) => return HashMap::new(),
  };
  let parsed: serde_json::Value = match serde_json::from_str(&raw) {
    Ok(value) => value,
    Err(_) => {
      // never echo the file or the parse position: it holds provider keys
      eprintln!("esper-sidecar: keys.json is malformed - ignoring it");
      return HashMap::new();
    }
  };
  let Some(entries) = parsed.as_object() else {
    eprintln!("esper-sidecar: keys.json is malformed - ignoring it");
    return HashMap::new();
  };
  let mut map = HashMap::new();
  for (host, value) in entries {
    // A plain-string value is the 0.2.0 flat format. It is NOT read as a bearer
    // key: a plugin old enough to write that shape also probes a lower protocol
    // and refreshes this daemon, so there is no in-place compat shim.
    match serde_json::from_value::<KeySpec>(value.clone()) {
      Ok(spec) => {
        map.insert(host.clone(), spec);
      }
      Err(_) => eprintln!(
        "esper-sidecar: keys.json entry for {} has no key/scheme - ignored",
        host
      ),
    }
  }
  map
}

// "header:<NAME>" -> the header name, or None when it must not be injected. The
// name comes from the keys file, but a stray character could inject a malformed
// or hop-by-hop header, so the charset is enforced here; `authorization` is
// refused outright so provider auth keeps exactly one source on this path.
fn key_header_name(name: &str) -> Option<HeaderName> {
  if name.is_empty() || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
    return None;
  }
  if name.eq_ignore_ascii_case("authorization") {
    return None;
  }
  HeaderName::from_bytes(name.as_bytes()).ok()
}

// Top-level "api_key" injection for a provider that takes its key as a JSON body
// field: the plugin sends the body WITHOUT the key, this puts it back. None on
// invalid JSON or a non-object root.
fn splice_api_key(raw: &[u8], key: &str) -> Option<Vec<u8>> {
  let mut value: serde_json::Value = serde_json::from_slice(raw).ok()?;
  value
    .as_object_mut()?
    .insert("api_key".to_string(), serde_json::Value::String(key.to_string()));
  serde_json::to_vec(&value).ok()
}

// Read at most cap bytes of the loopback request body. The only buffered read on
// the relay path, and only for a body that has to be rewritten; a body over the
// cap is refused rather than truncated.
pub(crate) async fn read_capped_body(mut body: axum::body::Body, cap: usize) -> Option<Vec<u8>> {
  let mut buf: Vec<u8> = Vec::with_capacity(1024);
  loop {
    let frame = std::future::poll_fn(|cx| Pin::new(&mut body).poll_frame(cx)).await;
    match frame {
      Some(Ok(frame)) => {
        if let Ok(data) = frame.into_data() {
          if buf.len() + data.len() > cap {
            return None;
          }
          buf.extend_from_slice(&data);
        }
      }
      Some(Err(_)) => return None,
      None => break,
    }
  }
  Some(buf)
}

// The shell's noctalia.json.encode picks array vs object by lua_objlen, and an
// EMPTY Lua table has length 0, so it encodes as "{}" - an empty plugin-side
// list therefore arrives as a JSON OBJECT. Vec fields on relay request bodies
// accept that as an empty list instead of failing the whole body parse (which
// surfaces plugin-side as a bare "body is not JSON" 400). A non-empty object
// is still a type error.
pub(crate) fn de_luau_vec<'de, T, D>(deserializer: D) -> Result<Vec<T>, D::Error>
where
  T: serde::de::DeserializeOwned,
  D: serde::Deserializer<'de>,
{
  match serde_json::Value::deserialize(deserializer)? {
    serde_json::Value::Array(items) => {
      serde_json::from_value(serde_json::Value::Array(items)).map_err(serde::de::Error::custom)
    }
    serde_json::Value::Object(map) if map.is_empty() => Ok(Vec::new()),
    other => Err(serde::de::Error::custom(format!(
      "expected a JSON array, got {}",
      other
    ))),
  }
}

// Query string of the loopback request, percent-decoded. Parsed through Url so
// the decoding rules are the url crate's, not a hand-rolled unescape.
fn query_pairs(uri: &axum::http::Uri) -> Vec<(String, String)> {
  let path_and_query = uri.path_and_query().map(|pq| pq.as_str()).unwrap_or("/");
  match reqwest::Url::parse(&format!("http://127.0.0.1{}", path_and_query)) {
    Ok(url) => url.query_pairs().into_owned().collect(),
    Err(_) => Vec::new(),
  }
}

// https everywhere, plaintext http ONLY to the loopback. Anything else (ftp,
// file, ws, a plaintext http host off-box) is refused: the daemon must never
// become an arbitrary-egress proxy for whoever can read the token file.
fn target_is_allowed(url: &reqwest::Url) -> bool {
  match url.scheme() {
    "https" => url.host_str().map(|host| !host.is_empty()).unwrap_or(false),
    "http" => matches!(url.host_str(), Some("127.0.0.1") | Some("localhost")),
    _ => false,
  }
}

// egress <method> <host> -> <status> (envelope=N): host only, never the query
// string, never a header, never the provider key.
fn log_egress(method: &Method, host: &str, status: u16, envelope: bool) {
  eprintln!(
    "egress {} {} -> {} (envelope={})",
    method.as_str(),
    host,
    status,
    if envelope { 1 } else { 0 }
  );
}

// The plugin's resolver output, as it arrives in the pins query param. ANY
// invalid entry refuses the whole call: a partially pinned hop would silently
// fall back to the system resolver for the remaining addresses, which is exactly
// the rebinding hole the pin list exists to close.
fn parse_pins(s: &str) -> Option<Vec<IpAddr>> {
  let mut pins: Vec<IpAddr> = Vec::new();
  for part in s.split(',') {
    match part.trim().parse::<IpAddr>() {
      Ok(ip) => pins.push(ip),
      Err(_) => return None,
    }
  }
  if pins.is_empty() {
    return None;
  }
  Some(pins)
}

// Public = globally routable. Everything the plugin's isPublicIp refuses is
// refused again here, so the pin list is a backstop that does not depend on who
// produced it (a caller with a valid token still cannot point the daemon at
// loopback/RFC1918/link-local space).
fn ip_is_public(ip: IpAddr) -> bool {
  match ip {
    IpAddr::V4(v4) => {
      let o = v4.octets();
      !(v4.is_unspecified()
        || v4.is_loopback()
        || v4.is_private()
        || v4.is_link_local()
        || v4.is_broadcast()
        || v4.is_documentation()
        || v4.is_multicast()
        // CGNAT, IETF assignments, benchmarking and the reserved 240/4 tail -
        // none of them is a page a user meant to fetch
        || (o[0] == 100 && (64..=127).contains(&o[1]))
        || (o[0] == 192 && o[1] == 0 && (o[2] == 0 || o[2] == 2))
        || (o[0] == 198 && (o[1] == 18 || o[1] == 19))
        || o[0] >= 240)
    }
    IpAddr::V6(v6) => {
      // ::ffff:a.b.c.d reaches IPv4 space, so it is judged as that v4 address
      if let Some(v4) = v6.to_ipv4_mapped() {
        return ip_is_public(IpAddr::V4(v4));
      }
      let seg0 = v6.segments()[0];
      !(v6.is_unspecified()
        || v6.is_loopback()
        || v6.is_multicast()
        || (seg0 & 0xfe00) == 0xfc00 // ULA fc00::/7
        || (seg0 & 0xffc0) == 0xfe80) // link-local fe80::/10
    }
  }
}

fn pins_all_public(pins: &[IpAddr]) -> bool {
  !pins.is_empty() && pins.iter().all(|ip| ip_is_public(*ip))
}

// hop bodies land in the plugin data dir ROOT, not next to keys.json: that root
// is where the plugin's periodic and boot temp sweeps look for hop-*.tmp, so a
// body abandoned by a killed callback still gets swept. The plugin never supplies
// a path - the name is generated here - so there is no path input to traverse.
// A /egress body file must be a BARE name in the plugin data dir ROOT: no
// separator, no traversal, no dot-leading name. The daemon opens exactly
// <data dir>/<name>, so a caller cannot point it at an arbitrary path.
// <plugin data dir> itself: the sidecar dir's parent. Bodies and the plugin's
// temp sweeps all live at this level.
pub(crate) fn sidecar_root(sidecar_dir: &Path) -> PathBuf {
  match sidecar_dir.parent() {
    Some(parent) if !parent.as_os_str().is_empty() => parent.to_path_buf(),
    _ => sidecar_dir.to_path_buf(),
  }
}

fn body_file_path(sidecar_dir: &Path, name: &str) -> Option<PathBuf> {
  if name.is_empty() || name.len() > 128 || name.starts_with('.') || name.contains("..") {
    return None;
  }
  if !name
    .bytes()
    .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-' || b == b'_')
  {
    return None;
  }
  Some(sidecar_root(sidecar_dir).join(name))
}

fn hop_body_path(sidecar_dir: &Path) -> PathBuf {
  static HOP_SEQ: AtomicU64 = AtomicU64::new(1);
  let root = sidecar_root(sidecar_dir);
  let stamp = std::time::SystemTime::now()
    .duration_since(std::time::UNIX_EPOCH)
    .map(|elapsed| elapsed.as_millis())
    .unwrap_or(0);
  let seq = HOP_SEQ.fetch_add(1, Ordering::Relaxed);
  root.join(format!("hop-{}-{}.tmp", stamp, seq))
}

pub(crate) fn bad_request(msg: &str) -> Response {
  (StatusCode::BAD_REQUEST, format!("{}\n", msg)).into_response()
}

// The in-band replacement for a provider >= 400 (and for a transport failure,
// status 0). The plugin's streaming path cannot see a 4xx body on this shell,
// so the relay always answers 200 and puts the failure inside one SSE event.
fn relay_error_response(status: u16, body: &str) -> Response {
  let escaped = serde_json::to_string(body).unwrap_or_else(|_| "\"\"".to_string());
  let event = format!(
    "data: {{\"relay_error\":{{\"status\":{},\"body\":{}}}}}\n\n",
    status, escaped
  );
  (StatusCode::OK, [(header::CONTENT_TYPE, "text/event-stream")], event).into_response()
}

// Read at most `cap` bytes of a response body and drop the rest with the
// response: a huge provider body never lands in memory whole. The second value
// reports whether the cap trimmed anything.
async fn read_capped_response(mut resp: reqwest::Response, cap: usize) -> (String, bool) {
  let mut buf: Vec<u8> = Vec::with_capacity(1024);
  let mut trimmed = false;
  loop {
    match resp.chunk().await {
      Ok(Some(chunk)) => {
        if buf.len() + chunk.len() > cap {
          let room = cap - buf.len();
          buf.extend_from_slice(&chunk[..room]);
          trimmed = true;
          break;
        }
        buf.extend_from_slice(&chunk);
      }
      Ok(None) => break,
      // keep what already arrived: the plugin still gets the provider status
      Err(_) => break,
    }
  }
  (String::from_utf8_lossy(&buf).into_owned(), trimmed)
}

// Read at most RELAY_ERROR_MAX_BYTES of an error body.
async fn read_capped_error(resp: reqwest::Response) -> (String, bool) {
  read_capped_response(resp, RELAY_ERROR_MAX_BYTES).await
}

// Response relay: provider status (or 200 under the envelope) + provider
// Content-Type + the body streamed through, never buffered.
fn stream_response(resp: reqwest::Response, status: StatusCode) -> Response {
  let content_type = resp.headers().get(header::CONTENT_TYPE).cloned();
  let mut response = Response::new(axum::body::Body::from_stream(resp.bytes_stream()));
  *response.status_mut() = status;
  if let Some(value) = content_type {
    response.headers_mut().insert(header::CONTENT_TYPE, value);
  }
  response
}

// The plugin's shell exposes no response headers to a callback, so a hop answers
// HTTP 200 with this small metadata envelope instead: status/location/
// content-type of the target, plus where the body was streamed to. The body
// itself never travels through the loopback call (a multi-MB string in a 25ms-CPU
// callback is the anti-pattern this design exists to avoid).
#[derive(Serialize)]
struct HopEnvelope {
  status: u16,
  location: String,
  content_type: String,
  path: String,
  size: u64,
  truncated: bool,
  // present only when the daemon could not produce a body at all (transport or
  // local write failure): the plugin then downgrades to its curl tier
  #[serde(skip_serializing_if = "Option::is_none")]
  error: Option<String>,
}

fn hop_failed(detail: String) -> Response {
  let body = HopEnvelope {
    status: 0,
    location: String::new(),
    content_type: String::new(),
    path: String::new(),
    size: 0,
    truncated: false,
    error: Some(detail),
  };
  (StatusCode::OK, Json(body)).into_response()
}

fn header_text(headers: &HeaderMap, name: header::HeaderName) -> String {
  headers
    .get(&name)
    .and_then(|value| value.to_str().ok())
    .unwrap_or("")
    .to_string()
}

// Stream one hop body to disk. Chunk by chunk, never buffered whole (buffering a
// body here is the guard the workflow greps for): a page can be megabytes and the
// daemon must not hold it. A read error keeps what already arrived - the plugin
// still gets a usable status + partial body.
async fn write_hop_body(
  mut resp: reqwest::Response,
  path: &Path,
) -> std::io::Result<(u64, bool)> {
  use tokio::io::AsyncWriteExt;
  let mut file = tokio::fs::File::create(path).await?;
  let mut size: u64 = 0;
  let mut truncated = false;
  loop {
    match resp.chunk().await {
      Ok(Some(chunk)) => {
        let room = HOP_BODY_MAX_BYTES.saturating_sub(size as usize);
        if chunk.len() > room {
          file.write_all(&chunk[..room]).await?;
          size += room as u64;
          truncated = true;
          break;
        }
        file.write_all(&chunk).await?;
        size += chunk.len() as u64;
      }
      Ok(None) => break,
      Err(_) => break,
    }
  }
  file.flush().await?;
  Ok((size, truncated))
}

// The hop journal line. Host only - never the query string, never a header,
// never a key. `ms` is the discriminator for the residual web_fetch latency
// flavours: a plugin-side watchdog fire together with a small ms proves the
// request sat in the plugin, while a big ms proves the hop itself was slow.
fn hop_log_line(host: &str, status: u16, bytes: u64, ms: u128) -> String {
  format!(
    "egress hop GET {} -> {} (bytes={}, ms={})",
    host, status, bytes, ms
  )
}

// One web_fetch hop. The plugin has already resolved the host, checked every
// address public and ordered them v4-first; the only thing this side does with
// that is pin them for the connection (no system resolver involved) and refuse
// anything non-public again.
//
// The client is built PER REQUEST, unlike the pooled provider client: a hop has
// to disable redirect following (a 30x must come back to the plugin, which
// re-validates the next target before connecting) and it carries its own resolve
// overrides, both of which are client-level settings. Pool reuse is worthless
// here anyway - every hop is a one-shot to an arbitrary host.
async fn hop_egress(
  state: &AppState,
  target: reqwest::Url,
  pins_raw: &str,
  headers: &HeaderMap,
) -> Response {
  let host = target.host_str().unwrap_or("").to_ascii_lowercase();
  let started = Instant::now();
  let Some(pins) = parse_pins(pins_raw) else {
    return bad_request("hop pins are not an IP list");
  };
  if !pins_all_public(&pins) {
    return bad_request("hop pins include a non-public address");
  }
  let port = target.port_or_known_default().unwrap_or(443);
  let addrs: Vec<SocketAddr> = pins
    .iter()
    .map(|ip| SocketAddr::new(*ip, port))
    .collect();
  let client = match reqwest::Client::builder()
    .connect_timeout(CONNECT_TIMEOUT)
    .redirect(reqwest::redirect::Policy::none())
    .resolve_to_addrs(&host, &addrs)
    .build()
  {
    Ok(client) => client,
    Err(e) => {
      eprintln!("{}", hop_log_line(&host, 0, 0, started.elapsed().as_millis()));
      return hop_failed(format!("hop client: {}", e));
    }
  };

  // NO keys.json lookup and no key injection on this path, ever: a hop fetches an
  // arbitrary PAGE, so a provider key injected for that host would be handed to
  // whatever content comes back (and to the model). The forwarded set is the
  // provider allowlist plus Accept-Language, which fetch hops send.
  // The request URL is kept for resolving a Location below, so send a clone.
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
      // without_url(): the Display form carries the target URL (and its query)
      eprintln!("{}", hop_log_line(&host, 0, 0, started.elapsed().as_millis()));
      return hop_failed(format!("hop transport error: {}", e.without_url()));
    }
  };

  let status = resp.status().as_u16();
  // A 3xx Location is frequently RELATIVE ("/login"), while the curl tier's
  // %{redirect_url} - the second field handleHop reads - is always absolute. The
  // plugin re-validates whatever it receives as a full URL, so resolve it here
  // against the request URL. Resolving is NOT following: nothing else is fetched
  // and the plugin still decides where the next hop goes.
  let location = match header_text(resp.headers(), header::LOCATION) {
    raw if raw.is_empty() => raw,
    raw => request_url.join(&raw).map(|url| url.to_string()).unwrap_or(raw),
  };
  let content_type = header_text(resp.headers(), header::CONTENT_TYPE);
  let path = hop_body_path(&state.dir);
  let (size, truncated) = match write_hop_body(resp, &path).await {
    Ok(measured) => measured,
    Err(e) => {
      let _ = std::fs::remove_file(&path);
      eprintln!("{}", hop_log_line(&host, 0, 0, started.elapsed().as_millis()));
      return hop_failed(format!("hop body write: {}", e));
    }
  };
  eprintln!(
    "{}",
    hop_log_line(&host, status, size, started.elapsed().as_millis())
  );

  let body = HopEnvelope {
    status,
    location,
    content_type,
    path: path.to_string_lossy().into_owned(),
    size,
    truncated,
    error: None,
  };
  (StatusCode::OK, Json(body)).into_response()
}

// ===== stage 5a: /fetch, one daemon call per web_fetch hop =====
//
// The plugin hands over a URL and nothing else. The daemon resolves the host
// itself (refusing any answer that is not globally routable - the same gate the
// plugin's isPublicIp applies, repeated here so a page fetch can never reach
// private space), reuses a pooled client per resolved address set, fetches with
// redirect following OFF so every 30x still returns to the plugin for
// re-validation, and EXTRACTS the body to text by content type. The plugin keeps
// every policy decision: URL shape, hop chaining, the chain deadline, the output
// cap and the untrusted wrapping.
//
// The text leaves the daemon as a FILE, not as a loopback string: the plugin
// then reads it exactly as it read a hop body, so no page ever becomes a big
// Luau string inside a 25ms-CPU callback.

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
enum FetchBucket {
  Html,
  Pdf,
  Text,
  Binary,
}

impl FetchBucket {
  fn name(self) -> &'static str {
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
fn fetch_bucket(content_type: &str) -> FetchBucket {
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
fn order_addrs(mut addrs: Vec<IpAddr>) -> Vec<IpAddr> {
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
struct FetchEnvelope {
  status: u16,
  location: String,
  content_type: String,
  bucket: &'static str,
  // where the extracted (or, with query=, the SELECTED) text was written; empty
  // when there is no text
  path: String,
  // the page's extracted char count, NOT the delivered length: it is what the
  // plugin's "[selected from a N-char page]" note reports
  chars: usize,
  truncated: bool,
  ms: u128,
  // the selection report (stage 5b). All false/0 when no query= was asked for.
  selected: bool,
  chunks: usize,
  picked: usize,
  capped: bool,
  // machine-readable failure for the plugin to turn into prose, never shown raw
  #[serde(skip_serializing_if = "Option::is_none")]
  error_code: Option<String>,
  #[serde(skip_serializing_if = "Option::is_none")]
  error: Option<String>,
  // set when selection was ASKED FOR and could not run (no key, embed http error,
  // unusable vectors). The text is then the head truncated to the plugin's cap, and
  // the plugin says so instead of implying the excerpts were chosen.
  #[serde(skip_serializing_if = "Option::is_none")]
  select_error: Option<String>,
}

// What selection did, in the daemon's own vocabulary (the plugin phrases it).
#[derive(Default, Clone)]
struct SelectReport {
  selected: bool,
  chunks: usize,
  picked: usize,
  capped: bool,
  // machine code, e.g. "nokey" / "embed" / "veto"; never a message
  error: Option<String>,
}

impl SelectReport {
  // "12/48 capped" for the journal line, "skip:fits" when there was nothing to
  // choose, "failed:nokey" when the batch could not run. The plugin gets the bare
  // code in select_error and phrases it itself.
  fn journal(&self) -> String {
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
  fn benign(&self) -> bool {
    matches!(self.error.as_deref(), Some("fits") | Some("single"))
  }
}

// The selection ask, already validated. Query text and sizes come from the
// plugin; the endpoint URL does too - but the KEY for that endpoint's host is
// looked up in keys.json exactly like every other relay, so a caller can never
// aim a provider key at a host of its choosing.
struct SelectArgs {
  query: String,
  // the plugin's delivery cap (defs.OUTPUT_MAX): the excerpts must fit it
  cap: usize,
  chunk: usize,
  overlap: usize,
  maxchunks: usize,
  embed_url: reqwest::Url,
  embed_host: String,
  embed_model: String,
}

// Chunk on CHAR boundaries. The plugin's Luau chunkText slices BYTES, so a
// multi-byte character could be split there; here a split would be invalid UTF-8,
// so this is char-based on purpose. The join is identical (one "\n" between
// chunks), and the delivered text never contained the boundary fragment anyway.
fn fetch_chunk_text(text: &str, size: usize, overlap: usize) -> Vec<String> {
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
fn cosine_similarity(a: &[f32], b: &[f32]) -> f64 {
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
fn select_excerpts(chunks: &[String], scores: &[f64], cap: usize) -> (String, usize) {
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
fn embed_client() -> &'static reqwest::Client {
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
async fn embed_post(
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
async fn embed_vectors(
  state: &AppState,
  sel: &SelectArgs,
  texts: &[String],
) -> Result<Vec<Vec<f32>>, (String, String)> {
  embed_post(state, &sel.embed_url, &sel.embed_host, &sel.embed_model, texts).await
}

// Embed, score, pick. Some(joined) with a selected report on success; None with the
// report's error set when nothing could be chosen - the caller then writes the
// extracted head, so the page is not lost, it just arrives truncated.
async fn select_text(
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
fn select_params(req_url: &axum::http::Uri) -> Result<Option<SelectArgs>, String> {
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

fn fetch_log_line(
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

fn fetch_envelope(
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
fn fetch_failed(host: &str, started: Instant, code: &str, detail: String) -> Response {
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
async fn resolve_host(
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
async fn hop_client(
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
async fn drain_body(mut resp: reqwest::Response) {
  while let Ok(Some(_)) = resp.chunk().await {}
}

// A dropped future deletes nothing: `let _ = tokio::fs::remove_file(..)` compiles,
// warns nothing, and leaves the file behind - which is exactly how a fetch temp
// file would survive its own request. Every quiet delete goes through here.
async fn remove_quietly(path: &Path) {
  let _ = tokio::fs::remove_file(path).await;
}

// hop-*.tmp* : the same glob the plugin's boot and periodic sweeps use, so the
// daemon and the plugin agree on what a daemon temp file is (both the hop body
// hop-<n>.tmp and the extracted text hop-<n>.tmp.txt match).
fn is_daemon_temp_name(name: &str) -> bool {
  name.starts_with("hop-") && name.contains(".tmp")
}

// One sweep pass over the plugin data dir root: delete daemon temp files older
// than min_age as of `now`. Returns how many were removed. `now` is a parameter
// so the unit test can age files without touching the filesystem clock.
async fn sweep_once(root: &Path, min_age: Duration, now: std::time::SystemTime) -> usize {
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
async fn sweep_daemon_temps(state: AppState) {
  tokio::time::sleep(Duration::from_secs(SWEEP_FIRST_DELAY_SECS)).await;
  loop {
    let removed = sweep_once(
      &sidecar_root(&state.dir),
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
async fn read_text_capped(path: &Path, byte_cap: usize) -> Result<String, String> {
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
async fn run_extractor(program: &str, args: &[String]) -> Result<(), String> {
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
async fn extract_fetch_text(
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
    async fn $name(State(state): State<AppState>, req: Request) -> Response {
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

// POST /store/run: the plugin's sqlite store (memory.db, search.db) daemon-side
// (PROTOCOL 12, replaces the python3 bridge). The request body is small JSON;
// write payloads ride as a bare file NAME that the daemon reads from the data
// dir root, so bulk data never crosses the loopback socket.
async fn store_run(State(state): State<AppState>, req: Request) -> Response {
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
  store::handle(&state.store, &raw).await
}

// GET /fetch?url=<https url>&maxchars=<n>. https only: unlike /egress there is no
// loopback tier, so this route can never be pointed at the daemon's own host.
async fn fetch(State(state): State<AppState>, req: Request) -> Response {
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
async fn impersonated_hop(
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

async fn fetch_hop(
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
fn relay_builder(method: &Method, target: reqwest::Url) -> reqwest::RequestBuilder {
  if *method == Method::DELETE {
    egress_client().delete(target)
  } else if *method == Method::GET {
    egress_client().get(target)
  } else {
    egress_client().post(target)
  }
}

// ONLY these cross the loopback. An Authorization header from the plugin is never
// copied through, so provider auth can only ever come from keys.json and the
// plugin can neither override it nor leak it via this socket.
fn forward_headers(builder: reqwest::RequestBuilder, headers: &HeaderMap) -> reqwest::RequestBuilder {
  let mut builder = builder;
  for name in [
    header::CONTENT_TYPE,
    header::ACCEPT,
    header::REFERER,
    header::USER_AGENT,
    HeaderName::from_static("x-respond-with"),
  ] {
    if let Some(value) = headers.get(&name) {
      builder = builder.header(name, value);
    }
  }
  builder
}

// The provider key for this host, injected per its keys.json scheme. "body" is
// NOT handled here: that key has to be spliced into the payload, which only the
// caller can do (and a GET has no body at all).
fn inject_host_key(
  builder: reqwest::RequestBuilder,
  host: &str,
  spec: Option<&KeySpec>,
) -> reqwest::RequestBuilder {
  let Some(spec) = spec else {
    return builder;
  };
  match spec.scheme.as_str() {
    "bearer" => builder.bearer_auth(&spec.key),
    "body" => builder,
    other => match other.strip_prefix("header:").and_then(key_header_name) {
      Some(name) => match HeaderValue::from_str(&spec.key) {
        Ok(value) => builder.header(name, value),
        Err(_) => {
          eprintln!("esper-sidecar: unusable key value for {} - no key injected", host);
          builder
        }
      },
      None => {
        eprintln!("esper-sidecar: unknown key scheme for {} - no key injected", host);
        builder
      }
    },
  }
}

async fn egress(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let method = req.method().clone();

  let mut target_raw: Option<String> = None;
  let mut envelope = false;
  let mut hop_raw: Option<String> = None;
  let mut pins_raw: Option<String> = None;
  let mut body_file_raw: Option<String> = None;
  for (key, value) in query_pairs(req.uri()) {
    match key.as_str() {
      "url" => target_raw = Some(value),
      "envelope" => envelope = value == "1",
      "hop" => hop_raw = Some(value),
      "pins" => pins_raw = Some(value),
      "bodyfile" => body_file_raw = Some(value),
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
  if !target_is_allowed(&target) {
    return bad_request("url must be https, or http to 127.0.0.1/localhost");
  }
  let host = target.host_str().unwrap_or("").to_ascii_lowercase();

  // Hop mode (stage 3b): a web_fetch hop. Both markers are mandatory - a pin list
  // without the flag would silently take the provider path, and the flag without
  // pins would leave the connection on the system resolver. The fetch path is
  // GET-only upstream (defs.sidecarHopUrl refuses a non-https target), so a POST
  // here is a caller bug, not something to serve.
  if hop_raw.is_some() || pins_raw.is_some() {
    let (Some(flag), Some(pins)) = (hop_raw.as_deref(), pins_raw.as_deref()) else {
      return bad_request("hop mode requires hop and pins");
    };
    if flag != "1" {
      return bad_request("hop mode requires hop and pins");
    }
    if method != Method::GET {
      return bad_request("hop mode is GET only");
    }
    return hop_egress(&state, target, pins, &headers).await;
  }

  // A POST may name a file in the plugin data dir instead of sending its body
  // across the loopback: the voice-clone upload is multi-MB, and turning that
  // into a Luau string is exactly the CPU-budget anti-pattern this daemon
  // exists to avoid. Name validated and capped (BODY_FILE_MAX_BYTES).
  let body_file: Option<Vec<u8>> = match body_file_raw.as_deref() {
    None => None,
    Some(name) => {
      if method != Method::POST {
        return bad_request("bodyfile is POST only");
      }
      let Some(path) = body_file_path(&state.dir, name) else {
        return bad_request("bodyfile must name a file in the plugin data dir");
      };
      match tokio::fs::read(&path).await {
        Ok(raw) if raw.len() <= BODY_FILE_MAX_BYTES => {
          eprintln!("egress bodyfile {} ({} bytes)", name, raw.len());
          Some(raw)
        }
        Ok(_) => return bad_request("bodyfile is over the size cap"),
        Err(_) => return bad_request("bodyfile cannot be read"),
      }
    }
  };

  let mut builder = relay_builder(&method, target);
  builder = forward_headers(builder, &headers);
  let keys = read_keys(&state.dir);
  let spec = keys.get(&host);
  let scheme = spec.map(|spec| spec.scheme.as_str()).unwrap_or("");
  let mut spliced_body: Option<Vec<u8>> = None;
  // a DELETE upstream carries no body: only the POST-shaped relays stream one
  let sends_body = method != Method::GET && method != Method::DELETE;
  if let Some(raw) = body_file {
    if sends_body {
      builder = builder.body(reqwest::Body::from(raw));
    }
  } else if sends_body {
    if scheme == "body" {
      // the "body" scheme has to rewrite the payload, so this is the one place
      // the daemon reads a body instead of streaming it (bounded, see
      // BODY_SPLICE_MAX_BYTES); every other scheme streams as before
      let raw = match read_capped_body(req.into_body(), BODY_SPLICE_MAX_BYTES).await {
        Some(raw) => raw,
        None => return bad_request("tavily body splice: invalid JSON"),
      };
      let key = spec.map(|spec| spec.key.as_str()).unwrap_or("");
      match splice_api_key(&raw, key) {
        Some(body) => {
          // host only: never the key, never the body
          eprintln!("egress splice {}", host);
          spliced_body = Some(body);
        }
        None => return bad_request("tavily body splice: invalid JSON"),
      }
    } else {
      // raw axum body, no extractor and no size limit: the plugin hands over the
      // exact same string it would have sent directly, and neither side buffers it
      builder = builder.body(reqwest::Body::wrap_stream(req.into_body().into_data_stream()));
    }
  }
  if let Some(body) = spliced_body {
    builder = builder.body(reqwest::Body::from(body));
  }
  // a GET has no body to splice, so a "body"-scheme host gets no key at all
  if method == Method::GET && scheme == "body" {
    eprintln!("esper-sidecar: body key scheme on a GET for {} - no key injected", host);
  }
  builder = inject_host_key(builder, &host, spec);

  let resp = match builder.send().await {
    Ok(resp) => resp,
    Err(e) => {
      // without_url(): reqwest's Display carries the target URL, and the target
      // may carry a query string this daemon must never log or hand to the plugin
      let detail = format!("egress transport error: {}", e.without_url());
      log_egress(&method, &host, 0, envelope);
      if envelope {
        return relay_error_response(0, &detail);
      }
      return (StatusCode::BAD_GATEWAY, format!("{}\n", detail)).into_response();
    }
  };

  let code = resp.status().as_u16();
  log_egress(&method, &host, code, envelope);

  if envelope {
    if code >= 400 {
      let (body, trimmed) = read_capped_error(resp).await;
      if trimmed {
        eprintln!(
          "esper-sidecar: relay error body trimmed to {} bytes",
          RELAY_ERROR_MAX_BYTES
        );
      }
      return relay_error_response(code, &body);
    }
    // any sub-400 provider status becomes a plain 200 for the plugin
    return stream_response(resp, StatusCode::OK);
  }

  // passthrough: the plugin sees exactly the status and body it would have seen
  // from the provider directly (noctalia.http returns the body on this path)
  let status = StatusCode::from_u16(code).unwrap_or(StatusCode::BAD_GATEWAY);
  stream_response(resp, status)
}

// ===== TTS sessions (stage 4a) =====
// The plugin owns the text side (chunking, plainForTts, pronunciation hints,
// generation supersession, the session watchdog). This daemon owns the audio
// side: fetch every chunk in parallel, parse the wav, apply the gain, and stream
// the samples into ONE player process per session - which is what makes playback
// gapless. No audio crate, and no resample step.

// Walk the RIFF chunks of a wav and return (rate, channels, pcm_offset, pcm_len).
// Only 16-bit PCM with one or two channels is accepted: float32/8-bit bodies and
// containers that are not RIFF (OggS, AU, garbage) are refused with None, and the
// caller turns that into an honest per-chunk failure line rather than playing
// something that only sounds wrong.
fn parse_wav_layout(raw: &[u8]) -> Option<(u32, u16, usize, usize)> {
  if raw.len() < 12 || &raw[0..4] != b"RIFF" || &raw[8..12] != b"WAVE" {
    return None;
  }
  let mut pos = 12usize;
  let mut format: Option<(u32, u16)> = None;
  while pos + 8 <= raw.len() {
    let id = &raw[pos..pos + 4];
    let size = u32::from_le_bytes(raw[pos + 4..pos + 8].try_into().ok()?) as usize;
    let body = pos + 8;
    if id == b"fmt " {
      if body + 16 > raw.len() {
        return None;
      }
      let audio_format = u16::from_le_bytes([raw[body], raw[body + 1]]);
      let channels = u16::from_le_bytes([raw[body + 2], raw[body + 3]]);
      let rate = u32::from_le_bytes(raw[body + 4..body + 8].try_into().ok()?);
      let bits = u16::from_le_bytes([raw[body + 14], raw[body + 15]]);
      if audio_format != 1 || bits != 16 || !(channels == 1 || channels == 2) || rate == 0 {
        return None;
      }
      format = Some((rate, channels));
    } else if id == b"data" {
      let (rate, channels) = format?;
      // a declared size beyond the buffer is a truncated wav: play what is there
      // in whole frames instead of refusing the chunk
      let end = body.saturating_add(size).min(raw.len());
      let frame = channels as usize * 2;
      let len = end.saturating_sub(body) / frame * frame;
      if len == 0 {
        return None;
      }
      return Some((rate, channels, body, len));
    }
    pos = body.checked_add(size)?.checked_add(size % 2)?;
  }
  None
}

// The session-format gate of one chunk: rate, channels, and where the samples
// start. Twin of the layout parser above, for callers that do not need the length.
fn parse_wav_s16(raw: &[u8]) -> Option<(u32, u16, usize)> {
  parse_wav_layout(raw).map(|(rate, channels, offset, _len)| (rate, channels, offset))
}

// Saturating s16 gain in place on little-endian samples: 0 dB is the identity,
// and a boosted sample clips at the format's limits instead of wrapping around
// (a wrap is audible as a click). This replaces the per-chunk ffmpeg spawn the
// curl tier pays for its gain stage.
fn gain_s16(pcm: &mut [u8], gain_db: f64) {
  if gain_db == 0.0 || !gain_db.is_finite() {
    return;
  }
  let factor = 10f64.powf(gain_db / 20.0);
  for frame in pcm.chunks_exact_mut(2) {
    let sample = i16::from_le_bytes([frame[0], frame[1]]);
    let scaled = (sample as f64 * factor).round().clamp(-32768.0, 32767.0) as i16;
    let bytes = scaled.to_le_bytes();
    frame[0] = bytes[0];
    frame[1] = bytes[1];
  }
}

// The TTS API answers either a raw RIFF body or {"audio_data": "<base64>"}; the
// first byte tells them apart. Anything else is an honest error - the daemon
// never guesses a format.
fn decode_audio_response(raw: Vec<u8>) -> Result<Vec<u8>, String> {
  let Some(first) = raw.first().copied() else {
    return Err("empty audio response".to_string());
  };
  if first == b'{' {
    let value: serde_json::Value =
      serde_json::from_slice(&raw).map_err(|_| "malformed audio_data JSON".to_string())?;
    let encoded = value
      .get("audio_data")
      .and_then(|value| value.as_str())
      .ok_or_else(|| "no audio_data in response".to_string())?;
    return base64::engine::general_purpose::STANDARD
      .decode(encoded)
      .map_err(|_| "audio_data is not valid base64".to_string());
  }
  if raw.len() >= 4 && &raw[..4] == b"RIFF" {
    return Ok(raw);
  }
  Err("response is neither JSON audio_data nor a RIFF wav".to_string())
}

// The player ladder, in fixed order: PipeWire first (this machine's audio server),
// then PulseAudio, then ffmpeg. The argv differs per player because their raw-input
// flags do - these exact strings were verified on the target machine, and paplay
// reads stdin when it is given no file argument at all.
const TTS_PLAYERS: [&str; 3] = ["pw-cat", "paplay", "ffplay"];

// PATH lookup without a shell: `which` at runtime would be a process per spawn,
// and every candidate only has to be an executable file.
pub(crate) fn command_on_path(name: &str) -> bool {
  let Ok(path) = std::env::var("PATH") else {
    return false;
  };
  path.split(':').filter(|dir| !dir.is_empty()).any(|dir| {
    std::fs::metadata(Path::new(dir).join(name))
      .map(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
      .unwrap_or(false)
  })
}

fn find_player() -> Option<&'static str> {
  TTS_PLAYERS.iter().copied().find(|name| command_on_path(name))
}

fn player_argv(name: &str, rate: u32, channels: u16) -> Vec<String> {
  let rate = rate.to_string();
  let channels = channels.to_string();
  let args: Vec<String> = match name {
    "paplay" => vec![
      "--raw".to_string(),
      format!("--rate={}", rate),
      "--format=s16le".to_string(),
      format!("--channels={}", channels),
    ],
    // this ffplay has no -ac: the channel count goes in as a layout name
    "ffplay" => {
      let layout = if channels == "1" { "mono" } else { "stereo" };
      vec![
        "-f".to_string(),
        "s16le".to_string(),
        "-ar".to_string(),
        rate,
        "-ch_layout".to_string(),
        layout.to_string(),
        "-nodisp".to_string(),
        "-autoexit".to_string(),
        "-loglevel".to_string(),
        "error".to_string(),
        "-i".to_string(),
        "pipe:0".to_string(),
      ]
    }
    // pw-cat is the default arm so an unexpected name still gets a working argv
    _ => vec![
      "-p".to_string(),
      "--raw".to_string(),
      "--rate".to_string(),
      rate,
      "--channels".to_string(),
      channels,
      "--format".to_string(),
      "s16".to_string(),
      "-".to_string(),
    ],
  };
  let mut argv = vec![name.to_string()];
  argv.extend(args);
  argv
}

// Spawn the session's player once, with the format the FIRST chunk fixed. stderr
// and stdout are dropped: a raw player has nothing to say that belongs in the
// journal.
fn spawn_player(
  name: &str,
  rate: u32,
  channels: u16,
) -> Option<(tokio::process::Child, tokio::process::ChildStdin)> {
  let argv = player_argv(name, rate, channels);
  let mut cmd = tokio::process::Command::new(&argv[0]);
  cmd
    .args(&argv[1..])
    .stdin(std::process::Stdio::piped())
    .stdout(std::process::Stdio::null())
    .stderr(std::process::Stdio::null())
    // a killed or dropped session must never leave a player behind
    .kill_on_drop(true);
  let mut child = match cmd.spawn() {
    Ok(child) => child,
    Err(e) => {
      eprintln!("tts player {} failed to start: {}", name, e);
      return None;
    }
  };
  match child.stdin.take() {
    Some(stdin) => {
      eprintln!("tts player {} rate={} ch={}", name, rate, channels);
      Some((child, stdin))
    }
    None => {
      let _ = child.start_kill();
      None
    }
  }
}

// One write into the player pipe. Pipe backpressure is the natural pacing: this
// awaits while the player drains, which is why it never happens under the state
// lock.
async fn write_pcm(stdin: &mut tokio::process::ChildStdin, data: &[u8]) -> std::io::Result<()> {
  use tokio::io::AsyncWriteExt;
  stdin.write_all(data).await?;
  stdin.flush().await
}

#[derive(Serialize)]
struct TtsAck {
  ok: bool,
  #[serde(skip_serializing_if = "Option::is_none")]
  queued: Option<u64>,
  #[serde(skip_serializing_if = "Option::is_none")]
  error: Option<&'static str>,
}

#[derive(Serialize)]
struct TtsStopBody {
  ok: bool,
  // always serialized: false means "this slice expired, the session is still
  // draining, call again" (a 0.5.0 daemon omits the field entirely)
  done: bool,
  played: u64,
  failed: Vec<u64>,
  #[serde(skip_serializing_if = "Option::is_none")]
  error: Option<&'static str>,
}

#[derive(Deserialize)]
struct TtsChunkReq {
  url: String,
  // the exact JSON body the plugin would have curled itself: only
  // response_format differs on this path (wav instead of opus)
  body: String,
  #[serde(default)]
  gain_db: f64,
  seq: u64,
}

// What the drain worker should do next. Computed under the lock, acted on
// outside it (writing to the player can block on the player).
enum TtsStep {
  Wait,
  Drain,
  Gone,
  Play {
    seq: u64,
    data: Vec<u8>,
    stdin: Option<tokio::process::ChildStdin>,
  },
  Fail {
    seq: u64,
    reason: String,
  },
}

// POST /tts/start: take the single session slot. This is also the plugin's cheap
// relay-liveness check, so it answers fast and spawns nothing - the player's rate
// and channel count are only known once the first wav arrives.
async fn tts_start(State(state): State<AppState>, headers: HeaderMap) -> Response {
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  // no player on PATH means this turn must run on the plugin's curl tier: say so
  // here, once, instead of failing chunk by chunk
  let Some(player_name) = find_player() else {
    return Json(TtsAck {
      ok: false,
      queued: None,
      error: Some("no player"),
    })
    .into_response();
  };
  let (previous, gen) = {
    let mut tts = state.tts.lock().await;
    // single-session invariant: Esper is single-voice, so a start always kills
    // whatever was still running
    let previous = tts.take_session();
    tts.active = true;
    tts.drained = false;
    tts.player_name = player_name.to_string();
    (previous, tts.gen)
  };
  if let Some(mut child) = previous {
    let _ = child.start_kill();
    let _ = child.wait().await;
  }
  tokio::spawn(tts_drain_worker(state.clone(), gen));
  eprintln!("tts session start");
  Json(TtsAck {
    ok: true,
    queued: None,
    error: None,
  })
  .into_response()
}

// POST /tts/chunk: accept one chunk and answer the queue ack immediately. The
// fetch runs in its own task (parallel fetches, in-order playback), so a failure
// surfaces in the /tts/stop answer - exactly the curl tier's pump-skip semantics.
async fn tts_chunk(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let raw = match read_capped_body(req.into_body(), BODY_SPLICE_MAX_BYTES).await {
    Some(raw) => raw,
    None => return bad_request("tts chunk body is not JSON"),
  };
  let chunk: TtsChunkReq = match serde_json::from_slice(&raw) {
    Ok(chunk) => chunk,
    Err(_) => return bad_request("tts chunk body is not JSON"),
  };
  let Ok(target) = reqwest::Url::parse(&chunk.url) else {
    return bad_request("invalid url");
  };
  if !target_is_allowed(&target) {
    return bad_request("url must be https, or http to 127.0.0.1/localhost");
  }
  let host = target.host_str().unwrap_or("").to_ascii_lowercase();
  let gen = {
    let mut tts = state.tts.lock().await;
    if !tts.active {
      return Json(TtsAck {
        ok: false,
        queued: None,
        error: Some("no session"),
      })
      .into_response();
    }
    let gen = tts.gen;
    // the slot is inserted BEFORE the fetch is spawned, so /tts/stop's drain
    // condition already counts this chunk as accepted
    tts.chunks.insert(
      chunk.seq,
      ChunkEntry {
        pcm: None,
        failed: None,
      },
    );
    gen
  };
  tokio::spawn(tts_fetch(
    state.clone(),
    gen,
    chunk.seq,
    target,
    host,
    chunk.body,
    chunk.gain_db,
  ));
  Json(TtsAck {
    ok: true,
    queued: Some(chunk.seq),
    error: None,
  })
  .into_response()
}

// POST /tts/stop: the drain poll, answered in bounded slices. Each call waits at
// most TTS_STOP_SLICE_SECS for the session to finish draining and then answers
// done=false with the session untouched, so the caller (whose HTTP layer kills
// anything past 30s) simply asks again. Answers done=true - with the real
// played/failed split - once every accepted seq has been played or failed and the
// player has exited.
async fn tts_stop(State(state): State<AppState>, headers: HeaderMap) -> Response {
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  {
    let mut tts = state.tts.lock().await;
    if !tts.active {
      // no session, or one that already finished: nothing to wait for
      return Json(TtsStopBody {
        ok: true,
        done: true,
        played: 0,
        failed: Vec::new(),
        error: None,
      })
      .into_response();
    }
    // the chain's first slice stamps the clock: `stopping` is false only until
    // then (tts_start clears it), so the 300s cap below spans the whole chain
    if !tts.stopping {
      tts.stop_started = Some(Instant::now());
    }
    tts.stopping = true;
  }
  // per CALL, not per session: expiry here answers done=false and leaves the
  // session slot alone, so the drain worker and the fetch tasks keep running
  let deadline = Instant::now() + Duration::from_secs(TTS_STOP_SLICE_SECS);
  loop {
    let finished = {
      let mut tts = state.tts.lock().await;
      if tts.drained || !tts.active {
        let played = tts.played;
        let failed = tts.failed_seqs.clone();
        // the worker has returned by now, so the slot is free again
        tts.active = false;
        tts.stopping = false;
        tts.drained = true;
        Some((played, failed))
      } else {
        None
      }
    };
    if let Some((played, failed)) = finished {
      eprintln!("tts stop played={} failed={}", played, failed.len());
      return Json(TtsStopBody {
        ok: true,
        done: true,
        played,
        failed,
        error: None,
      })
      .into_response();
    }
    if Instant::now() >= deadline {
      // the chain as a whole may not outlive TTS_SESSION_MAX_SECS, even when the
      // drain worker has not reached its own check (a write into a wedged player
      // pipe blocks it between polls): that is the session drain timeout
      let expired = {
        let tts = state.tts.lock().await;
        tts.stop_started
          .map(|first| first.elapsed() > Duration::from_secs(TTS_SESSION_MAX_SECS))
          .unwrap_or(false)
      };
      if expired {
        let player = {
          let mut tts = state.tts.lock().await;
          tts.take_session()
        };
        if let Some(mut child) = player {
          let _ = child.start_kill();
          let _ = child.wait().await;
        }
        eprintln!("tts stop drain timeout");
        return Json(TtsStopBody {
          ok: false,
          done: true,
          played: 0,
          failed: Vec::new(),
          error: Some("session drain timeout"),
        })
        .into_response();
      }
      // slice expired: the session is still draining. Deliberately no session
      // mutation here - `active` and `stopping` stay true and the worker owns the
      // player until it either drains or hits TTS_SESSION_MAX_SECS.
      eprintln!("tts stop slice done=false");
      return Json(TtsStopBody {
        ok: true,
        done: false,
        played: 0,
        failed: Vec::new(),
        error: None,
      })
      .into_response();
    }
    tokio::time::sleep(Duration::from_millis(25)).await;
  }
}

// POST /tts/abort: kill the player and drop the session. Idempotent, and answers
// immediately - this is the stop button, so instant silence matters more than
// bookkeeping (a later /tts/start heals the slot anyway).
async fn tts_abort(State(state): State<AppState>, headers: HeaderMap) -> Response {
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let player = {
    let mut tts = state.tts.lock().await;
    tts.take_session()
  };
  if let Some(mut child) = player {
    // start_kill is synchronous: the click must not wait for anything
    let _ = child.start_kill();
    let _ = child.wait().await;
  }
  eprintln!("tts abort");
  Json(TtsAck {
    ok: true,
    queued: None,
    error: None,
  })
  .into_response()
}

#[derive(Deserialize)]
struct SttTranscribeReq {
  // the transcription endpoint the plugin pinned (plugin owns every URL decision)
  url: String,
  model: String,
  #[serde(default)]
  language: String,
  // keyphrases from memory, sent as repeated context_bias fields
  #[serde(default, deserialize_with = "de_luau_vec")]
  bias: Vec<String>,
  // wav to upload; must resolve inside the plugin data dir
  wav: String,
}

#[derive(Serialize)]
struct SttReply {
  ok: bool,
  status: u16,
  body: String,
}

// A live-mic target is a WEBSOCKET url: wss to a remote host, or ws to loopback
// (the plugin owns the decision, this only refuses what can never be a provider
// socket - a plain http URL here would be dialled by a websocket client and fail
// after the session already started).
fn ws_target_allowed(url: &reqwest::Url) -> bool {
  let host = url.host_str().unwrap_or("").to_ascii_lowercase();
  if host.is_empty() {
    return false;
  }
  let loopback = host == "127.0.0.1" || host == "localhost" || host == "::1";
  match url.scheme() {
    "wss" | "https" => !loopback,
    "ws" | "http" => loopback,
    _ => false,
  }
}

// The wav a transcription names must live INSIDE the plugin data dir and end in
// .wav: the plugin writes voice-in.wav (and its gain copy) there and nothing else
// has business leaving the machine with a provider key attached. Both sides are
// canonicalized, so ".." and symlinks cannot walk out of the dir.
fn stt_wav_path(data_dir: &Path, raw: &str) -> Option<PathBuf> {
  if raw.is_empty() || !raw.ends_with(".wav") {
    return None;
  }
  let base = data_dir.canonicalize().ok()?;
  let path = Path::new(raw).canonicalize().ok()?;
  if !path.starts_with(&base) || !path.is_file() {
    return None;
  }
  Some(path)
}

// POST /stt/transcribe (stage 4b-1): the push-to-talk upload. The plugin hands
// over a wav path plus the form fields, the daemon builds the multipart body and
// injects the host key - so the plugin writes no key file and never builds a
// multi-MB body in a callback. Answers {ok,status,body} carrying the provider's
// own status and transcript, which keeps the plugin's 422 no-model retry.
async fn stt_transcribe(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let raw = match read_capped_body(req.into_body(), BODY_SPLICE_MAX_BYTES).await {
    Some(raw) => raw,
    None => return bad_request("stt body is not JSON"),
  };
  let ask: SttTranscribeReq = match serde_json::from_slice(&raw) {
    Ok(ask) => ask,
    Err(_) => return bad_request("stt body is not JSON"),
  };
  let Ok(target) = reqwest::Url::parse(&ask.url) else {
    return bad_request("invalid url");
  };
  if !target_is_allowed(&target) {
    return bad_request("url must be https, or http to 127.0.0.1/localhost");
  }
  let Some(data_dir) = state.dir.parent() else {
    return bad_request("no plugin data dir");
  };
  let Some(wav) = stt_wav_path(data_dir, &ask.wav) else {
    return bad_request("wav must be a .wav inside the plugin data dir");
  };
  let audio = match tokio::fs::read(&wav).await {
    Ok(audio) if audio.len() <= STT_WAV_MAX_BYTES => audio,
    Ok(_) => return bad_request("wav over the transcription cap"),
    Err(e) => return bad_request(&format!("wav unreadable: {}", e)),
  };
  let wav_bytes = audio.len();
  let filename = wav
    .file_name()
    .map(|n| n.to_string_lossy().into_owned())
    .unwrap_or_else(|| "voice-in.wav".to_string());
  let mut form = reqwest::multipart::Form::new().text("model", ask.model);
  if !ask.language.is_empty() {
    form = form.text("language", ask.language);
  }
  for entry in ask.bias {
    form = form.text("context_bias", entry);
  }
  // scalar fields go before the file part, exactly as the curl tier documents:
  // gateway backends have been observed to drop fields that follow a binary part
  let part = match reqwest::multipart::Part::bytes(audio)
    .file_name(filename)
    .mime_str("audio/wav")
  {
    Ok(part) => part,
    Err(_) => return bad_request("cannot build the audio part"),
  };
  let host = target.host_str().unwrap_or("").to_ascii_lowercase();
  let keys = read_keys(&state.dir);
  let spec = keys.get(&host);
  let builder = relay_builder(&Method::POST, target).multipart(form.part("file", part));
  let builder = inject_host_key(builder, &host, spec);
  let resp = match builder.send().await {
    Ok(resp) => resp,
    Err(e) => {
      let detail = format!("stt transport error: {}", e.without_url());
      eprintln!("stt transcribe {} -> 0 (wav={} bytes)", host, wav_bytes);
      return (StatusCode::BAD_GATEWAY, format!("{}\n", detail)).into_response();
    }
  };
  let status = resp.status().as_u16();
  eprintln!("stt transcribe {} -> {} (wav={} bytes)", host, status, wav_bytes);
  let (body, trimmed) = read_capped_response(resp, STT_REPLY_MAX_BYTES).await;
  if trimmed {
    eprintln!("stt transcribe reply trimmed to {} bytes", STT_REPLY_MAX_BYTES);
  }
  Json(SttReply {
    ok: (200..300).contains(&status),
    status,
    body,
  })
  .into_response()
}

// How much of a provider error body a per-chunk failure line keeps. The message
// is the only thing that separates "content blocked by a guardrail" from "voice
// id not owned by this key" from "quota exhausted", and the curl tier prints it,
// so a bare status here made the journal strictly less informative than the
// fallback tier it is supposed to replace.
const TTS_ERROR_GIST_MAX: usize = 160;

// Reduce a provider error body to one short, log-safe phrase: the error type plus
// its message when the body is the usual {"object":"error",...}, else the body's
// whitespace-collapsed head. Never a key (that travels as a header) and never the
// whole payload.
fn error_gist(body: &str) -> String {
  let split = |v: &serde_json::Value| {
    let e = v.get("error").unwrap_or(v);
    let kind = e
      .get("type")
      .or_else(|| e.get("code"))
      .and_then(|x| x.as_str())
      .unwrap_or("");
    let msg = e.get("message").and_then(|x| x.as_str()).unwrap_or("");
    if kind.is_empty() && msg.is_empty() {
      None
    } else if kind.is_empty() {
      Some(msg.to_string())
    } else if msg.is_empty() {
      Some(kind.to_string())
    } else {
      Some(format!("{}: {}", kind, msg))
    }
  };
  let gist = serde_json::from_str::<serde_json::Value>(body)
    .ok()
    .and_then(|v| split(&v))
    .unwrap_or_else(|| body.split_whitespace().collect::<Vec<_>>().join(" "));
  let gist = gist.trim();
  let mut out: String = gist.chars().take(TTS_ERROR_GIST_MAX).collect();
  if gist.chars().count() > TTS_ERROR_GIST_MAX {
    out.push('…');
  }
  out
}

// Fetch one chunk: the same keys.json host-keyed injection as /egress (so the
// plugin never hands a provider key to the loopback socket), decode the audio,
// gate the format, apply the gain. Errors are strings because they end up in a
// per-chunk failure line - status plus a gist of the provider's own explanation,
// never a key.
async fn fetch_tts_audio(
  state: &AppState,
  target: reqwest::Url,
  host: &str,
  body: String,
  gain_db: f64,
) -> Result<Vec<u8>, String> {
  // the SAME keys.json injection as /egress: the provider key is looked up by
  // host here, and the plugin only ever handed over the sidecar token
  let keys = read_keys(&state.dir);
  let spec = keys.get(host);
  let builder = relay_builder(&Method::POST, target)
    .header(header::CONTENT_TYPE, "application/json")
    .body(body);
  let builder = inject_host_key(builder, host, spec);
  let resp = builder
    .send()
    .await
    .map_err(|e| format!("transport: {}", e.without_url()))?;
  let status = resp.status().as_u16();
  if !(200..300).contains(&status) {
    // the body says why a chunk was refused (a guardrail_violation on speech
    // content, an unowned voice id, a quota); answer the audio path with it since
    // this branch is the only consumer
    let (body, _) = read_capped_error(resp).await;
    return Err(format!("http {} {}", status, error_gist(&body)));
  }
  // read the body capped, chunk by chunk: this stays off the plugin's callback
  // and cannot grow the daemon past TTS_AUDIO_MAX_BYTES
  let mut raw: Vec<u8> = Vec::with_capacity(64 * 1024);
  let mut resp = resp;
  loop {
    match resp.chunk().await {
      Ok(Some(chunk)) => {
        if raw.len() + chunk.len() > TTS_AUDIO_MAX_BYTES {
          return Err(format!("audio response over {} bytes", TTS_AUDIO_MAX_BYTES));
        }
        raw.extend_from_slice(&chunk);
      }
      Ok(None) => break,
      Err(e) => return Err(format!("read: {}", e.without_url())),
    }
  }
  let mut wav = decode_audio_response(raw)?;
  // the s16 gate lives here: a decodable body that is not 16-bit PCM (float32,
  // 8-bit, a non-RIFF container) is an honest per-chunk failure, never played
  if parse_wav_s16(&wav).is_none() {
    return Err("wav must be 16-bit PCM".to_string());
  }
  // gain only the SAMPLE range: the bytes of a trailing chunk (a LIST, say) must
  // never be multiplied as if they were audio
  if let Some((_rate, _channels, offset, len)) = parse_wav_layout(&wav) {
    gain_s16(&mut wav[offset..offset + len], gain_db);
  }
  Ok(wav)
}

async fn tts_fetch(
  state: AppState,
  gen: u64,
  seq: u64,
  target: reqwest::Url,
  host: String,
  body: String,
  gain_db: f64,
) {
  let result = fetch_tts_audio(&state, target, &host, body, gain_db).await;
  let mut tts = state.tts.lock().await;
  if tts.gen != gen || !tts.active {
    return;
  }
  let Some(entry) = tts.chunks.get_mut(&seq) else {
    return;
  };
  match result {
    Ok(wav) => entry.pcm = Some(wav),
    Err(reason) => entry.failed = Some(reason),
  }
}

// The one writer of the player pipe. It plays the queue strictly in seq order,
// skips a head seq that failed (never blocking the queue behind it), spawns the
// player once the first wav fixes the session format, and reports drained once a
// stop request finds the queue empty and the player exited on EOF.
async fn tts_drain_worker(state: AppState, gen: u64) {
  let started = Instant::now();
  loop {
    tokio::time::sleep(Duration::from_millis(TTS_POLL_MS)).await;
    if started.elapsed() > Duration::from_secs(TTS_SESSION_MAX_SECS) {
      let player = {
        let mut tts = state.tts.lock().await;
        if tts.gen != gen {
          return;
        }
        tts.take_session()
      };
      if let Some(mut child) = player {
        let _ = child.start_kill();
        let _ = child.wait().await;
      }
      eprintln!("tts session drain timeout");
      return;
    }
    let step = {
      let mut tts = state.tts.lock().await;
      let mut step = TtsStep::Wait;
      if tts.gen != gen || !tts.active {
        step = TtsStep::Gone;
      } else {
        let head = tts.next_seq_to_play;
        let resolved = match tts.chunks.get(&head) {
          Some(entry) => entry.pcm.is_some() || entry.failed.is_some(),
          None => false,
        };
        if !resolved {
          // an empty queue before the stop request only means the reply is
          // still streaming in
          if tts.stopping && tts.chunks.is_empty() {
            step = TtsStep::Drain;
          }
        } else if let Some(entry) = tts.chunks.remove(&head) {
          match (entry.pcm, entry.failed) {
            (_, Some(reason)) => {
              tts.failed_seqs.push(head);
              tts.next_seq_to_play = head + 1;
              step = TtsStep::Fail { seq: head, reason };
            }
            (Some(mut wav), None) => match parse_wav_layout(&wav) {
              None => {
                tts.failed_seqs.push(head);
                tts.next_seq_to_play = head + 1;
                step = TtsStep::Fail {
                  seq: head,
                  reason: "wav must be 16-bit PCM".to_string(),
                };
              }
              Some((rate, channels, offset, len)) => {
                // the FIRST chunk fixes the session format; a later chunk that
                // disagrees is a failed chunk (no resampling: out of scope), and
                // playback order simply continues
                let fixed = (tts.sample_rate, tts.channels);
                if matches!(fixed, (Some(r), Some(c)) if r != rate || c != channels) {
                  tts.failed_seqs.push(head);
                  tts.next_seq_to_play = head + 1;
                  step = TtsStep::Fail {
                    seq: head,
                    reason: format!(
                      "wav {} Hz/{} ch does not match the session's {} Hz/{} ch",
                      rate,
                      channels,
                      fixed.0.unwrap_or(0),
                      fixed.1.unwrap_or(0)
                    ),
                  };
                } else {
                  tts.sample_rate = Some(rate);
                  tts.channels = Some(channels);
                  if tts.player.is_none() {
                    match spawn_player(&tts.player_name, rate, channels) {
                      Some((child, stdin)) => {
                        tts.player = Some(child);
                        tts.stdin = Some(stdin);
                      }
                      None => {
                        tts.failed_seqs.push(head);
                        tts.next_seq_to_play = head + 1;
                        step = TtsStep::Fail {
                          seq: head,
                          reason: "player did not start".to_string(),
                        };
                      }
                    }
                  }
                  if matches!(step, TtsStep::Wait) {
                    wav.drain(..offset);
                    wav.truncate(len);
                    tts.next_seq_to_play = head + 1;
                    step = TtsStep::Play {
                      seq: head,
                      data: wav,
                      stdin: tts.stdin.take(),
                    };
                  }
                }
              }
            },
            (None, None) => {}
          }
        }
      }
      step
    };
    match step {
      TtsStep::Gone => return,
      TtsStep::Wait => {}
      TtsStep::Fail { seq, reason } => {
        eprintln!("tts chunk {} failed: {}", seq, reason);
      }
      TtsStep::Drain => {
        // close the pipe: EOF is what makes a raw player exit cleanly
        let player = {
          let mut tts = state.tts.lock().await;
          tts.stdin = None;
          tts.player.take()
        };
        if let Some(mut child) = player {
          let _ = child.wait().await;
        }
        let mut tts = state.tts.lock().await;
        if tts.gen == gen {
          tts.player = None;
          tts.drained = true;
        }
        return;
      }
      TtsStep::Play { seq, data, stdin } => {
        let mut pipe = stdin;
        let written = match pipe.as_mut() {
          Some(handle) => write_pcm(handle, &data).await,
          None => Err(std::io::Error::new(
            std::io::ErrorKind::BrokenPipe,
            "player pipe is gone",
          )),
        };
        let mut tts = state.tts.lock().await;
        if tts.gen != gen || !tts.active {
          return;
        }
        match written {
          Ok(()) => {
            tts.stdin = pipe;
            tts.played += 1;
            eprintln!("tts chunk {} played", seq);
          }
          Err(e) => {
            // the pipe is gone: nothing else can play in this session
            tts.failed_seqs.push(seq);
            eprintln!("tts chunk {} failed: player write: {}", seq, e);
            return;
          }
        }
      }
    }
  }
}

// ===== stage 6a: /chat/stream =====
// POST /chat/stream with a small JSON control body { url, bodyfile }: the daemon
// POSTs the NAMED request file (a bare name in the plugin data dir root, capped)
// to the url with the keys.json key for that host, deletes the file right after
// reading it (the daemon owns the lifecycle of every file it is handed, and the
// plugin VM's os.remove is a silent no-op), and streams the provider SSE back.
// A provider >= 400 or a transport failure becomes the SAME in-band relay_error
// event /egress envelope=1 emits, so the plugin's stream parser is unchanged.
// The daemon never parses the request body or the response.
#[derive(Deserialize)]
struct ChatStreamReq {
  url: String,
  bodyfile: String,
}

async fn chat_stream(State(state): State<AppState>, req: Request) -> Response {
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
struct EmbedBatchReq {
  url: String,
  model: String,
  #[serde(default, deserialize_with = "de_luau_vec")]
  input: Vec<String>,
  #[serde(default)]
  scores: bool,
}

#[derive(Serialize)]
struct EmbedBatchError {
  error: String,
}

// The batch shape check, pure so the unit test can pin it: scores mode needs a
// query plus at least one input, and vectors mode is capped so its response stays
// callback-sized.
fn embed_batch_check(scores: bool, n: usize) -> Option<&'static str> {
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

async fn embed_batch(State(state): State<AppState>, req: Request) -> Response {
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
async fn events(State(state): State<AppState>, headers: HeaderMap) -> Response {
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
struct ReminderIn {
  id: String,
  fire_at: u64,
  #[serde(default)]
  text: String,
}

#[derive(Deserialize)]
struct RemindersSyncReq {
  #[serde(default, deserialize_with = "de_luau_vec")]
  reminders: Vec<ReminderIn>,
}

// POST /reminders: full sync of the plugin's reminders table. The daemon owns
// only the clock, never the firing - the plugin's sweep deletes the row first,
// which is what makes delivery exactly-once.
async fn reminders_sync(State(state): State<AppState>, req: Request) -> Response {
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
async fn reminders_due(State(state): State<AppState>, headers: HeaderMap) -> Response {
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
async fn reminder_clock(state: AppState) {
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
fn tools_snapshot(dir: &Path) -> HashMap<String, (u64, u64)> {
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
async fn tools_watch(state: AppState) {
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

async fn not_found() -> StatusCode {
  StatusCode::NOT_FOUND
}

#[tokio::main]
async fn main() {
  let Some(data_dir) = std::env::args().nth(1) else {
    eprintln!("usage: esper-sidecar <plugin-data-dir>");
    std::process::exit(1);
  };
  if data_dir.trim().is_empty() {
    eprintln!("usage: esper-sidecar <plugin-data-dir>");
    std::process::exit(1);
  }

  let dir = PathBuf::from(&data_dir).join(SIDECAR_DIR);
  std::fs::create_dir_all(&dir).unwrap_or_else(|e| {
    die(format!("cannot create {}: {}", dir.display(), e))
  });
  let token = read_or_create_token(&dir);

  let listener = TcpListener::bind(BIND_ADDR).await.unwrap_or_else(|e| {
    die(format!("cannot bind {}: {}", BIND_ADDR, e))
  });
  let port = listener
    .local_addr()
    .unwrap_or_else(|e| die(format!("cannot read the bound address: {}", e)))
    .port();

  // a sidecar the plugin cannot find is worse than none: both files are
  // mandatory, so a write failure is fatal
  let port_path = dir.join(PORT_FILE);
  write_private(&port_path, &port.to_string()).unwrap_or_else(|e| {
    die(format!("cannot write {}: {}", port_path.display(), e))
  });

  eprintln!(
    "esper-sidecar v{} listening on 127.0.0.1:{}",
    env!("CARGO_PKG_VERSION"),
    port
  );

  let app = Router::new()
    // /version is the probe; /egress is the provider relay (DELETE is the voice
    // delete); /tts/* is the TTS session. Every other method on these paths (and
    // every other path) is a 404, not axum's default 405.
    .route("/version", get(version).fallback(not_found))
    .route(
      "/egress",
      get(egress).post(egress).delete(egress).fallback(not_found),
    )
    .route("/tts/start", post(tts_start).fallback(not_found))
    .route("/tts/chunk", post(tts_chunk).fallback(not_found))
    .route("/tts/stop", post(tts_stop).fallback(not_found))
    .route("/tts/abort", post(tts_abort).fallback(not_found))
    .route("/stt/transcribe", post(stt_transcribe).fallback(not_found))
    .route("/stt/live/start", post(stt_live_start).fallback(not_found))
    .route("/stt/live/stop", post(stt_live_stop).fallback(not_found))
    .route("/stt/live/abort", post(stt_live_abort).fallback(not_found))
    .route("/stt/live/events", get(stt_live_events).fallback(not_found))
    .route("/store/run", post(store_run).fallback(not_found))
    .route("/fs/cap", post(fs_cap).fallback(not_found))
    .route("/fs/extract-deep", post(fs_extract_deep).fallback(not_found))
    .route("/fs/search-history", post(fs_search_history).fallback(not_found))
    .route("/fs/scan-symlinks", post(fs_scan_symlinks).fallback(not_found))
    .route("/fs/prune", post(fs_prune).fallback(not_found))
    .route("/chat/compose", post(chat_compose).fallback(not_found))
    .route("/clipboard/paste", post(clipboard_paste).fallback(not_found))
    .route("/portal/pick", post(portal_pick).fallback(not_found))
    .route("/portal/pick/result", post(portal_pick_result).fallback(not_found))
    .route("/voice/clone-body", post(voice_clone_body).fallback(not_found))
    .route("/fetch", get(fetch).fallback(not_found))
    // stage 6: the chat stream, the embeddings batch, and the event bus with
    // the daemon-owned reminder clock
    .route("/chat/stream", post(chat_stream).fallback(not_found))
    .route("/embed/batch", post(embed_batch).fallback(not_found))
    .route("/events", get(events).fallback(not_found))
    .route("/reminders", post(reminders_sync).fallback(not_found))
    .route("/reminders/due", get(reminders_due).fallback(not_found))
    .with_state({
      let store_dir = sidecar_root(&dir);
      let state = AppState {
        token,
        dir,
        tts: Arc::new(tokio::sync::Mutex::new(TtsState::new())),
        live: Arc::new(tokio::sync::Mutex::new(LiveState::new())),
        dns: Arc::new(tokio::sync::Mutex::new(DnsCache::default())),
        hops: Arc::new(tokio::sync::Mutex::new(HopPool::default())),
        events: Arc::new(EventsBus::new()),
        reminders: Arc::new(tokio::sync::Mutex::new(ReminderState::default())),
        store: Arc::new(store::Store::new(store_dir)),
        pickers: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
        pick_seq: Arc::new(AtomicU64::new(0)),
      };
      // the daemon sweeps its own hop-*.tmp* artifacts on a timer (the plugin
      // VM cannot delete files reliably); the plugin's sweeps stay as backstop
      tokio::spawn(sweep_daemon_temps(state.clone()));
      // stage 6c: the reminder clock and the tools-manifest watch publish on
      // the /events bus
      tokio::spawn(reminder_clock(state.clone()));
      tokio::spawn(tools_watch(state.clone()));
      state
    });
  // no shutdown handling: systemd owns the process lifetime
  axum::serve(listener, app)
    .await
    .unwrap_or_else(|e| die(format!("server stopped: {}", e)));
}

// The pure helpers of the hop path. Nothing here touches the network or the disk:
// these are exactly the decisions the plugin trusts the daemon to repeat (parsing
// its pin list, refusing non-public addresses, shaping the envelope), so they are
// unit-tested rather than only exercised by a live fetch.
#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn map_provider_event_mirrors_the_bridge_lines() {
    let mut acc = String::new();
    // session.created only asks for the update: the fields freeze once audio flows
    let mapped = map_provider_event(r#"{"type":"session.created"}"#, &mut acc);
    assert!(mapped.send_update);
    assert!(mapped.lines.is_empty());
    // the echo means the session is live
    let mapped = map_provider_event(
      r#"{"type":"session.updated","session":{"turn_detection":{}}}"#,
      &mut acc,
    );
    assert_eq!(mapped.lines[0]["type"], "ready");
    // deltas are append-only and accumulate for the partial-done path
    let mapped = map_provider_event(
      r#"{"type":"transcription.text.delta","text":"hello "}"#,
      &mut acc,
    );
    assert_eq!(mapped.lines[0]["text"], "hello ");
    let mapped = map_provider_event(
      r#"{"type":"transcription.text.delta","delta":"world"}"#,
      &mut acc,
    );
    assert_eq!(acc, "hello world");
    // turn.end wraps up exactly like a stop request
    let mapped = map_provider_event(r#"{"type":"turn.start"}"#, &mut acc);
    assert!(!mapped.finalize);
    let mapped = map_provider_event(
      r#"{"type":"turn.end","end_reason":"silence"}"#,
      &mut acc,
    );
    assert!(mapped.finalize);
    assert_eq!(mapped.lines[0]["event"], "end");
    assert_eq!(mapped.lines[0]["end_reason"], "silence");
    // the terminal event carries the final text, not the accumulated one
    let mapped = map_provider_event(
      r#"{"type":"transcription.done","text":"hello world.","language":"en"}"#,
      &mut acc,
    );
    assert_eq!(
      mapped.done,
      Some(("hello world.".to_string(), "en".to_string()))
    );
  }

  #[test]
  fn map_provider_event_survives_noise_and_reports_errors() {
    let mut acc = String::new();
    // a frame we cannot parse is not a session failure
    let mapped = map_provider_event("not json at all", &mut acc);
    assert!(mapped.lines.is_empty() && mapped.done.is_none() && mapped.error.is_none());
    // an empty delta is not forwarded as a line
    let mapped = map_provider_event(r#"{"type":"transcription.text.delta"}"#, &mut acc);
    assert!(mapped.lines.is_empty());
    let mapped = map_provider_event(
      r#"{"type":"error","error":{"message":"model not found"}}"#,
      &mut acc,
    );
    assert!(mapped.error.unwrap_or_default().contains("model not found"));
  }

  #[test]
  fn ws_target_allowed_only_takes_real_provider_sockets() {
    let ok = |raw: &str| ws_target_allowed(&reqwest::Url::parse(raw).unwrap());
    // the pinned provider socket
    assert!(ok("wss://api.mistral.ai/v1/audio/transcriptions/realtime?model=m"));
    // loopback is allowed over ws (a local relay for tests) but never as wss
    assert!(ok("ws://127.0.0.1:8080/realtime"));
    assert!(!ok("wss://127.0.0.1:8080/realtime"));
    // https is wss to a websocket client (tungstenite treats the pair as
    // synonyms), so it is accepted for a remote host - but PLAINTEXT http to a
    // remote host never is: that would carry the audio and the key in the clear
    assert!(ok("https://api.mistral.ai/v1/audio/transcriptions/realtime"));
    assert!(!ok("http://api.mistral.ai/realtime"));
    assert!(!ok("https://127.0.0.1:8080/realtime"));
    assert!(!ok("ftp://api.mistral.ai/realtime"));
    // a hostless wss URL does not even parse (the url crate normalizes
    // "wss:///host" into "wss://host/"), so the empty-host arm is belt-and-braces
    assert!(reqwest::Url::parse("wss://").is_err());
  }

  #[test]
  fn stt_mic_argv_asks_for_headerless_pcm() {
    // whichever recorder is on this machine, the daemon must get raw s16le on
    // stdout: a container header would be streamed into the websocket as audio
    match stt_mic_argv(16000, "") {
      Some(argv) => {
        if argv[0] == "pw-record" {
          assert!(argv.contains(&"--raw".to_string()));
          assert!(argv.contains(&"s16".to_string()));
        } else {
          assert_eq!(argv[0], "arecord");
          assert!(argv.contains(&"raw".to_string()));
        }
        // stdout capture, not a file
        assert_eq!(argv.last().map(|s| s.as_str()), Some("-"));
      }
      None => panic!("no recorder on PATH - the live tier would refuse to start"),
    }
    // a configured source becomes the capture target
    if let Some(argv) = stt_mic_argv(16000, "my-mic") {
      assert!(argv.contains(&"my-mic".to_string()));
    }
  }

  #[test]
  fn stt_wav_path_keeps_uploads_inside_the_data_dir() {
    let dir = std::env::temp_dir().join(format!("esper-stt-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let inside = dir.join("voice-in.wav");
    std::fs::write(&inside, b"RIFF").unwrap();
    let sibling = dir
      .parent()
      .unwrap()
      .join(format!("esper-stt-sibling-{}.wav", std::process::id()));
    std::fs::write(&sibling, b"RIFF").unwrap();
    let inside_raw = inside.to_string_lossy().into_owned();
    // the plugin's own recording is accepted
    assert_eq!(stt_wav_path(&dir, &inside_raw), Some(inside.clone()));
    // a sibling outside the dir, a traversal, an absolute system path and a
    // non-wav suffix are all refused
    assert_eq!(stt_wav_path(&dir, &sibling.to_string_lossy()), None);
    assert_eq!(stt_wav_path(&dir, &format!("{}/../x.wav", inside_raw)), None);
    assert_eq!(stt_wav_path(&dir, "/etc/passwd.wav"), None);
    assert_eq!(
      stt_wav_path(&dir, &dir.join("voice-in.txt").to_string_lossy()),
      None
    );
    assert_eq!(stt_wav_path(&dir, ""), None);
    std::fs::remove_file(&inside).ok();
    std::fs::remove_file(&sibling).ok();
    std::fs::remove_dir_all(&dir).ok();
  }

  #[test]
  fn error_gist_names_a_guardrail_block() {
    // the exact shape Mistral answers when speech content is refused: without the
    // gist a per-chunk failure line said only "http 403" and could not be told
    // apart from an auth or quota failure
    let body = r#"{"object":"error","message":"Request blocked by guardrail policy","type":"guardrail_violation","param":null,"code":"1005"}"#;
    assert_eq!(
      error_gist(body),
      "guardrail_violation: Request blocked by guardrail policy"
    );
  }

  #[test]
  fn error_gist_falls_back_to_collapsed_text_and_caps() {
    // a non-JSON body (an HTML error page, a plain-text 502) still has to fit one
    // journal line, so whitespace collapses and the head is kept
    assert_eq!(error_gist("  bad\n gateway\there "), "bad gateway here");
    let long = "x".repeat(TTS_ERROR_GIST_MAX + 10);
    let gist = error_gist(&long);
    assert_eq!(gist.chars().count(), TTS_ERROR_GIST_MAX + 1);
    assert!(gist.ends_with('…'));
    // a JSON body with neither type nor message is not mistaken for an explanation
    assert_eq!(error_gist(r#"{"object":"error"}"#), r#"{"object":"error"}"#);
  }

  #[test]
  fn parse_pins_accepts_a_plain_v4_list() {
    let pins = parse_pins("1.1.1.1,8.8.8.8").expect("valid list");
    assert_eq!(
      pins,
      vec![
        "1.1.1.1".parse::<IpAddr>().unwrap(),
        "8.8.8.8".parse::<IpAddr>().unwrap()
      ]
    );
  }

  #[test]
  fn parse_pins_accepts_mixed_v4_and_v6() {
    let pins = parse_pins("93.184.216.34,2606:4700::1111").expect("valid list");
    assert_eq!(pins.len(), 2);
    assert!(pins[0].is_ipv4());
    assert!(pins[1].is_ipv6());
  }

  #[test]
  fn parse_pins_refuses_a_trailing_comma() {
    assert!(parse_pins("1.1.1.1,").is_none());
    assert!(parse_pins("1.1.1.1,,8.8.8.8").is_none());
  }

  #[test]
  fn parse_pins_refuses_garbage() {
    assert!(parse_pins("not-an-ip").is_none());
    assert!(parse_pins("1.1.1.1,example.com").is_none());
    assert!(parse_pins("999.1.1.1").is_none());
  }

  #[test]
  fn parse_pins_refuses_an_empty_list() {
    assert!(parse_pins("").is_none());
    assert!(parse_pins("   ").is_none());
  }

  #[test]
  fn pins_all_public_refuses_non_public_addresses() {
    for raw in [
      "127.0.0.1",
      "::1",
      "10.0.0.5",
      "192.168.1.10",
      "fe80::1",
      "::",
      // the v4-mapped form of loopback reaches the same place
      "::ffff:127.0.0.1",
      "169.254.169.254",
      "100.64.0.1",
    ] {
      let ip = raw.parse::<IpAddr>().unwrap();
      assert!(!ip_is_public(ip), "{} must not be public", raw);
      assert!(!pins_all_public(&[ip]), "{} must refuse the call", raw);
    }
    // the unspecified addresses, written as constants: the bind-address guard
    // greps main.rs for the literal spelling of the v4 wildcard
    for ip in [
      IpAddr::V4(std::net::Ipv4Addr::UNSPECIFIED),
      IpAddr::V6(std::net::Ipv6Addr::UNSPECIFIED),
    ] {
      assert!(!ip_is_public(ip), "{} must not be public", ip);
    }
    // an empty list is never "all public": hop mode always pins something
    assert!(!pins_all_public(&[]));
  }

  #[test]
  fn pins_all_public_accepts_globally_routable_addresses() {
    for raw in ["1.1.1.1", "93.184.216.34", "2606:4700::1111"] {
      let ip = raw.parse::<IpAddr>().unwrap();
      assert!(ip_is_public(ip), "{} must be public", raw);
    }
    let mixed = vec![
      "1.1.1.1".parse::<IpAddr>().unwrap(),
      "2606:4700::1111".parse::<IpAddr>().unwrap(),
    ];
    assert!(pins_all_public(&mixed));
    // one bad address poisons the whole list
    let tainted = vec![
      "1.1.1.1".parse::<IpAddr>().unwrap(),
      "127.0.0.1".parse::<IpAddr>().unwrap(),
    ];
    assert!(!pins_all_public(&tainted));
  }

  #[test]
  fn hop_envelope_serializes_the_metadata_shape() {
    let body = HopEnvelope {
      status: 200,
      location: String::new(),
      content_type: "text/html; charset=utf-8".to_string(),
      path: "/home/u/.local/share/noctalia/esper/hop-1-1.tmp".to_string(),
      size: 4096,
      truncated: false,
      error: None,
    };
    let json = serde_json::to_string(&body).expect("serializes");
    assert_eq!(
      json,
      "{\"status\":200,\"location\":\"\",\"content_type\":\"text/html; charset=utf-8\",\
       \"path\":\"/home/u/.local/share/noctalia/esper/hop-1-1.tmp\",\"size\":4096,\
       \"truncated\":false}"
    );
    // no error key at all when the hop succeeded
    assert!(!json.contains("error"));
  }

  #[test]
  fn hop_envelope_carries_an_error_only_on_failure() {
    let body = HopEnvelope {
      status: 0,
      location: String::new(),
      content_type: String::new(),
      path: String::new(),
      size: 0,
      truncated: false,
      error: Some("hop transport error: connection refused".to_string()),
    };
    let json = serde_json::to_string(&body).expect("serializes");
    assert_eq!(
      json,
      "{\"status\":0,\"location\":\"\",\"content_type\":\"\",\"path\":\"\",\"size\":0,\
       \"truncated\":false,\"error\":\"hop transport error: connection refused\"}"
    );
  }

  #[test]
  fn hop_body_path_lands_in_the_data_dir_root() {
    let path = hop_body_path(Path::new("/home/u/.local/share/noctalia/esper/sidecar"));
    let text = path.to_string_lossy();
    assert!(
      text.starts_with("/home/u/.local/share/noctalia/esper/hop-"),
      "{}",
      text
    );
    assert!(text.ends_with(".tmp"), "{}", text);
    // the plugin's sweep glob is hop-*.tmp, so the file name must match it
    let name = path.file_name().unwrap().to_string_lossy();
    assert!(name.starts_with("hop-") && name.ends_with(".tmp"), "{}", name);
    // two calls never collide (the plugin removes the file it was handed)
    assert_ne!(path, hop_body_path(Path::new("/home/u/.local/share/noctalia/esper/sidecar")));
  }

  // A hand-built RIFF wav: 44-byte header (canonical fmt chunk, data last), so
  // the sample range always starts at offset 44. The parameters are the ones the
  // parser must judge, not the ones it must accept.
  fn wav_bytes(audio_format: u16, channels: u16, rate: u32, bits: u16, samples: &[i16]) -> Vec<u8> {
    let data_len = samples.len() * 2;
    let mut out = Vec::new();
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&((36 + data_len) as u32).to_le_bytes());
    out.extend_from_slice(b"WAVE");
    out.extend_from_slice(b"fmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&audio_format.to_le_bytes());
    out.extend_from_slice(&channels.to_le_bytes());
    out.extend_from_slice(&rate.to_le_bytes());
    out.extend_from_slice(&(rate * channels as u32 * bits as u32 / 8).to_le_bytes());
    out.extend_from_slice(&(channels * bits / 8).to_le_bytes());
    out.extend_from_slice(&bits.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&(data_len as u32).to_le_bytes());
    for sample in samples {
      out.extend_from_slice(&sample.to_le_bytes());
    }
    out
  }

  #[test]
  fn parse_wav_s16_accepts_a_minimal_pcm_wav() {
    let bytes = wav_bytes(1, 1, 24000, 16, &[0, 1234]);
    assert_eq!(parse_wav_s16(&bytes), Some((24000, 1, 44)));
    // the layout form also carries the sample-range length
    assert_eq!(parse_wav_layout(&bytes), Some((24000, 1, 44, 4)));
  }

  #[test]
  fn parse_wav_s16_accepts_stereo() {
    let bytes = wav_bytes(1, 2, 48000, 16, &[1, 2, 3, 4]);
    assert_eq!(parse_wav_s16(&bytes), Some((48000, 2, 44)));
    assert_eq!(parse_wav_layout(&bytes), Some((48000, 2, 44, 8)));
  }

  #[test]
  fn parse_wav_s16_refuses_float32() {
    // audio_format 3 is IEEE float: the format the daemon must never feed a raw
    // s16 player
    let bytes = wav_bytes(3, 1, 24000, 32, &[0, 0]);
    assert_eq!(parse_wav_s16(&bytes), None);
  }

  #[test]
  fn parse_wav_s16_refuses_8_bit() {
    let bytes = wav_bytes(1, 1, 24000, 8, &[0, 1]);
    assert_eq!(parse_wav_s16(&bytes), None);
  }

  #[test]
  fn parse_wav_s16_refuses_a_missing_data_chunk() {
    let mut bytes = wav_bytes(1, 1, 24000, 16, &[0]);
    // keep RIFF + fmt only: no sample chunk means nothing to play
    bytes.truncate(36);
    assert_eq!(parse_wav_s16(&bytes), None);
    // and a data chunk with no whole frame is refused too
    let mut empty_data = wav_bytes(1, 2, 24000, 16, &[0]);
    empty_data.truncate(46); // header + 2 bytes = one half of a stereo frame
    assert_eq!(parse_wav_s16(&empty_data), None);
  }

  #[test]
  fn parse_wav_s16_refuses_non_riff_bodies() {
    // AU (.snd) magic, an Ogg container and an empty body: the daemon must not
    // guess a format
    let mut au = Vec::from(*b".snd");
    au.extend_from_slice(&[0u8; 32]);
    assert_eq!(parse_wav_s16(&au), None);
    assert_eq!(parse_wav_s16(b"OggS\0\0\0\0\0\0\0\0"), None);
    assert_eq!(parse_wav_s16(&[]), None);
    // RIFF but not WAVE (an AVI, say)
    let mut not_wave = wav_bytes(1, 1, 24000, 16, &[0]);
    not_wave[8..12].copy_from_slice(b"AVI ");
    assert_eq!(parse_wav_s16(&not_wave), None);
  }

  #[test]
  fn gain_s16_is_the_identity_at_zero_db() {
    let wav = wav_bytes(1, 1, 24000, 16, &[1000, -1000, 32767, -32768]);
    let mut pcm = wav[44..].to_vec();
    gain_s16(&mut pcm, 0.0);
    assert_eq!(pcm, wav[44..]);
  }

  #[test]
  fn gain_s16_saturates_at_both_rails() {
    let mut pcm: Vec<u8> = Vec::new();
    for sample in [32767i16, -32768] {
      pcm.extend_from_slice(&sample.to_le_bytes());
    }
    gain_s16(&mut pcm, 24.0); // ~x15.8: both rails must clip, not wrap
    let got: Vec<i16> = pcm
      .chunks_exact(2)
      .map(|pair| i16::from_le_bytes([pair[0], pair[1]]))
      .collect();
    assert_eq!(got, vec![32767, -32768]);
  }

  #[test]
  fn gain_s16_boosts_without_wrapping() {
    let mut pcm: Vec<u8> = Vec::new();
    for sample in [1000i16, -1000] {
      pcm.extend_from_slice(&sample.to_le_bytes());
    }
    gain_s16(&mut pcm, 6.0); // ~x2
    let got: Vec<i16> = pcm
      .chunks_exact(2)
      .map(|pair| i16::from_le_bytes([pair[0], pair[1]]))
      .collect();
    // a sign flip here would be a wrap, which is audible as a click
    assert!(got[0] > 1000 && got[0] < 3000, "{:?}", got);
    assert!(got[1] < -1000 && got[1] > -3000, "{:?}", got);
  }

  #[test]
  fn decode_audio_response_matches_the_raw_path_for_the_same_bytes() {
    let wav = wav_bytes(1, 1, 24000, 16, &[7, -7]);
    // the JSON shape the plugin already handles today: {"audio_data": "<b64>"}
    let json = serde_json::json!({
      "audio_data": base64::engine::general_purpose::STANDARD.encode(&wav),
    })
    .to_string();
    let from_json = decode_audio_response(json.as_bytes().to_vec()).expect("json audio_data");
    let from_raw = decode_audio_response(wav.clone()).expect("raw riff");
    assert_eq!(from_json, from_raw);
    assert_eq!(from_json, wav);
  }

  #[test]
  fn decode_audio_response_never_guesses() {
    assert!(decode_audio_response(Vec::new()).is_err());
    assert!(decode_audio_response(br#"{"other":1}"#.to_vec()).is_err());
    assert!(decode_audio_response(b"<html>nope</html>".to_vec()).is_err());
  }

  #[test]
  fn body_file_path_refuses_anything_but_a_bare_name_in_the_data_root() {
    let dir = Path::new("/home/u/.local/share/noctalia/esper/sidecar");
    assert_eq!(
      body_file_path(dir, "voice-req.json"),
      Some(PathBuf::from("/home/u/.local/share/noctalia/esper/voice-req.json"))
    );
    // a separator, a traversal, an absolute name or a dot-leading name would let
    // a caller point the relay at any file it can read
    for bad in [
      "",
      ".hidden",
      "../token.txt",
      "sidecar/keys.json",
      "/etc/passwd",
      "a/../../b",
      "with space.json",
      "nul\0l",
    ] {
      assert_eq!(body_file_path(dir, bad), None, "{} must be refused", bad);
    }
  }

  // ===== stage 5a: /fetch =====
  // The plugin trusts this endpoint to repeat the decisions it used to make
  // itself (which addresses may be dialled, what the body is, how it is capped),
  // so every one of them is pinned here.

  #[test]
  fn fetch_bucket_mirrors_the_plugin_classification() {
    assert_eq!(fetch_bucket("text/html; charset=utf-8"), FetchBucket::Html);
    assert_eq!(fetch_bucket("TEXT/HTML"), FetchBucket::Html);
    assert_eq!(fetch_bucket("application/xhtml+xml"), FetchBucket::Html);
    assert_eq!(fetch_bucket("text/xml; charset=UTF-8"), FetchBucket::Html);
    assert_eq!(fetch_bucket("application/rss+xml"), FetchBucket::Html);
    assert_eq!(fetch_bucket("application/pdf"), FetchBucket::Pdf);
    assert_eq!(fetch_bucket("application/json"), FetchBucket::Text);
    assert_eq!(fetch_bucket("application/ld+json"), FetchBucket::Text);
    assert_eq!(fetch_bucket("text/plain; charset=utf-8"), FetchBucket::Text);
    assert_eq!(fetch_bucket("image/png"), FetchBucket::Binary);
    assert_eq!(fetch_bucket("video/mp4"), FetchBucket::Binary);
    assert_eq!(fetch_bucket("audio/ogg"), FetchBucket::Binary);
    // no content type at all: html, because that is the bucket where guessing is
    // harmless (the extractor strips tags from anything)
    assert_eq!(fetch_bucket(""), FetchBucket::Html);
    assert_eq!(fetch_bucket("   "), FetchBucket::Html);
  }

  #[test]
  fn order_addrs_puts_v4_first_and_drops_duplicates() {
    let addrs: Vec<IpAddr> = vec![
      "2606:4700::1".parse().unwrap(),
      "1.2.3.4".parse().unwrap(),
      "2606:4700::2".parse().unwrap(),
      "1.2.3.4".parse().unwrap(),
    ];
    let ordered = order_addrs(addrs);
    assert_eq!(
      ordered,
      vec![
        "1.2.3.4".parse::<IpAddr>().unwrap(),
        "2606:4700::1".parse().unwrap(),
        "2606:4700::2".parse().unwrap(),
      ]
    );
  }

  #[test]
  fn truncate_chars_never_splits_a_multibyte_char() {
    // 3 two-byte chars: capping at 2 must yield a valid 2-char string
    let (text, capped) = truncate_chars("тест", 2);
    assert_eq!(text, "те");
    assert!(capped);
    assert_eq!(text.chars().count(), 2);
    // exactly at the cap: nothing dropped, so the plugin must not say truncated
    let (text, capped) = truncate_chars("abcd", 4);
    assert_eq!(text, "abcd");
    assert!(!capped);
    let (text, capped) = truncate_chars("", 10);
    assert_eq!(text, "");
    assert!(!capped);
  }

  #[test]
  fn fetch_envelope_omits_failure_keys_on_success() {
    let ok = serde_json::to_string(&FetchEnvelope {
      status: 200,
      location: String::new(),
      content_type: "text/html".to_string(),
      bucket: FetchBucket::Html.name(),
      path: "/home/u/.local/share/noctalia/esper/hop-1-1.tmp.txt".to_string(),
      chars: 42,
      truncated: false,
      ms: 31,
      selected: false,
      chunks: 0,
      picked: 0,
      capped: false,
      error_code: None,
      error: None,
      select_error: None,
    })
    .unwrap();
    assert_eq!(
      ok,
      "{\"status\":200,\"location\":\"\",\"content_type\":\"text/html\",\"bucket\":\"html\",\
       \"path\":\"/home/u/.local/share/noctalia/esper/hop-1-1.tmp.txt\",\"chars\":42,\
       \"truncated\":false,\"ms\":31,\"selected\":false,\"chunks\":0,\"picked\":0,\
       \"capped\":false}"
    );
    // a failure answers status 0 with a machine code the plugin turns into prose
    let failed = serde_json::to_string(&FetchEnvelope {
      status: 0,
      location: String::new(),
      content_type: String::new(),
      bucket: FetchBucket::Html.name(),
      path: String::new(),
      chars: 0,
      truncated: false,
      ms: 2,
      selected: false,
      chunks: 0,
      picked: 0,
      capped: false,
      error_code: Some("private".to_string()),
      error: Some("host resolves to a private address (10.0.0.1)".to_string()),
      select_error: None,
    })
    .unwrap();
    assert!(failed.contains("\"error_code\":\"private\""));
    assert!(failed.contains("host resolves to a private address"));
    // a selection that could not run carries its machine code and NO prose: the
    // plugin decides every user-visible word
    let unselected = serde_json::to_string(&FetchEnvelope {
      status: 200,
      location: String::new(),
      content_type: "text/html".to_string(),
      bucket: FetchBucket::Html.name(),
      path: "/home/u/x/hop-9-1.tmp.txt".to_string(),
      chars: 40000,
      truncated: false,
      ms: 40,
      selected: false,
      chunks: 48,
      picked: 0,
      capped: true,
      error_code: None,
      error: None,
      select_error: Some("nokey".to_string()),
    })
    .unwrap();
    assert!(unselected.contains("\"select_error\":\"nokey\""));
    assert!(unselected.contains("\"capped\":true"));
  }

  #[test]
  fn fetch_chunk_text_walks_by_the_overlap_step_and_caps_the_tail() {
    // 800/200 is the plugin's sizing: the first chunk starts at 0, the next at 600
    let text = "a".repeat(1900);
    let chunks = fetch_chunk_text(&text, 800, 200);
    assert_eq!(chunks[0].len(), 800);
    // the step is size-overlap = 600: 0-800, 600-1400, then the 700-char tail
    assert_eq!(chunks.len(), 3);
    assert_eq!(chunks[2].len(), 700);
    // a single short page is ONE chunk (the caller treats that as "nothing to pick")
    assert_eq!(fetch_chunk_text("short", 800, 200).len(), 1);
    assert!(fetch_chunk_text("", 800, 200).is_empty());
    // char, not byte: a multibyte page is never split mid-character
    let chunks = fetch_chunk_text("тест", 2, 1);
    assert_eq!(chunks, vec!["те", "ес", "ст"]);
  }

  #[test]
  fn cosine_similarity_matches_the_rerank_measure() {
    // identical vectors score 1, orthogonal 0, and a zero vector scores 0 instead
    // of dividing by zero
    assert!((cosine_similarity(&[1.0, 0.0], &[1.0, 0.0]) - 1.0).abs() < 1e-9);
    assert!(cosine_similarity(&[1.0, 0.0], &[0.0, 1.0]).abs() < 1e-9);
    assert!(cosine_similarity(&[0.0, 0.0], &[1.0, 1.0]).abs() < 1e-9);
    // mismatched dimensions and empty vectors are 0, never a panic
    assert!(cosine_similarity(&[1.0], &[1.0, 2.0]).abs() < 1e-9);
    assert!(cosine_similarity(&[], &[]).abs() < 1e-9);
  }

  #[test]
  fn select_excerpts_picks_by_score_but_delivers_in_document_order() {
    let chunks: Vec<String> = vec![
      "aaaa".to_string(),
      "bbbb".to_string(),
      "cccc".to_string(),
    ];
    // only the LAST chunk matters, and it fits alone: document order still wins
    let (joined, picked) = select_excerpts(&chunks, &[0.1, 0.2, 0.9], 100);
    assert_eq!(picked, 3);
    assert_eq!(joined, "aaaa\nbbbb\ncccc");
    // each chunk costs len + 1 (its separator): a 10-char cap admits exactly two
    // of them, and the pair comes back in document order, not score order
    let (joined, picked) = select_excerpts(&chunks, &[0.1, 0.9, 0.2], 10);
    assert_eq!(picked, 2);
    assert_eq!(joined, "bbbb\ncccc");
    // a cap too small for even one chunk picks nothing (the caller then delivers
    // the head instead of an empty page)
    let (_joined, picked) = select_excerpts(&chunks, &[0.1, 0.2, 0.9], 2);
    assert_eq!(picked, 0);
  }

  #[test]
  fn select_params_refuse_anything_it_cannot_honour() {
    // query_pairs walks a request URI, so the helper builds the /fetch shape
    let parse = |query: &str| select_params(&format!("/fetch?{}", query).parse::<axum::http::Uri>().unwrap());
    let ok = "url=https://example.com/a&maxchars=65536&query=find%20me&selcap=12000\
              &chunk=800&overlap=200&maxchunks=48\
              &embedurl=https%3A%2F%2Fapi.example.com%2Fv1%2Fembeddings&embedmodel=m-embed";
    let parsed = parse(ok).unwrap().expect("selection params accepted");
    assert_eq!(parsed.query, "find me");
    assert_eq!(parsed.cap, 12000);
    assert_eq!(parsed.chunk, 800);
    assert_eq!(parsed.overlap, 200);
    assert_eq!(parsed.maxchunks, 48);
    assert_eq!(parsed.embed_host, "api.example.com");
    assert_eq!(parsed.embed_model, "m-embed");
    // no query= at all is the stage-5a shape, not an error
    assert!(parse("url=https://example.com/a&maxchars=65536").unwrap().is_none());
    // but a selection param without a query promises something it cannot do
    assert!(parse("selcap=12000").is_err());
    // an empty query cannot select anything
    assert!(parse("query=%20%20&selcap=12000&chunk=800&overlap=200&maxchunks=48\
                   &embedurl=https%3A%2F%2Fapi.example.com%2Fv1&embedmodel=m")
      .is_err());
    // a window that does not advance would loop forever
    assert!(parse("query=q&selcap=12000&chunk=800&overlap=800&maxchunks=48\
                   &embedurl=https%3A%2F%2Fapi.example.com%2Fv1&embedmodel=m")
      .is_err());
    // the batch carries the user's text: plain http is refused
    assert!(parse("query=q&selcap=12000&chunk=800&overlap=200&maxchunks=48\
                   &embedurl=http%3A%2F%2Fapi.example.com%2Fv1&embedmodel=m")
      .is_err());
    // a missing model would leave the daemon guessing a provider default
    assert!(parse("query=q&selcap=12000&chunk=800&overlap=200&maxchunks=48\
                   &embedurl=https%3A%2F%2Fapi.example.com%2Fv1")
      .is_err());
    // out-of-band sizes are refused rather than clamped into a different ask
    assert!(parse("query=q&selcap=12000&chunk=10&overlap=1&maxchunks=48\
                   &embedurl=https%3A%2F%2Fapi.example.com%2Fv1&embedmodel=m")
      .is_err());
    assert!(parse("query=q&selcap=12000&chunk=800&overlap=200&maxchunks=9999\
                   &embedurl=https%3A%2F%2Fapi.example.com%2Fv1&embedmodel=m")
      .is_err());
  }

  #[test]
  fn select_report_journal_separates_skips_from_failures() {
    let mut report = SelectReport::default();
    assert_eq!(report.journal(), "none");
    report.error = Some("fits".to_string());
    assert_eq!(report.journal(), "skip:fits");
    assert!(report.benign());
    report.error = Some("nokey".to_string());
    assert_eq!(report.journal(), "failed:nokey");
    assert!(!report.benign());
    let report = SelectReport {
      selected: true,
      chunks: 48,
      picked: 12,
      capped: true,
      error: None,
    };
    assert_eq!(report.journal(), "12/48 capped");
    assert!(!report.benign());
  }

  #[test]
  fn fetch_journal_line_names_the_bucket_and_the_failure_code() {
    assert_eq!(
      fetch_log_line("example.com", 200, 4096, 1200, "html", 87, None, None),
      "fetch GET example.com -> 200 (bytes=4096, chars=1200, bucket=html, ms=87)"
    );
    // a refused/failed fetch drops the counters and names the code instead: the
    // plugin's own log has the URL, the daemon must not keep the query string
    assert_eq!(
      fetch_log_line("example.com", 0, 0, 0, "none", 3, Some("private"), None),
      "fetch GET example.com -> 0 (bucket=none, ms=3, error=private)"
    );
    // a selection rides the same line: picked/chunks, a skip when the page fit,
    // and a machine code when the batch could not run
    let picked = SelectReport {
      selected: true,
      chunks: 48,
      picked: 12,
      capped: true,
      error: None,
    };
    assert_eq!(
      fetch_log_line("example.com", 200, 4096, 40000, "html", 900, None, Some(&picked)),
      "fetch GET example.com -> 200 (bytes=4096, chars=40000, sel=12/48 capped, bucket=html, ms=900)"
    );
    let fits = SelectReport {
      error: Some("fits".to_string()),
      ..SelectReport::default()
    };
    assert_eq!(
      fetch_log_line("example.com", 200, 10, 900, "html", 40, None, Some(&fits)),
      "fetch GET example.com -> 200 (bytes=10, chars=900, sel=skip:fits, bucket=html, ms=40)"
    );
    let nokey = SelectReport {
      error: Some("nokey".to_string()),
      ..SelectReport::default()
    };
    assert_eq!(
      fetch_log_line("example.com", 200, 10, 40000, "html", 40, None, Some(&nokey)),
      "fetch GET example.com -> 200 (bytes=10, chars=40000, sel=failed:nokey, bucket=html, ms=40)"
    );
  }

  // The text file the plugin reads must match the glob its boot and periodic temp
  // sweeps already use, or an abandoned fetch's text is never swept.
  #[test]
  fn the_text_file_keeps_the_hop_sweep_glob() {
    let dir = PathBuf::from("/home/u/.local/share/noctalia/esper/sidecar");
    let body = hop_body_path(&dir);
    let text = format!("{}.txt", body.to_string_lossy());
    let name = Path::new(&text)
      .file_name()
      .unwrap()
      .to_string_lossy()
      .into_owned();
    assert!(name.starts_with("hop-") && name.ends_with(".tmp.txt"), "{}", name);
    // and it still lives in the plugin data dir root, not next to keys.json
    assert_eq!(Path::new(&text).parent().unwrap(), dir.parent().unwrap());
  }

  #[test]
  fn hop_journal_line_carries_bytes_and_milliseconds() {
    assert_eq!(
      hop_log_line("example.com", 200, 4096, 87),
      "egress hop GET example.com -> 200 (bytes=4096, ms=87)"
    );
    // a failed hop keeps the same shape, so the durable difference between "the
    // plugin sat on it" (small ms) and "the hop was slow" (big ms) is the number
    assert_eq!(
      hop_log_line("example.com", 0, 0, 3),
      "egress hop GET example.com -> 0 (bytes=0, ms=3)"
    );
  }

  #[test]
  fn the_daemon_temp_glob_matches_hop_bodies_and_text_files() {
    assert!(is_daemon_temp_name("hop-1-1.tmp"));
    assert!(is_daemon_temp_name("hop-1-1.tmp.txt"));
    // nothing else the plugin keeps at the data dir root may match
    assert!(!is_daemon_temp_name("history.json"));
    assert!(!is_daemon_temp_name("hop.txt")); // no hop- prefix
    assert!(!is_daemon_temp_name("xhop-1.tmp")); // prefix must lead
    assert!(!is_daemon_temp_name("hop-1tmpx")); // no .tmp segment
    assert!(!is_daemon_temp_name("esper-req-1.tmp")); // plugin-owned class
    // "hop-1.tmpx" matches too: the shell glob hop-*.tmp* matches it as well, so
    // the daemon predicate must agree with the plugin's sweep glob exactly
    assert!(is_daemon_temp_name("hop-1.tmpx"));
  }

  #[tokio::test]
  async fn sweep_once_deletes_only_old_daemon_temps() {
    let root = std::env::temp_dir().join(format!("esper-sweep-test-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).unwrap();
    std::fs::write(root.join("hop-1-1.tmp"), b"body").unwrap();
    std::fs::write(root.join("hop-1-1.tmp.txt"), b"text").unwrap();
    std::fs::write(root.join("hop-2-2.tmp"), b"body").unwrap();
    std::fs::write(root.join("history.json"), b"{}").unwrap();
    std::fs::write(root.join("esper-req-9.tmp"), b"req").unwrap();
    let now = std::time::SystemTime::now();
    let min_age = Duration::from_secs(SWEEP_MIN_AGE_SECS);
    // nothing is old enough yet: the age gate protects in-flight hops
    assert_eq!(sweep_once(&root, min_age, now).await, 0);
    assert!(root.join("hop-1-1.tmp").exists());
    // aged past the gate: exactly the daemon temp files go, the rest stays
    let later = now + Duration::from_secs(SWEEP_MIN_AGE_SECS + 60);
    assert_eq!(sweep_once(&root, min_age, later).await, 3);
    assert!(!root.join("hop-1-1.tmp").exists());
    assert!(!root.join("hop-1-1.tmp.txt").exists());
    assert!(!root.join("hop-2-2.tmp").exists());
    assert!(root.join("history.json").exists());
    assert!(root.join("esper-req-9.tmp").exists());
    // a missing root is not an error (the daemon may run before any hop exists)
    assert_eq!(
      sweep_once(&root.join("nope"), min_age, later).await,
      0
    );
    let _ = std::fs::remove_dir_all(&root);
  }

  #[test]
  fn embed_batch_shape_check_pins_the_caps() {
    assert_eq!(embed_batch_check(false, 0), Some("input count out of range"));
    assert_eq!(
      embed_batch_check(true, EMBED_BATCH_MAX_INPUTS + 1),
      Some("input count out of range")
    );
    assert_eq!(
      embed_batch_check(true, 1),
      Some("scores mode needs a query plus at least one input")
    );
    assert_eq!(
      embed_batch_check(false, EMBED_VECTORS_MAX_INPUTS + 1),
      Some("vectors mode is capped at 16 inputs - ask for scores")
    );
    // the allowed shapes
    assert_eq!(embed_batch_check(false, 1), None);
    assert_eq!(embed_batch_check(false, EMBED_VECTORS_MAX_INPUTS), None);
    assert_eq!(embed_batch_check(true, 2), None);
    assert_eq!(embed_batch_check(true, EMBED_BATCH_MAX_INPUTS), None);
  }

  #[test]
  fn collect_due_moves_only_due_entries_once() {
    let mut st = ReminderState::default();
    st.map.insert(
      "a".to_string(),
      ReminderEntry { fire_at: 100, text: "a".to_string() },
    );
    st.map.insert(
      "b".to_string(),
      ReminderEntry { fire_at: 200, text: "b".to_string() },
    );
    collect_due(&mut st, 150);
    assert_eq!(st.map.len(), 1);
    assert_eq!(st.fired.len(), 1);
    assert_eq!(st.fired[0].0, "a");
    // not due yet, and re-collecting does not re-fire
    collect_due(&mut st, 150);
    assert_eq!(st.fired.len(), 1);
    collect_due(&mut st, 200);
    assert_eq!(st.map.len(), 0);
    assert_eq!(st.fired.len(), 2);
    assert_eq!(st.fired[1].0, "b");
    // the fired buffer is capped
    let mut st2 = ReminderState::default();
    for i in 0..(REMINDER_FIRED_MAX + 10) {
      st2.map.insert(
        format!("r{}", i),
        ReminderEntry { fire_at: 1, text: String::new() },
      );
    }
    collect_due(&mut st2, 10);
    assert_eq!(st2.fired.len(), REMINDER_FIRED_MAX);
  }

  #[test]
  fn tools_snapshot_sees_only_json_manifests() {
    let root = std::env::temp_dir().join(format!("esper-tools-test-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).unwrap();
    std::fs::write(root.join("a.json"), b"{}").unwrap();
    std::fs::write(root.join("b.json"), b"[]").unwrap();
    std::fs::write(root.join("notes.txt"), b"x").unwrap();
    let snap = tools_snapshot(&root);
    assert_eq!(snap.len(), 2);
    assert!(snap.contains_key("a.json") && snap.contains_key("b.json"));
    assert!(!snap.contains_key("notes.txt"));
    // a missing dir is an empty snapshot, not an error
    assert!(tools_snapshot(&root.join("nope")).is_empty());
    let _ = std::fs::remove_dir_all(&root);
  }

  #[test]
  fn the_hello_event_carries_the_wire_protocol() {
    let hello = format!(
      "{{\"type\":\"hello\",\"protocol\":{},\"version\":\"{}\"}}",
      PROTOCOL,
      env!("CARGO_PKG_VERSION")
    );
    let parsed: serde_json::Value = serde_json::from_str(&hello).unwrap();
    assert_eq!(parsed["type"], "hello");
    assert_eq!(parsed["protocol"], PROTOCOL);
  }

  #[test]
  fn an_empty_lua_table_decodes_as_an_empty_vec() {
    // noctalia.json.encode renders an empty Lua table as "{}" (array vs object
    // is decided by lua_objlen), so an empty plugin-side list arrives as a JSON
    // object; the relay's Vec fields must accept it as empty, not 400 the body
    let req: SttTranscribeReq = serde_json::from_str(
      r#"{"url":"https://api.mistral.ai/v1/audio/transcriptions","model":"m","bias":{},"wav":"/tmp/x.wav"}"#,
    )
    .expect("\"bias\":{} must decode as an empty list");
    assert!(req.bias.is_empty());
    let req: SttTranscribeReq = serde_json::from_str(
      r#"{"url":"u","model":"m","bias":["a","b"],"wav":"/tmp/x.wav"}"#,
    )
    .unwrap();
    assert_eq!(req.bias, vec!["a".to_string(), "b".to_string()]);
    // a NON-empty object is still a type error, not silently empty
    assert!(serde_json::from_str::<SttTranscribeReq>(
      r#"{"url":"u","model":"m","bias":{"a":1},"wav":"/tmp/x.wav"}"#
    )
    .is_err());
    // the same leniency covers the other relay Vec fields
    let live: SttLiveStartReq = serde_json::from_str(r#"{"url":"wss://x/","bias":{}}"#).unwrap();
    assert!(live.bias.is_empty());
    let emb: EmbedBatchReq =
      serde_json::from_str(r#"{"url":"https://x/","model":"m","input":{}}"#).unwrap();
    assert!(emb.input.is_empty());
    let rem: RemindersSyncReq = serde_json::from_str(r#"{"reminders":{}}"#).unwrap();
    assert!(rem.reminders.is_empty());
  }
}
