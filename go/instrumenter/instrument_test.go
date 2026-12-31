package main

import (
	"go/ast"
	"go/importer"
	"go/parser"
	"go/token"
	"go/types"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
)

const sample = `package main

import "fmt"

func main() {
	price := 40
	var tax int = 3
	total := applyTax(price, tax)
	a, b := 1, 2
	for i := 0; i < 3; i++ {
		fmt.Println("iter", i)
	}
	for _, v := range []int{1, 2} {
		fmt.Println("v", v)
	}
	log := total
	_ = log
	_ = a
	_ = b
}

func applyTax(price int, tax int) int {
	return price + tax
}
`

func TestProbesSimpleDeclarations(t *testing.T) {
	result := Instrument(sample, "file:///main.go", true, nil, 1)
	if !result.HasGenerated {
		t.Fatalf("expected generated output: %+v", result.ParseDiagnostics)
	}
	if strings.Count(sample, "\n") != strings.Count(result.Generated, "\n") {
		t.Fatal("line count changed")
	}
	if !strings.Contains(result.Generated, `price := 40; __atomis_probe(`) {
		t.Fatalf("price probe missing:\n%s", result.Generated)
	}
	if !strings.Contains(result.Generated, `"price", price)`) {
		t.Fatal("probe arguments missing")
	}
	if !strings.Contains(result.Generated, `var tax int = 3; __atomis_probe(`) {
		t.Fatal("var probe missing")
	}
	supported := 0
	unsupported := 0
	for _, probe := range result.Probes {
		if probe.Supported {
			supported++
		} else {
			unsupported++
		}
	}
	// price, tax, total, log (a,b multi-assign is unsupported; loop i is an
	// init statement and must be skipped entirely)
	if supported != 4 {
		t.Fatalf("expected 4 supported probes, got %d", supported)
	}
	if unsupported != 1 {
		t.Fatalf("expected 1 unsupported probe, got %d", unsupported)
	}
	if strings.Contains(result.Generated, "i := 0; __atomis_probe") {
		t.Fatal("for-init must not be probed")
	}
}

func TestLogMarkersTrackLoops(t *testing.T) {
	result := Instrument(sample, "file:///main.go", true, nil, 7)
	if !strings.Contains(result.Generated, `__atomis_print_loop(1, 7, 11, 3, 10, 2, "i", fmt.Sprintln("iter", i), i)`) {
		t.Fatalf("for-loop marker missing:\n%s", result.Generated)
	}
	if !strings.Contains(result.Generated, `"v", v)`) {
		t.Fatal("range value marker missing")
	}
}

func TestManualModeInsertsOnlySelected(t *testing.T) {
	all := Instrument(sample, "file:///main.go", true, nil, 1)
	var priceID string
	for _, probe := range all.Probes {
		if probe.Name == "price" {
			priceID = probe.ProbeID
		}
	}
	none := Instrument(sample, "file:///main.go", false, nil, 1)
	if strings.Contains(none.Generated, "__atomis_probe") {
		t.Fatal("no probes expected with auto-inspect off")
	}
	selected := Instrument(sample, "file:///main.go", false, []string{priceID}, 1)
	if !strings.Contains(selected.Generated, `"price", price)`) {
		t.Fatal("manual probe missing")
	}
}

func TestParseErrorsCarryPositions(t *testing.T) {
	result := Instrument("package main\n\nfunc main() {\n\tx :=\n}\n", "file:///main.go", true, nil, 1)
	if result.HasGenerated {
		t.Fatal("expected parse failure")
	}
	if len(result.ParseDiagnostics) == 0 || result.ParseDiagnostics[0].Line < 4 {
		t.Fatalf("expected diagnostics at line 4+: %+v", result.ParseDiagnostics)
	}
}

func TestInstrumentedSourcePassesThrough(t *testing.T) {
	source := "package main\n\nfunc main() { x := 1; __atomis_probe(\"a\", 1, 1, \"x\", x) }\n"
	result := Instrument(source, "file:///main.go", true, nil, 1)
	if result.Generated != source || len(result.Probes) != 0 {
		t.Fatal("expected passthrough")
	}
}

