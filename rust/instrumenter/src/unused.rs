//! The variables that rustc refuses because nobody reads them.
//!
//! A probe reads the variable, so in a file with `#![deny(unused_variables)]`
//! the error was gone and a program that rustc refuses ran. Without such an
//! attribute it is a warning, and the value is shown.
//!
//! What is found here has no probe, and rustc says the rest. So where this
//! cannot know (`p.x = 1` is a use if `p` is a reference), it takes a name
//! as used: the worst is what happened before.

use std::collections::HashSet;

use proc_macro2::{TokenStream, TokenTree};
use syn::ext::IdentExt;
use syn::visit::Visit;

/// Macros where `name = value` is an argument, and `{name}` in the text is
/// that argument.
const FORMAT_MACROS: [&str; 14] = [
    "print", "println", "eprint", "eprintln", "format", "format_args", "write", "writeln", "panic", "assert",
    "assert_eq", "assert_ne", "todo", "unreachable",
];

#[derive(Clone, Copy, PartialEq)]
enum Level {
    Allow,
    Warn,
    /// `deny` and `forbid`; and `expect`, which wants the warning there.
    Refuse,
}

#[derive(Clone, Copy)]
struct Lints {
    unused: Level,
    warnings: bool,
}

impl Lints {
    fn read(&mut self, attrs: &[syn::Attribute]) {
        for attr in attrs {
            let path = attr.path();
            let level = if path.is_ident("allow") {
                Level::Allow
            } else if path.is_ident("warn") {
                Level::Warn
            } else if path.is_ident("deny") || path.is_ident("forbid") || path.is_ident("expect") {
                Level::Refuse
            } else {
                continue;
            };
            let names = attr.parse_args_with(syn::punctuated::Punctuated::<syn::Meta, syn::Token![,]>::parse_terminated);
            for name in names.iter().flatten() {
                if name.path().is_ident("unused") || name.path().is_ident("unused_variables") {
                    self.unused = level;
                } else if name.path().is_ident("warnings") {
                    self.warnings = level == Level::Refuse;
                }
            }
        }
    }

    fn refuse(self) -> bool {
        self.unused == Level::Refuse || self.unused == Level::Warn && self.warnings
    }
}

struct Binding {
    name: String,
    start: usize,
    /// How many closures it is inside of: one that writes a variable of the
    /// outside uses it.
    closures: usize,
    /// Under a `#[cfg]`: the one before it may be the one that is there.
    conditional: bool,
    refused: bool,
    used: bool,
}

struct Names {
    bindings: Vec<Binding>,
    /// The bindings that can be named here, the nearest last.
    scope: Vec<usize>,
    closures: usize,
    conditional: bool,
    lints: Lints,
}

/// Where the names start that have no use and that rustc refuses for it.
/// `crate_attributes`: the inner attributes of the root of the crate, for a
/// file that is a module of it.
pub fn refused(file: &syn::File, source: &str, crate_attributes: &str) -> HashSet<usize> {
    // Nearly every file ends here.
    if !["deny", "forbid", "expect"].iter().any(|word| source.contains(word) || crate_attributes.contains(word)) {
        return HashSet::new();
    }
    let mut lints = Lints { unused: Level::Warn, warnings: false };
    if let Ok(root) = syn::parse_file(crate_attributes) {
        lints.read(&root.attrs);
    }
    lints.read(&file.attrs);
    let mut names = Names { bindings: Vec::new(), scope: Vec::new(), closures: 0, conditional: false, lints };
    names.visit_file(file);
    names.bindings.iter().filter(|binding| binding.refused && !binding.used).map(|binding| binding.start).collect()
}

impl Names {
    /// Marks what the name may stand for here: the nearest binding, and the
    /// ones before it while they are under a `#[cfg]`.
    fn mark(&mut self, name: &str, uses: impl Fn(&Binding) -> bool) {
        for at in self.scope.iter().rev() {
            let binding = &mut self.bindings[*at];
            if binding.name == name {
                binding.used |= uses(binding);
                if !binding.conditional {
                    return;
                }
            }
        }
    }

    fn read(&mut self, name: &str) {
        self.mark(name, |_| true);
    }

