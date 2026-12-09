// Atomis session runtime for Go: probe values as NDJSON on fd 3 and stderr/
// stdout source markers for instrumented log statements, mirroring the Zig
// and Rust runtimes. Lives in the generated mirror as part of package main.
package main

import (
	"fmt"
	"os"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"

	// Named so they cannot collide: this file shares package main with the
	// program, and a program's own top-level `time`, `strconv` or `log`
	// would clash with a plain import of the same name.
	__atomisLog "log"
	__atomisStrconv "strconv"
	__atomisTime "time"
)

const __atomisMaxPreview = 512

// A probe in a hot loop must not send every hit: that was a record
// (formatting, a write, server work) per iteration, and the server cut the
// run off. Each probe sends its first hits as they happen; past those it
// keeps only its latest value, sent at most every __atomisFlushInterval
// while the program hits probes and once more when main returns (the
// instrumenter defers __atomis_flush there), so the editor ends on the
// last value with the true hit count. __atomisMaxRecords bounds what a run
// sends while it runs (a program with very many probes); the final flush
// is one per probe. os.Exit, a fatal error or a signal lose what waits.
const (
	__atomisMaxHitsPerProbe = 100
	__atomisMaxRecords      = 10_000
	__atomisFlushInterval   = 100 * __atomisTime.Millisecond
)

var (
	__atomisSequence atomic.Uint64
	__atomisLock     sync.Mutex
	__atomisFd1      = os.Stdout
	__atomisFd2      = os.Stderr
	__atomisFd3      = os.NewFile(3, "atomis-probes")
	// probe id -> *__atomisProbeState. Goroutines probe at once; after the
	// first hit of an id its state is a lock-free load away.
	__atomisStates    sync.Map
	__atomisRecords   atomic.Int64
	__atomisNextFlush atomic.Int64
	__atomisFlushing  sync.Mutex
)

type __atomisProbeState struct {
	hits    atomic.Int64
	mu      sync.Mutex
	pending *__atomisHit
	// The highest hit sent from `pending`: a snapshot of an older hit
	// that arrives late (its formatting was slower) is never sent after it.
	sent int64
}

// One hit's value, formatted at the hit: formatting later would read a
// map or slice another goroutine may be writing by then, which is a fatal
// error, not a race. Only plain values of the predeclared types, which
// nothing can change, are kept as they are and formatted when sent.
type __atomisHit struct {
	// Which hit this is: its value and its count are one snapshot.
	number       int64
	line, column int
	name         string
	kept         any
	isKept       bool
	typeName     string
	preview      string
	truncated    bool
	layout       string
}

func __atomisTake(line int, column int, name string, value any, keep bool) *__atomisHit {
	hit := &__atomisHit{line: line, column: column, name: name}
	if keep {
		switch typed := value.(type) {
		case bool, int, int8, int16, int32, int64, uint, uint8, uint16, uint32, uint64, uintptr,
			float32, float64, complex64, complex128:
			hit.kept, hit.isKept = value, true
			return hit
		case string:
			if len(typed) <= __atomisMaxPreview {
				hit.kept, hit.isKept = value, true
				return hit
			}
		}
	}
	hit.preview, hit.truncated = __atomisTruncate(__atomisPreview(value))
	hit.typeName = fmt.Sprintf("%T", value)
	hit.layout = __atomisLayout(value)
	return hit
}

func __atomisStateOf(probeID string) *__atomisProbeState {
	state, ok := __atomisStates.Load(probeID)
	if !ok {
		state, _ = __atomisStates.LoadOrStore(probeID, new(__atomisProbeState))
	}
	return state.(*__atomisProbeState)
}

// __atomisFlush sends the latest value of every probe that has one
// waiting: within the run's budget while the program runs, all at the end.
func __atomisFlush(final bool) {
	__atomisFlushing.Lock()
	defer __atomisFlushing.Unlock()
	__atomisStates.Range(func(key, value any) bool {
		state := value.(*__atomisProbeState)
		state.mu.Lock()
		hit := state.pending
		if hit == nil {
			state.mu.Unlock()
			return true
		}
		if !final && __atomisRecords.Add(1) > __atomisMaxRecords {
			state.mu.Unlock()
			return false
		}
		state.pending = nil
		state.sent = hit.number
		state.mu.Unlock()
		__atomisSend(key.(string), hit, hit.number)
		return true
	})
}

