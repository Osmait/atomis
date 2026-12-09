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
	counts := map[string]int{}
	for _, record := range records {
		counts[record.Name]++
	}
	// 40,000 hits used to be 40,000 records; goroutines racing on one
	// probe still stop at the bound.
	for name, want := range map[string]int{"x": 100, "y": 100, "z": 100, "last": 1} {
		if counts[name] != want {
			t.Fatalf("%s: %d records, want %d (%v)", name, counts[name], want, counts)
		}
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
	// fs itself, then ten thousand values of the 15,000 hits of v.
	if len(records) != 10_000 {
		t.Fatalf("%d records, want 10000", len(records))
	}
}

func TestRuntimePreviewsAreBounded(t *testing.T) {
	stdout, records := runWithRuntime(t, `package main

import (
	"fmt"
	"time"
)

type Graph struct {
	Name  string
	Edges []int
}

type Point struct{ X, Y int }

func main() {
	g := Graph{Name: "g", Edges: make([]int, 2_000_000)}
	start := time.Now()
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
	fmt.Println(time.Since(start).Milliseconds())
	small := Point{X: 1, Y: 2}
	ptr := &small
	words := map[string]int{"b": 2, "a": 1}
	none := []int(nil)
	_, _, _ = ptr, words, none
}
`)
	elapsed, err := strconv.Atoi(strings.TrimSpace(strings.SplitN(stdout, "\n", 2)[0]))
	if err != nil {
		t.Fatalf("unexpected output %q", stdout)
	}
	// %#v of 2M ints is ~85 ms a probe; eight rows of 1M, ~340.
	if elapsed > 300 {
		t.Fatalf("probes took %d ms", elapsed)
	}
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
