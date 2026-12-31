// Atomis session runtime for Go: probe values as NDJSON on fd 3 and stderr/
// stdout source markers for instrumented log statements, mirroring the Zig
// and Rust runtimes. Lives in the generated mirror as part of package main.
package main

// Named so they cannot collide: this file shares package main with the
// program, and a program's own top-level `strings`, `fmt` or `log` would
// clash with a plain import of the same name. The same goes for what Go
// declares itself and programs declare again: a program may have a `new`, a
// `delete`, a `max` or an `any` of its own, so this file uses none of them.
import (
	__atomisFmt "fmt"
	__atomisLog "log"
	__atomisOs "os"
	__atomisReflect "reflect"
	__atomisStrconv "strconv"
	__atomisStrings "strings"
	__atomisSync "sync"
	__atomisAtomic "sync/atomic"
	__atomisTime "time"
)

const __atomisMaxPreview = 512

// A probe in a hot loop must not send every hit: that was a record
// (formatting, a write, server work) per iteration, and the server cut the
// run off. Each probe sends its first hits as they happen; past those it
// keeps only its latest value, which a timer sends within
// __atomisFlushInterval: also while the program waits for a request or a
// line, and not only at its next hit. What still waits is sent when main
// returns and before os.Exit and log.Fatal (the instrumenter puts
// __atomis_flush there), so the editor ends on the last value with the true
// hit count. __atomisMaxRecords bounds what a run sends while it runs (a
// program with very many probes); the final flush is one per probe. A fatal
// error or a signal lose at most the last interval.
const (
	__atomisMaxHitsPerProbe = 100
	__atomisMaxRecords      = 10_000
	__atomisFlushInterval   = 100 * __atomisTime.Millisecond
)

var (
	__atomisSequence __atomisAtomic.Uint64
	__atomisLock     __atomisSync.Mutex
	__atomisFd1      = __atomisOs.Stdout
	__atomisFd2      = __atomisOs.Stderr
	__atomisFd3      = __atomisOs.NewFile(3, "atomis-probes")
	// probe id -> *__atomisProbeState. Goroutines probe at once; after the
	// first hit of an id its state is a lock-free load away.
	__atomisStates  __atomisSync.Map
	__atomisRecords __atomisAtomic.Int64
	// A timer is waiting to send what is pending.
	__atomisTimerSet __atomisAtomic.Bool
	__atomisFlushing __atomisSync.Mutex
)

type __atomisProbeState struct {
	hits    __atomisAtomic.Int64
	mu      __atomisSync.Mutex
	pending *__atomisHit
	// The highest hit sent from `pending`: a snapshot of an older hit
	// that arrives late (its formatting was slower) is never sent after it.
	sent int64
}

// One hit's value. Formatting it later would read a map or slice another
// goroutine may be writing by then, which is a fatal error, not a race, and
// would show what it is then and not what it was. So a value is formatted at
// its hit, unless it can be copied into something that nothing changes:
// that is formatted when it is sent, and most never are.
type __atomisHit struct {
	// Which hit this is: its value and its count are one snapshot.
	number       int64
	line, column int
	name         string
	typ          __atomisReflect.Type
	kept         interface{}
	isKept       bool
	// The length of the slice, when only its first elements are kept.
	length    int
	preview   string
	truncated bool
}

func __atomisTake(line int, column int, name string, value interface{}, keep bool) *__atomisHit {
	hit := &__atomisHit{line: line, column: column, name: name, typ: __atomisReflect.TypeOf(value)}
	if keep {
		if hit.kept, hit.length, hit.isKept = __atomisKeep(value, hit.typ); hit.isKept {
			return hit
		}
	}
	hit.preview, hit.truncated = __atomisTruncate(__atomisPreview(value))
	return hit
}

// How a type can be copied, asked once of each type.
type __atomisPlan struct {
	how __atomisCopy
	// Strings inside: their length is looked at in each value.
	strings bool
}

type __atomisCopy int

const (
	// Formatted at the hit: a map, a pointer inside (it would also keep
	// alive what the program let go), or a GoString of the program.
	__atomisCopyNone __atomisCopy = iota
	// Numbers, strings, and the structs and arrays of them: the interface
	// that the probe is given holds a copy already.
	__atomisCopyWhole
	__atomisCopySlice
	__atomisCopyPointer
)

