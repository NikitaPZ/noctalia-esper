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
// IPv4 loopback only: this machine has no IPv6 egress, and a wildcard or v6
// bind would expose the service beyond the local host.

use std::collections::HashMap;
use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::pin::Pin;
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
const PROTOCOL: u32 = 2;
// provider error bodies above this are trimmed before they go into the single
// relay_error event (twin of defs.SIDECAR_RELAY_ERROR_MAX_BYTES)
const RELAY_ERROR_MAX_BYTES: usize = 32768;
// a request body the daemon has to REWRITE (the "body" key scheme) is read into
// memory, so it is bounded: 64 KB is far above any provider request this plugin
// sends and far below anything worth buffering
const BODY_SPLICE_MAX_BYTES: usize = 65536;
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

async fn egress(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  let method = req.method().clone();

  let mut target_raw: Option<String> = None;
  let mut envelope = false;
  for (key, value) in query_pairs(req.uri()) {
    match key.as_str() {
      "url" => target_raw = Some(value),
      "envelope" => envelope = value == "1",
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
