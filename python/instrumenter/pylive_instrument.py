#!/usr/bin/env python3
"""pylive-instrument: the Atomis source instrumenter for Python.

Mirrors the runzig/rustlive/golive/tslive contract — parse one file with the
stdlib `ast` module, record probe insertion points for simple assignments
(module level included: module bodies are executable) and source markers for
direct `print` statements, then splice the calls into the ORIGINAL text so
the generated copy keeps every byte and the exact newline count. `ast`
column offsets are UTF-8 byte offsets, so lines are spliced as bytes.
"""

import ast
import json
import os
import re
import sys

MAX_SOURCE_BYTES = 1024 * 1024
FNV_OFFSET = 0xCBF29CE484222325
FNV_PRIME = 0x100000001B3
MASK = 0xFFFFFFFFFFFFFFFF


def _fnv1a64(text):
    value = FNV_OFFSET
    for byte in text.encode("utf-8"):
        value ^= byte
        value = (value * FNV_PRIME) & MASK
    return format(value, "016x")


def _probe_id(uri, start_byte, end_byte, name):
    key = f"pylive-v1|{uri}|{start_byte}-{end_byte}|{name}"
    return _fnv1a64(key) + _fnv1a64(key + "|2")


_SCOPES = (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)
# Where a statement has statements of its own.
_BLOCKS = ("body", "orelse", "finalbody", "handlers", "cases")


def _taken_names(statements, into_scopes, shared=None):
    """The names that Python takes away in `statements`: with `del`, and at
    the end of an `except … as name`. `into_scopes`: also in the functions
    and classes in there, and then `shared` gets the names that one of them
    has with `global` or `nonlocal`. Only statements do any of this, so
    expressions, which are most of a tree, are not looked at."""
    names = set()
    waiting = list(statements)
    while waiting:
        node = waiting.pop()
        kind = type(node)
        if kind is ast.Delete:
            targets = list(node.targets)
            while targets:
                target = targets.pop()
                if isinstance(target, ast.Name):
                    names.add(target.id)
                elif isinstance(target, (ast.Tuple, ast.List)):
                    targets.extend(target.elts)
        elif kind is ast.ExceptHandler:
            if node.name:
                names.add(node.name)
        elif kind in (ast.Global, ast.Nonlocal):
            if shared is not None:
                shared.update(node.names)
        elif kind in _SCOPES and not into_scopes:
            continue
        for block in _BLOCKS:
            waiting.extend(getattr(node, block, ()))
    return names


