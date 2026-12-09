// Package main implements golive-instrument: the Atomis source instrumenter
// for Go. It mirrors the runzig/rustlive contract — parse one file, record
// probe insertion points for simple short/var declarations and source markers
// for direct fmt/log statements, then splice the calls into the ORIGINAL text
// so the generated copy keeps every byte and the exact newline count.
package main

import (
	"fmt"
	"go/ast"
	"go/parser"
	"go/scanner"
	"go/token"
	"hash/fnv"
	"sort"
	"strings"
)

type Range struct {
	StartLine   int
	StartColumn int
	EndLine     int
	EndColumn   int
	StartByte   int
	EndByte     int
}

type Probe struct {
	ProbeID       string
	Name          string
	Supported     bool
	Reason        string
	Range         Range
	InsertionByte int // -1 when inactive
	Mode          string
}

type ParseDiagnostic struct {
	Message string
	Line    int
	Column  int
}

type Output struct {
	Generated        string
	HasGenerated     bool
	Probes           []Probe
	ParseDiagnostics []ParseDiagnostic
}

type insertion struct {
	offset int
	text   string
	// Bytes of the source the text replaces at offset (usually none).
	remove int
}

type loopMeta struct {
	line     int
	column   int
	variable string
}

func probeID(uri string, r Range, name string) string {
	key := fmt.Sprintf("golive-v1|%s|%d-%d|%s", uri, r.StartByte, r.EndByte, name)
	first := fnv.New64a()
	_, _ = first.Write([]byte(key))
	second := fnv.New64a()
	_, _ = second.Write([]byte(key + "|2"))
	return fmt.Sprintf("%016x%016x", first.Sum64(), second.Sum64())
}

func spanRange(fset *token.FileSet, from token.Pos, to token.Pos) Range {
	start := fset.Position(from)
	end := fset.Position(to)
	return Range{
		StartLine:   start.Line,
		StartColumn: start.Column,
		EndLine:     end.Line,
		EndColumn:   end.Column,
		StartByte:   start.Offset,
		EndByte:     end.Offset,
	}
}

var logTargets = map[string]int{
	"fmt.Print": 1, "fmt.Println": 1, "fmt.Printf": 1,
	"log.Print": 2, "log.Println": 2, "log.Printf": 2,
}

type collector struct {
	fset        *token.FileSet
	uri         string
	fileID      int
	autoInspect bool
	manualIDs   map[string]bool
	initStmts   map[ast.Stmt]bool
	probes      []Probe
	insertions  []insertion
	loops       []loopMeta
	// Names the file's imports bind: `time` in `time.Since(t) < d` is a
	// package, not a value to show.
	packages map[string]bool
	// `fmt` and `log` when they name the standard packages.
	standard map[string]bool
}

func (c *collector) active(id string) bool {
	return c.autoInspect || c.manualIDs[id]
}

func (c *collector) recordProbe(ident *ast.Ident, end token.Pos, unsupported string) {
	r := spanRange(c.fset, ident.Pos(), ident.End())
	id := probeID(c.uri, r, ident.Name)
	probe := Probe{
		ProbeID:       id,
		Name:          ident.Name,
		Supported:     unsupported == "",
		Reason:        unsupported,
		Range:         r,
		InsertionByte: -1,
		Mode:          "auto",
	}
	if !c.autoInspect {
		probe.Mode = "manual"
	}
	if unsupported == "" && c.active(id) {
		offset := c.fset.Position(end).Offset
		probe.InsertionByte = offset
		c.insertions = append(c.insertions, insertion{
			offset: offset,
			text: fmt.Sprintf(
				"; __atomis_probe(%q, %d, %d, %q, %s)",
				id, r.StartLine, r.StartColumn, ident.Name, ident.Name,
			),
		})
	}
	c.probes = append(c.probes, probe)
}

