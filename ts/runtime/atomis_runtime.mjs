// Atomis session runtime for TypeScript/JavaScript. Loaded via `node
// --import` so the globals exist before ANY user module executes; probe
// values flow as NDJSON on fd 3 and log markers on the stream that the
// original console call writes to.
import { writeSync } from "node:fs";
import { performance } from "node:perf_hooks";
import { setTimeout } from "node:timers";
import { inspect, types } from "node:util";

const MAX_PREVIEW = 512;
const MARKER_START = "\u001e";
const MARKER_END = "\u001f";
let sequence = 0;

// A probe in a hot loop must not send every hit: that was a record (inspect,
// JSON, a write, server work) per iteration, and the server cut the run
// off. Each probe sends its first hits as they happen; past those it keeps
// only its latest value, sent at most every FLUSH_MS (on the next hit, or
// by a timer that never keeps the process alive) and once more at exit, so
// the editor ends on the last value with the true hit count. MAX_RECORDS
// bounds what a run sends while it runs (a program with very many probes);
// the exit flush is one per probe.
const MAX_HITS_PER_PROBE = 100;
const MAX_RECORDS = 10_000;
const FLUSH_MS = 100;
// Dictionaries without a prototype, read with captured Object functions
// (below): a program that patches Map or its iterator must not change
// what the runtime does.
const hits = Object.create(null);
/** probe id -> the latest hit not yet sent, its value kept as is: it is
 * formatted when sent, so an object changed since shows as it is then.
 * Once the run's budget is spent nothing goes out before the exit, and a
 * kept value would hold the program's objects (a whole graph) alive until
 * then: each flush tick swaps it for its formatted text (`shown`). */
const pending = Object.create(null);
const now = performance.now.bind(performance);
let records = 0;
let nextFlush = 0;
let timer;
let settling = false;

// Taken now, before any user module runs: a program that replaces these
// globals must not change what (or whether) a preview runs.
const { create, defineProperty, getOwnPropertyDescriptor, getPrototypeOf, keys } = Object;
const { ownKeys } = Reflect;
const SafeMap = Map;

const INSPECT_OPTIONS = {
	depth: 3,
	maxArrayLength: 20,
	maxStringLength: 256,
	breakLength: Infinity,
	compact: true,
};
/** Keys of a plain object rendered at most; see `bounded`. */
const MAX_KEYS = 128;

function writeFd(fd, text) {
	try {
		writeSync(fd, text);
	} catch {
		// fd 3 absent outside the supervisor; ignore
	}
}

function truncate(preview) {
	if (preview.length <= MAX_PREVIEW) return { preview, truncated: false };
	return { preview: `${preview.slice(0, MAX_PREVIEW)}…`, truncated: true };
}

/** An object literal or `Object.create(null)`: one whose own properties
 * are all there is to show, and whose inspection runs no user code. */
function isPlainObject(value) {
	if (value === null || typeof value !== "object") return false;
	if (
		types.isProxy(value) ||
		types.isModuleNamespaceObject(value) ||
		types.isArgumentsObject(value)
	)
		return false;
	const prototype = getPrototypeOf(value);
	return prototype === Object.prototype || prototype === null;
}

/**
 * `inspect` has no limit on an object's keys: a 300k-key object became a
 * 5 MB string to keep 512 characters of it. A plain object with more than
 * MAX_KEYS keys (at any depth inspect reaches through plain objects) is
 * swapped for a copy of its first MAX_KEYS. Each key renders as at least
 * `a: 1, `, so those alone overflow the preview: the text that survives
 * the cut is the one the whole object gave. Anything else is returned as
 * is. Descriptors are copied, never read through: a getter stays
 * `[Getter]` and runs no user code.
 */
function bounded(value, depth, seen) {
	if (depth > INSPECT_OPTIONS.depth || !isPlainObject(value)) return value;
	if (seen.has(value)) return seen.get(value);
	const shown = keys(value);
	const cut = shown.length > MAX_KEYS;
	const copy = create(getPrototypeOf(value));
	// Registered before the children: a cycle back to this object must
	// land on the copy, or the original's full size would come back.
	seen.set(value, copy);
	let changed = cut;
	// Cut, only the first string keys matter (symbols render after them);
	// whole, every own key is copied so the copy renders the same. Indexed,
	// not iterated: a program may have replaced Array's iterator.
	const list = cut ? shown : ownKeys(value);
	const count = cut ? MAX_KEYS : list.length;
	for (let index = 0; index < count; index++) {
		const key = list[index];
		const descriptor = getOwnPropertyDescriptor(value, key);
		if ("value" in descriptor) {
			const inner = bounded(descriptor.value, depth + 1, seen);
			if (inner !== descriptor.value) changed = true;
			descriptor.value = inner;
		}
		defineProperty(copy, key, descriptor);
	}
	if (changed) return copy;
	seen.set(value, value);
	return value;
}