func TestTypeSwitchAndSelectHeadersStayUntouched(t *testing.T) {
	source := `package main

import "fmt"

func describe(x any) {
	switch v := x.(type) {
	case int:
		fmt.Println(v)
	}
}

func pick(ch chan int) {
	select {
	case v := <-ch:
		fmt.Println(v)
	default:
	}
}
`
	result := Instrument(source, "file:///main.go", true, nil, 1)
	if !result.HasGenerated {
		t.Fatalf("expected generated output: %+v", result.ParseDiagnostics)
	}
	if strings.Contains(result.Generated, "x.(type); __atomis_probe") {
		t.Fatalf("probe spliced into the type switch guard:\n%s", result.Generated)
	}
	if strings.Contains(result.Generated, "<-ch; __atomis_probe") {
		t.Fatalf("probe spliced into the select comm clause:\n%s", result.Generated)
	}
	mustParse(t, result.Generated)
}

// The assertion every instrumenter needs most: whatever was spliced in,
// the output is still a Go program.
func mustParse(t *testing.T, generated string) {
	t.Helper()
	fset := token.NewFileSet()
	if _, err := parser.ParseFile(fset, "generated.go", generated, 0); err != nil {
		t.Fatalf("generated output does not parse: %v\n%s", err, generated)
	}
}

func TestEveryGeneratedSampleParses(t *testing.T) {
	for _, source := range []string{sample} {
		result := Instrument(source, "file:///main.go", true, nil, 1)
		if !result.HasGenerated {
			t.Fatalf("expected generated output: %+v", result.ParseDiagnostics)
		}
		mustParse(t, result.Generated)
	}
}

const runtimePath = "../runtime/atomis_runtime.go"

// typeChecks compiles generated code (with the real runtime beside it) the
// way the session build would see it: a guessed loop variable that is a
// builtin, a type or a package does not compile.
func typeChecks(t *testing.T, generated string) {
	t.Helper()
	fset := token.NewFileSet()
	file, err := parser.ParseFile(fset, "main.go", generated, 0)
	if err != nil {
		t.Fatalf("generated code does not parse: %v\n%s", err, generated)
	}
	runtimeFile, err := parser.ParseFile(fset, runtimePath, nil, 0)
	if err != nil {
		t.Fatalf("runtime does not parse: %v", err)
	}
	config := types.Config{Importer: importer.ForCompiler(fset, "source", nil)}
	if _, err := config.Check("main", fset, []*ast.File{file, runtimeFile}, nil); err != nil {
		t.Fatalf("generated code does not compile: %v\n%s", err, generated)
	}
}

func TestLoopConditionsNeverPassABuiltinTypeOrPackage(t *testing.T) {
	source := `package main

import (
	"fmt"
	"time"
)

func main() {
	queue := []int{1, 2}
	for len(queue) > 0 {
		fmt.Println(queue[0])
		queue = queue[1:]
	}
	start := time.Now()
	for time.Since(start) < 0 {
		fmt.Println("never")
	}
	x := 3.0
	i := 0
	for float64(i) < x {
		fmt.Println(i)
		i++
	}
	for max := 2; max > 0; max-- {
		fmt.Println(max)
	}
	type node struct{ next *node }
	n := &node{}
	for n.next != nil {
		fmt.Println("walk")
	}
}
`
	result := Instrument(source, "file:///main.go", true, nil, 1)
	if !result.HasGenerated {
		t.Fatalf("expected generated output: %+v", result.ParseDiagnostics)
	}
	typeChecks(t, result.Generated)
	if !strings.Contains(result.Generated, `"max", fmt.Sprintln(max), max)`) {
		t.Fatalf("a loop variable shadowing a builtin is still the loop's variable:\n%s", result.Generated)
	}
	if !strings.Contains(result.Generated, `"n", fmt.Sprintln("walk"), n)`) {
		t.Fatalf("a selector condition should name its receiver:\n%s", result.Generated)
	}
}

func TestMainFlushesWhatProbesStillHold(t *testing.T) {
	result := Instrument("package main\n\nfunc main() {\n\tx := 1\n\t_ = x\n}\n\nfunc (s S) main() {}\n\ntype S struct{}\n", "file:///main.go", true, nil, 1)
	if !strings.Contains(result.Generated, "func main() { defer __atomis_flush();\n") {
		t.Fatalf("main does not flush:\n%s", result.Generated)
	}
	if strings.Count(result.Generated, "__atomis_flush") != 1 {
		t.Fatalf("a method named main flushes too:\n%s", result.Generated)
	}
	typeChecks(t, result.Generated)
	again := Instrument(result.Generated, "file:///main.go", true, nil, 1)
	if again.Generated != result.Generated {
		t.Fatal("instrumented output is instrumented again")
	}
	other := Instrument("package util\n\nfunc main() {}\n", "file:///util.go", true, nil, 1)
	if strings.Contains(other.Generated, "__atomis_flush") {
		t.Fatal("a main outside package main flushes")
	}
	// A main that has no probe keeps only the flush, and must pass through
	// too: the flush alone marks a file as generated.
	bare := Instrument("package main\n\nfunc main() {}\n", "file:///main.go", true, nil, 1)
	if bare.Generated != "package main\n\nfunc main() { defer __atomis_flush();}\n" {
		t.Fatalf("bare main:\n%s", bare.Generated)
	}
	if Instrument(bare.Generated, "file:///main.go", true, nil, 1).Generated != bare.Generated {
		t.Fatal("a flushed main is flushed again")
	}
}

