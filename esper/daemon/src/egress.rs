// egress.rs - the /egress provider relay: keys.json host injection, in-band relay_error envelope, DNS pinning + public-address gate, per-resolved-address hop pools, and the hop plumbing shared with /fetch. Shared items come from the crate root.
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

pub(crate) const TTS_POLL_MS: u64 = 15;
pub(crate) const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
// keep pooled connections warm across tool rounds, but shorter than any
// provider idle timeout so a recycled socket is never half-dead
pub(crate) const POOL_IDLE_TIMEOUT: Duration = Duration::from_secs(90);

#[derive(Clone)]
// One host's provider credential plus HOW it rides the request. The plugin
// sends this shape via POST /keys/set (defs.DAEMON_PROVIDER_AUTH): "bearer"
// for the chat endpoint, "header:<NAME>" for Brave/Exa, "body" for Tavily
// (the key is a JSON field).
#[derive(Deserialize, Serialize)]
pub(crate) struct KeySpec {
  pub(crate) key: String,
  pub(crate) scheme: String,
}

// Log the permission refusal at most once per process: read_keys runs per
// relay request, and a flooded journal would hide real lines.
static KEYS_PERMS_WARNED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

// host -> key spec. Read per request on purpose: the plugin re-POSTs the map
// when the user changes a key (the daemon rewrites the file), and a cached
// copy would outlive that edit. The permission gate runs on EVERY read: a
// keys.json that became group/world-readable after boot is refused (no key
// injected), not warned about and used anyway.
pub(crate) fn read_keys(dir: &Path) -> HashMap<String, KeySpec> {
  let path = dir.join(KEYS_FILE);
  if !private_file_ok(&path) {
    if !KEYS_PERMS_WARNED.swap(true, Ordering::Relaxed) {
      // the PATH may be logged, never the contents: this file holds keys
      eprintln!(
        "esperd: {} is group/world-readable - refusing to use it (chmod 600 {})",
        KEYS_FILE,
        path.display()
      );
    }
    return HashMap::new();
  }
  let raw = match std::fs::read_to_string(&path) {
    Ok(raw) => raw,
    // not written yet (no key configured): nothing to inject, not an error
    Err(_) => return HashMap::new(),
  };
  let parsed: serde_json::Value = match serde_json::from_str(&raw) {
    Ok(value) => value,
    Err(_) => {
      // never echo the file or the parse position: it holds provider keys
      eprintln!("esperd: keys.json is malformed - ignoring it");
      return HashMap::new();
    }
  };
  let Some(entries) = parsed.as_object() else {
    eprintln!("esperd: keys.json is malformed - ignoring it");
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
        "esperd: keys.json entry for {} has no key/scheme - ignored",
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
pub(crate) fn key_header_name(name: &str) -> Option<HeaderName> {
  if name.is_empty() || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
    return None;
  }
  if name.eq_ignore_ascii_case("authorization") {
    return None;
  }
  HeaderName::from_bytes(name.as_bytes()).ok()
}

// ===== POST /keys/set (PROTOCOL 17): the daemon owns keys.json exclusively =====
// The plugin never writes the key file any more: it POSTs the host -> { key,
// scheme } map here once, the daemon validates the shape, writes the file 0600
// ITSELF (write_private) and answers with a COUNT only. The key is never
// returned and never logged - the log line (keys_set_log) and the response body
// (keys_set_ok_body) are built from the entry count alone, and a unit test
// asserts neither contains key material. A malformed body gets a constant
// 400 message that does not echo the input.
pub(crate) const KEYS_SET_MAX_BYTES: usize = 64 * 1024;
pub(crate) const KEYS_SET_MAX_ENTRIES: usize = 64;
pub(crate) const KEYS_SET_MAX_KEY_BYTES: usize = 1024;
pub(crate) const KEYS_SET_BAD_BODY: &str = "keys body is not a valid host -> { key, scheme } map";

// scheme vocabulary, twin of the plugin's defs.validAuthScheme: bearer / body /
// header:<NAME> with a header-legal name (key_header_name also refuses
// "authorization", so provider auth keeps exactly one source)
pub(crate) fn valid_key_scheme(scheme: &str) -> bool {
  if scheme == "bearer" || scheme == "body" {
    return true;
  }
  match scheme.strip_prefix("header:") {
    Some(name) => key_header_name(name).is_some(),
    None => false,
  }
}

// the map key is only ever a lookup key (the lowercased target host), so a
// tight charset keeps whitespace/control chars out of the file
fn valid_key_host(host: &str) -> bool {
  !host.is_empty()
    && host.len() <= 253
    && host.bytes().all(|b| {
      b.is_ascii_lowercase()
        || b.is_ascii_digit()
        || matches!(b, b'.' | b'-' | b':' | b'[' | b']')
    })
}

// parse + validate the /keys/set body: an object of host -> { key, scheme }.
// ANY malformed entry refuses the whole map (no partial writes). Never echoes
// the input on failure.
pub(crate) fn parse_keys_set_body(raw: &[u8]) -> Option<HashMap<String, KeySpec>> {
  if raw.len() > KEYS_SET_MAX_BYTES {
    return None;
  }
  let value: serde_json::Value = serde_json::from_slice(raw).ok()?;
  let obj = value.as_object()?;
  if obj.len() > KEYS_SET_MAX_ENTRIES {
    return None;
  }
  let mut map = HashMap::new();
  for (host, v) in obj {
    let host = host.to_ascii_lowercase();
    if !valid_key_host(&host) {
      return None;
    }
    let spec: KeySpec = serde_json::from_value(v.clone()).ok()?;
    if spec.key.is_empty() || spec.key.len() > KEYS_SET_MAX_KEY_BYTES {
      return None;
    }
    if spec.key.bytes().any(|b| b == b'\n' || b == b'\r') {
      return None;
    }
    if !valid_key_scheme(&spec.scheme) {
      return None;
    }
    map.insert(
      host,
      KeySpec {
        key: spec.key,
        scheme: spec.scheme,
      },
    );
  }
  Some(map)
}

// canonical write: serialize the VALIDATED map (never the raw request bytes),
// so what lands on disk is exactly the shape read_keys parses - at 0600
pub(crate) fn write_keys_file(dir: &Path, map: &HashMap<String, KeySpec>) -> std::io::Result<()> {
  let encoded = serde_json::to_string(map)
    .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
  write_private(&dir.join(KEYS_FILE), &encoded)
}

// the ONLY log line the write path emits: a count, never the contents. Pinned
// by a test asserting no key material can appear in it.
pub(crate) fn keys_set_log(entries: usize) -> String {
  format!(
    "esperd: /keys/set accepted {} host {} - written 0600, contents never logged",
    entries,
    if entries == 1 { "entry" } else { "entries" }
  )
}

// the ONLY response body: a count. Never the map, never a key.
pub(crate) fn keys_set_ok_body(entries: usize) -> String {
  format!("{{\"ok\":true,\"entries\":{}}}", entries)
}

pub(crate) async fn keys_set(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::POST {
    return bad_request("keys/set is POST only");
  }
  let raw = match read_capped_body(req.into_body(), KEYS_SET_MAX_BYTES).await {
    Some(raw) => raw,
    None => return bad_request(KEYS_SET_BAD_BODY),
  };
  let Some(map) = parse_keys_set_body(&raw) else {
    // the constant message never echoes the body: it holds provider keys
    return bad_request(KEYS_SET_BAD_BODY);
  };
  let n = map.len();
  match write_keys_file(&state.dir, &map) {
    Ok(()) => {
      eprintln!("{}", keys_set_log(n));
      (StatusCode::OK, keys_set_ok_body(n)).into_response()
    }
    Err(e) => {
      // the error may name the path, never the contents
      eprintln!("esperd: /keys/set could not write the keys file: {}", e);
      StatusCode::INTERNAL_SERVER_ERROR.into_response()
    }
  }
}

// Top-level "api_key" injection for a provider that takes its key as a JSON body
// field: the plugin sends the body WITHOUT the key, this puts it back. None on
// invalid JSON or a non-object root.
pub(crate) fn splice_api_key(raw: &[u8], key: &str) -> Option<Vec<u8>> {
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
pub(crate) fn query_pairs(uri: &axum::http::Uri) -> Vec<(String, String)> {
  let path_and_query = uri.path_and_query().map(|pq| pq.as_str()).unwrap_or("/");
  match reqwest::Url::parse(&format!("http://127.0.0.1{}", path_and_query)) {
    Ok(url) => url.query_pairs().into_owned().collect(),
    Err(_) => Vec::new(),
  }
}

// https everywhere, plaintext http ONLY to the loopback. Anything else (ftp,
// file, ws, a plaintext http host off-box) is refused: the daemon must never
// become an arbitrary-egress proxy for whoever can read the token file.
pub(crate) fn target_is_allowed(url: &reqwest::Url) -> bool {
  match url.scheme() {
    "https" => url.host_str().map(|host| !host.is_empty()).unwrap_or(false),
    "http" => matches!(url.host_str(), Some("127.0.0.1") | Some("localhost")),
    _ => false,
  }
}

// egress <method> <host> -> <status> (envelope=N): host only, never the query
// string, never a header, never the provider key.
pub(crate) fn log_egress(method: &Method, host: &str, status: u16, envelope: bool) {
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
pub(crate) fn parse_pins(s: &str) -> Option<Vec<IpAddr>> {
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
pub(crate) fn ip_is_public(ip: IpAddr) -> bool {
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

pub(crate) fn pins_all_public(pins: &[IpAddr]) -> bool {
  !pins.is_empty() && pins.iter().all(|ip| ip_is_public(*ip))
}

// hop bodies land in the plugin data dir ROOT, not next to keys.json: that root
// is where the plugin's periodic and boot temp sweeps look for hop-*.tmp, so a
// body abandoned by a killed callback still gets swept. The plugin never supplies
// a path - the name is generated here - so there is no path input to traverse.
// A /egress body file must be a BARE name in the plugin data dir ROOT: no
// separator, no traversal, no dot-leading name. The daemon opens exactly
// <data dir>/<name>, so a caller cannot point it at an arbitrary path.
// <plugin data dir> itself: the daemon dir's parent. Bodies and the plugin's
// temp sweeps all live at this level.
pub(crate) fn daemon_root(daemon_dir: &Path) -> PathBuf {
  match daemon_dir.parent() {
    Some(parent) if !parent.as_os_str().is_empty() => parent.to_path_buf(),
    _ => daemon_dir.to_path_buf(),
  }
}

pub(crate) fn body_file_path(daemon_dir: &Path, name: &str) -> Option<PathBuf> {
  if name.is_empty() || name.len() > 128 || name.starts_with('.') || name.contains("..") {
    return None;
  }
  if !name
    .bytes()
    .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-' || b == b'_')
  {
    return None;
  }
  Some(daemon_root(daemon_dir).join(name))
}

pub(crate) fn hop_body_path(daemon_dir: &Path) -> PathBuf {
  static HOP_SEQ: AtomicU64 = AtomicU64::new(1);
  let root = daemon_root(daemon_dir);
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
pub(crate) fn relay_error_response(status: u16, body: &str) -> Response {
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
pub(crate) async fn read_capped_response(mut resp: reqwest::Response, cap: usize) -> (String, bool) {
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
pub(crate) async fn read_capped_error(resp: reqwest::Response) -> (String, bool) {
  read_capped_response(resp, RELAY_ERROR_MAX_BYTES).await
}

// Response relay: provider status (or 200 under the envelope) + provider
// Content-Type + the body streamed through, never buffered.
pub(crate) fn stream_response(resp: reqwest::Response, status: StatusCode) -> Response {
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
pub(crate) struct HopEnvelope {
  pub(crate) status: u16,
  pub(crate) location: String,
  pub(crate) content_type: String,
  pub(crate) path: String,
  pub(crate) size: u64,
  pub(crate) truncated: bool,
  // present only when the daemon could not produce a body at all (transport or
  // local write failure): the plugin then downgrades to its curl tier
  #[serde(skip_serializing_if = "Option::is_none")]
  pub(crate) error: Option<String>,
}

pub(crate) fn hop_failed(detail: String) -> Response {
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

pub(crate) fn header_text(headers: &HeaderMap, name: header::HeaderName) -> String {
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
pub(crate) async fn write_hop_body(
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
pub(crate) fn hop_log_line(host: &str, status: u16, bytes: u64, ms: u128) -> String {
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
pub(crate) async fn hop_egress(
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

pub(crate) fn relay_builder(method: &Method, target: reqwest::Url) -> reqwest::RequestBuilder {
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
pub(crate) fn forward_headers(builder: reqwest::RequestBuilder, headers: &HeaderMap) -> reqwest::RequestBuilder {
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
pub(crate) fn inject_host_key(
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
          eprintln!("esperd: unusable key value for {} - no key injected", host);
          builder
        }
      },
      None => {
        eprintln!("esperd: unknown key scheme for {} - no key injected", host);
        builder
      }
    },
  }
}

pub(crate) async fn egress(State(state): State<AppState>, req: Request) -> Response {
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
  // GET-only upstream (defs.daemonHopUrl refuses a non-https target), so a POST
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
    eprintln!("esperd: body key scheme on a GET for {} - no key injected", host);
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
          "esperd: relay error body trimmed to {} bytes",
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
