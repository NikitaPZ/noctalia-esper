//! PROTOCOL 13: the plugin's filesystem/utility one-liners, daemon-side.
//! Replaces every remaining spawned python3 in the plugin (CAP_PY,
//! DEEP_EXTRACT_PY, HIST_SEARCH_SCRIPT, PASTE_*_SH + PASTE_*_SCRIPT,
//! PICKER_SCRIPT, COMPOSE_SCRIPT, PRUNE_SCRIPT, WORKSPACE_SCAN_PY) with Rust
//! behind loopback routes. File arguments that live in the plugin data dir
//! arrive as BARE NAMES (validated, opened under the data dir root only);
//! workspace/attachment roots arrive as absolute paths chosen by the user in
//! settings. Semantics mirror the python scripts they replace.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use base64::Engine;
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::io::AsyncReadExt;

use crate::{daemon_root, truncate_chars, AppState};

// ---------- shared validation ----------

// a bare name in the data dir root: no separator, no traversal, no dot-leading
pub fn bare_ok(s: &str) -> bool {
  !s.is_empty() && s.len() <= 128 && !s.starts_with('.') && !s.contains("..") && !s.contains('/')
}

fn bad(msg: &str) -> Response {
  (StatusCode::BAD_REQUEST, json!({"error": msg}).to_string()).into_response()
}

fn err(msg: String) -> Response {
  (StatusCode::INTERNAL_SERVER_ERROR, json!({"error": msg}).to_string()).into_response()
}

fn ok_json(v: Value) -> Response {
  (StatusCode::OK, v.to_string()).into_response()
}

fn data_dir(state: &AppState) -> PathBuf {
  daemon_root(&state.dir)
}

// percent-decode a file:// URI path component (urllib.parse.unquote parity)
fn pct_decode(s: &str) -> String {
  let bytes = s.as_bytes();
  let mut out = Vec::with_capacity(bytes.len());
  let mut i = 0;
  while i < bytes.len() {
    if bytes[i] == b'%' && i + 2 < bytes.len() {
      if let Ok(b) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
        out.push(b);
        i += 3;
        continue;
      }
    }
    out.push(bytes[i]);
    i += 1;
  }
  String::from_utf8_lossy(&out).into_owned()
}

// char-boundary truncate helper for snippet shaping (python slicing is chars)
fn slice_chars(s: &str, start: usize, end: usize) -> String {
  s.chars().skip(start).take(end.saturating_sub(start)).collect()
}

// ---------- POST /fs/cap {src, dst, max_chars} ----------
// CAP_PY: cap a data-dir file to max_chars CHARS into another data-dir file.

#[derive(Deserialize)]
struct CapReq {
  src: String,
  dst: String,
  #[serde(default)]
  max_chars: usize,
}

pub async fn cap(state: &AppState, raw: &[u8]) -> Response {
  let req: CapReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !bare_ok(&req.src) || !bare_ok(&req.dst) || req.max_chars == 0 || req.max_chars > 16 * 1024 * 1024 {
    return bad("bad src/dst/max_chars");
  }
  let dir = data_dir(state);
  let raw_bytes = match tokio::fs::read(dir.join(&req.src)).await {
    Ok(b) => b,
    Err(_) => return err("src unreadable".to_string()),
  };
  let text = String::from_utf8_lossy(&raw_bytes);
  let (capped, _) = truncate_chars(&text, req.max_chars);
  let chars = capped.chars().count();
  if let Err(e) = tokio::fs::write(dir.join(&req.dst), &capped).await {
    return err(format!("dst write: {}", e));
  }
  ok_json(json!({"ok": true, "chars": chars}))
}

// ---------- POST /fs/extract-deep {src, dst, provider, max_chars} ----------
// DEEP_EXTRACT_PY: pull the first result's text out of a deep-fetch provider
// response (tavily: raw_content, exa: text) into a data-dir file.

#[derive(Deserialize)]
struct DeepReq {
  src: String,
  dst: String,
  #[serde(default)]
  provider: String,
  #[serde(default)]
  max_chars: usize,
}

pub async fn extract_deep(state: &AppState, raw: &[u8]) -> Response {
  let req: DeepReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !bare_ok(&req.src) || !bare_ok(&req.dst) || req.max_chars == 0 {
    return bad("bad src/dst/max_chars");
  }
  let dir = data_dir(state);
  let body = match tokio::fs::read_to_string(dir.join(&req.src)).await {
    Ok(b) => b,
    Err(_) => return ok_json(json!({"ok": false, "reason": "unreadable"})),
  };
  let parsed: Value = match serde_json::from_str(&body) {
    Ok(v) => v,
    Err(_) => return ok_json(json!({"ok": false, "reason": "notjson"})),
  };
  let results = parsed.get("results").and_then(|r| r.as_array());
  let text = results
    .and_then(|rs| rs.first())
    .and_then(|r0| r0.as_object())
    .and_then(|o| {
      let key = if req.provider == "tavily" { "raw_content" } else { "text" };
      o.get(key).and_then(|v| v.as_str())
    });
  let text = match text {
    Some(t) => t,
    None => return ok_json(json!({"ok": false, "reason": "noresult"})),
  };
  let (capped, _) = truncate_chars(text, req.max_chars);
  if let Err(e) = tokio::fs::write(dir.join(&req.dst), &capped).await {
    return err(format!("dst write: {}", e));
  }
  ok_json(json!({"ok": true, "chars": capped.chars().count()}))
}

// ---------- POST /fs/search-history {q} ----------
// HIST_SEARCH_SCRIPT: rank conversations by title/message match over
// <dataDir>/conversations/*.json (index.json skipped, newest mtime first,
// cap 50; legacy conversations.json fallback). NDJSON {id, rank, snippet}.

#[derive(Deserialize)]
struct HistReq {
  #[serde(default)]
  q: String,
  // optional bare name in the data dir: the NDJSON is written there and the
  // reply names the file (keeps big payloads off the plugin state channel)
  #[serde(default)]
  out: String,
}