class Collector(ast.NodeVisitor):
    def __init__(self, uri, file_id, auto_inspect, manual_ids, line_starts, taken_by_others=frozenset()):
        self.uri = uri
        self.file_id = file_id
        self.auto_inspect = auto_inspect
        self.manual_ids = set(manual_ids)
        self.line_starts = line_starts
        self.probes = []
        self.insertions = []
        # The loops around the node being visited, the innermost last: line,
        # column, variable, and whether the variable may be gone in there.
        self.loops = []
        self.in_class = False
        # Names that a function takes away from the scope they are of.
        self.taken_by_others = taken_by_others

    def _offset(self, lineno, col_offset):
        return self.line_starts[lineno - 1] + col_offset

    def _record(self, name_node, statement, reason=None):
        name = name_node.id
        start_byte = self._offset(name_node.lineno, name_node.col_offset)
        end_byte = self._offset(
            name_node.end_lineno or name_node.lineno,
            name_node.end_col_offset or name_node.col_offset,
        )
        probe_id = _probe_id(self.uri, start_byte, end_byte, name)
        active = reason is None and (
            self.auto_inspect or probe_id in self.manual_ids
        )
        probe = {
            "probeId": probe_id,
            "name": name,
            "supported": reason is None,
            "originalRange": {
                "startLine": name_node.lineno,
                "startColumn": name_node.col_offset + 1,
                "endLine": name_node.end_lineno or name_node.lineno,
                "endColumn": (name_node.end_col_offset or name_node.col_offset)
                + 1,
                "startByte": start_byte,
                "endByte": end_byte,
            },
            "mode": "auto" if self.auto_inspect else "manual",
        }
        if reason is not None:
            probe["reason"] = reason
        if active:
            end_line = statement.end_lineno or statement.lineno
            end_col = statement.end_col_offset or 0
            probe["insertionByte"] = self._offset(end_line, end_col)
            self.insertions.append(
                (
                    end_line,
                    end_col,
                    '; _atomis_probe("%s", %d, %d, "%s", %s)'
                    % (
                        probe_id,
                        name_node.lineno,
                        name_node.col_offset + 1,
                        name,
                        name,
                    ),
                )
            )
        self.probes.append(probe)

    def visit_Assign(self, node):
        if len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            self._record(node.targets[0], node)
        elif len(node.targets) == 1 and isinstance(
            node.targets[0], (ast.Tuple, ast.List)
        ):
            first = next(
                (
                    element
                    for element in node.targets[0].elts
                    if isinstance(element, ast.Name)
                ),
                None,
            )
            if first is not None:
                self._record(first, node, "destructuring pattern")
        elif len(node.targets) > 1 and isinstance(node.targets[0], ast.Name):
            self._record(node.targets[0], node, "multiple assignment")
        self.generic_visit(node)

    def visit_AnnAssign(self, node):
        if isinstance(node.target, ast.Name):
            if node.value is not None:
                self._record(node.target, node)
            else:
                self._record(node.target, node, "declaration without initializer")
        self.generic_visit(node)

    def _visit_loop(self, node, variable):
        # Only the body runs with the loop's variable bound: the `else`
        # runs after (for an empty `for`, the variable never existed), and
        # the condition/iterable before.
        for field, value in ast.iter_fields(node):
            if field == "body":
                continue
            self._visit_field(value)
        may_be_gone = variable != "" and (
            variable in self.taken_by_others or variable in _taken_names(node.body, False)
        )
        if may_be_gone and self.in_class:
            # It is read by a function (see visit_Expr), and a function
            # does not see the names of a class.
            variable = ""
        self.loops.append((node.lineno, node.col_offset + 1, variable, may_be_gone))
        self._visit_field(node.body)
        self.loops.pop()

    def _visit_field(self, value):
        if isinstance(value, list):
            for item in value:
                if isinstance(item, ast.AST):
                    self.visit(item)
        elif isinstance(value, ast.AST):
            self.visit(value)

    def _visit_scope(self, node):
        # A nested function, class or lambda has its own locals: a marker in
        # there naming the loop variable reads a variable of that scope (an
        # UnboundLocalError if it is assigned there later) or none at all.
        saved = self.loops, self.in_class
        self.loops, self.in_class = [], isinstance(node, ast.ClassDef)
        self.generic_visit(node)
        self.loops, self.in_class = saved

    def visit_ExceptHandler(self, node):
        # In `except … as name` the name is the exception, not the value of
        # a loop that has a variable of the same name.
        if not self.loops or node.name is None or self.loops[-1][2] != node.name:
            return self.generic_visit(node)
        loop = self.loops[-1]
        self.loops[-1] = (loop[0], loop[1], "", False)
        self.generic_visit(node)
        self.loops[-1] = loop

    visit_Lambda = _visit_scope
    visit_ClassDef = _visit_scope
    visit_FunctionDef = _visit_scope
    visit_AsyncFunctionDef = _visit_scope

    def visit_For(self, node):
        variable = ""
        if isinstance(node.target, ast.Name):
            variable = node.target.id
        elif isinstance(node.target, ast.Tuple):
            first = next(
                (
                    element
                    for element in node.target.elts
                    if isinstance(element, ast.Name)
                ),
                None,
            )
            if first is not None:
                variable = first.id
        self._visit_loop(node, variable)

    visit_AsyncFor = visit_For

    def visit_While(self, node):
        # The leftmost operand down to a plain name, like the other
        # instrumenters: `self` in `while self.running` or `len` in
        # `while len(queue)` is not what the loop is about.
        test = node.test
        while True:
            if isinstance(test, ast.UnaryOp):
                test = test.operand
            elif isinstance(test, ast.Compare):
                test = test.left
            elif isinstance(test, ast.BinOp):
                test = test.left
            elif isinstance(test, ast.BoolOp):
                test = test.values[0]
            elif isinstance(test, (ast.Attribute, ast.Subscript)):
                test = test.value
            else:
                break
        variable = test.id if isinstance(test, ast.Name) and test.id not in ("self", "cls") else ""
        self._visit_loop(node, variable)

    @staticmethod
    def _print_fd(call):
        """Where a print writes: 1, 2 for `file=sys.stderr`, or None for a
        file of the program's own, which must not get markers. A literal
        `file=None` is print's default: stdout."""
        target = next((keyword.value for keyword in call.keywords if keyword.arg == "file"), None)
        if target is None or (isinstance(target, ast.Constant) and target.value is None):
            return 1
        if (
            isinstance(target, ast.Attribute)
            and isinstance(target.value, ast.Name)
            and target.value.id == "sys"
            and target.attr in ("stdout", "stderr")
        ):
            return 1 if target.attr == "stdout" else 2
        return None

    def visit_Expr(self, node):
        call = node.value
        if (
            isinstance(call, ast.Call)
            and isinstance(call.func, ast.Name)
            and call.func.id == "print"
            and self._print_fd(call) is not None
        ):
            fd = self._print_fd(call)
            enclosing = self.loops[-1] if self.loops else None
            # `print(a)` → `_atomis_print(print, 1, F, L, C)(a)`: the
            # runtime's print writes the text and its marker in ONE write,
            # under a lock. A marker written after the call raced every
            # other thread's output, and a line took another's location.
            # `print` is still looked up where the program wrote it, first,
            # as the call did: a print of the program's own (a parameter, an
            # import, a patched builtin) is the one called, and the runtime
            # then writes the marker after it, as before.
            if enclosing and enclosing[2]:
                loop_line, loop_col, variable, may_be_gone = enclosing
                # A variable that a `del` or an `except … as` of the body
                # takes away may not be there at this print, and its name
                # alone would raise. Only then it is read by a function,
                # which the runtime calls and can answer for.
                prefix = "_atomis_print_loop_read(" if may_be_gone else "_atomis_print_loop("
                suffix = ', %d, %d, %d, %d, %d, %d, "%s", %s)' % (
                    fd,
                    self.file_id,
                    node.lineno,
                    node.col_offset + 1,
                    loop_line,
                    loop_col,
                    variable,
                    "lambda: " + variable if may_be_gone else variable,
                )
            else:
                prefix = "_atomis_print("
                suffix = ", %d, %d, %d, %d)" % (fd, self.file_id, node.lineno, node.col_offset + 1)
            self.insertions.append((call.func.lineno, call.func.col_offset, prefix))
            self.insertions.append((call.func.end_lineno, call.func.end_col_offset, suffix))
        self.generic_visit(node)


