// Esper daemon - the loopback transport helper for the Esper Noctalia plugin.
//
// Stage 2: the daemon still binds IPv4 loopback only and still answers the
// auth-protected GET /version, but it now offloads PROVIDER egress. POST/GET
// /egress forwards one request to a validated target URL through a pooled
// keepalive/HTTP2 client, injects the provider key from
// <data dir>/daemon/keys.json (the plugin never hands the provider key to the
// loopback socket - since PROTOCOL 17 it does not even write the file: POST
// /keys/set hands the map over and the daemon writes it 0600 itself), and
// streams the provider response straight back.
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
// bind would expose the service beyond the local host. On top of the bind,
// the accept path checks the connecting uid and admits only this daemon's
// own uid: loopback is shared by every local user, and the daemon holds the
// provider keys in memory.

mod chat;
mod egress;
mod events;
mod exec;
mod fetch;
mod fs;
mod html2text;
mod mcp;
mod search;
mod stt;
mod store;
mod tts;

// route-group modules re-exported at the root: the router below and the test
// module (use super::*) keep their original unqualified names
pub(crate) use chat::*;
pub(crate) use egress::*;
pub(crate) use events::*;
pub(crate) use exec::*;
pub(crate) use fetch::*;
pub(crate) use fs::*;
pub(crate) use html2text::*;
pub(crate) use mcp::*;
pub(crate) use search::*;
pub(crate) use stt::*;
pub(crate) use store::*;
pub(crate) use tts::*;

use std::collections::HashMap;
use std::io::Write;
use std::net::{IpAddr, SocketAddr};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use tokio::io::AsyncReadExt;
use tokio::net::{TcpListener, TcpStream};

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
const DAEMON_DIR: &str = "daemon";
// <config>/noctalia/esper, resolved exactly like the plugin's
// defs.userConfigDir (and the shell's FileUtils::applicationXdgDir):
// NOCTALIA_CONFIG_HOME, then XDG_CONFIG_HOME, then ~/.config, each with
// "/noctalia" appended; "/esper" is the plugin's own subdir. User-authored
// config (tools/, skills/, mcp/servers.json) lives there since plugin 1.77.0.
const CONFIG_APP: &str = "noctalia";
const CONFIG_SUBDIR: &str = "esper";

fn user_config_dir() -> Option<PathBuf> {
  for var in ["NOCTALIA_CONFIG_HOME", "XDG_CONFIG_HOME"] {
    if let Ok(v) = std::env::var(var) {
      if !v.is_empty() {
        return Some(PathBuf::from(v).join(CONFIG_APP).join(CONFIG_SUBDIR));
      }
    }
  }
  if let Ok(h) = std::env::var("HOME") {
    if !h.is_empty() {
      return Some(PathBuf::from(h).join(".config").join(CONFIG_APP).join(CONFIG_SUBDIR));
    }
  }
  None
}

// argv[2] (the systemd unit passes the session's config dir) wins over the
// env-derived fallback, so a custom XDG_CONFIG_HOME reaches a systemd-spawned
// daemon even when the user manager did not import it.
fn resolve_config_dir() -> Option<PathBuf> {
  std::env::args()
    .nth(2)
    .filter(|s| !s.trim().is_empty())
    .map(PathBuf::from)
    .or_else(user_config_dir)
}
const TOKEN_FILE: &str = "token.txt";
const PORT_FILE: &str = "port.txt";
// the provider keys, host -> { key, scheme }. Since PROTOCOL 17 the daemon is
// the ONLY writer (POST /keys/set -> write_keys_file at 0600) and the only
// reader (read_keys, permission-checked per read); the only side that ever puts
// a provider key on the wire
const KEYS_FILE: &str = "keys.json";
// wire protocol; the plugin compares it against its own DAEMON_PROTOCOL and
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
// 15 = /tts/chunk with stream=true in the provider body: the daemon reads the
//     provider's SSE (speech.audio.delta/done) and pipes decoded pcm deltas to
//     the player as they arrive (response_format pcm, mono 24 kHz s16le; the
//     pairing is enforced); optional `history` turns (bare voicetape/ file
//     names + text) are base64'd daemon-side and spliced into the body as
//     conversation_history; /tts/start accepts save_as so a drained session's
//     played audio is saved as one wav in voicetape/ (the history source);
//     /voice/clone-body takes language= (empty omits `languages`).
// 16 = POST /mcp/call: the MCP Streamable HTTP client, daemon-side. The daemon
//     loads + validates servers.json itself and addresses
//     servers BY NAME, so bearer tokens never cross the loopback; one JSON-RPC
//     message per request (initialize / notifications/initialized / tools/list
//     / tools/call), plain-JSON and SSE replies both answered, sessions held
//     in-memory with a re-initialize-once on 404, per-call timeout under the
//     shell's 30s cap, v4-pinned pooled egress with the public-address gate +
//     loopback exemption (src/mcp.rs). Since 0.20.0 servers.json is read from
//     <config>/noctalia/esper/mcp/ first (that copy sits outside the 0700 data
//     dir, so it carries the same owner-only gate as keys.json, as a per-
//     request error) and falls back to <data dir>/mcp/servers.json.
// 17 = POST /keys/set: the daemon owns keys.json EXCLUSIVELY - the plugin never
//     writes the file, it POSTs the host -> { key, scheme } map once, the
//     daemon validates the shape, writes the file 0600 itself (write_private)
//     and answers with an entry count only: the key is never returned and never
//     logged (keys_set_log/keys_set_ok_body take no key material, test-pinned).
//     Credential-file permissions are now enforced: the daemon refuses to
//     START when keys.json or token.txt is group/world-readable, and every
//     read of keys.json (read_keys) re-verifies owner-only and refuses the map.
// 18 = the plugin's remaining process spawns move onto the loopback daemon:
//     /exec/run + /exec/poll (run_command and the fixed-argv system/user tools,
//     job+poll because approved commands outlive the shell's 30s HTTP cap;
//     same framed payload, process-group kill, caps at the source, output
//     never logged), the /fs utility batch (stat/list/read/mkdir/mv/cp/rm/
//     sweep/resolve/xdg-open with daemon-side path confinement), /clipboard/
//     types + /clipboard/size, and /stt/rec/start|stop|levels (the push-to-talk
//     recorder, like the live-mic bridge). The plugin's validateRunCmd and
//     approval banner stay the policy; the peer-uid gate stays the boundary.
const PROTOCOL: u32 = 19;
// provider error bodies above this are trimmed before they go into the single
// relay_error event (twin of defs.DAEMON_RELAY_ERROR_MAX_BYTES)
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
// PROTOCOL 15: cap on the captured live-mic audio taped per session (voicetape/)
const STT_LIVE_TAPE_MAX_BYTES: usize = 4 * 1024 * 1024;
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