pub async fn search_history(state: &AppState, raw: &[u8]) -> Response {
  let req: HistReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  let q = req.q.to_lowercase();
  let dir = data_dir(state);
  let conv_dir = dir.join("conversations");
  let mut files: Vec<PathBuf> = Vec::new();
  if let Ok(rd) = std::fs::read_dir(&conv_dir) {
    for e in rd.flatten() {
      let p = e.path();
      if p.extension().and_then(|x| x.to_str()) == Some("json")
        && p.file_name().and_then(|x| x.to_str()) != Some("index.json")
      {
        files.push(p);
      }
    }
  }
  files.sort_by_key(|p| std::fs::metadata(p).and_then(|m| m.modified()).ok());
  files.reverse(); // newest first
  let mut items: Vec<Value> = Vec::new();
  if !files.is_empty() {
    for p in files.iter().take(50) {
      if let Ok(raw) = std::fs::read_to_string(p) {
        if let Ok(v) = serde_json::from_str::<Value>(&raw) {
          if v.is_object() {
            items.push(v);
          }
        }
      }
    }
  } else {
    // legacy monolithic conversations.json
    if let Ok(raw) = std::fs::read_to_string(dir.join("conversations.json")) {
      if let Ok(v) = serde_json::from_str::<Value>(&raw) {
        if let Some(arr) = v.get("items").and_then(|i| i.as_array()) {
          items = arr.clone();
        }
      }
    }
  }
  let mut out = String::new();
  for c in items.iter().take(50) {
    let cid = match c.get("id").and_then(|v| v.as_str()) {
      Some(s) => s,
      None => continue,
    };
    let title = c.get("title").and_then(|v| v.as_str()).unwrap_or("");
    if title.to_lowercase().contains(&q) {
      let snippet = truncate_chars(title, 120).0;
      out.push_str(&json!({"id": cid, "rank": 0, "snippet": snippet}).to_string());
      out.push('\n');
      continue;
    }
    if let Some(msgs) = c.get("messages").and_then(|m| m.as_array()) {
      for m in msgs.iter().take(200) {
        let content = match m.get("content").and_then(|v| v.as_str()) {
          Some(s) => s,
          None => continue,
        };
        let lower = content.to_lowercase();
        if let Some(byte_i) = lower.find(&q) {
          let char_i = lower[..byte_i].chars().count();
          let total = lower.chars().count();
          let start = char_i.saturating_sub(40);
          let end = (char_i + 80).min(total);
          let sn = slice_chars(&lower, start, end).replace('\n', " ");
          let snippet = truncate_chars(&sn, 120).0;
          out.push_str(&json!({"id": cid, "rank": 1, "snippet": snippet}).to_string());
          out.push('\n');
          break;
        }
      }
    }
  }
  if !req.out.is_empty() {
    if !bare_ok(&req.out) {
      return bad("bad out name");
    }
    let path = data_dir(state).join(&req.out);
    if let Err(e) = tokio::fs::write(&path, &out).await {
      return err(format!("out write: {}", e));
    }
    return ok_json(json!({"ok": true, "file": req.out, "bytes": out.len()}));
  }
  let mut resp = (StatusCode::OK, out).into_response();
  resp.headers_mut().insert(
    axum::http::header::CONTENT_TYPE,
    axum::http::HeaderValue::from_static("application/x-ndjson"),
  );
  resp
}

// ---------- POST /fs/scan-symlinks {root} ----------
// WORKSPACE_SCAN_PY: walk the workspace WITHOUT following links (the link
// itself is still listed); any symlink whose resolved target leaves the
// workspace is DANGER. Entry cap 1000 dirs reports DANGER on purpose.

#[derive(Deserialize)]
struct ScanReq {
  root: String,
}

fn walk_no_follow(root: &Path, ws: &Path, visited: &mut usize) -> Option<PathBuf> {
  let rd = std::fs::read_dir(root).ok()?;
  for e in rd.flatten() {
    *visited += 1;
    if *visited > 1000 {
      return Some(PathBuf::from("(scan limit reached)"));
    }
    let p = e.path();
    let md = std::fs::symlink_metadata(&p).ok()?;
    if md.file_type().is_symlink() {
      let t = std::fs::canonicalize(&p).unwrap_or_else(|_| p.clone());
      let ts = t.to_string_lossy();
      let wss = ws.to_string_lossy();
      if ts != wss && !ts.starts_with(&format!("{}/", wss)) {
        return Some(p);
      }
      continue; // contained link: do not descend
    }
    if md.is_dir() {
      if let Some(hit) = walk_no_follow(&p, ws, visited) {
        return Some(hit);
      }
    }
  }
  None
}

pub async fn scan_symlinks(_state: &AppState, raw: &[u8]) -> Response {
  let req: ScanReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  let root = PathBuf::from(&req.root);
  if !root.is_absolute() {
    return bad("root must be absolute");
  }
  let ws = std::fs::canonicalize(&root).unwrap_or_else(|_| root.clone());
  if !ws.is_dir() {
    return ok_json(json!({"status": "OK"}));
  }
  let mut visited = 0;
  match walk_no_follow(&ws, &ws, &mut visited) {
    Some(p) => ok_json(json!({"status": "DANGER", "path": p.to_string_lossy()})),
    None => ok_json(json!({"status": "OK"})),
  }
}

// ---------- POST /fs/prune {root, max_bytes, stale_seconds} ----------
// PRUNE_SCRIPT: attachments/ pruned to max_bytes oldest-first; staging files
// (root/staging) older than stale_seconds swept first.

#[derive(Deserialize)]
struct PruneReq {
  root: String,
  #[serde(default)]
  max_bytes: u64,
  #[serde(default)]
  stale_seconds: u64,
}

fn collect_files(root: &Path, out: &mut Vec<(std::time::SystemTime, PathBuf, u64)>) {
  let rd = match std::fs::read_dir(root) {
    Ok(r) => r,
    Err(_) => return,
  };
  for e in rd.flatten() {
    let p = e.path();
    let md = match std::fs::symlink_metadata(&p) {
      Ok(m) => m,
      Err(_) => continue,
    };
    if md.is_dir() && !md.file_type().is_symlink() {
      collect_files(&p, out);
    } else {
      let size = md.len();
      let mt = md.modified().unwrap_or(std::time::SystemTime::UNIX_EPOCH);
      out.push((mt, p, size));
    }
  }
}

pub async fn prune(_state: &AppState, raw: &[u8]) -> Response {
  let req: PruneReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  let root = PathBuf::from(&req.root);
  if !root.is_absolute() || req.max_bytes == 0 {
    return bad("bad root/max_bytes");
  }
  let staging = root.join("staging");
  let mut files: Vec<(std::time::SystemTime, PathBuf, u64)> = Vec::new();
  collect_files(&root, &mut files);
  let mut total: u64 = files.iter().map(|f| f.2).sum();
  let now = std::time::SystemTime::now();
  let staging_prefix = staging.to_string_lossy().into_owned();
  // sweep stale staging files first
  let mut i = 0;
  while i < files.len() {
    let (mt, p, sz) = &files[i];
    if p.to_string_lossy().starts_with(&staging_prefix)
      && now.duration_since(*mt).map(|d| d.as_secs()).unwrap_or(0) > req.stale_seconds
    {
      if std::fs::remove_file(p).is_ok() {
        total = total.saturating_sub(*sz);
        files.remove(i);
        continue;
      }
    }
    i += 1;
  }
  // oldest first until under the cap
  files.sort_by_key(|f| f.0);
  let mut deleted = 0u64;
  let mut freed = 0u64;
  while total > req.max_bytes && !files.is_empty() {
    let (mt, p, sz) = files.remove(0);
    let _ = mt;
    if std::fs::remove_file(&p).is_ok() {
      total = total.saturating_sub(sz);
      deleted += 1;
      freed += sz;
    }
  }
  ok_json(json!({"ok": true, "total": total, "deleted": deleted, "freed": freed}))
}

// ---------- POST /chat/compose {template, out_stream, out_nostream, root, budget} ----------
// COMPOSE_SCRIPT: splice base64 data: URLs for attachment images into the
// request template (files under root only, literal prefix + canonicalized
// containment), apply the newest-first history image budget, and write both
// body variants as data-dir files.

#[derive(Deserialize)]
struct ComposeReq {
  template: String,
  out_stream: String,
  out_nostream: String,
  root: String,
  #[serde(default)]
  budget: u64,
}

