//! Pure instrumentation logic: parses a Rust source with syn, records probe
//! insertion points for simple `let` bindings and source markers for direct
//! log-macro statements, then splices the calls into the ORIGINAL text so the
//! generated copy keeps every byte and the exact newline count of the input.
use proc_macro2::Span;
use syn::spanned::Spanned;
use syn::visit::Visit;

#[derive(Debug, Clone)]
pub struct Range {
    pub start_line: usize,
    pub start_column: usize,
    pub end_line: usize,
    pub end_column: usize,
    pub start_byte: usize,
    pub end_byte: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Mode {
    Auto,
    Manual,
}

#[derive(Debug, Clone)]
pub struct Probe {
    pub probe_id: String,
    pub name: String,
    pub supported: bool,
    pub reason: Option<&'static str>,
    pub range: Range,
    pub insertion_byte: Option<usize>,
    pub mode: Mode,
}

#[derive(Debug, Clone)]
pub struct ParseDiagnostic {
    pub message: String,
    pub line: usize,
    pub column: usize,
}

#[derive(Debug)]
pub struct Output {
    pub generated: Option<String>,
    pub probes: Vec<Probe>,
    pub parse_diagnostics: Vec<ParseDiagnostic>,
}

const LOG_MACROS: [&str; 5] = ["println", "print", "eprintln", "eprint", "dbg"];
const STDERR_MACROS: [&str; 3] = ["eprintln", "eprint", "dbg"];

fn fnv1a64(input: &str) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for byte in input.bytes() {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

fn probe_id(uri: &str, range: &Range, name: &str) -> String {
    let key = format!(
        "rustlive-v1|{uri}|{}-{}|{name}",
        range.start_byte, range.end_byte
    );
    format!("{:016x}{:016x}", fnv1a64(&key), fnv1a64(&format!("{key}|2")))
}

fn span_range(span: Span) -> Range {
    let bytes = span.byte_range();
    let start = span.start();
    let end = span.end();
    Range {
        start_line: start.line,
        start_column: start.column + 1,
        end_line: end.line,
        end_column: end.column + 1,
        start_byte: bytes.start,
        end_byte: bytes.end,
    }
}

#[derive(Clone)]
struct LoopMeta {
    line: usize,
    column: usize,
    variable: Option<String>,
    /// Where the preview of the loop variable is captured — the top of the
    /// body, before any statement can move the variable away.
    shadow: String,
    body_start: usize,
    used: bool,
}

struct Collector<'a> {
    /// The text being instrumented, for copying a statement's `#[cfg]`.
    source: &'a str,
    uri: &'a str,
    file_id: u32,
    auto_inspect: bool,
    manual_ids: &'a [String],
    probes: Vec<Probe>,
    insertions: Vec<(usize, String)>,
    /// `(start, end, text)`: source bytes `start..end` the text replaces.
    replacements: Vec<(usize, usize, String)>,
    /// Print macros the program may define or import itself (`macro_rules! println`),
    /// which a rewritten call would bypass.
    own_macros: Vec<String>,
    /// Whether `std::…` (relative) and `::std::…` certainly name the
    /// standard library here; see [`std_paths_certain`].
    std_certain: (bool, bool),
    loops: Vec<LoopMeta>,
    loop_counter: usize,
    test_depth: usize,
    /// Inside `const fn`, `const {}`, or a `const`/`static` initializer:
    /// the runtime does I/O, and I/O in a const context is a compile error
    /// injected into perfectly valid user code.
    const_depth: usize,
    /// Where the names start that rustc refuses because nobody reads them.
    unused: std::collections::HashSet<usize>,
}

fn is_test_attr(attrs: &[syn::Attribute]) -> bool {
    attrs.iter().any(|attr| {
        let path = attr.path();
        if path.segments.last().map(|segment| segment.ident == "test") == Some(true) {
            return true;
        }
        if path.is_ident("cfg") {
            let mut is_test = false;
            let _ = attr.parse_nested_meta(|meta| {
                if meta.path.is_ident("test") {
                    is_test = true;
                }
                Ok(())
            });
            return is_test;
        }
        false
    })
}

/// The variable a `while` loop is about.
///
/// For `while let`, the one name its pattern binds — never the scrutinee:
/// borrowing `current` at the top of the body of
/// `while let Some(node) = current { …; current = node.next; }` conflicts
/// with the partial move the pattern made (E0382), and `stack.last_mut()`
/// with the body's own use of the borrow (E0502).
///
/// Otherwise the leftmost operand, through unary operators, parentheses,
/// and negation — `i` in `i < n`; a field, an index or a method call
/// (`queue.len() > 0`) gives none.
fn loop_condition_variable(expr: &syn::Expr) -> Option<String> {
    let mut expr = expr;
    loop {
        expr = match expr {
            syn::Expr::Let(binding) => return single_binding(&binding.pat),
            syn::Expr::Paren(inner) => &inner.expr,
            syn::Expr::Group(inner) => &inner.expr,
            syn::Expr::Unary(inner) => &inner.expr,
            syn::Expr::Binary(inner) => &inner.left,
            // Not through a field or an index: the capture borrows the whole
            // base at the top of the body, and a body that moves another
            // field out of it (`while p.n > 0 { drop(p.name); … }`) then
            // fails to compile on the next iteration (E0382).
            syn::Expr::Path(path) if path.qself.is_none() => {
                return path
                    .path
                    .get_ident()
                    .map(ToString::to_string)
                    .filter(|name| name.starts_with(|c: char| c.is_lowercase() || c == '_') && name != "_");
            }
            _ => return None,
        };
    }
}

/// The only variable a pattern binds, if it binds exactly one. A capitalised
/// bare name (`None`, a constant) is a path, not a binding.
fn single_binding(pat: &syn::Pat) -> Option<String> {
    struct Bindings(Vec<String>);
    impl<'ast> Visit<'ast> for Bindings {
        fn visit_pat_ident(&mut self, ident: &'ast syn::PatIdent) {
            let name = ident.ident.to_string();
            if name.starts_with(|c: char| c.is_lowercase() || c == '_') && name != "_" {
                self.0.push(name);
            }
            syn::visit::visit_pat_ident(self, ident);
        }
    }
    let mut bindings = Bindings(Vec::new());
    bindings.visit_pat(pat);
    (bindings.0.len() == 1).then(|| bindings.0.remove(0))
}

impl<'a> Collector<'a> {
    /// The statement's `#[cfg(...)]` attributes, as written, to put in front
    /// of what is inserted after it: a probe of a `let` that is compiled out
    /// names a variable that does not exist (E0425). `None` when one spans
    /// lines — copying it would change the line count; nothing is inserted.
    fn cfg_prefix(&self, attrs: &[syn::Attribute]) -> Option<String> {
        let mut prefix = String::new();
        for attr in attrs.iter().filter(|attr| attr.path().is_ident("cfg")) {
            let text = self.source.get(attr.span().byte_range())?;
            if text.contains('\n') {
                return None;
            }
            prefix.push_str(text);
            prefix.push(' ');
        }
        Some(prefix)
    }

    fn active(&self, id: &str) -> bool {
        self.auto_inspect || self.manual_ids.iter().any(|manual| manual == id)
    }

    fn push_loop(&mut self, line: usize, column: usize, variable: Option<String>, body_start: usize) {
        self.loop_counter += 1;
        self.loops.push(LoopMeta {
            line,
            column,
            variable,
            shadow: format!("__atomis_loop_v{}", self.loop_counter),
            body_start,
            used: false,
        });
    }

    fn pop_loop(&mut self) {
        let Some(meta) = self.loops.pop() else { return };
        if !meta.used {
            return;
        }
        if let Some(variable) = &meta.variable {
            self.insertions.push((
                meta.body_start,
                format!(
                    " let {shadow} = crate::atomis_loop_capture!(&{variable});",
                    shadow = meta.shadow
                ),
            ));
        }
    }

    /// Loop context must not leak into a closure, an async block or a
    /// nested item: a marker in there referencing the loop variable changes
    /// what the closure captures (or simply cannot name it at all, E0434).
    fn with_loop_barrier(&mut self, visit: impl FnOnce(&mut Self)) {
        let saved = std::mem::take(&mut self.loops);
        visit(self);
        self.loops = saved;
    }