// __atomis_flush is deferred at the top of main by the instrumenter.
func __atomis_flush() {
	__atomisFlush(true)
}

func __atomisEscape(builder *strings.Builder, value string) {
	for _, r := range value {
		switch r {
		case '"':
			builder.WriteString("\\\"")
		case '\\':
			builder.WriteString("\\\\")
		case '\n':
			builder.WriteString("\\n")
		case '\r':
			builder.WriteString("\\r")
		case '\t':
			builder.WriteString("\\t")
		default:
			if r < 0x20 {
				fmt.Fprintf(builder, "\\u%04x", r)
			} else {
				builder.WriteRune(r)
			}
		}
	}
}

// __atomisPreview formats a value WITHOUT materializing all of it first.
// `%#v` formats the whole value before anything can be cut: a struct
// holding a two-million element slice is megabytes of text per probe to
// keep 512 bytes of it, and a map that contains itself recurses until the
// stack overflows, a fatal error no recover() catches. So the value is
// walked first, within a budget: what fits, and has no cycle, is formatted
// by fmt exactly as before; anything else is rendered by a walker that
// stops once the preview is full.
func __atomisPreview(value any) string {
	v := reflect.ValueOf(value)
	if !v.IsValid() {
		return fmt.Sprintf("%#v", value)
	}
	budget := __atomisFitBudget
	if __atomisFits(v, 0, &budget, map[__atomisVisit]bool{}) {
		return fmt.Sprintf("%#v", value)
	}
	var out strings.Builder
	__atomisRender(&out, v, 0, map[__atomisVisit]bool{})
	return out.String()
}

const (
	// Values (every node counts) fmt may format whole.
	__atomisFitBudget = 512
	// Elements of one slice, array, map or struct, and the string length,
	// past which the bounded walker takes over.
	__atomisMaxItems  = 64
	__atomisMaxString = __atomisMaxPreview * 2
	__atomisMaxDepth  = 8
)

// A map's table never shrinks: one that held millions of entries and now
// holds three is still millions of slots to walk, and a preview walked
// them on every hit (a 4M-entry peak is ~9 ms a walk, twice a preview:
// the fit check, then fmt). Bounding the entries bounds nothing there.
// So each walk of a map is timed, and a map found slow to walk twice —
// slow for the few entries it gave, which a dense map never is, unlike a
// map that is merely in the middle of a GC pause once — is remembered by
// its table: its previews show its length and walk nothing.
const (
	__atomisSlowMapWalk     = 250 * __atomisTime.Microsecond
	__atomisSlowMapPerEntry = 20 * __atomisTime.Microsecond
	__atomisSlowMapsKept    = 4096
)

var (
	// __atomisVisit of a map -> *atomic.Int32, its slow walks so far.
	__atomisSlowMaps     sync.Map
	__atomisSlowMapCount atomic.Int32
)

func __atomisIsSlowMap(visit __atomisVisit) bool {
	walks, ok := __atomisSlowMaps.Load(visit)
	return ok && walks.(*atomic.Int32).Load() >= 2
}

// __atomisTimedWalk notes one walk of a map that started at `start` and
// gave `entries` entries; whether the map now counts as slow.
func __atomisTimedWalk(visit __atomisVisit, start __atomisTime.Time, entries int) bool {
	elapsed := __atomisTime.Since(start)
	if elapsed < __atomisSlowMapWalk || elapsed < __atomisSlowMapPerEntry*__atomisTime.Duration(entries+1) {
		return false
	}
	walks, ok := __atomisSlowMaps.Load(visit)
	if !ok {
		if __atomisSlowMapCount.Add(1) > __atomisSlowMapsKept {
			return false
		}
		walks, _ = __atomisSlowMaps.LoadOrStore(visit, new(atomic.Int32))
	}
	return walks.(*atomic.Int32).Add(1) >= 2
}

// A map or slice being walked, by where its data lives: meeting it again
// inside itself is a cycle.
type __atomisVisit struct {
	kind    reflect.Kind
	pointer uintptr
	typ     reflect.Type
}

func __atomisVisitOf(v reflect.Value) (__atomisVisit, bool) {
	switch v.Kind() {
	case reflect.Map, reflect.Slice:
		if v.IsNil() || v.Len() == 0 {
			return __atomisVisit{}, false
		}
		return __atomisVisit{v.Kind(), v.Pointer(), v.Type()}, true
	}
	return __atomisVisit{}, false
}

