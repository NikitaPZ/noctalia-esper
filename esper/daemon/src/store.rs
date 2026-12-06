//! POST /store/run - the plugin's sqlite store, daemon-side. Replaces the
//! python3 bridge in store.luau: the daemon opens the SAME db files
//! (memory.db, search.db) in the plugin data dir with rusqlite, so the engine
//! changes and the files do not - no data migration. Semantics mirror the old
//! PY_BRIDGE exactly: first column is the TEXT primary key, all columns TEXT,
//! missing columns are added with ALTER TABLE (never touching existing ones),
//! a column named "emb" is JSON-encoded on write and decoded on dump, and the
//! modes are dump / sync / import / upsert / delete / prune. Write payloads
//! arrive as a BARE FILE NAME in the data dir root (the plugin writes them
//! there, as before) - the daemon reads the file, so no bulk data crosses the
//! loopback socket in the request.
//!
//! Every identifier is validated (ASCII identifier charset) before it is
//! quoted, and db/payload are validated as bare names, so a caller cannot
//! inject SQL or traverse paths.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use rusqlite::Connection;
use serde::Deserialize;
use serde_json::{json, Map, Value};

use crate::{cosine_similarity, embed_post, target_is_allowed, AppState};

pub struct Store {
  // <plugin data dir> root: db files and payload files live here
  dir: PathBuf,
  // one connection per db file name, opened lazily
  dbs: Mutex<HashMap<String, Connection>>,
}

impl Store {
  pub fn new(dir: PathBuf) -> Store {
    Store {
      dir,
      dbs: Mutex::new(HashMap::new()),
    }
  }

  /// Open-or-get one db connection under the held dbs lock.
  fn conn<'m>(&'m self, map: &'m mut HashMap<String, Connection>, db: &str) -> Result<&'m mut Connection, String> {
    if !map.contains_key(db) {
      map.insert(db.to_string(), Connection::open(self.dir.join(db)).map_err(|e| format!("open {db}: {e}"))?);
    }
    map.get_mut(db).ok_or_else(|| "no conn".to_string())
  }
}

#[derive(Deserialize)]
struct StoreReq {
  db: String,
  table: String,
  // an empty Lua table encodes as "{}" on the wire - accepted as an empty list
  #[serde(default, deserialize_with = "crate::de_luau_vec")]
  cols: Vec<String>,
  mode: String,
  #[serde(default)]
  payload: String,
  #[serde(default)]
  order: String,
  #[serde(default)]
  ttl: u64,
  #[serde(default)]
  cap: u64,
  #[serde(default)]
  key: String,
  #[serde(default)]
  time_col: String,
  // PROTOCOL 19: vectors never cross to the plugin again. `no_emb` omits the
  // emb column from a dump (text-only boot load); `keep_emb` preserves each
  // existing row's vector across a sync when the content is unchanged, so the
  // plugin can full-sync without carrying vectors. `embed_missing` +
  // `recall` (with query/embed_url/embed_model) move the embeddings calls and
  // the hybrid scoring daemon-side.
  #[serde(default)]
  no_emb: bool,
  #[serde(default)]
  keep_emb: bool,
  #[serde(default)]
  query: String,
  #[serde(default)]
  embed_url: String,
  #[serde(default)]
  embed_model: String,
  #[serde(default)]
  threshold: f64,
  #[serde(default)]
  k: usize,
}

fn ident_ok(s: &str) -> bool {
  !s.is_empty()
    && s.len() <= 64
    && s.chars().next().map_or(false, |c| c.is_ascii_alphabetic() || c == '_')
    && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
}

// a bare name in the data dir root: no separator, no traversal, no dot-leading
fn bare_ok(s: &str) -> bool {
  !s.is_empty() && s.len() <= 128 && !s.starts_with('.') && !s.contains("..") && !s.contains('/')
}

// safe to interpolate after ident_ok: the charset excludes the quote char
fn q(s: &str) -> String {
  format!("\"{}\"", s)
}

fn bad(msg: &str) -> Response {
  (StatusCode::BAD_REQUEST, json!({"error": msg}).to_string()).into_response()
}

fn err(msg: String) -> Response {
  (StatusCode::INTERNAL_SERVER_ERROR, json!({"error": msg}).to_string()).into_response()
}

// the bridge's val(): objects/arrays become compact JSON text, everything else
// is stored as its text form (the columns are TEXT, matching the python side)
fn val(v: &Value) -> Value {
  match v {
    Value::Array(_) | Value::Object(_) => Value::String(v.to_string()),
    Value::String(s) => Value::String(s.clone()),
    Value::Null => Value::Null,
    other => Value::String(other.to_string()),
  }
}