pub async fn compose(state: &AppState, raw: &[u8]) -> Response {
  let req: ComposeReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !bare_ok(&req.template) || !bare_ok(&req.out_stream) || !bare_ok(&req.out_nostream) {
    return bad("bad file names");
  }
  let root = PathBuf::from(&req.root);
  if !root.is_absolute() {
    return bad("root must be absolute");
  }
  let root_real = std::fs::canonicalize(&root).unwrap_or_else(|_| root.clone());
  let root_prefix = format!("{}/", req.root);
  let root_real_prefix = format!("{}/", root_real.to_string_lossy());
  let dir = data_dir(state);
  let tpl = match tokio::fs::read_to_string(dir.join(&req.template)).await {
    Ok(t) => t,
    Err(e) => return err(format!("template read: {}", e)),
  };
  let mut body: Value = match serde_json::from_str(&tpl) {
    Ok(v) => v,
    Err(e) => return err(format!("template JSON: {}", e)),
  };
  let empty = Vec::new();
  let msgs = match body.get("messages").and_then(|m| m.as_array()) {
    Some(m) => m.clone(),
    None => empty,
  };

  // phase 1: newest-first image budget; keep[i] = Some(bool)
  let mut keep: Vec<Option<bool>> = vec![None; msgs.len()];
  let mut kept_bytes: u64 = 0;
  let mut newest = false;
  let mut over = false;
  for (i, msg) in msgs.iter().enumerate().rev() {
    let content = match msg.get("content").and_then(|c| c.as_array()) {
      Some(c) => c,
      None => continue,
    };
    let mut size: u64 = 0;
    let mut has_img = false;
    for p in content {
      if p.get("type").and_then(|t| t.as_str()) == Some("image_url")
        && p.get("image_url").and_then(|u| u.as_str()).is_some()
      {
        has_img = true;
        if let Some(u) = p.get("image_url").and_then(|u| u.as_str()) {
          size += std::fs::metadata(u).map(|m| m.len()).unwrap_or(0);
        }
      }
    }
    if !has_img {
      continue;
    }
    if !newest {
      newest = true;
      keep[i] = Some(true);
      kept_bytes += size;
    } else if over {
      keep[i] = Some(false);
    } else if kept_bytes + size <= req.budget {
      keep[i] = Some(true);
      kept_bytes += size;
    } else {
      keep[i] = Some(false);
      over = true;
    }
  }
  // dropped image paths
  let mut dropped: Vec<String> = Vec::new();
  for (i, msg) in msgs.iter().enumerate() {
    if keep.get(i).copied().flatten() == Some(false) {
      if let Some(content) = msg.get("content").and_then(|c| c.as_array()) {
        for p in content {
          if p.get("type").and_then(|t| t.as_str()) == Some("image_url") {
            if let Some(u) = p.get("image_url").and_then(|u| u.as_str()) {
              dropped.push(u.to_string());
            }
          }
        }
      }
    }
  }

  // phase 2: splice
  let mut missing: Vec<String> = Vec::new();
  let mut budget_dropped: Vec<String> = Vec::new();
  let mut new_msgs: Vec<Value> = Vec::with_capacity(msgs.len());
  for (i, msg) in msgs.iter().enumerate() {
    let content = match msg.get("content").and_then(|c| c.as_array()) {
      Some(c) => c,
      None => {
        new_msgs.push(msg.clone());
        continue;
      }
    };
    let _ = i;
    let mut parts: Vec<Value> = Vec::with_capacity(content.len());
    for part in content {
      if part.get("type").and_then(|t| t.as_str()) == Some("image_url") {
        let p = part.get("image_url").and_then(|u| u.as_str());
        let mime = part.get("_mime").and_then(|m| m.as_str());
        let ok = match (p, mime) {
          (Some(p), Some(mime)) => {
            p.starts_with(&root_prefix)
              && std::fs::metadata(p).map(|m| m.is_file()).unwrap_or(false)
              && std::fs::canonicalize(p)
                .map(|c| c.to_string_lossy().starts_with(&root_real_prefix))
                .unwrap_or(false)
              && !mime.is_empty()
          }
          _ => false,
        };
        if let Some(p) = p {
          if ok && dropped.iter().any(|d| d == p) {
            budget_dropped.push(p.to_string());
          } else if ok {
            let raw = match std::fs::read(p) {
              Ok(b) => b,
              Err(_) => {
                missing.push(p.to_string());
                continue;
              }
            };
            let b64 = base64::engine::general_purpose::STANDARD.encode(&raw);
            let mime = part.get("_mime").and_then(|m| m.as_str()).unwrap_or("");
            parts.push(json!({"type": "image_url", "image_url": format!("data:{};base64,{}", mime, b64)}));
          } else {
            missing.push(p.to_string());
          }
        }
        // non-string image_url: dropped, exactly like the python (not missing)
      } else {
        parts.push(part.clone());
      }
    }
    let has_img = parts
      .iter()
      .any(|p| p.get("type").and_then(|t| t.as_str()) == Some("image_url"));
    let mut m2 = msg.clone();
    if has_img {
      m2["content"] = Value::Array(parts);
    } else {
      let mut text = String::new();
      for p in &parts {
        if p.get("type").and_then(|t| t.as_str()) == Some("text") {
          if let Some(t) = p.get("text").and_then(|t| t.as_str()) {
            text = t.to_string();
            break;
          }
        }
      }
      m2["content"] = Value::String(text);
    }
    new_msgs.push(m2);
  }
  body["messages"] = Value::Array(new_msgs);

  let mut bs = body.clone();
  bs["stream"] = Value::Bool(true);
  let mut bn = body;
  bn["stream"] = Value::Bool(false);
  if let Err(e) = tokio::fs::write(dir.join(&req.out_stream), bs.to_string()).await {
    return err(format!("out_stream write: {}", e));
  }
  if let Err(e) = tokio::fs::write(dir.join(&req.out_nostream), bn.to_string()).await {
    return err(format!("out_nostream write: {}", e));
  }
  ok_json(json!({"missing": missing, "budget_dropped": budget_dropped}))
}

// ---------- POST /clipboard/paste {mime, mode, cap, dst} ----------
// wl-paste | python3: read the clipboard once, daemon-side.
// mode "files": file:// uri list -> existing absolute paths
// mode "text":  capped text (truncated flag; the plugin appends the sentinel)
// mode "file":  capped bytes written to dst (must live under the data dir)

#[derive(Deserialize)]
struct PasteReq {
  mime: String,
  #[serde(default)]
  mode: String,
  #[serde(default)]
  cap: u64,
  #[serde(default)]
  dst: String,
  // for mode "text": optional bare data-dir name to write the capped text to
  // (the plugin reads the file back natively; the state channel stays small)
  #[serde(default)]
  out: String,
}

