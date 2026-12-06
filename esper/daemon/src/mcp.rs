//! mcp.rs - POST /mcp/call: the MCP (Model Context Protocol) Streamable HTTP
//! client, daemon-side (PROTOCOL 16). The plugin never speaks JSON-RPC and
//! never sees a server credential: it names a server from
//! <user config dir>/mcp/servers.json = <config>/noctalia/esper/mcp/servers.json
//! since plugin 1.77.0 (legacy <plugin data dir>/mcp/servers.json still read as
//! fallback). The file holds the standard mcpServers shape, pastable
//! from other clients, and this daemon loads and validates
//! that file itself, so bearer tokens live in the config file daemon-side only
//! and never cross the loopback. One JSON-RPC 2.0 message per request -
//! initialize / notifications/initialized / tools/list / tools/call all ride
//! the same envelope - answered inside a per-server timeout so the answer
//! always lands within the shell's hard 30s HTTP cap (stage 1 is SYNCHRONOUS:
//! a long-running tools/call gets an honest "timed out" result).
//!
//! Streamable HTTP only: Accept: application/json, text/event-stream. Plain-JSON
//! responses pass through; text/event-stream responses are parsed here until
//! the data line whose JSON-RPC id matches the request. Sessions live in an
//! in-memory map (server -> Mcp-Session-Id), never persisted, never logged; a
//! 404 on a call re-initializes once and retries that one call.
//!
//! Egress reuses the hop plumbing: v4-first resolve, one pooled client per
//! resolved address set, redirects never followed, and the public-address gate
//! with a LOOPBACK EXEMPTION (http to 127.0.0.1/::1/localhost is allowed for
//! local servers; any other plaintext http is refused). Custom headers come
//! from servers.json with a reserved-name denylist + token charset + value cap
//! (HeaderValue rejects CR/LF, so a value can never smuggle a header split).
//! Never logged: params, header values, session ids.
#![allow(unused_imports, dead_code)]
use crate::*;
use std::collections::HashMap;
use std::net::IpAddr;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::extract::{Request, State};
use axum::http::{header, HeaderMap, HeaderName, HeaderValue, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde::{Deserialize, Serialize};
use serde_json::json;

const MCP_DIR: &str = "mcp";
const MCP_SERVERS_FILE: &str = "servers.json";
// loopback request body cap; params (tool arguments) ride inside it
const MCP_REQ_MAX_BYTES: usize = 65536;
// one JSON-RPC response body is read up to this cap (SSE early-exits at the
// matching id once the accumulated buffer holds it)
const MCP_RESP_MAX_BYTES: usize = 1024 * 1024;
// per text part of a tools/call result, in chars (the plugin caps again when it
// wraps the output, but a multi-MB result must not cross the loopback whole)
const MCP_TEXT_PART_MAX: usize = 32768;
// content parts kept per tool result
const MCP_CONTENT_MAX: usize = 64;
// chars of error text that ride the ok=false envelope
const MCP_ERROR_MAX: usize = 4000;
// PROTOCOL 19: tools/list shaping happens daemon-side - a server advertising
// more tools than this, or one tool whose schema serializes past this, is
// dropped with a count so the plugin can say so honestly
const MCP_TOOLS_PER_SERVER_MAX: usize = 128;
const MCP_SCHEMA_MAX_BYTES: usize = 65536;
const MCP_HEADER_VALUE_MAX: usize = 8192;
const MCP_HEADERS_MAX: usize = 16;
const MCP_SERVERS_MAX: usize = 16;
const MCP_CONFIG_MAX_BYTES: usize = 256 * 1024;
const MCP_URL_MAX: usize = 2048;
const MCP_NAME_MAX: usize = 32;
const MCP_METHOD_MAX: usize = 64;
const MCP_SESSION_MAX: usize = 128;
const MCP_TIMEOUT_MIN_S: u64 = 5;
const MCP_TIMEOUT_MAX_S: u64 = 25;
const MCP_TIMEOUT_DEFAULT_S: u64 = 20;
const MCP_PROTOCOL_VERSION: &str = "2025-06-18";
// JSON-RPC request ids: process-local sequence, never persisted
static MCP_RPC_SEQ: AtomicU64 = AtomicU64::new(1);

// Header names a servers.json entry may NOT set: the daemon owns its own
// framing, and a config-injected value here would smuggle a second
// Content-Type/Accept or a session id. Every other name must be a valid HTTP
// token (HeaderName::from_bytes enforces the charset).
const MCP_RESERVED_HEADERS: [&str; 10] = [
  "host",
  "connection",
  "content-length",
  "transfer-encoding",
  "te",
  "trailer",
  "upgrade",
  "accept",
  "content-type",
  "mcp-session-id",
];

#[derive(Deserialize)]
struct McpCallReq {
  server: String,
  method: String,
  #[serde(default)]
  params: serde_json::Value,
  #[serde(default)]
  session_id: String,
  // PROTOCOL 19: tools/call delivery cap, enforced daemon-side so the
  // plugin's callback decodes a frame-sized reply. Absent = pass-through.
  #[serde(default)]
  max_chars: Option<usize>,
}

#[derive(Serialize)]
struct McpReply {
  ok: bool,
  #[serde(skip_serializing_if = "Option::is_none")]
  result: Option<serde_json::Value>,
  #[serde(skip_serializing_if = "Option::is_none")]
  error: Option<String>,
  #[serde(skip_serializing_if = "Option::is_none")]
  session_id: Option<String>,
}

impl McpReply {
  fn err(e: &str) -> McpReply {
    McpReply {
      ok: false,
      result: None,
      error: Some(truncate_chars(e, MCP_ERROR_MAX).0),
      session_id: None,
    }
  }
  fn err_with_session(e: &str, sid: Option<String>) -> McpReply {
    McpReply {
      ok: false,
      result: None,
      error: Some(truncate_chars(e, MCP_ERROR_MAX).0),
      session_id: sid,
    }
  }
}

// A validated servers.json entry. `headers` are pre-validated HeaderName/Value
// pairs, so building the request can never panic on a malformed config value.
struct McpServer {
  url: reqwest::Url,
  host: String,
  port: u16,
  headers: Vec<(HeaderName, HeaderValue)>,
  timeout: Duration,
}

// Debug without the credential material: headers print as a count only, so a
// stray debug print can never put a token in the journal.
impl std::fmt::Debug for McpServer {
  fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
    f.debug_struct("McpServer")
      .field("host", &self.host)
      .field("port", &self.port)
      .field("headers", &format!("{} entries", self.headers.len()))
      .field("timeout", &self.timeout)
      .finish()
  }
}

struct RawReply {
  status: u16,
  session_id: Option<String>,
  content_type: String,
  body: String,
}

// ===== pure validators (unit-tested) =====

// server names: [a-z][a-z0-9_-]{1,31} - the plugin's validateServers enforces
// the same rule; the daemon re-checks because it is the egress boundary
pub(crate) fn mcp_name_ok(name: &str) -> bool {
  let b = name.as_bytes();
  if b.len() < 2 || b.len() > MCP_NAME_MAX || !b[0].is_ascii_lowercase() {
    return false;
  }
  b[1..]
    .iter()
    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'_' || *c == b'-')
}

// JSON-RPC method names: tools/call, notifications/initialized, ...
pub(crate) fn mcp_method_ok(method: &str) -> bool {
  let b = method.as_bytes();
  !b.is_empty()
    && b.len() <= MCP_METHOD_MAX
    && b.iter().all(|c| {
      c.is_ascii_alphanumeric() || *c == b'/' || *c == b'_' || *c == b'-' || *c == b'.'
    })
}

