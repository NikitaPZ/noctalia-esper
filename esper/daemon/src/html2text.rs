//! In-process HTML -> text extraction for /fetch. Replaces the plugin's
//! html2text.py child (the old stage-5a "one extractor, both tiers" rule): with
//! the direct transport gone there is no second tier to stay byte-identical
//! with, so this keeps the OBSERVABLE semantics of the python script:
//!   - SKIP tags drop their whole subtree (nested skip counting),
//!   - BREAK tags emit a newline on enter and on leave (a void <br> therefore
//!     emits two, exactly like html.parser's startendtag default),
//!   - <title> is collected separately and written as a "TITLE: " first line,
//!   - character references are decoded by the html5ever parser (the python
//!     side used convert_charrefs=True),
//!   - horizontal whitespace runs collapse to one space, runs containing two
//!     or more newlines collapse to one newline, then trim.
//! The caller caps the SOURCE (400k chars, like the script's read(400000)) and
//! applies the char cap to the result via truncate_chars, like the daemon did
//! on the script's output file.

use scraper::{Html, Node};

const SKIP: &[&str] = &["script", "style", "noscript", "svg", "template"];
const BREAK: &[&str] = &[
  "p", "div", "br", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "section", "article",
  "blockquote", "ul", "ol", "table", "header", "footer",
];

pub const SOURCE_CHAR_CAP: usize = 400_000;

struct Walk {
  out: String,
  title: String,
  skip: usize,
  in_title: bool,
}

impl Walk {
  fn text(&mut self, data: &str) {
    if self.in_title {
      self.title.push_str(data);
    } else if self.skip == 0 {
      self.out.push_str(data);
    }
  }
}

fn walk(node: ego_tree::NodeRef<'_, Node>, w: &mut Walk) {
  if let Node::Text(t) = node.value() {
    w.text(&t.text);
    return;
  }
  let mut break_nl = false;
  let mut skip_inc = false;
  let mut title_inc = false;
  if let Node::Element(el) = node.value() {
    let tag: &str = &el.name.local;
    if tag == "title" {
      w.in_title = true;
      title_inc = true;
    } else if SKIP.contains(&tag) {
      w.skip += 1;
      skip_inc = true;
    } else if BREAK.contains(&tag) {
      w.out.push('\n');
      break_nl = true;
    }
  }
  for child in node.children() {
    walk(child, w);
  }
  if break_nl {
    w.out.push('\n');
  }
  if skip_inc {
    w.skip -= 1;
  }
  if title_inc {
    w.in_title = false;
  }
}

// re.sub(r"[^\S\n]+", " ", s): every whitespace run that contains no newline
// becomes a single space (leading/trailing runs included; the final trim eats
// the trailing one, as in python's strip()).
fn collapse_horizontal(s: &str) -> String {
  let mut out = String::with_capacity(s.len());
  let mut pending_space = false;
  for c in s.chars() {
    if c.is_whitespace() && c != '\n' {
      pending_space = true;
    } else {
      if pending_space {
        out.push(' ');
        pending_space = false;
      }
      out.push(c);
    }
  }
  if pending_space {
    out.push(' ');
  }
  out
}

// re.sub(r"\n\s*\n+", "\n", s) on the already horizontally-collapsed text: a
// maximal whitespace run is squashed to one newline iff it contains at least
// two newlines, otherwise it is emitted unchanged.
fn collapse_newlines(s: &str) -> String {
  let chars: Vec<char> = s.chars().collect();
  let mut out = String::with_capacity(s.len());
  let mut i = 0;
  while i < chars.len() {
    if chars[i] == '\n' {
      let mut j = i;
      let mut nl = 0;
      while j < chars.len() && chars[j].is_whitespace() {
        if chars[j] == '\n' {
          nl += 1;
        }
        j += 1;
      }
      if nl >= 2 {
        out.push('\n');
      } else {
        for k in i..j {
          out.push(chars[k]);
        }
      }
      i = j;
    } else {
      out.push(chars[i]);
      i += 1;
    }
  }
  out
}

// Body -> the text file content the old html2text.py wrote (TITLE line + body
// text), uncapped: the caller applies truncate_chars.
pub fn extract(src: &str) -> String {
  let doc = Html::parse_document(src);
  let mut w = Walk {
    out: String::new(),
    title: String::new(),
    skip: 0,
    in_title: false,
  };
  for child in doc.tree.root().children() {
    walk(child, &mut w);
  }
  let body = collapse_newlines(&collapse_horizontal(&w.out));
  let body = body.trim();
  let title = w.title.split_whitespace().collect::<Vec<_>>().join(" ");
  if title.is_empty() {
    body.to_string()
  } else {
    format!("TITLE: {}\n{}", title, body)
  }
}

#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn skips_script_and_style() {
    let out = extract("<html><head><style>body{color:red}</style><script>var x=1;</script><title>T</title></head><body><p>hello</p></body></html>");
    assert!(out.starts_with("TITLE: T\n"));
    assert!(out.contains("hello"));
    assert!(!out.contains("color:red"));
    assert!(!out.contains("var x"));
  }

  #[test]
  fn break_tags_become_newlines_and_whitespace_collapses() {
    let out = extract("<p>one</p><p>two   spaced</p><div>a<br>b</div>");
    // <br> is a void BREAK element: enter+leave -> two newlines, squashed to one
    assert!(out.contains("one\ntwo spaced"));
    assert!(out.contains("a\nb"));
    assert!(!out.contains("   "));
  }

  #[test]
  fn entities_are_decoded() {
    let out = extract("<p>fish &amp; chips &lt;3</p>");
    assert!(out.contains("fish & chips <3"));
  }

  #[test]
  fn title_only_page_still_degrades_to_title() {
    let out = extract("<html><head><title>Only Title</title><script>render()</script></head><body></body></html>");
    assert_eq!(out, "TITLE: Only Title\n");
  }

  #[test]
  fn blank_runs_squash_to_one_newline() {
    let out = extract("<p>a</p>\n\n   \n<p>b</p>");
    assert!(out.contains("a\nb"));
  }
}