pub async fn paste(state: &AppState, raw: &[u8]) -> Response {
  let req: PasteReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if req.mime.is_empty() || req.mime.len() > 128 || req.mime.contains(|c: char| c.is_whitespace() || c == ';') {
    return bad("bad mime");
  }
  if !crate::command_on_path("wl-paste") {
    return err("wl-paste not installed".to_string());
  }
  let mut child = match tokio::process::Command::new("wl-paste")
    .arg("--type")
    .arg(&req.mime)
    .stdout(Stdio::piped())
    .stderr(Stdio::null())
    .kill_on_drop(true)
    .spawn()
  {
    Ok(c) => c,
    Err(e) => return err(format!("wl-paste spawn: {}", e)),
  };
  let mut out = Vec::new();
  if let Some(stdout) = child.stdout.take() {
    // bound the read: a clipboard image can be tens of MB
    let _ = stdout.take(64 * 1024 * 1024).read_to_end(&mut out).await;
  }
  let _ = tokio::time::timeout(Duration::from_secs(10), child.wait()).await;

  match req.mode.as_str() {
    "files" => {
      let text = String::from_utf8_lossy(&out);
      let mut paths = Vec::new();
      for line in text.lines() {
        let line = line.trim();
        if let Some(rest) = line.strip_prefix("file://") {
          let p = pct_decode(rest);
          if p.starts_with('/') && Path::new(&p).is_file() {
            paths.push(p);
          }
        }
      }
      ok_json(json!({"ok": true, "paths": paths}))
    }
    "text" => {
      let cap = if req.cap == 0 { usize::MAX } else { req.cap as usize };
      let truncated = out.len() > cap;
      let capped = if truncated { &out[..cap] } else { &out[..] };
      if !req.out.is_empty() {
        if !bare_ok(&req.out) {
          return bad("bad out name");
        }
        let path = data_dir(state).join(&req.out);
        if let Err(e) = tokio::fs::write(&path, capped).await {
          return err(format!("out write: {}", e));
        }
        return ok_json(json!({"ok": true, "file": req.out, "bytes": capped.len(), "truncated": truncated}));
      }
      let text = String::from_utf8_lossy(capped).into_owned();
      ok_json(json!({"ok": true, "text": text, "truncated": truncated}))
    }
    "file" => {
      if req.dst.is_empty() {
        return bad("file mode needs dst");
      }
      let dir = data_dir(state);
      let dst = PathBuf::from(&req.dst);
      // dst must live under the plugin data dir (attachments/staging)
      if !dst.is_absolute() || !dst.starts_with(&dir) {
        return bad("dst must be an absolute path under the plugin data dir");
      }
      let cap = if req.cap == 0 { usize::MAX } else { req.cap as usize };
      let truncated = out.len() > cap;
      let capped = if truncated { &out[..cap] } else { &out[..] };
      if let Err(e) = tokio::fs::write(&dst, capped).await {
        return err(format!("dst write: {}", e));
      }
      ok_json(json!({"ok": true, "bytes": capped.len(), "truncated": truncated}))
    }
    _ => bad("bad mode"),
  }
}

// ---------- POST /voice/clone-body {src, name, filename, dst, language} ----------
// The old clone prep spawned python3 to base64 the sample into a JSON request
// body (a multi-MB string must never be built in a Luau callback). The daemon
// builds it: read src (an absolute, user-picked path), enforce the provider's
// ~10 MiB sample cap, write {name, sample_audio, sample_filename, languages}
// to dst (a bare name in the data dir; the /egress bodyfile handoff reads it).
// PROTOCOL 15: language is the plugin's stt_language setting (two-letter code);
// it becomes the clone's languages=[code], and an empty value OMITS the field
// (provider default) instead of the old hardcoded ["en"].

#[derive(Deserialize)]
struct CloneBodyReq {
  src: String,
  #[serde(default)]
  name: String,
  #[serde(default)]
  filename: String,
  dst: String,
  #[serde(default)]
  language: String,
}

const CLONE_MAX_BYTES: u64 = 10 * 1024 * 1024;

pub async fn clone_body(state: &AppState, raw: &[u8]) -> Response {
  let req: CloneBodyReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !bare_ok(&req.dst) || !PathBuf::from(&req.src).is_absolute() {
    return bad("bad src/dst");
  }
  let bytes = match tokio::fs::read(&req.src).await {
    Ok(b) => b,
    Err(_) => return ok_json(json!({"ok": false, "reason": "unreadable"})),
  };
  if bytes.len() as u64 > CLONE_MAX_BYTES {
    return ok_json(json!({"ok": false, "reason": "too_large", "bytes": bytes.len()}));
  }
  let b64 = base64::engine::general_purpose::STANDARD.encode(&bytes);
  let lang = req.language.trim().to_ascii_lowercase();
  let mut body = json!({
    "name": req.name,
    "sample_audio": b64,
    "sample_filename": req.filename,
  });
  if !lang.is_empty() {
    body["languages"] = json!([lang]);
  }
  let path = data_dir(state).join(&req.dst);
  if let Err(e) = tokio::fs::write(&path, body.to_string()).await {
    return err(format!("dst write: {}", e));
  }
  ok_json(json!({"ok": true, "bytes": bytes.len()}))
}

// ---------- POST /portal/pick + GET /portal/pick/result?id= ----------
// PICKER_SCRIPT: call the Luciole FileChooser impl directly with gdbus (the
// impl reply only returns when the user finishes, keeping the dialog alive).
// The call can block for minutes, and the shell caps any plugin HTTP request
// at 30s, so the pick is ASYNC: /portal/pick spawns it and answers an id, the
// plugin polls /portal/pick/result until done.

pub struct PickResult {
  pub status: u32,
  pub paths: Vec<String>,
}

#[derive(Deserialize)]
struct PickReq {
  #[serde(default)]
  title: String,
  #[serde(default)]
  timeout_secs: u64,
  #[serde(default)]
  multiple: bool,
}

pub async fn pick(state: &AppState, raw: &[u8]) -> Response {
  let req: PickReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !crate::command_on_path("gdbus") {
    return ok_json(json!({"ok": false, "reason": "nobackend"}));
  }
  let timeout = if req.timeout_secs == 0 { 600 } else { req.timeout_secs.min(3600) };
  let handle = format!("/org/freedesktop/portal/desktop/request/esper/{}", std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0));
  let opts = if req.multiple { "{'multiple': <true>}" } else { "{'multiple': <false>}" };
  let mut child = match tokio::process::Command::new("gdbus")
    .args(["call", "--session", "--timeout", &timeout.to_string(), "--dest", "org.freedesktop.impl.portal.desktop.luciole", "--object-path", "/org/freedesktop/portal/desktop", "--method", "org.freedesktop.impl.portal.FileChooser.OpenFile", &handle, "", "", &req.title, opts])
    .stdout(Stdio::piped())
    .stderr(Stdio::piped())
    .kill_on_drop(true)
    .spawn()
  {
    Ok(c) => c,
    Err(e) => {
      let msg = e.to_string();
      if msg.contains("ServiceUnknown") {
        return ok_json(json!({"ok": false, "reason": "nobackend"}));
      }
      return err(format!("gdbus spawn: {}", e));
    }
  };
  let id = {
    let mut map = state.pickers.lock().await;
    let id = map.len() as u64 + 1 + state.pick_seq.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    let slot: Arc<tokio::sync::Mutex<Option<PickResult>>> = Arc::new(tokio::sync::Mutex::new(None));
    map.insert(id, slot.clone());
    // reap the child in the background; the gdbus --timeout bounds it, and
    // kill_on_drop plus this task's timeout make sure it cannot outlive us
    tokio::spawn(async move {
      let mut out = Vec::new();
      let mut errout = Vec::new();
      if let Some(mut so) = child.stdout.take() {
        let _ = so.read_to_end(&mut out).await;
      }
      if let Some(mut se) = child.stderr.take() {
        let _ = se.read_to_end(&mut errout).await;
      }
      let _ = tokio::time::timeout(Duration::from_secs(timeout + 5), child.wait()).await;
      let stdout = String::from_utf8_lossy(&out).into_owned();
      let stderr = String::from_utf8_lossy(&errout).into_owned();
      let result = parse_picker_output(&stdout, &stderr);
      let mut g = slot.lock().await;
      *g = Some(result);
    });
    id
  };
  ok_json(json!({"ok": true, "id": id}))
}