func TestAMentionInACommentDoesNotTurnInstrumentationOff(t *testing.T) {
	source := "package main\n\nimport \"fmt\"\n\n// prints go through __atomis_log and __atomis_probe(...)\nfunc main() {\n\tx := 1\n\tfmt.Println(x)\n}\n"
	result := Instrument(source, "file:///main.go", true, nil, 1)
	if !strings.Contains(result.Generated, "; __atomis_probe(") || len(result.Probes) != 1 {
		t.Fatalf("expected instrumentation:\n%s", result.Generated)
	}
	if !strings.Contains(result.Generated, "__atomis_print(1, 1, 8, 2, fmt.Sprintln(x))") {
		t.Fatalf("expected a marked print:\n%s", result.Generated)
	}
	again := Instrument(result.Generated, "file:///main.go", true, nil, 1)
	if again.Generated != result.Generated {
		t.Fatal("instrumented output must pass through unchanged")
	}
}

func TestEveryPrintFormIsRewrittenAndCompiles(t *testing.T) {
	source := `package main

import (
	"fmt"
	"log"
	"strconv"
)

func two() (int, error) { return 1, nil }

func main() {fmt.Println("first")
	xs := []any{1, 2}
	fmt.Print("a")
	fmt.Println()
	fmt.Printf("%d\n", 3)
	fmt.Println(xs...)
	fmt.Println(strconv.Atoi("42"))
	log.Println("b")
	log.Printf("%s", "c")
	log.Println(two())
	for i := 0; i < 2; i++ {
		log.Print(i)
		fmt.Println(i)
	}
}
`
	result := Instrument(source, "file:///main.go", true, nil, 1)
	for _, want := range []string{
		// main's flush goes before a print right after its brace.
		`func main() { defer __atomis_flush();__atomis_print(1, 1, 11, 14, fmt.Sprintln("first"))`,
		`__atomis_print(1, 1, 13, 2, fmt.Sprint("a"))`,
		`__atomis_print(1, 1, 14, 2, fmt.Sprintln())`,
		`__atomis_print(1, 1, 15, 2, fmt.Sprintf("%d\n", 3))`,
		`__atomis_print(1, 1, 16, 2, fmt.Sprintln(xs...))`,
		`__atomis_print(1, 1, 17, 2, fmt.Sprintln(strconv.Atoi("42")))`,
		`__atomis_logline(1, 18, 2, __atomis_sprintln("b"), log.Default())`,
		`__atomis_logline(1, 19, 2, __atomis_sprintf("%s", "c"), log.Default())`,
		`__atomis_logline(1, 20, 2, __atomis_sprintln(two()), log.Default())`,
		`__atomis_logline_loop(1, 22, 3, 21, 2, "i", __atomis_sprint(i), i, log.Default())`,
		`__atomis_print_loop(1, 1, 23, 3, 21, 2, "i", fmt.Sprintln(i), i)`,
	} {
		if !strings.Contains(result.Generated, want) {
			t.Fatalf("missing %s in:\n%s", want, result.Generated)
		}
	}
	typeChecks(t, result.Generated)
	if again := Instrument(result.Generated, "file:///main.go", true, nil, 1); again.Generated != result.Generated {
		t.Fatalf("instrumented output is instrumented again:\n%s", again.Generated)
	}
}

// Where the call may not be the standard print, the marker follows the
// statement as it always did. Every one of these compiled before
// instrumentation and must compile after.
func TestPrintsThatMayNotBeTheStandardOnesKeepTheMarkerAfter(t *testing.T) {
	source := `package main

import (
	"fmt"
	"log"
)

type printer struct{ Println func(...any) }

var _ = fmt.Sprint

func emit(fmt printer) {
	fmt.Println(1)
}

func main() {
	emit(printer{func(...any) {}})
	{
		log := printer{func(...any) {}}
		log.Println("shadowed")
	}
	log.
		Println("split")
}
`
	result := Instrument(source, "file:///main.go", true, nil, 1)
	for _, want := range []string{
		"fmt.Println(1); __atomis_log(1, 1, 13, 2)",
		`log.Println("shadowed"); __atomis_log(2, 1, 20, 3)`,
		// Replacing log's span across the break would join two lines.
		`Println("split"); __atomis_log(2, 1, 22, 2)`,
	} {
		if !strings.Contains(result.Generated, want) {
			t.Fatalf("missing %s in:\n%s", want, result.Generated)
		}
	}
	typeChecks(t, result.Generated)
	aliased := Instrument("package main\n\nimport f \"fmt\"\n\nfunc main() {\n\tf.Println(1)\n}\n", "file:///main.go", true, nil, 1)
	if strings.Contains(aliased.Generated, "__atomis_print") {
		t.Fatalf("an aliased fmt is not one the rewrite names:\n%s", aliased.Generated)
	}
}

