//! PROTOCOL 18: plugin-side process execution moves onto the loopback daemon.
//!
//! POST /exec/run starts one job and answers {ok, id} immediately: approved
//! run_command calls routinely outlive the shell's 30s HTTP cap, so the result
//! is polled with POST /exec/poll {id} (the portal-picker job pattern). The
//! request takes EITHER `cmd` (run through `sh -c`, for run_command) OR `argv`
//! (spawned directly, no shell, for the fixed-argv system/user tools), plus
//! the caller's policy values: timeout_s, out_cap, err_cap.
//!
//! When the process exits (naturally or killed at its own timeout), /exec/poll
//! answers the SAME framed payload the old plugin-side sh wrapper emitted:
//!   ESPER_META exit=<code> outbytes=<n> errbytes=<n>\n<out>\n<SENTINEL>\n<err>
//! so the plugin's tested parser (parseRunOutput) is unchanged. Output is
//! capped at the source (only the first out_cap/err_cap bytes are read back)
//! and never logged - a command can print credentials.
//!
//! The daemon owns the temp files (the plugin VM's os.remove is a silent
//! no-op) and deletes them on poll; a reaper drops jobs the plugin never
//! polled. The child runs in its own process group so a timeout kills the
//! whole tree (a killed wrapper must not orphan the user command).
//!
//! Policy stays in the plugin: validateRunCmd + the approval banner decide
//! WHAT may run. The only boundary here is the accept-path peer-uid gate - a
//! same-uid local process could spawn the command itself anyway.