// the python regexes, ported: uint32 <n> is the response status; the 'uris'
// variant array carries the file:// URIs
fn parse_picker_output(stdout: &str, stderr: &str) -> PickResult {
  let re_status = regex::Regex::new(r"uint32\s+(\d+)").unwrap();
  let status = re_status
    .captures(stdout)
    .and_then(|c| c[1].parse::<u32>().ok())
    .unwrap_or(2);
  if status != 0 {
    // 1 = cancelled, 2 = failed; also ServiceUnknown (no backend) -> the
    // caller maps exit 3, which the python produced only for a missing
    // backend - report it distinctly
    if stderr.contains("ServiceUnknown") || stderr.contains("not provided by any .service files") {
      return PickResult { status: 3, paths: Vec::new() };
    }
    return PickResult { status, paths: Vec::new() };
  }
  let mut paths = Vec::new();
  if let Some(um) = regex::Regex::new(r"'uris'\s*:\s*<?\[(.*?)\]").unwrap().captures(stdout) {
    let re_uri = regex::Regex::new(r"'((?:[^'\\]|\\.)*)'").unwrap();
    for u in re_uri.captures_iter(&um[1]) {
      let raw = &u[1];
      let unesc = raw.replace("\\'", "'").replace("\\\\", "\\");
      if let Some(rest) = unesc.strip_prefix("file://") {
        let p = pct_decode(rest);
        if p.starts_with('/') {
          paths.push(p);
        }
      }
    }
  }
  PickResult { status, paths }
}

#[derive(Deserialize)]
struct PickResultReq {
  id: u64,
}

pub async fn pick_result(state: &AppState, raw: &[u8]) -> Response {
  let req: PickResultReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  let map = state.pickers.lock().await;
  match map.get(&req.id) {
    Some(slot) => {
      let g = slot.lock().await;
      match &*g {
        Some(r) => ok_json(json!({"done": true, "status": r.status, "paths": r.paths})),
        None => ok_json(json!({"done": false})),
      }
    }
    None => bad("unknown id"),
  }
}

// ---------- PROTOCOL 18: the utility tail, daemon-side ----------
// The plugin's remaining fixed-argv spawns (stat/ls/head/test -e/mkdir/mv/cp/
// rm/xdg-open, the temp sweeps, the clipboard type/size probes, the clone
// sample resolve) ride these routes. Policy (which paths are sensitive, caps,
// sweep patterns) stays plugin-side and arrives as parameters; the daemon
// enforces confinement: read-class paths must sit under $HOME, /etc, /tmp or
// the plugin data dir; write-class under $HOME, /tmp or the data dir; rm is
// confined to the data dir only.

fn allowed_roots(state: &AppState, write: bool) -> Vec<PathBuf> {
  let mut roots = vec![data_dir(state), PathBuf::from("/tmp")];
  if let Ok(h) = std::env::var("HOME") {
    if !h.is_empty() {
      roots.push(PathBuf::from(h));
    }
  }
  if !write {
    roots.push(PathBuf::from("/etc"));
  }
  roots
}

fn path_allowed(state: &AppState, p: &str, write: bool) -> bool {
  if p.is_empty() || p.len() > 4096 || !p.starts_with('/') {
    return false;
  }
  let path = Path::new(p);
  use std::path::Component;
  if path.components().any(|c| matches!(c, Component::ParentDir)) {
    return false;
  }
  allowed_roots(state, write).iter().any(|r| path.starts_with(r))
}

// glob with '*' as the only wildcard (the sweep patterns never use more)
fn glob_match(pat: &str, name: &str) -> bool {
  let p: Vec<char> = pat.chars().collect();
  let n: Vec<char> = name.chars().collect();
  let (mut pi, mut ni) = (0usize, 0usize);
  let mut star = usize::MAX;
  let mut mark = 0usize;
  while ni < n.len() {
    if pi < p.len() && p[pi] == '*' {
      star = pi;
      mark = ni;
      pi += 1;
    } else if pi < p.len() && p[pi] == n[ni] {
      pi += 1;
      ni += 1;
    } else if star != usize::MAX {
      pi = star + 1;
      mark += 1;
      ni = mark;
    } else {
      return false;
    }
  }
  while pi < p.len() && p[pi] == '*' {
    pi += 1;
  }
  pi == p.len()
}

fn sweep_name_ok(s: &str) -> bool {
  !s.is_empty()
    && s.len() <= 128
    && !s.contains('/')
    && s
      .chars()
      .all(|c| c.is_ascii_alphanumeric() || matches!(c, '*' | '.' | '_' | '-'))
}

// ---------- POST /fs/stat {paths: [...]} ----------
// replaces the spawned `stat -c "%s %Y"`: one entry per path, null when absent

#[derive(Deserialize)]
struct StatReq {
  paths: Vec<String>,
}

pub async fn stat_paths(state: &AppState, raw: &[u8]) -> Response {
  let req: StatReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if req.paths.len() > 64 || req.paths.iter().any(|p| !path_allowed(state, p, false)) {
    return bad("bad paths");
  }
  let mut entries = Vec::with_capacity(req.paths.len());
  for p in &req.paths {
    entries.push(match std::fs::metadata(Path::new(p)) {
      Ok(m) => json!({"size": m.len(), "mtime": m.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_secs()).unwrap_or(0)}),
      Err(_) => Value::Null,
    });
  }
  ok_json(json!({"ok": true, "entries": entries}))
}

// ---------- POST /fs/list {dir} ----------
// replaces the spawned `ls -1`

#[derive(Deserialize)]
struct ListReq {
  dir: String,
}

pub async fn list_dir(state: &AppState, raw: &[u8]) -> Response {
  let req: ListReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !path_allowed(state, &req.dir, false) {
    return bad("bad dir");
  }
  let mut names: Vec<String> = Vec::new();
  match std::fs::read_dir(&req.dir) {
    Ok(rd) => {
      for e in rd.flatten() {
        if names.len() >= 4096 {
          break;
        }
        names.push(e.file_name().to_string_lossy().into_owned());
      }
    }
    Err(e) => return err(format!("read_dir: {}", e)),
  }
  names.sort();
  ok_json(json!({"ok": true, "names": names}))
}

// ---------- POST /fs/read {path, max_bytes} ----------
// replaces the spawned `head -c` for oversized read_file targets: the head is
// read daemon-side so a huge file is never allocated in the plugin VM

#[derive(Deserialize)]
struct ReadReq {
  path: String,
  #[serde(default)]
  max_bytes: u64,
}

pub async fn read_capped(state: &AppState, raw: &[u8]) -> Response {
  let req: ReadReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !path_allowed(state, &req.path, false) || req.max_bytes == 0 || req.max_bytes > 16 * 1024 * 1024 {
    return bad("bad path/max_bytes");
  }
  let meta = std::fs::metadata(Path::new(&req.path));
  let total = meta.as_ref().map(|m| m.len()).unwrap_or(0);
  if meta.as_ref().map(|m| !m.is_file()).unwrap_or(true) {
    return ok_json(json!({"ok": false, "reason": "not a file"}));
  }
  let mut buf = Vec::new();
  if let Ok(mut f) = tokio::fs::File::open(&req.path).await {
    use tokio::io::AsyncReadExt;
    let _ = f.take(req.max_bytes + 1).read_to_end(&mut buf).await;
  } else {
    return ok_json(json!({"ok": false, "reason": "unreadable"}));
  }
  let truncated = buf.len() as u64 > req.max_bytes;
  if truncated {
    buf.truncate(req.max_bytes as usize);
  }
  let text = String::from_utf8_lossy(&buf).into_owned();
  ok_json(json!({"ok": true, "text": text, "bytes": total, "truncated": truncated}))
}

// ---------- POST /fs/mkdir {path} ----------

#[derive(Deserialize)]
struct MkdirReq {
  path: String,
}

pub async fn mkdir_p(state: &AppState, raw: &[u8]) -> Response {
  let req: MkdirReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !path_allowed(state, &req.path, true) {
    return bad("bad path");
  }
  match std::fs::create_dir_all(&req.path) {
    Ok(()) => ok_json(json!({"ok": true})),
    Err(e) => err(format!("mkdir: {}", e)),
  }
}