    fn local_ident(pat: &syn::Pat) -> Result<Option<&syn::PatIdent>, &'static str> {
        match pat {
            syn::Pat::Ident(ident) => {
                if ident.subpat.is_some() {
                    Err("pattern with a @ subpattern")
                } else {
                    Ok(Some(ident))
                }
            }
            syn::Pat::Type(typed) => Self::local_ident(&typed.pat),
            syn::Pat::Wild(_) => Ok(None),
            syn::Pat::Tuple(_) | syn::Pat::TupleStruct(_) | syn::Pat::Struct(_) => {
                Err("destructuring pattern")
            }
            _ => Err("unsupported pattern"),
        }
    }
}

impl<'a, 'ast> Visit<'ast> for Collector<'a> {
    /// No item in a loop's body can name the loop's variable: a function, a
    /// method, or one that a trait gives.
    fn visit_item(&mut self, item: &'ast syn::Item) {
        self.with_loop_barrier(|c| syn::visit::visit_item(c, item));
    }

    fn visit_item_fn(&mut self, item: &'ast syn::ItemFn) {
        let test = is_test_attr(&item.attrs);
        let konst = item.sig.constness.is_some();
        if test {
            self.test_depth += 1;
        }
        if konst {
            self.const_depth += 1;
        }
        self.with_loop_barrier(|c| syn::visit::visit_item_fn(c, item));
        if konst {
            self.const_depth -= 1;
        }
        if test {
            self.test_depth -= 1;
        }
    }

    fn visit_impl_item_fn(&mut self, item: &'ast syn::ImplItemFn) {
        let konst = item.sig.constness.is_some();
        if konst {
            self.const_depth += 1;
        }
        self.with_loop_barrier(|c| syn::visit::visit_impl_item_fn(c, item));
        if konst {
            self.const_depth -= 1;
        }
    }

    fn visit_item_const(&mut self, item: &'ast syn::ItemConst) {
        self.const_depth += 1;
        syn::visit::visit_item_const(self, item);
        self.const_depth -= 1;
    }

    fn visit_item_static(&mut self, item: &'ast syn::ItemStatic) {
        self.const_depth += 1;
        syn::visit::visit_item_static(self, item);
        self.const_depth -= 1;
    }

    fn visit_expr_const(&mut self, node: &'ast syn::ExprConst) {
        self.const_depth += 1;
        syn::visit::visit_expr_const(self, node);
        self.const_depth -= 1;
    }

    // Array lengths, const generic arguments and enum discriminants are
    // const contexts too: `[0u8; { let n = 4; n }]` must not get a probe.
    fn visit_expr_repeat(&mut self, node: &'ast syn::ExprRepeat) {
        self.visit_expr(&node.expr);
        self.const_depth += 1;
        self.visit_expr(&node.len);
        self.const_depth -= 1;
    }

    fn visit_type_array(&mut self, node: &'ast syn::TypeArray) {
        self.visit_type(&node.elem);
        self.const_depth += 1;
        self.visit_expr(&node.len);
        self.const_depth -= 1;
    }

    fn visit_generic_argument(&mut self, node: &'ast syn::GenericArgument) {
        let konst = matches!(node, syn::GenericArgument::Const(_));
        if konst {
            self.const_depth += 1;
        }
        syn::visit::visit_generic_argument(self, node);
        if konst {
            self.const_depth -= 1;
        }
    }

    fn visit_variant(&mut self, node: &'ast syn::Variant) {
        self.const_depth += 1;
        syn::visit::visit_variant(self, node);
        self.const_depth -= 1;
    }

    fn visit_expr_closure(&mut self, node: &'ast syn::ExprClosure) {
        self.with_loop_barrier(|c| syn::visit::visit_expr_closure(c, node));
    }

    fn visit_expr_async(&mut self, node: &'ast syn::ExprAsync) {
        self.with_loop_barrier(|c| syn::visit::visit_expr_async(c, node));
    }

    fn visit_item_mod(&mut self, item: &'ast syn::ItemMod) {
        let test = is_test_attr(&item.attrs);
        if test {
            self.test_depth += 1;
        }
        syn::visit::visit_item_mod(self, item);
        if test {
            self.test_depth -= 1;
        }
    }

    fn visit_expr_for_loop(&mut self, node: &'ast syn::ExprForLoop) {
        let start = node.for_token.span.start();
        let variable = match Self::local_ident(&node.pat) {
            Ok(Some(ident)) if self.unused.contains(&ident.ident.span().byte_range().start) => None,
            Ok(Some(ident)) => Some(ident.ident.to_string()),
            _ => None,
        };
        let body_start = node.body.brace_token.span.open().byte_range().end;
        // Before the body, which is where the loop's value is taken.
        self.visit_expr(&node.expr);
        self.push_loop(start.line, start.column + 1, variable, body_start);
        self.visit_block(&node.body);
        self.pop_loop();
    }

    fn visit_expr_while(&mut self, node: &'ast syn::ExprWhile) {
        let start = node.while_token.span.start();
        let variable = loop_condition_variable(&node.cond);
        let body_start = node.body.brace_token.span.open().byte_range().end;
        self.visit_expr(&node.cond);
        self.push_loop(start.line, start.column + 1, variable, body_start);
        self.visit_block(&node.body);
        self.pop_loop();
    }

    fn visit_expr_loop(&mut self, node: &'ast syn::ExprLoop) {
        let start = node.loop_token.span.start();
        let body_start = node.body.brace_token.span.open().byte_range().end;
        self.push_loop(start.line, start.column + 1, None, body_start);
        syn::visit::visit_expr_loop(self, node);
        self.pop_loop();
    }

    fn visit_local(&mut self, local: &'ast syn::Local) {
        syn::visit::visit_local(self, local);
        if self.test_depth > 0 {
            return;
        }
        if self.const_depth > 0 {
            if let Ok(Some(ident)) = Self::local_ident(&local.pat) {
                let name = ident.ident.to_string();
                let range = span_range(ident.ident.span());
                let id = probe_id(self.uri, &range, &name);
                self.probes.push(Probe {
                    probe_id: id,
                    name,
                    supported: false,
                    reason: Some("const context"),
                    range,
                    insertion_byte: None,
                    mode: Mode::Auto,
                });
            }
            return;
        }
        let ident = match Self::local_ident(&local.pat) {
            Ok(Some(ident)) => ident,
            Ok(None) => return,
            Err(reason) => {
                let range = span_range(local.pat.span());
                let id = probe_id(self.uri, &range, "<pattern>");
                self.probes.push(Probe {
                    probe_id: id,
                    name: "<pattern>".into(),
                    supported: false,
                    reason: Some(reason),
                    range,
                    insertion_byte: None,
                    mode: Mode::Auto,
                });
                return;
            }
        };
        let name = ident.ident.to_string();
        let range = span_range(ident.ident.span());
        let id = probe_id(self.uri, &range, &name);
        let unsupported = match &local.init {
            None => Some("declaration without initializer"),
            // `let None = f() else { … }`: with an `else` the name is a
            // variant or a constant, and `&None` alone has no type.
            Some(init) if init.diverge.is_some() => Some("pattern"),
            Some(_) if self.unused.contains(&range.start_byte) => Some("unused variable"),
            Some(_) => None,
        };
        if unsupported.is_some() {
            self.probes.push(Probe {
                probe_id: id,
                name,
                supported: false,
                reason: unsupported,
                range,
                insertion_byte: None,
                mode: Mode::Auto,
            });
            return;
        }
        let statement_end = local.span().byte_range().end;
        let Some(cfg) = self.cfg_prefix(&local.attrs) else {
            return;
        };
        let active = self.active(&id);
        let insertion = format!(
            " {cfg}crate::atomis_probe!(\"{id}\", {line}, {column}, \"{name}\", &{name});",
            line = range.start_line,
            column = range.start_column,
        );
        if active {
            self.insertions.push((statement_end, insertion));
        }
        self.probes.push(Probe {
            probe_id: id,
            name,
            supported: true,
            reason: None,
            range,
            insertion_byte: if active { Some(statement_end) } else { None },
            mode: if self.auto_inspect {
                Mode::Auto
            } else {
                Mode::Manual
            },
        });
    }

