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
	"go/types"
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
	// What the variable is, where the checker knows it.
	object types.Object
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
	source      string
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
	// `fmt` and `log` where the file imports the standard ones under
	// their own names.
	standard map[string]bool
	// The calls that end the process, of `os` and `log` as the file
	// imports them.
	exits map[string]bool
	names *names
}

func (c *collector) active(id string) bool {
	return c.autoInspect || c.manualIDs[id]
}

func (c *collector) recordProbe(ident *ast.Ident, end token.Pos, unsupported string) {
	// A probe is a use, and the program would run.
	if unsupported == "" && c.names.unused[ident.Pos()] {
		unsupported = "declared and not used"
	}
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
		if pkg.Obj == nil && c.exits[pkg.Name+"."+selector.Sel.Name] {
			// No defer runs after it, main's flush neither.
			c.insertions = append(c.insertions, insertion{offset: c.fset.Position(node.Pos()).Offset, text: "__atomis_flush(); "})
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
			// After `i := "shadow"` the name is another variable.
			if !c.names.reads(loop.variable, node.Pos(), loop.object) || c.names.isUnused(loop.object) {
				loop = nil
			}
		}
		if c.markedPrint(call, selector, pkg, fd, position, loop) {
			return
		}
		end := c.fset.Position(node.End()).Offset
		if loop != nil {
			c.insertions = append(c.insertions, insertion{
				offset: end,
				text: fmt.Sprintf(
					"; __atomis_log_loop(%d, %d, %d, %d, %d, %d, %q, %s)",
					fd, c.fileID, position.Line, position.Column,
					loop.line, loop.column, loop.variable, loop.variable,
				),
			})
			return
		}
		c.insertions = append(c.insertions, insertion{
			offset: end,
			text: fmt.Sprintf(
				"; __atomis_log(%d, %d, %d, %d)",
				fd, c.fileID, position.Line, position.Column,
			),
		})
	}
}

// markedPrint rewrites a standard print so the runtime writes its text
// and its source marker in ONE write, under the runtime's lock: with the
// marker written after the call, goroutines printing at once interleaved
// texts and markers, and a line took another's location and loop value.
// The arguments are formatted first, exactly as the call would, and the
// call is left as it is wherever it may not be the standard one:
//
//	fmt.Println(a, b)  →  __atomis_print(1, F, L, C, fmt.Sprintln(a, b))
//	log.Printf(f, a)   →  __atomis_logline(F, L, C, __atomis_sprintf(f, a), log.Default())
//
// `fmt.Sprintln` keeps the file's `fmt` import in use and takes whatever
// the call took (`f()` with several results, `xs...`). The logger is
// passed last, so the runtime looks at where it writes only after the
// arguments ran (one may redirect it). The loop forms carry the loop
// variable last, read after the arguments, as the marker after the call
// read it.
func (c *collector) markedPrint(call *ast.CallExpr, selector *ast.SelectorExpr, pkg *ast.Ident, fd int, position token.Position, loop *loopMeta) bool {
	// The standard package: imported under its own name, and not a
	// parameter or a local of that name (those resolve to an object).
	if pkg.Obj != nil || !c.standard[pkg.Name] {
		return false
	}
	name := selector.Sel.Name
	where := fmt.Sprintf("%d, %d, %d", c.fileID, position.Line, position.Column)
	loopArgs, loopValue := "", ""
	if loop != nil {
		loopArgs = fmt.Sprintf(", %d, %d, %q", loop.line, loop.column, loop.variable)
		loopValue = ", " + loop.variable
	}
	suffix := "_loop"
	if loop == nil {
		suffix = ""
	}
	closing := c.fset.Position(call.Rparen).Offset + 1
	if pkg.Name == "fmt" {
		c.insertions = append(c.insertions,
			insertion{
				offset: c.fset.Position(call.Fun.Pos()).Offset,
				text:   fmt.Sprintf("__atomis_print%s(%d, %s%s, ", suffix, fd, where, loopArgs),
			},
			// Print → Sprint.
			insertion{offset: c.fset.Position(selector.Sel.Pos()).Offset, remove: 1, text: "Sp"},
			insertion{offset: closing, text: loopValue + ")"},
		)
		return true
	}
	// `log.Println` gives way to the runtime's formatter, so its span is
	// replaced: never across a line break, which would join two lines.
	from := c.fset.Position(call.Fun.Pos()).Offset
	to := c.fset.Position(call.Fun.End()).Offset
	if strings.Contains(c.source[from:to], "\n") {
		return false
	}
	c.insertions = append(c.insertions,
		insertion{
			offset: from,
			remove: to - from,
			text:   fmt.Sprintf("__atomis_logline%s(%s%s, __atomis_s%s", suffix, where, loopArgs, strings.ToLower(name[:1])+name[1:]),
		},
		insertion{offset: closing, text: loopValue + ", log.Default())"},
	)
	return true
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

func exitCalls(file *ast.File) map[string]bool {
	calls := map[string]bool{}
	for _, spec := range file.Imports {
		path := strings.Trim(spec.Path.Value, "`\"")
		name := path
		if spec.Name != nil {
			name = spec.Name.Name
		}
		switch path {
		case "os":
			calls[name+".Exit"] = true
		case "log":
			calls[name+".Fatal"], calls[name+".Fatalf"], calls[name+".Fatalln"] = true, true, true
		}
	}
	return calls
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
func (c *collector) conditionVariable(expr ast.Expr, declared map[string]bool) *ast.Ident {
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
			if !declared[typed.Name] && (predeclared[typed.Name] || c.packages[typed.Name]) {
				return nil
			}
			return typed
		default:
			return nil
		}
	}
}