// https to any host; plaintext http ONLY to a loopback host (local MCP
// servers). No userinfo (a credential in the URL would leak into logs and
// proxies), no fragment.
pub(crate) fn mcp_url_allowed(url: &reqwest::Url) -> bool {
  if url.username() != "" || url.password().is_some() || url.fragment().is_some() {
    return false;
  }
  match url.scheme() {
    "https" => url.host_str().map(|h| !h.is_empty()).unwrap_or(false),
    "http" => url_loopback_host(url),
    _ => false,
  }
}

pub(crate) fn url_loopback_host(url: &reqwest::Url) -> bool {
  match url.host_str() {
    Some("127.0.0.1") => true,
    Some(d) if d.eq_ignore_ascii_case("localhost") => true,
    // host_str keeps the brackets on IPv6 literals: [::1]
    Some(h) if h.starts_with('[') && h.ends_with(']') => h[1..h.len() - 1]
      .parse::<std::net::Ipv6Addr>()
      .map(|ip| ip.is_loopback())
      .unwrap_or(false),
    _ => false,
  }
}

// The public-address gate with the loopback exemption: an http(s) URL whose
// host IS loopback may resolve to loopback addresses; anything else must be
// globally routable (same ip_is_public as the hop path - one bad answer
// poisons the whole host, the rebinding shape).
pub(crate) fn mcp_addrs_ok(addrs: &[IpAddr], allow_loopback: bool) -> bool {
  !addrs.is_empty()
    && addrs.iter().all(|ip| {
      if ip_is_public(*ip) {
        true
      } else {
        allow_loopback && ip.is_loopback()
      }
    })
}

// A config header entry -> a validated pair, or None when it must not be sent.
// Reserved names are refused outright; HeaderName::from_bytes enforces the
// token charset; HeaderValue::from_str rejects CR/LF and the other control
// chars, so a value can never smuggle a header split; the cap bounds one entry.
pub(crate) fn mcp_header(name: &str, value: &str) -> Option<(HeaderName, HeaderValue)> {
  if name.is_empty() || name.len() > 128 {
    return None;
  }
  if MCP_RESERVED_HEADERS.contains(&name.to_ascii_lowercase().as_str()) {
    return None;
  }
  let hname = HeaderName::from_bytes(name.as_bytes()).ok()?;
  if value.is_empty() || value.len() > MCP_HEADER_VALUE_MAX {
    return None;
  }
  let hval = HeaderValue::from_str(value).ok()?;
  Some((hname, hval))
}

// Session ids: sent back as the mcp-session-id header, so they must be valid
// header values (no CR/LF) and are capped. Never logged, never persisted.
pub(crate) fn mcp_session_ok(s: &str) -> bool {
  !s.is_empty() && s.len() <= MCP_SESSION_MAX && HeaderValue::from_str(s).is_ok()
}

// A 404 on a call means the server forgot the session: re-initialize once and
// retry that one call. initialize / notifications/* never re-init themselves.
pub(crate) fn should_reinit(status: u16, method: &str) -> bool {
  status == 404 && method != "initialize" && !method.starts_with("notifications/")
}

// Parse an SSE body into JSON values, one per event block (data: lines joined
// with \n per the SSE spec). Non-JSON data (comments, heartbeats, [DONE]) is
// skipped, never an error.
pub(crate) fn parse_sse_json_events(body: &str) -> Vec<serde_json::Value> {
  let mut out = Vec::new();
  let normalized = body.replace("\r\n", "\n");
  for block in normalized.split("\n\n") {
    let mut data = String::new();
    for line in block.split('\n') {
      if let Some(rest) = line.strip_prefix("data:") {
        if !data.is_empty() {
          data.push('\n');
        }
        data.push_str(rest.strip_prefix(' ').unwrap_or(rest));
      }
    }
    if data.is_empty() {
      continue;
    }
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(&data) {
      out.push(v);
    }
  }
  out
}

// The JSON-RPC response for `id` out of a plain-JSON or SSE reply body.
pub(crate) fn rpc_response_from_body(
  content_type: &str,
  body: &str,
  id: Option<u64>,
) -> Result<serde_json::Value, String> {
  let is_sse = content_type.to_ascii_lowercase().contains("text/event-stream");
  if is_sse {
    let want = id.ok_or_else(|| "sse reply to a notification".to_string())?;
    parse_sse_json_events(body)
      .into_iter()
      .find(|v| v.get("id").and_then(|i| i.as_u64()) == Some(want))
      .ok_or_else(|| "sse reply carried no matching id".to_string())
  } else {
    serde_json::from_str::<serde_json::Value>(body).map_err(|_| "reply is not JSON".to_string())
  }
}

// Map a JSON-RPC response to (result | error): a JSON-RPC error object and an
// MCP isError tool result both become Err(capped message).
pub(crate) fn shape_rpc_result(
  resp: &serde_json::Value,
) -> Result<serde_json::Value, String> {
  if let Some(err) = resp.get("error") {
    let msg = err
      .get("message")
      .and_then(|m| m.as_str())
      .unwrap_or("mcp error");
    let text = match err.get("code").and_then(|c| c.as_i64()) {
      Some(c) => format!("mcp error {}: {}", c, msg),
      None => msg.to_string(),
    };
    return Err(truncate_chars(&text, MCP_ERROR_MAX).0);
  }
  let Some(result) = resp.get("result") else {
    return Err("reply has neither result nor error".to_string());
  };
  if result.get("isError").and_then(|v| v.as_bool()).unwrap_or(false) {
    // MCP tool error: the message rides in content[] text parts
    let mut msg = String::new();
    if let Some(content) = result.get("content").and_then(|c| c.as_array()) {
      for part in content {
        if part.get("type").and_then(|t| t.as_str()) == Some("text") {
          if let Some(t) = part.get("text").and_then(|t| t.as_str()) {
            if !msg.is_empty() {
              msg.push('\n');
            }
            msg.push_str(t);
          }
        }
      }
    }
    if msg.is_empty() {
      msg = "mcp tool error (no text content)".to_string();
    }
    return Err(truncate_chars(&msg, MCP_ERROR_MAX).0);
  }
  Ok(result.clone())
}

// Cap a tools/call result daemon-side: content parts kept up to MCP_CONTENT_MAX,
// each text part truncated at MCP_TEXT_PART_MAX chars with a marker.
pub(crate) fn cap_tool_result(result: &serde_json::Value) -> serde_json::Value {
  let mut out = result.clone();
  let Some(content) = out.get_mut("content").and_then(|c| c.as_array_mut()) else {
    return out;
  };
  if content.len() > MCP_CONTENT_MAX {
    content.truncate(MCP_CONTENT_MAX);
  }
  for part in content.iter_mut() {
    let is_text = part.get("type").and_then(|t| t.as_str()) == Some("text");
    if !is_text {
      continue;
    }
    if let Some(v) = part.get_mut("text") {
      if let Some(s) = v.as_str() {
        let (t, cut) = truncate_chars(s, MCP_TEXT_PART_MAX);
        if cut {
          *v = serde_json::Value::String(format!(
            "{}… [truncated by the daemon at {} chars]",
            t, MCP_TEXT_PART_MAX
          ));
        }
      }
    }
  }
  out
}

// ===== servers.json (loaded + validated per request) =====