// ---------- POST /fs/mv {src, dst, merge} ----------
// merge=true: src is a dir moved INTO an existing dst dir (contents moved,
// src removed) - the moveAttachments waterfall semantics

#[derive(Deserialize)]
struct MvReq {
  src: String,
  dst: String,
  #[serde(default)]
  merge: bool,
}

pub async fn mv_path(state: &AppState, raw: &[u8]) -> Response {
  let req: MvReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !path_allowed(state, &req.src, false) || !path_allowed(state, &req.dst, true) {
    return bad("bad src/dst");
  }
  let src = PathBuf::from(&req.src);
  let dst = PathBuf::from(&req.dst);
  if req.merge && src.is_dir() && dst.is_dir() {
    let mut moved = 0u32;
    if let Ok(rd) = std::fs::read_dir(&src) {
      for e in rd.flatten() {
        let from = e.path();
        let to = dst.join(e.file_name());
        if std::fs::rename(&from, &to).is_ok() {
          moved += 1;
        }
      }
    }
    let _ = std::fs::remove_dir(&src);
    return ok_json(json!({"ok": true, "moved": moved}));
  }
  match std::fs::rename(&src, &dst) {
    Ok(()) => ok_json(json!({"ok": true})),
    Err(_) => {
      // cross-device fallback for plain files
      if src.is_file() {
        match std::fs::copy(&src, &dst) {
          Ok(_) => {
            let _ = std::fs::remove_file(&src);
            return ok_json(json!({"ok": true}));
          }
          Err(e) => return err(format!("mv: {}", e)),
        }
      }
      err("mv failed".to_string())
    }
  }
}

// ---------- POST /fs/cp {src, dst} ----------

#[derive(Deserialize)]
struct CpReq {
  src: String,
  dst: String,
}

pub async fn cp_path(state: &AppState, raw: &[u8]) -> Response {
  let req: CpReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !path_allowed(state, &req.src, false) || !path_allowed(state, &req.dst, true) {
    return bad("bad src/dst");
  }
  match std::fs::copy(&req.src, &req.dst) {
    Ok(n) => ok_json(json!({"ok": true, "bytes": n})),
    Err(e) => err(format!("cp: {}", e)),
  }
}

// ---------- POST /fs/rm {paths: [...], recursive} ----------
// destructive: confined to the plugin data dir (never the dir itself)

#[derive(Deserialize)]
struct RmReq {
  paths: Vec<String>,
  #[serde(default)]
  recursive: bool,
}

pub async fn rm_paths(state: &AppState, raw: &[u8]) -> Response {
  let req: RmReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  let dir = data_dir(state);
  if req.paths.len() > 64 {
    return bad("too many paths");
  }
  for p in &req.paths {
    let path = Path::new(p);
    if !path.is_absolute() || !path.starts_with(&dir) || path == dir {
      return bad("rm confined to the plugin data dir");
    }
  }
  let mut removed = 0u32;
  for p in &req.paths {
    let path = Path::new(p);
    let r = if req.recursive {
      std::fs::remove_dir_all(path)
    } else {
      std::fs::remove_file(path)
    };
    if r.is_ok() {
      removed += 1;
    }
  }
  ok_json(json!({"ok": true, "removed": removed}))
}

// ---------- POST /fs/sweep {dir, minutes, names: [...]} ----------
// replaces the spawned find -delete temp sweeps. dir must be the data dir root
// (maxdepth 1, files only); names are plugin policy (TEMP_SWEEP_PATTERNS /
// the boot list) passed as glob patterns; minutes=0 deletes regardless of age
// (the boot sweep semantics)

#[derive(Deserialize)]
struct SweepReq {
  dir: String,
  #[serde(default)]
  minutes: u32,
  names: Vec<String>,
}

pub async fn sweep(state: &AppState, raw: &[u8]) -> Response {
  let req: SweepReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  let dir = data_dir(state);
  if req.dir != dir.to_string_lossy() {
    return bad("sweep dir must be the plugin data dir");
  }
  if req.names.is_empty() || req.names.len() > 128 || req.names.iter().any(|n| !sweep_name_ok(n)) {
    return bad("bad names");
  }
  let age_secs = req.minutes as u64 * 60;
  let now = std::time::SystemTime::now();
  let mut deleted = 0u32;
  if let Ok(rd) = std::fs::read_dir(&dir) {
    for e in rd.flatten() {
      let p = e.path();
      if !p.is_file() {
        continue;
      }
      let name = e.file_name().to_string_lossy().into_owned();
      if !req.names.iter().any(|pat| glob_match(pat, &name)) {
        continue;
      }
      if age_secs > 0 {
        let too_young = std::fs::metadata(&p)
          .and_then(|m| m.modified())
          .ok()
          .and_then(|mt| now.duration_since(mt).ok())
          .map(|d| d.as_secs() <= age_secs)
          .unwrap_or(true);
        if too_young {
          continue;
        }
      }
      if std::fs::remove_file(&p).is_ok() {
        deleted += 1;
      }
    }
  }
  ok_json(json!({"ok": true, "deleted": deleted}))
}

// ---------- POST /fs/resolve {path} ----------
// the clone-sample resolver: a directory resolves to its first audio file
// (sorted); a file resolves to itself. Returns size + the resolved path.

#[derive(Deserialize)]
struct ResolveReq {
  path: String,
}

const AUDIO_EXTS: [&str; 5] = ["wav", "mp3", "ogg", "m4a", "flac"];

pub async fn resolve_path(state: &AppState, raw: &[u8]) -> Response {
  let req: ResolveReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !path_allowed(state, &req.path, false) {
    return bad("bad path");
  }
  let p = PathBuf::from(&req.path);
  let resolved = if p.is_dir() {
    let mut cands: Vec<PathBuf> = Vec::new();
    if let Ok(rd) = std::fs::read_dir(&p) {
      for e in rd.flatten() {
        let ep = e.path();
        if ep.is_file()
          && ep
            .extension()
            .and_then(|x| x.to_str())
            .map(|x| AUDIO_EXTS.contains(&x.to_lowercase().as_str()))
            .unwrap_or(false)
        {
          cands.push(ep);
        }
      }
    }
    cands.sort();
    cands.into_iter().next()
  } else if p.is_file() {
    Some(p.clone())
  } else {
    None
  };
  match resolved {
    Some(r) => {
      let size = std::fs::metadata(&r).map(|m| m.len()).unwrap_or(0);
      ok_json(json!({"ok": true, "size": size, "path": r.to_string_lossy()}))
    }
    None => ok_json(json!({"ok": false, "reason": "no audio file found"})),
  }
}

// ---------- POST /fs/xdg-open {target} ----------
// the panel's open-url/open-file action; fire-and-forget, never waited

#[derive(Deserialize)]
struct XdgOpenReq {
  target: String,
}

// Session keys GUI helpers need that esperd's own env often lacks. The unit is
// enabled at default.target, so on boot it starts before the graphical session
// imports these into the systemd user manager, and a live daemon is never
// restarted — the display-less env persists all session. xdg-open only reaches
// its x-scheme-handler lookup when DISPLAY or WAYLAND_DISPLAY is set; without
// them it exits 3 ("no method available") and the panel's fire-and-forget open
// silently does nothing. wl-* tools and the portal are unaffected (they fall
// back to the default socket / D-Bus).
const SESSION_ENV_KEYS: [&str; 4] = ["WAYLAND_DISPLAY", "DISPLAY", "XDG_CURRENT_DESKTOP", "XDG_SESSION_TYPE"];