function renderPreview(value) {
	try {
		return inspect(bounded(value, 0, new SafeMap()), INSPECT_OPTIONS);
	} catch {
		return "<preview unavailable>";
	}
}

function typeName(value) {
	// A Proxy trap or a hostile getter can throw on `.constructor`; the
	// probe site is inside the user's own program, so nothing here may
	// propagate back into it.
	try {
		if (value === null) return "null";
		if (Array.isArray(value)) return "Array";
		const kind = typeof value;
		if (kind === "object" || kind === "function")
			return value.constructor?.name ?? kind;
		return kind;
	} catch {
		return "unknown";
	}
}

/** A value as a record shows it. */
function shown(value) {
	const { preview, truncated } = truncate(renderPreview(value));
	return { typeName: typeName(value), preview, truncated };
}

function send(probeId, line, column, name, value, count) {
	sendShown(probeId, line, column, name, shown(value), count);
}

function sendShown(probeId, line, column, name, { typeName, preview, truncated }, count) {
	const record = {
		protocolVersion: 1,
		kind: "probe_value",
		probeId,
		name,
		line,
		column,
		typeName,
		preview,
		truncated,
		hits: count,
		sequence: sequence++,
	};
	writeFd(3, `${JSON.stringify(record)}\n`);
}

/** Past the run's budget: the waiting values become their text, and the
 * program's objects are the program's again. */
function settle() {
	// Rendering runs the program's inspect hooks, and a probe hit there can
	// flush (and so settle) again: that nested pass must not render the
	// value being rendered, or a hook that takes long enough recurses. What
	// the hook adds waits for the next pass, which a timer makes sure of:
	// the program may not probe again for a while (and the nested probe's
	// flush took the place of its own timer).
	if (settling) {
		if (timer === undefined) timer = setTimeout(onTimer, FLUSH_MS).unref();
		return;
	}
	settling = true;
	try {
		const waiting = keys(pending);
		for (let index = 0; index < waiting.length; index++) {
			const hit = pending[waiting[index]];
			if (hit === undefined || hit.shown !== undefined) continue;
			hit.shown = shown(hit.value);
			hit.value = undefined;
		}
	} finally {
		settling = false;
	}
}

/** Sends the latest value of every probe that has one waiting: within the
 * run's budget while the program runs, all of them at exit. */
function flush(final) {
	nextFlush = now() + FLUSH_MS;
	// Sending formats the value, which may run the program's own inspect
	// hook, and a probe hit there adds to `pending` meanwhile: each pass
	// works on a snapshot, and at exit a few more passes send what the
	// hooks added (a hook that always adds cannot keep the program alive).
	for (let pass = 0; pass < (final ? 3 : 1); pass++) {
		const waiting = keys(pending);
		if (waiting.length === 0) return;
		for (let index = 0; index < waiting.length; index++) {
			if (!final && records >= MAX_RECORDS) {
				settle();
				return;
			}
			const probeId = waiting[index];
			const hit = pending[probeId];
			if (hit === undefined) continue;
			delete pending[probeId];
			if (!final) records++;
			sendShown(probeId, hit.line, hit.column, hit.name, hit.shown ?? shown(hit.value), hits[probeId]);
		}
	}
}

function onTimer() {
	timer = undefined;
	flush(false);
}

globalThis.__atomis_probe = (probeId, line, column, name, value) => {
	const count = (hits[probeId] ?? 0) + 1;
	hits[probeId] = count;
	if (count <= MAX_HITS_PER_PROBE && records < MAX_RECORDS) {
		records++;
		send(probeId, line, column, name, value, count);
		return;
	}
	pending[probeId] = { line, column, name, value };
	if (now() >= nextFlush) flush(false);
	// A program that stops probing (waiting on input, a server between
	// requests) still gets its latest values out. Unref'd: the timer never
	// keeps a finished program alive.
	else if (timer === undefined) timer = setTimeout(onTimer, FLUSH_MS).unref();
};

// Registered before any user code. Not reached on a fatal crash or a
// signal: those lose the waiting values.
process.on("exit", () => flush(true));

globalThis.__atomis_log = (fd, fileId, line, column) => {
	writeFd(fd, `${MARKER_START}ATOMIS_LOG:${fileId}:${line}:${column}${MARKER_END}`);
};

globalThis.__atomis_log_loop = (
	fd,
	fileId,
	line,
	column,
	loopLine,
	loopColumn,
	variable,
	value,
) => {
	const { preview } = truncate(renderPreview(value));
	writeFd(
		fd,
		`${MARKER_START}ATOMIS_LOG:${fileId}:${line}:${column}:${loopLine}:${loopColumn}:${variable}:${preview}${MARKER_END}`,
	);
};