// Which servers.json to read: the user config dir (<config>/noctalia/esper/mcp,
// plugin 1.77.0+) wins when the file exists there; otherwise the legacy
// <dataDir>/mcp/servers.json. Returns the file path and whether it is the
// config-dir copy.
fn servers_json_candidate(config_dir: Option<&Path>, data_root: &Path) -> (PathBuf, bool) {
  if let Some(cfg) = config_dir {
    let p = cfg.join(MCP_DIR).join(MCP_SERVERS_FILE);
    if p.is_file() {
      return (p, true);
    }
  }
  (data_root.join(MCP_DIR).join(MCP_SERVERS_FILE), false)
}

// The config-dir copy sits outside the shell-enforced 0700 data dir, so it
// carries the same owner-only gate as keys.json (mode & 0o077 == 0) - but as a
// per-request error, not a startup death, since the file is user-editable.
fn config_copy_perm_check(path: &Path) -> Result<(), String> {
  if let Ok(m) = std::fs::metadata(path) {
    if !crate::mode_is_owner_only(m.mode()) {
      return Err(format!(
        "mcp servers.json is group/world-readable (mode {:04o}) - chmod 600 it",
        m.mode() & 0o777
      ));
    }
  }
  Ok(())
}

// Load + validate the servers.json the state resolves to (see
// servers_json_candidate). Read per request on purpose: the user edits the
// file between scans and a cached copy would outlive the edit.
pub(crate) fn load_mcp_servers_for(state: &AppState) -> Result<HashMap<String, McpServer>, String> {
  let (path, from_config) = servers_json_candidate(state.config_dir.as_deref(), &daemon_root(&state.dir));
  if from_config {
    config_copy_perm_check(&path)?;
  }
  load_mcp_servers_file(&path)
}

// Load + validate <root>/mcp/servers.json. Standard mcpServers shape. stdio
// entries (a `command` key) are refused - persistent processes do not fit the
// one-shot request model. Unknown keys are ignored daemon-side (enabled/tier
// are plugin policy; the plugin's validateServers is the strict one). Error
// strings name the server and the broken FIELD, never a URL (which could carry
// userinfo) or a header value.
pub(crate) fn load_mcp_servers(root: &Path) -> Result<HashMap<String, McpServer>, String> {
  load_mcp_servers_file(&root.join(MCP_DIR).join(MCP_SERVERS_FILE))
}

fn load_mcp_servers_file(path: &Path) -> Result<HashMap<String, McpServer>, String> {
  let raw = match std::fs::read_to_string(path) {
    Ok(raw) => raw,
    // no config file = no servers, not an error (first boot)
    Err(_) => return Ok(HashMap::new()),
  };
  if raw.len() > MCP_CONFIG_MAX_BYTES {
    return Err("mcp servers.json is too large".to_string());
  }
  let parsed: serde_json::Value =
    serde_json::from_str(&raw).map_err(|_| "mcp servers.json is not JSON".to_string())?;
  let Some(servers) = parsed.get("mcpServers").and_then(|v| v.as_object()) else {
    return Err("mcp servers.json has no mcpServers object".to_string());
  };
  if servers.len() > MCP_SERVERS_MAX {
    return Err(format!("at most {} servers per config", MCP_SERVERS_MAX));
  }
  let mut out = HashMap::new();
  for (name, entry) in servers {
    if !mcp_name_ok(name) {
      return Err(format!("invalid server name '{}'", name));
    }
    if !entry.is_object() {
      return Err(format!("server '{}' must be an object", name));
    }
    if entry.get("command").is_some() {
      return Err(format!(
        "server '{}': stdio (command) servers are not supported",
        name
      ));
    }
    let Some(url_raw) = entry.get("url").and_then(|v| v.as_str()) else {
      return Err(format!("server '{}': missing url", name));
    };
    if url_raw.len() > MCP_URL_MAX {
      return Err(format!("server '{}': url too long", name));
    }
    let url = reqwest::Url::parse(url_raw).map_err(|_| format!("server '{}': invalid url", name))?;
    if !mcp_url_allowed(&url) {
      return Err(format!(
        "server '{}': url must be https (or http to a loopback host), with no userinfo and no fragment",
        name
      ));
    }
    let mut headers = Vec::new();
    if let Some(h) = entry.get("headers") {
      let Some(map) = h.as_object() else {
        return Err(format!("server '{}': headers must be an object", name));
      };
      if map.len() > MCP_HEADERS_MAX {
        return Err(format!("server '{}': at most {} headers", name, MCP_HEADERS_MAX));
      }
      // sorted so the built request is deterministic
      let mut pairs: Vec<(&String, &serde_json::Value)> = map.iter().collect();
      pairs.sort_by(|a, b| a.0.cmp(b.0));
      for (k, v) in pairs {
        let Some(vs) = v.as_str() else {
          return Err(format!("server '{}': header '{}' value must be a string", name, k));
        };
        match mcp_header(k, vs) {
          Some(hv) => headers.push(hv),
          None => {
            return Err(format!(
              "server '{}': header '{}' is reserved, invalid or over {} chars",
              name, k, MCP_HEADER_VALUE_MAX
            ))
          }
        }
      }
    }
    let timeout = match entry.get("timeout_s").and_then(|v| v.as_f64()) {
      Some(s) => Duration::from_secs(
        s.clamp(MCP_TIMEOUT_MIN_S as f64, MCP_TIMEOUT_MAX_S as f64) as u64,
      ),
      None => Duration::from_secs(MCP_TIMEOUT_DEFAULT_S),
    };
    let host = url.host_str().unwrap_or("").to_ascii_lowercase();
    let port = url.port_or_known_default().unwrap_or(443);
    out.insert(
      name.clone(),
      McpServer {
        url,
        host,
        port,
        headers,
        timeout,
      },
    );
  }
  Ok(out)
}

// ===== the exchange =====

// Resolve v4-first. NO shared DNS cache: the hop path's cache entries are
// public-gated at insert time, and MCP must also resolve loopback hosts, so a
// shared cache would leak one gate's verdict into the other. MCP calls are
// one-shot, so a fresh lookup per call is the right trade.
async fn mcp_resolve_host(host: &str, port: u16) -> Result<Vec<IpAddr>, String> {
  let addrs: Vec<IpAddr> = match tokio::net::lookup_host((host, port)).await {
    Ok(iter) => order_addrs(iter.map(|a| a.ip()).collect()),
    Err(_) => return Err(format!("could not resolve host ({})", host)),
  };
  if addrs.is_empty() {
    return Err(format!("could not resolve host ({})", host));
  }
  Ok(addrs)
}

// Read the reply body up to MCP_RESP_MAX_BYTES; for SSE, stop as soon as the
// accumulated buffer holds the data event with the matching id (a server that
// keeps the stream open must not burn the whole per-call timeout).
async fn read_reply_body(
  mut resp: reqwest::Response,
  is_sse: bool,
  id: Option<u64>,
) -> (String, bool) {
  let mut buf: Vec<u8> = Vec::with_capacity(1024);
  let mut trimmed = false;
  loop {
    match resp.chunk().await {
      Ok(Some(chunk)) => {
        if buf.len() + chunk.len() > MCP_RESP_MAX_BYTES {
          let room = MCP_RESP_MAX_BYTES - buf.len();
          buf.extend_from_slice(&chunk[..room]);
          trimmed = true;
          break;
        }
        buf.extend_from_slice(&chunk);
        if is_sse {
          if let Some(want) = id {
            let text = String::from_utf8_lossy(&buf);
            if parse_sse_json_events(&text)
              .iter()
              .any(|v| v.get("id").and_then(|i| i.as_u64()) == Some(want))
            {
              break;
            }
          }
        }
      }
      Ok(None) => break,
      Err(_) => break,
    }
  }
  (String::from_utf8_lossy(&buf).into_owned(), trimmed)
}