use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::extract::{Request, State};
use axum::http::{Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde::Deserialize;
use serde_json::json;
use tokio::sync::Mutex;

use crate::{authorized, bad_request, daemon_root, read_capped_body, AppState};

// twin of tools.luau RUN_STDERR_SENTINEL - the framed payload's stderr marker
pub(crate) const RUN_STDERR_SENTINEL: &str = "ESPER_STDERR_SENTINEL_9f2a1c";

const EXEC_BODY_CAP: usize = 256 * 1024;
const CMD_MAX_CHARS: usize = 64 * 1024;
const ARGV_MAX: usize = 64;
const ARG_MAX_CHARS: usize = 4096;
const TIMEOUT_MIN_S: u64 = 1;
const TIMEOUT_MAX_S: u64 = 3600;
const CAP_MAX: usize = 1024 * 1024;
// how long a finished job (and its temp files, if never polled) lingers
const JOB_TTL: Duration = Duration::from_secs(600);
// TERM grace before SIGKILL on a timed-out job
const KILL_GRACE: Duration = Duration::from_secs(2);

#[derive(Deserialize)]
struct ExecRunReq {
  #[serde(default)]
  cmd: String,
  #[serde(default)]
  argv: Vec<String>,
  #[serde(default = "default_timeout")]
  timeout_s: u64,
  #[serde(default = "default_out_cap")]
  out_cap: usize,
  #[serde(default = "default_err_cap")]
  err_cap: usize,
}

fn default_timeout() -> u64 {
  30
}
fn default_out_cap() -> usize {
  8500
}
fn default_err_cap() -> usize {
  600
}

#[derive(Deserialize)]
struct ExecPollReq {
  id: u64,
}

pub(crate) struct ExecJob {
  out: PathBuf,
  err: PathBuf,
  timeout_s: u64,
  out_cap: usize,
  err_cap: usize,
  deadline: Instant,
  finished_at: Option<Instant>,
  result: Option<ExecOutcome>,
}

#[derive(Clone)]
pub(crate) struct ExecOutcome {
  exit: i32,
  timed_out: bool,
  outbytes: u64,
  errbytes: u64,
}

pub(crate) type ExecJobs = Arc<Mutex<HashMap<u64, Arc<Mutex<ExecJob>>>>>;

fn kill_pg(pid: u32, sig: i32) {
  // the child was spawned with process_group(0), so its pgid is its pid
  unsafe {
    libc::kill(-(pid as i32), sig);
  }
}

// read at most cap bytes from the head of a temp file, plus the full byte count
async fn read_head(path: &std::path::Path, cap: usize) -> (Vec<u8>, u64) {
  let meta = tokio::fs::metadata(path).await.ok();
  let total = meta.map(|m| m.len()).unwrap_or(0);
  let mut raw = Vec::new();
  if let Ok(mut f) = tokio::fs::File::open(path).await {
    use tokio::io::AsyncReadExt;
    let _ = f.take(cap as u64).read_to_end(&mut raw).await;
  }
  (raw, total)
}

// the framed payload, byte-identical to the old plugin-side wrapper's stdout
fn frame_payload(exit: i32, outbytes: u64, errbytes: u64, out: &[u8], err: &[u8]) -> String {
  let out = String::from_utf8_lossy(out).into_owned();
  let err = String::from_utf8_lossy(err).into_owned();
  format!(
    "ESPER_META exit={} outbytes={} errbytes={}\n{}\n{}\n{}",
    exit, outbytes, errbytes, out, RUN_STDERR_SENTINEL, err
  )
}

pub(crate) async fn exec_run(State(state): State<AppState>, req: Request) -> Response {
  let headers = req.headers().clone();
  if !authorized(&state.token, &headers) {
    return StatusCode::UNAUTHORIZED.into_response();
  }
  if req.method() != Method::POST {
    return bad_request("POST only");
  }
  let raw = match read_capped_body(req.into_body(), EXEC_BODY_CAP).await {
    Some(raw) => raw,
    None => return bad_request("body unreadable"),
  };
  let ask: ExecRunReq = match serde_json::from_slice(&raw) {
    Ok(r) => r,
    Err(_) => return bad_request("exec body is not JSON"),
  };
  let has_cmd = !ask.cmd.is_empty();
  let has_argv = !ask.argv.is_empty();
  if has_cmd == has_argv {
    return bad_request("exactly one of cmd / argv");
  }
  if ask.cmd.chars().count() > CMD_MAX_CHARS {
    return bad_request("cmd too long");
  }
  if ask.argv.len() > ARGV_MAX || ask.argv.iter().any(|a| a.chars().count() > ARG_MAX_CHARS) {
    return bad_request("argv too large");
  }
  if ask.timeout_s < TIMEOUT_MIN_S || ask.timeout_s > TIMEOUT_MAX_S {
    return bad_request("bad timeout_s");
  }
  if ask.out_cap == 0 || ask.out_cap > CAP_MAX || ask.err_cap == 0 || ask.err_cap > CAP_MAX {
    return bad_request("bad caps");
  }
  let id = state.exec_seq.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
  let dir = daemon_root(&state.dir);
  let out_path = dir.join(format!("esper-run-{}.out.tmp", id));
  let err_path = dir.join(format!("esper-run-{}.err.tmp", id));
  let out_file = match std::fs::File::create(&out_path) {
    Ok(f) => f,
    Err(e) => return bad_request(&format!("out temp: {}", e)),
  };
  let err_file = match std::fs::File::create(&err_path) {
    Ok(f) => f,
    Err(e) => return bad_request(&format!("err temp: {}", e)),
  };
  let mut command = if has_cmd {
    let mut c = tokio::process::Command::new("sh");
    c.arg("-c").arg(&ask.cmd);
    c
  } else {
    let mut c = tokio::process::Command::new(&ask.argv[0]);
    for a in &ask.argv[1..] {
      c.arg(a);
    }
    c
  };
  command
    .stdin(Stdio::null())
    .stdout(Stdio::from(out_file))
    .stderr(Stdio::from(err_file))
    .process_group(0) // own pgid = pid: a timeout kills the whole tree
    .kill_on_drop(true);
  let mut child = match command.spawn() {
    Ok(c) => c,
    Err(e) => {
      let _ = std::fs::remove_file(&out_path);
      let _ = std::fs::remove_file(&err_path);
      return bad_request(&format!("spawn: {}", e));
    }
  };
  let pid = child.id().unwrap_or(0);
  let timeout_s = ask.timeout_s;
  let out_cap = ask.out_cap;
  let err_cap = ask.err_cap;
  let job = Arc::new(Mutex::new(ExecJob {
    out: out_path.clone(),
    err: err_path.clone(),
    timeout_s,
    out_cap,
    err_cap,
    deadline: Instant::now() + Duration::from_secs(timeout_s),
    finished_at: None,
    result: None,
  }));
  state.exec_jobs.lock().await.insert(id, job.clone());
  // never log cmd or output: both can carry credentials
  eprintln!("esperd: exec job {} started pid={} timeout={}s", id, pid, timeout_s);
  tokio::spawn(async move {
    let outcome = match tokio::time::timeout(Duration::from_secs(timeout_s), child.wait()).await {
      Ok(Ok(status)) => ExecOutcome {
        exit: status.code().unwrap_or(-1),
        timed_out: false,
        outbytes: 0,
        errbytes: 0,
      },
      Ok(Err(e)) => {
        eprintln!("esperd: exec job {} wait error: {}", id, e);
        ExecOutcome {
          exit: -1,
          timed_out: false,
          outbytes: 0,
          errbytes: 0,
        }
      }
      Err(_) => {
        // own timeout: TERM the process group, then KILL after the grace
        kill_pg(pid, libc::SIGTERM);
        let killed = tokio::time::timeout(KILL_GRACE, child.wait()).await;
        let exit = match killed {
          Ok(Ok(status)) => status.code().unwrap_or(143),
          _ => {
            kill_pg(pid, libc::SIGKILL);
            child.wait().await.ok().and_then(|s| s.code()).unwrap_or(137)
          }
        };
        ExecOutcome {
          exit,
          timed_out: true,
          outbytes: 0,
          errbytes: 0,
        }
      }
    };
    let (outbytes, errbytes) = {
      let ob = tokio::fs::metadata(&job.lock().await.out).await.map(|m| m.len()).unwrap_or(0);
      let eb = tokio::fs::metadata(&job.lock().await.err).await.map(|m| m.len()).unwrap_or(0);
      (ob, eb)
    };
    let outcome = ExecOutcome { outbytes, errbytes, ..outcome };
    eprintln!("esperd: exec job {} done exit={} timed_out={} outbytes={}", id, outcome.exit, outcome.timed_out, outbytes);
    let mut j = job.lock().await;
    j.result = Some(outcome);
    j.finished_at = Some(Instant::now());
  });
  Json(json!({"ok": true, "id": id})).into_response()
}

pub(crate) async fn exec_poll(State(state): State<AppState>, req: Request) -> Response {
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
  let ask: ExecPollReq = match serde_json::from_slice(&raw) {
    Ok(r) => r,
    Err(_) => return bad_request("poll body is not JSON"),
  };
  let job = state.exec_jobs.lock().await.get(&ask.id).cloned();
  let Some(job) = job else {
    // unknown/already-collected job: tell the caller it is gone so it fails
    // honestly instead of polling forever
    return Json(json!({"done": true, "gone": true})).into_response();
  };
  let (outcome, out_cap, err_cap, out_path, err_path) = {
    let j = job.lock().await;
    match &j.result {
      Some(o) => (
        o.clone(),
        j.out_cap,
        j.err_cap,
        j.out.clone(),
        j.err.clone(),
      ),
      None => return Json(json!({"done": false})).into_response(),
    }
  };
  let (out, _out_total) = read_head(&out_path, out_cap).await;
  let (err, _err_total) = read_head(&err_path, err_cap).await;
  crate::remove_quietly(&out_path).await;
  crate::remove_quietly(&err_path).await;
  state.exec_jobs.lock().await.remove(&ask.id);
  let payload = frame_payload(outcome.exit, outcome.outbytes, outcome.errbytes, &out, &err);
  Json(json!({
    "done": true,
    "timed_out": outcome.timed_out,
    "exit": outcome.exit,
    "outbytes": outcome.outbytes,
    "errbytes": outcome.errbytes,
    "payload": payload,
  }))
  .into_response()
}

// drop finished jobs the plugin never polled (their temp files included)
pub(crate) async fn exec_reaper(state: AppState) {
  let mut tick = tokio::time::interval(Duration::from_secs(60));
  loop {
    tick.tick().await;
    let mut jobs = state.exec_jobs.lock().await;
    let stale: Vec<u64> = jobs
      .iter()
      .filter(|(_, j)| {
        // j is Arc<Mutex<ExecJob>>; check synchronously via try_lock
        match j.try_lock() {
          Ok(g) => match g.finished_at {
            Some(t) => t.elapsed() > JOB_TTL,
            None => g.deadline.elapsed() > JOB_TTL,
          },
          Err(_) => false,
        }
      })
      .map(|(id, _)| *id)
      .collect();
    for id in stale {
      if let Some(j) = jobs.remove(&id) {
        if let Ok(g) = j.try_lock() {
          let _ = std::fs::remove_file(&g.out);
          let _ = std::fs::remove_file(&g.err);
        }
      }
    }
  }
}

#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn framed_payload_matches_the_plugin_parser_shape() {
    let p = frame_payload(0, 5, 3, b"hello", b"oops");
    assert_eq!(p, format!("ESPER_META exit=0 outbytes=5 errbytes=3\nhello\n{}\noops", RUN_STDERR_SENTINEL));
    // the plugin splits header on the first \n, then anchors on \n<SENTINEL>\n
    let header = p.split('\n').next().unwrap();
    assert_eq!(header, "ESPER_META exit=0 outbytes=5 errbytes=3");
    let rest = &p[header.len() + 1..];
    let spos = rest.find(&format!("\n{}\n", RUN_STDERR_SENTINEL)).unwrap();
    assert_eq!(&rest[..spos], "hello");
    assert_eq!(&rest[spos + RUN_STDERR_SENTINEL.len() + 2..], "oops");
  }

  #[test]
  fn framed_payload_tolerates_binary_output_lossy() {
    let p = frame_payload(143, 4, 0, &[0xff, 0xfe, b'a', b'b'], b"");
    assert!(p.starts_with("ESPER_META exit=143 outbytes=4 errbytes=0\n"));
  }

  #[test]
  fn exec_req_requires_exactly_one_of_cmd_argv() {
    let both: Result<ExecRunReq, _> = serde_json::from_str(r#"{"cmd":"ls","argv":["ls"]}"#);
    assert!(both.is_ok()); // shape parses; the handler rejects it
    let neither: Result<ExecRunReq, _> = serde_json::from_str(r#"{"timeout_s":5}"#);
    assert!(neither.is_ok());
    let cmd: ExecRunReq = serde_json::from_str(r#"{"cmd":"ls","timeout_s":5}"#).unwrap();
    assert_eq!(cmd.timeout_s, 5);
    assert_eq!(cmd.out_cap, 8500);
    assert_eq!(cmd.err_cap, 600);
  }
}