// The runtime shares package main with the program: a program-level `log`
// of its own must not collide with the runtime's import.
func TestTheRuntimeLeavesTheProgramsLogAlone(t *testing.T) {
	source := `package main

import "fmt"

var log = []string{"a"}

func main() {
	fmt.Println(log)
}
`
	typeChecks(t, Instrument(source, "file:///main.go", true, nil, 1).Generated)
}

// Builds and runs generated code beside the real runtime: its stdout and
// stderr.
func runInstrumented(t *testing.T, generated string, flags ...string) (string, string) {
	t.Helper()
	if testing.Short() {
		t.Skip("builds a program")
	}
	if _, err := exec.LookPath("go"); err != nil {
		t.Skip("go is not installed")
	}
	dir := t.TempDir()
	runtimeSource, err := os.ReadFile(runtimePath)
	if err != nil {
		t.Fatal(err)
	}
	files := map[string]string{
		"go.mod":            "module atomis\n\ngo 1.22\n",
		"main.go":           generated,
		"atomis_runtime.go": string(runtimeSource),
	}
	for name, text := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	build := exec.Command("go", append(append([]string{"build"}, flags...), "-o", "program", ".")...)
	build.Dir = dir
	if output, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build failed: %v\n%s\n%s", err, output, generated)
	}
	run := exec.Command(filepath.Join(dir, "program"))
	var stdout, stderr strings.Builder
	run.Stdout, run.Stderr = &stdout, &stderr
	if err := run.Run(); err != nil {
		t.Fatalf("run failed: %v\n%s", err, stderr.String())
	}
	return stdout.String(), stderr.String()
}

// Goroutines printing at once (fmt to stdout, log to stderr): every line
// arrives with its own marker and its own loop value. Text and marker
// written apart, they interleaved: two lines, then their two markers.
func TestConcurrentPrintsKeepTheirOwnMarkers(t *testing.T) {
	source := `package main

import (
	"fmt"
	"log"
	"sync"
)

func main() {
	log.SetFlags(0)
	var wg sync.WaitGroup
	for w := 0; w < 8; w++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for k := 0; k < 200; k++ {
				fmt.Println("worker", id, "step", k)
				log.Println("worker", id, "step", k)
			}
		}(w)
	}
	wg.Wait()
}
`
	stdout, stderr := runInstrumented(t, Instrument(source, "file:///main.go", true, nil, 1).Generated)
	for stream, text := range map[int]string{1: stdout, 2: stderr} {
		line := map[int]int{1: 17, 2: 18}[stream]
		frame := regexp.MustCompile("^worker \\d+ step (\\d+)\n\x1eATOMIS_LOG:1:" + strconv.Itoa(line) + ":5:16:4:k:(\\d+)$")
		frames := strings.Split(strings.TrimSuffix(text, "\x1f"), "\x1f")
		if len(frames) != 8*200 {
			t.Fatalf("fd %d: expected %d marked lines, got %d", stream, 8*200, len(frames))
		}
		for _, framed := range frames {
			match := frame.FindStringSubmatch(framed)
			if match == nil || match[1] != match[2] {
				t.Fatalf("fd %d: a line and its marker came apart: %q", stream, framed)
			}
		}
	}
}