var (
	__atomisBytes      = reflect.TypeOf([]byte(nil))
	__atomisGoStringer = reflect.TypeOf((*fmt.GoStringer)(nil)).Elem()
	__atomisFormatter  = reflect.TypeOf((*fmt.Formatter)(nil)).Elem()
)

// __atomisHasMethods: fmt hands these to the value's own GoString or
// Format, which decides how much it prints; the walk does not look inside.
// Asked of the type, so a large array is not copied into an interface to
// find out.
func __atomisHasMethods(v reflect.Value) bool {
	if !v.CanInterface() {
		return false
	}
	return v.Type().Implements(__atomisGoStringer) || v.Type().Implements(__atomisFormatter)
}

// __atomisFits walks v the way `%#v` would, and says whether fmt can
// format it whole: small, shallow, no cycle.
func __atomisFits(v reflect.Value, depth int, budget *int, path map[__atomisVisit]bool) bool {
	*budget--
	if *budget < 0 || depth > __atomisMaxDepth {
		return false
	}
	if __atomisHasMethods(v) {
		return true
	}
	if visit, ok := __atomisVisitOf(v); ok {
		if path[visit] {
			return false
		}
		path[visit] = true
		defer delete(path, visit)
	}
	switch v.Kind() {
	case reflect.String:
		return v.Len() <= __atomisMaxString
	case reflect.Pointer:
		// fmt follows a pointer only at the top: `&T{...}`.
		if depth == 0 && !v.IsNil() {
			switch v.Elem().Kind() {
			case reflect.Array, reflect.Slice, reflect.Struct, reflect.Map:
				return __atomisFits(v.Elem(), depth+1, budget, path)
			}
		}
		return true
	case reflect.Interface:
		if v.IsNil() {
			return true
		}
		return __atomisFits(v.Elem(), depth+1, budget, path)
	case reflect.Slice, reflect.Array:
		if v.Len() > __atomisMaxItems {
			return false
		}
		for i := 0; i < v.Len(); i++ {
			if !__atomisFits(v.Index(i), depth+1, budget, path) {
				return false
			}
		}
		return true
	case reflect.Map:
		if v.Len() > __atomisMaxItems {
			return false
		}
		if v.IsNil() || v.Len() == 0 {
			return true
		}
		visit := __atomisVisit{v.Kind(), v.Pointer(), v.Type()}
		if __atomisIsSlowMap(visit) {
			return false
		}
		start := __atomisTime.Now()
		entries := v.MapRange()
		count := 0
		for ; entries.Next(); count++ {
			if !__atomisFits(entries.Key(), depth+1, budget, path) ||
				!__atomisFits(entries.Value(), depth+1, budget, path) {
				return false
			}
		}
		// fmt would walk it again: a slow one is left to the walker.
		return !__atomisTimedWalk(visit, start, count)
	case reflect.Struct:
		if v.NumField() > __atomisMaxItems {
			return false
		}
		for i := 0; i < v.NumField(); i++ {
			if !__atomisFits(v.Field(i), depth+1, budget, path) {
				return false
			}
		}
		return true
	}
	return true
}