    /// `x = 1` and `x += 1`; whether the left side was a name.
    fn write(&mut self, left: &syn::Expr) -> bool {
        match left {
            syn::Expr::Paren(inside) => self.write(&inside.expr),
            syn::Expr::Path(path) => {
                let Some(name) = path.path.get_ident() else { return false };
                let closures = self.closures;
                self.mark(&name.unraw().to_string(), |binding| binding.closures != closures);
                true
            }
            _ => false,
        }
    }

    /// What is declared in `visit` ends with it.
    fn scoped(&mut self, visit: impl FnOnce(&mut Self)) {
        let outside = self.scope.len();
        visit(self);
        self.scope.truncate(outside);
    }

    fn with_attributes(&mut self, attrs: &[syn::Attribute], visit: impl FnOnce(&mut Self)) {
        let saved = self.lints;
        self.lints.read(attrs);
        visit(self);
        self.lints = saved;
    }

    fn function(&mut self, attrs: &[syn::Attribute], signature: &syn::Signature, body: Option<&syn::Block>) {
        self.with_attributes(attrs, |names| {
            names.scoped(|names| {
                names.visit_signature(signature);
                if let Some(body) = body {
                    names.visit_block(body);
                }
            });
        });
    }

    fn tokens(&mut self, tokens: TokenStream, arguments: bool) {
        let tokens: Vec<TokenTree> = tokens.into_iter().collect();
        let is = |at: usize, wanted: char| matches!(tokens.get(at), Some(TokenTree::Punct(punct)) if punct.as_char() == wanted);
        let mut named = HashSet::new();
        for (at, token) in tokens.iter().enumerate() {
            let TokenTree::Ident(ident) = token else { continue };
            let name = ident.unraw().to_string();
            if arguments && is(at + 1, '=') && !is(at + 2, '=') && !is(at + 2, '>') {
                named.insert(name);
            } else if at == 0 || !is(at - 1, '.') || at > 1 && is(at - 2, '.') {
                // Not a field or a method; `..x` is a use.
                self.read(&name);
            }
        }
        for token in tokens {
            match token {
                TokenTree::Group(group) => self.tokens(group.stream(), false),
                TokenTree::Literal(literal) => {
                    if let syn::Lit::Str(text) = syn::Lit::new(literal) {
                        for name in names_in_text(&text.value()) {
                            if !named.contains(&name) {
                                self.read(&name);
                            }
                        }
                    }
                }
                _ => {}
            }
        }
    }
}

/// The names in a format: `a`, `w` and `p` in `"{a:w$.p$} {{no}}"`.
fn names_in_text(text: &str) -> Vec<String> {
    let mut names = Vec::new();
    let mut rest = text;
    while let Some(open) = rest.find('{') {
        rest = &rest[open + 1..];
        if let Some(after) = rest.strip_prefix('{') {
            rest = after;
            continue;
        }
        let inside = &rest[..rest.find('}').unwrap_or(rest.len())];
        let (name, format) = inside.split_once(':').unwrap_or((inside, ""));
        names.push(name.trim().to_string());
        for part in format.split('$') {
            let start = part.rfind(|c: char| !c.is_alphanumeric() && c != '_').map_or(0, |at| at + 1);
            names.push(part.get(start..).unwrap_or("").to_string());
        }
    }
    names
}

impl<'ast> Visit<'ast> for Names {
    /// An item inside a function cannot name what is around it, but a
    /// `macro_rules!` can.
    fn visit_item(&mut self, item: &'ast syn::Item) {
        if matches!(item, syn::Item::Macro(_)) {
            return syn::visit::visit_item(self, item);
        }
        let outside = std::mem::take(&mut self.scope);
        syn::visit::visit_item(self, item);
        self.scope = outside;
    }

    fn visit_item_fn(&mut self, item: &'ast syn::ItemFn) {
        self.function(&item.attrs, &item.sig, Some(&item.block));
    }

    fn visit_impl_item_fn(&mut self, item: &'ast syn::ImplItemFn) {
        self.function(&item.attrs, &item.sig, Some(&item.block));
    }

    fn visit_trait_item_fn(&mut self, item: &'ast syn::TraitItemFn) {
        self.function(&item.attrs, &item.sig, item.default.as_ref());
    }