// Connections live behind the map's std Mutex: one lock per db file for the
// whole operation, so rusqlite's !Sync Connection never needs its own lock.
fn ensure_table(con: &Connection, table: &str, cols: &[String]) -> Result<(), String> {
  let def = format!(
    "CREATE TABLE IF NOT EXISTS {}({} TEXT PRIMARY KEY{})",
    q(table),
    q(&cols[0]),
    cols[1..]
      .iter()
      .map(|c| format!(",{} TEXT", q(c)))
      .collect::<String>()
  );
  con.execute(&def, []).map_err(|e| e.to_string())?;
  let mut existing: Vec<String> = Vec::new();
  {
    let mut stmt = con
      .prepare(&format!("PRAGMA table_info({})", q(table)))
      .map_err(|e| e.to_string())?;
    let rows = stmt
      .query_map([], |r| r.get::<_, String>(1))
      .map_err(|e| e.to_string())?;
    for r in rows {
      existing.push(r.map_err(|e| e.to_string())?);
    }
  }
  for c in cols {
    if !existing.contains(c) {
      con.execute(&format!("ALTER TABLE {} ADD COLUMN {} TEXT", q(table), q(c)), [])
        .map_err(|e| e.to_string())?;
    }
  }
  Ok(())
}

fn insert_rows(
  con: &Connection,
  table: &str,
  cols: &[String],
  rows: &[Value],
  carry: Option<&HashMap<String, (String, String)>>,
) -> Result<usize, String> {
  let ph = cols
    .iter()
    .map(|_| "?")
    .collect::<Vec<_>>()
    .join(",");
  let sql = format!("INSERT OR REPLACE INTO {} VALUES({})", q(table), ph);
  let mut n = 0;
  for r in rows {
    let obj = match r.as_object() {
      Some(o) => o,
      None => return Err("row is not an object".to_string()),
    };
    // carry: a keep_emb sync omits the vector column, so the daemon re-attaches
    // the EXISTING vector when the row's content did not change (a changed
    // content must NOT inherit a stale vector - it gets re-embedded)
    let pk_carry = carry.and_then(|map| {
      // val() JSON-encodes arrays, so an incoming vector arrives as String
      let pk_str = match val(obj.get(&cols[0]).unwrap_or(&Value::Null)) {
        Value::String(s) => Some(s),
        _ => None,
      };
      let content_str = match val(obj.get("content").unwrap_or(&Value::Null)) {
        Value::String(s) => Some(s),
        _ => None,
      };
      let has_emb = matches!(val(obj.get("emb").unwrap_or(&Value::Null)), Value::String(_));
      if has_emb {
        return None;
      }
      let (old_content, emb_json) = map.get(&pk_str?)?;
      (old_content == &content_str?).then(|| emb_json.clone())
    });
    let params: Vec<rusqlite::types::Value> = cols
      .iter()
      .map(|c| {
        if c == "emb" {
          if let Some(emb_json) = &pk_carry {
            return rusqlite::types::Value::Text(emb_json.clone());
          }
        }
        let v = val(obj.get(c).unwrap_or(&Value::Null));
        match v {
          Value::String(s) => rusqlite::types::Value::Text(s),
          Value::Null => rusqlite::types::Value::Null,
          other => rusqlite::types::Value::Text(other.to_string()),
        }
      })
      .collect();
    con.execute(&sql, rusqlite::params_from_iter(params.iter()))
      .map_err(|e| e.to_string())?;
    n += 1;
  }
  Ok(n)
}