// Larger structs and arrays are formatted at the hit, within its bounds.
const __atomisMaxKeptBytes = 4096

var __atomisPlans __atomisSync.Map

func __atomisPlanOf(typ __atomisReflect.Type) __atomisPlan {
	if plan, ok := __atomisPlans.Load(typ); ok {
		return plan.(__atomisPlan)
	}
	plan := __atomisMakePlan(typ, 0)
	__atomisPlans.Store(typ, plan)
	return plan
}

func __atomisMakePlan(typ __atomisReflect.Type, depth int) __atomisPlan {
	none := __atomisPlan{}
	// The depth also ends `type S []S`.
	if depth >= __atomisMaxDepth || typ.Size() > __atomisMaxKeptBytes ||
		typ.Implements(__atomisGoStringer) || typ.Implements(__atomisFormatter) {
		return none
	}
	switch typ.Kind() {
	case __atomisReflect.Bool, __atomisReflect.Float32, __atomisReflect.Float64, __atomisReflect.Complex64, __atomisReflect.Complex128,
		__atomisReflect.Int, __atomisReflect.Int8, __atomisReflect.Int16, __atomisReflect.Int32, __atomisReflect.Int64,
		__atomisReflect.Uint, __atomisReflect.Uint8, __atomisReflect.Uint16, __atomisReflect.Uint32, __atomisReflect.Uint64,
		__atomisReflect.Uintptr:
		return __atomisPlan{how: __atomisCopyWhole}
	case __atomisReflect.String:
		return __atomisPlan{how: __atomisCopyWhole, strings: true}
	case __atomisReflect.Struct:
		if typ.NumField() > __atomisMaxItems {
			return none
		}
		whole := __atomisPlan{how: __atomisCopyWhole}
		for i := 0; i < typ.NumField(); i++ {
			field := __atomisMakePlan(typ.Field(i).Type, depth+1)
			if field.how != __atomisCopyWhole {
				return none
			}
			whole.strings = whole.strings || field.strings
		}
		return whole
	case __atomisReflect.Array:
		if item := __atomisMakePlan(typ.Elem(), depth+1); item.how == __atomisCopyWhole {
			return item
		}
	case __atomisReflect.Slice:
		if item := __atomisMakePlan(typ.Elem(), depth+1); item.how == __atomisCopyWhole || item.how == __atomisCopySlice {
			return __atomisPlan{how: __atomisCopySlice, strings: item.strings}
		}
	case __atomisReflect.Pointer:
		// fmt follows a pointer only at the top.
		if depth > 0 || typ.Name() != "" {
			return none
		}
		switch typ.Elem().Kind() {
		case __atomisReflect.Struct, __atomisReflect.Array, __atomisReflect.Slice:
			if item := __atomisMakePlan(typ.Elem(), depth+1); item.how != __atomisCopyNone {
				return __atomisPlan{how: __atomisCopyPointer, strings: item.strings}
			}
		}
	}
	return none
}

// __atomisKeep copies a value into one that nothing changes, or says that
// it cannot.
func __atomisKeep(value interface{}, typ __atomisReflect.Type) (interface{}, int, bool) {
	switch typed := value.(type) {
	case nil:
		return nil, 0, false
	case bool, int, int8, int16, int32, int64, uint, uint8, uint16, uint32, uint64, uintptr,
		float32, float64, complex64, complex128:
		return value, 0, true
	case string:
		return value, 0, len(typed) <= __atomisMaxPreview
	}
	plan := __atomisPlanOf(typ)
	if plan.how == __atomisCopyNone {
		return nil, 0, false
	}
	v := __atomisReflect.ValueOf(value)
	switch plan.how {
	case __atomisCopyWhole:
		return value, 0, !plan.strings || __atomisIsShort(v)
	case __atomisCopySlice:
		budget := __atomisFitBudget
		// One more than is shown, so the cut is shown too.
		length := v.Len()
		if length > __atomisMaxItems+1 {
			v = v.Slice(0, __atomisMaxItems+1)
		}
		kept, ok := __atomisCopySliceOf(v, plan.strings, &budget)
		if !ok {
			return nil, 0, false
		}
		return kept.Interface(), length, true
	case __atomisCopyPointer:
		if v.IsNil() {
			return value, 0, true
		}
		target := v.Elem()
		if target.Kind() == __atomisReflect.Slice {
			budget := __atomisFitBudget
			var ok bool
			if target.Len() > __atomisMaxItems {
				return nil, 0, false
			}
			if target, ok = __atomisCopySliceOf(target, plan.strings, &budget); !ok {
				return nil, 0, false
			}
		} else if plan.strings && !__atomisIsShort(target) {
			return nil, 0, false
		}
		kept := __atomisReflect.New(typ.Elem())
		kept.Elem().Set(target)
		return kept.Interface(), 0, true
	}
	return nil, 0, false
}