    fn visit_stmt(&mut self, stmt: &'ast syn::Stmt) {
        syn::visit::visit_stmt(self, stmt);
        if self.test_depth > 0 || self.const_depth > 0 {
            return;
        }
        let syn::Stmt::Macro(stmt_macro) = stmt else {
            return;
        };
        let Some(segment) = stmt_macro.mac.path.segments.last() else {
            return;
        };
        let macro_name = segment.ident.to_string();
        if !LOG_MACROS.contains(&macro_name.as_str()) {
            return;
        }
        let fd: u32 = if STDERR_MACROS.contains(&macro_name.as_str()) {
            2
        } else {
            1
        };
        let Some(cfg) = self.cfg_prefix(&stmt_macro.attrs) else {
            return;
        };
        let start = stmt_macro.span().start();
        let line = start.line;
        let column = start.column + 1;
        let end = stmt.span().byte_range().end;
        let enclosing = self.loops.last_mut().and_then(|meta| {
            meta.variable.clone().map(|variable| {
                meta.used = true;
                (meta.line, meta.column, variable, meta.shadow.clone())
            })
        });
        // print!/println!/eprint!/eprintln! become the runtime's, which
        // formats the text and writes it with its marker under the
        // stream's lock: a marker written after the print raced every
        // other thread's output, and a line took another's location.
        // `println!("{x}")` → `crate::atomis_print!(1, true, 7, 3, 5; "{x}")`.
        // (`dbg!` returns its value and names its own location: it keeps
        // the marker after it.)
        let path_start = stmt_macro
            .mac
            .path
            .leading_colon
            .map(|colon| colon.span().byte_range().start)
            .or_else(|| stmt_macro.mac.path.segments.first().map(|first| first.ident.span().byte_range().start));
        let path_end = segment.ident.span().byte_range().end;
        let open = stmt_macro.mac.delimiter.span().open().byte_range().end;
        // Only where the call is certainly std's: `println!` with no print
        // of the program's own in sight, or `std::println!`/
        // `::std::println!` where `std` is certainly the standard library
        // (a module of the program's may be called `std`) — never
        // `mymod::println!` — and a path on one line, or replacing it
        // would join lines. Anything else keeps the marker after the
        // statement, as before.
        let path = &stmt_macro.mac.path;
        let segments: Vec<String> = path.segments.iter().map(|segment| segment.ident.to_string()).collect();
        let is_std = path.segments.iter().all(|segment| segment.arguments.is_none())
            && match segments.as_slice() {
                [_] => path.leading_colon.is_none() && !self.own_macros.contains(&macro_name),
                [krate, _] => {
                    krate == "std" && if path.leading_colon.is_some() { self.std_certain.1 } else { self.std_certain.0 }
                }
                _ => false,
            };
        let one_line = path_start.is_some_and(|start| !self.source[start..path_end].contains('\n'));
        if macro_name != "dbg" && is_std && one_line {
            if let Some(path_start) = path_start {
                let newline = macro_name.ends_with("ln");
                let (target, meta) = match &enclosing {
                    Some((lline, lcolumn, variable, shadow)) => (
                        "crate::atomis_print_loop",
                        format!(
                            "{fd}, {newline}, {file}, {line}, {column}, {lline}, {lcolumn}, \"{variable}\", captured &{shadow}; ",
                            file = self.file_id,
                        ),
                    ),
                    None => (
                        "crate::atomis_print",
                        format!("{fd}, {newline}, {file}, {line}, {column}; ", file = self.file_id),
                    ),
                };
                self.replacements.push((path_start, path_end, target.to_string()));
                self.insertions.push((open, meta));
                return;
            }
        }
        let insertion = match enclosing {
            // `captured &shadow`, never `&variable`: the preview was taken
            // at the top of the body, so a print after the variable moved
            // (consumed, sent down a channel) still compiles and reports.
            Some((lline, lcolumn, variable, shadow)) => format!(
                " {cfg}crate::atomis_log_loop!({fd}, {file}, {line}, {column}, {lline}, {lcolumn}, \"{variable}\", captured &{shadow});",
                file = self.file_id,
            ),
            None => format!(
                " {cfg}crate::atomis_log!({fd}, {file}, {line}, {column});",
                file = self.file_id,
            ),
        };
        self.insertions.push((end, insertion));
    }
}

/// Appended to the entry file: the runtime, as a module of the user's crate.
const RUNTIME_MODULE: &str = "\n#[path = \"atomis_runtime.rs\"]\nmod __atomis_runtime;\n";

/// Put at the top of the entry's `main`: past its first hits a probe keeps
/// only its latest value, and this sends what is still waiting when main
/// returns or unwinds. Rust has no atexit without `unsafe`, which a user's
/// `#![forbid(unsafe_code)]` would refuse.
const FLUSH_GUARD: &str = " let _atomis_flush_guard = crate::__atomis_runtime::FlushGuard;";

#[cfg(test)]
pub fn instrument(
    source: &str,
    uri: &str,
    auto_inspect: bool,
    manual_ids: &[String],
    file_id: u32,
    entry: bool,
) -> Output {
    instrument_with(source, uri, auto_inspect, manual_ids, file_id, entry, &Crate::default())
}

/// What a file has to know of the rest of its crate.
#[derive(Debug, Default)]
pub struct Crate {
    pub plain_prints: bool,
    /// The inner attributes of its root that set lints (`#![deny(unused)]`),
    /// for a file that is a module of it.
    pub attributes: String,
}

const GENERATED_MACROS: [&str; 5] = ["atomis_probe", "atomis_log", "atomis_log_loop", "atomis_print", "atomis_print_loop"];

/// Whether the file holds a `crate::atomis_…!` call the instrumenter wrote.
fn already_instrumented(file: &syn::File) -> bool {
    struct Finder(bool);
    impl<'ast> Visit<'ast> for Finder {
        fn visit_macro(&mut self, mac: &'ast syn::Macro) {
            let segments: Vec<String> = mac.path.segments.iter().map(|segment| segment.ident.to_string()).collect();
            if let [krate, name] = segments.as_slice() {
                if krate == "crate" && GENERATED_MACROS.contains(&name.as_str()) {
                    self.0 = true;
                }
            }
            syn::visit::visit_macro(self, mac);
        }
    }
    let mut finder = Finder(false);
    finder.visit_file(file);
    finder.0
}