// __atomisRender writes v in `%#v` style, a bounded number of elements
// per container, and stops once the preview is full: each element writes
// something, so the work is bounded by the text it keeps.
func __atomisRender(out *strings.Builder, v reflect.Value, depth int, path map[__atomisVisit]bool) {
	if out.Len() > __atomisMaxPreview*2 {
		return
	}
	if !v.IsValid() {
		out.WriteString("<nil>")
		return
	}
	if __atomisHasMethods(v) {
		text := fmt.Sprintf("%#v", v.Interface())
		if len(text) > __atomisMaxPreview*2 {
			text = text[:__atomisMaxPreview*2]
		}
		out.WriteString(text)
		return
	}
	if depth > __atomisMaxDepth {
		out.WriteString("…")
		return
	}
	if visit, ok := __atomisVisitOf(v); ok {
		if path[visit] {
			out.WriteString("<cycle>")
			return
		}
		path[visit] = true
		defer delete(path, visit)
	}
	typ := v.Type()
	switch v.Kind() {
	case reflect.Bool:
		out.WriteString(__atomisStrconv.FormatBool(v.Bool()))
	case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64:
		out.WriteString(__atomisStrconv.FormatInt(v.Int(), 10))
	case reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64, reflect.Uintptr:
		out.WriteString("0x" + __atomisStrconv.FormatUint(v.Uint(), 16))
	case reflect.Float32, reflect.Float64:
		out.WriteString(__atomisStrconv.FormatFloat(v.Float(), 'g', -1, typ.Bits()))
	case reflect.Complex64, reflect.Complex128:
		out.WriteString(__atomisStrconv.FormatComplex(v.Complex(), 'g', -1, typ.Bits()))
	case reflect.String:
		text := v.String()
		if len(text) > __atomisMaxString {
			end := __atomisMaxString
			for end > 0 && !__atomisIsBoundary(text, end) {
				end--
			}
			out.WriteString(__atomisStrconv.Quote(text[:end]) + "…")
		} else {
			out.WriteString(__atomisStrconv.Quote(text))
		}
	case reflect.Pointer:
		if depth == 0 && !v.IsNil() {
			switch v.Elem().Kind() {
			case reflect.Array, reflect.Slice, reflect.Struct, reflect.Map:
				out.WriteString("&")
				__atomisRender(out, v.Elem(), depth+1, path)
				return
			}
		}
		__atomisRenderAddress(out, v)
	case reflect.Chan, reflect.Func, reflect.UnsafePointer:
		__atomisRenderAddress(out, v)
	case reflect.Interface:
		if v.IsNil() {
			out.WriteString(typ.String() + "(nil)")
			return
		}
		__atomisRender(out, v.Elem(), depth+1, path)
	case reflect.Slice, reflect.Array:
		if v.Kind() == reflect.Slice && v.IsNil() {
			out.WriteString(typ.String() + "(nil)")
			return
		}
		name := typ.String()
		if depth == 0 && typ == __atomisBytes {
			// What fmt calls a []byte it was handed directly.
			name = "[]byte"
		}
		out.WriteString(name + "{")
		for i := 0; i < v.Len(); i++ {
			if i > 0 {
				out.WriteString(", ")
			}
			if i == __atomisMaxItems || out.Len() > __atomisMaxPreview*2 {
				fmt.Fprintf(out, "… (len %d)", v.Len())
				break
			}
			__atomisRender(out, v.Index(i), depth+1, path)
		}
		out.WriteString("}")
	case reflect.Map:
		if v.IsNil() {
			out.WriteString(typ.String() + "(nil)")
			return
		}
		out.WriteString(typ.String() + "{")
		visit := __atomisVisit{v.Kind(), v.Pointer(), v.Type()}
		if v.Len() > 0 && __atomisIsSlowMap(visit) {
			fmt.Fprintf(out, "… (len %d)}", v.Len())
			return
		}
		start := __atomisTime.Now()
		entries := v.MapRange()
		count := 0
		for ; entries.Next(); count++ {
			if count > 0 {
				out.WriteString(", ")
			}
			if count == __atomisMaxItems || out.Len() > __atomisMaxPreview*2 {
				fmt.Fprintf(out, "… (len %d)", v.Len())
				break
			}
			__atomisRender(out, entries.Key(), depth+1, path)
			out.WriteString(":")
			__atomisRender(out, entries.Value(), depth+1, path)
		}
		if v.Len() > 0 {
			__atomisTimedWalk(visit, start, count)
		}
		out.WriteString("}")
	case reflect.Struct:
		out.WriteString(typ.String() + "{")
		for i := 0; i < v.NumField(); i++ {
			if i > 0 {
				out.WriteString(", ")
			}
			if out.Len() > __atomisMaxPreview*2 {
				out.WriteString("…")
				break
			}
			out.WriteString(typ.Field(i).Name + ":")
			__atomisRender(out, v.Field(i), depth+1, path)
		}
		out.WriteString("}")
	default:
		out.WriteString(typ.String())
	}
}

// (*T)(0xc000012345), or (*T)(nil): what %#v shows for an address.
func __atomisRenderAddress(out *strings.Builder, v reflect.Value) {
	out.WriteString("(" + v.Type().String() + ")(")
	if v.IsNil() {
		out.WriteString("nil)")
		return
	}
	out.WriteString("0x" + __atomisStrconv.FormatUint(uint64(v.Pointer()), 16) + ")")
}