pub async fn handle(state: &AppState, raw: &[u8]) -> Response {
  let store = &state.store;
  let req: StoreReq = match serde_json::from_slice(raw) {
    Ok(r) => r,
    Err(_) => return bad("store body is not JSON"),
  };
  if !bare_ok(&req.db) || !ident_ok(&req.table) || req.cols.is_empty() || req.cols.len() > 64 {
    return bad("bad db/table/cols");
  }
  for c in &req.cols {
    if !ident_ok(c) {
      return bad("bad column name");
    }
  }
  if !req.order.is_empty() && !ident_ok(&req.order) {
    return bad("bad order column");
  }
  if !req.time_col.is_empty() && !ident_ok(&req.time_col) {
    return bad("bad time column");
  }
  if !req.payload.is_empty() && !bare_ok(&req.payload) {
    return bad("bad payload name");
  }
  let mode = req.mode.as_str();
  if !matches!(mode, "dump" | "sync" | "import" | "upsert" | "delete" | "prune" | "embed_missing" | "recall") {
    return bad("bad mode");
  }
  // the two PROTOCOL 19 modes need a vector column and an embeddings endpoint
  if matches!(mode, "embed_missing" | "recall") {
    if !req.cols.iter().any(|c| c == "emb") {
      return bad("mode needs an emb column");
    }
    if !matches!(mode, "recall") && !req.cols.iter().any(|c| c == "content") {
      return bad("embed_missing needs a content column");
    }
    if req.embed_model.is_empty() || req.embed_model.len() > 128 {
      return bad("bad embed model");
    }
    let Ok(url) = reqwest::Url::parse(&req.embed_url) else {
      return bad("bad embed url");
    };
    if url.scheme() != "https" || !target_is_allowed(&url) {
      return bad("bad embed url");
    }
  }
  if mode == "recall" {
    let query = req.query.trim();
    if query.is_empty() || query.len() > 300 {
      return bad("bad recall query");
    }
    if req.k == 0 || req.k > 20 {
      return bad("bad recall k");
    }
    if !(-1.0..=1.0).contains(&req.threshold) {
      return bad("bad recall threshold");
    }
  }
  let cols = req.cols.clone();
  let table = req.table.clone();
  let res = match mode {
    "embed_missing" => embed_missing_op(state, &req, &table, &cols).await,
    "recall" => Err("disabled".to_string()),
    _ => run_op(store, &req, mode, &table, &cols),
  };
  match res {
    Ok((status, body, ct)) => {
      let mut resp = (StatusCode::from_u16(status).unwrap_or(StatusCode::OK), body).into_response();
      resp.headers_mut().insert(
        axum::http::header::CONTENT_TYPE,
        axum::http::HeaderValue::from_str(ct).unwrap(),
      );
      resp
    }
    Err(e) => err(e),
  }
}