// One JSON-RPC 2.0 message over Streamable HTTP. `rpc_id` None = notification
// (no id field; the server answers 202 and the body is not a response).
async fn mcp_exchange(
  state: &AppState,
  srv: &McpServer,
  method: &str,
  params: &serde_json::Value,
  session_id: Option<&str>,
  rpc_id: Option<u64>,
) -> Result<RawReply, String> {
  let allow_loopback = url_loopback_host(&srv.url);
  let addrs = mcp_resolve_host(&srv.host, srv.port).await?;
  if !mcp_addrs_ok(&addrs, allow_loopback) {
    return Err(format!("host resolves to a refused address ({})", srv.host));
  }
  // the hop pool keys clients by (host, port, address set), so MCP reuses it
  // and pays one TLS handshake per address set, not per call
  let client = hop_client(state, &srv.host, srv.port, &addrs)
    .await
    .map_err(|e| format!("client: {}", e))?;
  let mut body = serde_json::json!({
    "jsonrpc": "2.0",
    "method": method,
    "params": params,
  });
  if let Some(id) = rpc_id {
    body["id"] = serde_json::json!(id);
  }
  let body = serde_json::to_string(&body).map_err(|_| "cannot encode the request".to_string())?;
  let mut builder = client
    .post(srv.url.clone())
    .header(header::CONTENT_TYPE, "application/json")
    .header(header::ACCEPT, "application/json, text/event-stream")
    .body(body);
  for (n, v) in &srv.headers {
    builder = builder.header(n, v);
  }
  if let Some(sid) = session_id {
    // validated by mcp_session_ok before it gets here; build the value
    // explicitly so a bad one can never panic inside reqwest
    if let Ok(hv) = HeaderValue::from_str(sid) {
      builder = builder.header("mcp-session-id", hv);
    }
  }
  let resp = builder
    .send()
    .await
    .map_err(|e| format!("transport: {}", e.without_url()))?;
  let status = resp.status().as_u16();
  let session_id = resp
    .headers()
    .get("mcp-session-id")
    .and_then(|v| v.to_str().ok())
    .map(|s| s.to_string());
  let content_type = header_text(resp.headers(), header::CONTENT_TYPE);
  let is_sse = content_type.to_ascii_lowercase().contains("text/event-stream");
  let (body, _trimmed) = read_reply_body(resp, is_sse, rpc_id).await;
  Ok(RawReply {
    status,
    session_id,
    content_type,
    body,
  })
}

// initialize + notifications/initialized; stores and returns the session id.
async fn mcp_handshake(state: &AppState, srv: &McpServer, server_name: &str) -> Result<String, String> {
  let id = MCP_RPC_SEQ.fetch_add(1, Ordering::Relaxed);
  let params = serde_json::json!({
    "protocolVersion": MCP_PROTOCOL_VERSION,
    "capabilities": {},
    "clientInfo": { "name": "esperd", "version": env!("CARGO_PKG_VERSION") },
  });
  let reply = mcp_exchange(state, srv, "initialize", &params, None, Some(id)).await?;
  if !(200..300).contains(&reply.status) {
    return Err(format!("initialize http {}", reply.status));
  }
  let resp = rpc_response_from_body(&reply.content_type, &reply.body, Some(id))?;
  shape_rpc_result(&resp)?;
  let sid = match &reply.session_id {
    Some(s) if mcp_session_ok(s) => s.clone(),
    _ => return Err("initialize returned no Mcp-Session-Id".to_string()),
  };
  state
    .mcp_sessions
    .lock()
    .await
    .insert(server_name.to_string(), sid.clone());
  let nreply = mcp_exchange(
    state,
    srv,
    "notifications/initialized",
    &serde_json::json!({}),
    Some(&sid),
    None,
  )
  .await?;
  if !(200..300).contains(&nreply.status) {
    return Err(format!("notifications/initialized http {}", nreply.status));
  }
  Ok(sid)
}

async fn mcp_call_run(state: &AppState, srv: &McpServer, req: &McpCallReq) -> McpReply {
  let method = req.method.clone();
  let params = if req.params.is_null() {
    serde_json::json!({})
  } else {
    req.params.clone()
  };
  let is_notification = method.starts_with("notifications/");
  let mut id = if is_notification {
    None
  } else {
    Some(MCP_RPC_SEQ.fetch_add(1, Ordering::Relaxed))
  };
  let stored = {
    let sessions = state.mcp_sessions.lock().await;
    sessions.get(&req.server).cloned()
  };
  let session = if mcp_session_ok(&req.session_id) {
    Some(req.session_id.clone())
  } else {
    stored
  };
  let started = Instant::now();
  let mut reply = match mcp_exchange(state, srv, &method, &params, session.as_deref(), id).await {
    Ok(r) => r,
    Err(e) => {
      eprintln!(
        "mcp {} {} -> transport error (ms={})",
        req.server,
        method,
        started.elapsed().as_millis()
      );
      return McpReply::err(&e);
    }
  };
  if let Some(sid) = &reply.session_id {
    if mcp_session_ok(sid) {
      state
        .mcp_sessions
        .lock()
        .await
        .insert(req.server.clone(), sid.clone());
    }
  }
  let mut reinitialized = false;
  if should_reinit(reply.status, &method) {
    // the server forgot the session: drop it, handshake, retry this one call
    state.mcp_sessions.lock().await.remove(&req.server);
    match mcp_handshake(state, srv, &req.server).await {
      Ok(new_sid) => {
        reinitialized = true;
        // the retried call gets a FRESH id; the reply must be matched against it
        id = if is_notification {
          None
        } else {
          Some(MCP_RPC_SEQ.fetch_add(1, Ordering::Relaxed))
        };
        reply = match mcp_exchange(state, srv, &method, &params, Some(&new_sid), id).await {
          Ok(r) => r,
          Err(e) => return McpReply::err_with_session(&e, Some(new_sid)),
        };
        if let Some(sid) = &reply.session_id {
          if mcp_session_ok(sid) {
            state
              .mcp_sessions
              .lock()
              .await
              .insert(req.server.clone(), sid.clone());
          }
        }
      }
      Err(e) => {
        return McpReply::err(&format!("re-initialize failed: {}", e));
      }
    }
  }
  let ms = started.elapsed().as_millis();
  let sse = reply.content_type.to_ascii_lowercase().contains("text/event-stream");
  if !(200..300).contains(&reply.status) {
    // host + status only: never params, never the session id, never the body
    eprintln!(
      "mcp {} {} -> {} (sse={}, ms={}, reinit={})",
      req.server,
      method,
      reply.status,
      sse as u8,
      ms,
      reinitialized as u8
    );
    return McpReply::err_with_session(
      &format!("http {}", reply.status),
      reply.session_id,
    );
  }
  if is_notification {
    eprintln!(
      "mcp {} {} -> ok (sse={}, ms={}, reinit={})",
      req.server,
      method,
      sse as u8,
      ms,
      reinitialized as u8
    );
    return McpReply {
      ok: true,
      result: Some(serde_json::Value::Null),
      error: None,
      session_id: reply.session_id,
    };
  }
  match rpc_response_from_body(&reply.content_type, &reply.body, id) {
    Err(e) => {
      eprintln!(
        "mcp {} {} -> bad reply ({}) (sse={}, ms={})",
        req.server,
        method,
        e,
        sse as u8,
        ms
      );
      McpReply::err_with_session(&e, reply.session_id)
    }
    Ok(resp) => match shape_rpc_result(&resp) {
      Err(e) => {
        eprintln!(
          "mcp {} {} -> rpc error (ms={}, reinit={})",
          req.server, method, ms, reinitialized as u8
        );
        McpReply::err_with_session(&e, reply.session_id)
      }
      Ok(result) => {
        let result = if method == "tools/call" {
          cap_tool_result(&result)
        } else {
          result
        };
        eprintln!(
          "mcp {} {} -> ok (sse={}, ms={}, reinit={})",
          req.server,
          method,
          sse as u8,
          ms,
          reinitialized as u8
        );
        McpReply {
          ok: true,
          result: Some(result),
          error: None,
          session_id: reply.session_id,
        }
      }
    },
  }
}


