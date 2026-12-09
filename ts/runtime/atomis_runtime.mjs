// Atomis session runtime for TypeScript/JavaScript. Loaded via `node
// --import` so the globals exist before ANY user module executes; probe
// values flow as NDJSON on fd 3 and log markers on the stream that the
// original console call writes to.
import { writeSync } from "node:fs";
import { inspect, types } from "node:util";

const MAX_PREVIEW = 512;
const MARKER_START = "\u001e";
const MARKER_END = "\u001f";
let sequence = 0;

// A probe in a hot loop must stop costing the program anything once nobody
// will see it: the editor shows the first values of each probe, and the
// server keeps a bounded number per run. Past either bound a probe returns
// before formatting anything.
const MAX_HITS_PER_PROBE = 100;
const MAX_RECORDS = 10_000;
const hits = new Map();
let records = 0;

function admit(probeId) {
	if (records >= MAX_RECORDS) return false;
	const seen = hits.get(probeId) ?? 0;
	if (seen >= MAX_HITS_PER_PROBE) return false;
	hits.set(probeId, seen + 1);
	records++;
	return true;
}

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

globalThis.__atomis_probe = (probeId, line, column, name, value) => {
	if (!admit(probeId)) return;
	const { preview, truncated } = truncate(renderPreview(value));
	const record = {
		protocolVersion: 1,
		kind: "probe_value",
		probeId,
		name,
		line,
		column,
		typeName: typeName(value),
		preview,
		truncated,
		sequence: sequence++,
	};
	writeFd(3, `${JSON.stringify(record)}\n`);
};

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