// (status, body, content-type)
fn run_op(
  store: &Store,
  req: &StoreReq,
  mode: &str,
  table: &str,
  cols: &[String],
) -> Result<(u16, String, &'static str), String> {
  let db = req.db.clone();
  let mut map = store.dbs.lock().map_err(|e| e.to_string())?;
  if !map.contains_key(&db) {
    map.insert(db.clone(), Connection::open(store.dir.join(&db)).map_err(|e| format!("open {}: {}", db, e))?);
  }
  let con = map.get_mut(&db).ok_or_else(|| "no conn".to_string())?;
  ensure_table(con, table, cols)?;

  match mode {
    "dump" => {
      // no_emb: the caller wants text rows only - vectors stay daemon-side
      let select_cols: Vec<String> = if req.no_emb {
        cols.iter().filter(|c| c.as_str() != "emb").cloned().collect()
      } else {
        cols.to_vec()
      };
      let mut sql = format!(
        "SELECT {} FROM {}",
        select_cols.iter().map(|c| q(c)).collect::<Vec<_>>().join(","),
        q(table)
      );
      if !req.order.is_empty() && select_cols.contains(&req.order) {
        sql += &format!(" ORDER BY {} DESC", q(&req.order));
      }
      let mut stmt = con.prepare(&sql).map_err(|e| e.to_string())?;
      let col_names: Vec<String> = select_cols.to_vec();
      let rows = stmt
        .query_map([], |r| {
          let mut vals = Vec::with_capacity(col_names.len());
          for i in 0..col_names.len() {
            // typed read: real dbs carry non-TEXT columns too (e.g. an INTEGER
            // updated_at from an older bridge), and the python dump emitted
            // those as JSON numbers, not strings
            vals.push(r.get::<_, rusqlite::types::Value>(i).ok());
          }
          Ok(vals)
        })
        .map_err(|e| e.to_string())?;
      let mut out = String::new();
      for row in rows {
        let vals = row.map_err(|e| e.to_string())?;
        let mut obj = Map::new();
        for (i, c) in col_names.iter().enumerate() {
          let v = match &vals[i] {
            None | Some(rusqlite::types::Value::Null) => Value::Null,
            Some(rusqlite::types::Value::Integer(n)) => json!(n),
            Some(rusqlite::types::Value::Real(f)) => json!(f),
            Some(rusqlite::types::Value::Blob(b)) => Value::String(String::from_utf8_lossy(b).into_owned()),
            Some(rusqlite::types::Value::Text(s)) => {
              if c == "emb" {
                serde_json::from_str(s).unwrap_or(Value::String(s.clone()))
              } else {
                Value::String(s.clone())
              }
            }
          };
          obj.insert(c.clone(), v);
        }
        out.push_str(&Value::Object(obj).to_string());
        out.push('\n');
      }
      Ok((200, out, "application/x-ndjson"))
    }
    "sync" | "import" | "upsert" => {
      let path = store.dir.join(&req.payload);
      let raw = std::fs::read(&path).map_err(|e| format!("payload read: {}", e))?;
      let parsed: Value = serde_json::from_slice(&raw).map_err(|e| format!("payload JSON: {}", e))?;
      let rows: Vec<Value> = match mode {
        "upsert" => vec![parsed],
        _ => match parsed.as_array() {
          Some(a) => a.clone(),
          None => return Err("payload is not an array".to_string()),
        },
      };
      // keep_emb: snapshot the current rows' (pk, content, emb) before the
      // replace, so a row whose content did not change keeps its vector
      let mut carry: HashMap<String, (String, String)> = HashMap::new();
      if req.keep_emb && mode == "sync" && cols.iter().any(|c| c == "emb") && cols.iter().any(|c| c == "content") {
        let sql = format!("SELECT {}, content, emb FROM {}", q(&cols[0]), q(table));
        if let Ok(mut stmt) = con.prepare(&sql) {
          let rows = stmt.query_map([], |r| {
            Ok((
              r.get::<_, String>(0).unwrap_or_default(),
              r.get::<_, Option<String>>(1).unwrap_or(None).unwrap_or_default(),
              r.get::<_, Option<String>>(2).unwrap_or(None),
            ))
          });
          if let Ok(rows) = rows {
            for r in rows.flatten() {
              let (pk, content, emb) = r;
              if let Some(emb) = emb {
                carry.insert(pk, (content, emb));
              }
            }
          }
        }
      }
      let n = if mode == "sync" {
        con.execute(&format!("DELETE FROM {}", q(table)), [])
          .map_err(|e| e.to_string())?;
        insert_rows(con, table, cols, &rows, Some(&carry))?
      } else {
        insert_rows(con, table, cols, &rows, None)?
      };
      // autocommit mode: every execute above already committed
      Ok((200, json!({"ok": true, "rows": n}).to_string(), "application/json"))
    }
    "delete" => {
      let n = con
        .execute(&format!("DELETE FROM {} WHERE {}=?", q(table), q(&cols[0])), [&req.key])
        .map_err(|e| e.to_string())?;
      Ok((200, json!({"ok": true, "rows": n}).to_string(), "application/json"))
    }
    "prune" => {
      let mut n = 0;
      if cols.contains(&req.time_col) && req.ttl > 0 {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
        let threshold = now.saturating_sub(req.ttl);
        // bind as text: the column is TEXT, same comparison the python bridge made
        n += con
          .execute(
            &format!("DELETE FROM {} WHERE {}<?", q(table), q(&req.time_col)),
            [threshold.to_string()],
          )
          .map_err(|e| e.to_string())?;
      }
      if cols.contains(&req.time_col) && req.cap > 0 {
        n += con
          .execute(
            &format!(
              "DELETE FROM {} WHERE {} IN (SELECT {} FROM {} ORDER BY {} DESC LIMIT -1 OFFSET ?)",
              q(table),
              q(&cols[0]),
              q(&cols[0]),
              q(table),
              q(&req.time_col)
            ),
            [req.cap.to_string()],
          )
          .map_err(|e| e.to_string())?;
      }
      Ok((200, json!({"ok": true, "rows": n}).to_string(), "application/json"))
    }
    _ => unreachable!(),
  }
}

// ===== PROTOCOL 19: hybrid retrieval, daemon-side =====
// Same math as the Luau implementation this replaces (BM25 k1=1.5 b=0.75, RRF
// k=60, cosine dense arm behind a threshold) - pinned by the unit tests below.

fn tokenize(s: &str) -> Vec<String> {
  let mut out = Vec::new();
  let mut cur = String::new();
  for c in s.to_lowercase().chars() {
    if c.is_ascii_alphanumeric() || c == '_' {
      cur.push(c);
    } else if !cur.is_empty() {
      out.push(std::mem::take(&mut cur));
    }
  }
  if !cur.is_empty() {
    out.push(cur);
  }
  out
}