// What a print shows is what it showed before: the logger's prefix, flags
// and caller, a redirected logger's writer, a swapped os.Stdout.
func TestMarkedPrintsWriteWhatThePrintWrote(t *testing.T) {
	source := `package main

import (
	"bytes"
	"fmt"
	"log"
	"os"
	"strings"
	"sync"
)

func main() {
	log.SetFlags(log.Lshortfile | log.Lmsgprefix)
	log.SetPrefix("pre: ")
	log.Printf("%d-%s", 1, "x")
	var buffer bytes.Buffer
	log.SetOutput(&buffer)
	log.SetFlags(0)
	var wg sync.WaitGroup
	for w := 0; w < 8; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for k := 0; k < 100; k++ {
				log.Println("line", k)
			}
		}()
	}
	wg.Wait()
	fmt.Println(strings.Count(buffer.String(), "\n"), strings.Contains(buffer.String(), "\x1e"))
	saved := os.Stdout
	file, _ := os.CreateTemp("", "swapped")
	os.Stdout = file
	fmt.Println("to the file")
	os.Stdout = saved
	file.Seek(0, 0)
	var read bytes.Buffer
	read.ReadFrom(file)
	os.Remove(file.Name())
	fmt.Printf("%q\n", read.String())
}
`
	stdout, stderr := runInstrumented(t, Instrument(source, "file:///main.go", true, nil, 1).Generated, "-race")
	// Lshortfile names the program's line, not the runtime's. A redirected
	// logger's lines keep their markers on stderr, after them, as before.
	if !strings.HasPrefix(stderr, "main.go:15: pre: 1-x\n\x1eATOMIS_LOG:1:15:2\x1f") ||
		regexp.MustCompile("\x1e[^\x1f]*\x1f").ReplaceAllString(stderr, "") != "main.go:15: pre: 1-x\n" {
		t.Fatalf("stderr %.200q", stderr)
	}
	// The program's own writer, serialized by its logger, without markers;
	// the swapped stdout gets the text alone, the marker stays on fd 1.
	plain := regexp.MustCompile("\x1e[^\x1f]*\x1f").ReplaceAllString(stdout, "")
	if plain != "800 false\n\"to the file\\n\"\n" {
		t.Fatalf("stdout %.200q", stdout)
	}
}

// Each of these variables is declared and not used for the compiler, or is
// not, and the copy says the same: its probes are not a use of the first
// ones, and every one of the others has its value.
func TestAnUnusedVariableStaysUnused(t *testing.T) {
	source := `package main

import (
	"fmt"
	"os"
)

type T struct{ a, key int }

func one() (int, int) { return 1, 2 }

func main() {
	plainBad := 1
	assignedBad := 1
	assignedBad = 2
	(assignedBad) = 3
	inc := 0
	inc++
	field := T{}
	field.a = 1
	closedBad := 1
	func() { closedBad = 2 }()
	key := 1
	_ = T{key: 2}
	inOther := 1
	_ = Other{inOther: 2}
	mapKey := 1
	_ = map[int]int{mapKey: 2}
	passed := os.Args
	fmt.Fprint(os.Stderr, passed)
	_, twoBad := one()
	var declBad = 1
	labelBad := 1
	{
		label := 2
		_ = label
	}
	for rangeBad := range 3 {
		fmt.Println("x")
	}
	for i := 0; i < 1; i++ {
		fmt.Println("x")
	}
}
`
	out := Instrument(source, "file:///main.go", true, nil, 0)
	if !out.HasGenerated {
		t.Fatalf("no copy: %v", out.ParseDiagnostics)
	}
	for _, probe := range out.Probes {
		bad := strings.HasSuffix(probe.Name, "Bad") || probe.Name == "key"
		if shown := probe.InsertionByte >= 0; shown == bad {
			t.Errorf("%s at line %d is shown: %v", probe.Name, probe.Range.StartLine, shown)
		}
	}
	if strings.Contains(out.Generated, "rangeBad)") || !strings.Contains(out.Generated, `fmt.Sprintln("x"), i)`) {
		t.Errorf("the variables of the loops:\n%s", out.Generated)
	}
}

func TestTheNameOfTheLoopInALine(t *testing.T) {
	for _, item := range []struct {
		body  string
		shown bool
	}{
		{`fmt.Println("a")`, true},
		{`i := "shadow"; fmt.Println(i)`, false},
		{`fmt.Println(i); i := "shadow"; _ = i`, true},
		{`{ i := 5; _ = i }; fmt.Println("a")`, true},
		{`if i := 5; i > 2 { fmt.Println("a") }`, false},
		{`func(i string) { fmt.Println("a") }("b")`, false},
		{`i := i; fmt.Println(i)`, true},
		{`i := i; i += 10; fmt.Println(i)`, false},
		{`i := i; p := &i; *p = 4; fmt.Println(i)`, false},
	} {
		source := "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tfor i := range 2 {\n\t\t_ = i; " + item.body + "\n\t}\n}\n"
		out := Instrument(source, "file:///main.go", true, nil, 0)
		if shown := strings.Contains(out.Generated, "__atomis_print_loop("); shown != item.shown {
			t.Errorf("%s: the loop is shown: %v", item.body, shown)
		}
	}
}
