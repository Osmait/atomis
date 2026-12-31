package main

import (
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

type probeRecord struct {
	Name      string `json:"name"`
	Preview   string `json:"preview"`
	Truncated bool   `json:"truncated"`
	Hits      int    `json:"hits"`
	Sequence  int    `json:"sequence"`
}

// runWithRuntime instruments source, builds it with the real runtime the
// way a session does, and runs it with probe records on fd 3.
func runWithRuntime(t *testing.T, source string) (string, []probeRecord) {
	t.Helper()
	if _, err := exec.LookPath("go"); err != nil {
		t.Skip("go is not installed")
	}
	result := Instrument(source, "file:///main.go", true, nil, 1)
	if !result.HasGenerated {
		t.Fatalf("expected generated output: %+v", result.ParseDiagnostics)
	}
	dir := t.TempDir()
	runtime, err := os.ReadFile(filepath.Join("..", "runtime", "atomis_runtime.go"))
	if err != nil {
		t.Fatal(err)
	}
	files := map[string]string{
		"go.mod":            "module atomis\n\ngo 1.22\n",
		"main.go":           result.Generated,
		"atomis_runtime.go": string(runtime),
	}
	for name, text := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	build := exec.Command("go", "build", "-o", "program", ".")
	build.Dir = dir
	if output, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build failed: %v\n%s\n%s", err, output, result.Generated)
	}
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	program := exec.Command(filepath.Join(dir, "program"))
	program.ExtraFiles = []*os.File{writer}
	var stdout, stderr strings.Builder
	program.Stdout = &stdout
	program.Stderr = &stderr
	if err := program.Start(); err != nil {
		t.Fatal(err)
	}
	writer.Close()
	records, _ := io.ReadAll(reader)
	reader.Close()
	if err := program.Wait(); err != nil {
		t.Fatalf("program failed: %v\n%s", err, stderr.String())
	}
	var parsed []probeRecord
	for _, line := range strings.Split(strings.TrimSpace(string(records)), "\n") {
		if line == "" {
			continue
		}
		var record probeRecord
		if err := json.Unmarshal([]byte(line), &record); err != nil {
			t.Fatalf("bad record %q: %v", line, err)
		}
		parsed = append(parsed, record)
	}
	return stdout.String(), parsed
}

func previewsByName(records []probeRecord) map[string]probeRecord {
	byName := map[string]probeRecord{}
	for _, record := range records {
		byName[record.Name] = record
	}
	return byName
}

func TestRuntimeThrottlesAProbeHeavyLoop(t *testing.T) {
	stdout, records := runWithRuntime(t, `package main

import (
	"fmt"
	"sync"
)

func f(n int) int {
	y := n * 2
	return y
}

func main() {
	last := 0
	for i := 0; i < 20000; i++ {
		x := f(i)
		last = x
	}
	fmt.Println(last)
	var group sync.WaitGroup
	for g := 0; g < 8; g++ {
		group.Add(1)
		go func() {
			defer group.Done()
			for i := 0; i < 1000; i++ {
				z := f(i)
				_ = z
			}
		}()
	}
	group.Wait()
}
`)
	if !strings.HasPrefix(stdout, "39998\n") {
		t.Fatalf("program output changed: %q", stdout)
	}
	// The last value with every hit counted, from a few hundred records
	// instead of 40,000; goroutines racing on one probe end on the last
	// store, which is some goroutine's last hit.
	last := previewsByName(records)
	for name, want := range map[string][2]string{
		"x": {"39998", "20000"}, "y": {"1998", "28000"}, "z": {"1998", "8000"},
	} {
		if got := [2]string{last[name].Preview, strconv.Itoa(last[name].Hits)}; got != want {
			t.Fatalf("%s: got %v, want %v", name, got, want)
		}
	}
	if len(records) > 500 {
		t.Fatalf("%d records", len(records))
	}
	for index, record := range records {
		if record.Sequence != index {
			t.Fatalf("record %d has sequence %d", index, record.Sequence)
		}
	}
}

