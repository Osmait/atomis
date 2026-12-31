//! A reader of TOML for the manifests of Cargo and uv: enough to know what
//! is declared, with comments, quoted keys, arrays over several lines and
//! inline tables read as what they are. It checks no more than that: a key
//! that is there twice, or a number that is not one, is for the tools to
//! refuse.
//!
//! The manifest can be anything, for the program can write it. So this takes
//! time in proportion to the text, keeps no copy of the keys above a value,
//! and does not go deeper than [`DEPTH`].

/// How deep arrays, tables and dotted keys go before it is not a manifest.
const DEPTH: usize = 32;

#[derive(Debug, PartialEq, Eq)]
pub enum Value {
    Text(String),
    List(Vec<Value>),
    /// A table, inline or with a header. What is in it is visited on its own.
    Table,
    /// A number, a boolean, a date.
    Other,
}

/// Calls `visit` with the full path and the value of each key, in order.
/// After a mistake in the text nothing more is visited: what comes next
/// could be read as something that it is not. Says whether it read it all.
pub fn read(text: &str, visit: &mut dyn FnMut(&[String], &Value)) -> bool {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    Reader { text, at: 0, path: Vec::new(), visit }.document().is_some()
}

struct Reader<'a> {
    text: &'a str,
    at: usize,
    /// The keys down to where the reader is.
    path: Vec<String>,
    visit: &'a mut dyn FnMut(&[String], &Value),
}