# Where Python's tokenizer ends a line: `\r\n`, `\n`, and a lone `\r` too.
# Splitting at `\n` only put a line after a lone `\r` inside the one
# before it, so its columns and probes were counted from the wrong start.
_LINE_BREAK = re.compile(r"(\r\n|\r|\n)")


def _python_lines(source):
    """The source's lines and the break after each (the last has none),
    as `ast.parse` numbers them."""
    parts = _LINE_BREAK.split(source)
    return parts[0::2], parts[1::2] + [""]


def _editor_column(source, lineno, offset):
    """A SyntaxError's offset (code points) as the editor counts it, in
    UTF-16 code units: an emoji before the error is two columns there."""
    if not lineno or not offset:
        return offset or 1
    lines, _ = _python_lines(source)
    if lineno > len(lines):
        return offset
    before = lines[lineno - 1][: offset - 1]
    return len(before.encode("utf-16-le")) // 2 + max(0, offset - 1 - len(before)) + 1


def instrument(source, uri, auto_inspect, manual_ids, file_id):
    if (
        "; _atomis_probe(\"" in source
        or "; _atomis_log(" in source
        or "; _atomis_log_loop(" in source
        or "_atomis_print(print, " in source
        or "_atomis_print_loop(print, " in source
        or "_atomis_print_loop_read(print, " in source
    ):
        return {"generated": source, "probes": [], "parseDiagnostics": []}
    try:
        tree = ast.parse(source)
    except SyntaxError as error:
        return {
            "generated": None,
            "probes": [],
            "parseDiagnostics": [
                {
                    "message": error.msg or "invalid syntax",
                    "line": error.lineno or 1,
                    "column": _editor_column(source, error.lineno, error.offset),
                }
            ],
        }
    lines, breaks = _python_lines(source)
    encoded_lines = [line.encode("utf-8") for line in lines]
    line_starts = []
    offset = 0
    for line, line_break in zip(encoded_lines, breaks):
        line_starts.append(offset)
        offset += len(line) + len(line_break)
    # Few files have a `global` or a `nonlocal`, and only those are looked
    # at whole.
    taken_by_others = frozenset()
    if "global" in source or "nonlocal" in source:
        shared = set()
        taken_by_others = _taken_names(tree.body, True, shared) & shared
    collector = Collector(uri, file_id, auto_inspect, manual_ids, line_starts, taken_by_others)
    collector.visit(tree)
    collector.insertions.sort(key=lambda item: (item[0], item[1]), reverse=True)
    for line_number, col, text in collector.insertions:
        line = encoded_lines[line_number - 1]
        encoded_lines[line_number - 1] = (
            line[:col] + text.encode("utf-8") + line[col:]
        )
    generated = "".join(
        line.decode("utf-8") + line_break
        for line, line_break in zip(encoded_lines, breaks)
    )
    if _python_lines(generated)[1] != breaks:
        return {
            "generated": None,
            "probes": [],
            "parseDiagnostics": [
                {
                    "message": "instrumentation would change the line count",
                    "line": 1,
                    "column": 1,
                }
            ],
        }
    return {
        "generated": generated,
        "probes": collector.probes,
        "parseDiagnostics": [],
    }


