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
// IPv4 loopback only: this machine has no IPv6 egress, and a wildcard or v6
// bind would expose the service beyond the local host.

use std::collections::HashMap;
use std::io::Write;
use std::net::{IpAddr, SocketAddr};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;
use std::time::Duration;

use tokio::net::TcpListener;

use axum::body::HttpBody;
use axum::extract::{Request, State};
use axum::http::{header, HeaderMap, HeaderName, HeaderValue, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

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
const PROTOCOL: u32 = 3;
// provider error bodies above this are trimmed before they go into the single
// relay_error event (twin of defs.SIDECAR_RELAY_ERROR_MAX_BYTES)
const RELAY_ERROR_MAX_BYTES: usize = 32768;
// a request body the daemon has to REWRITE (the "body" key scheme) is read into
// memory, so it is bounded: 64 KB is far above any provider request this plugin
// sends and far below anything worth buffering
const BODY_SPLICE_MAX_BYTES: usize = 65536;
// hop bodies stream to a file, so this cap only bounds disk use: 32 MiB is well
// above any real page and still small enough that a runaway response cannot fill
// the data dir (the envelope reports "truncated" when it is hit)
const HOP_BODY_MAX_BYTES: usize = 32 * 1024 * 1024;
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

fn authorized(token: &str, headers: &HeaderMap) -> bool {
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
async fn read_capped_body(mut body: axum::body::Body, cap: usize) -> Option<Vec<u8>> {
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
fn hop_body_path(sidecar_dir: &Path) -> PathBuf {
  static HOP_SEQ: AtomicU64 = AtomicU64::new(1);
  let root = match sidecar_dir.parent() {
    Some(parent) if !parent.as_os_str().is_empty() => parent.to_path_buf(),
    _ => sidecar_dir.to_path_buf(),
  };
  let stamp = std::time::SystemTime::now()
    .duration_since(std::time::UNIX_EPOCH)
    .map(|elapsed| elapsed.as_millis())
    .unwrap_or(0);
  let seq = HOP_SEQ.fetch_add(1, Ordering::Relaxed);
  root.join(format!("hop-{}-{}.tmp", stamp, seq))
}

fn bad_request(msg: &str) -> Response {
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

// Read at most RELAY_ERROR_MAX_BYTES of an error body and drop the rest with
// the response: a huge provider error page never lands in memory whole. The
// second value reports whether the cap trimmed anything.
async fn read_capped_error(mut resp: reqwest::Response) -> (String, bool) {
  let mut buf: Vec<u8> = Vec::with_capacity(1024);
  let mut trimmed = false;
  loop {
    match resp.chunk().await {
      Ok(Some(chunk)) => {
        if buf.len() + chunk.len() > RELAY_ERROR_MAX_BYTES {
          let room = RELAY_ERROR_MAX_BYTES - buf.len();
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
      eprintln!("egress hop GET {} -> 0 (bytes=0)", host);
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
      eprintln!("egress hop GET {} -> 0 (bytes=0)", host);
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
      eprintln!("egress hop GET {} -> 0 (bytes=0)", host);
      return hop_failed(format!("hop body write: {}", e));
    }
  };
  eprintln!("egress hop GET {} -> {} (bytes={})", host, status, size);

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
  for (key, value) in query_pairs(req.uri()) {
    match key.as_str() {
      "url" => target_raw = Some(value),
      "envelope" => envelope = value == "1",
      "hop" => hop_raw = Some(value),
      "pins" => pins_raw = Some(value),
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

  let mut builder = if method == Method::GET {
    egress_client().get(target)
  } else {
    egress_client().post(target)
  };
  // ONLY these cross the loopback. An Authorization header from the plugin is
  // never copied through, so provider auth can only ever come from keys.json and
  // the plugin can neither override it nor leak it via this socket.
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
  let keys = read_keys(&state.dir);
  let spec = keys.get(&host);
  let scheme = spec.map(|spec| spec.scheme.as_str()).unwrap_or("");
  let mut spliced_body: Option<Vec<u8>> = None;
  if method != Method::GET {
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
  if let Some(spec) = spec {
    match scheme {
      "bearer" => builder = builder.bearer_auth(&spec.key),
      // already spliced into the body above; a GET has no body to splice
      "body" => {
        if method == Method::GET {
          eprintln!("esper-sidecar: body key scheme on a GET for {} - no key injected", host);
        }
      }
      other => match other.strip_prefix("header:").and_then(key_header_name) {
        Some(name) => match HeaderValue::from_str(&spec.key) {
          Ok(value) => builder = builder.header(name, value),
          Err(_) => eprintln!("esper-sidecar: unusable key value for {} - no key injected", host),
        },
        None => eprintln!("esper-sidecar: unknown key scheme for {} - no key injected", host),
      },
    }
  }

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
    // /version is the probe; /egress is the provider relay. Every other method
    // on these paths (and every other path) is a 404, not axum's default 405.
    .route("/version", get(version).fallback(not_found))
    .route("/egress", get(egress).post(egress).fallback(not_found))
    .with_state(AppState { token, dir });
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
}
