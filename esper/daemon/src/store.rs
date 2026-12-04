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
  time_col: String,
  #[serde(default)]
  key: String,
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

fn insert_rows(con: &Connection, table: &str, cols: &[String], rows: &[Value]) -> Result<usize, String> {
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
    let params: Vec<rusqlite::types::Value> = cols
      .iter()
      .map(|c| {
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

pub async fn handle(store: &Store, raw: &[u8]) -> Response {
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
  if !matches!(mode, "dump" | "sync" | "import" | "upsert" | "delete" | "prune") {
    return bad("bad mode");
  }
  let cols = req.cols.clone();
  let table = req.table.clone();
  let res = run_op(store, &req, mode, &table, &cols);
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
      let mut sql = format!("SELECT {} FROM {}", cols.iter().map(|c| q(c)).collect::<Vec<_>>().join(","), q(table));
      if !req.order.is_empty() && cols.contains(&req.order) {
        sql += &format!(" ORDER BY {} DESC", q(&req.order));
      }
      let mut stmt = con.prepare(&sql).map_err(|e| e.to_string())?;
      let col_names: Vec<String> = cols.to_vec();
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
      let n = if mode == "sync" {
        con.execute(&format!("DELETE FROM {}", q(table)), [])
          .map_err(|e| e.to_string())?;
        insert_rows(con, table, cols, &rows)?
      } else {
        insert_rows(con, table, cols, &rows)?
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
}