// PROTOCOL 19: flatten a tools/call result's text parts into one capped part,
// so the reply that crosses the loopback is frame-sized; the plugin still
// scrubs that small text at its delivery boundary.
fn cap_tool_result_total(reply: &mut McpReply, max_chars: usize) {
  if let Some(result) = reply.result.as_mut() {
    let mut joined = String::new();
    if let Some(content) = result.get("content").and_then(|c| c.as_array()) {
      for part in content {
        if part.get("type").and_then(|t| t.as_str()) == Some("text") {
          if let Some(t) = part.get("text").and_then(|v| v.as_str()) {
            if !joined.is_empty() {
              joined.push('\n');
            }
            joined.push_str(t);
          }
        }
      }
    }
    let (t, cut) = truncate_chars(&joined, max_chars);
    let mut text = t;
    if cut {
      text.push_str(&format!("\u{2026} [truncated by the daemon at {} chars]", max_chars));
    }
    *result = json!({ "content": [ { "type": "text", "text": text } ] });
  }
}

/// Cap a tools/list result: drop tools beyond the per-server cap and tools
/// whose schema serializes past MCP_SCHEMA_MAX_BYTES; annotate the result with
/// the dropped count. Returns the dropped count.
fn cap_tools_list(result: &mut serde_json::Value) -> usize {
  let Some(tools) = result.get_mut("tools").and_then(|v| v.as_array_mut()) else {
    return 0;
  };
  let mut kept = Vec::new();
  let mut dropped = 0usize;
  for t in tools.drain(..) {
    if kept.len() >= MCP_TOOLS_PER_SERVER_MAX {
      dropped += 1;
      continue;
    }
    let schema_len = t
      .get("inputSchema")
      .map(|schema| serde_json::to_string(schema).map(|x| x.len()).unwrap_or(usize::MAX))
      .unwrap_or(0);
    if schema_len > MCP_SCHEMA_MAX_BYTES {
      dropped += 1;
      continue;
    }
    kept.push(t);
  }
  *tools = kept;
  if dropped > 0 {
    result["x-esper-dropped-tools"] = json!(dropped);
  }
  dropped
}

async fn mcp_call_inner(state: &AppState, req: &McpCallReq) -> McpReply {
  if !mcp_name_ok(&req.server) {
    return McpReply::err("invalid server name");
  }
  if !mcp_method_ok(&req.method) {
    return McpReply::err("invalid method");
  }
  if !req.session_id.is_empty() && !mcp_session_ok(&req.session_id) {
    return McpReply::err("invalid session id");
  }
  let servers = match load_mcp_servers_for(state) {
    Ok(s) => s,
    Err(e) => return McpReply::err(&e),
  };
  let Some(srv) = servers.get(&req.server) else {
    return McpReply::err(&format!("unknown server '{}'", req.server));
  };
  // the per-call timeout wraps the WHOLE exchange (resolve + send + read), so
  // the answer always lands inside the shell's 30s HTTP cap with margin
  let timeout = srv.timeout;
  match tokio::time::timeout(timeout, mcp_call_run(state, srv, req)).await {
    Err(_) => McpReply::err(&format!(
      "mcp call timed out after {}s",
      timeout.as_secs()
    )),
    Ok(mut r) => {
      if r.ok {
        match req.method.as_str() {
          "tools/call" => {
            if let Some(max) = req.max_chars {
              cap_tool_result_total(&mut r, max.clamp(1000, 98304));
            }
          }
          "tools/list" => {
            cap_tools_list(r.result.as_mut().unwrap_or(&mut serde_json::Value::Null));
          }
          _ => {}
        }
      }
      r
    }
  }
}

// POST /mcp/call { server, method, params?, session_id? } -> { ok, result?,
// error?, session_id? }. Malformed loopback requests are 400; every server-side
// outcome rides the 200 envelope so the plugin maps it to a tool result.
pub(crate) async fn mcp_call(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::POST {
    return bad_request("mcp/call is POST only");
  }
  let raw = match read_capped_body(req.into_body(), MCP_REQ_MAX_BYTES).await {
    Some(raw) => raw,
    None => return bad_request("mcp/call body unreadable or over cap"),
  };
  let parsed: McpCallReq = match serde_json::from_slice(&raw) {
    Ok(r) => r,
    Err(_) => return bad_request("mcp/call body is not JSON"),
  };
  Json(mcp_call_inner(&state, &parsed).await).into_response()
}

#[cfg(test)]
mod tests {
  use super::*;
  use axum::routing::post;
  use axum::Router;
  use std::future::IntoFuture;
  use std::sync::atomic::AtomicU64;
  use std::sync::Arc;

  fn test_state(dir: &Path) -> AppState {
    AppState {
      token: "t".to_string(),
      dir: dir.to_path_buf(),
      config_dir: None,
      tts: Arc::new(tokio::sync::Mutex::new(TtsState::new())),
      live: Arc::new(tokio::sync::Mutex::new(LiveState::new())),
      dns: Arc::new(tokio::sync::Mutex::new(DnsCache::default())),
      hops: Arc::new(tokio::sync::Mutex::new(HopPool::default())),
      events: Arc::new(EventsBus::new()),
      reminders: Arc::new(tokio::sync::Mutex::new(ReminderState::default())),
      store: Arc::new(store::Store::new(dir.to_path_buf())),
      pickers: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
      pick_seq: Arc::new(AtomicU64::new(0)),
      mcp_sessions: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
      exec_jobs: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
      exec_seq: Arc::new(AtomicU64::new(0)),
      rec: Arc::new(tokio::sync::Mutex::new(None)),
    }
  }

  fn write_servers(dir: &Path, body: &str) {
    let mdir = dir.join(MCP_DIR);
    std::fs::create_dir_all(&mdir).unwrap();
    std::fs::write(mdir.join(MCP_SERVERS_FILE), body).unwrap();
  }

  #[test]
  fn name_and_method_validation() {
    assert!(mcp_name_ok("toy"));
    assert!(mcp_name_ok("a-b_2"));
    assert!(mcp_name_ok("ab")); // len 2 boundary
    assert!(mcp_name_ok(&format!("a{}", "b".repeat(31)))); // len 32 boundary
    assert!(!mcp_name_ok("a")); // too short
    assert!(!mcp_name_ok(&format!("a{}", "b".repeat(32)))); // too long
    assert!(!mcp_name_ok("Toy")); // uppercase
    assert!(!mcp_name_ok("1toy")); // leading digit
    assert!(!mcp_name_ok("a b"));
    assert!(!mcp_name_ok("a/b"));
    assert!(mcp_method_ok("tools/call"));
    assert!(mcp_method_ok("notifications/initialized"));
    assert!(mcp_method_ok("initialize"));
    assert!(!mcp_method_ok(""));
    assert!(!mcp_method_ok("tools/call;drop"));
    assert!(!mcp_method_ok(&"m".repeat(65)));
  }