#[derive(Clone)]
pub(crate) struct AppState {
  // never logged, never echoed: it only ever answers an Authorization compare
  pub(crate) token: String,
  // <plugin data dir>/daemon, where keys.json lives
  pub(crate) dir: PathBuf,
  // <config>/noctalia/esper from the environment (see user_config_dir); the
  // user-authored config root (mcp/servers.json is read from here first since
  // plugin 1.77.0, falling back to <data dir>/mcp). None when no env base.
  pub(crate) config_dir: Option<PathBuf>,
  // the one TTS session (Esper is single-voice); Arc so AppState stays Clone
  pub(crate) tts: Arc<tokio::sync::Mutex<TtsState>>,
  // the one live-mic session and its event buffer (stage 4b-2)
  pub(crate) live: Arc<tokio::sync::Mutex<LiveState>>,
  // stage 5a: /fetch resolves hosts itself, so it keeps its own short-lived
  // DNS answers and one pooled client per resolved address set
  pub(crate) dns: Arc<tokio::sync::Mutex<DnsCache>>,
  pub(crate) hops: Arc<tokio::sync::Mutex<HopPool>>,
  // stage 6c: the daemon -> plugin event bus (one pre-serialized JSON object per
  // SSE data line) and the daemon-owned reminder clock
  pub(crate) events: Arc<EventsBus>,
  pub(crate) reminders: Arc<tokio::sync::Mutex<ReminderState>>,
  // the plugin's sqlite store (memory.db, search.db), daemon-side since
  // PROTOCOL 12 - replaced the python3 bridge in store.luau
  pub(crate) store: Arc<store::Store>,
  // PROTOCOL 13: async portal file-picker jobs (id -> result slot)
  pub(crate) pickers: Arc<tokio::sync::Mutex<HashMap<u64, Arc<tokio::sync::Mutex<Option<fs::PickResult>>>>>>,
  pub(crate) pick_seq: Arc<AtomicU64>,
  // PROTOCOL 16: MCP Streamable HTTP sessions (server name -> Mcp-Session-Id).
  // In-memory only: never persisted, never logged.
  pub(crate) mcp_sessions: Arc<tokio::sync::Mutex<HashMap<String, String>>>,
  // PROTOCOL 18: /exec/run jobs (id -> job) and the one push-to-talk recorder
  pub(crate) exec_jobs: exec::ExecJobs,
  pub(crate) exec_seq: Arc<AtomicU64>,
  pub(crate) rec: Arc<tokio::sync::Mutex<Option<stt::RecState>>>,
}

const DNS_CACHE_TTL: Duration = Duration::from_secs(60);
// bounded so a long browsing session cannot grow the daemon
const DNS_CACHE_MAX: usize = 256;
const HOP_POOL_TTL: Duration = Duration::from_secs(90);
const HOP_POOL_MAX: usize = 32;
#[derive(Default)]
struct DnsCache {
  pub(crate) entries: HashMap<String, (Vec<IpAddr>, Instant)>,
}

#[derive(Default)]
struct HopPool {
  pub(crate) clients: HashMap<String, (reqwest::Client, Instant)>,
}

#[derive(Serialize)]
struct VersionBody {
  pub(crate) name: &'static str,
  pub(crate) version: &'static str,
  pub(crate) protocol: u32,
}

pub(crate) fn die(msg: String) -> ! {
  eprintln!("esperd: {}", msg);
  std::process::exit(1);
}

// 0600 so no other local user can read the token or the port
pub(crate) fn write_private(path: &Path, data: &str) -> std::io::Result<()> {
  let mut file = std::fs::OpenOptions::new()
    .write(true)
    .create(true)
    .truncate(true)
    .mode(0o600)
    .open(path)?;
  file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
  file.write_all(data.as_bytes())
}

// owner-only permission predicate for the credential files (token.txt,
// keys.json): mode & 0o077 == 0 means no group/other access bits
pub(crate) fn mode_is_owner_only(mode: u32) -> bool {
  mode & 0o077 == 0
}

// true when the file is absent (it is then created 0600 by this process) or
// owner-only. Checked at STARTUP for both credential files and again on EVERY
// read of keys.json (read_keys in egress.rs).
pub(crate) fn private_file_ok(path: &Path) -> bool {
  match std::fs::metadata(path) {
    Ok(m) => mode_is_owner_only(m.mode()),
    Err(_) => true,
  }
}

// Refuse to START (or to read) a credential file that is group/world-readable:
// warn-and-continue would leave the provider keys readable by every local user
// for the whole daemon lifetime. The message names the path and mode only,
// never the contents.
pub(crate) fn require_private(path: &Path) {
  if let Ok(m) = std::fs::metadata(path) {
    if !mode_is_owner_only(m.mode()) {
      die(format!(
        "refusing to start: {} is group/world-readable (mode {:04o}) - chmod 600 it",
        path.display(),
        m.mode() & 0o777
      ));
    }
  }
}

// Custody: a token written by an earlier run is reused, so a daemon restart
// does not invalidate the copy the plugin already read. Every read verifies the
// permission gate too (main also checks at startup): a token.txt that is
// group/world-readable is a hard stop, never a warn-and-use.
pub(crate) fn read_or_create_token(dir: &Path) -> String {
  let path = dir.join(TOKEN_FILE);
  if let Ok(raw) = std::fs::read_to_string(&path) {
    require_private(&path);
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

pub(crate) fn egress_client() -> &'static reqwest::Client {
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
    name: "esperd",
    version: env!("CARGO_PKG_VERSION"),
    protocol: PROTOCOL,
  })
  .into_response()
}

async fn not_found() -> StatusCode {
  StatusCode::NOT_FOUND
}

// --- peer-credential gate on the accept path --------------------------------
// The bind is loopback-only, but loopback is shared by every local user on the
// host and this daemon holds the provider keys in memory, so the 0600 token
// file is not the only barrier: anything that learns the port+token pair (a
// leaked log line, a copied data dir) could drive the relay. The accept path
// therefore names the uid on the other end of every accepted connection and
// admits only this daemon's own uid; everything else is dropped before axum
// ever sees a byte.
//
// Why not getsockopt(SOL_SOCKET, SO_PEERCRED): the kernel tracks peer creds
// only for AF_UNIX sockets - on a TCP socket the call returns success with
// pid=0/uid=-1 (verified on this host, kernel 7.3.7), so it cannot identify a
// TCP peer. The peer's uid is read from /proc/net/tcp instead: the connecting
// process created its own end of the connection, so that socket row's uid
// column is the peer's uid. Fail CLOSED: a row that cannot be found or parsed
// is a drop, never an admission.