func TestRuntimeShowsTheLastIterationOfALoop(t *testing.T) {
	_, records := runWithRuntime(t, `package main

func main() {
	total := 0
	for i := 0; i < 500; i++ {
		total += i
		seen := total
		_ = seen
	}
}
`)
	seen := previewsByName(records)["seen"]
	if seen.Preview != "124750" || seen.Hits != 500 {
		t.Fatalf("seen: %+v", seen)
	}
}

func TestRuntimeKeepsSendingTheLatestValueOfASlowLoop(t *testing.T) {
	_, records := runWithRuntime(t, `package main

import (
	"os"
	"time"
)

func main() {
	for i := 0; i < 250; i++ {
		tick := i
		_ = tick
		time.Sleep(2 * time.Millisecond)
	}
	os.Exit(0)
}
`)
	// os.Exit skips the final flush: whatever came past the first hundred
	// was sent by the periodic one.
	latest := 0
	for _, record := range records {
		if record.Name == "tick" && record.Hits > latest {
			latest = record.Hits
		}
	}
	if latest <= 101 {
		t.Fatalf("no periodic flush: latest hit sent %d", latest)
	}
}

// A map's table never shrinks: one that held 2M entries and now holds 3 is
// a walk of the whole table per preview, and a probe in a loop previewed
// it on every hit. Past a couple of slow walks its previews show only its
// length; a dense map of the same size keeps its entries.
func TestRuntimeDoesNotWalkASparseMapOnEveryHit(t *testing.T) {
	_, records := runWithRuntime(t, `package main

func main() {
	sparse := map[int]int{}
	for i := 0; i < 2_000_000; i++ {
		sparse[i] = i
	}
	for i := 3; i < 2_000_000; i++ {
		delete(sparse, i)
	}
	dense := map[int]int{0: 0, 1: 1, 2: 2}
	for i := 0; i < 300; i++ {
		view := sparse
		small := dense
		_, _ = view, small
	}
}
`)
	previews := previewsByName(records)
	if view := previews["view"]; view.Preview != "map[int]int{… (len 3)}" || view.Hits != 300 {
		t.Fatalf("view: %+v", view)
	}
	if small := previews["small"]; small.Preview != "map[int]int{0:0, 1:1, 2:2}" {
		t.Fatalf("small: %+v", small)
	}
}

func TestRuntimeRunWideBudgetStopsEveryProbe(t *testing.T) {
	var source strings.Builder
	source.WriteString("package main\n\n")
	for n := 0; n < 150; n++ {
		source.WriteString("func f" + strconv.Itoa(n) + "(i int) int {\n\tv := i\n\treturn v\n}\n\n")
	}
	source.WriteString("func main() {\n\tfs := []func(int) int{")
	for n := 0; n < 150; n++ {
		source.WriteString("f" + strconv.Itoa(n) + ", ")
	}
	source.WriteString("}\n\tfor i := 0; i < 100; i++ {\n\t\tfor _, f := range fs {\n\t\t\tf(i)\n\t\t}\n\t}\n}\n")
	_, records := runWithRuntime(t, source.String())
	// 10,000 while the program ran, then each probe's waiting value.
	if len(records) <= 10_000 || len(records) > 10_151 {
		t.Fatalf("%d records", len(records))
	}
	for name, record := range previewsByName(records) {
		if name != "fs" && (record.Preview != "99" || record.Hits != 100) {
			t.Fatalf("%s: %+v", name, record)
		}
	}
}

