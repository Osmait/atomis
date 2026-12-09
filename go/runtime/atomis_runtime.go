// Atomis session runtime for Go: probe values as NDJSON on fd 3 and stderr/
// stdout source markers for instrumented log statements, mirroring the Zig
// and Rust runtimes. Lives in the generated mirror as part of package main.
package main

import (
	"fmt"
	"os"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
)

const __atomisMaxPreview = 512

// A probe in a hot loop must stop costing the program anything once nobody
// will see it: the editor shows the first values of each probe, and the
// server keeps a bounded number per run. Past either bound a probe returns
// before formatting anything.
const (
	__atomisMaxHitsPerProbe = 100
	__atomisMaxRecords      = 10_000
)

var (
	__atomisSequence atomic.Uint64
	__atomisLock     sync.Mutex
	__atomisFd1      = os.Stdout
	__atomisFd2      = os.Stderr
	__atomisFd3      = os.NewFile(3, "atomis-probes")
	// probe id -> *atomic.Int32. Goroutines probe at once; after the first
	// hit of an id its counter is a lock-free load away.
	__atomisHits    sync.Map
	__atomisRecords atomic.Int64
)

// __atomisAdmit reports whether this hit of probeID is still sent.
func __atomisAdmit(probeID string) bool {
	if __atomisRecords.Load() >= __atomisMaxRecords {
		return false
	}
	counter, ok := __atomisHits.Load(probeID)
	if !ok {
		counter, _ = __atomisHits.LoadOrStore(probeID, new(atomic.Int32))
	}
	hits := counter.(*atomic.Int32)
	if hits.Load() >= __atomisMaxHitsPerProbe || hits.Add(1) > __atomisMaxHitsPerProbe {
		return false
	}
	return __atomisRecords.Add(1) <= __atomisMaxRecords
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
		entries := v.MapRange()
		for entries.Next() {
			if !__atomisFits(entries.Key(), depth+1, budget, path) ||
				!__atomisFits(entries.Value(), depth+1, budget, path) {
				return false
			}
		}
		return true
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
		out.WriteString(strconv.FormatBool(v.Bool()))
	case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64:
		out.WriteString(strconv.FormatInt(v.Int(), 10))
	case reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64, reflect.Uintptr:
		out.WriteString("0x" + strconv.FormatUint(v.Uint(), 16))
	case reflect.Float32, reflect.Float64:
		out.WriteString(strconv.FormatFloat(v.Float(), 'g', -1, typ.Bits()))
	case reflect.Complex64, reflect.Complex128:
		out.WriteString(strconv.FormatComplex(v.Complex(), 'g', -1, typ.Bits()))
	case reflect.String:
		text := v.String()
		if len(text) > __atomisMaxString {
			end := __atomisMaxString
			for end > 0 && !__atomisIsBoundary(text, end) {
				end--
			}
			out.WriteString(strconv.Quote(text[:end]) + "…")
		} else {
			out.WriteString(strconv.Quote(text))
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
		entries := v.MapRange()
		for i := 0; entries.Next(); i++ {
			if i > 0 {
				out.WriteString(", ")
			}
			if i == __atomisMaxItems || out.Len() > __atomisMaxPreview*2 {
				fmt.Fprintf(out, "… (len %d)", v.Len())
				break
			}
			__atomisRender(out, entries.Key(), depth+1, path)
			out.WriteString(":")
			__atomisRender(out, entries.Value(), depth+1, path)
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
	out.WriteString("0x" + strconv.FormatUint(uint64(v.Pointer()), 16) + ")")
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
	if !__atomisAdmit(probeID) {
		return
	}
	sequence := __atomisSequence.Add(1) - 1
	preview, truncated := __atomisTruncate(__atomisPreview(value))
	typeName := fmt.Sprintf("%T", value)
	var record strings.Builder
	record.WriteString(`{"protocolVersion":1,"kind":"probe_value","probeId":"`)
	__atomisEscape(&record, probeID)
	record.WriteString(`","name":"`)
	__atomisEscape(&record, name)
	fmt.Fprintf(&record, `","line":%d,"column":%d,"typeName":"`, line, column)
	__atomisEscape(&record, typeName)
	record.WriteString(`","preview":"`)
	__atomisEscape(&record, preview)
	record.WriteString(`"`)
	record.WriteString(__atomisLayout(value))
	fmt.Fprintf(&record, `,"truncated":%t,"sequence":%d}`, truncated, sequence)
	record.WriteString("\n")
	__atomisLock.Lock()
	defer __atomisLock.Unlock()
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
	marker := fmt.Sprintf("\x1eATOMIS_LOG:%d:%d:%d\x1f", fileID, line, column)
	__atomisLock.Lock()
	defer __atomisLock.Unlock()
	_, _ = __atomisMarkerTarget(fd).WriteString(marker)
}

func __atomis_log_loop(fd int, fileID int, line int, column int, loopLine int, loopColumn int, variable string, value any) {
	preview, _ := __atomisTruncate(__atomisPreview(value))
	// The marker travels in-band: its own delimiters (or a newline) inside
	// the preview would cut the frame short.
	preview = strings.NewReplacer("\x1e", "?", "\x1f", "?", "\n", "\\n").Replace(preview)
	marker := fmt.Sprintf(
		"\x1eATOMIS_LOG:%d:%d:%d:%d:%d:%s:%s\x1f",
		fileID, line, column, loopLine, loopColumn, variable, preview,
	)
	__atomisLock.Lock()
	defer __atomisLock.Unlock()
	_, _ = __atomisMarkerTarget(fd).WriteString(marker)
}