/// BM25 score per doc (docs = token arrays), standard k1/b params.
fn bm25_scores(query: &str, docs: &[Vec<String>]) -> Vec<f64> {
  const K1: f64 = 1.5;
  const B: f64 = 0.75;
  let qterms = tokenize(query);
  let n = docs.len();
  let mut df: HashMap<&str, usize> = HashMap::new();
  let mut doc_len: Vec<usize> = Vec::with_capacity(n);
  let mut doc_tfs: Vec<HashMap<&str, usize>> = Vec::with_capacity(n);
  let mut avgdl = 0.0f64;
  for toks in docs {
    doc_len.push(toks.len());
    avgdl += toks.len() as f64;
    let mut tf: HashMap<&str, usize> = HashMap::new();
    for w in toks {
      *tf.entry(w.as_str()).or_insert(0) += 1;
    }
    for w in tf.keys() {
      *df.entry(w).or_insert(0) += 1;
    }
    doc_tfs.push(tf);
  }
  let avgdl = if n > 0 { avgdl / n as f64 } else { 1.0 };
  let mut scores = Vec::with_capacity(n);
  for i in 0..n {
    let mut s = 0.0f64;
    for qterm in &qterms {
      let d = df.get(qterm.as_str()).copied().unwrap_or(0);
      let tf = doc_tfs[i].get(qterm.as_str()).copied().unwrap_or(0) as f64;
      if d > 0 && tf > 0.0 {
        let idf = (1.0 + (n as f64 - d as f64 + 0.5) / (d as f64 + 0.5)).ln();
        s += idf * (tf * (K1 + 1.0)) / (tf + K1 * (1.0 - B + B * doc_len[i] as f64 / avgdl));
      }
    }
    scores.push(s);
  }
  scores
}

/// Reciprocal rank fusion over two rank maps (row index -> 1-based rank).
fn rrf_fuse(rank_a: &HashMap<usize, usize>, rank_b: &HashMap<usize, usize>, n: usize) -> Vec<(usize, f64)> {
  const RRF_K: f64 = 60.0;
  let mut fused: Vec<(usize, f64)> = Vec::new();
  for i in 0..n {
    let mut sc = 0.0f64;
    if let Some(r) = rank_a.get(&i) {
      sc += 1.0 / (RRF_K + *r as f64);
    }
    if let Some(r) = rank_b.get(&i) {
      sc += 1.0 / (RRF_K + *r as f64);
    }
    if sc > 0.0 {
      fused.push((i, sc));
    }
  }
  fused.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
  fused
}

// one embed_missing call re-embeds at most this many rows (one provider batch,
// so the request stays inside the plugin's watchdog)
const EMBED_MISSING_BATCH: usize = 16;

async fn embed_missing_op(
  state: &AppState,
  req: &StoreReq,
  table: &str,
  cols: &[String],
) -> Result<(u16, String, &'static str), String> {
  let url = reqwest::Url::parse(&req.embed_url).map_err(|_| "bad embed url".to_string())?;
  let host = url.host_str().unwrap_or_default().to_ascii_lowercase();
  // Everything between here and the embed await is inside this block so the
  // db lock and its Connection borrow are BOTH out of scope at the await -
  // a MutexGuard alive across an await makes the whole future !Send.
  let (missing, remaining_before): (Vec<(String, String)>, i64) = {
    let mut map = state.store.dbs.lock().map_err(|e| e.to_string())?;
    let con = state.store.conn(&mut map, &req.db)?;
    ensure_table(con, table, cols)?;
    let missing: Vec<(String, String)> = {
      let sql = format!("SELECT {}, content FROM {} WHERE emb IS NULL LIMIT {}", q(&cols[0]), q(table), EMBED_MISSING_BATCH);
      let mut stmt = con.prepare(&sql).map_err(|e| e.to_string())?;
      let rows = stmt
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1).unwrap_or_default())))
        .map_err(|e| e.to_string())?;
      rows.flatten().collect()
    };
    let remaining_before: i64 = con
      .query_row(&format!("SELECT COUNT(*) FROM {} WHERE emb IS NULL", q(table)), [], |r| r.get(0))
      .map_err(|e| e.to_string())?;
    (missing, remaining_before)
  };
  if missing.is_empty() {
    return Ok((200, json!({"ok": true, "embedded": 0, "remaining": remaining_before}).to_string(), "application/json"));
  }
  let texts: Vec<String> = missing.iter().map(|(k, c)| format!("{k}\n{c}")).collect();
  // the db lock died with the block above; embedding never holds it
  let vectors = match embed_post(state, &url, &host, &req.embed_model, &texts).await {
    Ok(v) => v,
    Err((code, detail)) => return Err(format!("embed: {}: {}", code, detail)),
  };
  let mut map = state.store.dbs.lock().map_err(|e| e.to_string())?;
  let con = state.store.conn(&mut map, &req.db)?;
  for ((pk, _), vector) in missing.iter().zip(vectors.iter()) {
    let emb_json = serde_json::to_string(vector).map_err(|e| e.to_string())?;
    con
      .execute(&format!("UPDATE {} SET emb=? WHERE {}=?", q(table), q(&cols[0])), [emb_json, pk.clone()])
      .map_err(|e| e.to_string())?;
  }
  let remaining: i64 = con
    .query_row(&format!("SELECT COUNT(*) FROM {} WHERE emb IS NULL", q(table)), [], |r| r.get(0))
    .map_err(|e| e.to_string())?;
  Ok((
    200,
    json!({"ok": true, "embedded": missing.len(), "remaining": remaining, "remaining_before": remaining_before}).to_string(),
    "application/json",
  ))
}