func __atomisTruncate(preview string) (string, bool) {
	if len(preview) <= __atomisMaxPreview {
		return preview, false
	}
	end := __atomisMaxPreview
	for end > 0 && !__atomisIsBoundary(preview, end) {
		end--
	}
	return preview[:end] + "…", true
}

func __atomisIsBoundary(value string, index int) bool {
	if index <= 0 || index >= len(value) {
		return true
	}
	return value[index]&0xC0 != 0x80
}

// __atomisLayout reports size/align (all sized types) plus bit width for
// integer kinds, so the editor's peek panel can show real memory layout.
func __atomisLayout(value any) string {
	if value == nil {
		return ""
	}
	kind := reflect.TypeOf(value)
	layout := fmt.Sprintf(`,"sizeBytes":%d,"alignBytes":%d`, kind.Size(), kind.Align())
	switch kind.Kind() {
	case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64,
		reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64,
		reflect.Uintptr:
		layout += fmt.Sprintf(`,"bits":%d`, kind.Size()*8)
	case reflect.Bool:
		layout += `,"bits":1`
	}
	return layout
}

func __atomis_probe(probeID string, line int, column int, name string, value any) {
	state := __atomisStateOf(probeID)
	hits := state.hits.Add(1)
	if hits <= __atomisMaxHitsPerProbe && __atomisRecords.Load() < __atomisMaxRecords &&
		__atomisRecords.Add(1) <= __atomisMaxRecords {
		__atomisSend(probeID, __atomisTake(line, column, name, value, false), hits)
		return
	}
	hit := __atomisTake(line, column, name, value, true)
	hit.number = hits
	state.mu.Lock()
	// Formatting may take a while (a GoString method), and another
	// goroutine's later hit may be published meanwhile: it stays.
	if hits > state.sent && (state.pending == nil || state.pending.number < hits) {
		state.pending = hit
	}
	state.mu.Unlock()
	now := __atomisTime.Now().UnixNano()
	next := __atomisNextFlush.Load()
	// One goroutine wins each tick; the others go on.
	if now >= next && __atomisNextFlush.CompareAndSwap(next, now+int64(__atomisFlushInterval)) {
		__atomisFlush(false)
	}
}

func __atomisSend(probeID string, hit *__atomisHit, hits int64) {
	if hit.isKept {
		hit = __atomisTake(hit.line, hit.column, hit.name, hit.kept, false)
	}
	var record strings.Builder
	record.WriteString(`{"protocolVersion":1,"kind":"probe_value","probeId":"`)
	__atomisEscape(&record, probeID)
	record.WriteString(`","name":"`)
	__atomisEscape(&record, hit.name)
	fmt.Fprintf(&record, `","line":%d,"column":%d,"typeName":"`, hit.line, hit.column)
	__atomisEscape(&record, hit.typeName)
	record.WriteString(`","preview":"`)
	__atomisEscape(&record, hit.preview)
	record.WriteString(`"`)
	record.WriteString(hit.layout)
	__atomisLock.Lock()
	defer __atomisLock.Unlock()
	// Numbered under the write lock, so records leave in sequence order.
	sequence := __atomisSequence.Add(1) - 1
	fmt.Fprintf(&record, `,"truncated":%t,"hits":%d,"sequence":%d}`, hit.truncated, hits, sequence)
	record.WriteString("\n")
	if __atomisFd3 != nil {
		_, _ = __atomisFd3.WriteString(record.String())
	}
}

func __atomisMarkerTarget(fd int) *os.File {
	if fd == 1 {
		return __atomisFd1
	}
	return __atomisFd2
}

func __atomis_log(fd int, fileID int, line int, column int) {
	marker := __atomisMarker(fileID, line, column)
	__atomisLock.Lock()
	defer __atomisLock.Unlock()
	_, _ = __atomisMarkerTarget(fd).WriteString(marker)
}

func __atomisMarker(fileID int, line int, column int) string {
	return fmt.Sprintf("\x1eATOMIS_LOG:%d:%d:%d\x1f", fileID, line, column)
}