    fn visit_item_mod(&mut self, item: &'ast syn::ItemMod) {
        self.with_attributes(&item.attrs, |names| syn::visit::visit_item_mod(names, item));
    }

    fn visit_item_impl(&mut self, item: &'ast syn::ItemImpl) {
        self.with_attributes(&item.attrs, |names| syn::visit::visit_item_impl(names, item));
    }

    fn visit_item_trait(&mut self, item: &'ast syn::ItemTrait) {
        self.with_attributes(&item.attrs, |names| syn::visit::visit_item_trait(names, item));
    }

    fn visit_block(&mut self, block: &'ast syn::Block) {
        self.scoped(|names| syn::visit::visit_block(names, block));
    }

    fn visit_local(&mut self, local: &'ast syn::Local) {
        // `let x = x + 1` reads the `x` before it.
        if let Some(init) = &local.init {
            self.visit_expr(&init.expr);
            if let Some((_, other)) = &init.diverge {
                self.visit_expr(other);
            }
        }
        self.conditional = local.attrs.iter().any(|attr| attr.path().is_ident("cfg"));
        self.with_attributes(&local.attrs, |names| names.visit_pat(&local.pat));
        self.conditional = false;
    }

    fn visit_pat_ident(&mut self, pat: &'ast syn::PatIdent) {
        let name = pat.ident.unraw().to_string();
        self.scope.push(self.bindings.len());
        self.bindings.push(Binding {
            refused: self.lints.refuse() && !name.starts_with('_'),
            name,
            start: pat.ident.span().byte_range().start,
            closures: self.closures,
            conditional: self.conditional,
            used: false,
        });
        syn::visit::visit_pat_ident(self, pat);
    }

    fn visit_expr_closure(&mut self, node: &'ast syn::ExprClosure) {
        self.closures += 1;
        self.scoped(|names| syn::visit::visit_expr_closure(names, node));
        self.closures -= 1;
    }

    fn visit_expr_async(&mut self, node: &'ast syn::ExprAsync) {
        self.closures += 1;
        syn::visit::visit_expr_async(self, node);
        self.closures -= 1;
    }

    fn visit_arm(&mut self, arm: &'ast syn::Arm) {
        self.scoped(|names| syn::visit::visit_arm(names, arm));
    }

    fn visit_expr_let(&mut self, node: &'ast syn::ExprLet) {
        self.visit_expr(&node.expr);
        self.visit_pat(&node.pat);
    }

    fn visit_expr_if(&mut self, node: &'ast syn::ExprIf) {
        self.scoped(|names| {
            names.visit_expr(&node.cond);
            names.visit_block(&node.then_branch);
        });
        if let Some((_, other)) = &node.else_branch {
            self.visit_expr(other);
        }
    }

    fn visit_expr_while(&mut self, node: &'ast syn::ExprWhile) {
        self.scoped(|names| syn::visit::visit_expr_while(names, node));
    }

    fn visit_expr_for_loop(&mut self, node: &'ast syn::ExprForLoop) {
        self.visit_expr(&node.expr);
        self.scoped(|names| {
            names.visit_pat(&node.pat);
            names.visit_block(&node.body);
        });
    }

    fn visit_expr_path(&mut self, node: &'ast syn::ExprPath) {
        if let Some(name) = node.path.get_ident() {
            self.read(&name.unraw().to_string());
        }
    }

    fn visit_expr_assign(&mut self, node: &'ast syn::ExprAssign) {
        self.visit_expr(&node.right);
        if !self.write(&node.left) {
            self.visit_expr(&node.left);
        }
    }

    fn visit_expr_binary(&mut self, node: &'ast syn::ExprBinary) {
        use syn::BinOp::*;
        self.visit_expr(&node.right);
        let writes = matches!(
            node.op,
            AddAssign(_) | SubAssign(_) | MulAssign(_) | DivAssign(_) | RemAssign(_) | BitXorAssign(_) | BitAndAssign(_)
                | BitOrAssign(_) | ShlAssign(_) | ShrAssign(_)
        );
        if !writes || !self.write(&node.left) {
            self.visit_expr(&node.left);
        }
    }

