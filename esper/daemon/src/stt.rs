// stt.rs - the /stt/* routes: push-to-talk transcribe (multipart built daemon-side) and the live-mic websocket bridge (pw-record spawn, realtime websocket, SSE event feed). Shared items come from the crate root.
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
use serde_json::json;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

pub(crate) struct LiveState {
  pub(crate) gen: u64,
  // one pre-serialized JSON object per line, drained by the SSE subscriber
  pub(crate) events: Vec<String>,
  pub(crate) bytes: usize,
  pub(crate) finished: bool,
  pub(crate) stop: bool,
  pub(crate) abort: bool,
}

impl LiveState {
  pub(crate) fn new() -> Self {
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
  pub(crate) fn begin(&mut self) -> u64 {
    self.gen += 1;
    self.events.clear();
    self.bytes = 0;
    self.finished = false;
    self.stop = false;
    self.abort = false;
    self.gen
  }
  pub(crate) fn push(&mut self, gen: u64, line: String) {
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
  pub(crate) fn finish(&mut self, gen: u64) {
    if self.gen == gen {
      self.finished = true;
    }
  }
  pub(crate) fn cancelled(&self, gen: u64) -> bool {
    self.gen != gen || self.abort
  }
  pub(crate) fn stop_requested(&self, gen: u64) -> bool {
    self.gen == gen && self.stop
  }
}

#[derive(Deserialize)]
pub(crate) struct SttLiveStartReq {
  pub(crate) url: String,
  #[serde(default)]
  pub(crate) model: String,
  #[serde(default)]
  pub(crate) language: String,
  #[serde(default, deserialize_with = "de_luau_vec")]
  pub(crate) bias: Vec<String>,
  #[serde(default)]
  pub(crate) sample_rate: u32,
  // pulse source name; empty means the default source
  #[serde(default)]
  pub(crate) mic_target: String,
}

#[derive(Serialize)]
pub(crate) struct SttLiveAck {
  pub(crate) ok: bool,
  #[serde(skip_serializing_if = "Option::is_none")]
  pub(crate) error: Option<&'static str>,
}

// What one provider websocket event means for the session. Kept separate from the
// socket loop so the mapping - the part that must stay identical to the old python
// bridge - is unit-tested instead of only exercised live.
#[derive(Default)]
pub(crate) struct MappedEvent {
  // the bridge's stdout line shapes: ready / delta / turn / done / error
  pub(crate) lines: Vec<serde_json::Value>,
  // session.created: the session fields freeze once audio starts, so the update
  // must go out before the first append
  pub(crate) send_update: bool,
  // turn.end (or the mic giving up): stop capture, close the input side
  pub(crate) finalize: bool,
  // transcription.done: the terminal event, with the final text
  pub(crate) done: Option<(String, String)>,
  pub(crate) error: Option<String>,
}

pub(crate) fn map_provider_event(raw: &str, acc: &mut String) -> MappedEvent {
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
pub(crate) fn stt_mic_argv(rate: u32, target: &str) -> Option<Vec<String>> {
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

pub(crate) fn spawn_mic(rate: u32, target: &str) -> Result<tokio::process::Child, String> {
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

pub(crate) async fn push_live(state: &AppState, gen: u64, value: serde_json::Value) {
  let mut live = state.live.lock().await;
  live.push(gen, value.to_string());
}

// PROTOCOL 15: tape a live-mic utterance for contextual TTS (voicetape/): write
// the captured pcm as one 16 kHz mono wav and return the bare file name; the
// caller pushes it as a `tape` event so the plugin can index the voice turn.
// Skipped for aborted sessions (barge-in) and empty captures.
pub(crate) async fn save_live_tape(
  state: &AppState,
  gen: u64,
  tape: &[u8],
  rate: u32,
) -> Option<String> {
  if tape.is_empty() || state.live.lock().await.cancelled(gen) {
    return None;
  }
  let millis = std::time::SystemTime::now()
    .duration_since(std::time::UNIX_EPOCH)
    .map(|d| d.as_millis())
    .unwrap_or(0);
  let name = format!("u-{}-{}.wav", gen, millis);
  let dir = daemon_root(&state.dir).join("voicetape");
  match tokio::fs::create_dir_all(&dir).await {
    Ok(()) => match std::fs::write(dir.join(&name), wav_wrap(tape, rate, 1)) {
      Ok(()) => {
        eprintln!("stt live taped {} bytes as voicetape/{}", tape.len(), name);
        Some(name)
      }
      Err(e) => {
        eprintln!("stt live tape write failed: {}", e);
        None
      }
    },
    Err(e) => {
      eprintln!("stt live tape dir failed: {}", e);
      None
    }
  }
}

// POST /stt/live/start: begin a session (its events land in the buffer the SSE
// feed drains). Answers as soon as the worker is spawned - the plugin then
// subscribes, so a slow handshake never blocks a callback.
pub(crate) async fn stt_live_start(State(state): State<AppState>, req: Request) -> Response {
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
pub(crate) async fn stt_live_stop(State(state): State<AppState>, headers: HeaderMap) -> Response {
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
pub(crate) async fn stt_live_abort(State(state): State<AppState>, headers: HeaderMap) -> Response {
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
pub(crate) async fn stt_live_events(State(state): State<AppState>, headers: HeaderMap) -> Response {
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

pub(crate) async fn stt_live_worker(state: AppState, gen: u64, ask: SttLiveStartReq, rate: u32) {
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

pub(crate) async fn stt_live_run(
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
  // PROTOCOL 15: the captured pcm, taped on a clean done (voicetape/)
  let mut tape: Vec<u8> = Vec::new();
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
          if let Some(name) = save_live_tape(state, gen, &tape, rate).await {
            push_live(state, gen, serde_json::json!({"type": "tape", "file": name})).await;
          }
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
              // tape the utterance BEFORE the done event, so the plugin can
              // index the voice turn when the final transcript lands
              if let Some(name) = save_live_tape(state, gen, &tape, rate).await {
                push_live(state, gen, serde_json::json!({"type": "tape", "file": name})).await;
              }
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
            if tape.len() + pcm.len() <= STT_LIVE_TAPE_MAX_BYTES {
              tape.extend_from_slice(&pcm);
            }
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

pub(crate) async fn read_mic(pipe: &mut tokio::process::ChildStdout, want: usize) -> Option<Vec<u8>> {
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
#[derive(Deserialize)]
pub(crate) struct SttTranscribeReq {
  // the transcription endpoint the plugin pinned (plugin owns every URL decision)
  pub(crate) url: String,
  pub(crate) model: String,
  #[serde(default)]
  pub(crate) language: String,
  // keyphrases from memory, sent as repeated context_bias fields
  #[serde(default, deserialize_with = "de_luau_vec")]
  pub(crate) bias: Vec<String>,
  // wav to upload; must resolve inside the plugin data dir
  pub(crate) wav: String,
}

#[derive(Serialize)]
pub(crate) struct SttReply {
  pub(crate) ok: bool,
  pub(crate) status: u16,
  pub(crate) body: String,
}

// A live-mic target is a WEBSOCKET url: wss to a remote host, or ws to loopback
// (the plugin owns the decision, this only refuses what can never be a provider
// socket - a plain http URL here would be dialled by a websocket client and fail
// after the session already started).
pub(crate) fn ws_target_allowed(url: &reqwest::Url) -> bool {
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
pub(crate) fn stt_wav_path(data_dir: &Path, raw: &str) -> Option<PathBuf> {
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
pub(crate) async fn stt_transcribe(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  // three clocks for the phase split below, and they must not be conflated:
  // ttfb starts at send(), so it covers DNS + connect + TLS + upload + the
  // provider's think time and is the ONLY number comparable with curl's
  // time_starttransfer. wavread is our own disk read (a cold multi-MB wav looks
  // exactly like a slow provider if it lands inside ttfb). total is the handler.
  let started = Instant::now();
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
  let wav_t = Instant::now();
  let audio = match tokio::fs::read(&wav).await {
    Ok(audio) if audio.len() <= STT_WAV_MAX_BYTES => audio,
    Ok(_) => return bad_request("wav over the transcription cap"),
    Err(e) => return bad_request(&format!("wav unreadable: {}", e)),
  };
  let wav_read = wav_t.elapsed();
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
  let send_t = Instant::now();
  let resp = match builder.send().await {
    Ok(resp) => resp,
    Err(e) => {
      let detail = format!("stt transport error: {}", e.without_url());
      eprintln!(
        "stt transcribe {} -> 0 (wav={} bytes, wavread={} ms, ttfb={} ms)",
        host,
        wav_bytes,
        wav_read.as_millis(),
        send_t.elapsed().as_millis()
      );
      return (StatusCode::BAD_GATEWAY, format!("{}\n", detail)).into_response();
    }
  };
  // headers are the provider's own think time; the body read is what is left of
  // the total. A slow run with a small ttfb is never the provider's fault.
  let ttfb = send_t.elapsed();
  let status = resp.status().as_u16();
  // its own clock: total - ttfb would fold the wav read and the form build back
  // into the body interval
  let body_t = Instant::now();
  let (body, trimmed) = read_capped_response(resp, STT_REPLY_MAX_BYTES).await;
  let body_read = body_t.elapsed();
  let total = started.elapsed();
  eprintln!(
    "stt transcribe {} -> {} (wav={} bytes, wavread={} ms, ttfb={} ms, body={} ms, total={} ms)",
    host,
    status,
    wav_bytes,
    wav_read.as_millis(),
    ttfb.as_millis(),
    body_read.as_millis(),
    total.as_millis()
  );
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

// ===== PROTOCOL 18: push-to-talk recorder, daemon-side =====
// The plugin used to spawn pw-record/arecord itself (plus a pid-file kill and
// a pkill -f backstop, plus ffmpeg for levels/gain). The daemon already owns
// pw-record for the live-mic bridge, so recording is data-plane work like
// playback: /stt/rec/start spawns the recorder into a data-dir wav,
// /stt/rec/stop kills the process group + the pkill backstop and optionally
// applies the gain, /stt/rec/levels runs volumedetect. One recorder at a time.

pub(crate) struct RecState {
  pub(crate) child: tokio::process::Child,
  pub(crate) wav: PathBuf,
  pub(crate) pid: u32,
}

// like stt_wav_path but for a wav that does not exist YET: the parent must
// canonicalize inside the data dir and the name must be a plain .wav
pub(crate) fn stt_rec_wav_path(data_dir: &Path, raw: &str) -> Option<PathBuf> {
  if raw.is_empty() || !raw.ends_with(".wav") || !raw.starts_with('/') {
    return None;
  }
  let p = Path::new(raw);
  use std::path::Component;
  if p.components().any(|c| matches!(c, Component::ParentDir)) {
    return None;
  }
  let base = data_dir.canonicalize().ok()?;
  let parent = p.parent()?.canonicalize().ok()?;
  if !parent.starts_with(&base) {
    return None;
  }
  Some(p.to_path_buf())
}

fn rec_pid_path(wav: &Path) -> PathBuf {
  let mut s = wav.to_string_lossy().into_owned();
  s.push_str(".pid");
  PathBuf::from(s)
}

// pw-record/arecord writing a WAV FILE (not --raw: push-to-talk uploads a wav
// to /stt/transcribe). Mirrors the old plugin-side command line. Returns
// either a direct argv or ("sh", "-c", script) when the pactl default-source
// substitution needs a shell.
fn stt_rec_argv(rate: u32, source: &str, wav: &Path) -> Option<Vec<String>> {
  let rate_s = rate.to_string();
  let wav_s = wav.to_string_lossy().into_owned();
  if command_on_path("pw-record") {
    if source.is_empty() {
      // the old shell fallback: pactl's default source resolved at spawn time
      let script = format!(
        "pw-record --rate {} --channels 1 --target \"$(pactl get-default-source 2>/dev/null)\" '{}'",
        rate_s,
        wav_s.replace('\'', "'\\''")
      );
      Some(vec!["sh".to_string(), "-c".to_string(), script])
    } else {
      Some(vec![
        "pw-record".to_string(),
        "--rate".to_string(),
        rate_s,
        "--channels".to_string(),
        "1".to_string(),
        "--target".to_string(),
        source.to_string(),
        wav_s,
      ])
    }
  } else if command_on_path("arecord") {
    let dev = if source.is_empty() { "default".to_string() } else { source.to_string() };
    Some(vec![
      "arecord".to_string(),
      "-D".to_string(),
      dev,
      "-f".to_string(),
      "S16_LE".to_string(),
      "-r".to_string(),
      rate_s,
      "-c".to_string(),
      "1".to_string(),
      "-t".to_string(),
      "wav".to_string(),
      wav_s,
    ])
  } else {
    None
  }
}

#[derive(Deserialize)]
struct RecStartReq {
  wav: String,
  #[serde(default)]
  source: String,
}

#[derive(Serialize)]
struct RecAck {
  ok: bool,
  #[serde(skip_serializing_if = "Option::is_none")]
  pid: Option<u32>,
  #[serde(skip_serializing_if = "Option::is_none")]
  error: Option<String>,
}

// POST /stt/rec/start {wav, source}: spawn the recorder detached into wav
pub(crate) async fn stt_rec_start(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::POST {
    return bad_request("POST only");
  }
  let raw = match read_capped_body(req.into_body(), 65536).await {
    Some(raw) => raw,
    None => return bad_request("body unreadable"),
  };
  let ask: RecStartReq = match serde_json::from_slice(&raw) {
    Ok(r) => r,
    Err(_) => return bad_request("rec body is not JSON"),
  };
  let dir = daemon_root(&state.dir);
  let Some(wav) = stt_rec_wav_path(&dir, &ask.wav) else {
    return bad_request("wav must be a .wav path inside the plugin data dir");
  };
  if ask.source.len() > 128 || ask.source.contains('\0') {
    return bad_request("bad source");
  }
  // supersede any active recorder first (one mic, one wav)
  {
    let mut rec = state.rec.lock().await;
    if let Some(mut old) = rec.take() {
      let pid = old.pid;
      unsafe {
        libc::kill(-(pid as i32), libc::SIGTERM);
      }
      let _ = tokio::time::timeout(Duration::from_secs(2), old.child.wait()).await;
      let _ = crate::remove_quietly(&rec_pid_path(&old.wav)).await;
    }
  }
  let _ = crate::remove_quietly(&wav).await;
  let pid_path = rec_pid_path(&wav);
  let _ = crate::remove_quietly(&pid_path).await;
  let Some(argv) = stt_rec_argv(16000, &ask.source, &wav) else {
    return Json(RecAck { ok: false, pid: None, error: Some("no mic (pw-record/arecord missing)".to_string()) }).into_response();
  };
  let mut command = {
    let mut c = tokio::process::Command::new(&argv[0]);
    for a in &argv[1..] {
      c.arg(a);
    }
    c
  };
  command
    .stdin(std::process::Stdio::null())
    .stdout(std::process::Stdio::null())
    .stderr(std::process::Stdio::null())
    .process_group(0)
    .kill_on_drop(true);
  let mut child = match command.spawn() {
    Ok(c) => c,
    Err(e) => return Json(RecAck { ok: false, pid: None, error: Some(format!("spawn: {}", e)) }).into_response(),
  };
  let pid = child.id().unwrap_or(0);
  let _ = std::fs::write(&pid_path, format!("{}\n", pid));
  state.rec.lock().await.replace(RecState { child, wav: wav.clone(), pid });
  eprintln!("esperd: rec start pid={} wav={}", pid, wav.display());
  Json(RecAck { ok: true, pid: Some(pid), error: None }).into_response()
}

#[derive(Deserialize)]
struct RecStopReq {
  wav: String,
  #[serde(default)]
  gain_db: f64,
  #[serde(default)]
  gain_path: String,
}

#[derive(Serialize)]
struct RecStopReply {
  ok: bool,
  // the wav to upload: the gained file when the gain applied, else the raw one
  path: String,
  #[serde(default)]
  gained: bool,
}

// POST /stt/rec/stop {wav, gain_db, gain_path}: kill the recorder (pid-file
// kill is implicit via the process group; the pkill -f backstop covers a lost
// state), then optionally apply the mic gain with ffmpeg
pub(crate) async fn stt_rec_stop(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::POST {
    return bad_request("POST only");
  }
  let raw = match read_capped_body(req.into_body(), 65536).await {
    Some(raw) => raw,
    None => return bad_request("body unreadable"),
  };
  let ask: RecStopReq = match serde_json::from_slice(&raw) {
    Ok(r) => r,
    Err(_) => return bad_request("rec body is not JSON"),
  };
  let dir = daemon_root(&state.dir);
  let Some(wav) = stt_rec_wav_path(&dir, &ask.wav) else {
    return bad_request("wav must be a .wav path inside the plugin data dir");
  };
  if ask.gain_db != 0.0 && !(ask.gain_db >= -30.0 && ask.gain_db <= 30.0) {
    return bad_request("bad gain_db");
  }
  let gain_path = if ask.gain_path.is_empty() {
    None
  } else {
    match stt_rec_wav_path(&dir, &ask.gain_path) {
      Some(g) => Some(g),
      None => return bad_request("gain_path must be a .wav path inside the plugin data dir"),
    }
  };
  // 1. kill the tracked recorder's process group
  {
    let mut rec = state.rec.lock().await;
    if let Some(mut old) = rec.take() {
      unsafe {
        libc::kill(-(old.pid as i32), libc::SIGTERM);
      }
      let _ = tokio::time::timeout(Duration::from_secs(2), old.child.wait()).await;
      unsafe {
        libc::kill(-(old.pid as i32), libc::SIGKILL);
      }
    }
  }
  // 2. pkill backstop for a lost/raced pid (the unique wav path in the cmdline)
  if command_on_path("pkill") {
    let pat = format!("pw-record.*{}", wav.to_string_lossy().replace('.', "\\."));
    let _ = tokio::process::Command::new("pkill")
      .arg("-f")
      .arg(&pat)
      .stdout(std::process::Stdio::null())
      .stderr(std::process::Stdio::null())
      .spawn();
  }
  let _ = crate::remove_quietly(&rec_pid_path(&wav)).await;
  tokio::time::sleep(Duration::from_millis(600)).await;
  // 3. optional gain
  if ask.gain_db != 0.0 {
    if let (Some(gp), true) = (gain_path, command_on_path("ffmpeg")) {
      if wav.is_file() {
        let child = tokio::process::Command::new("ffmpeg")
          .arg("-y")
          .arg("-loglevel")
          .arg("error")
          .arg("-i")
          .arg(&wav)
          .arg("-af")
          .arg(format!("volume={}dB", ask.gain_db))
          .arg(&gp)
          .stdin(std::process::Stdio::null())
          .stdout(std::process::Stdio::null())
          .stderr(std::process::Stdio::null())
          .kill_on_drop(true)
          .spawn();
        if let Ok(mut c) = child {
          let ok = matches!(
            tokio::time::timeout(Duration::from_secs(20), c.wait()).await,
            Ok(Ok(s)) if s.success()
          );
          if ok && gp.is_file() {
            return Json(RecStopReply { ok: true, path: gp.to_string_lossy().into_owned(), gained: true }).into_response();
          }
        }
      }
    }
  }
  Json(RecStopReply { ok: true, path: wav.to_string_lossy().into_owned(), gained: false }).into_response()
}

#[derive(Deserialize)]
struct RecLevelsReq {
  wav: String,
}

// POST /stt/rec/levels {wav}: ffmpeg volumedetect (stderr) for mic-gain tuning
pub(crate) async fn stt_rec_levels(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::POST {
    return bad_request("POST only");
  }
  let raw = match read_capped_body(req.into_body(), 65536).await {
    Some(raw) => raw,
    None => return bad_request("body unreadable"),
  };
  let ask: RecLevelsReq = match serde_json::from_slice(&raw) {
    Ok(r) => r,
    Err(_) => return bad_request("rec body is not JSON"),
  };
  let dir = daemon_root(&state.dir);
  let Some(wav) = stt_wav_path(&dir, &ask.wav) else {
    return bad_request("wav must be an existing .wav inside the plugin data dir");
  };
  if !command_on_path("ffmpeg") {
    return Json(json!({"ok": false, "error": "ffmpeg missing"})).into_response();
  }
  let mut child = match tokio::process::Command::new("ffmpeg")
    .arg("-i")
    .arg(&wav)
    .arg("-af")
    .arg("volumedetect")
    .arg("-f")
    .arg("null")
    .arg("-")
    .stdin(std::process::Stdio::null())
    .stdout(std::process::Stdio::null())
    .stderr(std::process::Stdio::piped())
    .kill_on_drop(true)
    .spawn()
  {
    Ok(c) => c,
    Err(e) => return Json(json!({"ok": false, "error": format!("spawn: {}", e)})).into_response(),
  };
  let mut out = Vec::new();
  if let Some(mut stderr) = child.stderr.take() {
    let _ = stderr.take(8192).read_to_end(&mut out).await;
  }
  let _ = tokio::time::timeout(Duration::from_secs(10), child.wait()).await;
  Json(json!({"ok": true, "output": String::from_utf8_lossy(&out).into_owned()})).into_response()
}