func __atomisCopySliceOf(v __atomisReflect.Value, strings bool, budget *int) (__atomisReflect.Value, bool) {
	*budget -= v.Len()
	if v.IsNil() {
		return v, true
	}
	if *budget < 0 {
		return v, false
	}
	kept := __atomisReflect.MakeSlice(v.Type(), v.Len(), v.Len())
	if v.Type().Elem().Kind() != __atomisReflect.Slice {
		if uintptr(v.Len())*v.Type().Elem().Size() > __atomisMaxKeptBytes {
			return v, false
		}
		__atomisReflect.Copy(kept, v)
		return kept, !strings || __atomisIsShort(kept)
	}
	for i := 0; i < v.Len(); i++ {
		if v.Index(i).Len() > __atomisMaxItems {
			return v, false
		}
		item, ok := __atomisCopySliceOf(v.Index(i), strings, budget)
		if !ok {
			return v, false
		}
		kept.Index(i).Set(item)
	}
	return kept, true
}

// __atomisIsShort says that no string of the value is long: one of many
// megabytes must not stay in memory because it was the last value.
func __atomisIsShort(v __atomisReflect.Value) bool {
	switch v.Kind() {
	case __atomisReflect.String:
		return v.Len() <= __atomisMaxPreview
	case __atomisReflect.Struct:
		for i := 0; i < v.NumField(); i++ {
			if !__atomisIsShort(v.Field(i)) {
				return false
			}
		}
	case __atomisReflect.Slice, __atomisReflect.Array:
		for i := 0; i < v.Len(); i++ {
			if !__atomisIsShort(v.Index(i)) {
				return false
			}
		}
	}
	return true
}

func __atomisStateOf(probeID string) *__atomisProbeState {
	state, ok := __atomisStates.Load(probeID)
	if !ok {
		state, _ = __atomisStates.LoadOrStore(probeID, &__atomisProbeState{})
	}
	return state.(*__atomisProbeState)
}

