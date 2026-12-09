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
