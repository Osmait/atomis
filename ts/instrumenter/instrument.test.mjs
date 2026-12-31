import { test } from "node:test";
import assert from "node:assert/strict";
import { instrument } from "./instrument.mjs";

const sample = `const price: number = 40;
let tax = 3
const total = applyTax(price, tax);
const [a, b] = [1, 2];
var sum, rest;
for (let i = 0; i < 3; i++) {
	console.log("iter", i);
}
for (const v of [1, 2]) {
	console.error("v", v);
}
console.log("total:", total);
function applyTax(price: number, tax: number): number {
	const inner = price + tax;
	return inner;
}
`;

test("probes simple declarations, top level included", () => {
	const result = instrument(sample, "file:///main.ts", true, [], 1);
	assert.ok(result.generated);
	assert.equal(
		(sample.match(/\n/g) ?? []).length,
		(result.generated.match(/\n/g) ?? []).length,
	);
	assert.match(result.generated, /price: number = 40;; __atomis_probe\(/);
	assert.match(result.generated, /"price", price\);/);
	// ASI case: no original semicolon, ours is added before the call
	assert.match(result.generated, /let tax = 3; __atomis_probe\(/);
	assert.match(result.generated, /const inner = price \+ tax;; __atomis_probe\(/);
	const supported = result.probes.filter((probe) => probe.supported);
	const unsupported = result.probes.filter((probe) => !probe.supported);
	// price, tax, total, inner (destructuring + multi-decl unsupported;
	// for-loop declarations are not VariableStatements and stay untouched)
	assert.equal(supported.length, 4);
	assert.equal(unsupported.length, 2);
	assert.ok(!/let i = 0; __atomis_probe/.test(result.generated));
});

test("log markers pick the console stream and track loops", () => {
	const result = instrument(sample, "file:///main.ts", true, [], 7);
	assert.match(
		result.generated,
		/__atomis_log_loop\(1, 7, 7, 2, 6, 1, "i", i\);/,
	);
	assert.match(
		result.generated,
		/__atomis_log_loop\(2, 7, 10, 2, 9, 1, "v", v\);/,
	);
	assert.match(result.generated, /__atomis_log\(1, 7, 12, 1\);/);
});

test("manual mode inserts only selected ids", () => {
	const all = instrument(sample, "file:///main.ts", true, [], 1);
	const price = all.probes.find((probe) => probe.name === "price");
	const none = instrument(sample, "file:///main.ts", false, [], 1);
	assert.ok(!none.generated.includes("__atomis_probe"));
	const selected = instrument(
		sample,
		"file:///main.ts",
		false,
		[price.probeId],
		1,
	);
	assert.match(selected.generated, /"price", price\);/);
});

test("parse errors carry positions and skip generation", () => {
	const result = instrument(
		"const x = ;\n",
		"file:///main.ts",
		true,
		[],
		1,
	);
	assert.equal(result.generated, undefined);
	assert.equal(result.parseDiagnostics[0].line, 1);
	assert.ok(result.parseDiagnostics[0].column >= 10);
});

test("plain JavaScript parses with the JS script kind", () => {
	const result = instrument(
		"const x = 5\nconsole.log(x)\n",
		"file:///main.js",
		true,
		[],
		1,
	);
	assert.match(result.generated, /const x = 5; __atomis_probe\(/);
});

test("instrumented sources pass through unchanged", () => {
	const source = 'const x = 1; __atomis_probe("a", 1, 7, "x", x);\n';
	const result = instrument(source, "file:///main.ts", true, [], 1);
	assert.equal(result.generated, source);
	assert.equal(result.probes.length, 0);
});

test("a concise arrow body log gains its marker without becoming a statement", () => {
	const source = "const xs = [1, 2];\nxs.forEach((x) => console.log(x));\n";
	const result = instrument(source, "file:///main.ts", true, [], 1);
	assert.match(
		result.generated,
		/\(x\) => \(console\.log\(x\), __atomis_log\(1, 1, 2, 19\)\)/,
	);
	// Still a valid program: reinstrumenting parses it (the instrumenter
	// reports parse errors instead of output when it does not).
	const again = instrument(result.generated, "file:///main.ts", true, [], 1);
	assert.equal(again.generated, result.generated);
});

test("tsx parses as tsx instead of erroring on JSX", () => {
	const source = "const el = <div a={1}>hola</div>;\nexport default el;\n";
	const result = instrument(source, "file:///main.tsx", true, [], 1);
	assert.equal(result.parseDiagnostics.length, 0);
	assert.match(result.generated ?? "", /__atomis_probe\(/);
});

// Instrumented programs must still run: these were valid programs the
// instrumenter used to break (a syntax error, a ReferenceError).
import vm from "node:vm";
const runInstrumented = (source) => {
	const result = instrument(source, "file:///main.ts", true, [], 1);
	assert.ok(result.generated, JSON.stringify(result.parseDiagnostics));
	const logs = [];
	const loopValues = [];
	const context = {
		console: { log: (...args) => logs.push(args.join(" ")), error: () => {} },
		__atomis_probe: () => {},
		__atomis_log: () => {},
		__atomis_log_loop: (...args) => loopValues.push(args[7]),
	};
	vm.runInNewContext(result.generated, context);
	return { logs, loopValues, generated: result.generated };
};

test("a while condition on a member names its receiver, never the member", () => {
	const run = runInstrumented(`
const counter = { running: true, n: 0, tick() { while (this.running) { console.log("tick"); if (++this.n === 2) this.running = false; } } };
counter.tick();
const queue = [1, 2];
while (queue.length > 0) { console.log(queue.shift()); }
let done = false;
while (!done) { console.log("once"); done = true; }
`);
	assert.deepEqual(run.logs, ["tick", "tick", "1", "2", "once"]);
	assert.ok(!/"running", running/.test(run.generated));
	assert.match(run.generated, /"queue"/);
});

test("a condition variable shadowed in the body cannot throw", () => {
	const run = runInstrumented(`
let x = 1;
do { console.log("in"); const x = 0; } while (x-- > 0);
`);
	assert.deepEqual(run.logs, ["in", "in"]);
	const shadowed = runInstrumented(`
let x = 1;
do { console.log("in"); const x = 0; const undefined = 0; } while (x-- > 0);
`);
	assert.deepEqual(shadowed.logs, ["in", "in"]);
});

test("a marker never reads a loop variable that is another one there", () => {
	// Each of these threw a ReferenceError only once instrumented: where the
	// print is, the name is a later declaration, not the loop's variable.
	const run = runInstrumented(`
const users = ["a", "b"];
for (const user of users) {
	const handle = () => { console.log("closure"); const user = "inner"; return user; };
	handle();
}
for (const user of users) { console.log("block"); const user = "inner"; }
for (const user of users) { switch (1) { case 1: console.log("case"); let user = 1; } }
for (const user of users) { (function () { { console.log("var"); } if (user) { var user = 1; } })(); }
for (const user of users) { console.log("function"); class user {} }
for (const user of users) { const C = class user { static { console.log("class"); } }; }
for (const user of users) { const f = (user) => { console.log("parameter"); }; f("p"); }
for (const user of users) { try { throw "e"; } catch (user) { console.log("catch"); } }
for (const user of users.map((name) => { console.log("iterable"); return name; })) {}
for (let i = (() => { console.log("start"); return 0; })(); i < 1; i++) {}
for (const user of users) { for (const [user] of [["x"]].map((e) => { console.log("nested"); return e; })) {} }
`);
	assert.deepEqual(run.logs, [
		...["closure", "block", "case", "var", "function", "class", "parameter", "catch", "iterable"].flatMap((name) => [name, name]),
		"start", "nested", "nested",
	]);
	// None of them shows the value of the other variable.
	assert.deepEqual(run.loopValues, []);
});

test("a closure in a loop still shows the loop's variable", () => {
	const run = runInstrumented(`
for (const user of ["a", "b"]) { const f = () => { const other = 1; console.log("hi"); }; f(); }
let left = 2;
while (left > 0) { [1].forEach((x) => { console.log(x); }); left--; }
`);
	assert.deepEqual(run.loopValues, ["a", "b", 2, 1]);
});

test("markers after a brace-less if, else or loop body stay inside it", () => {
	const run = runInstrumented(`
const ok = false;
if (ok) console.log("yes");
else console.log("no");
for (let i = 0; i < 2; i++) console.log(i);
if (ok) console.log("never")
if (!ok) var shown = 1; else var hidden = 2;
`);
	assert.deepEqual(run.logs, ["no", "0", "1"]);
});

// The real runtime, the way the server runs a program: `node --import` it,
// probe records on fd 3.
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
const RUNTIME = new URL("../runtime/atomis_runtime.mjs", import.meta.url).href;
const runWithRuntime = (source, nodeArgs = []) => {
	const result = instrument(source, "file:///main.mjs", true, [], 1);
	assert.ok(result.generated, JSON.stringify(result.parseDiagnostics));
	const dir = mkdtempSync(join(tmpdir(), "tslive-runtime-"));
	try {
		const entry = join(dir, "main.mjs");
		writeFileSync(entry, result.generated);
		const ran = spawnSync(process.execPath, [...nodeArgs, "--import", RUNTIME, entry], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "pipe", "pipe"],
			maxBuffer: 64 * 1024 * 1024,
		});
		assert.equal(ran.status, 0, ran.stderr);
		const records = String(ran.output[3]).split("\n").filter(Boolean)
			.map((line) => JSON.parse(line));
		return { stdout: ran.stdout, records };
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
};

const lastOf = (records) =>
	Object.fromEntries(records.map((record) => [record.name, [record.preview, record.hits]]));

test("runtime: a probe-heavy loop finishes and ends on its last value", () => {
	const run = runWithRuntime(`
function f(n) { const y = n * 2; return y; }
let last = 0;
for (let i = 0; i < 20000; i++) { const x = f(i); last = x; }
console.log(last);
`);
	assert.match(run.stdout, /^39998\n/);
	// The last iteration's value with every hit counted, from a few hundred
	// records instead of 40,000 the server cut off mid-run.
	assert.deepEqual(lastOf(run.records), { last: ["0", 1], y: ["39998", 20000], x: ["39998", 20000] });
	assert.ok(run.records.length < 300, `${run.records.length} records`);
	assert.deepEqual(run.records.map((record) => record.sequence), [...Array(run.records.length).keys()]);
	assert.deepEqual(
		run.records.filter((record) => record.name === "x").slice(0, 100).map((record) => record.hits),
		Array.from({ length: 100 }, (_, index) => index + 1),
	);
});

test("runtime: a loop past the first hits shows its last iteration", () => {
	const run = runWithRuntime(`
let total = 0;
for (let i = 0; i < 500; i++) { total += i; const seen = total; }
`);
	assert.deepEqual(lastOf(run.records).seen, ["124750", 500]);
});

test("runtime: a program that stops probing still sends its latest value", () => {
	const run = runWithRuntime(`
for (let i = 0; i < 250; i++) { const tick = i; }
setTimeout(() => { process.removeAllListeners("exit"); console.log("later"); }, 300);
`);
	const ticks = run.records.filter((record) => record.name === "tick");
	// With the exit flush taken away, only the timer can have sent the last
	// value: the first hundred, the 101st (the first flush), then 249.
	assert.deepEqual([ticks.at(-1).preview, ticks.at(-1).hits], ["249", 250]);
	assert.equal(ticks.length, 102);
	assert.match(run.stdout, /later/);
});

test("runtime: the latest values survive a program that patches Map and hooks inspect", () => {
	const run = runWithRuntime(`
Map.prototype.get = () => 0;
Map.prototype.set = function () { return this; };
Map.prototype[Symbol.iterator] = function* () {};
class Loud {
	constructor(n) { this.n = n; }
	[Symbol.for("nodejs.util.inspect.custom")]() { const inner = this.n; return \`Loud(\${inner})\`; }
}
for (let i = 0; i < 300; i++) { const loud = new Loud(i); }
`);
	const last = lastOf(run.records);
	assert.deepEqual(last.loud, ["Loud(299)", 300]);
	// The inspect hook's own probe, hit while values were being sent.
	assert.equal(last.inner[0], "299");
});

test("runtime: past the run-wide budget no probe reports more until exit", () => {
	const functions = Array.from({ length: 150 }, (_, n) => `function f${n}(i) { const v${n} = i; return v${n}; }`);
	const run = runWithRuntime(`${functions.join("\n")}
const fs = [${functions.map((_, n) => `f${n}`).join(", ")}];
for (let i = 0; i < 100; i++) for (const f of fs) f(i);
`);
	// 10,000 while the program ran, then each probe's waiting value.
	assert.ok(run.records.length > 10_000 && run.records.length <= 10_151, `${run.records.length}`);
	const last = lastOf(run.records);
	delete last.fs;
	assert.deepEqual(new Set(Object.values(last).map(String)), new Set(["99,100"]));
});

test("runtime: past the run-wide budget a waiting value does not keep the program's object alive", () => {
	const functions = Array.from({ length: 101 }, (_, n) => `function f${n}(i) { const v${n} = i; return v${n}; }`);
	const run = runWithRuntime(`${functions.join("\n")}
const fs = [${functions.map((_, n) => `f${n}`).join(", ")}];
for (let i = 0; i < 100; i++) for (const f of fs) f(i);
let ref;
function hold() { const big = { payload: "p".repeat(1000) }; ref = new WeakRef(big); }
hold();
await new Promise((resolve) => setTimeout(resolve, 300));
globalThis.gc();
console.log(ref.deref() === undefined ? "freed" : "held");
`, ["--expose-gc"]);
	// Nothing can be sent before the exit; the waiting value held \`big\`
	// (any graph it reached) alive until then.
	assert.match(run.stdout, /^freed\n/);
	const big = run.records.filter((record) => record.name === "big");
	assert.equal(big.length, 1);
	assert.equal(big[0].hits, 1);
	assert.ok(big[0].preview.startsWith("{ payload: 'ppp"), big[0].preview);
});

test("runtime: past the budget an inspect hook that probes does not render its own value again", () => {
	const functions = Array.from({ length: 101 }, (_, n) => `function f${n}(i) { const v${n} = i; return v${n}; }`);
	const run = runWithRuntime(`${functions.join("\n")}
const fs = [${functions.map((_, n) => `f${n}`).join(", ")}];
for (let i = 0; i < 100; i++) for (const f of fs) f(i);
let calls = 0;
function spin() { const until = Date.now() + 150; while (Date.now() < until); }
function poke() { const inner = calls; return inner; }
function hold() {
	const s = {
		[Symbol.for("nodejs.util.inspect.custom")]() {
			calls++;
			// Bounded, so the old runtime's recursion ends.
			if (calls < 4) { spin(); poke(); }
			return "slow";
		},
	};
	return s;
}
hold();
spin();
poke();
console.log(calls);
`);
	// The hook ran past the flush interval and probed: that probe's flush
	// rendered the same waiting value again, from inside its own render.
	assert.match(run.stdout, /^1\n/);
	const held = run.records.filter((record) => record.name === "s");
	assert.equal(held.length, 1);
	assert.equal(held[0].preview, "slow");
});

test("runtime: a value an inspect hook adds past the budget is let go without another probe", () => {
	const functions = Array.from({ length: 101 }, (_, n) => `function f${n}(i) { const v${n} = i; return v${n}; }`);
	const run = runWithRuntime(`${functions.join("\n")}
const fs = [${functions.map((_, n) => `f${n}`).join(", ")}];
for (let i = 0; i < 100; i++) for (const f of fs) f(i);
const refs = [];
// No probe in the hook but \`big\`'s: its own is the one that flushes.
function spin(until = Date.now() + 150) { while (Date.now() < until); }
function kept(value) { refs.push(new WeakRef(value)); return value; }
function make() { const big = kept({ payload: "p".repeat(1000) }); }
function hold() {
	const s = { [Symbol.for("nodejs.util.inspect.custom")]() { spin(); make(); return "slow"; } };
	return s;
}
// The budget's own flush timer has fired: none is waiting.
await new Promise((resolve) => setTimeout(resolve, 300));
spin();
hold();
await new Promise((resolve) => setTimeout(resolve, 400));
globalThis.gc();
console.log(refs[0].deref() === undefined ? "freed" : "held");
`, ["--expose-gc"]);
	// \`big\` was hit inside the hook, while its value was being settled:
	// that nested pass was put off, and nothing else came to settle it.
	assert.match(run.stdout, /^freed\n/);
	const big = run.records.filter((record) => record.name === "big");
	assert.equal(big.length, 1);
	assert.ok(big[0].preview.startsWith("{ payload: 'ppp"), big[0].preview);
});

test("runtime: a plain object with many keys is previewed from its first keys", () => {
	const run = runWithRuntime(`
const wide = {};
for (let i = 0; i < 100000; i++) wide["k" + i] = "x".repeat(200);
const start = performance.now();
for (let i = 0; i < 5; i++) { const copy = wide; }
console.log(performance.now() - start);
function looped() { const inner = { a: 1 }; inner.self = inner; return inner; }
const cycle = looped();
const getter = { get boom() { throw new Error("ran a getter"); }, n: 1 };
`);
	// Inspecting all 100k keys took over 200 ms a probe, for 512 characters.
	assert.ok(Number(run.stdout.split("\n")[0]) < 500, run.stdout);
	const previews = Object.fromEntries(run.records.map((record) => [record.name, record]));
	assert.equal(previews.copy.truncated, true);
	assert.ok(previews.copy.preview.startsWith(`{ k0: '${"x".repeat(200)}', k1: '`));
	// What the cut keeps is what the whole object showed.
	assert.equal(previews.cycle.preview, "<ref *1> { a: 1, self: [Circular *1] }");
	assert.equal(previews.getter.preview, "{ boom: [Getter], n: 1 }");
});
