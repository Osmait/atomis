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
	if !strings.Contains(result.Generated, `fmt.Fprintln(__atomis_out_loop(1, 7, 11, 3, 10, 2, "i", i), "iter", i)`) {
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
	if !strings.Contains(result.Generated, `"max", max)`) {
		t.Fatalf("a loop variable shadowing a builtin is still the loop's variable:\n%s", result.Generated)
	}
	if !strings.Contains(result.Generated, `"n", n)`) {
		t.Fatalf("a selector condition should name its receiver:\n%s", result.Generated)
	}
}

const runtimePath = "../runtime/atomis_runtime.go"

func TestAMentionInACommentDoesNotTurnInstrumentationOff(t *testing.T) {
	source := "package main\n\nimport \"fmt\"\n\n// prints go through __atomis_log and __atomis_probe(...)\nfunc main() {\n\tx := 1\n\tfmt.Println(x)\n}\n"
	result := Instrument(source, "file:///main.go", true, nil, 1)
	if !strings.Contains(result.Generated, "; __atomis_probe(") || len(result.Probes) != 1 {
		t.Fatalf("expected instrumentation:\n%s", result.Generated)
	}
	if !strings.Contains(result.Generated, "fmt.Fprintln(__atomis_out(1, 1, 8, 2), x)") {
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
)

func main() {
	xs := []any{1, 2}
	fmt.Print("a")
	fmt.Println()
	fmt.Printf("%d\n", 3)
	fmt.Println(xs...)
	log.Println("b")
	log.Printf("%s", "c")
	for i := 0; i < 2; i++ {
		log.Print(i)
	}
}
`
	result := Instrument(source, "file:///main.go", true, nil, 1)
	for _, want := range []string{
		`fmt.Fprint(__atomis_out(1, 1, 10, 2), "a")`,
		`fmt.Fprintln(__atomis_out(1, 1, 11, 2))`,
		`fmt.Fprintf(__atomis_out(1, 1, 12, 2), "%d\n", 3)`,
		`fmt.Fprintln(__atomis_out(1, 1, 13, 2), xs...)`,
		`__atomis_log_to(log.Default(), __atomis_out(2, 1, 14, 2)).Println("b")`,
		`__atomis_log_to(log.Default(), __atomis_out(2, 1, 15, 2)).Printf("%s", "c")`,
		`__atomis_log_to(log.Default(), __atomis_out_loop(2, 1, 17, 3, 16, 2, "i", i)).Print(i)`,
	} {
		if !strings.Contains(result.Generated, want) {
			t.Fatalf("missing %s in:\n%s", want, result.Generated)
		}
	}
	typeChecks(t, result.Generated)
}

// Builds and runs an instrumented program in which goroutines print at
// once: every line must arrive with its own marker, carrying its own loop
// value. Text and marker written apart, they interleaved.
func TestConcurrentPrintsKeepTheirOwnMarkers(t *testing.T) {
	if testing.Short() {
		t.Skip("builds a program")
	}
	source := `package main

import (
	"fmt"
	"sync"
)

func main() {
	var wg sync.WaitGroup
	for w := 0; w < 8; w++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for k := 0; k < 200; k++ {
				fmt.Println("worker", id, "step", k)
			}
		}(w)
	}
	wg.Wait()
}
`
	result := Instrument(source, "file:///main.go", true, nil, 1)
	dir := t.TempDir()
	runtimeSource, err := os.ReadFile(runtimePath)
	if err != nil {
		t.Fatal(err)
	}
	files := map[string]string{
		"go.mod":            "module atomis\n\ngo 1.22\n",
		"main.go":           result.Generated,
		"atomis_runtime.go": string(runtimeSource),
	}
	for name, text := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	run := exec.Command("go", "run", ".")
	run.Dir = dir
	run.Env = append(os.Environ(), "GOFLAGS=-mod=mod", "GOPROXY=off")
	output, err := run.Output()
	if err != nil {
		t.Fatalf("run failed: %v\n%s", err, result.Generated)
	}
	frame := regexp.MustCompile("^worker \\d+ step (\\d+)\n\x1eATOMIS_LOG:1:15:5:14:4:k:(\\d+)$")
	frames := strings.Split(strings.TrimSuffix(string(output), "\x1f"), "\x1f")
	if len(frames) != 8*200 {
		t.Fatalf("expected %d marked lines, got %d", 8*200, len(frames))
	}
	for _, text := range frames {
		match := frame.FindStringSubmatch(text)
		if match == nil || match[1] != match[2] {
			t.Fatalf("a line and its marker came apart: %q", text)
		}
	}
}

// The rewrite changes which function is called; where that is not certainly
// the same call, the marker follows the statement as it always did. Every
// one of these compiled before instrumentation and must compile after.
func TestPrintsThatCannotBeRewrittenKeepTheMarkerAfter(t *testing.T) {
	source := `package main