/// None is a mistake in the text.
impl Reader<'_> {
    fn document(&mut self) -> Option<()> {
        loop {
            self.skip_lines();
            match self.peek() {
                None => return Some(()),
                Some(b'[') => {
                    let list = self.take("[[");
                    if !list {
                        self.expect("[")?;
                    }
                    self.path.clear();
                    self.keys()?;
                    if list {
                        // One of many: no path of a table is this one.
                        self.path.push(String::new());
                    }
                    self.expect(if list { "]]" } else { "]" })?;
                    (self.visit)(&self.path, &Value::Table);
                }
                Some(_) => self.pair()?,
            }
            self.skip_spaces();
            self.skip_comment();
            if !matches!(self.peek(), None | Some(b'\n' | b'\r')) {
                return None;
            }
        }
    }

    /// `a.b = value`, visited under the path that is there.
    fn pair(&mut self) -> Option<()> {
        let above = self.path.len();
        self.keys()?;
        self.expect("=")?;
        self.skip_spaces();
        self.value(true)?;
        self.path.truncate(above);
        Some(())
    }

    /// The parts of a dotted key, added to the path.
    fn keys(&mut self) -> Option<()> {
        loop {
            if self.path.len() >= DEPTH {
                return None;
            }
            self.skip_spaces();
            let key = match self.peek()? {
                b'"' => self.basic_string()?,
                b'\'' => self.literal_string()?,
                _ => {
                    let bare = |byte: &u8| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_');
                    let length = self.text.as_bytes()[self.at..].iter().take_while(|byte| bare(byte)).count();
                    if length == 0 {
                        return None;
                    }
                    self.at += length;
                    self.text[self.at - length..self.at].to_string()
                }
            };
            self.path.push(key);
            self.skip_spaces();
            if !self.take(".") {
                return Some(());
            }
        }
    }

    /// Reads a value. `seen`: it is the value of the path, and is visited;
    /// what is inside of an array has no path.
    fn value(&mut self, seen: bool) -> Option<Value> {
        let value = match self.peek()? {
            b'"' if self.take("\"\"\"") => Value::Text(self.long_string("\"\"\"", true)?),
            b'"' => Value::Text(self.basic_string()?),
            b'\'' if self.take("'''") => Value::Text(self.long_string("'''", false)?),
            b'\'' => Value::Text(self.literal_string()?),
            b'[' => Value::List(self.list()?),
            b'{' => {
                self.table(seen)?;
                return Some(Value::Table);
            }
            _ => {
                let rest = &self.text[self.at..];
                let length = rest.find([',', ']', '}', '#', '\n', '\r']).unwrap_or(rest.len());
                if rest[..length].trim().is_empty() {
                    return None;
                }
                self.at += length;
                Value::Other
            }
        };
        if seen {
            (self.visit)(&self.path, &value);
        }
        Some(value)
    }

    fn list(&mut self) -> Option<Vec<Value>> {
        self.expect("[")?;
        // The path is as deep as the arrays are, so one limit is for both.
        if self.path.len() >= DEPTH {
            return None;
        }
        self.path.push(String::new());
        let mut values = Vec::new();
        loop {
            self.skip_lines();
            if self.take("]") {
                break;
            }
            values.push(self.value(false)?);
            self.skip_lines();
            if !self.take(",") {
                self.expect("]")?;
                break;
            }
        }
        self.path.pop();
        Some(values)
    }

    fn table(&mut self, seen: bool) -> Option<()> {
        self.expect("{")?;
        if seen {
            (self.visit)(&self.path, &Value::Table);
        }
        loop {
            self.skip_lines();
            if self.take("}") {
                return Some(());
            }
            let above = self.path.len();
            self.keys()?;
            self.expect("=")?;
            self.skip_spaces();
            self.value(seen)?;
            self.path.truncate(above);
            self.skip_lines();
            if !self.take(",") {
                return self.expect("}");
            }
        }
    }

    /// `'as it is'`, on one line.
    fn literal_string(&mut self) -> Option<String> {
        self.expect("'")?;
        let rest = &self.text[self.at..];
        let length = rest.find(['\'', '\n'])?;
        if rest.as_bytes()[length] == b'\n' {
            return None;
        }
        self.at += length + 1;
        Some(rest[..length].to_string())
    }

    /// `"with \n"`, on one line.
    fn basic_string(&mut self) -> Option<String> {
        self.expect("\"")?;
        let mut text = String::new();
        loop {
            let rest = &self.text[self.at..];
            let length = rest.find(['"', '\\', '\n'])?;
            text.push_str(&rest[..length]);
            self.at += length;
            match rest.as_bytes()[length] {
                b'"' => {
                    self.at += 1;
                    return Some(text);
                }
                b'\\' => text.push(self.escape()?),
                _ => return None,
            }
        }
    }

    /// The rest of a string over several lines, after its opening quotes.
    fn long_string(&mut self, quotes: &str, escapes: bool) -> Option<String> {
        // A new line right after the quotes is not part of it.
        if !self.take("\r\n") {
            self.take("\n");
        }
        let mut text = String::new();
        loop {
            let rest = &self.text[self.at..];
            let length = rest.find([quotes.chars().next()?, '\\'])?;
            text.push_str(&rest[..length]);
            self.at += length;
            if self.take(quotes) {
                // It may end with one or two quotes of its own.
                while self.take(&quotes[..1]) {
                    text.push_str(&quotes[..1]);
                }
                return Some(text);
            }
            if escapes && self.peek() == Some(b'\\') {
                let after = &self.text[self.at + 1..];
                let next = after.trim_start_matches([' ', '\t']);
                if next.starts_with(['\n', '\r']) {
                    self.at = self.text.len() - next.trim_start_matches([' ', '\t', '\r', '\n']).len();
                } else {
                    text.push(self.escape()?);
                }
            } else {
                text.push(char::from(self.peek()?));
                self.at += 1;
            }
        }
    }

    fn escape(&mut self) -> Option<char> {
        self.expect("\\")?;
        let kind = self.peek()?;
        self.at += 1;
        let digits = match kind {
            b'b' => return Some('\u{8}'),
            b't' => return Some('\t'),
            b'n' => return Some('\n'),
            b'f' => return Some('\u{c}'),
            b'r' => return Some('\r'),
            b'e' => return Some('\u{1b}'),
            b'"' | b'\\' => return Some(char::from(kind)),
            b'x' => 2,
            b'u' => 4,
            b'U' => 8,
            _ => return None,
        };
        let hex = self.text.get(self.at..self.at + digits)?;
        self.at += digits;
        if !hex.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            return None;
        }
        char::from_u32(u32::from_str_radix(hex, 16).ok()?)
    }

    fn peek(&self) -> Option<u8> {
        self.text.as_bytes().get(self.at).copied()
    }

    fn take(&mut self, token: &str) -> bool {
        let there = self.text.as_bytes()[self.at..].starts_with(token.as_bytes());
        if there {
            self.at += token.len();
        }
        there
    }

    fn expect(&mut self, token: &str) -> Option<()> {
        self.skip_spaces();
        self.take(token).then_some(())
    }

    fn skip_spaces(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\t')) {
            self.at += 1;
        }
    }

    fn skip_comment(&mut self) {
        if self.peek() == Some(b'#') {
            let rest = &self.text[self.at..];
            self.at += rest.find('\n').unwrap_or(rest.len());
        }
    }

    /// Spaces, ends of lines and comments.
    fn skip_lines(&mut self) {
        while let Some(byte) = self.peek() {
            match byte {
                b' ' | b'\t' | b'\r' | b'\n' => self.at += 1,
                b'#' => self.skip_comment(),
                _ => return,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Each key as `a/b = value`.
    fn seen(text: &str) -> Vec<String> {
        let mut seen = Vec::new();
        read(text, &mut |path, value| seen.push(format!("{} = {value:?}", path.join("/"))));
        seen
    }

    #[test]
    fn a_comment_is_a_comment_and_a_hash_in_a_string_is_text() {
        assert_eq!(
            seen("# a = 1\n[t] # [u]\na = 'x#y' # b = 2\nl = [ # one\n  \"#]\", # two ]\n  1,\n] # three\nc = 3#4\n"),
            [
                "t = Table",
                "t/a = Text(\"x#y\")",
                "t/l = List([Text(\"#]\"), Other])",
                "t/c = Other",
            ]
        );
    }

    #[test]
    fn a_key_is_the_same_however_it_is_written() {
        for text in [
            "[a.b]\nc = 'v'",
            "[ a . \"b\" ]\n'c' = \"v\"",
            "a.b.c = \"\\u0076\"",
            "a = { b = { c = \"v\" } }",
            "[a]\nb = { \"c\" = '''\nv''', }",
            "\u{feff}[\"\\x61\"]\r\nb.c = \"\"\"\\\r\n   v\"\"\"\r\n",
        ] {
            assert_eq!(seen(text).last().map(String::as_str), Some("a/b/c = Text(\"v\")"), "{text}");
        }
    }

    #[test]
    fn the_strings_of_toml_are_read() {
        let text = |toml: &str| {
            let mut found = None;
            read(&format!("a = {toml}\nend = 1"), &mut |path, value| {
                if let (["a"], Value::Text(text)) = (&path.iter().map(String::as_str).collect::<Vec<_>>()[..], value) {
                    found = Some(text.clone());
                }
            });
            found
        };
        assert_eq!(text(r#""a \"b\" \\ \t é""#).as_deref(), Some("a \"b\" \\ \t é"));
        assert_eq!(text(r"'a\b'").as_deref(), Some(r"a\b"));
        assert_eq!(text("\"\"\"one \"two\" \\\\ é\"\"\"").as_deref(), Some("one \"two\" \\ é"));
        assert_eq!(text("'''a'b\\'''").as_deref(), Some("a'b\\"));
        assert_eq!(text("\"\"\"a\"\"\"\"").as_deref(), Some("a\""));
        assert_eq!(text("\"\"").as_deref(), Some(""));
        for wrong in ["\"a", "\"a\nb\"", "'a\n'", "\"\\q\"", "\"\\u12\"", "\"\\ud800\"", "\"\\u+123\"", "\"\"\"a", "\"\\"] {
            assert_eq!(text(wrong), None, "{wrong}");
        }
    }

    #[test]
    fn nothing_is_read_after_a_mistake() {
        for wrong in ["b c = 1", "b", "[t", "b = ", "b = ['1' 2]", "b = 1 2]\n]", "b = {c = 1", "= 1", "[t] x", "b = 'x' y"] {
            let text = format!("a = 1\n{wrong}\nz = 1\n");
            let seen = seen(&text);
            assert_eq!(seen[0], "a = Other");
            assert!(seen.iter().all(|line| !line.contains('z')), "{wrong}: {seen:?}");
        }
    }

    #[test]
    fn a_text_made_to_hurt_is_read_quickly_or_not_at_all() {
        let long = "k".repeat(500_000);
        let many = "a = 1\n".repeat(100_000);
        for text in [
            "[".repeat(1_000_000),
            format!("a = {}", "[".repeat(1_000_000)),
            format!("a = {}", "{b=".repeat(300_000)),
            "a.".repeat(1_000_000),
            // Many keys under a long one.
            format!("[{long}]\n{many}"),
            format!("\"{long}\" = {{ {} }}", "a = 1, ".repeat(100_000)),
            format!("a = \"\"\"{}", "\"".repeat(1_000_000)),
            format!("a = \"\"\"{}", "\\\n".repeat(500_000)),
        ] {
            let started = crate::util::thread_time();
            let mut count = 0;
            read(&text, &mut |_, _| count += 1);
            assert!(crate::util::thread_time() - started < std::time::Duration::from_secs(5), "{} keys of {:.20}", count, text);
        }
    }
}