// The daemon's own uid, read from /proc/self - never from env, an environment
// variable can lie, the kernel cannot.
fn own_uid() -> u32 {
  static OWN_UID: OnceLock<u32> = OnceLock::new();
  *OWN_UID.get_or_init(|| {
    use std::os::unix::fs::MetadataExt;
    std::fs::metadata("/proc/self")
      .map(|m| m.uid())
      .unwrap_or_else(|e| die(format!("cannot stat /proc/self: {}", e)))
  })
}

// /proc/net/tcp address column: the v4 address as little-endian hex + port,
// e.g. 127.0.0.1:8080 -> "0100007F:1F90". The bind is v4-only, so a v6 peer
// fails closed here.
fn hex_v4(addr: SocketAddr) -> Option<String> {
  match addr {
    SocketAddr::V4(a) => {
      let o = a.ip().octets();
      Some(format!(
        "{:02X}{:02X}{:02X}{:02X}:{:04X}",
        o[3],
        o[2],
        o[1],
        o[0],
        a.port()
      ))
    }
    SocketAddr::V6(_) => None,
  }
}

// The uid on the other end of an accepted connection: the row of the PEER's
// socket (local = peer, rem = us, state 01 = ESTABLISHED) carries the uid of
// the process that created it, i.e. the connecting process.
fn peer_uid(local: SocketAddr, peer: SocketAddr) -> Option<u32> {
  let local_hex = hex_v4(local)?;
  let peer_hex = hex_v4(peer)?;
  let table = std::fs::read_to_string("/proc/net/tcp").ok()?;
  for line in table.lines().skip(1) {
    let f: Vec<&str> = line.split_whitespace().collect();
    if f.len() > 9 && f[1] == peer_hex && f[2] == local_hex && f[3] == "01" {
      return f[7].parse().ok();
    }
  }
  None
}

// The policy itself, pure so the tests can drive it without a socket: only the
// daemon's own uid may speak to it - not even root, which can read the 0600
// token file itself and does not need the socket. An unresolvable peer is a
// rejection (fail closed).
fn peer_allowed(own: u32, peer: Option<u32>) -> bool {
  peer == Some(own)
}

// axum::serve accepts any Listener, so the gate wraps the bound TcpListener and
// loops until an admitted connection arrives; rejected sockets are dropped
// here, before the HTTP stack is involved. Rejections are counted and logged
// at most once per REJECT_LOG_INTERVAL so a foreign user hammering the port
// cannot flood the journal.
const REJECT_LOG_INTERVAL: Duration = Duration::from_secs(5);

struct PeerCredListener {
  inner: TcpListener,
  own_uid: u32,
  rejects_since_log: u64,
  last_reject_log: Option<Instant>,
}

impl PeerCredListener {
  fn new(inner: TcpListener) -> Self {
    PeerCredListener {
      inner,
      own_uid: own_uid(),
      rejects_since_log: 0,
      last_reject_log: None, // the first rejection is always logged
    }
  }

  fn log_reject(&mut self, peer: Option<u32>, err: Option<&std::io::Error>) {
    self.rejects_since_log += 1;
    if let Some(last) = self.last_reject_log {
      if last.elapsed() < REJECT_LOG_INTERVAL {
        return;
      }
    }
    self.last_reject_log = Some(Instant::now());
    let dropped = std::mem::take(&mut self.rejects_since_log);
    match (peer, err) {
      (Some(uid), _) => eprintln!(
        "esperd: dropped {} connection(s) from uid {} - only uid {} may connect",
        dropped, uid, self.own_uid
      ),
      (None, Some(e)) => eprintln!(
        "esperd: dropped {} connection(s), peer uid unresolvable ({}) - only uid {} may connect",
        dropped, e, self.own_uid
      ),
      _ => {}
    }
  }
}

impl axum::serve::Listener for PeerCredListener {
  type Io = TcpStream;
  type Addr = SocketAddr;

  async fn accept(&mut self) -> (TcpStream, SocketAddr) {
    loop {
      let (stream, addr) = match self.inner.accept().await {
        Ok(pair) => pair,
        Err(e) => {
          // mirror axum's own accept handling: an aborted handshake is not
          // news, anything else is logged (throttled) and retried
          if e.kind() != std::io::ErrorKind::ConnectionAborted {
            self.log_reject(None, Some(&e));
            tokio::time::sleep(Duration::from_millis(100)).await;
          }
          continue;
        }
      };
      let local = match stream.local_addr() {
        Ok(a) => a,
        Err(e) => {
          self.log_reject(None, Some(&e));
          drop(stream);
          continue;
        }
      };
      let peer = peer_uid(local, addr);
      if peer_allowed(self.own_uid, peer) {
        return (stream, addr);
      }
      self.log_reject(peer, None);
      drop(stream);
    }
  }

  fn local_addr(&self) -> std::io::Result<SocketAddr> {
    self.inner.local_addr()
  }
}