func (c *collector) walkLoop(node ast.Node, start token.Pos, variable *ast.Ident) {
	position := c.fset.Position(start)
	loop := loopMeta{line: position.Line, column: position.Column}
	if variable != nil {
		loop.variable = variable.Name
		loop.object = c.names.object(variable)
	}
	c.loops = append(c.loops, loop)
	c.walkChildren(node)
	c.loops = c.loops[:len(c.loops)-1]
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
		var variable *ast.Ident
		if typed.Cond != nil {
			variable = c.conditionVariable(typed.Cond, initNames(typed.Init))
		}
		c.walkLoop(node, typed.For, variable)
		return
	case *ast.RangeStmt:
		var variable *ast.Ident
		if key, ok := typed.Key.(*ast.Ident); ok && key.Name != "_" {
			variable = key
		} else if value, ok := typed.Value.(*ast.Ident); ok && value.Name != "_" {
			variable = value
		}
		c.walkLoop(node, typed.For, variable)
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
	// The flush is generated right after main's opening brace.
	for _, form := range []string{
		"; __atomis_probe(\"", "; __atomis_log(", "; __atomis_log_loop(", "{ defer __atomis_flush();", "__atomis_flush(); ",
		"__atomis_print(1, ", "__atomis_print_loop(1, ", "__atomis_logline(", "__atomis_logline_loop(",
	} {
		if strings.Contains(source, form) {
			return Output{Generated: source, HasGenerated: true}
		}
	}
	fset := token.NewFileSet()
	// With objects resolved: a `fmt` that is a parameter or a local has an
	// Obj, the imported package none (see markedPrint).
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
		source:      source,
		fset:        fset,
		uri:         uri,
		fileID:      fileID,
		autoInspect: autoInspect,
		manualIDs:   manual,
		initStmts:   map[ast.Stmt]bool{},
		packages:    importedNames(file),
		standard:    standardPrintImports(file),
		exits:       exitCalls(file),
		names:       namesOf(fset, file),
	}
	for _, decl := range file.Decls {
		fn, ok := decl.(*ast.FuncDecl)
		if !ok || fn.Body == nil {
			continue
		}
		c.walk(fn.Body)
		if file.Name.Name == "main" && fn.Recv == nil && fn.Name.Name == "main" {
			// Past its first hits a probe keeps only its latest value; this
			// sends what is still waiting when main returns (or panics).
			c.insertions = append(c.insertions, insertion{
				offset: c.fset.Position(fn.Body.Lbrace).Offset + 1,
				text:   " defer __atomis_flush();",
			})
		}
	}
	// In one pass from the start: one at a time, each moved the rest of the
	// file. At one offset, the last insertion that was made goes first (a
	// print rewritten right after main's brace, then main's flush), and
	// what replaces the source goes after all of them.
	for left, right := 0, len(c.insertions)-1; left < right; left, right = left+1, right-1 {
		c.insertions[left], c.insertions[right] = c.insertions[right], c.insertions[left]
	}
	sort.SliceStable(c.insertions, func(a, b int) bool {
		left, right := c.insertions[a], c.insertions[b]
		if left.offset != right.offset {
			return left.offset < right.offset
		}
		return left.remove < right.remove
	})
	var out strings.Builder
	out.Grow(len(source) + 100*len(c.insertions))
	done := 0
	for _, item := range c.insertions {
		if item.offset < done || item.offset+item.remove > len(source) {
			continue
		}
		out.WriteString(source[done:item.offset])
		out.WriteString(item.text)
		done = item.offset + item.remove
	}
	out.WriteString(source[done:])
	generated := out.String()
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
