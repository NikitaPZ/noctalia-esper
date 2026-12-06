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
// defs.DAEMON_TTS_STOP_SLICE_SECONDS.
pub(crate) const TTS_STOP_SLICE_SECS: u64 = 25;
// PROTOCOL 15: a stream=true chunk is answered as SSE (speech.audio.delta /
// speech.audio.done). The pcm response format is raw f32le, mono 24 kHz -
// verified live 2026-12-04 against the provider (played as s16le it is
// full-scale noise: garbled and blown out) - so deltas are converted to s16le
// on arrival (f32le_to_s16le) and only then piped to the player, which keeps
// its raw-s16 contract; the plugin pairs stream=true with response_format
// pcm, and the daemon refuses the combination otherwise.
pub(crate) const TTS_STREAM_RATE: u32 = 24000;
pub(crate) const TTS_STREAM_CHANNELS: u16 = 1;
// Streaming playback starts the player before the chunk is generated, so the
// only thing between a provider hiccup and an audible hole is the audio already
// in the pipe. Playback therefore does not start until this much is in hand (a
// finished chunk always starts immediately). Provider delivery measures 8-11x
// realtime when healthy, so the pre-roll costs ~100 ms; one that has fallen
// behind simply keeps buffering until the chunk completes, which is the
// whole-chunk behavior instead of a hole.
pub(crate) const TTS_PREROLL_MS: u64 = 1000;
// The pre-roll waits for TTS_PREROLL_MS of AUDIO, so how long the user waits for
// the first word is (1 s / provider rate): ~100 ms at 10x, but 5-6 s at 0.2x,
// which is what made the start delay jump around once the provider got slow.
// Cap it by wall clock: start once either a second of audio is in hand or this
// deadline has passed since the first byte, whichever comes first. A fast
// provider is unchanged (a second of audio lands in ~100 ms); a slow one starts
// promptly and lets the underrun path handle the rest.
pub(crate) const TTS_PREROLL_MAX_MS: u64 = 500;
// A /tts/stop can overtake the /tts/chunk requests that were fired just before
// it: the plugin posts each chunk without waiting for its ack and then drains.
// So an empty queue right after a stop is NOT proof that nothing is coming -
// draining on it ended sessions with played=0 while their audio was still in
// flight. Hold the drain this long so those chunks can land.
pub(crate) const TTS_STOP_GRACE_MS: u64 = 1500;
// per-chunk cap on accumulated streamed samples (same order as
// TTS_AUDIO_MAX_BYTES, which bounds a whole non-streamed body)
pub(crate) const TTS_STREAM_MAX_BYTES: usize = 8 * 1024 * 1024;
// PROTOCOL 15: conversation_history budget - per voicetape file and total
// across the turns spliced into one chunk request (they ride base64)
pub(crate) const TTS_HISTORY_FILE_MAX_BYTES: usize = 4 * 1024 * 1024;
pub(crate) const TTS_HISTORY_TOTAL_MAX_BYTES: usize = 8 * 1024 * 1024;
pub(crate) const TTS_HISTORY_MAX_TURNS: usize = 4;
// PROTOCOL 15: save_as cap - a session's played audio is kept as one wav only
// while it stays under this (the docs' 10 MiB voice-sample cap is the ceiling
// that matters if a tape file is ever re-cloned)
pub(crate) const TTS_SAVE_MAX_BYTES: usize = 8 * 1024 * 1024;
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
  // fixed by the first chunk's wav header (non-stream) or by the fixed pcm
  // layout (stream: mono 24 kHz, f32le converted to s16le on arrival)
  pub(crate) sample_rate: Option<u32>,
  pub(crate) channels: Option<u16>,
  // PROTOCOL 15: fixed by the FIRST chunk's body - true when that chunk asked
  // stream=true (SSE audio deltas, raw pcm). A later chunk disagreeing fails.
  pub(crate) stream_mode: bool,
  // PROTOCOL 15: played samples of the whole session, accumulated for save_as
  pub(crate) session_pcm: Vec<u8>,
  // PROTOCOL 15: bare file name in voicetape/; the drained session's audio is
  // written there as one wav (contextual-TTS history source)
  pub(crate) save_as: Option<String>,
  // the ladder entry that was found on PATH when the session started
  pub(crate) player_name: String,
  // /tts/stop was called: the queue may finish (until then an empty queue just
  // means the reply is still streaming in)
  pub(crate) stopping: bool,
  // when the CURRENT stop chain issued its first slice. The chain is polled in
  // bounded slices, so the 300s overall cap has to be measured from here and not
  // from the call that happens to be waiting (twin of the plugin's
  // DAEMON_TTS_STOP_BUDGET_SECONDS).
  pub(crate) stop_started: Option<Instant>,
  // the drain worker finished the queue and the player exited
  pub(crate) drained: bool,
  // PROTOCOL 15 playback bookkeeping: bytes handed to the player pipe since it
  // spawned, when it spawned, and whether playback has outrun delivery in this
  // session (latched: the rest of the session then plays whole chunks).
  pub(crate) bytes_written: u64,
  pub(crate) spawned_at: Option<Instant>,
  pub(crate) starved: bool,
  // when the first audio byte of this session landed: the pre-roll deadline
  // (TTS_PREROLL_MAX_MS) is measured from here, not from the session start
  pub(crate) head_first_at: Option<Instant>,
  // in-flight /tts/chunk fetch tasks, so take_session can abort them: the gen
  // check only discards a late RESULT, the download itself used to run to
  // completion on the shared provider connection while the next session's
  // chunks competed with it (audit 2026-12-05: 39-45 s ttfb on leftovers of an
  // already-stopped session)
  pub(crate) fetch_tasks: Vec<tokio::task::JoinHandle<()>>,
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
      stream_mode: false,
      session_pcm: Vec::new(),
      save_as: None,
      player_name: String::new(),
      stopping: false,
      stop_started: None,
      drained: true,
      bytes_written: 0,
      spawned_at: None,
      starved: false,
      head_first_at: None,
      fetch_tasks: Vec::new(),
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
    self.stream_mode = false;
    self.session_pcm.clear();
    self.save_as = None;
    self.player_name.clear();
    self.stopping = false;
    self.stop_started = None;
    self.drained = true;
    self.bytes_written = 0;
    self.spawned_at = None;
    self.starved = false;
    self.head_first_at = None;
    // abort in-flight chunk fetches: the gen check discards their results,
    // but the downloads themselves kept running and held the shared h2
    // connection while the next session fetched (audit 2026-12-05)
    for task in self.fetch_tasks.drain(..) {
      task.abort();
    }
    self.player.take()
  }

  // Bytes per second of one session format (s16 = 2 bytes per sample).
  pub(crate) fn audio_bps(rate: u32, channels: u16) -> u64 {
    (rate as u64) * (channels as u64) * 2
  }

  // Audio accepted for playback that has not reached the pipe yet - the
  // reservoir a pre-roll draws on. Every queued chunk is one continuous stream,
  // so they sum.
  pub(crate) fn buffered_bytes(&self) -> u64 {
    self
      .chunks
      .values()
      .filter_map(|e| e.samples.as_ref().map(|s| s.len().saturating_sub(e.played_bytes)))
      .map(|n| n as u64)
      .sum()
  }

  pub(crate) fn preroll_bytes(rate: u32, channels: u16) -> u64 {
    Self::audio_bps(rate, channels).saturating_mul(TTS_PREROLL_MS) / 1000
  }

  // A stop that finds an empty queue is not proof the session is finished: the
  // plugin posts chunks without waiting for their acks, so one can still be in
  // flight (TTS_STOP_GRACE_MS). Only a stop whose grace has elapsed may drain.
  pub(crate) fn drain_settled(&self) -> bool {
    if !self.stopping {
      return false;
    }
    match self.stop_started {
      Some(started) => started.elapsed() >= Duration::from_millis(TTS_STOP_GRACE_MS),
      None => true,
    }
  }

  // May playback start? A running player is never gated again, a finished head
  // chunk always starts (whole-chunk playback), and a session that already
  // starved stays whole-chunk for the rest of its life.
  pub(crate) fn preroll_ready(&self, rate: u32, channels: u16, head_done: bool) -> bool {
    self.player.is_some()
      || self.starved
      || head_done
      || self.buffered_bytes() >= Self::preroll_bytes(rate, channels)
      || self.preroll_deadline_passed()
  }

  // The byte threshold above is the fast path; this is the guarantee that a slow
  // provider cannot stretch the wait for the first word indefinitely.
  pub(crate) fn preroll_deadline_passed(&self) -> bool {
    self
      .head_first_at
      .map_or(false, |t| t.elapsed() >= Duration::from_millis(TTS_PREROLL_MAX_MS))
  }

  // Whole-chunk playback is the right answer while the provider is behind, but it
  // must not condemn the rest of the session: once two pre-rolls of audio are
  // queued (2 s), the player cannot underrun for a while, so partial playback
  // resumes and each sentence starts on its first bytes again.
  pub(crate) fn reservoir_recovered(&self, rate: u32, channels: u16) -> bool {
    self.buffered_bytes() >= Self::preroll_bytes(rate, channels).saturating_mul(2)
  }

  // Playback has outrun delivery when the player has been consuming for longer
  // than the pipe can cover. The 200 ms slack absorbs the player's own startup
  // latency, so a healthy session never latches. Only when nothing is queued:
  // audio still in the chunk slots but not yet written is drain lag (a later
  // chunk done while the head is in flight), not the provider falling behind -
  // latching on it made this check and the recovery check (queue depth) true at
  // the same time, so the latch and its clear toggled every drain tick (495
  // latches / 488 clears in one afternoon; 9 pairs within a single second).
  pub(crate) fn underran(&self) -> bool {
    if self.spawned_at.is_none() {
      return false;
    }
    let (Some(rate), Some(channels)) = (self.sample_rate, self.channels) else {
      return false;
    };
    if self.buffered_bytes() > 0 {
      return false;
    }
    let bps = Self::audio_bps(rate, channels);
    let consumed = bps.saturating_mul(self.spawned_at.unwrap().elapsed().as_millis() as u64) / 1000;
    consumed > self.bytes_written.saturating_add(bps / 5)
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

// The provider's pcm stream format is f32le mono 24 kHz (NOT s16le - verified
// live 2026-12-04: the byte stream has a zero high half every 4 bytes and reads
// as a smooth waveform in [-1, 1] only as f32). The player contract is raw
// s16le, so streamed deltas are converted here: clamp to [-1, 1], scale to
// s16, saturate (a NaN casts to 0). Input length must be 4-byte aligned; the
// caller carries any trailing partial float.
pub(crate) fn f32le_to_s16le(pcm: &[u8]) -> Vec<u8> {
  let mut out = Vec::with_capacity(pcm.len() / 2);
  for frame in pcm.chunks_exact(4) {
    let f = f32::from_le_bytes([frame[0], frame[1], frame[2], frame[3]]);
    let scaled = (f.clamp(-1.0, 1.0) * 32767.0).round();
    out.extend_from_slice(&(scaled as i16).to_le_bytes());
  }
  out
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

// ===== PROTOCOL 15 helpers =====

// One parsed SSE `data:` payload of a stream=true /audio/speech response. The
// provider frames events as speech.audio.delta (base64 audio_data, top-level
// or nested under "data") / speech.audio.done; the SDK also shows an `event`
// field, so both that and `type` are accepted as the kind. Anything else
// (heartbeats, comments, non-JSON) is Ignore, never a session failure.
pub(crate) enum StreamEvent {
  Audio(Vec<u8>),
  Done,
  Error(String),
  Ignore,
}

pub(crate) fn parse_sse_data(payload: &str) -> StreamEvent {
  let p = payload.trim();
  if p == "[DONE]" {
    return StreamEvent::Done;
  }
  let Ok(v) = serde_json::from_str::<serde_json::Value>(p) else {
    return StreamEvent::Ignore;
  };
  let kind = v
    .get("event")
    .and_then(|x| x.as_str())
    .or_else(|| v.get("type").and_then(|x| x.as_str()))
    .unwrap_or("");
  match kind {
    "speech.audio.done" => StreamEvent::Done,
    "error" => StreamEvent::Error(error_gist(p)),
    _ => {
      let b64 = v
        .get("audio_data")
        .and_then(|x| x.as_str())
        .or_else(|| {
          v.get("data")
            .and_then(|d| d.get("audio_data"))
            .and_then(|x| x.as_str())
        });
      match b64 {
        Some(s) => match base64::engine::general_purpose::STANDARD.decode(s) {
          Ok(bytes) => StreamEvent::Audio(bytes),
          Err(_) => StreamEvent::Error("bad base64 in audio delta".to_string()),
        },
        None => StreamEvent::Ignore,
      }
    }
  }
}

// Wrap raw s16le samples in a minimal RIFF header so a saved session can be
// re-read by parse_wav_layout (and re-cloned or transcribed). Round-trip is
// unit-tested in main.rs.
pub(crate) fn wav_wrap(pcm: &[u8], rate: u32, channels: u16) -> Vec<u8> {
  let data_len = pcm.len() as u32;
  let mut out = Vec::with_capacity(44 + pcm.len());
  out.extend_from_slice(b"RIFF");
  out.extend_from_slice(&(36 + data_len).to_le_bytes());
  out.extend_from_slice(b"WAVE");
  out.extend_from_slice(b"fmt ");
  out.extend_from_slice(&16u32.to_le_bytes());
  out.extend_from_slice(&1u16.to_le_bytes()); // PCM
  out.extend_from_slice(&channels.to_le_bytes());
  out.extend_from_slice(&rate.to_le_bytes());
  out.extend_from_slice(&(rate * channels as u32 * 2).to_le_bytes());
  out.extend_from_slice(&(channels * 2).to_le_bytes());
  out.extend_from_slice(&16u16.to_le_bytes());
  out.extend_from_slice(b"data");
  out.extend_from_slice(&data_len.to_le_bytes());
  out.extend_from_slice(pcm);
  out
}

// One conversation_history turn the plugin names: a bare file in voicetape/
// plus, for assistant turns, the text that was spoken (required by the schema).
#[derive(Deserialize, Clone)]
pub(crate) struct TtsHistoryTurn {
  pub(crate) role: String,
  pub(crate) file: String,
  #[serde(default)]
  pub(crate) text: String,
}

// Build the conversation_history array from voicetape files. Enforces the
// documented contract (oldest first, strictly alternating, ending on a user
// turn, assistant turns carry text) so a malformed list fails the chunk here
// instead of as a provider 400; reads the audio files itself because a
// multi-MB base64 body must never cross into the plugin. Pure apart from the
// file reads, so it is unit-tested against a temp dir.
pub(crate) fn build_conversation_history(
  vt_dir: &Path,
  turns: &[TtsHistoryTurn],
) -> Result<serde_json::Value, String> {
  if turns.is_empty() {
    return Ok(serde_json::Value::Null);
  }
  if turns.len() > TTS_HISTORY_MAX_TURNS {
    return Err("history too long".to_string());
  }
  if turns.last().map(|t| t.role.as_str()) != Some("user") {
    return Err("history must end on a user turn".to_string());
  }
  let base = vt_dir.canonicalize().map_err(|_| "voicetape dir missing".to_string())?;
  let mut arr = Vec::with_capacity(turns.len());
  let mut total = 0usize;
  for (i, t) in turns.iter().enumerate() {
    if i > 0 && t.role == turns[i - 1].role {
      return Err("history turns must alternate".to_string());
    }
    if t.role != "user" && t.role != "assistant" {
      return Err("bad history role".to_string());
    }
    if !bare_ok(&t.file) {
      return Err("bad history file name".to_string());
    }
    let path = vt_dir
      .join(&t.file)
      .canonicalize()
      .map_err(|_| "history file missing".to_string())?;
    if !path.starts_with(&base) || !path.is_file() {
      return Err("history file outside voicetape".to_string());
    }
    // capped at TTS_HISTORY_FILE_MAX_BYTES, so a sync read is a few ms at most
    let bytes = std::fs::read(&path).map_err(|_| "history file unreadable".to_string())?;
    if bytes.len() > TTS_HISTORY_FILE_MAX_BYTES {
      return Err("history file too large".to_string());
    }
    total += bytes.len();
    if total > TTS_HISTORY_TOTAL_MAX_BYTES {
      return Err("history too large".to_string());
    }
    let b64 = base64::engine::general_purpose::STANDARD.encode(&bytes);
    let turn = match t.role.as_str() {
      "user" => serde_json::json!({ "role": "user", "audio": { "data": b64 } }),
      _ => {
        if t.text.is_empty() {
          return Err("assistant history turn needs text".to_string());
        }
        serde_json::json!({ "role": "assistant", "text": t.text, "audio": { "data": b64 } })
      }
    };
    arr.push(turn);
  }
  Ok(serde_json::Value::Array(arr))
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

// Grow one pipe to `want` bytes (Linux F_SETPIPE_SZ; the unprivileged ceiling is
// fs.pipe-max-size, 1 MiB here). Returns the size actually set, or None when the
// call is unsupported/failed - the caller then simply keeps the default 64 KiB.
// Pages are allocated lazily on write, so a big pipe costs nothing for a short
// session.
#[cfg(target_os = "linux")]
pub(crate) fn grow_pipe_to(fd: std::os::unix::io::RawFd, want: libc::c_int) -> Option<libc::c_int> {
  let cur = unsafe { libc::fcntl(fd, libc::F_GETPIPE_SZ) };
  if cur < 0 || cur >= want {
    return None;
  }
  let got = unsafe { libc::fcntl(fd, libc::F_SETPIPE_SZ, want) };
  if got >= 0 {
    Some(got)
  } else {
    None
  }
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
      // The player pipe is the session's only playback reservoir: the player
      // drains it into its own (small) device buffer as fast as data arrives,
      // so the default 64 KiB (~1.4 s of 24 kHz s16 mono) is all that stands
      // between a provider-side SSE stall and an audible underrun. The pcm
      // stream arrives in bursts with multi-second gaps (measured live), so
      // grow the pipe to 1 MiB (~21 s of audio) before the first write; a
      // resize failure just keeps the default and playback still works.
      #[cfg(target_os = "linux")]
      {
        use std::os::unix::io::AsRawFd;
        const PIPE_WANT: libc::c_int = 1024 * 1024;
        match grow_pipe_to(stdin.as_raw_fd(), PIPE_WANT) {
          Some(got) => eprintln!("tts player pipe grown to {} bytes", got),
          None => eprintln!("tts player pipe resize to {} failed, keeping default", PIPE_WANT),
        }
      }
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
  // the exact JSON body the plugin would have curled itself: on the relay path
  // response_format is wav (whole-body chunks) or pcm (PROTOCOL 15 stream=true
  // chunks, raw s16le deltas); stream/expressiveness ride in here untouched
  pub(crate) body: String,
  #[serde(default)]
  pub(crate) gain_db: f64,
  pub(crate) seq: u64,
  // PROTOCOL 15: optional conversation_history turns; the daemon reads the
  // named voicetape files, base64s them and splices the array into `body`
  // before sending (a multi-MB audio history must never cross the loopback)
  #[serde(default)]
  pub(crate) history: Vec<TtsHistoryTurn>,
}

// What the drain worker should do next. Computed under the lock, acted on
// outside it (writing to the player can block on the player). `complete` on a
// Play means this write drains the chunk (done && fully played), so the worker
// advances next_seq_to_play after the write lands.
pub(crate) enum TtsStep {
  Wait,
  Drain,
  Gone,
  Play {
    seq: u64,
    data: Vec<u8>,
    stdin: Option<tokio::process::ChildStdin>,
    complete: bool,
  },
  Fail {
    seq: u64,
    reason: String,
  },
}

// PROTOCOL 15: /tts/start accepts an optional save_as (a bare name in
// voicetape/); when set, the drained session's played audio is written there as
// one wav, so the plugin can later send it as a conversation_history turn.
#[derive(Deserialize)]
pub(crate) struct TtsStartReq {
  #[serde(default)]
  pub(crate) save_as: Option<String>,
}

// POST /tts/start: take the single session slot. This is also the plugin's cheap
// relay-liveness check, so it answers fast and spawns nothing - the player's rate
// and channel count are only known once the first audio arrives.
pub(crate) async fn tts_start(
  State(state): State<AppState>,
  headers: HeaderMap,
  req: Request,
) -> Response {
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let save_as = match read_capped_body(req.into_body(), BODY_SPLICE_MAX_BYTES).await {
    Some(raw) => match serde_json::from_slice::<TtsStartReq>(&raw) {
      Ok(ask) => match ask.save_as {
        Some(name) if bare_ok(&name) && name.ends_with(".wav") => Some(name),
        Some(_) => return bad_request("save_as must be a bare .wav name"),
        None => None,
      },
      Err(_) => return bad_request("tts start body is not JSON"),
    },
    None => return bad_request("tts start body is not JSON"),
  };
  // no player on PATH means this turn must fail honestly: the relay is the only
  // tier (PROTOCOL 14), so say so here, once, instead of failing chunk by chunk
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
    tts.save_as = save_as;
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
  // Parse the provider body once: the stream flag picks the response reader
  // and PROTOCOL 15 splices conversation_history into it. A body that is not
  // JSON is refused here instead of as an opaque provider error.
  let mut body_value: serde_json::Value = match serde_json::from_str(&chunk.body) {
    Ok(v) => v,
    Err(_) => return bad_request("chunk body is not JSON"),
  };
  let stream = body_value.get("stream").and_then(|v| v.as_bool()).unwrap_or(false);
  if stream {
    // streamed deltas are raw samples: only pcm is playable incrementally
    let fmt = body_value.get("response_format").and_then(|v| v.as_str()).unwrap_or("");
    if fmt != "pcm" {
      return bad_request("stream=true requires response_format=pcm");
    }
  }
  if !chunk.history.is_empty() {
    let vt_dir = daemon_root(&state.dir).join("voicetape");
    match build_conversation_history(&vt_dir, &chunk.history) {
      Ok(hist) if !hist.is_null() => {
        body_value["conversation_history"] = hist;
      }
      Ok(_) => {}
      Err(e) => return bad_request(&format!("bad history: {}", e)),
    }
  }
  let body = body_value.to_string();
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
    // the stream mode is fixed by the FIRST chunk of the session; a later chunk
    // disagreeing fails itself instead of corrupting the player format
    if tts.sample_rate.is_none() && tts.chunks.is_empty() {
      tts.stream_mode = stream;
    }
    if tts.stream_mode != stream {
      return Json(TtsAck {
        ok: false,
        queued: None,
        error: Some("stream mode mismatch in session"),
      })
      .into_response();
    }
    // the slot is inserted BEFORE the fetch is spawned, so /tts/stop's drain
    // condition already counts this chunk as accepted
    tts.chunks.insert(
      chunk.seq,
      ChunkEntry {
        samples: None,
        rate: 0,
        channels: 0,
        gain_db: chunk.gain_db,
        played_bytes: 0,
        gained_bytes: 0,
        done: false,
        failed: None,
      },
    );
    // spawn under the lock so the handle lands in fetch_tasks with the slot:
    // take_session aborts in-flight downloads on teardown (spawn is sync;
    // nothing here awaits while the guard is held)
    tts.fetch_tasks.push(tokio::spawn(tts_fetch(
      state.clone(),
      gen,
      chunk.seq,
      target,
      host,
      body,
      stream,
      chunk.gain_db,
    )));
    gen
  };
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

// Push one fetch result into the chunk slot. Shared by both response readers;
// the drain worker owns format fixing, gain and playback order.
async fn store_chunk_result(
  state: &AppState,
  gen: u64,
  seq: u64,
  result: Result<(Vec<u8>, u32, u16, bool), String>,
) {
  let mut tts = state.tts.lock().await;
  if tts.gen != gen || !tts.active {
    return;
  }
  let Some(entry) = tts.chunks.get_mut(&seq) else {
    return;
  };
  match result {
    // (samples, rate, channels, done)
    Ok((samples, rate, channels, done)) => {
      if entry.failed.is_some() {
        return;
      }
      entry.rate = rate;
      entry.channels = channels;
      entry.samples = Some(samples);
      entry.done = done;
    }
    Err(reason) => entry.failed = Some(reason),
  }
}

// Append one streamed audio delta to the chunk slot, as s16le samples (the
// f32le->s16le conversion happens in the SSE reader), growing in place so the
// drain worker can play the head chunk before it is done.
pub(crate) async fn push_stream_delta(state: &AppState, gen: u64, seq: u64, bytes: &[u8]) -> Result<(), String> {
  let mut tts = state.tts.lock().await;
  if tts.gen != gen || !tts.active {
    return Ok(());
  }
  let Some(entry) = tts.chunks.get_mut(&seq) else {
    return Ok(());
  };
  if entry.failed.is_some() {
    return Ok(());
  }
  // stream mode has no wav header, so the layout is the documented fixed pcm
  // shape, stamped on the first delta. Without rate != 0 the drain worker's
  // head classification never leaves Wait and the chunk never plays.
  if entry.rate == 0 {
    entry.rate = TTS_STREAM_RATE;
    entry.channels = TTS_STREAM_CHANNELS;
  }
  let samples = entry.samples.get_or_insert_with(Vec::new);
  if samples.len() + bytes.len() > TTS_STREAM_MAX_BYTES {
    entry.failed = Some(format!("streamed audio over {} bytes", TTS_STREAM_MAX_BYTES));
    return Ok(());
  }
  samples.extend_from_slice(bytes);
  Ok(())
}

async fn mark_stream_done(state: &AppState, gen: u64, seq: u64, failed: Option<String>) {
  let mut tts = state.tts.lock().await;
  if tts.gen != gen || !tts.active {
    return;
  }
  if let Some(entry) = tts.chunks.get_mut(&seq) {
    match failed {
      Some(reason) => entry.failed = Some(reason),
      None => entry.done = true,
    }
  }
}

// The stream=true reader (PROTOCOL 15): consume the provider's SSE incrementally
// and push decoded PCM into the slot as it arrives, so playback starts before
// the chunk finishes generating. Fails the chunk on a non-2xx, an error event,
// a bad cap, or an EOF without speech.audio.done.
async fn stream_tts_audio(
  state: &AppState,
  gen: u64,
  seq: u64,
  target: reqwest::Url,
  host: &str,
  body: String,
) -> Result<(), String> {
  let keys = read_keys(&state.dir);
  let spec = keys.get(host);
  let builder = relay_builder(&Method::POST, target)
    .header(header::CONTENT_TYPE, "application/json")
    .header(header::ACCEPT, "text/event-stream")
    .body(body);
  let builder = inject_host_key(builder, host, spec);
  // two clocks for the journal: ttfb is the wait before response headers (the
  // provider, or a pooled connection that is no longer alive), first delta is the
  // wait before decoded PCM exists. Both are needed to tell a slow provider from
  // a slow socket without guessing.
  let started = Instant::now();
  let resp = match builder.send().await {
    Ok(resp) => {
      eprintln!(
        "tts chunk {} request ttfb={} ms",
        seq,
        started.elapsed().as_millis()
      );
      resp
    }
    Err(e) => {
      let detail = format!("transport: {}", e.without_url());
      eprintln!(
        "tts chunk {} request ttfb={} ms ({})",
        seq,
        started.elapsed().as_millis(),
        detail
      );
      return Err(detail);
    }
  };
  let status = resp.status().as_u16();
  if !(200..300).contains(&status) {
    let (err_body, _) = read_capped_error(resp).await;
    return Err(format!("http {} {}", status, error_gist(&err_body)));
  }
  let mut resp = resp;
  let mut pending: Vec<u8> = Vec::new();
  // f32 carry: a delta may end mid-float; the partial 4-byte group waits for
  // the next delta so sample alignment never drifts
  let mut f32_carry: Vec<u8> = Vec::new();
  let mut total = 0usize;
  let mut done = false;
  let mut first_delta_logged = false;
  let mut failure: Option<String> = None;
  loop {
    match resp.chunk().await {
      Ok(Some(chunk)) => {
        total += chunk.len();
        if total > TTS_STREAM_MAX_BYTES {
          failure = Some(format!("stream over {} bytes", TTS_STREAM_MAX_BYTES));
          break;
        }
        pending.extend_from_slice(&chunk);
        // drain complete lines; the remainder waits for the next chunk
        let mut start = 0usize;
        while let Some(rel) = pending[start..].iter().position(|&b| b == b'\n') {
          let nl = start + rel;
          let line = String::from_utf8_lossy(&pending[start..nl]);
          let line = line.trim_end_matches('\r');
          if let Some(data) = line.strip_prefix("data:") {
            match parse_sse_data(data.trim_start()) {
              StreamEvent::Audio(bytes) => {
                if !first_delta_logged && !bytes.is_empty() {
                  first_delta_logged = true;
                  eprintln!(
                    "tts chunk {} first delta after {} ms",
                    seq,
                    started.elapsed().as_millis()
                  );
                }
                f32_carry.extend_from_slice(&bytes);
                let aligned = f32_carry.len() & !3;
                let s16 = f32le_to_s16le(&f32_carry[..aligned]);
                f32_carry.drain(..aligned);
                if let Err(e) = push_stream_delta(state, gen, seq, &s16).await {
                  failure = Some(e);
                }
              }
              StreamEvent::Done => done = true,
              StreamEvent::Error(e) => failure = Some(e),
              StreamEvent::Ignore => {}
            }
          }
          start = nl + 1;
          if failure.is_some() {
            break;
          }
        }
        pending.drain(..start);
        if failure.is_some() || done {
          break;
        }
      }
      Ok(None) => break,
      Err(e) => {
        failure = Some(format!("read: {}", e.without_url()));
        break;
      }
    }
  }
  if failure.is_none() && !f32_carry.is_empty() {
    failure = Some("stream ended with a partial f32 sample".to_string());
  }
  if let Some(reason) = failure {
    mark_stream_done(state, gen, seq, Some(reason.clone())).await;
    return Err(reason);
  }
  if !done {
    let reason = "stream ended without speech.audio.done".to_string();
    mark_stream_done(state, gen, seq, Some(reason.clone())).await;
    return Err(reason);
  }
  // an empty but clean stream is a failure, not a played chunk
  let empty = {
    let tts = state.tts.lock().await;
    tts
      .chunks
      .get(&seq)
      .map(|e| e.samples.as_ref().map_or(true, |s| s.is_empty()))
      .unwrap_or(true)
  };
  if empty {
    let reason = "empty audio stream".to_string();
    mark_stream_done(state, gen, seq, Some(reason.clone())).await;
    return Err(reason);
  }
  mark_stream_done(state, gen, seq, None).await;
  Ok(())
}

// Fetch one whole-body (non-stream) chunk: the same keys.json host-keyed
// injection as /egress (so the plugin never hands a provider key to the
// loopback socket), decode the audio, gate the format. Returns the SAMPLE
// range (header stripped, gain NOT applied - the drain worker owns gain so
// streamed deltas and whole bodies share one exactly-once cursor). Errors are
// strings because they end up in a per-chunk failure line - status plus a gist
// of the provider's own explanation, never a key.
pub(crate) async fn fetch_tts_audio(
  seq: u64,
  target: reqwest::Url,
  host: &str,
  state_dir: &Path,
  body: String,
) -> Result<(Vec<u8>, u32, u16, bool), String> {
  let keys = read_keys(state_dir);
  let spec = keys.get(host);
  let builder = relay_builder(&Method::POST, target)
    .header(header::CONTENT_TYPE, "application/json")
    .body(body);
  let builder = inject_host_key(builder, host, spec);
  // whole-body mode (stream = false) is the escape hatch, but it still has to
  // answer the same question: how much of the wait was the provider's headers and
  // how much was us reading its body.
  let started = Instant::now();
  let resp = match builder.send().await {
    Ok(resp) => {
      eprintln!(
        "tts chunk {} request ttfb={} ms (whole body)",
        seq,
        started.elapsed().as_millis()
      );
      resp
    }
    Err(e) => {
      let detail = format!("transport: {}", e.without_url());
      eprintln!(
        "tts chunk {} request ttfb={} ms (whole body: {})",
        seq,
        started.elapsed().as_millis(),
        detail
      );
      return Err(detail);
    }
  };
  let status = resp.status().as_u16();
  if !(200..300).contains(&status) {
    // the body says why a chunk was refused (a guardrail_violation on speech
    // content, an unowned voice id, a quota); answer the audio path with it since
    // this branch is the only consumer
    let (err_body, _) = read_capped_error(resp).await;
    return Err(format!("http {} {}", status, error_gist(&err_body)));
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
  eprintln!(
    "tts chunk {} audio body after {} ms",
    seq,
    started.elapsed().as_millis()
  );
  let wav = decode_audio_response(raw)?;
  // the s16 gate lives here: a decodable body that is not 16-bit PCM (float32,
  // 8-bit, a non-RIFF container) is an honest per-chunk failure, never played
  let (rate, channels, offset, len) = parse_wav_layout(&wav).ok_or("wav must be 16-bit PCM")?;
  let samples = wav[offset..offset + len].to_vec();
  Ok((samples, rate, channels, true))
}

pub(crate) async fn tts_fetch(
  state: AppState,
  gen: u64,
  seq: u64,
  target: reqwest::Url,
  host: String,
  body: String,
  stream: bool,
  _gain_db: f64,
) {
  if stream {
    let _ = stream_tts_audio(&state, gen, seq, target, &host, body).await;
    return;
  }
  let result = fetch_tts_audio(seq, target, &host, &state.dir, body).await;
  match result {
    Ok((samples, rate, channels, done)) => {
      store_chunk_result(&state, gen, seq, Ok((samples, rate, channels, done))).await
    }
    Err(reason) => store_chunk_result(&state, gen, seq, Err(reason)).await,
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
      // PROTOCOL 15: a starved session means the provider fell behind realtime.
      // Latch it once: the rest of the session then plays whole chunks instead
      // of starting each one on its first sliver.
      if tts.head_first_at.is_none() && tts.buffered_bytes() > 0 {
        tts.head_first_at = Some(Instant::now());
      }
      if !tts.starved && tts.underran() {
        tts.starved = true;
        eprintln!("tts underrun: provider behind playback - whole chunks until it catches up");
      } else if tts.starved {
        // the provider caught up: stop punishing the rest of the session for one
        // slow stretch (sticky for the whole reply was starving every later
        // sentence of its first bytes)
        if let (Some(r), Some(c)) = (tts.sample_rate, tts.channels) {
          if tts.reservoir_recovered(r, c) {
            tts.starved = false;
            eprintln!("tts underrun cleared: reservoir recovered, streaming again");
          }
        }
      }
      if tts.gen != gen || !tts.active {
        step = TtsStep::Gone;
      } else {
        let head = tts.next_seq_to_play;
        if !tts.chunks.contains_key(&head) {
          // an empty queue before the stop request only means the reply is
          // still streaming in; after it, a late chunk may still be in flight
          if tts.chunks.is_empty() && tts.drain_settled() {
            step = TtsStep::Drain;
          }
        } else {
          // classify the head chunk without removing it: a stream-mode chunk
          // plays in pieces (partial writes advance played_bytes, the chunk
          // completes when done && fully played)
          enum Head {
            Fail(String),
            Play { complete: bool },
            Wait,
          }
          let class = {
            let e = tts.chunks.get(&head).unwrap();
            if let Some(reason) = &e.failed {
              Head::Fail(reason.clone())
            } else if e.samples.is_some() && e.rate != 0 {
              let len = e.samples.as_ref().unwrap().len();
              let avail = len.saturating_sub(e.played_bytes);
              // a latched session plays only finished chunks: the provider has
              // proven it cannot keep up, so waiting for the chunk to complete
              // is what keeps playback continuous
              if avail > 0 && (e.done || (tts.stream_mode && !tts.starved)) {
                Head::Play { complete: e.done && e.played_bytes + avail >= len }
              } else if e.done {
                Head::Play { complete: true } // nothing left to write: just advance
              } else {
                Head::Wait
              }
            } else {
              Head::Wait
            }
          };
          match class {
            Head::Wait => {}
            Head::Fail(reason) => {
              tts.chunks.remove(&head);
              tts.failed_seqs.push(head);
              tts.next_seq_to_play = head + 1;
              step = TtsStep::Fail { seq: head, reason };
            }
            Head::Play { complete } => {
              let (rate, channels) = {
                let e = tts.chunks.get(&head).unwrap();
                (e.rate, e.channels)
              };
              // the FIRST chunk fixes the session format; a later chunk that
              // disagrees is a failed chunk (no resampling: out of scope)
              if tts.sample_rate.is_none() {
                tts.sample_rate = Some(rate);
                tts.channels = Some(channels);
              }
              let fixed = (tts.sample_rate, tts.channels);
              if matches!(fixed, (Some(r), Some(c)) if r != rate || c != channels) {
                tts.chunks.remove(&head);
                tts.failed_seqs.push(head);
                tts.next_seq_to_play = head + 1;
                step = TtsStep::Fail {
                  seq: head,
                  reason: format!(
                    "audio {} Hz/{} ch does not match the session's {} Hz/{} ch",
                    rate,
                    channels,
                    fixed.0.unwrap_or(0),
                    fixed.1.unwrap_or(0)
                  ),
                };
              } else {
                // pre-roll: hold the player until TTS_PREROLL_MS of audio is in
                // hand, so a slow first byte cannot start a stream that starves
                let head_done = tts.chunks.get(&head).map_or(true, |e| e.done);
                if !tts.preroll_ready(rate, channels, head_done) {
                  continue;
                }
                // extract the write payload from the entry, then drop the borrow
                // before touching the other session fields
                let (data, advance) = {
                  let e = tts.chunks.get_mut(&head).unwrap();
                  // gain new bytes exactly once; in stream mode an in-flight odd
                  // trailing byte is gained only with its pair once done
                  let samples = e.samples.as_mut().unwrap();
                  let total = samples.len();
                  let aligned = e.gained_bytes + ((total - e.gained_bytes) & !1);
                  if aligned > e.gained_bytes && e.gain_db != 0.0 {
                    gain_s16(&mut samples[e.gained_bytes..aligned], e.gain_db);
                  }
                  e.gained_bytes = aligned;
                  let write_end = if e.done { total } else { aligned };
                  if e.played_bytes < write_end {
                    let d = samples[e.played_bytes..write_end].to_vec();
                    e.played_bytes = write_end;
                    (Some(d), false)
                  } else {
                    (None, complete && e.done)
                  }
                };
                if let Some(data) = data {
                  // keep the session tape for save_as while under the cap
                  if tts.save_as.is_some() {
                    if tts.session_pcm.len() + data.len() <= TTS_SAVE_MAX_BYTES {
                      tts.session_pcm.extend_from_slice(&data);
                    } else {
                      tts.save_as = None; // over cap: skip the save entirely
                    }
                  }
                  if tts.player.is_none() {
                    match spawn_player(&tts.player_name, rate, channels) {
                      Some((child, stdin)) => {
                        tts.player = Some(child);
                        tts.stdin = Some(stdin);
                        // the reservoir clock starts here: from spawn the player
                        // consumes 1x, so bytes_written vs elapsed is the level
                        tts.spawned_at = Some(Instant::now());
                        tts.bytes_written = 0;
                        eprintln!(
                          "tts first audio after {} ms ({} ms buffered, preroll {})",
                          started.elapsed().as_millis(),
                          tts.buffered_bytes() * 1000 / TtsState::audio_bps(rate, channels).max(1),
                          if tts.preroll_deadline_passed() { "deadline" } else { "bytes" }
                        );
                      }
                      None => {
                        tts.chunks.remove(&head);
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
                    step = TtsStep::Play {
                      seq: head,
                      data,
                      stdin: tts.stdin.take(),
                      complete,
                    };
                  }
                } else if advance {
                  tts.chunks.remove(&head);
                  tts.played += 1;
                  tts.next_seq_to_play = head + 1;
                }
              }
            }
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
        // PROTOCOL 15: persist the session tape before tearing down, so the
        // plugin can later cite it as a conversation_history turn
        let (save_as, pcm, rate, channels) = {
          let mut tts = state.tts.lock().await;
          (
            tts.save_as.take(),
            std::mem::take(&mut tts.session_pcm),
            tts.sample_rate,
            tts.channels,
          )
        };
        if let (Some(name), Some(rate), Some(channels)) = (save_as, rate, channels) {
          if !pcm.is_empty() {
            let dir = daemon_root(&state.dir).join("voicetape");
            let written = tokio::fs::create_dir_all(&dir).await.and_then(|_| {
              std::fs::write(dir.join(&name), wav_wrap(&pcm, rate, channels))
            });
            match written {
              Ok(()) => eprintln!("tts session saved as voicetape/{} ({} pcm bytes)", name, pcm.len()),
              Err(e) => eprintln!("tts save_as write failed for {}: {}", name, e),
            }
          }
        }
        // Close the pipe once: EOF is what makes a raw player exit cleanly once
        // its buffered audio is done. The player STAYS in tts.player - taking it
        // into a local here would make it unreachable to /tts/abort's
        // take_session, so a stop click during the drain would answer ok but
        // leave the player running until the buffer plays out ("stop does
        // nothing"). Single ownership: TtsState owns the child, abort/start/
        // timeout kill it via take_session at any moment.
        {
          let mut tts = state.tts.lock().await;
          tts.stdin = None;
        }
        // Wait for the player to exit by polling try_wait under the lock (an
        // await cannot hold the lock). On exit, reap it and mark the session
        // drained; on gen change the session was aborted/superseded and the
        // new owner already holds (or killed) the player.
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
          let mut tts = state.tts.lock().await;
          if tts.gen != gen || !tts.active {
            return;
          }
          let exited = match tts.player.as_mut() {
            Some(child) => matches!(child.try_wait(), Ok(Some(_)) | Err(_)),
            None => true,
          };
          if exited {
            tts.player = None;
            tts.drained = true;
            return;
          }
        }
      }
      TtsStep::Play { seq, data, stdin, complete } => {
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
            tts.bytes_written = tts.bytes_written.saturating_add(data.len() as u64);
            if complete {
              let done_playing = tts
                .chunks
                .get(&seq)
                .map(|e| {
                  e.done && e.samples.as_ref().map_or(false, |s| e.played_bytes >= s.len())
                })
                .unwrap_or(false);
              if done_playing {
                tts.chunks.remove(&seq);
                tts.played += 1;
                tts.next_seq_to_play = seq + 1;
              }
              eprintln!("tts chunk {} played (complete)", seq);
            } else {
              eprintln!("tts chunk {} partial ({} bytes)", seq, data.len());
            }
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