// Parse `systemctl --user show-environment` output down to the session keys.
// Splits on the first '=' so values that contain '=' survive.
fn session_env_pairs(text: &str) -> Vec<(String, String)> {
  let mut out = Vec::new();
  for line in text.lines() {
    if let Some((k, v)) = line.split_once('=') {
      if SESSION_ENV_KEYS.contains(&k) && !v.is_empty() {
        out.push((k.to_string(), v.to_string()));
      }
    }
  }
  out
}

// Best-effort repair: fill the keys from SESSION_ENV_KEYS that the daemon's
// own env lacks with the manager's current values. On any failure the child
// keeps the daemon's env (the pre-fix behavior) — never fail the route here.
fn with_session_env(cmd: &mut std::process::Command) {
  if SESSION_ENV_KEYS.iter().all(|k| std::env::var_os(k).is_some()) {
    return;
  }
  let out = std::process::Command::new("systemctl")
    .args(["--user", "show-environment"])
    .stdin(Stdio::null())
    .stderr(Stdio::null())
    .output();
  if let Ok(out) = out {
    if out.status.success() {
      for (k, v) in session_env_pairs(&String::from_utf8_lossy(&out.stdout)) {
        if std::env::var_os(&k).is_none() {
          cmd.env(k, v);
        }
      }
    }
  }
}

pub async fn xdg_open(_state: &AppState, raw: &[u8]) -> Response {
  let req: XdgOpenReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if req.target.is_empty() || req.target.len() > 4096 {
    return bad("bad target");
  }
  if !crate::command_on_path("xdg-open") {
    return err("xdg-open not installed".to_string());
  }
  let mut cmd = std::process::Command::new("xdg-open");
  cmd
    .arg(&req.target)
    .stdin(Stdio::null())
    .stdout(Stdio::null())
    .stderr(Stdio::null());
  with_session_env(&mut cmd);
  match cmd.spawn() {
    Ok(_) => ok_json(json!({"ok": true})),
    Err(e) => err(format!("xdg-open spawn: {}", e)),
  }
}

// ---------- POST /clipboard/types ----------
// replaces the spawned `wl-paste --list-types`

pub async fn clip_types(_state: &AppState, raw: &[u8]) -> Response {
  if raw.len() > 1024 {
    return bad("body too large");
  }
  if !crate::command_on_path("wl-paste") {
    return err("wl-paste not installed".to_string());
  }
  let mut child = match tokio::process::Command::new("wl-paste")
    .arg("--list-types")
    .stdout(Stdio::piped())
    .stderr(Stdio::null())
    .kill_on_drop(true)
    .spawn()
  {
    Ok(c) => c,
    Err(e) => return err(format!("wl-paste spawn: {}", e)),
  };
  let mut out = Vec::new();
  if let Some(mut stdout) = child.stdout.take() {
    let _ = stdout.take(64 * 1024).read_to_end(&mut out).await;
  }
  let _ = tokio::time::timeout(Duration::from_secs(5), child.wait()).await;
  ok_json(json!({"ok": true, "types": String::from_utf8_lossy(&out).into_owned()}))
}

// ---------- POST /clipboard/size {mime} ----------
// replaces the spawned `wl-paste --type "$1" | wc -c` paste-size probe

#[derive(Deserialize)]
struct ClipSizeReq {
  mime: String,
}

pub async fn clip_size(_state: &AppState, raw: &[u8]) -> Response {
  let req: ClipSizeReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if req.mime.is_empty()
    || req.mime.len() > 128
    || req.mime.contains(|c: char| c.is_whitespace() || c == ';' || c == '"' || c == '\'')
  {
    return bad("bad mime");
  }
  if !crate::command_on_path("wl-paste") {
    return err("wl-paste not installed".to_string());
  }
  let mut child = match tokio::process::Command::new("sh")
    .arg("-c")
    .arg("wl-paste --type \"$1\" 2>/dev/null | wc -c")
    .arg("wl-paste")
    .arg(&req.mime)
    .stdout(Stdio::piped())
    .stderr(Stdio::null())
    .kill_on_drop(true)
    .spawn()
  {
    Ok(c) => c,
    Err(e) => return err(format!("spawn: {}", e)),
  };
  let mut out = String::new();
  if let Some(mut stdout) = child.stdout.take() {
    let mut buf = Vec::new();
    let _ = stdout.take(1024).read_to_end(&mut buf).await;
    out = String::from_utf8_lossy(&buf).into_owned();
  }
  let _ = tokio::time::timeout(Duration::from_secs(15), child.wait()).await;
  let size: u64 = out.trim().parse().unwrap_or(0);
  ok_json(json!({"ok": true, "size": size}))
}