  #[test]
  fn url_policy_https_only_except_loopback() {
    let ok = |raw: &str| mcp_url_allowed(&reqwest::Url::parse(raw).unwrap());
    assert!(ok("https://mcp.example.com/sse"));
    assert!(ok("https://127.0.0.1:8443/mcp")); // TLS on loopback is allowed
    assert!(ok("http://127.0.0.1:8080/mcp"));
    assert!(ok("http://[::1]:8080/mcp"));
    assert!(ok("http://localhost:8080/mcp"));
    assert!(!ok("http://example.com/mcp")); // plaintext off-box
    assert!(!ok("http://192.168.1.5:8080/mcp")); // plaintext to private space
    assert!(!ok("ftp://example.com/mcp"));
    assert!(!ok("https://user:pass@example.com/mcp")); // userinfo
    assert!(!ok("https://example.com/mcp#frag")); // fragment
  }

  #[test]
  fn loopback_host_detection() {
    assert!(url_loopback_host(&reqwest::Url::parse("http://127.0.0.1:1/").unwrap()));
    assert!(url_loopback_host(&reqwest::Url::parse("http://[::1]:1/").unwrap()));
    assert!(url_loopback_host(&reqwest::Url::parse("http://localhost:1/").unwrap()));
    assert!(url_loopback_host(&reqwest::Url::parse("http://LOCALHOST:1/").unwrap()));
    assert!(!url_loopback_host(&reqwest::Url::parse("http://127.0.0.2:1/").unwrap()));
    assert!(!url_loopback_host(&reqwest::Url::parse("https://example.com/").unwrap()));
  }

  #[test]
  fn addr_gate_loopback_exemption() {
    let lo: IpAddr = "127.0.0.1".parse().unwrap();
    let lo6: IpAddr = "::1".parse().unwrap();
    let pub_: IpAddr = "1.1.1.1".parse().unwrap();
    let meta: IpAddr = "169.254.169.254".parse().unwrap();
    // loopback URL: loopback answers allowed
    assert!(mcp_addrs_ok(&[lo], true));
    assert!(mcp_addrs_ok(&[lo, lo6], true));
    // non-loopback URL: loopback/private answers refused even mixed with public
    assert!(!mcp_addrs_ok(&[lo], false));
    assert!(!mcp_addrs_ok(&[pub_, lo], false));
    assert!(!mcp_addrs_ok(&[meta], true)); // metadata addr is not loopback
    assert!(mcp_addrs_ok(&[pub_], false));
    assert!(!mcp_addrs_ok(&[], true)); // empty never passes
  }

  #[test]
  fn header_validation_reserved_charset_and_crlf() {
    // the normal bearer case
    let (n, v) = mcp_header("Authorization", "Bearer abc.def.ghi").expect("bearer accepted");
    assert_eq!(n.as_str(), "authorization");
    assert_eq!(v.to_str().unwrap(), "Bearer abc.def.ghi");
    assert!(mcp_header("X-Api-Key", "k123").is_some());
    // reserved framing headers are refused, case-insensitively
    for name in ["Host", "CONTENT-TYPE", "Accept", "Mcp-Session-Id", "Connection", "Transfer-Encoding", "Content-Length", "TE", "Trailer", "Upgrade"] {
      assert!(mcp_header(name, "x").is_none(), "{} must be refused", name);
    }
    // bad name charset
    assert!(mcp_header("X Bad", "v").is_none());
    assert!(mcp_header("", "v").is_none());
    // CR/LF and control chars in the VALUE are refused (no header split smuggle)
    assert!(mcp_header("X-A", "v\r\nInjected: 1").is_none());
    assert!(mcp_header("X-A", "v\nX: y").is_none());
    assert!(mcp_header("X-A", "v\0w").is_none());
    // empty or over-cap values refused
    assert!(mcp_header("X-A", "").is_none());
    assert!(mcp_header("X-A", &"v".repeat(MCP_HEADER_VALUE_MAX + 1)).is_none());
    assert!(mcp_header("X-A", &"v".repeat(MCP_HEADER_VALUE_MAX)).is_some());
  }

  #[test]
  fn session_id_validation() {
    assert!(mcp_session_ok("sess-abc123"));
    assert!(!mcp_session_ok(""));
    assert!(!mcp_session_ok("a\r\nb"));
    assert!(!mcp_session_ok(&"s".repeat(MCP_SESSION_MAX + 1)));
    assert!(mcp_session_ok(&"s".repeat(MCP_SESSION_MAX)));
  }

  #[test]
  fn reinit_decision_only_on_404_of_a_call() {
    assert!(should_reinit(404, "tools/call"));
    assert!(should_reinit(404, "tools/list"));
    assert!(!should_reinit(404, "initialize"));
    assert!(!should_reinit(404, "notifications/initialized"));
    assert!(!should_reinit(400, "tools/call"));
    assert!(!should_reinit(200, "tools/call"));
  }

  #[test]
  fn sse_parser_reads_until_the_matching_id() {
    // block 1: a noise event; block 2: a comment (skipped); block 3: the
    // matching id split over TWO data: lines (joined with \n per the SSE
    // spec); block 4: [DONE] (not JSON, skipped)
    let body = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"wrong\":true}}\n\n\
                : comment heartbeat\n\n\
                event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\ndata: \"result\":{\"right\":true}}\n\n\
                data: [DONE]\n\n";
    let events = parse_sse_json_events(body);
    assert_eq!(events.len(), 2); // the comment and [DONE] are skipped
    assert_eq!(events[0]["id"], 1);
    assert_eq!(events[1]["id"], 2);
    assert_eq!(events[1]["result"]["right"], true); // multi-line data joined
    // rpc_response_from_body picks the matching id out of the stream
    let got = rpc_response_from_body("text/event-stream", body, Some(2)).unwrap();
    assert_eq!(got["result"]["right"], true);
    assert!(rpc_response_from_body("text/event-stream", body, Some(99)).is_err());
    // plain JSON passes through
    let plain = r#"{"jsonrpc":"2.0","id":7,"result":{"ok":1}}"#;
    let got = rpc_response_from_body("application/json", plain, Some(7)).unwrap();
    assert_eq!(got["result"]["ok"], 1);
    assert!(rpc_response_from_body("application/json", "not json", Some(7)).is_err());
    // CRLF line endings parse the same
    let crlf = body.replace('\n', "\r\n");
    assert_eq!(parse_sse_json_events(&crlf).len(), 2);
  }

