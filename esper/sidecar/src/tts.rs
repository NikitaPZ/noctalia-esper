// tts.rs - the /tts/* session routes: raw-PCM pipe into ONE spawned player per session, bounded stop slices (the shell caps any plugin HTTP request at 30s), and the provider audio fetch with key injection. Shared items come from the crate root.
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

pub(crate) const TTS_AUDIO_MAX_BYTES: usize = 8 * 1024 * 1024;
// a TTS session never outlives this: it is the drain long-poll's internal cap and
// the player worker's own backstop, aligned with the plugin's 300s "tts" ladder
// arm so neither side gives up first
pub(crate) const TTS_SESSION_MAX_SECS: u64 = 300;
// /tts/stop answers bounded SLICES, not one session-long poll: the shell caps any
// noctalia.http request at 30s hard (the plugin's timeout_ms is ignored), so a
// 300s poll is killed mid-drain and the plugin reads "stop: no answer". 25s per
// call leaves margin for loopback latency under that cap; the plugin re-issues
// from its response callback until an answer says done. Twin of
// defs.SIDECAR_TTS_STOP_SLICE_SECONDS.
pub(crate) const TTS_STOP_SLICE_SECS: u64 = 25;
// One push-to-talk recording is 16 kHz mono s16: ~32 KiB/s, so 300s of speech is
// under 10 MiB. 32 MiB bounds what a transcription request can read off disk while
// staying far above any recording the plugin will produce.
pub(crate) struct TtsState {
  pub(crate) active: bool,
  // bumped on every reset: a drain worker whose gen no longer matches exits
  pub(crate) gen: u64,
  pub(crate) player: Option<tokio::process::Child>,
  pub(crate) stdin: Option<tokio::process::ChildStdin>,
  pub(crate) next_seq_to_play: u64,
  pub(crate) chunks: HashMap<u64, ChunkEntry>,
  pub(crate) played: u64,
  pub(crate) failed_seqs: Vec<u64>,
  // fixed by the first chunk's wav header
  pub(crate) sample_rate: Option<u32>,
  pub(crate) channels: Option<u16>,
  // the ladder entry that was found on PATH when the session started
  pub(crate) player_name: String,
  // /tts/stop was called: the queue may finish (until then an empty queue just
  // means the reply is still streaming in)
  pub(crate) stopping: bool,
  // when the CURRENT stop chain issued its first slice. The chain is polled in
  // bounded slices, so the 300s overall cap has to be measured from here and not
  // from the call that happens to be waiting (twin of the plugin's
  // SIDECAR_TTS_STOP_BUDGET_SECONDS).
  pub(crate) stop_started: Option<Instant>,
  // the drain worker finished the queue and the player exited
  pub(crate) drained: bool,
}

impl TtsState {
  pub(crate) fn new() -> Self {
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
  pub(crate) fn take_session(&mut self) -> Option<tokio::process::Child> {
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

pub(crate) fn parse_wav_layout(raw: &[u8]) -> Option<(u32, u16, usize, usize)> {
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
pub(crate) fn parse_wav_s16(raw: &[u8]) -> Option<(u32, u16, usize)> {
  parse_wav_layout(raw).map(|(rate, channels, offset, _len)| (rate, channels, offset))
}

// Saturating s16 gain in place on little-endian samples: 0 dB is the identity,
// and a boosted sample clips at the format's limits instead of wrapping around
// (a wrap is audible as a click). This replaces the per-chunk ffmpeg spawn the
// curl tier pays for its gain stage.
pub(crate) fn gain_s16(pcm: &mut [u8], gain_db: f64) {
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
pub(crate) fn decode_audio_response(raw: Vec<u8>) -> Result<Vec<u8>, String> {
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
pub(crate) const TTS_PLAYERS: [&str; 3] = ["pw-cat", "paplay", "ffplay"];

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

pub(crate) fn find_player() -> Option<&'static str> {
  TTS_PLAYERS.iter().copied().find(|name| command_on_path(name))
}

pub(crate) fn player_argv(name: &str, rate: u32, channels: u16) -> Vec<String> {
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
pub(crate) fn spawn_player(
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
pub(crate) async fn write_pcm(stdin: &mut tokio::process::ChildStdin, data: &[u8]) -> std::io::Result<()> {
  use tokio::io::AsyncWriteExt;
  stdin.write_all(data).await?;
  stdin.flush().await
}

#[derive(Serialize)]
pub(crate) struct TtsAck {
  pub(crate) ok: bool,
  #[serde(skip_serializing_if = "Option::is_none")]
  pub(crate) queued: Option<u64>,
  #[serde(skip_serializing_if = "Option::is_none")]
  pub(crate) error: Option<&'static str>,
}

#[derive(Serialize)]
pub(crate) struct TtsStopBody {
  pub(crate) ok: bool,
  // always serialized: false means "this slice expired, the session is still
  // draining, call again" (a 0.5.0 daemon omits the field entirely)
  pub(crate) done: bool,
  pub(crate) played: u64,
  pub(crate) failed: Vec<u64>,
  #[serde(skip_serializing_if = "Option::is_none")]
  pub(crate) error: Option<&'static str>,
}

#[derive(Deserialize)]
pub(crate) struct TtsChunkReq {
  pub(crate) url: String,
  // the exact JSON body the plugin would have curled itself: only
  // response_format differs on this path (wav instead of opus)
  pub(crate) body: String,
  #[serde(default)]
  pub(crate) gain_db: f64,
  pub(crate) seq: u64,
}

// What the drain worker should do next. Computed under the lock, acted on
// outside it (writing to the player can block on the player).
pub(crate) enum TtsStep {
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
pub(crate) async fn tts_start(State(state): State<AppState>, headers: HeaderMap) -> Response {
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
pub(crate) async fn tts_chunk(State(state): State<AppState>, req: Request) -> Response {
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
pub(crate) async fn tts_stop(State(state): State<AppState>, headers: HeaderMap) -> Response {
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
pub(crate) async fn tts_abort(State(state): State<AppState>, headers: HeaderMap) -> Response {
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

pub(crate) const TTS_ERROR_GIST_MAX: usize = 160;

// Reduce a provider error body to one short, log-safe phrase: the error type plus
// its message when the body is the usual {"object":"error",...}, else the body's
// whitespace-collapsed head. Never a key (that travels as a header) and never the
// whole payload.
pub(crate) fn error_gist(body: &str) -> String {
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
pub(crate) async fn fetch_tts_audio(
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

pub(crate) async fn tts_fetch(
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
pub(crate) async fn tts_drain_worker(state: AppState, gen: u64) {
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