func (c *collector) visitStmt(stmt ast.Stmt) {
	switch node := stmt.(type) {
	case *ast.AssignStmt:
		if node.Tok != token.DEFINE || c.initStmts[stmt] {
			return
		}
		if len(node.Lhs) != 1 {
			ident, ok := node.Lhs[0].(*ast.Ident)
			if ok && ident.Name != "_" {
				c.recordProbe(ident, node.End(), "multiple declaration")
			}
			return
		}
		ident, ok := node.Lhs[0].(*ast.Ident)
		if !ok || ident.Name == "_" {
			return
		}
		c.recordProbe(ident, node.End(), "")
	case *ast.DeclStmt:
		decl, ok := node.Decl.(*ast.GenDecl)
		if !ok || decl.Tok != token.VAR {
			return
		}
		for _, spec := range decl.Specs {
			value, ok := spec.(*ast.ValueSpec)
			if !ok || len(value.Names) != 1 {
				continue
			}
			ident := value.Names[0]
			if ident.Name == "_" {
				continue
			}
			if len(value.Values) == 0 {
				c.recordProbe(ident, node.End(), "declaration without initializer")
				continue
			}
			c.recordProbe(ident, node.End(), "")
		}
	case *ast.ExprStmt:
		call, ok := node.X.(*ast.CallExpr)
		if !ok {
			return
		}
		selector, ok := call.Fun.(*ast.SelectorExpr)
		if !ok {
			return
		}
		pkg, ok := selector.X.(*ast.Ident)
		if !ok {
			return
		}
		fd, ok := logTargets[pkg.Name+"."+selector.Sel.Name]
		if !ok {
			return
		}
		position := c.fset.Position(node.Pos())
		var loop *loopMeta
		if len(c.loops) > 0 && c.loops[len(c.loops)-1].variable != "" {
			loop = &c.loops[len(c.loops)-1]
		}
		// The print writes through a runtime writer that sends its text
		// and the source marker in ONE write, under the runtime's lock: a
		// marker written after the call raced every other goroutine's
		// print, and a line took someone else's location (and loop value).
		// `fmt.Println(a)` → `fmt.Fprintln(__atomis_out(…), a)`;
		// `log.Println(a)` → `__atomis_log_to(log.Default(), __atomis_out(…)).Println(a)`.
		//
		// Only where that is certainly the same call. Otherwise the marker
		// follows the statement, as it always did: a line can then still
		// take a concurrent line's marker, which is better than a program
		// that no longer compiles.
		//   - `fmt`/`log` must be the standard packages, not a parameter,
		//     a local or another import under that name.
		//   - `fmt.Println(f())` with a multi-valued f only compiles while
		//     f() is the sole argument; with a writer before it, it does not.
		standard := pkg.Obj == nil && c.standard[pkg.Name]
		multiValued := false
		if len(call.Args) == 1 && call.Ellipsis == token.NoPos {
			_, multiValued = call.Args[0].(*ast.CallExpr)
		}
		if !standard || (pkg.Name == "fmt" && multiValued) {
			text := fmt.Sprintf("; __atomis_log(%d, %d, %d, %d)", fd, c.fileID, position.Line, position.Column)
			if loop != nil {
				text = fmt.Sprintf(
					"; __atomis_log_loop(%d, %d, %d, %d, %d, %d, %q, %s)",
					fd, c.fileID, position.Line, position.Column,
					loop.line, loop.column, loop.variable, loop.variable,
				)
			}
			c.insertions = append(c.insertions, insertion{offset: c.fset.Position(node.End()).Offset, text: text})
			return
		}
		out := fmt.Sprintf("__atomis_out(%d, %d, %d, %d)", fd, c.fileID, position.Line, position.Column)
		if loop != nil {
			out = fmt.Sprintf(
				"__atomis_out_loop(%d, %d, %d, %d, %d, %d, %q, %s)",
				fd, c.fileID, position.Line, position.Column,
				loop.line, loop.column, loop.variable, loop.variable,
			)
		}
		if pkg.Name == "log" {
			// `log` stays named (its import would be unused otherwise), and
			// a logger the program redirected stays the program's own.
			c.insertions = append(c.insertions, insertion{
				offset: c.fset.Position(pkg.Pos()).Offset,
				remove: len(pkg.Name),
				text:   "__atomis_log_to(log.Default(), " + out + ")",
			})
			return
		}
		name := selector.Sel.Name
		c.insertions = append(c.insertions, insertion{
			offset: c.fset.Position(selector.Sel.Pos()).Offset,
			remove: len(name),
			text:   "Fp" + name[1:],
		})
		if len(call.Args) > 0 {
			out += ", "
		}
		c.insertions = append(c.insertions, insertion{
			offset: c.fset.Position(call.Lparen).Offset + 1,
			text:   out,
		})
	}
}