func __atomisLoopMarker(fileID int, line int, column int, loopLine int, loopColumn int, variable string, value any) string {
	preview, _ := __atomisTruncate(__atomisPreview(value))
	// The marker travels in-band: its own delimiters (or a newline) inside
	// the preview would cut the frame short.
	preview = strings.NewReplacer("\x1e", "?", "\x1f", "?", "\n", "\\n").Replace(preview)
	return fmt.Sprintf(
		"\x1eATOMIS_LOG:%d:%d:%d:%d:%d:%s:%s\x1f",
		fileID, line, column, loopLine, loopColumn, variable, preview,
	)
}

// __atomis_log and __atomis_log_loop write a marker on its own, after a
// print the instrumenter could not rewrite (see markedPrint there).
func __atomis_log_loop(fd int, fileID int, line int, column int, loopLine int, loopColumn int, variable string, value any) {
	marker := __atomisLoopMarker(fileID, line, column, loopLine, loopColumn, variable, value)
	__atomisLock.Lock()
	defer __atomisLock.Unlock()
	_, _ = __atomisMarkerTarget(fd).WriteString(marker)
}

// __atomis_print is `fmt.Print*` with its text formatted by the call's own
// `fmt.Sprint*`: the text and its marker go out in ONE write, under the
// lock. Written apart (the print, then the marker), goroutines printing
// at once interleaved them, and lines took each other's locations.
func __atomis_print(fd int, fileID int, line int, column int, text string) {
	__atomisWriteMarked(fd, text, __atomisMarker(fileID, line, column))
}

func __atomis_print_loop(fd int, fileID int, line int, column int, loopLine int, loopColumn int, variable string, text string, value any) {
	__atomisWriteMarked(fd, text, __atomisLoopMarker(fileID, line, column, loopLine, loopColumn, variable, value))
}

func __atomisWriteMarked(fd int, text string, marker string) {
	// Where the print writes: os.Stdout as it is now, as fmt reads it.
	target := os.Stdout
	if fd == 2 {
		target = os.Stderr
	}
	stream := __atomisMarkerTarget(fd)
	if target != stream {
		// os.Stdout swapped by the program: the text goes where it sent
		// it, the marker to the stream, as before.
		_, _ = target.WriteString(text)
		__atomisLock.Lock()
		defer __atomisLock.Unlock()
		_, _ = stream.WriteString(marker)
		return
	}
	__atomisLock.Lock()
	defer __atomisLock.Unlock()
	_, _ = stream.WriteString(text + marker)
}

// What `log.Print*` formats its arguments with; a file that logs need not
// import fmt.
func __atomis_sprint(a ...any) string                 { return fmt.Sprint(a...) }
func __atomis_sprintln(a ...any) string               { return fmt.Sprintln(a...) }
func __atomis_sprintf(format string, a ...any) string { return fmt.Sprintf(format, a...) }

// __atomis_logline is `log.Print*`: the standard logger's line (its
// prefix, flags, time and caller, by a logger made like it) and the marker
// in ONE write to stderr. A logger the program redirected
// (`log.SetOutput(&buffer)`) writes the line itself, under its own lock,
// and the marker follows on stderr as before: the program's writer sees
// exactly what it did, serialized as it was.
func __atomis_logline(fileID int, line int, column int, text string, std *__atomisLog.Logger) {
	__atomisWriteLogged(text, __atomisMarker(fileID, line, column), std)
}

func __atomis_logline_loop(fileID int, line int, column int, loopLine int, loopColumn int, variable string, text string, value any, std *__atomisLog.Logger) {
	__atomisWriteLogged(text, __atomisLoopMarker(fileID, line, column, loopLine, loopColumn, variable, value), std)
}

// The program's caller, for Lshortfile: above this function and the
// __atomis_logline that called it.
const __atomisLogCallDepth = 3

func __atomisWriteLogged(text string, marker string, std *__atomisLog.Logger) {
	if out, ok := std.Writer().(*os.File); !ok || out != __atomisFd2 {
		_ = std.Output(__atomisLogCallDepth, text)
		__atomisLock.Lock()
		defer __atomisLock.Unlock()
		_, _ = __atomisFd2.WriteString(marker)
		return
	}
	var formatted strings.Builder
	_ = __atomisLog.New(&formatted, std.Prefix(), std.Flags()).Output(__atomisLogCallDepth, text)
	__atomisLock.Lock()
	defer __atomisLock.Unlock()
	_, _ = __atomisFd2.WriteString(formatted.String() + marker)
}