func TestRuntimePreviewsAreBounded(t *testing.T) {
	_, records := runWithRuntime(t, `package main

type Graph struct {
	Name  string
	Edges []int
}

type Point struct{ X, Y int }

func main() {
	g := Graph{Name: "g", Edges: make([]int, 2_000_000)}
	for i := 0; i < 20; i++ {
		copy := g
		_ = copy
	}
	grid := make([][]int, 8)
	for i := range grid {
		grid[i] = make([]int, 1_000_000)
	}
	for i := 0; i < 5; i++ {
		rows := grid
		_ = rows
	}
	small := Point{X: 1, Y: 2}
	ptr := &small
	words := map[string]int{"b": 2, "a": 1}
	none := []int(nil)
	_, _, _ = ptr, words, none
}
`)
	// No wall-clock bound: a loaded CI machine made one fail a correct
	// runtime. That the walker, not fmt, rendered the big values is in
	// the previews: `%#v` of 2M ints keeps no "… (len 2000000)".
	previews := previewsByName(records)
	for name, want := range map[string]string{
		// What fits is fmt's own %#v, as before.
		"small": `main.Point{X:1, Y:2}`,
		"ptr":   `&main.Point{X:1, Y:2}`,
		"words": `map[string]int{"a":1, "b":2}`,
		"none":  `[]int(nil)`,
	} {
		if previews[name].Preview != want {
			t.Fatalf("%s: got %q, want %q", name, previews[name].Preview, want)
		}
	}
	copied := previews["copy"]
	if !strings.HasPrefix(copied.Preview, `main.Graph{Name:"g", Edges:[]int{0, 0, `) ||
		!strings.HasSuffix(copied.Preview, `0, … (len 2000000)}}`) {
		t.Fatalf("copy: %+v", copied)
	}
	if !strings.HasPrefix(previews["rows"].Preview, "[][]int{[]int{0, 0, ") {
		t.Fatalf("rows: %+v", previews["rows"])
	}
}

func TestRuntimeSelfReferencingValuesDoNotCrash(t *testing.T) {
	stdout, records := runWithRuntime(t, `package main

import "fmt"

func main() {
	m := map[string]any{}
	m["self"] = m
	alias := m
	list := []any{1}
	list[0] = list
	again := list
	fmt.Println(len(alias), len(again))
}
`)
	// %#v of either overflowed the stack: a fatal error, not a panic, so
	// the program died.
	if !strings.HasPrefix(stdout, "1 1\n") {
		t.Fatalf("program output changed: %q", stdout)
	}
	previews := previewsByName(records)
	for name, want := range map[string]string{
		"alias": `map[string]interface {}{"self":<cycle>}`,
		"again": `[]interface {}{<cycle>}`,
	} {
		if previews[name].Preview != want {
			t.Fatalf("%s: got %q, want %q", name, previews[name].Preview, want)
		}
	}
}

func TestRuntimeBuildsBesideAProgramsOwnTimeAndStrconv(t *testing.T) {
	stdout, records := runWithRuntime(t, `package main

import "fmt"

func time() int { return 1 }

var strconv = 2

func main() {
	x := time() + strconv
	fmt.Println(x)
}
`)
	if !strings.HasPrefix(stdout, "3\n") || previewsByName(records)["x"].Preview != "3" {
		t.Fatalf("stdout %q, records %+v", stdout, records)
	}
}

// The runtime is a file of the program's own package, so whatever the
// program declares at the top is also what the runtime sees.
func TestRuntimeBuildsBesideAnyNameOfTheProgram(t *testing.T) {
	stdout, records := runWithRuntime(t, `package main

import f "fmt"

type (
	atomic  struct{}
	reflect int
	any     interface{}
	error   int
)

var strings = []string{"a", "b"}

const os = "mac"

func fmt() int            { return 1 }
func sync() int           { return 2 }
func log() int            { return 3 }
func max(a, b int) int    { return a }
func min(a, b int) int    { return b }
func new() atomic         { return atomic{} }
func delete(s string) int { return len(s) }
func copy(r reflect) any  { return r }
func append(x int) int    { return x }
func close() error        { return 4 }
func make(x int) int      { return x }
func panic(x int) int     { return x }
func print(x int) int     { return x }

func main() {
	sum := fmt() + sync() + log() + max(1, 2) + min(1, 2) + delete(os) + int(close())
	boxed := copy(7)
	table := map[string][]int{"x": {append(1), make(2)}}
	for i := 0; i < 150; i++ {
		late := table
		_ = late
	}
	for word := range table {
		f.Println(word, strings, new(), sum+panic(0)+print(0))
	}
	_ = boxed
}
`)
	if !strings.HasPrefix(stdout, "x [a b] {} 16\n") {
		t.Fatalf("program output changed: %q", stdout)
	}
	previews := previewsByName(records)
	for name, want := range map[string]string{
		"sum": "16", "boxed": "7", "table": `map[string][]int{"x":[]int{1, 2}}`, "late": `map[string][]int{"x":[]int{1, 2}}`,
	} {
		if previews[name].Preview != want {
			t.Fatalf("%s: got %q, want %q", name, previews[name].Preview, want)
		}
	}
}