// Go's predeclared names: none of them is a variable to show. `len` in
// `for len(q) > 0` used to be passed as a value, which does not compile.
var predeclared = map[string]bool{
	"true": true, "false": true, "nil": true, "iota": true, "_": true,
	"append": true, "cap": true, "clear": true, "close": true, "complex": true,
	"copy": true, "delete": true, "imag": true, "len": true, "make": true,
	"max": true, "min": true, "new": true, "panic": true, "print": true,
	"println": true, "real": true, "recover": true,
	"any": true, "bool": true, "byte": true, "comparable": true,
	"complex64": true, "complex128": true, "error": true, "float32": true,
	"float64": true, "int": true, "int8": true, "int16": true, "int32": true,
	"int64": true, "rune": true, "string": true, "uint": true, "uint8": true,
	"uint16": true, "uint32": true, "uint64": true, "uintptr": true,
}

// Names a `for` header's init statement declares.
func initNames(init ast.Stmt) map[string]bool {
	names := map[string]bool{}
	if assign, ok := init.(*ast.AssignStmt); ok && assign.Tok == token.DEFINE {
		for _, lhs := range assign.Lhs {
			if ident, ok := lhs.(*ast.Ident); ok {
				names[ident.Name] = true
			}
		}
	}
	return names
}

// The print packages the file imports under their own name.
func standardPrintImports(file *ast.File) map[string]bool {
	names := map[string]bool{}
	for _, spec := range file.Imports {
		path := strings.Trim(spec.Path.Value, "`\"")
		if (path == "fmt" || path == "log") && (spec.Name == nil || spec.Name.Name == path) {
			names[path] = true
		}
	}
	return names
}

func importedNames(file *ast.File) map[string]bool {
	names := map[string]bool{}
	for _, spec := range file.Imports {
		if spec.Name != nil {
			names[spec.Name.Name] = true
			continue
		}
		path := strings.Trim(spec.Path.Value, "`\"")
		names[path[strings.LastIndex(path, "/")+1:]] = true
	}
	return names
}

// The variable a `for cond` loop is about: the leftmost operand, through
// unary operators, parentheses, selectors and indexing down to a plain
// name — `queue` in `queue.items[0] != nil`. A call, a builtin, a type or
// a package gives none: only a name that can be a variable is passed on.
func (c *collector) conditionVariable(expr ast.Expr, declared map[string]bool) string {
	for {
		switch typed := expr.(type) {
		case *ast.ParenExpr:
			expr = typed.X
		case *ast.UnaryExpr:
			expr = typed.X
		case *ast.StarExpr:
			expr = typed.X
		case *ast.BinaryExpr:
			expr = typed.X
		case *ast.SelectorExpr:
			expr = typed.X
		case *ast.IndexExpr:
			expr = typed.X
		case *ast.Ident:
			// The loop's own `max := 2` shadows the builtin: a variable.
			if declared[typed.Name] {
				return typed.Name
			}
			if predeclared[typed.Name] || c.packages[typed.Name] {
				return ""
			}
			return typed.Name
		default:
			return ""
		}
	}
}

