//! Zig compiler diagnostics + test discovery, mirrored from
//! DiagnosticMapper.ts and TestDiscovery.ts.


use regex::Regex;
use std::sync::OnceLock;

use crate::protocol::{AppDiagnostic, ProjectFile, Severity, TestCase};

fn compiler_location() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"^(.*\.zig):(\d+):(\d+): (error|warning|note): (.+)$").expect("static regex")
    })
}

fn location_anywhere() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"([^\s:]*\.zig):(\d+):(\d+)").expect("static regex"))
}

fn dirname(path: &str) -> &str {
    match path.rfind('/') {
        Some(index) => &path[..index],
        None => ".",
    }
}

fn generated_path_aliases(generated_path: &str) -> Vec<String> {
    let normalized = generated_path.replace('\\', "/");
    let parts: Vec<&str> = normalized.split('/').collect();
    let relative = if parts.len() >= 2 {
        parts[parts.len() - 2..].join("/")
    } else {
        normalized.clone()
    };
    if relative == normalized {
        vec![normalized]
    } else {
        vec![normalized, relative]
    }
}

/// The project path a compiler location names, and whether the compiler
/// read the instrumented copy there (`generated/`) rather than the user's
/// `src/` itself — the test build compiles `src/` through `test_root.zig`,
/// and only a generated column carries the instrumenter's insertions.
fn project_path_and_origin(path: &str, generated_path: &str) -> Option<(String, bool)> {
    let normalized = path.replace('\\', "/");
    let root = dirname(generated_path).replace('\\', "/");
    if let Some(rest) = normalized.strip_prefix(&format!("{root}/")) {
        return Some((format!("src/{rest}"), true));
    }
    let source_root = format!("{}/src", dirname(&root));
    if let Some(rest) = normalized.strip_prefix(&format!("{source_root}/")) {
        return Some((format!("src/{rest}"), false));
    }
    if normalized.starts_with("src/") && !normalized.contains("..") {
        return Some((normalized, false));
    }
    let marker = "generated/";
    if let Some(index) = normalized.rfind(marker) {
        return Some((format!("src/{}", &normalized[index + marker.len()..]), true));
    }
    if generated_path_aliases(generated_path).contains(&normalized) {
        let file = normalized.split('/').next_back().unwrap_or("main.zig");
        return Some((format!("src/{file}"), true));
    }
    None
}

struct Reference {
    path: String,
    line: u32,
    column: u32,
    generated: bool,
}

fn generated_reference(line: &str, generated_path: &str) -> Option<Reference> {
    for capture in location_anywhere().captures_iter(line) {
        let path = capture.get(1)?.as_str();
        let line_text = capture.get(2)?.as_str();
        let column_text = capture.get(3)?.as_str();
        if let Some((project_path, generated)) = project_path_and_origin(path, generated_path) {
            return Some(Reference {
                path: project_path,
                line: line_text.parse().ok()?,
                column: column_text.parse().ok()?,
                generated,
            });
        }
    }
    None
}

fn find_generated_reference(
    lines: &[&str],
    start_index: usize,
    generated_path: &str,
) -> Option<Reference> {
    for line in lines.iter().skip(start_index) {
        if let Some(capture) = compiler_location().captures(line) {
            let level = capture.get(4).map(|m| m.as_str());
            if level == Some("error") || level == Some("warning") {
                return None;
            }
        }
        if let Some(reference) = generated_reference(line, generated_path) {
            return Some(reference);
        }
    }
    None
}

fn compiler_severity(level: &str) -> Severity {
    match level {
        "error" => Severity::Error,
        "warning" => Severity::Warning,
        _ => Severity::Information,
    }
}

#[cfg(test)]
pub fn parse_compiler_diagnostics(stderr: &str, generated_path: &str) -> Vec<AppDiagnostic> {
    parse_compiler_diagnostics_with_origin(stderr, generated_path)
        .into_iter()
        .map(|(diagnostic, _)| diagnostic)
        .collect()
}