import (
	"fmt"
	"log"
	"strconv"
)

func emit(fmt struct{ Println func(...any) }) {
	fmt.Println(1)
}

func two() (int, error) { return 1, nil }

func main() {
	emit(struct{ Println func(...any) }{func(...any) {}})
	fmt.Println(strconv.Atoi("42"))
	fmt.Printf(fmt.Sprint("x"))
	log.Println(two())
	{
		log := struct{ Println func(...any) }{func(...any) {}}
		log.Println("shadowed")
	}
}
`
	result := Instrument(source, "file:///main.go", true, nil, 1)
	for _, want := range []string{
		"fmt.Println(1); __atomis_log(1, 1, 10, 2)",
		`fmt.Println(strconv.Atoi("42")); __atomis_log(1, 1, 17, 2)`,
		`fmt.Printf(fmt.Sprint("x")); __atomis_log(1, 1, 18, 2)`,
		// log keeps its variadic signature: a multi-valued call is fine.
		"__atomis_log_to(log.Default(), __atomis_out(2, 1, 19, 2)).Println(two())",
		`log.Println("shadowed"); __atomis_log(2, 1, 22, 3)`,
	} {
		if !strings.Contains(result.Generated, want) {
			t.Fatalf("missing %s in:\n%s", want, result.Generated)
		}
	}
	typeChecks(t, result.Generated)
}

// The runtime shares package main with the program: a program-level `log`
// or `io` of its own must not collide with the runtime's imports.
func TestTheRuntimeLeavesTheProgramsNamesAlone(t *testing.T) {
	source := `package main

import "fmt"

var log = []string{"a"}

type io struct{}

func main() {
	fmt.Println(log, io{})
}
`
	typeChecks(t, Instrument(source, "file:///main.go", true, nil, 1).Generated)
}

// A redirected standard logger keeps serializing its writer: goroutines
// logging into a bytes.Buffer at once, under the race detector.
func TestARedirectedLoggerStaysSerialized(t *testing.T) {
	if testing.Short() {
		t.Skip("builds a program")
	}
	source := `package main

import (
	"bytes"
	"fmt"
	"log"
	"strings"
	"sync"
)

func main() {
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
	fmt.Println(strings.Count(buffer.String(), "\n"))
}
`
	output := runInstrumented(t, Instrument(source, "file:///main.go", true, nil, 1).Generated, "-race")
	if !strings.HasPrefix(output, "800\n") {
		t.Fatalf("expected 800 logged lines, got %q", output)
	}
}

// Builds and runs generated code beside the real runtime; its stdout.
func runInstrumented(t *testing.T, generated string, flags ...string) string {
	t.Helper()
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
	run := exec.Command("go", append(append([]string{"run"}, flags...), ".")...)
	run.Dir = dir
	run.Env = append(os.Environ(), "GOFLAGS=-mod=mod", "GOPROXY=off")
	var stderr strings.Builder
	run.Stderr = &stderr
	output, err := run.Output()
	if err != nil {
		t.Fatalf("run failed: %v\n%s\n%s", err, stderr.String(), generated)
	}
	return string(output)
}