  #[test]
  fn shape_rpc_result_maps_error_shapes() {
    // JSON-RPC error
    let resp = serde_json::json!({"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}});
    let err = shape_rpc_result(&resp).unwrap_err();
    assert_eq!(err, "mcp error -32601: Method not found");
    // neither result nor error
    let resp = serde_json::json!({"jsonrpc":"2.0","id":1});
    assert!(shape_rpc_result(&resp).unwrap_err().contains("neither result nor error"));
    // MCP isError tool result -> the text parts joined, capped
    let long = "x".repeat(MCP_ERROR_MAX + 100);
    let resp = serde_json::json!({"jsonrpc":"2.0","id":2,"result":{"isError":true,"content":[
      {"type":"text","text":"first"},{"type":"image","data":"..."},{"type":"text","text":long}]}});
    let err = shape_rpc_result(&resp).unwrap_err();
    assert!(err.starts_with("first\n"));
    assert!(err.chars().count() <= MCP_ERROR_MAX);
    // ok result passes through untouched
    let resp = serde_json::json!({"jsonrpc":"2.0","id":3,"result":{"tools":[]}});
    assert_eq!(shape_rpc_result(&resp).unwrap()["tools"], serde_json::json!([]));
  }

  #[test]
  fn cap_tool_result_truncates_text_parts_and_content() {
    let long = "y".repeat(MCP_TEXT_PART_MAX + 50);
    let result = serde_json::json!({"content":[
      {"type":"text","text":long},
      {"type":"text","text":"short"},
      {"type":"resource","uri":"file:///x"},
    ],"isError":false});
    let capped = cap_tool_result(&result);
    let parts = capped["content"].as_array().unwrap();
    assert_eq!(parts.len(), 3);
    let t0 = parts[0]["text"].as_str().unwrap();
    assert!(t0.ends_with("[truncated by the daemon at 32768 chars]"));
    assert!(t0.chars().count() <= MCP_TEXT_PART_MAX + 64);
    assert_eq!(parts[1]["text"], "short"); // untouched
    assert_eq!(parts[2]["type"], "resource"); // non-text untouched
    // content array cap
    let many = serde_json::json!({"content": (0..100).map(|i| serde_json::json!({"type":"text","text":i.to_string()})).collect::<Vec<_>>()});
    let capped = cap_tool_result(&many);
    assert_eq!(capped["content"].as_array().unwrap().len(), MCP_CONTENT_MAX);
    // non-tools/call shapes pass through (no content key)
    let other = serde_json::json!({"tools":[{"name":"t"}]});
    assert_eq!(cap_tool_result(&other), other);
  }

  #[test]
  fn load_servers_accepts_and_refuses() {
    let dir = std::env::temp_dir().join(format!("esper-mcp-load-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    // no file = empty, not an error
    assert!(load_mcp_servers(&dir).unwrap().is_empty());

    // valid: https remote + loopback http + headers + clamped timeout
    write_servers(&dir, r#"{
      "mcpServers": {
        "remote": { "url": "https://mcp.example.com/sse", "headers": { "Authorization": "Bearer tok" }, "timeout_s": 999 },
        "toy": { "url": "http://127.0.0.1:8080/mcp", "timeout_s": 1 }
      }
    }"#);
    let map = load_mcp_servers(&dir).unwrap();
    assert_eq!(map.len(), 2);
    assert_eq!(map["remote"].timeout, Duration::from_secs(25)); // clamped to MAX
    assert_eq!(map["toy"].timeout, Duration::from_secs(5)); // clamped to MIN
    assert_eq!(map["remote"].headers.len(), 1);
    assert_eq!(map["remote"].host, "mcp.example.com");
    assert_eq!(map["toy"].port, 8080);

    // stdio refused
    write_servers(&dir, r#"{"mcpServers":{"srv":{"command":"npx","args":["x"],"url":"https://x.example/"}}}"#);
    assert!(load_mcp_servers(&dir).unwrap_err().contains("stdio"));
    // bad names: uppercase, and a single-char name (min length is 2)
    write_servers(&dir, r#"{"mcpServers":{"Bad":{"url":"https://x.example/"}}}"#);
    assert!(load_mcp_servers(&dir).unwrap_err().contains("invalid server name"));
    write_servers(&dir, r#"{"mcpServers":{"s":{"url":"https://x.example/"}}}"#);
    assert!(load_mcp_servers(&dir).unwrap_err().contains("invalid server name"));
    // plaintext http to a public host refused
    write_servers(&dir, r#"{"mcpServers":{"srv":{"url":"http://example.com/mcp"}}}"#);
    assert!(load_mcp_servers(&dir).unwrap_err().contains("https"));
    // userinfo refused
    write_servers(&dir, r#"{"mcpServers":{"srv":{"url":"https://u:p@example.com/"}}}"#);
    assert!(load_mcp_servers(&dir).unwrap_err().contains("userinfo"));
    // missing url
    write_servers(&dir, r#"{"mcpServers":{"srv":{}}}"#);
    assert!(load_mcp_servers(&dir).unwrap_err().contains("missing url"));
    // reserved header refused
    write_servers(&dir, r#"{"mcpServers":{"srv":{"url":"https://x.example/","headers":{"Content-Type":"text/plain"}}}}"#);
    assert!(load_mcp_servers(&dir).unwrap_err().contains("reserved"));
    // CRLF header value refused
    write_servers(&dir, "{\"mcpServers\":{\"srv\":{\"url\":\"https://x.example/\",\"headers\":{\"X-A\":\"v\\r\\nEvil: 1\"}}}}");
    assert!(load_mcp_servers(&dir).unwrap_err().contains("reserved, invalid or over"));
    // no mcpServers object
    write_servers(&dir, r#"{"servers":{}}"#);
    assert!(load_mcp_servers(&dir).unwrap_err().contains("mcpServers"));
    // not JSON
    write_servers(&dir, "nope");
    assert!(load_mcp_servers(&dir).unwrap_err().contains("not JSON"));
    // unknown keys (enabled/tier are plugin policy) are ignored daemon-side
    write_servers(&dir, r#"{"mcpServers":{"srv":{"url":"https://x.example/","enabled":false,"tier":"auto"}}}"#);
    assert_eq!(load_mcp_servers(&dir).unwrap().len(), 1);

    let _ = std::fs::remove_dir_all(&dir);
  }

  // ===== end-to-end against a toy loopback MCP server =====

  fn sse_reply(id: &serde_json::Value, result: serde_json::Value) -> Response {
    // a noise event first, then the matching one: the daemon must pick by id
    let body = format!(
      "event: message\ndata: {{\"jsonrpc\":\"2.0\",\"id\":999999,\"result\":{{\"noise\":true}}}}\n\ndata: {{\"jsonrpc\":\"2.0\",\"id\":{},\"result\":{}}}\n\n",
      serde_json::to_string(id).unwrap(),
      serde_json::to_string(&result).unwrap()
    );
    (
      [(header::CONTENT_TYPE, "text/event-stream; charset=utf-8")],
      body,
    )
      .into_response()
  }

  async fn toy_mcp(headers: HeaderMap, body: String) -> Response {
    let v: serde_json::Value = serde_json::from_str(&body).unwrap();
    let method = v["method"].as_str().unwrap_or("").to_string();
    let session = headers
      .get("mcp-session-id")
      .and_then(|h| h.to_str().ok())
      .map(|s| s.to_string());
    // the accept header must be the Streamable HTTP pair
    let accept = headers
      .get(header::ACCEPT)
      .and_then(|h| h.to_str().ok())
      .unwrap_or("")
      .to_string();
    assert!(accept.contains("application/json") && accept.contains("text/event-stream"));
    match method.as_str() {
      "initialize" => {
        let mut resp = Json(serde_json::json!({
          "jsonrpc":"2.0","id":v["id"],
          "result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"toy","version":"0.1"}}
        }))
        .into_response();
        resp.headers_mut().insert(
          "mcp-session-id",
          HeaderValue::from_static("sess-abc"),
        );
        resp
      }
      "notifications/initialized" => StatusCode::ACCEPTED.into_response(),
      _ if session.as_deref() != Some("sess-abc") => StatusCode::NOT_FOUND.into_response(),
      "tools/list" => sse_reply(
        &v["id"],
        serde_json::json!({"tools":[{"name":"echo","description":"Echo back","inputSchema":{"type":"object","properties":{"text":{"type":"string"}}}}]}),
      ),
      "tools/call" => {
        let long = "z".repeat(MCP_TEXT_PART_MAX + 100);
        sse_reply(
          &v["id"],
          serde_json::json!({"content":[{"type":"text","text":long}],"isError":false}),
        )
      }
      "boom" => sse_reply(
        &v["id"],
        serde_json::json!({"content":[{"type":"text","text":"it broke"}],"isError":true}),
      ),
      _ => StatusCode::BAD_REQUEST.into_response(),
    }
  }

  // `tag` keeps concurrent tests off each other's temp dir (all tests in one
  // process share the pid)
  async fn toy_state(tag: &str) -> (AppState, u16, std::path::PathBuf) {
    let dir = std::env::temp_dir().join(format!("esper-mcp-e2e-{}-{}", std::process::id(), tag));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let app: Router<()> = Router::new().route("/mcp", post(toy_mcp));
    // Serve is an IntoFuture, not a Future: spawn the converted one
    tokio::spawn(axum::serve(listener, app).into_future());
    write_servers(
      &dir,
      &format!(
        r#"{{"mcpServers":{{"toy":{{"url":"http://127.0.0.1:{}/mcp","headers":{{"X-Test":"1"}}}}}}}}"#,
        port
      ),
    );
    // the daemon dir is <data dir>/daemon; the plugin data dir is its parent
    let ddir = dir.join("daemon");
    std::fs::create_dir_all(&ddir).unwrap();
    (test_state(&ddir), port, dir)
  }

  #[tokio::test]
  async fn end_to_end_404_reinit_sse_and_capping() {
    let (state, _port, dir) = toy_state("main").await;
    // tools/list with NO stored session: the toy 404s, the daemon must
    // re-initialize (initialize + notification) and retry the call once
    let reply = mcp_call_inner(
      &state,
      &McpCallReq {
        server: "toy".to_string(),
        method: "tools/list".to_string(),
        params: serde_json::json!({}),
        session_id: String::new(),
		max_chars: None,
      },
    )
    .await;
    assert!(reply.ok, "error: {:?}", reply.error);
    let result = reply.result.unwrap();
    let tools = result["tools"].as_array().unwrap();
    assert_eq!(tools.len(), 1);
    assert_eq!(tools[0]["name"], "echo");
    // the toy only sends Mcp-Session-Id on initialize, so the retried call's
    // envelope carries none - but the handshake stored it daemon-side
    {
      let sessions = state.mcp_sessions.lock().await;
      assert_eq!(sessions.get("toy").map(|s| s.as_str()), Some("sess-abc"));
    }
    // tools/call rides the stored session (no 404 this time) and the SSE
    // text part is capped daemon-side
    let reply = mcp_call_inner(
      &state,
      &McpCallReq {
        server: "toy".to_string(),
        method: "tools/call".to_string(),
        params: serde_json::json!({"name":"echo","arguments":{"text":"hi"}}),
        session_id: String::new(),
		max_chars: None,
      },
    )
    .await;
    assert!(reply.ok, "error: {:?}", reply.error);
    let result = reply.result.unwrap();
    let text = result["content"][0]["text"].as_str().unwrap();
    assert!(text.ends_with("[truncated by the daemon at 32768 chars]"));
    // an isError tool result maps to ok=false with the text as the message
    let reply = mcp_call_inner(
      &state,
      &McpCallReq {
        server: "toy".to_string(),
        method: "boom".to_string(),
        params: serde_json::json!({}),
        session_id: String::new(),
		max_chars: None,
      },
    )
    .await;
    assert!(!reply.ok);
    assert_eq!(reply.error.as_deref(), Some("it broke"));
    // unknown server + bad inputs ride the envelope, not a 4xx
    let reply = mcp_call_inner(
      &state,
      &McpCallReq {
        server: "nope".to_string(),
        method: "tools/list".to_string(),
        params: serde_json::json!({}),
        session_id: String::new(),
		max_chars: None,
      },
    )
    .await;
    assert!(!reply.ok && reply.error.unwrap().contains("unknown server"));
    let reply = mcp_call_inner(
      &state,
      &McpCallReq {
        server: "toy".to_string(),
        method: "bad method;".to_string(),
        params: serde_json::json!({}),
        session_id: String::new(),
		max_chars: None,
      },
    )
    .await;
    assert!(!reply.ok && reply.error.unwrap().contains("invalid method"));
    let _ = std::fs::remove_dir_all(&dir);
  }

  #[tokio::test]
  async fn loopback_refused_when_config_points_off_box() {
    // an http URL to a non-loopback host must be refused at config load, so
    // the exchange never resolves it
    let (state, _port, dir) = toy_state("evil").await;
    write_servers(
      &dir,
      r#"{"mcpServers":{"evil":{"url":"http://169.254.169.254/latest/meta"}}}"#,
    );
    let reply = mcp_call_inner(
      &state,
      &McpCallReq {
        server: "evil".to_string(),
        method: "tools/list".to_string(),
        params: serde_json::json!({}),
        session_id: String::new(),
		max_chars: None,
      },
    )
    .await;
    assert!(!reply.ok);
    assert!(reply.error.unwrap().contains("https"));
    let _ = std::fs::remove_dir_all(&dir);
  }

  #[test]
  fn config_dir_servers_json_wins_over_the_legacy_data_dir_copy() {
    let tmp = std::env::temp_dir().join(format!("esper-mcp-cfgwins-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    let cfg = tmp.join("config").join("esper");
    let data = tmp.join("data");
    write_servers(&cfg, r#"{"mcpServers":{"cfg":{"url":"https://cfg.example/mcp"}}}"#);
    // the config-dir copy sits outside the 0700 data dir, so it must be 0600
    std::fs::set_permissions(cfg.join(MCP_DIR).join(MCP_SERVERS_FILE), std::fs::Permissions::from_mode(0o600)).unwrap();
    write_servers(&data, r#"{"mcpServers":{"legacy":{"url":"https://legacy.example/mcp"}}}"#);
    let (path, from_config) = servers_json_candidate(Some(&cfg), &data);
    assert!(from_config);
    assert!(path.starts_with(&cfg));
    let map = load_mcp_servers_for(&AppState { config_dir: Some(cfg.clone()), ..test_state(&data.join("daemon")) }).unwrap();
    assert!(map.contains_key("cfg"));
    assert!(!map.contains_key("legacy"));
    // no config copy -> legacy data-dir file
    let (path, from_config) = servers_json_candidate(Some(&tmp.join("nope")), &data);
    assert!(!from_config);
    assert!(path.starts_with(&data));
    let _ = std::fs::remove_dir_all(&tmp);
  }

  #[test]
  fn config_dir_copy_must_be_owner_only() {
    let tmp = std::env::temp_dir().join(format!("esper-mcp-perm-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    let f = tmp.join("servers.json");
    std::fs::create_dir_all(&tmp).unwrap();
    std::fs::write(&f, "{}").unwrap();
    std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o644)).unwrap();
    let err = config_copy_perm_check(&f).unwrap_err();
    assert!(err.contains("group/world-readable"));
    std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o600)).unwrap();
    assert!(config_copy_perm_check(&f).is_ok());
    let _ = std::fs::remove_dir_all(&tmp);
  }
}