func TestRuntimeASlowValueCannotReplaceANewerOne(t *testing.T) {
	_, records := runWithRuntime(t, `package main

import "fmt"

type slow struct {
	n       int
	started chan struct{}
	gate    chan struct{}
}

func (s slow) GoString() string {
	if s.gate != nil {
		close(s.started)
		<-s.gate
	}
	return fmt.Sprintf("slow(%d)", s.n)
}

func probe(s slow) {
	v := s
	_ = v
}

func main() {
	// Hit 101 is sent at once; the next periodic send is 100 ms away.
	for i := 0; i <= 100; i++ {
		probe(slow{n: i})
	}
	started, gate, done := make(chan struct{}), make(chan struct{}), make(chan struct{})
	go func() {
		probe(slow{n: -1, started: started, gate: gate})
		close(done)
	}()
	<-started
	probe(slow{n: 103})
	close(gate)
	<-done
}
`)
	// Hit 102 finished formatting after hit 103 was kept.
	last := previewsByName(records)["v"]
	if last.Preview != "slow(103)" || last.Hits != 103 {
		t.Fatalf("last v: %+v", last)
	}
}

// The last value of a loop is sent while the program waits, and not at its
// next hit: a server showed hit 101 until somebody stopped it.
func TestRuntimeSendsTheLastValueWhileTheProgramWaits(t *testing.T) {
	stdout, records := runWithRuntime(t, `package main

import (
	"fmt"
	"os"
	"time"
)

func main() {
	for i := 0; i < 150; i++ {
		seen := i
		_ = seen
	}
	time.Sleep(400 * time.Millisecond)
	// What the runtime wrote up to now, read where the test cannot: the
	// next value comes after it.
	after := "the wait"
	fmt.Println(after)
	os.Exit(0)
}
`)
	if stdout == "" {
		t.Fatal("no output")
	}
	sent := -1
	for index, record := range records {
		if record.Name == "seen" && record.Hits == 150 && record.Preview == "149" {
			sent = index
		}
		if record.Name == "after" && (sent < 0 || sent > index) {
			t.Fatalf("hit 150 was not sent in the wait: %+v", records[index-1])
		}
	}
	if sent < 0 {
		t.Fatal("hit 150 was not sent")
	}
}

// No defer runs after these, main's flush neither.
func TestRuntimeSendsTheLastValueBeforeAnExit(t *testing.T) {
	for _, exit := range []string{"os.Exit(0)", "if true { os.Exit(0) }", "func() { defer os.Exit(0) }()"} {
		_, records := runWithRuntime(t, `package main

import "os"

func main() {
	for i := 0; i < 150; i++ {
		seen := i
		_ = seen
	}
	`+exit+`
}
`)
		last := previewsByName(records)["seen"]
		if sent := last.Hits == 150; sent == strings.Contains(exit, "defer") {
			t.Errorf("%s: %+v", exit, last)
		}
	}
	out := Instrument("package main\n\nimport l \"log\"\n\nfunc main() {\n\tl.Fatalf(\"a\")\n\tl := struct{ Fatal func() }{}\n\tl.Fatal()\n}\n", "file:///main.go", true, nil, 0)
	if strings.Count(out.Generated, "__atomis_flush(); l.Fatal") != 1 {
		t.Errorf("log.Fatal:\n%s", out.Generated)
	}
}

// A program that waits for nothing still ends as Go ends it: the timer is
// not a reason to wait.
func TestRuntimeDoesNotHideADeadlock(t *testing.T) {
	stdout, _ := runWithRuntime(t, `package main

import (
	"fmt"
	"os"
	"os/exec"
	"strings"
)

func main() {
	if len(os.Args) == 1 {
		out, _ := exec.Command(os.Args[0], "child").CombinedOutput()
		fmt.Println(strings.Contains(string(out), "all goroutines are asleep"))
		return
	}
	for i := 0; i < 150; i++ {
		seen := i
		_ = seen
	}
	select {}
}
`)
	if !strings.Contains(stdout, "true") {
		t.Fatalf("no deadlock: %q", stdout)
	}
}