func (c *collector) walk(node ast.Node) {
	switch typed := node.(type) {
	case *ast.IfStmt:
		if typed.Init != nil {
			c.initStmts[typed.Init] = true
		}
	case *ast.SwitchStmt:
		if typed.Init != nil {
			c.initStmts[typed.Init] = true
		}
	case *ast.TypeSwitchStmt:
		if typed.Init != nil {
			c.initStmts[typed.Init] = true
		}
		// `switch v := x.(type)` — the assign lives in the header; a probe
		// spliced after it lands inside the guard and nothing compiles.
		if typed.Assign != nil {
			c.initStmts[typed.Assign] = true
		}
	case *ast.CommClause:
		// `case v := <-ch:` in a select: same story, the receive is the
		// clause's header, not a body statement.
		if typed.Comm != nil {
			c.initStmts[typed.Comm] = true
		}
	case *ast.ForStmt:
		if typed.Init != nil {
			c.initStmts[typed.Init] = true
		}
		if typed.Post != nil {
			c.initStmts[typed.Post] = true
		}
	}

	switch typed := node.(type) {
	case *ast.ForStmt:
		position := c.fset.Position(typed.For)
		variable := ""
		if typed.Cond != nil {
			variable = c.conditionVariable(typed.Cond, initNames(typed.Init))
		}
		c.loops = append(c.loops, loopMeta{position.Line, position.Column, variable})
		c.walkChildren(node)
		c.loops = c.loops[:len(c.loops)-1]
		return
	case *ast.RangeStmt:
		position := c.fset.Position(typed.For)
		variable := ""
		if key, ok := typed.Key.(*ast.Ident); ok && key.Name != "_" {
			variable = key.Name
		} else if value, ok := typed.Value.(*ast.Ident); ok && value.Name != "_" {
			variable = value.Name
		}
		c.loops = append(c.loops, loopMeta{position.Line, position.Column, variable})
		c.walkChildren(node)
		c.loops = c.loops[:len(c.loops)-1]
		return
	}

	if stmt, ok := node.(ast.Stmt); ok {
		c.visitStmt(stmt)
	}
	c.walkChildren(node)
}

func (c *collector) walkChildren(node ast.Node) {
	ast.Inspect(node, func(child ast.Node) bool {
		if child == nil || child == node {
			return child == node
		}
		c.walk(child)
		return false
	})
}

// Instrument parses source and splices probe/log calls into the original
// text, preserving byte order and the newline count.
func Instrument(source string, uri string, autoInspect bool, manualIDs []string, fileID int) Output {
	// Already instrumented: only the generated forms count, the way the
	// other instrumenters match them. Any mention used to do — a comment
	// naming `__atomis_log` turned the whole file's instrumentation off.
	for _, form := range []string{"; __atomis_probe(\"", "; __atomis_log(", "; __atomis_log_loop(", "(__atomis_out(", "(__atomis_out_loop(", "__atomis_log_to(log.Default(), "} {
		if strings.Contains(source, form) {
			return Output{Generated: source, HasGenerated: true}
		}
	}
	fset := token.NewFileSet()
	// With objects resolved: a `fmt` that is a parameter or a local has an
	// Obj, the imported package has none.
	file, err := parser.ParseFile(fset, "input.go", source, 0)
	if err != nil {
		var diagnostics []ParseDiagnostic
		if list, ok := err.(scanner.ErrorList); ok {
			for _, item := range list {
				diagnostics = append(diagnostics, ParseDiagnostic{
					Message: item.Msg,
					Line:    item.Pos.Line,
					Column:  item.Pos.Column,
				})
			}
		} else {
			diagnostics = append(diagnostics, ParseDiagnostic{
				Message: err.Error(), Line: 1, Column: 1,
			})
		}
		return Output{ParseDiagnostics: diagnostics}
	}
	manual := make(map[string]bool, len(manualIDs))
	for _, id := range manualIDs {
		manual[id] = true
	}
	c := &collector{
		fset:        fset,
		uri:         uri,
		fileID:      fileID,
		autoInspect: autoInspect,
		manualIDs:   manual,
		initStmts:   map[ast.Stmt]bool{},
		packages:    importedNames(file),
		standard:    standardPrintImports(file),
	}
	for _, decl := range file.Decls {
		fn, ok := decl.(*ast.FuncDecl)
		if !ok || fn.Body == nil {
			continue
		}
		c.walk(fn.Body)
	}
	sort.Slice(c.insertions, func(a, b int) bool {
		return c.insertions[a].offset > c.insertions[b].offset
	})
	generated := source
	for _, item := range c.insertions {
		if item.offset+item.remove <= len(generated) {
			generated = generated[:item.offset] + item.text + generated[item.offset+item.remove:]
		}
	}
	if strings.Count(source, "\n") != strings.Count(generated, "\n") {
		return Output{
			ParseDiagnostics: []ParseDiagnostic{{
				Message: "instrumentation would change the line count",
				Line:    1,
				Column:  1,
			}},
		}
	}
	return Output{Generated: generated, HasGenerated: true, Probes: c.probes}
}