/// The print macros this file may have of its own: a `macro_rules!` of that
/// name anywhere in it (an item or a statement), a `use` that binds the
/// name, and — conservatively — any glob import from outside std or this
/// crate and any `#[macro_use]`, either of which may bring one. A miss
/// would call std's in place of the program's; a false alarm only keeps
/// the marker after the call. A `macro_rules!` in ANOTHER file reaches this
/// one too (textual scope, `#[macro_export]`): the server checks the whole
/// project and passes `--plain-prints` (see `instrument_with`).
fn own_print_macros(file: &syn::File) -> Vec<String> {
    struct Finder(Vec<String>);
    impl Finder {
        fn add(&mut self, name: &str) {
            if LOG_MACROS.contains(&name) && !self.0.iter().any(|known| known == name) {
                self.0.push(name.to_string());
            }
        }
        fn all(&mut self) {
            for name in LOG_MACROS {
                self.add(name);
            }
        }
    }
    impl<'ast> Visit<'ast> for Finder {
        fn visit_item_macro(&mut self, item: &'ast syn::ItemMacro) {
            if let Some(ident) = &item.ident {
                self.add(&ident.to_string());
            }
            syn::visit::visit_item_macro(self, item);
        }
        fn visit_macro(&mut self, mac: &'ast syn::Macro) {
            // Macros can define macros: a `macro_rules!` that holds another
            // (`($name:ident) => { macro_rules! $name … }`) may define any
            // print, and a call that names a print bare (`define!(println)`,
            // not a `println!(…)` call in its arguments) may be one. Which,
            // only expansion knows: every such name is taken as the
            // program's own.
            fn names(tokens: proc_macro2::TokenStream, found: &mut Vec<String>, nested_rules: &mut bool) {
                let mut tokens = tokens.into_iter().peekable();
                while let Some(token) = tokens.next() {
                    match token {
                        proc_macro2::TokenTree::Group(group) => names(group.stream(), found, nested_rules),
                        proc_macro2::TokenTree::Ident(ident) => {
                            let called = matches!(tokens.peek(), Some(proc_macro2::TokenTree::Punct(punct)) if punct.as_char() == '!');
                            if ident == "macro_rules" {
                                *nested_rules = true;
                            } else if !called {
                                found.push(ident.to_string());
                            }
                        }
                        _ => {}
                    }
                }
            }
            let (mut found, mut nested_rules) = (Vec::new(), false);
            let mut tokens = mac.tokens.clone().into_iter();
            if mac.path.is_ident("macro_rules") {
                if let Some(proc_macro2::TokenTree::Ident(ident)) = tokens.next() {
                    self.add(&ident.to_string());
                }
                names(tokens.collect(), &mut Vec::new(), &mut nested_rules);
                if nested_rules {
                    self.all();
                }
            } else {
                names(tokens.collect(), &mut found, &mut nested_rules);
                if nested_rules {
                    self.all();
                }
                for name in &found {
                    self.add(name);
                }
            }
            syn::visit::visit_macro(self, mac);
        }
        fn visit_use_tree(&mut self, tree: &'ast syn::UseTree) {
            match tree {
                syn::UseTree::Name(name) => self.add(&name.ident.to_string()),
                syn::UseTree::Rename(rename) => self.add(&rename.rename.to_string()),
                _ => {}
            }
            syn::visit::visit_use_tree(self, tree);
        }
        fn visit_item_use(&mut self, item: &'ast syn::ItemUse) {
            // `use std::…::*` and this crate's own globs bring no foreign
            // macro (one of this crate's is a `macro_rules!`, which the
            // project check sees).
            fn foreign_glob(tree: &syn::UseTree, first: Option<String>) -> bool {
                match tree {
                    syn::UseTree::Path(path) => {
                        foreign_glob(&path.tree, first.or_else(|| Some(path.ident.to_string())))
                    }
                    syn::UseTree::Group(group) => group.items.iter().any(|item| foreign_glob(item, first.clone())),
                    syn::UseTree::Glob(_) => !matches!(
                        first.as_deref(),
                        Some("std" | "core" | "alloc" | "crate" | "self" | "super")
                    ),
                    _ => false,
                }
            }
            if foreign_glob(&item.tree, None) {
                self.all();
            }
            syn::visit::visit_item_use(self, item);
        }
        fn visit_attribute(&mut self, attribute: &'ast syn::Attribute) {
            if attribute.path().is_ident("macro_use") {
                self.all();
            }
            syn::visit::visit_attribute(self, attribute);
        }
    }
    let mut finder = Finder(Vec::new());
    finder.visit_file(file);
    finder.0
}

/// Whether `std::…` and `::std::…` certainly name the standard library in
/// this file. A relative `std` is whatever the file's scope binds by that
/// name first — a `mod std`, a `use … as std`, any item so named, or a glob
/// that may bring one (any glob but std's, core's or alloc's) — and only
/// then the extern crate. `::std` is the extern crate unless an `extern
/// crate … as std` renames another one to it.
fn std_paths_certain(file: &syn::File) -> (bool, bool) {
    struct Finder {
        relative: bool,
        absolute: bool,
    }
    impl<'ast> Visit<'ast> for Finder {
        fn visit_item(&mut self, item: &'ast syn::Item) {
            let ident = match item {
                syn::Item::Mod(item) => Some(&item.ident),
                syn::Item::Fn(item) => Some(&item.sig.ident),
                syn::Item::Struct(item) => Some(&item.ident),
                syn::Item::Enum(item) => Some(&item.ident),
                syn::Item::Union(item) => Some(&item.ident),
                syn::Item::Trait(item) => Some(&item.ident),
                syn::Item::Type(item) => Some(&item.ident),
                syn::Item::Const(item) => Some(&item.ident),
                syn::Item::Static(item) => Some(&item.ident),
                syn::Item::ExternCrate(item) => {
                    if item.rename.as_ref().is_some_and(|(_, rename)| rename == "std") {
                        self.absolute = false;
                    }
                    Some(item.rename.as_ref().map_or(&item.ident, |(_, rename)| rename))
                }
                _ => None,
            };
            if ident.is_some_and(|ident| ident == "std") {
                self.relative = false;
            }
            syn::visit::visit_item(self, item);
        }
        fn visit_item_use(&mut self, item: &'ast syn::ItemUse) {
            fn binds_std(tree: &syn::UseTree, first: Option<String>) -> bool {
                match tree {
                    syn::UseTree::Path(path) => binds_std(&path.tree, first.or_else(|| Some(path.ident.to_string()))),
                    syn::UseTree::Group(group) => group.items.iter().any(|item| binds_std(item, first.clone())),
                    syn::UseTree::Name(name) => name.ident == "std",
                    syn::UseTree::Rename(rename) => rename.rename == "std",
                    syn::UseTree::Glob(_) => !matches!(first.as_deref(), Some("std" | "core" | "alloc")),
                }
            }
            if binds_std(&item.tree, None) {
                self.relative = false;
            }
            syn::visit::visit_item_use(self, item);
        }
    }
    let mut finder = Finder { relative: true, absolute: true };
    finder.visit_file(file);
    (finder.relative, finder.absolute)
}