// __atomisFlush sends the latest value of every probe that has one
// waiting: within the run's budget while the program runs, all at the end.
func __atomisFlush(final bool) {
	__atomisFlushing.Lock()
	defer __atomisFlushing.Unlock()
	__atomisStates.Range(func(key, value interface{}) bool {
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

func __atomisEscape(builder *__atomisStrings.Builder, value string) {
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
				__atomisFmt.Fprintf(builder, "\\u%04x", r)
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
func __atomisPreview(value interface{}) string {
	v := __atomisReflect.ValueOf(value)
	if !v.IsValid() {
		return __atomisFmt.Sprintf("%#v", value)
	}
	budget := __atomisFitBudget
	if __atomisFits(v, 0, &budget, map[__atomisVisit]bool{}) {
		return __atomisFmt.Sprintf("%#v", value)
	}
	var out __atomisStrings.Builder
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
	__atomisSlowMaps     __atomisSync.Map
	__atomisSlowMapCount __atomisAtomic.Int32
)

func __atomisIsSlowMap(visit __atomisVisit) bool {
	walks, ok := __atomisSlowMaps.Load(visit)
	return ok && walks.(*__atomisAtomic.Int32).Load() >= 2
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
		walks, _ = __atomisSlowMaps.LoadOrStore(visit, &__atomisAtomic.Int32{})
	}
	return walks.(*__atomisAtomic.Int32).Add(1) >= 2
}

// A map or slice being walked, by where its data lives: meeting it again
// inside itself is a cycle.
type __atomisVisit struct {
	kind    __atomisReflect.Kind
	pointer uintptr
	typ     __atomisReflect.Type
}

func __atomisVisitOf(v __atomisReflect.Value) (__atomisVisit, bool) {
	switch v.Kind() {
	case __atomisReflect.Map, __atomisReflect.Slice:
		if v.IsNil() || v.Len() == 0 {
			return __atomisVisit{}, false
		}
		return __atomisVisit{v.Kind(), v.Pointer(), v.Type()}, true
	}
	return __atomisVisit{}, false
}

var (
	__atomisBytes      = __atomisReflect.TypeOf([]byte(nil))
	__atomisGoStringer = __atomisReflect.TypeOf((*__atomisFmt.GoStringer)(nil)).Elem()
	__atomisFormatter  = __atomisReflect.TypeOf((*__atomisFmt.Formatter)(nil)).Elem()
)

// __atomisHasMethods: fmt hands these to the value's own GoString or
// Format, which decides how much it prints; the walk does not look inside.
// Asked of the type, so a large array is not copied into an interface to
// find out.
func __atomisHasMethods(v __atomisReflect.Value) bool {
	if !v.CanInterface() {
		return false
	}
	return v.Type().Implements(__atomisGoStringer) || v.Type().Implements(__atomisFormatter)
}

// __atomisFits walks v the way `%#v` would, and says whether fmt can
// format it whole: small, shallow, no cycle.
func __atomisFits(v __atomisReflect.Value, depth int, budget *int, path map[__atomisVisit]bool) bool {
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
		defer func() { path[visit] = false }()
	}
	switch v.Kind() {
	case __atomisReflect.String:
		return v.Len() <= __atomisMaxString
	case __atomisReflect.Pointer:
		// fmt follows a pointer only at the top: `&T{...}`.
		if depth == 0 && !v.IsNil() {
			switch v.Elem().Kind() {
			case __atomisReflect.Array, __atomisReflect.Slice, __atomisReflect.Struct, __atomisReflect.Map:
				return __atomisFits(v.Elem(), depth+1, budget, path)
			}
		}
		return true
	case __atomisReflect.Interface:
		if v.IsNil() {
			return true
		}
		return __atomisFits(v.Elem(), depth+1, budget, path)
	case __atomisReflect.Slice, __atomisReflect.Array:
		if v.Len() > __atomisMaxItems {
			return false
		}
		for i := 0; i < v.Len(); i++ {
			if !__atomisFits(v.Index(i), depth+1, budget, path) {
				return false
			}
		}
		return true
	case __atomisReflect.Map:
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
	case __atomisReflect.Struct:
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
func __atomisRender(out *__atomisStrings.Builder, v __atomisReflect.Value, depth int, path map[__atomisVisit]bool) {
	if out.Len() > __atomisMaxPreview*2 {
		return
	}
	if !v.IsValid() {
		out.WriteString("<nil>")
		return
	}
	if __atomisHasMethods(v) {
		text := __atomisFmt.Sprintf("%#v", v.Interface())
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
		defer func() { path[visit] = false }()
	}
	typ := v.Type()
	switch v.Kind() {
	case __atomisReflect.Bool:
		out.WriteString(__atomisStrconv.FormatBool(v.Bool()))
	case __atomisReflect.Int, __atomisReflect.Int8, __atomisReflect.Int16, __atomisReflect.Int32, __atomisReflect.Int64:
		out.WriteString(__atomisStrconv.FormatInt(v.Int(), 10))
	case __atomisReflect.Uint, __atomisReflect.Uint8, __atomisReflect.Uint16, __atomisReflect.Uint32, __atomisReflect.Uint64, __atomisReflect.Uintptr:
		out.WriteString("0x" + __atomisStrconv.FormatUint(v.Uint(), 16))
	case __atomisReflect.Float32, __atomisReflect.Float64:
		out.WriteString(__atomisStrconv.FormatFloat(v.Float(), 'g', -1, typ.Bits()))
	case __atomisReflect.Complex64, __atomisReflect.Complex128:
		out.WriteString(__atomisStrconv.FormatComplex(v.Complex(), 'g', -1, typ.Bits()))
	case __atomisReflect.String:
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
	case __atomisReflect.Pointer:
		if depth == 0 && !v.IsNil() {
			switch v.Elem().Kind() {
			case __atomisReflect.Array, __atomisReflect.Slice, __atomisReflect.Struct, __atomisReflect.Map:
				out.WriteString("&")
				__atomisRender(out, v.Elem(), depth+1, path)
				return
			}
		}
		__atomisRenderAddress(out, v)
	case __atomisReflect.Chan, __atomisReflect.Func, __atomisReflect.UnsafePointer:
		__atomisRenderAddress(out, v)
	case __atomisReflect.Interface:
		if v.IsNil() {
			out.WriteString(typ.String() + "(nil)")
			return
		}
		__atomisRender(out, v.Elem(), depth+1, path)
	case __atomisReflect.Slice, __atomisReflect.Array:
		if v.Kind() == __atomisReflect.Slice && v.IsNil() {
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
				__atomisFmt.Fprintf(out, "… (len %d)", v.Len())
				break
			}
			__atomisRender(out, v.Index(i), depth+1, path)
		}
		out.WriteString("}")
	case __atomisReflect.Map:
		if v.IsNil() {
			out.WriteString(typ.String() + "(nil)")
			return
		}
		out.WriteString(typ.String() + "{")
		visit := __atomisVisit{v.Kind(), v.Pointer(), v.Type()}
		if v.Len() > 0 && __atomisIsSlowMap(visit) {
			__atomisFmt.Fprintf(out, "… (len %d)}", v.Len())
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
				__atomisFmt.Fprintf(out, "… (len %d)", v.Len())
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
	case __atomisReflect.Struct:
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
func __atomisRenderAddress(out *__atomisStrings.Builder, v __atomisReflect.Value) {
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
func __atomisLayout(kind __atomisReflect.Type) string {
	if kind == nil {
		return ""
	}
	layout := __atomisFmt.Sprintf(`,"sizeBytes":%d,"alignBytes":%d`, kind.Size(), kind.Align())
	switch kind.Kind() {
	case __atomisReflect.Int, __atomisReflect.Int8, __atomisReflect.Int16, __atomisReflect.Int32, __atomisReflect.Int64,
		__atomisReflect.Uint, __atomisReflect.Uint8, __atomisReflect.Uint16, __atomisReflect.Uint32, __atomisReflect.Uint64,
		__atomisReflect.Uintptr:
		layout += __atomisFmt.Sprintf(`,"bits":%d`, kind.Size()*8)
	case __atomisReflect.Bool:
		layout += `,"bits":1`
	}
	return layout
}

func __atomis_probe(probeID string, line int, column int, name string, value interface{}) {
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
	// What is kept is formatted in the timer's goroutine, and has no code of
	// the program in it.
	if !__atomisTimerSet.Load() && __atomisRecords.Load() < __atomisMaxRecords && __atomisTimerSet.CompareAndSwap(false, true) {
		__atomisTime.AfterFunc(__atomisFlushInterval, func() {
			__atomisTimerSet.Store(false)
			__atomisFlush(false)
		})
	}
}

func __atomisSend(probeID string, hit *__atomisHit, hits int64) {
	if hit.isKept {
		preview := __atomisPreview(hit.kept)
		if hit.length > __atomisMaxItems+1 {
			// The copy is shorter than the slice was.
			cut := __atomisFmt.Sprintf("… (len %d)}", __atomisMaxItems+1)
			preview = __atomisStrings.TrimSuffix(preview, cut) + __atomisFmt.Sprintf("… (len %d)}", hit.length)
		}
		hit.preview, hit.truncated = __atomisTruncate(preview)
	}
	typeName := "<nil>"
	if hit.typ != nil {
		typeName = hit.typ.String()
	}
	var record __atomisStrings.Builder
	record.WriteString(`{"protocolVersion":1,"kind":"probe_value","probeId":"`)
	__atomisEscape(&record, probeID)
	record.WriteString(`","name":"`)
	__atomisEscape(&record, hit.name)
	__atomisFmt.Fprintf(&record, `","line":%d,"column":%d,"typeName":"`, hit.line, hit.column)
	__atomisEscape(&record, typeName)
	record.WriteString(`","preview":"`)
	__atomisEscape(&record, hit.preview)
	record.WriteString(`"`)
	record.WriteString(__atomisLayout(hit.typ))
	__atomisLock.Lock()
	defer __atomisLock.Unlock()
	// Numbered under the write lock, so records leave in sequence order.
	sequence := __atomisSequence.Add(1) - 1
	__atomisFmt.Fprintf(&record, `,"truncated":%t,"hits":%d,"sequence":%d}`, hit.truncated, hits, sequence)
	record.WriteString("\n")
	if __atomisFd3 != nil {
		_, _ = __atomisFd3.WriteString(record.String())
	}
}

func __atomisMarkerTarget(fd int) *__atomisOs.File {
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
	return __atomisFmt.Sprintf("\x1eATOMIS_LOG:%d:%d:%d\x1f", fileID, line, column)
}

func __atomisLoopMarker(fileID int, line int, column int, loopLine int, loopColumn int, variable string, value interface{}) string {
	preview, _ := __atomisTruncate(__atomisPreview(value))
	// The marker travels in-band: its own delimiters (or a newline) inside
	// the preview would cut the frame short.
	preview = __atomisStrings.NewReplacer("\x1e", "?", "\x1f", "?", "\n", "\\n").Replace(preview)
	return __atomisFmt.Sprintf(
		"\x1eATOMIS_LOG:%d:%d:%d:%d:%d:%s:%s\x1f",
		fileID, line, column, loopLine, loopColumn, variable, preview,
	)
}

// __atomis_log and __atomis_log_loop write a marker on its own, after a
// print the instrumenter could not rewrite (see markedPrint there).
func __atomis_log_loop(fd int, fileID int, line int, column int, loopLine int, loopColumn int, variable string, value interface{}) {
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

func __atomis_print_loop(fd int, fileID int, line int, column int, loopLine int, loopColumn int, variable string, text string, value interface{}) {
	__atomisWriteMarked(fd, text, __atomisLoopMarker(fileID, line, column, loopLine, loopColumn, variable, value))
}

func __atomisWriteMarked(fd int, text string, marker string) {
	// Where the print writes: os.Stdout as it is now, as fmt reads it.
	target := __atomisOs.Stdout
	if fd == 2 {
		target = __atomisOs.Stderr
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
func __atomis_sprint(a ...interface{}) string   { return __atomisFmt.Sprint(a...) }
func __atomis_sprintln(a ...interface{}) string { return __atomisFmt.Sprintln(a...) }
func __atomis_sprintf(format string, a ...interface{}) string {
	return __atomisFmt.Sprintf(format, a...)
}

// __atomis_logline is `log.Print*`: the standard logger's line (its
// prefix, flags, time and caller, by a logger made like it) and the marker
// in ONE write to stderr, or to stdout after `log.SetOutput(os.Stdout)`.
// A logger the program redirected to something else
// (`log.SetOutput(&buffer)`) writes the line itself, under its own lock,
// and the marker follows on stderr as before: the program's writer sees
// exactly what it did, serialized as it was.
func __atomis_logline(fileID int, line int, column int, text string, std *__atomisLog.Logger) {
	__atomisWriteLogged(text, __atomisMarker(fileID, line, column), std)
}

func __atomis_logline_loop(fileID int, line int, column int, loopLine int, loopColumn int, variable string, text string, value interface{}, std *__atomisLog.Logger) {
	__atomisWriteLogged(text, __atomisLoopMarker(fileID, line, column, loopLine, loopColumn, variable, value), std)
}

// The program's caller, for Lshortfile: above this function and the
// __atomis_logline that called it.
const __atomisLogCallDepth = 3

func __atomisWriteLogged(text string, marker string, std *__atomisLog.Logger) {
	out, isFile := std.Writer().(*__atomisOs.File)
	if !isFile || out != __atomisFd1 && out != __atomisFd2 {
		_ = std.Output(__atomisLogCallDepth, text)
		if isFile {
			// The line is in a file of the program: a marker in stderr would
			// give its place to what was written there before.
			return
		}
		__atomisLock.Lock()
		defer __atomisLock.Unlock()
		_, _ = __atomisFd2.WriteString(marker)
		return
	}
	var formatted __atomisStrings.Builder
	_ = __atomisLog.New(&formatted, std.Prefix(), std.Flags()).Output(__atomisLogCallDepth, text)
	__atomisLock.Lock()
	defer __atomisLock.Unlock()
	_, _ = out.WriteString(formatted.String() + marker)
}