// Past the first hits a value is copied and formatted when it is sent. The
// text is the one of its hit, whatever the program did to the value later,
// and the same that the first hits have.
func TestRuntimeAValueKeptIsTheOneOfItsHit(t *testing.T) {
	_, records := runWithRuntime(t, `package main

type point struct {
	x, y int
	name string
}

type temperature float64

func (t temperature) GoString() string { return "hot" }

type node struct {
	n    int
	next *node
}

type list []list

func main() {
	row := make([]int, 3)
	long := make([]byte, 5000)
	grid := [][]string{{"a"}, nil, {}}
	p := &point{1, 2, "p"}
	m := map[string]int{"a": 1}
	var none []int
	var nobody *point
	var nothing any
	for i := 0; i < 300; i++ {
		row[0], long[0], grid[0][0], p.x, m["a"] = i, byte(i), string(rune('a'+i%26)), i, i
		vRow := row
		vLong := long
		vGrid := grid
		vPointer := p
		vStruct := *p
		vArray := [2]point{*p, *p}
		vMap := m
		vNone := none
		vNobody := nobody
		vNothing := nothing
		vNamed := temperature(i)
		vNamedRow := []temperature{temperature(i)}
		vNode := &node{n: i}
		vList := list{nil, {}}
		vRowPointer := &row
		vText := p.name
		_, _, _, _, _, _, _, _ = vRow, vLong, vGrid, vPointer, vStruct, vArray, vMap, vNone
		_, _, _, _, _, _, _, _ = vNobody, vNothing, vNamed, vNamedRow, vNode, vList, vRowPointer, vText
	}
	row[0], long[0], grid[0][0], p.x, p.name, m["a"] = -1, 9, "changed", -1, "changed", -1
}
`)
	first, last := map[string]probeRecord{}, previewsByName(records)
	for _, record := range records {
		if record.Hits == 1 {
			first[record.Name] = record
		}
	}
	zeros := strings.Repeat(", 0x0", 63)
	for name, want := range map[string][2]string{
		"vRow":        {"[]int{0, 0, 0}", "[]int{299, 0, 0}"},
		"vLong":       {"[]byte{0x0" + zeros + ", … (len 5000)}", "[]byte{0x2b" + zeros + ", … (len 5000)}"},
		"vGrid":       {`[][]string{[]string{"a"}, []string(nil), []string{}}`, `[][]string{[]string{"n"}, []string(nil), []string{}}`},
		"vPointer":    {`&main.point{x:0, y:2, name:"p"}`, `&main.point{x:299, y:2, name:"p"}`},
		"vStruct":     {`main.point{x:0, y:2, name:"p"}`, `main.point{x:299, y:2, name:"p"}`},
		"vMap":        {`map[string]int{"a":0}`, `map[string]int{"a":299}`},
		"vNone":       {"[]int(nil)", "[]int(nil)"},
		"vNobody":     {"(*main.point)(nil)", "(*main.point)(nil)"},
		"vNothing":    {"<nil>", "<nil>"},
		"vNamed":      {"hot", "hot"},
		"vNamedRow":   {"[]main.temperature{hot}", "[]main.temperature{hot}"},
		"vNode":       {"&main.node{n:0, next:(*main.node)(nil)}", "&main.node{n:299, next:(*main.node)(nil)}"},
		"vList":       {"main.list{main.list(nil), main.list{}}", "main.list{main.list(nil), main.list{}}"},
		"vRowPointer": {"&[]int{0, 0, 0}", "&[]int{299, 0, 0}"},
		"vText":       {`"p"`, `"p"`},
	} {
		if first[name].Preview != want[0] || last[name].Preview != want[1] || last[name].Hits != 300 {
			t.Errorf("%s:\n first %s\n last  %+v", name, first[name].Preview, last[name])
		}
	}
	if !strings.HasSuffix(last["vArray"].Preview, `main.point{x:299, y:2, name:"p"}}`) {
		t.Errorf("vArray: %+v", last["vArray"])
	}
}
