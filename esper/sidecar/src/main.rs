// Esper sidecar - the loopback transport helper for the Esper Noctalia plugin.
//
// Stage 1 skeleton: bind 127.0.0.1 on an ephemeral port, publish the port and a
// token into the plugin data dir, and answer one auth-protected GET /version.
// Nothing else is offloaded yet; the plugin's curl/python transport stays in
// place until a later stage moves work here.
//
// IPv4 loopback only: this machine has no IPv6 egress, and a wildcard or v6
// bind would expose the service beyond the local host.

use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

use tokio::net::TcpListener;

use axum::extract::State;
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use serde::Serialize;

const BIND_ADDR: &str = "127.0.0.1:0";
const SIDECAR_DIR: &str = "sidecar";
const TOKEN_FILE: &str = "token.txt";
const PORT_FILE: &str = "port.txt";
// wire protocol of this skeleton; the plugin compares it against its own
// SIDECAR_PROTOCOL and falls back to the spawned transport when it is newer
const PROTOCOL: u32 = 0;

#[derive(Clone)]
struct AppState {
  // never logged, never echoed: it only ever answers an Authorization compare
  token: String,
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

async fn version(State(state): State<AppState>, headers: HeaderMap) -> Response {
  let expected = format!("Bearer {}", state.token);
  let authorized = headers
    .get(header::AUTHORIZATION)
    .and_then(|value| value.to_str().ok())
    .map(|value| value == expected)
    .unwrap_or(false);
  if !authorized {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  Json(VersionBody {
    name: "esper-sidecar",
    version: env!("CARGO_PKG_VERSION"),
    protocol: PROTOCOL,
  })
  .into_response()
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
    // the skeleton has exactly one endpoint: every other method on this path
    // (and every other path) is a 404, not axum's default 405
    .route("/version", get(version).fallback(not_found))
    .with_state(AppState { token });
  // no shutdown handling: systemd owns the process lifetime
  axum::serve(listener, app)
    .await
    .unwrap_or_else(|e| die(format!("server stopped: {}", e)));
}