    fn visit_macro(&mut self, node: &'ast syn::Macro) {
        let name = node.path.segments.last().map(|segment| segment.ident.to_string()).unwrap_or_default();
        self.tokens(node.tokens.clone(), FORMAT_MACROS.contains(&name.as_str()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn refused_in(source: &str, crate_attributes: &str) -> Vec<String> {
        let file = syn::parse_file(source).expect("a program");
        let mut starts: Vec<usize> = refused(&file, source, crate_attributes).into_iter().collect();
        starts.sort_unstable();
        starts
            .into_iter()
            .map(|start| source[start..].chars().take_while(|c| c.is_alphanumeric() || *c == '_').collect())
            .collect()
    }

    /// The names that end in `bad` are the ones that rustc 1.100 refuses.
    const BODY: &str = r#"fn main() {
    let plain_bad = 1;
    let mut assigned_bad = 1;
    assigned_bad = 2;
    let mut op_bad = 1;
    op_bad += 1;
    let mut elem = [1, 2];
    elem[0] = 3;
    let shadowed_bad = 1;
    let (shadowed_bad, other) = (1, 2);
    let again = 1;
    let again = again + other;
    println!("{again}");
    let inline = 3;
    println!("{inline:>4}");
    let quoted_bad = 3;
    println!("{{quoted_bad}}");
    let closed = 4;
    let f_bad = || closed;
    let mut set = 0;
    let mut g = || set = 1;
    g();
    for turn_bad in 0..2 { println!("a"); }
    for turn in 0..2 { println!("{}", turn); }
    let _under = 1;
    #[allow(unused_variables)]
    let allowed = 1;
    let inner_bad = 1;
    { let inner_bad = 2; println!("{}", inner_bad); }
    let named = 1;
    println!("{x}", x = named);
    let only_named_bad = 1;
    println!("{only_named_bad}", only_named_bad = 2);
    let (width, p) = (5, 1);
    println!("{:width$.p$}", 1.5);
    let end = 2;
    let field = [1, 2, 3];
    assert!(matches!(field[..end], [_, _]));
    let x = 1;
    let point = Point { x };
    if let Some(value) = point.get() && value > 1 { println!("{}", value); }
    match 3 { n if n > 2 => println!("{n}"), _ => {} }
    let raw = 1;
    foo(r#raw);
    #[cfg(unix)]
    let twin = 1;
    #[cfg(not(unix))]
    let twin = 2;
    foo(twin);
    let taken = 1;
    macro_rules! take { () => { foo(taken) }; }
    take!();
}
"#;

    #[test]
    fn a_name_without_a_use_is_found() {
        let want = [
            "plain_bad", "assigned_bad", "op_bad", "shadowed_bad", "shadowed_bad", "quoted_bad", "f_bad", "turn_bad", "inner_bad",
            "only_named_bad",
        ];
        for attribute in ["#![deny(unused_variables)]", "#![forbid(unused)]", "#![deny(warnings)]", "#![deny(missing_docs, unused, reason = \"a\")]"] {
            assert_eq!(refused_in(&format!("{attribute}\n{BODY}"), ""), want, "{attribute}");
            assert_eq!(refused_in(BODY, attribute), want, "in the root: {attribute}");
        }
    }

    #[test]
    fn a_warning_is_not_an_error() {
        for attribute in ["", "#![warn(unused_variables)]", "#![deny(missing_docs)]", "#![deny(warnings)]\n#![allow(unused)]"] {
            assert!(refused_in(&format!("{attribute}\n{BODY}"), "").is_empty(), "{attribute}");
        }
        assert!(refused_in(&format!("#![allow(unused)]\n{BODY}"), "#![deny(unused)]").is_empty());
    }

    #[test]
    fn the_nearest_attribute_counts() {
        let source = "fn a() { let one = 1; }\n#[deny(unused)]\nfn b() { let two = 1; #[warn(unused)] let three = 1; }\n\
                      #[deny(warnings)]\nmod m { impl S { fn c(&self) { let four = 1; } } #[allow(unused_variables)] fn d() { let five = 1; } }\n\
                      fn e() { #[expect(unused_variables)] let six = 1; fn deep() { let seven = 1; } }\n";
        assert_eq!(refused_in(source, ""), ["two", "four", "six"]);
    }
}