#[tokio::main]
async fn main() {
  let Some(data_dir) = std::env::args().nth(1) else {
    eprintln!("usage: esperd <plugin-data-dir> [user-config-dir]");
    std::process::exit(1);
  };
  if data_dir.trim().is_empty() {
    eprintln!("usage: esperd <plugin-data-dir> [user-config-dir]");
    std::process::exit(1);
  }

  let dir = PathBuf::from(&data_dir).join(DAEMON_DIR);
  std::fs::create_dir_all(&dir).unwrap_or_else(|e| {
    die(format!("cannot create {}: {}", dir.display(), e))
  });
  // credential files must be owner-only BEFORE anything binds or answers: a
  // keys.json or token.txt that is group/world-readable is a hard stop, not a
  // warning (the plugin's install script chmods 600 on refresh, so the boot
  // heal path recovers a pre-0.18.0 plugin-written keys.json)
  require_private(&dir.join(TOKEN_FILE));
  require_private(&dir.join(KEYS_FILE));
  let token = read_or_create_token(&dir);

  let listener = TcpListener::bind(BIND_ADDR).await.unwrap_or_else(|e| {
    die(format!("cannot bind {}: {}", BIND_ADDR, e))
  });
  let port = listener
    .local_addr()
    .unwrap_or_else(|e| die(format!("cannot read the bound address: {}", e)))
    .port();

  // a daemon the plugin cannot find is worse than none: both files are
  // mandatory, so a write failure is fatal
  let port_path = dir.join(PORT_FILE);
  write_private(&port_path, &port.to_string()).unwrap_or_else(|e| {
    die(format!("cannot write {}: {}", port_path.display(), e))
  });

  eprintln!(
    "esperd v{} listening on 127.0.0.1:{}",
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
    // PROTOCOL 16: the MCP Streamable HTTP client (src/mcp.rs)
    .route("/mcp/call", post(mcp_call).fallback(not_found))
    // PROTOCOL 19: search bytes+parsing and file edit application, moved out
    // of the plugin's 25 ms callbacks
    .route("/search", post(search_route).fallback(not_found))
    .route("/fs/edit", post(fs_edit).fallback(not_found))
    // PROTOCOL 17: the daemon owns keys.json exclusively - the plugin POSTs the
    // host -> { key, scheme } map here, the daemon writes it 0600 itself and
    // answers with a count only (never the key, never logged)
    .route("/keys/set", post(keys_set).fallback(not_found))
    // PROTOCOL 18: plugin-side process execution + the utility tail, daemon-side
    .route("/exec/run", post(exec_run).fallback(not_found))
    .route("/exec/poll", post(exec_poll).fallback(not_found))
    .route("/fs/stat", post(fs_stat).fallback(not_found))
    .route("/fs/list", post(fs_list).fallback(not_found))
    .route("/fs/read", post(fs_read).fallback(not_found))
    .route("/fs/mkdir", post(fs_mkdir).fallback(not_found))
    .route("/fs/mv", post(fs_mv).fallback(not_found))
    .route("/fs/cp", post(fs_cp).fallback(not_found))
    .route("/fs/rm", post(fs_rm).fallback(not_found))
    .route("/fs/sweep", post(fs_sweep).fallback(not_found))
    .route("/fs/resolve", post(fs_resolve).fallback(not_found))
    .route("/fs/xdg-open", post(fs_xdg_open).fallback(not_found))
    .route("/clipboard/types", post(clip_types_route).fallback(not_found))
    .route("/clipboard/size", post(clip_size_route).fallback(not_found))
    .route("/stt/rec/start", post(stt_rec_start).fallback(not_found))
    .route("/stt/rec/stop", post(stt_rec_stop).fallback(not_found))
    .route("/stt/rec/levels", post(stt_rec_levels).fallback(not_found))
    .with_state({
      let store_dir = daemon_root(&dir);
      let state = AppState {
        token,
        dir,
        config_dir: resolve_config_dir(),
        tts: Arc::new(tokio::sync::Mutex::new(TtsState::new())),
        live: Arc::new(tokio::sync::Mutex::new(LiveState::new())),
        dns: Arc::new(tokio::sync::Mutex::new(DnsCache::default())),
        hops: Arc::new(tokio::sync::Mutex::new(HopPool::default())),
        events: Arc::new(EventsBus::new()),
        reminders: Arc::new(tokio::sync::Mutex::new(ReminderState::default())),
        store: Arc::new(store::Store::new(store_dir)),
        pickers: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
        pick_seq: Arc::new(AtomicU64::new(0)),
        mcp_sessions: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
        exec_jobs: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
        exec_seq: Arc::new(AtomicU64::new(0)),
        rec: Arc::new(tokio::sync::Mutex::new(None)),
      };
      // the daemon sweeps its own hop-*.tmp* artifacts on a timer (the plugin
      // VM cannot delete files reliably); the plugin's sweeps stay as backstop
      tokio::spawn(sweep_daemon_temps(state.clone()));
      // stage 6c: the reminder clock and the tools-manifest watch publish on
      // the /events bus
      tokio::spawn(reminder_clock(state.clone()));
      tokio::spawn(tools_watch(state.clone()));
      // PROTOCOL 18: reap /exec jobs the plugin never polled
      tokio::spawn(exec_reaper(state.clone()));
      state
    });
  // no shutdown handling: systemd owns the process lifetime. The listener is
  // wrapped in the peer-uid gate, so only this uid's connections are served
  axum::serve(PeerCredListener::new(listener), app)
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
    let path = hop_body_path(Path::new("/home/u/.local/share/noctalia/esper/daemon"));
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
    assert_ne!(path, hop_body_path(Path::new("/home/u/.local/share/noctalia/esper/daemon")));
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
    let dir = Path::new("/home/u/.local/share/noctalia/esper/daemon");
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
      "daemon/keys.json",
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
    let dir = PathBuf::from("/home/u/.local/share/noctalia/esper/daemon");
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

  #[test]
  fn sse_data_lines_map_to_stream_events() {
    use base64::Engine;
    let pcm = vec![1u8, 2, 3, 4];
    let b64 = base64::engine::general_purpose::STANDARD.encode(&pcm);
    // top-level audio_data, no event field
    match parse_sse_data(&format!(r#"{{"audio_data":"{}"}}"#, b64)) {
      StreamEvent::Audio(b) => assert_eq!(b, pcm),
      _ => panic!("top-level audio_data must decode"),
    }
    // event-framed delta with the audio nested under data
    match parse_sse_data(&format!(
      r#"{{"event":"speech.audio.delta","data":{{"audio_data":"{}"}}}}"#,
      b64
    )) {
      StreamEvent::Audio(b) => assert_eq!(b, pcm),
      _ => panic!("nested data.audio_data must decode"),
    }
    // type-framed done, and the [DONE] sentinel
    assert!(matches!(
      parse_sse_data(r#"{"type":"speech.audio.done","data":{"usage":{}}}"#),
      StreamEvent::Done
    ));
    assert!(matches!(parse_sse_data("[DONE]"), StreamEvent::Done));
    // error event carries a gist, not a panic
    match parse_sse_data(r#"{"event":"error","error":{"message":"quota"}}"#) {
      StreamEvent::Error(e) => assert!(e.contains("quota")),
      _ => panic!("error event must map to Error"),
    }
    // heartbeats / comments / garbage are ignored, never failures
    assert!(matches!(parse_sse_data(": ping"), StreamEvent::Ignore));
    assert!(matches!(parse_sse_data("not json"), StreamEvent::Ignore));
    // bad base64 is an honest error
    assert!(matches!(
      parse_sse_data(r#"{"audio_data":"!!!not-b64!!!"}"#),
      StreamEvent::Error(_)
    ));
  }

  #[tokio::test]
  async fn stream_delta_stamps_the_fixed_pcm_layout_so_the_drain_can_play() {
    // regression: push_stream_delta used to grow samples without ever setting
    // rate/channels, so the drain worker's `rate != 0` classification kept every
    // stream=true chunk at Wait forever (status "speaking", played=0)
    let dir = std::env::temp_dir().join(format!("esper-tts-stream-{}", std::process::id()));
    let state = AppState {
      token: "t".to_string(),
      dir: dir.clone(),
      config_dir: None,
      tts: Arc::new(tokio::sync::Mutex::new(TtsState::new())),
      live: Arc::new(tokio::sync::Mutex::new(LiveState::new())),
      dns: Arc::new(tokio::sync::Mutex::new(DnsCache::default())),
      hops: Arc::new(tokio::sync::Mutex::new(HopPool::default())),
      events: Arc::new(EventsBus::new()),
      reminders: Arc::new(tokio::sync::Mutex::new(ReminderState::default())),
      store: Arc::new(store::Store::new(dir)),
      pickers: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
      pick_seq: Arc::new(AtomicU64::new(0)),
      mcp_sessions: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
      exec_jobs: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
      exec_seq: Arc::new(AtomicU64::new(0)),
      rec: Arc::new(tokio::sync::Mutex::new(None)),
    };
    {
      let mut tts = state.tts.lock().await;
      tts.active = true;
      tts.gen = 7;
      tts.chunks.insert(
        1,
        ChunkEntry {
          samples: None,
          rate: 0,
          channels: 0,
          gain_db: 0.0,
          played_bytes: 0,
          gained_bytes: 0,
          done: false,
          failed: None,
        },
      );
    }
    push_stream_delta(&state, 7, 1, &[1, 2, 3, 4]).await.unwrap();
    let tts = state.tts.lock().await;
    let e = tts.chunks.get(&1).unwrap();
    assert_eq!(e.rate, TTS_STREAM_RATE);
    assert_eq!(e.channels, TTS_STREAM_CHANNELS);
    assert_eq!(e.samples.as_ref().map(|s| s.len()), Some(4));
  }

  #[tokio::test]
  async fn abort_during_drain_still_reaches_the_player() {
    // regression: the drain branch used to take the player out of TtsState into
    // a worker-local and wait on it, so once the queue emptied (always the case
    // mid-preview, since the plugin's /tts/stop poll sets stopping=true from the
    // start) a /tts/abort take_session found tts.player == None and killed
    // nothing - the buffered audio played out and the stop button did nothing.
    // The player must stay owned by TtsState so abort can kill it at any moment.
    let dir = std::env::temp_dir().join(format!("esper-tts-abort-{}", std::process::id()));
    let state = AppState {
      token: "t".to_string(),
      dir: dir.clone(),
      config_dir: None,
      tts: Arc::new(tokio::sync::Mutex::new(TtsState::new())),
      live: Arc::new(tokio::sync::Mutex::new(LiveState::new())),
      dns: Arc::new(tokio::sync::Mutex::new(DnsCache::default())),
      hops: Arc::new(tokio::sync::Mutex::new(HopPool::default())),
      events: Arc::new(EventsBus::new()),
      reminders: Arc::new(tokio::sync::Mutex::new(ReminderState::default())),
      store: Arc::new(store::Store::new(dir)),
      pickers: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
      pick_seq: Arc::new(AtomicU64::new(0)),
      mcp_sessions: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
      exec_jobs: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
      exec_seq: Arc::new(AtomicU64::new(0)),
      rec: Arc::new(tokio::sync::Mutex::new(None)),
    };
    {
      let mut tts = state.tts.lock().await;
      tts.active = true;
      tts.gen = 1;
      tts.stopping = true; // the /tts/stop poll sets this from the first slice
      tts.sample_rate = Some(24000);
      tts.channels = Some(1);
      // a stand-in player that stays alive until killed: sleep holds the pipe
      let mut child = tokio::process::Command::new("sleep")
        .arg("30")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .expect("sleep must spawn");
      tts.stdin = child.stdin.take();
      tts.player = Some(child);
      tts.chunks.insert(
        1,
        ChunkEntry {
          samples: Some(vec![0u8; 4]),
          rate: 24000,
          channels: 1,
          gain_db: 0.0,
          played_bytes: 0,
          gained_bytes: 0,
          done: true,
          failed: None,
        },
      );
    }
    let worker = tokio::spawn(tts_drain_worker(state.clone(), 1));
    // wait until the worker has entered the drain (it closes stdin there)
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
      {
        let tts = state.tts.lock().await;
        if tts.stdin.is_none() {
          break;
        }
      }
      assert!(std::time::Instant::now() < deadline, "worker never entered the drain");
      tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    // /tts/abort does exactly this: take_session must hand back the live player
    let player = {
      let mut tts = state.tts.lock().await;
      tts.take_session()
    };
    assert!(player.is_some(), "abort during drain must find the player in TtsState to kill it");
    if let Some(mut child) = player {
      let _ = child.start_kill();
      let status = child.wait().await;
      assert!(status.is_ok());
    }
    worker.abort();
  }

  #[test]
  fn f32le_stream_deltas_convert_to_s16le() {
    // regression: the provider's pcm stream is f32le (verified live
    // 2026-12-04); played as s16le it is full-scale noise. The daemon must
    // convert before the player pipe.
    let floats: [f32; 5] = [0.0, 1.0, -1.0, 0.5, 2.5]; // last one clamps
    let mut raw = Vec::new();
    for f in floats {
      raw.extend_from_slice(&f.to_le_bytes());
    }
    let s16 = f32le_to_s16le(&raw);
    assert_eq!(s16.len(), 10);
    let got: Vec<i16> = s16
      .chunks_exact(2)
      .map(|b| i16::from_le_bytes([b[0], b[1]]))
      .collect();
    assert_eq!(got, vec![0, 32767, -32767, 16384, 32767]);
    // NaN is silent, not a wrap
    let mut nan_raw = f32::NAN.to_le_bytes().to_vec();
    nan_raw.extend_from_slice(&(-0.25f32).to_le_bytes());
    let got = f32le_to_s16le(&nan_raw);
    assert_eq!(&got[0..2], &0i16.to_le_bytes());
    assert_eq!(&got[2..4], &(-8192i16).to_le_bytes());
  }

  fn chunk_entry(done: bool, samples: Option<Vec<u8>>) -> ChunkEntry {
    ChunkEntry {
      samples,
      rate: 24000,
      channels: 1,
      gain_db: 0.0,
      played_bytes: 0,
      gained_bytes: 0,
      done,
      failed: None,
    }
  }

  #[test]
  fn preroll_holds_playback_until_audio_is_in_hand() {
    // 1 s of 24 kHz mono s16 = 48000 bytes (TTS_PREROLL_MS)
    assert_eq!(TtsState::preroll_bytes(24000, 1), 48000);
    let mut tts = TtsState::new();
    tts.active = true;
    tts.sample_rate = Some(24000);
    tts.channels = Some(1);
    // nothing queued: nothing to play yet
    assert!(!tts.preroll_ready(24000, 1, false));
    // a sliver below the pre-roll is NOT enough to start the player...
    tts.chunks.insert(1, chunk_entry(false, Some(vec![0u8; 24000])));
    assert!(!tts.preroll_ready(24000, 1, false));
    // ...the full second is
    tts.chunks.get_mut(&1).unwrap().samples = Some(vec![0u8; 48000]);
    assert!(tts.preroll_ready(24000, 1, false));
    // a finished chunk always starts, however short (whole-chunk playback,
    // i.e. what stream=false and a latched session do)
    tts.chunks.get_mut(&1).unwrap().samples = Some(vec![0u8; 8000]);
    assert!(tts.preroll_ready(24000, 1, true));
    // a latched (starved) session never waits for a pre-roll again
    let mut starved = TtsState::new();
    starved.starved = true;
    assert!(starved.preroll_ready(24000, 1, false));
    // buffered_bytes only counts what has not been written yet
    assert_eq!(starved.buffered_bytes(), 0);
  }

  #[test]
  fn preroll_deadline_starts_a_slow_stream_early() {
    let mut tts = TtsState::new();
    tts.active = true;
    tts.sample_rate = Some(24000);
    tts.channels = Some(1);
    // 0.1 s of audio: far below the 1 s pre-roll, so the byte path holds
    tts.chunks.insert(1, chunk_entry(false, Some(vec![0u8; 4800])));
    assert!(!tts.preroll_ready(24000, 1, false));
    // the first byte just landed: the deadline has not run yet
    tts.head_first_at = Some(Instant::now());
    assert!(!tts.preroll_deadline_passed());
    assert!(!tts.preroll_ready(24000, 1, false));
    // a slow provider must not stretch the wait for the first word: once the
    // deadline passes the player starts on whatever is in hand
    tts.head_first_at = Some(Instant::now() - Duration::from_millis(TTS_PREROLL_MAX_MS + 50));
    assert!(tts.preroll_deadline_passed());
    assert!(tts.preroll_ready(24000, 1, false));
    // the session reset forgets the first-byte clock
    tts.take_session();
    assert!(tts.head_first_at.is_none());
  }

  #[test]
  fn the_starved_latch_clears_when_the_reservoir_recovers() {
    let mut tts = TtsState::new();
    tts.sample_rate = Some(24000);
    tts.channels = Some(1);
    // 1 s queued: not enough to drop whole-chunk mode
    tts.chunks.insert(1, chunk_entry(false, Some(vec![0u8; 48000])));
    assert!(!tts.reservoir_recovered(24000, 1));
    // 2 s queued (two pre-rolls): the provider caught up, stream again
    tts.chunks.get_mut(&1).unwrap().samples = Some(vec![0u8; 96000]);
    assert!(tts.reservoir_recovered(24000, 1));
  }

  #[test]
  fn underrun_latches_only_when_playback_outruns_the_pipe() {
    let mut tts = TtsState::new();
    // no player yet (and no format): never an underrun
    assert!(!tts.underran());
    tts.sample_rate = Some(24000);
    tts.channels = Some(1);
    tts.spawned_at = Some(Instant::now() - Duration::from_millis(1000));
    // 1 s of audio written for 1 s of playback: level, no underrun
    tts.bytes_written = 48000;
    assert!(!tts.underran());
    // the pipe holds only 0.5 s while a full second has been consumed
    tts.bytes_written = 24000;
    assert!(tts.underran());
    // the 200 ms slack (9600 bytes) absorbs the player's own startup latency:
    // 1.0 s consumed vs 0.83 s written + 0.2 s slack is still level
    tts.bytes_written = 40000;
    assert!(!tts.underran());
    // 0.75 s written is outside the slack
    tts.bytes_written = 36000;
    assert!(tts.underran());
    // audio still QUEUED (a later chunk done while the head is in flight) is
    // drain lag, not provider starvation: no latch - the pre-fix latch fired
    // here and toggled with the recovery check every 15 ms drain tick
    tts.chunks.insert(2, chunk_entry(false, Some(vec![0u8; 96000])));
    assert!(!tts.underran());
    tts.chunks.clear();
    assert!(tts.underran());
    // a session reset forgets the latch and the clock
    tts.starved = true;
    tts.take_session();
    assert!(!tts.starved);
    assert!(tts.spawned_at.is_none());
    assert_eq!(tts.bytes_written, 0);
    assert!(!tts.underran());
  }

  #[tokio::test]
  async fn take_session_drains_the_in_flight_fetch_tasks() {
    // abort() itself is not observable from here (the drain consumes the
    // handles), but the invariant is what the abort loop hangs off: teardown
    // hands back an EMPTY task list, so a superseded session can never leak a
    // provider download onto the shared connection
    let mut tts = TtsState::new();
    tts.fetch_tasks.push(tokio::spawn(async {
      // never resolves on its own; only an abort ends it
      std::future::pending::<()>().await
    }));
    assert_eq!(tts.fetch_tasks.len(), 1);
    tts.take_session();
    assert!(tts.fetch_tasks.is_empty());
  }

  #[test]
  fn stop_grace_holds_an_empty_queue_until_in_flight_chunks_can_land() {
    let mut tts = TtsState::new();
    // no stop requested yet: an empty queue just means the reply is streaming
    assert!(!tts.drain_settled());
    // a stop that has just landed cannot drain on an empty queue: the chunk
    // POSTs it overtook may still arrive (that is the played=0 session)
    tts.stopping = true;
    tts.stop_started = Some(Instant::now());
    assert!(!tts.drain_settled());
    // once the grace window has passed, an empty queue really is drained
    tts.stop_started = Some(Instant::now() - Duration::from_millis(TTS_STOP_GRACE_MS + 50));
    assert!(tts.drain_settled());
    // a stop with no recorded start must not hold the session open forever
    tts.stop_started = None;
    assert!(tts.drain_settled());
    // the session reset clears the stop, so the next session starts unstopped
    tts.take_session();
    assert!(!tts.stopping);
    assert!(!tts.drain_settled());
  }

  #[cfg(target_os = "linux")]
  #[test]
  fn grow_pipe_to_enlarges_a_real_pipe() {
    use std::os::unix::io::RawFd;
    let mut fds = [0 as libc::c_int; 2];
    assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
    let (r, w): (RawFd, RawFd) = (fds[0], fds[1]);
    let before = unsafe { libc::fcntl(w, libc::F_GETPIPE_SZ) };
    assert!(before > 0 && before < 1024 * 1024, "default pipe should be below 1 MiB");
    let got = grow_pipe_to(w, 1024 * 1024);
    assert_eq!(got, Some(1024 * 1024));
    assert_eq!(unsafe { libc::fcntl(w, libc::F_GETPIPE_SZ) }, 1024 * 1024);
    // idempotent: asking again at/above the current size is a no-op
    assert_eq!(grow_pipe_to(w, 1024 * 1024), None);
    unsafe {
      libc::close(r);
      libc::close(w);
    }
  }

  #[test]
  fn wav_wrap_roundtrips_through_parse_wav_layout() {
    let pcm: Vec<u8> = (0..1000u32).map(|i| (i % 251) as u8).collect();
    let wav = wav_wrap(&pcm, 24000, 1);
    let (rate, channels, offset, len) = parse_wav_layout(&wav).expect("wrapped wav must parse");
    assert_eq!((rate, channels, len), (24000, 1, pcm.len()));
    assert_eq!(&wav[offset..offset + len], &pcm[..]);
  }

  #[test]
  fn conversation_history_enforces_the_documented_contract() {
    let dir = std::env::temp_dir().join(format!("esper-vt-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("a-1.wav"), b"assistant-pcm").unwrap();
    std::fs::write(dir.join("u-1.wav"), b"user-pcm").unwrap();
    let turn = |role: &str, file: &str, text: &str| TtsHistoryTurn {
      role: role.to_string(),
      file: file.to_string(),
      text: text.to_string(),
    };
    // valid: oldest first, alternating, ending on a user turn
    let hist = build_conversation_history(
      &dir,
      &[turn("assistant", "a-1.wav", "hi there"), turn("user", "u-1.wav", "")],
    )
    .unwrap();
    let arr = hist.as_array().unwrap();
    assert_eq!(arr.len(), 2);
    assert_eq!(arr[0]["role"], "assistant");
    assert_eq!(arr[0]["text"], "hi there");
    assert!(arr[0]["audio"]["data"].as_str().unwrap().len() > 0);
    assert_eq!(arr[1]["role"], "user");
    assert!(arr[1].get("text").is_none());
    // must end on a user turn
    assert!(build_conversation_history(&dir, &[turn("user", "u-1.wav", "")]).is_ok());
    assert!(build_conversation_history(
      &dir,
      &[turn("user", "u-1.wav", ""), turn("assistant", "a-1.wav", "hi")]
    )
    .is_err());
    // strictly alternating
    assert!(build_conversation_history(
      &dir,
      &[turn("user", "u-1.wav", ""), turn("user", "u-1.wav", "")]
    )
    .is_err());
    // assistant turn needs text
    assert!(build_conversation_history(
      &dir,
      &[turn("assistant", "a-1.wav", ""), turn("user", "u-1.wav", "")]
    )
    .is_err());
    // traversal / outside files refused
    assert!(build_conversation_history(
      &dir,
      &[turn("user", "../Cargo.toml", "")]
    )
    .is_err());
    assert!(build_conversation_history(&dir, &[turn("user", "/etc/hostname", "")]).is_err());
    // empty list is a no-op (caller omits the key)
    assert!(build_conversation_history(&dir, &[]).unwrap().is_null());
    // too many turns refused
    let many = vec![turn("user", "u-1.wav", ""); TTS_HISTORY_MAX_TURNS + 1];
    assert!(build_conversation_history(&dir, &many).is_err());
    std::fs::remove_dir_all(&dir).ok();
  }

  #[test]
  fn hex_v4_formats_the_proc_net_tcp_column() {
    let a: SocketAddr = "127.0.0.1:8080".parse().unwrap();
    assert_eq!(hex_v4(a).as_deref(), Some("0100007F:1F90"));
    let b: SocketAddr = "10.0.2.15:443".parse().unwrap();
    assert_eq!(hex_v4(b).as_deref(), Some("0F02000A:01BB"));
    // the bind is v4-only: a v6 peer has no row in /proc/net/tcp
    let c: SocketAddr = "[::1]:8080".parse().unwrap();
    assert_eq!(hex_v4(c), None);
  }

  #[test]
  fn peer_allowed_admits_only_the_own_uid_and_fails_closed() {
    let own = own_uid();
    assert!(peer_allowed(own, Some(own)));
    assert!(!peer_allowed(own, Some(own.wrapping_add(1))));
    // root is not special-cased: it can read the 0600 token file itself
    if own != 0 {
      assert!(!peer_allowed(own, Some(0)));
    }
    // an unresolvable peer is never admitted
    assert!(!peer_allowed(own, None));
  }

  #[test]
  fn own_uid_matches_proc_self_status() {
    // independent of MetadataExt: parse the Uid: line of /proc/self/status
    let status = std::fs::read_to_string("/proc/self/status").unwrap();
    let line = status.lines().find(|l| l.starts_with("Uid:")).unwrap();
    let from_status: u32 = line.split_whitespace().nth(1).unwrap().parse().unwrap();
    assert_eq!(own_uid(), from_status);
  }

  #[test]
  fn peer_uid_resolves_a_live_loopback_connection_to_the_own_uid() {
    let listener = std::net::TcpListener::bind(BIND_ADDR).unwrap();
    let server_addr = listener.local_addr().unwrap();
    let client = std::net::TcpStream::connect(server_addr).unwrap();
    let (stream, peer_addr) = listener.accept().unwrap();
    assert_eq!(peer_addr, client.local_addr().unwrap());
    assert_eq!(peer_uid(stream.local_addr().unwrap(), peer_addr), Some(own_uid()));
  }

  #[tokio::test]
  async fn peer_cred_listener_admits_a_same_uid_connection() {
    use axum::serve::Listener as _;
    let raw = TcpListener::bind(BIND_ADDR).await.unwrap();
    let addr = raw.local_addr().unwrap();
    let mut listener = PeerCredListener::new(raw);
    // the kernel completes the handshake into the listen backlog, so connect
    // returns before accept is polled and accept() then resolves immediately
    let client = TcpStream::connect(addr).await.unwrap();
    let (stream, peer_addr) = listener.accept().await;
    assert_eq!(peer_addr, client.local_addr().unwrap());
    assert!(peer_allowed(own_uid(), peer_uid(stream.local_addr().unwrap(), peer_addr)));
  }

  // ===== PROTOCOL 17: /keys/set + credential-file permission gate =====

  #[test]
  fn mode_is_owner_only_pins_the_permission_predicate() {
    for good in [0o600u32, 0o400, 0o700, 0o000] {
      assert!(mode_is_owner_only(good), "{:04o} must be owner-only", good);
    }
    for bad in [0o644u32, 0o640, 0o604, 0o620, 0o606, 0o777, 0o444] {
      assert!(!mode_is_owner_only(bad), "{:04o} must be refused", bad);
    }
  }

  #[test]
  fn private_file_ok_treats_absent_as_ok_and_checks_the_mode() {
    use std::os::unix::fs::PermissionsExt;
    let dir = std::env::temp_dir().join(format!("esper-perm-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let f = dir.join("keys.json");
    // absent: fine (the daemon creates it 0600)
    assert!(private_file_ok(&f));
    std::fs::write(&f, b"{}").unwrap();
    std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o600)).unwrap();
    assert!(private_file_ok(&f));
    std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(!private_file_ok(&f));
    let _ = std::fs::remove_dir_all(&dir);
  }

  #[test]
  fn valid_key_scheme_pins_the_vocabulary() {
    assert!(valid_key_scheme("bearer"));
    assert!(valid_key_scheme("body"));
    assert!(valid_key_scheme("header:x-api-key"));
    assert!(valid_key_scheme("header:X-Subscription-Token"));
    // never authorization (provider auth keeps exactly one source), never junk
    assert!(!valid_key_scheme("header:authorization"));
    assert!(!valid_key_scheme("header:bad name"));
    assert!(!valid_key_scheme("header:"));
    assert!(!valid_key_scheme("token xyz"));
    assert!(!valid_key_scheme(""));
    assert!(!valid_key_scheme("Bearer"));
  }

  #[test]
  fn parse_keys_set_body_accepts_a_valid_map_and_lowercases_hosts() {
    let raw = br#"{"API.Mistral.AI":{"key":"sk-sentinel-123","scheme":"bearer"},"api.exa.ai":{"key":"k2","scheme":"header:x-api-key"},"api.tavily.com":{"key":"k3","scheme":"body"}}"#;
    let map = parse_keys_set_body(raw).expect("valid map");
    assert_eq!(map.len(), 3);
    assert_eq!(map["api.mistral.ai"].key, "sk-sentinel-123");
    assert_eq!(map["api.mistral.ai"].scheme, "bearer");
    assert_eq!(map["api.exa.ai"].scheme, "header:x-api-key");
    assert_eq!(map["api.tavily.com"].scheme, "body");
    // an empty object is a valid (empty) map: it means "no keys configured"
    assert!(parse_keys_set_body(b"{}").unwrap().is_empty());
  }

  #[test]
  fn parse_keys_set_body_refuses_malformed_shapes_without_echoing() {
    let sentinel = "sk-sentinel-DO-NOT-ECHO-987";
    for bad in [
      &b"not json"[..],
      br#"["not","an","object"]"#,
      br#"{"host":{"key":"k"}}"#,                       // missing scheme
      br#"{"host":{"scheme":"bearer"}}"#,                // missing key
      br#"{"host":{"key":"","scheme":"bearer"}}"#,      // empty key
      br#"{"host":{"key":"k","scheme":"nope"}}"#,        // unknown scheme
      br#"{"host":{"key":"k","scheme":"header:authorization"}}"#,
      br#"{"host":{"key":"k","scheme":"header:bad name"}}"#,
      br#"{"bad host":{"key":"k","scheme":"bearer"}}"#,  // whitespace in host
      br#"{"":{"key":"k","scheme":"bearer"}}"#,          // empty host
      br#"{"host":"plain-string"}"#,                    // flat (pre-2.0) shape refused
    ] {
      assert!(parse_keys_set_body(bad).is_none(), "must refuse: {}", String::from_utf8_lossy(bad));
    }
    // a body carrying a sentinel key but malformed overall is refused, and the
    // constant 400 message does not contain the sentinel (no echo path exists)
    let with_sentinel = format!(r#"{{"h":{{"key":"{}","scheme":"nope"}}}}"#, sentinel);
    assert!(parse_keys_set_body(with_sentinel.as_bytes()).is_none());
    assert!(!KEYS_SET_BAD_BODY.contains(sentinel));
    // caps: too many entries, an over-long key value
    let mut many = String::from("{");
    for i in 0..(KEYS_SET_MAX_ENTRIES + 1) {
      if i > 0 {
        many.push(',');
      }
      many.push_str(&format!(r#""h{}":{{"key":"k","scheme":"bearer"}}"#, i));
    }
    many.push('}');
    assert!(parse_keys_set_body(many.as_bytes()).is_none());
    let long_key = format!(r#"{{"h":{{"key":"{}","scheme":"bearer"}}}}"#, "x".repeat(KEYS_SET_MAX_KEY_BYTES + 1));
    assert!(parse_keys_set_body(long_key.as_bytes()).is_none());
  }

  #[test]
  fn keys_set_write_is_0600_roundtrips_and_no_log_or_response_line_carries_key_material() {
    use std::os::unix::fs::PermissionsExt;
    let dir = std::env::temp_dir().join(format!("esper-keys-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let sentinel = "sk-sentinel-LOGCHECK-555";
    let mut map = HashMap::new();
    map.insert(
      "api.mistral.ai".to_string(),
      KeySpec {
        key: sentinel.to_string(),
        scheme: "bearer".to_string(),
      },
    );
    write_keys_file(&dir, &map).expect("write");
    let path = dir.join(KEYS_FILE);
    // written 0600 by the daemon itself
    let mode = std::fs::metadata(&path).unwrap().mode();
    assert_eq!(mode & 0o777, 0o600, "keys.json must be 0600, got {:04o}", mode & 0o777);
    // read_keys round-trips it
    let back = read_keys(&dir);
    assert_eq!(back["api.mistral.ai"].key, sentinel);
    // the ONLY log line and the ONLY response body carry a count, never the key
    let log_line = keys_set_log(map.len());
    let body = keys_set_ok_body(map.len());
    assert!(!log_line.contains(sentinel), "log line leaked key material: {}", log_line);
    assert!(!body.contains(sentinel), "response body leaked key material: {}", body);
    assert!(log_line.contains("1 host entry"));
    assert!(body.contains("\"entries\":1"));
    // permission gate on every read: chmod 644 -> read_keys refuses the map
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(!private_file_ok(&path));
    assert!(read_keys(&dir).is_empty(), "a group/world-readable keys.json must yield no keys");
    let _ = std::fs::remove_dir_all(&dir);
  }
}