/// [`parse_compiler_diagnostics`], each with whether its position is in the
/// instrumented copy (see [`project_path_and_origin`]).
pub fn parse_compiler_diagnostics_with_origin(stderr: &str, generated_path: &str) -> Vec<(AppDiagnostic, bool)> {
    let mut diagnostics = Vec::new();
    let lines: Vec<&str> = stderr.split(['\n']).map(|l| l.trim_end_matches('\r')).collect();
    for (index, line) in lines.iter().enumerate() {
        let Some(capture) = compiler_location().captures(line) else {
            continue;
        };
        let path = capture.get(1).map(|m| m.as_str()).unwrap_or_default();
        let line_text = capture.get(2).map(|m| m.as_str()).unwrap_or_default();
        let column_text = capture.get(3).map(|m| m.as_str()).unwrap_or_default();
        let level = capture.get(4).map(|m| m.as_str()).unwrap_or_default();
        let message = capture.get(5).map(|m| m.as_str()).unwrap_or_default();
        let located = project_path_and_origin(path, generated_path);
        let project_path = located.as_ref().map(|(path, _)| path.clone());
        let reference = if project_path.is_some() {
            None
        } else {
            find_generated_reference(&lines, index + 1, generated_path)
        };
        let diagnostic_path = reference
            .as_ref()
            .map(|r| r.path.clone())
            .or_else(|| project_path.clone());
        let generated = reference
            .as_ref()
            .map(|r| r.generated)
            .or_else(|| located.as_ref().map(|(_, generated)| *generated))
            .unwrap_or(false);
        diagnostics.push((AppDiagnostic {
            message: if project_path.is_some() {
                message.to_string()
            } else {
                format!("{message} ({path})")
            },
            path: diagnostic_path,
            severity: compiler_severity(level),
            line: reference
                .as_ref()
                .map(|r| r.line)
                .unwrap_or_else(|| line_text.parse().unwrap_or(1)),
            column: reference
                .as_ref()
                .map(|r| r.column)
                .unwrap_or_else(|| column_text.parse().unwrap_or(1)),
            end_line: None,
            end_column: None,
            code: None,
            source: Some("zig".to_string()),
        }, generated));
    }
    let mut seen = std::collections::HashSet::new();
    diagnostics.retain(|(d, _)| {
        seen.insert(format!(
            "{}:{}:{}:{:?}:{}",
            d.path.as_deref().unwrap_or(""),
            d.line,
            d.column,
            d.severity,
            d.message
        ))
    });
    diagnostics
}

// ── Test discovery (TestDiscovery.ts) ──

fn string_test() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"^(\s*)test\s+"((?:[^"\\]|\\.)*)""#).expect("static regex"))
}

fn decl_test() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^(\s*)test\s+([A-Za-z_][A-Za-z0-9_]*)\s*\{").expect("static regex"))
}

fn unescape_title(raw: &str) -> String {
    let mut out = String::new();
    let mut chars = raw.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            if let Some(next) = chars.next() {
                out.push(next);
            }
        } else {
            out.push(c);
        }
    }
    out
}

/// Finds `test "…"` and `test identifier {` blocks in the visible sources.
pub fn discover_tests(files: &[ProjectFile]) -> Vec<TestCase> {
    let mut tests = Vec::new();
    for file in files {
        if !file.path.ends_with(".zig") {
            continue;
        }
        for (index, line) in file.source.split('\n').enumerate() {
            let string_match = string_test().captures(line);
            let decl_match = if string_match.is_some() {
                None
            } else {
                decl_test().captures(line)
            };
            let Some(capture) = string_match.as_ref().or(decl_match.as_ref()) else {
                continue;
            };
            let indent = capture.get(1).map(|m| m.as_str().len()).unwrap_or(0);
            let title = capture.get(2).map(|m| m.as_str()).unwrap_or_default();
            tests.push(TestCase {
                test_id: format!("{}:{}", file.path, index + 1),
                path: format!("src/{}", file.path),
                name: if string_match.is_some() {
                    unescape_title(title)
                } else {
                    title.to_string()
                },
                line: (index + 1) as u32,
                column: (indent + 1) as u32,
            });
        }
    }
    tests
}

/// Maps a runner-reported qualified name back to a discovered test case.
pub fn match_runner_name<'a>(catalog: &'a [TestCase], runner_name: &str) -> Option<&'a TestCase> {
    const MARKER: &str = ".test.";
    let expected_prefix = |path: &str| -> String {
        path.strip_suffix(".zig")
            .unwrap_or(path)
            .replace('/', ".")
    };
    let mut marker_index = runner_name.find(MARKER);
    while let Some(index) = marker_index {
        let prefix = &runner_name[..index];
        let title = &runner_name[index + MARKER.len()..];
        if let Some(matched) = catalog
            .iter()
            .find(|c| expected_prefix(&c.path) == prefix && c.name == title)
        {
            return Some(matched);
        }
        marker_index = runner_name[index + 1..]
            .find(MARKER)
            .map(|next| index + 1 + next);
    }
    let fallback_title = match runner_name.find(MARKER) {
        Some(index) => &runner_name[index + MARKER.len()..],
        None => runner_name.split('.').next_back().unwrap_or(runner_name),
    };
    catalog.iter().find(|c| c.name == fallback_title)
}