/// [`instrument`]; `plain_prints` keeps every print macro in its old form
/// (the marker written after it), for a project where another file may
/// define a print macro of its own.
#[allow(clippy::too_many_arguments)]
pub fn instrument_with(
    source: &str,
    uri: &str,
    auto_inspect: bool,
    manual_ids: &[String],
    file_id: u32,
    entry: bool,
    around: &Crate,
) -> Output {
    // syn strips a BOM before parsing, which would shift every byte offset
    // three bytes off the text we splice into. Strip it ourselves and work
    // on the same bytes syn sees; rustc is happy without it.
    let source = source.strip_prefix('\u{feff}').unwrap_or(source);
    // The flush guard is no macro call: its exact text marks a generated
    // entry file too. (Generated macro calls are found in the syntax,
    // below, where a mention in a comment or a string is not one.)
    if source.contains(FLUSH_GUARD) {
        return Output {
            generated: Some(source.to_string()),
            probes: Vec::new(),
            parse_diagnostics: Vec::new(),
        };
    }
    let file = match syn::parse_file(source) {
        Ok(file) => file,
        Err(error) => {
            let parse_diagnostics = error
                .into_iter()
                .map(|item| {
                    let start = item.span().start();
                    ParseDiagnostic {
                        message: item.to_string(),
                        line: start.line.max(1),
                        column: start.column + 1,
                    }
                })
                .collect();
            return Output {
                generated: None,
                probes: Vec::new(),
                parse_diagnostics,
            };
        }
    };
    // Already instrumented: a generated call in the syntax, not in a comment
    // or a string, where merely mentioning one used to turn instrumentation
    // off (and leave an entry file without its runtime module).
    if already_instrumented(&file) {
        return Output {
            generated: Some(source.to_string()),
            probes: Vec::new(),
            parse_diagnostics: Vec::new(),
        };
    }
    let mut collector = Collector {
        source,
        uri,
        file_id,
        auto_inspect,
        manual_ids,
        probes: Vec::new(),
        insertions: Vec::new(),
        replacements: Vec::new(),
        // `--plain-prints`: another file may bring a print of its own, or
        // a `std` of its own, which no path here can be proved free of.
        std_certain: if around.plain_prints { (false, false) } else { std_paths_certain(&file) },
        own_macros: if around.plain_prints {
            LOG_MACROS.iter().map(|name| name.to_string()).collect()
        } else {
            own_print_macros(&file)
        },
        loops: Vec::new(),
        loop_counter: 0,
        test_depth: 0,
        const_depth: 0,
        unused: crate::unused::refused(&file, source, &around.attributes),
    };
    collector.visit_file(&file);
    if entry {
        let main = file.items.iter().find_map(|item| match item {
            syn::Item::Fn(function) if function.sig.ident == "main" => Some(function),
            _ => None,
        });
        if let Some(main) = main {
            // After main's inner attributes (`#![allow(...)]`, `//!`), which
            // must come before any statement, and on a line they end on.
            let mut at = main.block.brace_token.span.open().byte_range().end;
            for attribute in &main.attrs {
                if !matches!(attribute.style, syn::AttrStyle::Inner(_)) {
                    continue;
                }
                let range = attribute.span().byte_range();
                at = at.max(range.end);
                // A `//!` line runs to its newline: the guard goes at the
                // start of the next line, not into the comment.
                if source[range.start..].starts_with("//") {
                    at = at.max(source[range.end..].find('\n').map_or(source.len(), |newline| range.end + newline + 1));
                }
            }
            collector.insertions.push((at, FLUSH_GUARD.to_string()));
        }
    }

    let mut edits: Vec<(usize, usize, String)> = collector
        .insertions
        .into_iter()
        .rev()
        .map(|(byte, text)| (byte, byte, text))
        .chain(collector.replacements)
        .collect();
    // In one pass from the start: an edit at a time moved the rest of the
    // file for each one. At one place, the insertions go before what is
    // replaced (a print's path, in `let x=1;println!(..)`), the last one
    // that was made first.
    edits.sort_by_key(|edit| (edit.0, edit.1 != edit.0));
    let mut generated = String::with_capacity(source.len() + edits.iter().map(|edit| edit.2.len()).sum::<usize>() + RUNTIME_MODULE.len());
    let mut done = 0;
    for (start, end, text) in edits {
        if start < done || end > source.len() || !source.is_char_boundary(start) || !source.is_char_boundary(end) {
            continue;
        }
        generated.push_str(&source[done..start]);
        generated.push_str(&text);
        done = end;
    }
    generated.push_str(&source[done..]);
    if entry {
        generated.push_str(RUNTIME_MODULE);
    }
    debug_assert_eq!(
        source.matches('\n').count() + if entry { RUNTIME_MODULE.matches('\n').count() } else { 0 },
        generated.matches('\n').count(),
    );
    Output {
        generated: Some(generated),
        probes: collector.probes,
        parse_diagnostics: Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = "fn main() {\n    let price: i32 = 40;\n    let (a, b) = (1, 2);\n    for i in 0..3 {\n        println!(\"iter {i}\");\n    }\n    eprintln!(\"done\");\n}\n";

    #[test]
    fn probes_simple_lets_and_reports_complex_patterns() {
        let output = instrument(SAMPLE, "file:///main.rs", true, &[], 1, false);
        let generated = output.generated.unwrap();
        assert!(generated.contains("let price: i32 = 40; crate::atomis_probe!("));
        assert!(generated.contains("\"price\", &price);"));
        assert_eq!(SAMPLE.matches('\n').count(), generated.matches('\n').count());
        let supported: Vec<_> = output.probes.iter().filter(|p| p.supported).collect();
        assert_eq!(supported.len(), 1);
        assert_eq!(supported[0].range.start_line, 2);
        let unsupported: Vec<_> = output.probes.iter().filter(|p| !p.supported).collect();
        assert_eq!(unsupported.len(), 1);
        assert_eq!(unsupported[0].reason, Some("destructuring pattern"));
    }

    /// The assertion every instrumenter needs most: whatever was spliced
    /// in, the output is still a Rust program.
    fn must_parse(generated: &str) {
        if let Err(error) = syn::parse_file(generated) {
            panic!("generated output does not parse: {error}\n{generated}");
        }
    }

    #[test]
    fn log_markers_track_loops_and_streams() {
        let output = instrument(SAMPLE, "file:///main.rs", true, &[], 7, false);
        let generated = output.generated.unwrap();
        // The preview is captured at the top of the body and the marker
        // references the capture, so a body that moves `i` still compiles.
        assert!(
            generated.contains("let __atomis_loop_v1 = crate::atomis_loop_capture!(&i);"),
            "{generated}"
        );
        assert!(
            generated.contains(
                "crate::atomis_print_loop!(1, true, 7, 5, 9, 4, 5, \"i\", captured &__atomis_loop_v1; \"iter {i}\");"
            ),
            "{generated}"
        );
        assert!(generated.contains("crate::atomis_print!(2, true, 7, 7, 5; \"done\");"), "{generated}");
        must_parse(&generated);
    }

    #[test]
    fn a_loop_that_moves_its_variable_still_instruments() {
        let source = "fn consume(_s: String) {}\nfn main() {\n    let items = vec![String::from(\"a\")];\n    for s in items {\n        consume(s);\n        println!(\"done\");\n    }\n}\n";
        let output = instrument(source, "file:///main.rs", true, &[], 1, false);
        let generated = output.generated.unwrap();
        // The capture precedes the move; the marker never touches `s` again.
        let capture = generated.find("atomis_loop_capture!(&s)").expect("capture");
        let consume = generated.find("consume(s)").expect("consume");
        assert!(capture < consume, "{generated}");
        assert!(!generated.contains("captured &s"), "{generated}");
        must_parse(&generated);
    }

    #[test]
    fn loop_context_stops_at_closures_and_nested_items() {
        let source = "fn main() {\n    for s in [1, 2] {\n        let f = move || {\n            println!(\"inner\");\n        };\n        f();\n        fn nested() {\n            println!(\"deeper\");\n        }\n        nested();\n    }\n}\n";
        let output = instrument(source, "file:///main.rs", true, &[], 1, false);
        let generated = output.generated.unwrap();
        // Markers inside the closure and the nested fn are plain logs: a
        // loop marker there would change the closure's capture set, or
        // reference a variable a nested fn cannot see at all (E0434).
        assert!(!generated.contains("atomis_print_loop"), "{generated}");
        assert!(generated.contains("crate::atomis_print!("));
        // And nothing captures the loop variable nobody printed.
        assert!(!generated.contains("atomis_loop_capture"), "{generated}");
        must_parse(&generated);
    }

    #[test]
    fn const_contexts_are_left_alone() {
        let source = "const fn size() -> usize {\n    let base = 10;\n    base * 2\n}\nstatic TOTAL: usize = {\n    let x = 3;\n    x\n};\nfn main() {\n    let y = size() + TOTAL;\n    println!(\"{y}\");\n}\n";
        let output = instrument(source, "file:///main.rs", true, &[], 1, false);
        let generated = output.generated.unwrap();
        // Probing does I/O; I/O in const evaluation is a compile error.
        assert!(!generated.contains("\"base\""), "{generated}");
        assert!(!generated.contains("\"x\","), "{generated}");
        assert!(generated.contains("\"y\", &y"), "{generated}");
        let base = output.probes.iter().find(|p| p.name == "base").unwrap();
        assert_eq!(base.reason, Some("const context"));
        must_parse(&generated);
    }

    #[test]
    fn a_bom_does_not_shift_every_insertion() {
        let source = "\u{feff}fn main() {\n    let x = 1;\n    println!(\"{x}\");\n}\n";
        let output = instrument(source, "file:///main.rs", true, &[], 1, false);
        let generated = output.generated.unwrap();
        // Pre-fix, syn's offsets were three bytes short of the BOM'd text
        // and every splice landed mid-token.
        assert!(generated.contains("let x = 1; crate::atomis_probe!("), "{generated}");
        must_parse(&generated);
    }

    #[test]
    fn manual_mode_inserts_only_selected_ids() {
        let all = instrument(SAMPLE, "file:///main.rs", true, &[], 1, false);
        let price = all.probes.iter().find(|p| p.name == "price").unwrap();
        let none = instrument(SAMPLE, "file:///main.rs", false, &[], 1, false);
        assert!(none
            .probes
            .iter()
            .all(|probe| probe.insertion_byte.is_none()));
        assert!(!none.generated.unwrap().contains("atomis_probe"));
        let selected = instrument(
            SAMPLE,
            "file:///main.rs",
            false,
            std::slice::from_ref(&price.probe_id),
            1,
            false,
        );
        assert!(selected.generated.unwrap().contains("\"price\", &price);"));
    }

    #[test]
    fn test_functions_are_not_probed() {
        let source = "#[test]\nfn caso() {\n    let x = 4;\n    assert_eq!(4, x);\n}\n";
        let output = instrument(source, "file:///main.rs", true, &[], 1, false);
        assert!(output.probes.is_empty());
        assert!(!output.generated.unwrap().contains("atomis_probe"));
    }

    #[test]
    fn entry_appends_runtime_module_and_parse_errors_carry_positions() {
        let output = instrument("fn main() {}\n", "file:///main.rs", true, &[], 1, true);
        assert!(output
            .generated
            .unwrap()
            .ends_with("#[path = \"atomis_runtime.rs\"]\nmod __atomis_runtime;\n"));
        let bad = instrument("fn main() {\n    let x = ;\n}\n", "file:///main.rs", true, &[], 1, false);
        assert!(bad.generated.is_none());
        assert_eq!(bad.parse_diagnostics[0].line, 2);
        assert!(bad.parse_diagnostics[0].column >= 12);
    }

    /// Parsing is not enough: these programs parsed fine and still did not
    /// compile. Builds the instrumented entry with the real runtime.
    fn must_compile(source: &str) {
        let output = instrument(source, "file:///main.rs", true, &[], 1, true);
        let generated = output.generated.expect("generated");
        let dir = std::env::temp_dir().join(format!(
            "rustlive-compile-{}-{:x}",
            std::process::id(),
            source.len() * 7919 + source.bytes().map(usize::from).sum::<usize>()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("main.rs"), &generated).unwrap();
        std::fs::copy(
            concat!(env!("CARGO_MANIFEST_DIR"), "/../runtime/atomis_runtime.rs"),
            dir.join("atomis_runtime.rs"),
        )
        .unwrap();
        let compiled = std::process::Command::new("rustc")
            .args(["--edition", "2021", "--crate-type", "bin", "--emit", "metadata", "-o"])
            .arg(dir.join("out"))
            .arg(dir.join("main.rs"))
            .output()
            .expect("rustc");
        let _ = std::fs::remove_dir_all(&dir);
        assert!(
            compiled.status.success(),
            "instrumented program does not compile:\n{}\n{generated}",
            String::from_utf8_lossy(&compiled.stderr)
        );
    }

    /// Builds the instrumented entry with the real runtime and runs it the
    /// way a session does, probe records on fd 3. Returns stdout and the
    /// records, one JSON line each.
    fn run_with_runtime(name: &str, source: &str) -> (String, Vec<String>) {
        let output = instrument(source, "file:///main.rs", true, &[], 1, true);
        let generated = output.generated.expect("generated");
        let dir = std::env::temp_dir().join(format!("rustlive-run-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("main.rs"), &generated).unwrap();
        std::fs::copy(
            concat!(env!("CARGO_MANIFEST_DIR"), "/../runtime/atomis_runtime.rs"),
            dir.join("atomis_runtime.rs"),
        )
        .unwrap();
        let compiled = std::process::Command::new("rustc")
            .args(["--edition", "2021", "-O", "-o"])
            .arg(dir.join("program"))
            .arg(dir.join("main.rs"))
            .output()
            .expect("rustc");
        assert!(
            compiled.status.success(),
            "instrumented program does not compile:\n{}\n{generated}",
            String::from_utf8_lossy(&compiled.stderr)
        );
        let ran = std::process::Command::new("sh")
            .args(["-c", "exec \"$0\" 3>\"$1\""])
            .arg(dir.join("program"))
            .arg(dir.join("probes.ndjson"))
            .output()
            .expect("run");
        let records = std::fs::read_to_string(dir.join("probes.ndjson")).unwrap_or_default();
        let _ = std::fs::remove_dir_all(&dir);
        assert!(ran.status.success(), "{}", String::from_utf8_lossy(&ran.stderr));
        (
            String::from_utf8_lossy(&ran.stdout).into_owned(),
            records.lines().map(str::to_string).collect(),
        )
    }

    /// The last record of `name`: its preview and hit count.
    fn last_of(records: &[String], name: &str) -> (String, u64) {
        let needle = format!("\"name\":\"{name}\"");
        let record = records.iter().rev().find(|record| record.contains(&needle)).expect(name);
        let field = |key: &str, end: char| {
            let from = record.find(key).expect(key) + key.len();
            record[from..].split(end).next().unwrap_or_default().to_string()
        };
        (field("\"preview\":\"", '"'), field("\"hits\":", ',').parse().expect("hits"))
    }

    #[test]
    fn a_probe_heavy_loop_ends_on_the_last_value_of_each_probe() {
        let (stdout, records) = run_with_runtime(
            "loop",
            "fn f(n: u64) -> u64 {\n    let y = n * 2;\n    y\n}\nfn main() {\n    let mut last = 0;\n    for i in 0..20000 {\n        let x = f(i);\n        last = x;\n    }\n    println!(\"{last}\");\n    let threads: Vec<_> = (0..8)\n        .map(|_| std::thread::spawn(|| for i in 0..1000 { let z = f(i); std::hint::black_box(z); }))\n        .collect();\n    for thread in threads { thread.join().unwrap(); }\n}\n",
        );
        assert!(stdout.starts_with("39998\n"), "{stdout:?}");
        // The last value with every hit counted, from a few hundred records
        // instead of 40,000; threads racing on one probe end on the last
        // store, which is some thread's last hit.
        assert_eq!(last_of(&records, "x"), ("39998".to_string(), 20_000));
        assert_eq!(last_of(&records, "y"), ("1998".to_string(), 28_000));
        assert_eq!(last_of(&records, "z"), ("1998".to_string(), 8_000));
        assert!(records.len() < 500, "{} records", records.len());
        for (index, record) in records.iter().enumerate() {
            assert!(record.ends_with(&format!("\"sequence\":{index}}}")), "{record}");
        }
    }

    /// Threads hitting one probe at once: its records must leave in hit
    /// order. A record taken in order but written late (a slower thread's
    /// first hit, or one of two overlapping flushes) used to arrive after a
    /// newer one, and the editor showed the older value.
    #[test]
    fn threads_hitting_one_probe_send_its_records_in_hit_order() {
        let (_, records) = run_with_runtime(
            "order",
            "fn main() {\n    let threads: Vec<_> = (0..8u64)\n        .map(|t| std::thread::spawn(move || {\n            for i in 0..20000u64 {\n                let shared = t * 100_000 + i;\n                std::hint::black_box(shared);\n            }\n        }))\n        .collect();\n    for thread in threads { thread.join().unwrap(); }\n}\n",
        );
        let hits: Vec<u64> = records
            .iter()
            .filter(|record| record.contains("\"name\":\"shared\""))
            .map(|record| {
                let from = record.find("\"hits\":").expect("hits") + 7;
                record[from..].split(',').next().unwrap_or_default().parse().expect("hits")
            })
            .collect();
        assert!(hits.windows(2).all(|pair| pair[0] < pair[1]), "out of order: {hits:?}");
        assert_eq!(hits.last(), Some(&160_000));
    }

    #[test]
    fn a_loop_past_the_first_hits_shows_its_last_iteration() {
        let (_, records) = run_with_runtime(
            "last",
            "fn main() {\n    let mut total = 0;\n    for i in 0..500 {\n        total += i;\n        let seen = total;\n        std::hint::black_box(seen);\n    }\n}\n",
        );
        assert_eq!(last_of(&records, "seen"), ("124750".to_string(), 500));
    }

    #[test]
    fn a_slow_loop_keeps_sending_its_latest_value() {
        let (_, records) = run_with_runtime(
            "slow",
            "fn main() {\n    for i in 0..250 {\n        let tick = i;\n        std::hint::black_box(tick);\n        std::thread::sleep(std::time::Duration::from_millis(2));\n    }\n    std::process::exit(0);\n}\n",
        );
        // process::exit skips the guard: whatever came past the first
        // hundred was sent by the periodic flush.
        assert!(last_of(&records, "tick").1 > 101, "{:?}", last_of(&records, "tick"));
    }

    #[test]
    fn past_the_run_wide_budget_probes_wait_for_the_end() {
        let functions: String = (0..150)
            .map(|n| format!("fn f{n}(i: u32) -> u32 {{\n    let v{n} = i;\n    v{n}\n}}\n"))
            .collect();
        let calls: String = (0..150).map(|n| format!("f{n}, ")).collect();
        let (_, records) = run_with_runtime(
            "budget",
            &format!(
                "{functions}fn main() {{\n    let fs: [fn(u32) -> u32; 150] = [{calls}];\n    for i in 0..100 {{\n        for f in fs {{\n            f(i);\n        }}\n    }}\n}}\n"
            ),
        );
        // 10,000 while the program ran, then each probe's waiting value.
        assert!(records.len() > 10_000 && records.len() <= 10_151, "{}", records.len());
        for n in 0..150 {
            assert_eq!(last_of(&records, &format!("v{n}")), ("99".to_string(), 100));
        }
    }

    #[test]
    fn the_flush_guard_follows_mains_inner_attributes() {
        for source in [
            "fn main() { #![allow(unused_variables)] let x = 1; }\n",
            "fn main() {\n    #![allow(unused_variables)]\n    #![allow(unused_mut)]\n    let mut x = 1;\n}\n",
            "fn main() {\n    //! What main does.\n    let x = 1;\n    println!(\"{x}\");\n}\n",
        ] {
            let generated = instrument(source, "file:///main.rs", true, &[], 1, true).generated.expect("generated");
            assert_eq!(generated.matches("FlushGuard;").count(), 1, "{generated}");
            assert!(!generated.contains("//! What main does. let"), "{generated}");
            must_compile(source);
        }
    }

    #[test]
    fn only_the_entry_main_gets_the_flush_guard() {
        let source = "fn main() {\n    let x = 1;\n    println!(\"{x}\");\n}\nmod m { pub fn main() {} }\n";
        let entry = instrument(source, "file:///main.rs", true, &[], 1, true).generated.expect("entry");
        assert!(entry.starts_with(&format!("fn main() {{{FLUSH_GUARD}\n")), "{entry}");
        assert_eq!(entry.matches("FlushGuard").count(), 1);
        let module = instrument(source, "file:///m.rs", true, &[], 1, false).generated.expect("module");
        assert!(!module.contains("FlushGuard"));
        let again = instrument(&entry, "file:///main.rs", true, &[], 1, true);
        assert_eq!(again.generated.as_deref(), Some(entry.as_str()));
    }

    #[test]
    fn every_print_form_is_rewritten_and_compiles() {
        let source = "fn main() {\n    let total = 3;\n    for i in 0..total {\n        print!(\"{i} \");\n        println!(\"{}\", i,);\n    }\n    eprintln!(\"done\");\n    std::println!();\n    eprint!(\"x\");\n    dbg!(total);\n}\n";
        let output = instrument(source, "file:///main.rs", true, &[], 1, true);
        let generated = output.generated.unwrap();
        for expected in [
            "crate::atomis_print_loop!(1, false, 1, 4, 9, 3, 5, \"i\", captured &__atomis_loop_v1; \"{i} \");",
            "crate::atomis_print_loop!(1, true, 1, 5, 9, 3, 5, \"i\", captured &__atomis_loop_v1; \"{}\", i,);",
            "crate::atomis_print!(2, true, 1, 7, 5; \"done\");",
            "crate::atomis_print!(1, true, 1, 8, 5; );",
            "crate::atomis_print!(2, false, 1, 9, 5; \"x\");",
            // dbg! returns its value: it keeps the marker after it.
            "dbg!(total); crate::atomis_log!(2, 1, 10, 5);",
        ] {
            assert!(generated.contains(expected), "missing {expected}\n{generated}");
        }
        must_compile(source);
        // A program with its own `println!` keeps calling it.
        let own = "macro_rules! println { ($($t:tt)*) => {} }\nfn main() {\n    println!(\"mine\");\n}\n";
        let generated = instrument(own, "file:///main.rs", true, &[], 1, false).generated.unwrap();
        assert!(!generated.contains("atomis_print"), "{generated}");
    }

    /// A probe for the statement just before a print, or a loop's opening
    /// brace, sits where the print's path starts: the probe goes in front
    /// of the rewritten print, not inside it.
    #[test]
    fn a_print_right_after_another_statement_keeps_both() {
        let source = "fn main(){let x=1;println!(\"{x}\");for i in 0..2{println!(\"{i}\");}}\n";
        let generated = instrument(source, "file:///main.rs", true, &[], 1, true).generated.unwrap();
        assert!(generated.contains("crate::atomis_probe!("), "{generated}");
        assert!(generated.contains(";crate::atomis_print!(1, true, 1, 1, 19; \"{x}\");"), "{generated}");
        must_compile(source);
    }

    /// Where the call is not certainly std's print, the marker follows the
    /// statement as before: the program must keep calling its own macro
    /// and keep compiling.
    #[test]
    fn prints_that_may_not_be_stds_keep_the_marker_after() {
        for (source, kept) in [
            // macro_rules! with its name on the next line.
            ("macro_rules!\nprintln { ($($t:tt)*) => {} }\nfn main() {\n    println!(token);\n}\n", "println!(token);"),
            // A statement-level definition.
            ("fn main() {\n    macro_rules! eprintln { ($($t:tt)*) => {} }\n    eprintln!(token);\n}\n", "eprintln!(token);"),
            // A module's own macro, called by its path.
            ("mod m {\n    macro_rules! say { ($($t:tt)*) => {} }\n    pub(crate) use say as print;\n}\nfn main() {\n    m::print!(token);\n}\n", "m::print!(token);"),
            // A path split over lines: replacing it would join them.
            ("fn main() {\n    std\n    ::println!(\"ok\");\n}\n", "::println!(\"ok\");"),
            // A module of the program's called `std`, and one brought in
            // under that name: `std::println!` is theirs.
            ("mod std {\n    macro_rules! say { ($($t:tt)*) => {} }\n    pub(crate) use say as println;\n}\nfn main() {\n    std::println!(token);\n}\n", "std::println!(token);"),
            ("mod out {\n    macro_rules! say { ($($t:tt)*) => {} }\n    pub(crate) use say as println;\n}\nuse out as std;\nfn main() {\n    std::println!(token);\n}\n", "std::println!(token);"),
            // A print defined by expanding a macro of the program's (where
            // std's prints are not in scope to make the name ambiguous).
            ("mod m {\n    #![no_implicit_prelude]\n    macro_rules! define {\n        ($name:ident) => { macro_rules! $name { (token) => {} } };\n    }\n    define!(println);\n    pub fn run() {\n        println!(token);\n    }\n}\nfn main() {\n    m::run();\n}\n", "println!(token);"),
        ] {
            let generated = instrument(source, "file:///main.rs", true, &[], 1, true).generated.unwrap();
            assert!(!generated.contains("atomis_print"), "{generated}");
            assert!(generated.contains(&format!("{kept} crate::atomis_log!(")), "{generated}");
            must_compile(source);
        }
        for (source, why) in [
            ("use other::println;\nfn main() {\n    println!(\"x\");\n}\n", "an imported print"),
            ("use other::prelude::*;\nfn main() {\n    println!(\"x\");\n}\n", "a foreign glob"),
            ("other::define!(println);\nfn main() {\n    println!(\"x\");\n}\n", "a print a macro call may define"),
            ("#[macro_use]\nextern crate other;\nfn main() {\n    println!(\"x\");\n}\n", "macro_use"),
        ] {
            let generated = instrument(source, "file:///main.rs", true, &[], 1, true).generated.unwrap();
            assert!(!generated.contains("atomis_print"), "{why}: {generated}");
        }
        // std's globs and the crate's own bring no foreign print.
        let source = "use std::collections::*;\nfn main() {\n    println!(\"x\");\n}\n";
        let generated = instrument(source, "file:///main.rs", true, &[], 1, true).generated.unwrap();
        assert!(generated.contains("crate::atomis_print!("), "{generated}");
        // The server's project-wide check, which a `std::` path honours
        // too: another file may bind `std` where a glob brings it here.
        let plain = Crate { plain_prints: true, ..Crate::default() };
        let generated = instrument_with(source, "file:///main.rs", true, &[], 1, true, &plain).generated.unwrap();
        assert!(!generated.contains("atomis_print"), "{generated}");
        let qualified = "fn main() {\n    std::println!(\"x\");\n    ::std::println!(\"y\");\n}\n";
        let generated = instrument_with(qualified, "file:///main.rs", true, &[], 1, true, &plain).generated.unwrap();
        assert!(!generated.contains("atomis_print"), "{generated}");
        // A glob that may bring a `std` leaves `std::` uncertain; `::std`
        // is still the extern crate.
        let globbed = "mod helpers {}\nuse helpers::*;\nfn main() {\n    std::println!(\"x\");\n    ::std::println!(\"y\");\n}\n";
        let generated = instrument(globbed, "file:///main.rs", true, &[], 1, true).generated.unwrap();
        assert!(generated.contains("std::println!(\"x\"); crate::atomis_log!("), "{generated}");
        assert!(generated.contains("crate::atomis_print!(1, true, 1, 5, 5; \"y\");"), "{generated}");
        must_compile(globbed);
        // Nothing of the program's called `std`: both are std's.
        let generated = instrument(qualified, "file:///main.rs", true, &[], 1, true).generated.unwrap();
        assert_eq!(generated.matches("crate::atomis_print!(").count(), 2, "{generated}");
    }

    #[test]
    fn a_generated_form_named_in_a_comment_or_string_is_not_instrumented_code() {
        let source = "// crate::atomis_print!(1, true, 1, 1, 1; \"x\");\nfn main() {\n    let note = \"crate::atomis_probe!(\";\n    println!(\"{note}\");\n}\n";
        let generated = instrument(source, "file:///main.rs", true, &[], 1, true).generated.unwrap();
        assert!(generated.contains("crate::atomis_print!(1, true, 1, 4, 5; \"{note}\");"), "{generated}");
        assert!(generated.ends_with(RUNTIME_MODULE), "{generated}");
        must_compile(source);
    }

    /// Builds and runs an instrumented program whose threads print at once:
    /// every line must arrive with its own marker and loop value. Text and
    /// marker written apart, they interleaved.
    #[test]
    fn threads_printing_at_once_keep_their_own_markers() {
        let source = "fn main() {\n    let workers: Vec<_> = (0..8)\n        .map(|id| std::thread::spawn(move || {\n            for k in 0..200 {\n                println!(\"worker {id} step {k}\");\n            }\n        }))\n        .collect();\n    for worker in workers {\n        worker.join().unwrap();\n    }\n}\n";
        let generated = instrument(source, "file:///main.rs", true, &[], 1, true).generated.unwrap();
        let dir = std::env::temp_dir().join(format!("rustlive-threads-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("main.rs"), &generated).unwrap();
        std::fs::copy(
            concat!(env!("CARGO_MANIFEST_DIR"), "/../runtime/atomis_runtime.rs"),
            dir.join("atomis_runtime.rs"),
        )
        .unwrap();
        let compiled = std::process::Command::new("rustc")
            .args(["--edition", "2021", "-o"])
            .arg(dir.join("program"))
            .arg(dir.join("main.rs"))
            .output()
            .expect("rustc");
        assert!(compiled.status.success(), "{}\n{generated}", String::from_utf8_lossy(&compiled.stderr));
        let run = std::process::Command::new(dir.join("program")).output().expect("run");
        let _ = std::fs::remove_dir_all(&dir);
        let stdout = String::from_utf8(run.stdout).unwrap();
        let frames: Vec<&str> = stdout.strip_suffix('\u{1f}').unwrap_or(&stdout).split('\u{1f}').collect();
        assert_eq!(frames.len(), 8 * 200);
        for frame in frames {
            let (text, marker) = frame.split_once("\n\u{1e}ATOMIS_LOG:1:5:17:4:13:k:").unwrap_or_else(|| panic!("{frame:?}"));
            let (_, step) = text.rsplit_once(' ').unwrap();
            assert!(!text.contains('\n') && step == marker, "a line and its marker came apart: {frame:?}");
        }
    }

    /// `println!` panics when its write fails; the instrumented print must
    /// too, or a program that stopped there would carry on.
    #[test]
    #[cfg(target_os = "linux")]
    fn a_failed_print_still_panics() {
        let source = "fn main() {\n    println!(\"to a full disk\");\n    std::process::exit(7);\n}\n";
        let generated = instrument(source, "file:///main.rs", true, &[], 1, true).generated.unwrap();
        assert!(generated.contains("crate::atomis_print!("), "{generated}");
        let dir = std::env::temp_dir().join(format!("rustlive-full-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("main.rs"), &generated).unwrap();
        std::fs::copy(
            concat!(env!("CARGO_MANIFEST_DIR"), "/../runtime/atomis_runtime.rs"),
            dir.join("atomis_runtime.rs"),
        )
        .unwrap();
        let compiled = std::process::Command::new("rustc")
            .args(["--edition", "2021", "-o"])
            .arg(dir.join("program"))
            .arg(dir.join("main.rs"))
            .output()
            .expect("rustc");
        assert!(compiled.status.success(), "{}\n{generated}", String::from_utf8_lossy(&compiled.stderr));
        let full = std::fs::OpenOptions::new().write(true).open("/dev/full").unwrap();
        let run = std::process::Command::new(dir.join("program")).stdout(full).output().expect("run");
        let _ = std::fs::remove_dir_all(&dir);
        let stderr = String::from_utf8_lossy(&run.stderr);
        assert_eq!(run.status.code(), Some(101), "{stderr}");
        assert!(stderr.contains("failed printing to stdout"), "{stderr}");
    }

    #[test]
    fn cfg_gated_statements_keep_their_cfg() {
        must_compile(
            "fn main() {\n    #[cfg(feature = \"verbose\")] let level = 3;\n    #[cfg(not(debug_assertions))]\n    let mode = 1;\n    #[cfg(feature = \"verbose\")] println!(\"{level}\");\n    for i in 0..2 {\n        #[cfg(feature = \"verbose\")]\n        println!(\"{i}\");\n    }\n}\n",
        );
    }

    #[test]
    fn array_lengths_const_arguments_and_discriminants_are_const_contexts() {
        must_compile(
            "struct Buf<const N: usize>([u8; N]);\nenum E { A = { let a = 1; a }, B }\nfn main() {\n    let a = [0u8; { let n = 4; n }];\n    let b: Buf<{ let m = 2; m }> = Buf([0; 2]);\n    let t: [u8; { let k = 1; k }] = [7];\n    println!(\"{} {} {} {}\", a.len(), b.0.len(), t[0], E::B as i32);\n}\n",
        );
    }

    #[test]
    fn while_let_loops_never_borrow_their_scrutinee() {
        must_compile(
            "struct Node { val: i32, next: Option<Box<Node>> }\nfn main() {\n    let list = Some(Box::new(Node { val: 1, next: None }));\n    let mut current = list;\n    while let Some(node) = current {\n        println!(\"{}\", node.val);\n        current = node.next;\n    }\n    let mut stack = vec![3];\n    while let Some(top) = stack.last_mut() {\n        *top -= 1;\n        println!(\"top\");\n        if *top == 0 { stack.pop(); }\n    }\n    let mut i = 0;\n    while i < 2 {\n        println!(\"{i}\");\n        i += 1;\n    }\n}\n",
        );
    }

    #[test]
    fn a_loop_over_a_field_never_borrows_its_base() {
        must_compile(
            "struct P { n: i32, name: String }\nfn main() {\n    let mut p = P { n: 1, name: String::from(\"a\") };\n    while p.n > 0 {\n        let taken = p.name;\n        println!(\"{taken}\");\n        p.n -= 1;\n        p.name = String::new();\n    }\n}\n",
        );
    }

    #[test]
    fn a_crate_that_forbids_unsafe_code_still_builds() {
        must_compile("#![forbid(unsafe_code)]\nfn main() {\n    let x = 1;\n    println!(\"{x}\");\n}\n");
    }

    #[test]
    fn instrumented_sources_pass_through_unchanged() {
        let source = "fn main() { let x = 1; crate::atomis_probe!(\"a\", 1, 1, \"x\", &x); }\n";
        let output = instrument(source, "file:///main.rs", true, &[], 1, false);
        assert_eq!(output.generated.as_deref(), Some(source));
        assert!(output.probes.is_empty());
    }
}