async fn recall_op(
  state: &AppState,
  req: &StoreReq,
  table: &str,
  cols: &[String],
) -> Result<(u16, String, &'static str), String> {
  let url = reqwest::Url::parse(&req.embed_url).map_err(|_| "bad embed url".to_string())?;
  let host = url.host_str().unwrap_or_default().to_ascii_lowercase();
  if !cols.iter().any(|c| c == "emb") {
    return Err("recall needs an emb column".to_string());
  }
  struct Row {
    fields: Vec<(String, Value)>,
    pk: String,
    content: String,
    emb: Option<Vec<f32>>,
  }
  // Rows load under the db lock; the guard drops with this block. emb is
  // parsed into the row and never emitted - vectors stay daemon-side.
  let rows = {
    let mut map = state.store.dbs.lock().map_err(|e| e.to_string())?;
    let con = state.store.conn(&mut map, &req.db)?;
    ensure_table(con, table, cols)?;
    let sql = format!("SELECT {} FROM {}", cols.iter().map(|c| q(c)).collect::<Vec<_>>().join(","), q(table));
    let mut stmt = con.prepare(&sql).map_err(|e| e.to_string())?;
    let mapped = stmt
      .query_map([], |r| {
        let mut fields = Vec::with_capacity(cols.len());
        let mut pk = String::new();
        let mut content = String::new();
        let mut emb: Option<Vec<f32>> = None;
        for (i, c) in cols.iter().enumerate() {
          let cell = r.get::<_, Option<String>>(i).unwrap_or(None);
          match c.as_str() {
            "emb" => emb = cell.as_ref().and_then(|text| serde_json::from_str::<Vec<f32>>(text).ok()),
            "content" => content = cell.clone().unwrap_or_default(),
            _ => {}
          }
          if i == 0 {
            pk = cell.clone().unwrap_or_default();
          }
          if c != "emb" {
            fields.push((c.clone(), cell.map(Value::String).unwrap_or(Value::Null)));
          }
        }
        Ok(Row { fields, pk, content, emb })
      })
      .map_err(|e| e.to_string())?;
    mapped.flatten().collect::<Vec<Row>>()
  };
  let n = rows.len();
  let mut dense_rank: HashMap<usize, usize> = HashMap::new();
  let mut bm25_rank: HashMap<usize, usize> = HashMap::new();
  // Embed the query outside the db lock (the guard dropped above). A failed
  // embedding leaves the dense arm empty: BM25 still answers, the same
  // degradation the plugin's own fallback ladder had.
  if let Ok(vectors) = embed_post(state, &url, &host, &req.embed_model, &[req.query.trim().to_string()]).await {
    let qv = &vectors[0];
    let mut dense: Vec<(usize, f64)> = Vec::new();
    for (i, row) in rows.iter().enumerate() {
      if let Some(emb) = &row.emb {
        let s = cosine_similarity(qv, emb);
        if s >= req.threshold {
          dense.push((i, s));
        }
      }
    }
    dense.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
    for (r, (i, _)) in dense.iter().enumerate() {
      dense_rank.insert(*i, r + 1);
    }
  }
  // BM25 always runs: the exact-key half needs no embeddings.
  let docs: Vec<Vec<String>> = rows.iter().map(|row| tokenize(&format!("{} {}", row.pk, row.content))).collect();
  let scores = bm25_scores(req.query.trim(), &docs);
  let mut b: Vec<(usize, f64)> = scores
    .iter()
    .enumerate()
    .filter(|(_, s)| **s > 0.0)
    .map(|(i, s)| (i, *s))
    .collect();
  b.sort_by(|a, b2| b2.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
  for (r, (i, _)) in b.iter().enumerate() {
    bm25_rank.insert(*i, r + 1);
  }
  let fused = rrf_fuse(&dense_rank, &bm25_rank, n);
  let out: Vec<Value> = fused
    .into_iter()
    .take(req.k)
    .map(|(i, score)| {
      let mut obj = serde_json::Map::new();
      for (c, v) in &rows[i].fields {
        obj.insert(c.clone(), v.clone());
      }
      obj.insert("score".to_string(), json!(score));
      Value::Object(obj)
    })
    .collect();
  Ok((200, Value::Array(out).to_string(), "application/json"))
}

#[cfg(test)]
mod tests {
  use super::*;

  fn test_store() -> (Store, PathBuf) {
    use std::sync::atomic::{AtomicU64, Ordering};
    static N: AtomicU64 = AtomicU64::new(0);
    // unique dir per test: cargo runs tests in threads sharing one process
    let dir = std::env::temp_dir().join(format!(
      "esper-store-test-{}-{}",
      std::process::id(),
      N.fetch_add(1, Ordering::SeqCst)
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    (Store::new(dir.clone()), dir)
  }

  fn req(db: &str, mode: &str, payload: &str) -> StoreReq {
    StoreReq {
      db: db.to_string(),
      table: "memories".to_string(),
      cols: vec!["key".to_string(), "content".to_string(), "updated_at".to_string(), "emb".to_string()],
      mode: mode.to_string(),
      payload: payload.to_string(),
      order: "updated_at".to_string(),
      ttl: 0,
      cap: 0,
      time_col: "updated_at".to_string(),
      key: String::new(),
      no_emb: false,
      keep_emb: false,
      query: String::new(),
      embed_url: String::new(),
      embed_model: String::new(),
      threshold: 0.0,
      k: 0,
    }
  }

  #[test]
  fn upsert_dump_and_emb_round_trip() {
    let (store, dir) = test_store();
    std::fs::write(
      dir.join("p.json"),
      r#"{"key":"k1","content":"hello","updated_at":100,"emb":[0.1,0.2]}"#,
    )
    .unwrap();
    let r = req("memory.db", "upsert", "p.json");
    let (status, body, _) = run_op(&store, &r, "upsert", "memories", &r.cols).unwrap();
    assert_eq!(status, 200);
    assert!(body.contains("\"rows\":1"));
    // dump: emb must come back DECODED, one JSON row per line, newest first
    let d = req("memory.db", "dump", "");
    let (status, body, ct) = run_op(&store, &d, "dump", "memories", &d.cols).unwrap();
    assert_eq!(status, 200);
    assert_eq!(ct, "application/x-ndjson");
    let row: Value = serde_json::from_str(body.trim()).unwrap();
    assert_eq!(row["key"], "k1");
    assert_eq!(row["emb"][0], json!(0.1));
  }

  #[test]
  fn dump_emits_integer_columns_as_numbers() {
    // a table whose time column is INTEGER (as an older bridge created it):
    // the dump must emit a JSON number, exactly like the python bridge did
    let (store, dir) = test_store();
    std::fs::write(dir.join("p.json"), r#"[{"key":"k","content":"c","updated_at":42,"emb":null}]"#).unwrap();
    let r = req("memory.db", "import", "p.json");
    run_op(&store, &r, "import", "memories", &r.cols).unwrap();
    {
      let mut map = store.dbs.lock().unwrap();
      let con = map.get_mut("memory.db").unwrap();
      con.execute("ALTER TABLE memories RENAME TO memories_old", []).unwrap();
      con.execute("CREATE TABLE memories(key TEXT PRIMARY KEY, content TEXT, updated_at INTEGER, emb TEXT)", []).unwrap();
      con.execute("INSERT INTO memories SELECT key, content, updated_at, emb FROM memories_old", []).unwrap();
      con.execute("DROP TABLE memories_old", []).unwrap();
    }
    let d = req("memory.db", "dump", "");
    let (_, body, _) = run_op(&store, &d, "dump", "memories", &d.cols).unwrap();
    let row: Value = serde_json::from_str(body.trim()).unwrap();
    assert_eq!(row["updated_at"], json!(42));
  }

  #[test]
  fn delete_and_prune_by_time_col() {
    let (store, dir) = test_store();
    std::fs::write(
      dir.join("p.json"),
      r#"[{"key":"old","content":"x","updated_at":1,"emb":null},{"key":"new","content":"y","updated_at":99999999999,"emb":null}]"#,
    )
    .unwrap();
    let r = req("memory.db", "import", "p.json");
    run_op(&store, &r, "import", "memories", &r.cols).unwrap();
    // prune with a ttl that only the "old" row fails
    let mut p = req("memory.db", "prune", "");
    p.ttl = 1000;
    let (_, body, _) = run_op(&store, &p, "prune", "memories", &p.cols).unwrap();
    assert!(body.contains("\"rows\":1"));
    // delete the survivor by primary key
    let mut d = req("memory.db", "delete", "");
    d.key = "new".to_string();
    let (_, body, _) = run_op(&store, &d, "delete", "memories", &d.cols).unwrap();
    assert!(body.contains("\"rows\":1"));
    let d = req("memory.db", "dump", "");
    let (_, body, _) = run_op(&store, &d, "dump", "memories", &d.cols).unwrap();
    assert_eq!(body.trim(), "");
  }

  #[test]
  fn identifiers_and_bare_names_are_validated() {
    assert!(ident_ok("memories"));
    assert!(ident_ok("_t1"));
    assert!(!ident_ok("a\"b"));
    assert!(!ident_ok("1abc"));
    assert!(!ident_ok("a;b"));
    assert!(bare_ok("memory.db"));
    assert!(!bare_ok("../memory.db"));
    assert!(!bare_ok(".hidden"));
    assert!(!bare_ok("a/b"));
  }

  #[test]
  fn an_empty_lua_table_decodes_as_empty_cols() {
    // noctalia.json.encode renders an empty Lua table as "{}"; the cols list
    // must still parse (as empty) instead of failing the whole body
    let req: StoreReq = serde_json::from_str(
      r#"{"db":"memory.db","table":"memories","cols":{},"mode":"dump"}"#,
    )
    .expect("\"cols\":{} must decode as an empty list");
    assert!(req.cols.is_empty());
    let req: StoreReq = serde_json::from_str(
      r#"{"db":"memory.db","table":"memories","cols":["key","content"],"mode":"dump"}"#,
    )
    .unwrap();
    assert_eq!(req.cols, vec!["key".to_string(), "content".to_string()]);
  }

    use super::*;

    #[test]
    fn tokenize_matches_luau_percent_w() {
        assert_eq!(tokenize("Hello, World_2 foo-bar"), vec!["hello", "world_2", "foo", "bar"]);
        assert_eq!(tokenize(""), Vec::<String>::new());
    }

    #[test]
    fn bm25_ranks_exact_key_match_first() {
    let docs = vec![
      tokenize("networking stack"),
      tokenize("networking stuff preferred shell"),
      tokenize("networking networking networking networking networking"),
    ];
    let scores = bm25_scores("networking", &docs);
    assert!(scores[0] > 0.0);
    assert!(scores[1] > 0.0);
    // keyword stuffing saturates: it must not dominate the exact-key match
    assert!(scores[2] < 2.0 * scores[0], "{} vs {}", scores[0], scores[2]);
    // a term absent from every doc scores zero everywhere
    assert_eq!(bm25_scores("missing", &docs), vec![0.0, 0.0, 0.0]);
  }

  fn rrf_fuses_and_sorts() {
        let mut a = HashMap::new();
        a.insert(0usize, 1usize);
        let mut b = HashMap::new();
        b.insert(0usize, 2usize);
        b.insert(1usize, 1usize);
        let fused = rrf_fuse(&a, &b, 3);
        // row 0 leads both arms -> first; row 1 second; row 2 absent
        assert_eq!(fused.len(), 2);
        assert_eq!(fused[0].0, 0);
        assert_eq!(fused[1].0, 1);
        assert!(fused[0].1 > fused[1].1);
    }

    #[test]
    fn keep_emb_sync_preserves_and_drops_correctly() {
    let (store, dir) = test_store();
    let cols = vec![
      "key".to_string(),
      "content".to_string(),
      "updated_at".to_string(),
      "emb".to_string(),
    ];
    // seed: two rows, both with vectors (emb stored as JSON text)
    std::fs::write(
      dir.join("seed.json"),
      r#"[
        {"key": "same", "content": "unchanged", "updated_at": "1", "emb": "[0.5]"},
        {"key": "edit", "content": "old", "updated_at": "2", "emb": "[0.9]"}
      ]"#,
    )
    .unwrap();
    run_op(&store, &req("m.db", "import", "seed.json"), "import", "memories", &cols).unwrap();

    // sync WITHOUT vectors: unchanged content keeps its vector, changed drops it
    std::fs::write(
      dir.join("sync.json"),
      r#"[{"key":"same","content":"unchanged","updated_at":"9"},{"key":"edit","content":"new","updated_at":"9"}]"#,
    )
    .unwrap();
    let mut r = req("m.db", "sync", "sync.json");
    r.keep_emb = true;
    let (_, body, _) = run_op(&store, &r, "sync", "memories", &cols).unwrap();
    assert!(body.contains("\"rows\":2"), "{}", body);

    let d2 = req("m.db", "dump", "");
    let (_, dumped, _) = run_op(&store, &d2, "dump", "memories", &cols).unwrap();
    let mut by_key: std::collections::HashMap<String, Value> = std::collections::HashMap::new();
    for line in dumped.lines() {
      if line.trim().is_empty() {
        continue;
      }
      let row: Value = serde_json::from_str(line).unwrap();
      by_key.insert(row["key"].as_str().unwrap().to_string(), row);
    }
    assert!(
      by_key["same"]["emb"].as_array().is_some(),
      "emb should survive a content-unchanged sync: {}",
      by_key["same"]
    );
    assert!(
      by_key["edit"]["emb"].is_null(),
      "changed row must not keep a stale vector: {}",
      by_key["edit"]
    );
  }
}