def render(result, output, source_map, version):
    payload = {
        "protocolVersion": 1,
        "documentVersion": version,
    }
    if result["generated"] is not None:
        payload["generatedPath"] = output
        payload["sourceMapPath"] = source_map
    payload["probes"] = result["probes"]
    payload["parseDiagnostics"] = [
        {
            "message": item["message"],
            "severity": "error",
            "line": item["line"],
            "column": item["column"],
        }
        for item in result["parseDiagnostics"]
    ]
    return json.dumps(payload)


def main(argv):
    options = {
        "uri": "file:///main.py",
        "version": 1,
        "file_id": 0,
        "auto_inspect": True,
        "manual": [],
    }
    index = 0
    while index < len(argv):
        argument = argv[index]
        if argument == "--no-auto-inspect":
            options["auto_inspect"] = False
        elif argument == "--entry":
            pass
        elif argument in {
            "--input",
            "--output",
            "--source-map",
            "--uri",
            "--version",
            "--file-id",
            "--manual",
        }:
            index += 1
            value = argv[index] if index < len(argv) else ""
            if argument == "--input":
                options["input"] = value
            elif argument == "--output":
                options["output"] = value
            elif argument == "--source-map":
                options["source_map"] = value
            elif argument == "--uri":
                options["uri"] = value
            elif argument == "--version":
                options["version"] = int(value)
            elif argument == "--file-id":
                options["file_id"] = int(value)
            else:
                options["manual"].append(value)
        else:
            print(f"pylive-instrument: invalid argument: {argument}", file=sys.stderr)
            return 1
        index += 1
    for required in ("input", "output", "source_map"):
        if required not in options:
            print("pylive-instrument: missing --input/--output/--source-map", file=sys.stderr)
            return 1
    if os.path.getsize(options["input"]) > MAX_SOURCE_BYTES:
        print(f"pylive-instrument: {options['input']} exceeds 1 MiB", file=sys.stderr)
        return 1
    with open(options["input"], encoding="utf-8-sig") as handle:
        source = handle.read()
    result = instrument(
        source,
        options["uri"],
        options["auto_inspect"],
        options["manual"],
        options["file_id"],
    )
    payload = render(result, options["output"], options["source_map"], options["version"])
    if result["generated"] is not None:
        with open(options["output"], "w", encoding="utf-8") as handle:
            handle.write(result["generated"])
        with open(options["source_map"], "w", encoding="utf-8") as handle:
            handle.write(payload)
    print(payload)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