#[cfg(test)]
mod origin_tests {
    use super::*;

    #[test]
    fn a_test_build_error_in_src_is_not_a_generated_position() {
        // The run build reads generated/; the test build compiles src/
        // through test_root.zig. Both normalize to src/main.zig.
        let stderr = "/s/generated/main.zig:3:5: error: use of undeclared identifier 'x'\n\
                      /s/src/main.zig:9:2: error: expected ';' after statement\n\
                      /usr/lib/zig/std/fmt.zig:10:3: error: too few arguments\n\
                      referenced by:\n    main: /s/generated/main.zig:4:20\n";
        let parsed = parse_compiler_diagnostics_with_origin(stderr, "/s/generated/main.zig");
        let summary: Vec<_> = parsed
            .iter()
            .map(|(d, generated)| (d.path.as_deref().unwrap_or(""), d.line, *generated))
            .collect();
        assert_eq!(
            summary,
            vec![("src/main.zig", 3, true), ("src/main.zig", 9, false), ("src/main.zig", 4, true)]
        );
    }
}

#[cfg(test)]
mod discovery_tests {
    use super::*;

    fn file(path: &str, source: &str) -> ProjectFile {
        ProjectFile { path: path.into(), uri: format!("file:///ws/src/{path}"), source: source.into() }
    }

    fn case(path: &str, name: &str) -> TestCase {
        TestCase { test_id: format!("{path}:1"), path: format!("src/{path}"), name: name.into(), line: 1, column: 1 }
    }

    #[test]
    fn string_and_declaration_tests_are_found_where_they_are() {
        let files = [
            file(
                "main.zig",
                "const std = @import(\"std\");\ntest \"adds \\\"two\\\" numbers\" {}\n    test decl_name {\n}\n// test \"commented\" {}\n",
            ),
            file("util/math.zig", "test \"mul\" {}\n"),
            file("notes.txt", "test \"not zig\" {}\n"),
        ];
        let found = discover_tests(&files);
        let summary: Vec<(&str, &str, u32, u32)> = found
            .iter()
            .map(|test| (test.test_id.as_str(), test.name.as_str(), test.line, test.column))
            .collect();
        assert_eq!(
            summary,
            [
                ("main.zig:2", "adds \"two\" numbers", 2, 1),
                ("main.zig:3", "decl_name", 3, 5),
                ("util/math.zig:1", "mul", 1, 1),
            ]
        );
        assert_eq!(found[2].path, "src/util/math.zig");
    }

    #[test]
    fn escapes_in_a_title_keep_the_escaped_character() {
        assert_eq!(unescape_title(r#"say \"hi\""#), r#"say "hi""#);
        assert_eq!(unescape_title(r"back\\slash"), r"back\slash");
        assert_eq!(unescape_title("plain"), "plain");
        // A lone trailing backslash is dropped rather than kept.
        assert_eq!(unescape_title("end\\"), "end");
    }

    #[test]
    fn runner_names_map_back_to_their_own_file_first() {
        let catalog = [case("main.zig", "adds"), case("util/math.zig", "adds"), case("main.zig", "a.test.b")];
        // Qualified by module: the file decides between two equal titles.
        let matched = match_runner_name(&catalog, "src.util.math.test.adds").expect("match");
        assert_eq!(matched.path, "src/util/math.zig");
        let matched = match_runner_name(&catalog, "src.main.test.adds").expect("match");
        assert_eq!(matched.path, "src/main.zig");
        // A title that itself contains ".test.".
        assert_eq!(match_runner_name(&catalog, "src.main.test.a.test.b").expect("match").name, "a.test.b");
        // An unknown module still finds the title; an unknown title nothing.
        assert_eq!(match_runner_name(&catalog, "elsewhere.test.adds").expect("match").path, "src/main.zig");
        assert!(match_runner_name(&catalog, "src.main.test.missing").is_none());
        // No marker at all: the last segment is the title.
        assert_eq!(match_runner_name(&catalog, "decltest.adds").expect("match").name, "adds");
    }
}