#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn pct_decode_handles_escapes_and_plain() {
    assert_eq!(pct_decode("/tmp/a%20b.txt"), "/tmp/a b.txt");
    assert_eq!(pct_decode("/tmp/plain"), "/tmp/plain");
    assert_eq!(pct_decode("/tmp/%"), "/tmp/%");
    assert_eq!(pct_decode("/tmp/%zz"), "/tmp/%zz");
  }

  #[test]
  fn session_env_pairs_keeps_session_keys_and_splits_on_first_eq() {
    let text = "WAYLAND_DISPLAY=wayland-0\n\
                XDG_CURRENT_DESKTOP=umbriel\n\
                PATH=/usr/local/bin:/usr/bin\n\
                XDG_SESSION_TYPE=wayland\n\
                SOME_VAR=a=b=c\n\
                EMPTY=\n\
                DISPLAY=:0\n";
    assert_eq!(
      session_env_pairs(text),
      vec![
        ("WAYLAND_DISPLAY".to_string(), "wayland-0".to_string()),
        ("XDG_CURRENT_DESKTOP".to_string(), "umbriel".to_string()),
        ("XDG_SESSION_TYPE".to_string(), "wayland".to_string()),
        ("DISPLAY".to_string(), ":0".to_string()),
      ]
    );
    assert!(session_env_pairs("").is_empty());
    assert!(session_env_pairs("garbage line\n=no key\n").is_empty());
  }

  #[test]
  fn picker_output_parses_status_and_file_uris() {
    let out = "(uint32 0, {'uris': <['file:///tmp/a%20b.txt', 'file:///etc/hostname', 'https://x']>},)";
    let r = parse_picker_output(out, "");
    assert_eq!(r.status, 0);
    assert_eq!(r.paths, vec!["/tmp/a b.txt".to_string(), "/etc/hostname".to_string()]);
    let cancelled = parse_picker_output("(uint32 1,)", "");
    assert_eq!(cancelled.status, 1);
    assert!(cancelled.paths.is_empty());
    let nobackend = parse_picker_output("", "org.freedesktop.DBus.Error.ServiceUnknown: ...");
    assert_eq!(nobackend.status, 3);
  }

  #[test]
  fn symlink_scan_flags_escapes_but_not_contained() {
    let base = std::env::temp_dir().join(format!("esper-fs-test-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let ws = base.join("ws");
    std::fs::create_dir_all(ws.join("sub")).unwrap();
    std::fs::write(ws.join("sub/ok.txt"), "x").unwrap();
    std::os::unix::fs::symlink("/etc", ws.join("escape")).unwrap();
    std::os::unix::fs::symlink("sub/ok.txt", ws.join("inside")).unwrap();
    let mut visited = 0;
    let hit = walk_no_follow(&ws, &ws, &mut visited);
    assert_eq!(hit, Some(ws.join("escape")));
    std::fs::remove_file(ws.join("escape")).unwrap();
    let mut visited = 0;
    assert_eq!(walk_no_follow(&ws, &ws, &mut visited), None);
    let _ = std::fs::remove_dir_all(&base);
  }

  #[test]
  fn bare_names_reject_traversal() {
    assert!(bare_ok("hop-1.tmp"));
    assert!(!bare_ok("../x"));
    assert!(!bare_ok(".hidden"));
    assert!(!bare_ok("a/b"));
  }

  #[test]
  fn glob_match_supports_star_only() {
    assert!(glob_match("hop-*.tmp", "hop-1.tmp"));
    assert!(glob_match("hop-*.tmp*", "hop-1.tmp.txt"));
    assert!(glob_match("voice-in*.wav", "voice-in-gain.wav"));
    assert!(glob_match("*.json", "a.json"));
    assert!(glob_match("exact", "exact"));
    assert!(!glob_match("hop-*.tmp", "hop-1.tmpx"));
    assert!(!glob_match("*.json", "a.jsonx"));
    assert!(glob_match("a*b*c", "abc"));
    assert!(!glob_match("a*b*c", "ac"));
    assert!(glob_match("a*b*c", "aXbYc"));
  }

  #[test]
  fn sweep_names_reject_traversal_and_shell_bytes() {
    assert!(sweep_name_ok("hop-*.tmp*"));
    assert!(sweep_name_ok("voice-in*.wav"));
    assert!(!sweep_name_ok("../x"));
    assert!(!sweep_name_ok("a/b"));
    assert!(!sweep_name_ok("a;rm -rf"));
    assert!(!sweep_name_ok("a$(x)"));
  }
}



// ---------- POST /fs/edit (PROTOCOL 19) ----------
// apply_file's search/replace batch, moved out of the plugin's 25 ms callback:
// the plugin keeps the path policy (zones, approval), the daemon reads the
// file, applies the edits sequentially (plain byte match, each must match
// exactly once in the current content), and writes the result back. The
// per-edit status lines mirror the plugin's applyEdits wording verbatim so
// tool results stay stable for the model.

#[derive(Deserialize)]
struct EditPair {
  search: String,
  #[serde(default)]
  replace: String,
}

#[derive(Deserialize)]
struct EditReq {
  path: String,
  edits: Vec<EditPair>,
  #[serde(default)]
  max_bytes: u64,
}

/// Sequential single-occurrence search/replace over `cur` (the applyEdits
/// semantics: plain byte match, cascade across edits, per-edit status lines).
fn apply_edits(cur: &str, edits: &[EditPair]) -> (String, usize, Vec<String>) {
    let mut cur = cur.to_string();
    let mut applied = 0usize;
    let mut lines = Vec::with_capacity(edits.len());
    for (i, e) in edits.iter().enumerate() {
        if e.search.is_empty() {
            lines.push(format!("edit {}: invalid (search must be a non-empty string, replace a string)", i + 1));
            continue;
        }
        let mut first: Option<usize> = None;
        let mut count = 0usize;
        let mut pos = 0usize;
        while pos <= cur.len() {
            match cur[pos..].find(&e.search) {
                Some(found) => {
                    let at = pos + found;
                    count += 1;
                    if first.is_none() {
                        first = Some(at);
                    }
                    pos = at + e.search.len().max(1);
                }
                None => break,
            }
        }
        match (count, first) {
            (0, _) => lines.push(format!("edit {}: search text not found", i + 1)),
            (1, Some(at)) => {
                let mut next = String::with_capacity(cur.len() + e.replace.len());
                next.push_str(&cur[..at]);
                next.push_str(&e.replace);
                next.push_str(&cur[at + e.search.len()..]);
                cur = next;
                applied += 1;
                lines.push(format!("edit {}: ok", i + 1));
            }
            (n, _) => lines.push(format!(
                "edit {}: search text matches {} times - make it more specific so it matches exactly once",
                i + 1, n
            )),
        }
    }
    (cur, applied, lines)
}

pub async fn edit(state: &AppState, raw: &[u8]) -> Response {
  let parsed: Result<EditReq, _> = serde_json::from_slice(raw);
  let req = match parsed {
    Ok(r) => r,
    Err(_) => return bad("not JSON"),
  };
  if !path_allowed(state, &req.path, true) {
    return bad("bad path");
  }
  if req.max_bytes == 0 || req.max_bytes > 1024 * 1024 {
    return bad("bad max_bytes");
  }
  if req.edits.is_empty() || req.edits.len() > 20 {
    return bad("bad edits count");
  }
  let meta = std::fs::metadata(&req.path);
  let len = match meta {
    Ok(m) if m.is_file() => m.len(),
    _ => return ok_json(json!({ "ok": false, "reason": "unreadable" })),
  };
  if len > req.max_bytes {
    return ok_json(json!({ "ok": false, "reason": "too_large", "max_bytes": req.max_bytes }));
  }
  let cur = match tokio::fs::read(&req.path).await {
    Ok(bytes) => String::from_utf8_lossy(&bytes).into_owned(),
    Err(_) => return ok_json(json!({ "ok": false, "reason": "unreadable" })),
  };
  if cur.len() as u64 > req.max_bytes {
    return ok_json(json!({ "ok": false, "reason": "too_large", "max_bytes": req.max_bytes }));
  }
let (cur, applied, lines) = apply_edits(&cur, &req.edits);
    let lines: Vec<String> = lines;
    if applied == 0 {
    return ok_json(json!({ "ok": false, "reason": "not applied", "lines": lines, "applied": 0 }));
  }
  if let Err(e) = tokio::fs::write(&req.path, cur.as_bytes()).await {
    return err(format!("write: {}", e));
  }
  ok_json(json!({ "ok": true, "applied": applied, "edits": req.edits.len(), "bytes": cur.len(), "lines": lines }))
}

#[cfg(test)]
mod edit_tests {
    use super::*;

    #[test]
    fn apply_edits_ordered_cascade_and_reports() {
        let (out, applied, lines) = apply_edits(
            "a lpf b lpf c",
            &[
                EditPair { search: "a lpf b".into(), replace: "x".into() },
            ],
        );
        assert_eq!(out, "x lpf c");
        assert_eq!(applied, 1);
        assert_eq!(lines, vec!["edit 1: ok".to_string()]);
        // cascade: second edit sees the first edit's output
        let (out, applied, _) = apply_edits(
            "keep one\nkeep two\n",
            &[
                EditPair { search: "keep one".into(), replace: "keep two".into() },
                EditPair { search: "keep two\nkeep two".into(), replace: "both".into() },
            ],
        );
        assert_eq!(out, "both\n");
        assert_eq!(applied, 2);
        // miss, duplicate match, invalid
        let (_, applied2, lines2) = apply_edits(
            "dup dup",
            &[
                EditPair { search: "nothere".into(), replace: String::new() },
                EditPair { search: "dup".into(), replace: "x".into() },
                EditPair { search: String::new(), replace: "x".into() },
            ],
        );
        assert_eq!(applied2, 0);
        assert!(lines2[0].contains("not found"));
        assert!(lines2[1].contains("matches 2 times"));
        assert!(lines2[2].contains("invalid"));
    }

    #[test]
    fn empty_replace_and_empty_search_ok() {
        // replace may be empty (deletion); search empty is reported invalid
        let (out, applied, _) = apply_edits("ab", &[EditPair { search: "a".into(), replace: String::new() }]);
        assert_eq!(out, "b");
        assert_eq!(applied, 1);
    }
}
