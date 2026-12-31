import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { charArrayType, instrument, scalarArrayType, THREAD_ARGS } from "./clive-instrument.mjs";

const STANDARD = { c: "-std=gnu17", cpp: "-std=c++20" };

/** The tests run twice: with the real headers, as the server does when it
 * can, and from `stubs.test.mjs` with stubs. */
const STUBS = Boolean(process.env.ATOMIS_TEST_STUBS);

/** The headers that a program includes, precompiled; once for each list. */
const headersOf = (() => {
	const built = new Map();
	let dir;
	return (source, lang) => {
		const includes = [...source.matchAll(/^[ \t]*#[ \t]*include[ \t]*<([^>]+)>/gm)]
			.map(([, header]) => `#if __has_include(<${header}>)\n#include <${header}>\n#endif\n`);
		const text = [...new Set(includes)].join("");
		const key = `${lang}\n${text}`;
		if (built.has(key)) return built.get(key);
		if (!dir) {
			dir = mkdtempSync(join(tmpdir(), "clive-headers-"));
			process.on("exit", () => rmSync(dir, { recursive: true, force: true }));
		}
		const header = join(dir, `${built.size}.h`);
		const pch = `${header}.pch`;
		writeFileSync(header, text);
		const [compiler, language] = lang === "cpp" ? ["clang++", "c++-header"] : ["clang", "c-header"];
		const compiled = spawnSync(compiler, [STANDARD[lang], ...THREAD_ARGS, "-g", "-O0", "-x", language, header, "-o", pch], { encoding: "utf8" });
		assert.equal(compiled.status ?? 0, 0, compiled.stderr);
		built.set(key, pch);
		return pch;
	};
})();

function run(source, lang, name = lang === "cpp" ? "main.cpp" : "main.c") {
	const dir = mkdtempSync(join(tmpdir(), "clive-test-"));
	const inputPath = join(dir, name);
	writeFileSync(inputPath, source);
	try {
		return instrument(source, {
			inputPath,
			pch: STUBS ? undefined : headersOf(source, lang),
			uri: `file://${inputPath}`,
			lang,
			autoInspect: true,
			manualIds: [],
			fileId: 1,
		});
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
}

const C_SAMPLE = `#include <stdio.h>

int apply_tax(int price, int tax) { return price + tax; }

int main(void) {
	int price = 40;
	double rate = 1.5;
	int total = apply_tax(price, 3);
	int a, b;
	for (int i = 0; i < 3; i++) {
		printf("iter %d\\n", i);
	}
	fprintf(stderr, "done\\n");
	return 0;
}
`;

test("C: probes simple declarations and skips for-init", () => {
	const result = run(C_SAMPLE, "c");
	assert.equal(
		(C_SAMPLE.match(/\n/g) ?? []).length,
		(result.generated.match(/\n/g) ?? []).length,
	);
	assert.match(result.generated, /int price = 40; __atomis_probe\("/);
	assert.match(result.generated, /"price", price\);/);
	assert.match(result.generated, /double rate = 1\.5; __atomis_probe\(/);
	assert.ok(!/int i = 0; __atomis_probe/.test(result.generated));
	const supported = result.probes.filter((probe) => probe.supported);
	assert.equal(supported.length, 3);
});

test("C: arrays of numbers get the array probe; char arrays stay strings", () => {
	const source = `int main(void) {
	int list[] = {1, 2, 3, 4};
	char word[] = "hi";
	double grid[2][2] = {{1, 2}, {3, 4}};
	return list[0] + word[0] + (int)grid[0][0];
}
`;
	const result = run(source, "c");
	assert.match(
		result.generated,
		/int list\[\] = \{1, 2, 3, 4\}; __atomis_probe_array\("[0-9a-f]+", 2, 6, "list", "int\[4\]", list\);/,
	);
	assert.match(
		result.generated,
		/char word\[\] = "hi"; __atomis_probe_chars\("[0-9a-f]+", 3, 7, "word", "char\[3\]", word\);/,
	);
	// Nested arrays are not taken for flat ones.
	assert.ok(!/"grid", "/.test(result.generated));
	assert.equal(
		(source.match(/\n/g) ?? []).length,
		(result.generated.match(/\n/g) ?? []).length,
	);
});

test("C: an array of a type from a system header is never taken for one of int", () => {
	// Stubbed headers leave these types unknown; clang recovers them as
	// `int[2]` and `const int[2]` and marks the declarations invalid.
	const source = `#include <pthread.h>
#include <stddef.h>
int main(void) {
	static pthread_mutex_t locks[2] = {0};
	const size_t sizes[2] = {1, 2};
	int counts[2] = {3, 4};
	return (int)sizes[0] + counts[0] + (&locks[0] == &locks[1]);
}
`;
	const result = run(source, "c");
	if (STUBS) {
		assert.match(result.generated, /"locks", locks\);/);
		assert.match(result.generated, /"sizes", sizes\);/);
		assert.ok(!/"(locks|sizes)", "/.test(result.generated), result.generated);
	} else {
		assert.match(result.generated, /"locks", "pthread_mutex_t\[2\]", locks\);/);
		assert.match(result.generated, /"sizes", "const size_t\[2\]", sizes\);/);
	}
	assert.match(result.generated, /"counts", "int\[2\]", counts\);/);
});

test("scalarArrayType takes flat arrays of numbers only", () => {
	assert.equal(scalarArrayType("int[4]"), "int[4]");
	assert.equal(scalarArrayType("const unsigned long[2]"), "const unsigned long[2]");
	assert.equal(scalarArrayType("unsigned char[3]"), "unsigned char[3]");
	assert.equal(scalarArrayType("double[0]"), "double[0]");
	assert.equal(scalarArrayType("char[3]"), undefined);
	assert.equal(scalarArrayType("const char[3]"), undefined);
	assert.equal(scalarArrayType("int[2][3]"), undefined);
	assert.equal(scalarArrayType("struct point[2]"), undefined);
	assert.equal(scalarArrayType("int *"), undefined);
	assert.equal(scalarArrayType(undefined), undefined);
});

test("charArrayType takes flat arrays of plain char only", () => {
	assert.equal(charArrayType("char[3]"), "char[3]");
	assert.equal(charArrayType("const char[3]"), "const char[3]");
	assert.equal(charArrayType("volatile char[3]"), undefined);
	assert.equal(charArrayType("unsigned char[3]"), undefined);
	assert.equal(charArrayType("signed char[3]"), undefined);
	assert.equal(charArrayType("char[2][3]"), undefined);
	assert.equal(charArrayType("char *"), undefined);
	assert.equal(charArrayType(undefined), undefined);
});

test("C: the array probe compiles and previews the elements", (t) => {
	if (spawnSync("clang", ["--version"]).status !== 0) {
		t.skip("clang is not installed");
		return;
	}
	const source = `#include <stdio.h>
int main(void) {
	int list[] = {1, 2, 3, 4};
	unsigned char bytes[] = {0, 255};
	double rates[] = {1.5, -2};
	long big[400] = {7};
	char word[] = "hi";
	printf("%d %d %g %ld %s\\n", list[0], bytes[1], rates[0], big[0], word);
	return 0;
}
`;
	const dir = mkdtempSync(join(tmpdir(), "clive-run-"));
	try {
		const result = run(source, "c");
		const generated = join(dir, "main.c");
		writeFileSync(generated, result.generated);
		const binary = join(dir, "main");
		const compiled = spawnSync("clang", ["-std=c17", "-Wall", "-Wextra", "-Werror",
			"-include", RUNTIME.c, ...runtimeObjects("c"), generated, "-o", binary], { encoding: "utf8" });
		assert.equal(compiled.status, 0, compiled.stderr);
		const ran = spawnSync(binary, [], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "pipe", "pipe"],
			maxBuffer: 64 * 1024 * 1024,
		});
		assert.equal(ran.status, 0, ran.stderr);
		const previews = Object.fromEntries(String(ran.output[3]).trim().split("\n")
			.map((line) => JSON.parse(line)).map((probe) => [probe.name, probe]));
		assert.equal(previews.list.preview, "{1, 2, 3, 4}");
		assert.equal(previews.list.typeName, "int[4]");
		assert.equal(previews.list.sizeBytes, 16);
		assert.equal(previews.bytes.preview, "{0, 255}");
		assert.equal(previews.rates.preview, "{1.5, -2}");
		// Too long for one preview: it says so instead of cutting mid-number.
		assert.match(previews.big.preview, /^\{7, 0, 0, .*0, …\}$/);
		assert.ok(Buffer.byteLength(previews.big.preview) < 512);
		assert.equal(previews.word.preview, '"hi"');
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});

test("C: log markers use the comma operator and track loops", () => {
	const result = run(C_SAMPLE, "c");
	assert.match(
		result.generated,
		/__atomis_printf_held\("iter %d\\n", i\), __atomis_log_loop_held\(1, 1, 11, \d+, 10, \d+, "i", i\)/,
	);
	assert.match(result.generated, /, __atomis_log_held\(2, 1, 13, \d+\)/);
});

test("C++: recovery keeps unknown-type declarations probed", () => {
	const source = `#include <string>\n#include <iostream>\n\nint main() {\n\tint price = 40;\n\tstd::string name = "x";\n\tstd::cout << name << price;\n\treturn 0;\n}\n`;
	const result = run(source, "cpp");
	assert.match(result.generated, /"price", price\);/);
	assert.match(result.generated, /"name", name\);/);
	assert.match(result.generated, /, __atomis_log\(1, 1, 7, \d+\)/);
});

test("C++: output inside try/catch does not instrument the enclosing statement", () => {
	const source = `#include <iostream>
#include <stdexcept>
int main() {
	try {
		std::cout << "hello";
		throw std::runtime_error("expected");
	} catch (const std::exception &e) {
		std::cerr << e.what();
	}
	return 0;
}
`;
	const result = run(source, "cpp");
	assert.doesNotMatch(result.generated, /\}, __atomis_log/);
	assert.equal((result.generated.match(/__atomis_log\(/g) ?? []).length, 2);
	const dir = mkdtempSync(join(tmpdir(), "clive-compile-"));
	try {
		const input = join(dir, "main.cpp");
		writeFileSync(input, result.generated);
		const output = spawnSync("clang++", [
			"-std=c++20", "-fsyntax-only", "-include",
			fileURLToPath(new URL("../runtime/atomis_runtime.hpp", import.meta.url)), input,
		], { encoding: "utf8" });
		assert.equal(output.status, 0, output.stderr);
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});

test("passthrough for already instrumented sources", () => {
	const source = 'int main(void) { int x = 1; __atomis_probe("a", 1, 1, "x", x); }\n';
	const result = run(source, "c");
	assert.equal(result.generated, source);
	assert.equal(result.probes.length, 0);
});

test("C: bytes before an insertion point do not shift the splice", () => {
	// The comment carries multibyte characters; clang's offsets are bytes,
	// and slicing by UTF-16 units used to land every later insertion a few
	// bytes early — inside a token.
	const source = `// año señor 🎉 medición
int main(void) {
	int price = 40;
	return price;
}
`;
	const result = run(source, "c");
	assert.match(result.generated, /int price = 40; __atomis_probe\("/);
	// The splice landed exactly after the semicolon, not mid-token.
	assert.ok(!result.generated.includes("40 ;"));
	assert.equal(
		(source.match(/\n/g) ?? []).length,
		(result.generated.match(/\n/g) ?? []).length,
	);
});

test("C++: an if-init declaration stays inside its parentheses", () => {
	const source = `int f() { return 3; }
int main() {
	if (int x = f(); x > 0) {
		return x;
	}
	return 0;
}
`;
	const result = run(source, "cpp");
	assert.ok(
		!/f\(\);[^)]*__atomis_probe/.test(result.generated),
		`probe spliced into the if header:\n${result.generated}`,
	);
});

test("C++: a lambda body does not borrow the enclosing loop's variable", () => {
	const source = `#include <cstdio>
int main() {
	for (int i = 0; i < 2; i++) {
		auto f = []() { printf("x\\n"); };
		f();
	}
	return 0;
}
`;
	const result = run(source, "cpp");
	assert.ok(
		!result.generated.includes("__atomis_log_loop"),
		`loop marker inside a lambda cannot capture i:\n${result.generated}`,
	);
});

test("C++: a cout line inside a raw string is data, not a statement", () => {
	const source = `#include <iostream>
int main() {
	const char *doc = R"(
std::cout << x;
)";
	std::cout << doc;
	return 0;
}
`;
	const result = run(source, "cpp");
	// One marker for the real cout; none spliced into the raw string.
	assert.ok(
		!result.generated.includes('std::cout << x;, __atomis_log'),
		`marker spliced into string content:\n${result.generated}`,
	);
});

test("the per-session worker answers exactly what the CLI writes", async () => {
	// The server prefers the worker and falls back to the CLI; a session
	// must not see a difference between the two.
	const { execFileSync } = await import("node:child_process");
	const { readFileSync } = await import("node:fs");
	const here = import.meta.dirname;
	const dir = mkdtempSync(join(tmpdir(), "clive-worker-"));
	try {
		const input = join(dir, "main.cpp");
		writeFileSync(input, '#include <cstdio>\nint main() {\n  int price = 40;\n  int tax = 3;\n  std::printf("%d\\n", price + tax);\n}\n');
		const output = join(dir, "out.cpp");
		const sourceMap = join(dir, "map.json");
		const cli = execFileSync("node", [join(here, "clive-instrument.mjs"), "--lang", "cpp", "--input", input, "--output", output, "--source-map", sourceMap, "--uri", "file:///w/src/main.cpp", "--version", "3", "--file-id", "1"], { encoding: "utf8" });
		const request = { id: 5, inputPath: input, lang: "cpp", uri: "file:///w/src/main.cpp", version: 3, fileId: 1, autoInspect: true, manual: [], output, sourceMap };
		const answers = execFileSync("node", [join(here, "worker.mjs")], { input: `${JSON.stringify(request)}\nnot json\n`, encoding: "utf8" })
			.trim().split("\n").map((line) => JSON.parse(line));
		assert.equal(answers[0].id, 5);
		assert.equal(answers[0].json, cli.trim());
		assert.equal(answers[0].generated, readFileSync(output, "utf8"));
		assert.ok(answers[1].error, "a bad line is answered, not fatal");
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});

const runtimePath = (name) => fileURLToPath(new URL(`../runtime/${name}`, import.meta.url));
const RUNTIME = { c: runtimePath("atomis_runtime.h"), cpp: runtimePath("atomis_runtime.hpp") };

/** The code of the runtime as objects to link first, as the server does:
 * compiled once for each set of flags. */
const runtimeObjects = (() => {
	const built = new Map();
	let dir;
	return (lang, flags = []) => {
		const key = [lang, ...flags].join(" ");
		if (built.has(key)) return built.get(key);
		if (!dir) {
			dir = mkdtempSync(join(tmpdir(), "clive-runtime-"));
			process.on("exit", () => rmSync(dir, { recursive: true, force: true }));
		}
		const sources = [["clang", "-std=gnu17", "atomis_runtime.c"]];
		if (lang === "cpp") sources.push(["clang++", "-std=c++20", "atomis_stream.cpp"]);
		const objects = sources.map(([compiler, standard, name]) => {
			const object = join(dir, `${built.size}-${name}.o`);
			const compiled = spawnSync(compiler, [standard, "-O2", "-fno-builtin", "-Wall", "-Wextra",
				"-Werror", ...flags, "-c", runtimePath(name), "-o", object], { encoding: "utf8" });
			assert.equal(compiled.status, 0, compiled.stderr);
			return object;
		});
		built.set(key, objects);
		return objects;
	};
})();

/** Instruments every file, compiles them into one program the way the
 * server does (one clang call, runtime `-include`d), and runs it.
 * `flags` go to the compiler as well (a sanitizer); a `timeout` (ms) fails
 * a run that hangs instead of waiting for it; `runtimeFlags` are only for
 * the code of the runtime. */
function buildAndRun(t, files, lang, flags = [], timeout = 0, runtimeFlags = []) {
	const compiler = lang === "cpp" ? "clang++" : "clang";
	if (spawnSync(compiler, ["--version"]).status !== 0) {
		t.skip(`${compiler} is not installed`);
		return undefined;
	}
	const dir = mkdtempSync(join(tmpdir(), "clive-build-"));
	try {
		const results = {};
		const paths = [];
		for (const [name, source] of Object.entries(files)) {
			results[name] = run(source, lang, name);
			assert.equal(
				(source.match(/\n/g) ?? []).length,
				(results[name].generated.match(/\n/g) ?? []).length,
			);
			const path = join(dir, name);
			writeFileSync(path, results[name].generated);
			paths.push(path);
		}
		const binary = join(dir, "main");
		const compiled = spawnSync(compiler, [
			STANDARD[lang], "-Wall", "-Wextra", "-Werror", "-Wno-unused-function", ...flags,
			"-include", RUNTIME[lang], ...runtimeObjects(lang, [...flags.filter((flag) => /^-(fsanitize|g)/.test(flag)), ...runtimeFlags]),
			...paths, "-o", binary,
		], { encoding: "utf8" });
		const generated = Object.values(results).map((result) => result.generated).join("\n");
		assert.equal(compiled.status, 0, `${compiled.stderr}\n${generated}`);
		const ran = spawnSync(binary, [], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "pipe", "pipe"],
			maxBuffer: 64 * 1024 * 1024,
			timeout,
		});
		assert.equal(ran.status, 0, ran.signal ? `killed by ${ran.signal} (a hang)` : ran.stderr);
		const probes = String(ran.output[3]).trim().split("\n").filter(Boolean)
			.map((line) => JSON.parse(line));
		return { results, stdout: ran.stdout, probes };
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
}

const marker = (body) => `\u001EATOMIS_LOG:${body}\u001F`;

test("C++: a range-for marker names the loop variable, not clang's __range1", (t) => {
	const source = `#include <cstdio>
int main() {
	int arr[] = {1, 2};
	for (int x : arr) {
		printf("%d\\n", x);
	}
	for (int base = 10; int y : arr) {
		printf("%d\\n", base + y);
	}
	struct Pair { int a, b; } pairs[1] = {{7, 8}};
	for (auto [a, b] : pairs) {
		printf("%d\\n", a + b);
	}
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	assert.doesNotMatch(built.results["main.cpp"].generated, /__range|__begin|__end/);
	assert.equal(
		built.stdout,
		`1\n${marker("1:5:3:4:2:x:1")}2\n${marker("1:5:3:4:2:x:2")}` +
			`11\n${marker("1:8:3:7:2:y:1")}12\n${marker("1:8:3:7:2:y:2")}` +
			`15\n${marker("1:12:3:11:2:a:7")}`,
	);
});

test("C: output inside a macro is never spliced into the #define", (t) => {
	const source = `#include <stdio.h>
#define SHOW(x) printf("%d\\n", (x))
#define WRAP(x) x
#define DECL(n) int n = 5;
int main(void) {
	SHOW(1);
	SHOW(2);
	int written = SHOW(3);
	WRAP(printf("%d\\n", written));
	DECL(k)
	printf("%d\\n", k);
	return 0;
}
`;
	const built = buildAndRun(t, { "main.c": source }, "c");
	if (!built) return;
	const generated = built.results["main.c"].generated;
	for (const line of source.split("\n").filter((text) => text.startsWith("#define")))
		assert.ok(generated.includes(`${line}\n`), `${line} was rewritten:\n${generated}`);
	assert.match(generated, /WRAP\(printf\("%d\\n", written\)\);\n/);
	// Expansions are left alone; the ordinary call keeps its marker.
	assert.equal(built.stdout, `1\n2\n3\n2\n5\n${marker("1:11:2")}`);
	assert.deepEqual(built.probes.map((probe) => probe.name), ["written"]);
});

test("C++: a cout line continuing a #define is part of the macro", () => {
	const source = `#include <iostream>
#define SHOW(x) \\
	std::cout << (x);
int main() {
	SHOW(1)
	std::cout << 2;
	return 0;
}
`;
	const generated = run(source, "cpp").generated;
	assert.ok(generated.includes("\tstd::cout << (x);\n"), generated);
	assert.match(generated, /std::cout << 2, __atomis_log\(1, 1, 6, 2\);/);
});

test("C++: constexpr and consteval functions stay constant expressions", (t) => {
	const source = `#include <cstdio>
constexpr int square(int x) {
	int y = x * x;
	return y;
}
consteval int cube(int x) {
	int y = x * x * x;
	return y;
}
struct Box {
	constexpr explicit Box(int v) : value(v) { int doubled = v * 2; value = doubled / 2; }
	int value;
};
static_assert(square(3) == 9);
static_assert(Box(4).value == 4);
int main() {
	constexpr auto triple = [](int x) constexpr { int t = x * 3; return t; };
	static_assert(triple(2) == 6);
	int z = square(4) + cube(2);
	printf("%d\\n", z);
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	const byName = Object.fromEntries(
		built.results["main.cpp"].probes.map((probe) => [probe.name, probe]),
	);
	for (const name of ["y", "doubled", "t"]) {
		assert.equal(byName[name]?.supported, false, name);
		assert.equal(byName[name]?.reason, "const context", name);
	}
	assert.equal(byName.z.supported, true);
	assert.equal(built.stdout, `24\n${marker("1:20:2")}`);
	assert.deepEqual(built.probes.map((probe) => probe.name), ["triple", "z"]);
});

test("C++: markers keep their place after sync_with_stdio(false)", (t) => {
	const source = `#include <iostream>
#include <cstdio>
int main() {
	std::ios::sync_with_stdio(false);
	std::cout << "a\\n";
	printf("b\\n");
	std::cout << "c\\n";
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	assert.equal(
		built.stdout,
		`a\n${marker("1:5:2")}b\n${marker("1:6:2")}c\n${marker("1:7:2")}`,
	);
});

test("C: probe sequence numbers are shared by every file of the program", (t) => {
	const built = buildAndRun(t, {
		"main.c": `int helper(int seed);
int main(void) {
	int first = 1;
	int second = helper(first);
	return second == 3 ? 0 : 1;
}
`,
		"helper.c": `int helper(int seed) {
	int inner = seed + 2;
	return inner;
}
`,
	}, "c");
	if (!built) return;
	assert.deepEqual(
		built.probes.map((probe) => [probe.name, probe.sequence]),
		[["first", 0], ["inner", 1], ["second", 2]],
	);
});

test("C: a char array previews at most its declared length", (t) => {
	const built = buildAndRun(t, {
		"main.c": `#include <stdio.h>
typedef char name_t[4];
int main(void) {
	char raw[2] = {'a', 'b'};
	char padded[8] = "hi";
	name_t label = {'x', 'y', 'z', 'w'};
	printf("%c%c %s %c\\n", raw[0], raw[1], padded, label[3]);
	return 0;
}
`,
	}, "c");
	if (!built) return;
	const byName = Object.fromEntries(built.probes.map((probe) => [probe.name, probe]));
	// No terminator: exactly its two chars, nothing read past them.
	assert.equal(byName.raw.preview, '"ab"');
	assert.equal(byName.raw.typeName, "char[2]");
	assert.equal(byName.raw.sizeBytes, 2);
	assert.equal(byName.padded.preview, '"hi"');
	assert.equal(byName.label.preview, '"xyzw"');
	assert.equal(byName.label.typeName, "name_t");
});

test("C: probes from threads in different files get distinct sequence numbers", (t) => {
	const built = buildAndRun(t, {
		"main.c": `#include <pthread.h>
void *work(void *arg);
int main(void) {
	pthread_t threads[4];
	for (int i = 0; i < 4; i++) pthread_create(&threads[i], NULL, work, NULL);
	for (int i = 0; i < 4; i++) {
		int step = i;
		(void)step;
	}
	for (int i = 0; i < 4; i++) pthread_join(threads[i], NULL);
	return 0;
}
`,
		"work.c": `void *work(void *arg) {
	for (int i = 0; i < 500; i++) {
		int value = i;
		(void)value;
	}
	return arg;
}
`,
	}, "c");
	if (!built) return;
	const sequences = built.probes.map((probe) => probe.sequence).toSorted((a, b) => a - b);
	assert.deepEqual(sequences, sequences.map((_, index) => index));
	// `value` sends its first hundred hits, racing threads or not, then
	// its latest now and then and at exit, counting all 2,000.
	assert.ok(sequences.length < 120, `${sequences.length} records`);
	assert.equal(Math.max(...built.probes.map((probe) => probe.hits)), 2000);
});

test("C++: a char array previews at most its declared length", (t) => {
	const source = `#include <cstdio>
int main() {
	char rows[2][2] = {{'a', 'b'}, {'c', 'd'}};
	for (int i = 0; auto &row : rows) {
		printf("%c", row[i]);
	}
	char raw[2] = {'e', 'f'};
	unsigned char bytes[2] = {'g', 'h'};
	signed char padded[4] = {'i', 0, 'j', 'k'};
	printf("%c%c%c\\n", raw[0], bytes[0], padded[0]);
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	// Each row is its own two chars, never "abcd" read on into the next.
	assert.equal(
		built.stdout,
		`a${marker("1:5:3:4:2:row:ab")}c${marker("1:5:3:4:2:row:cd")}egi\n${marker("1:10:2")}`,
	);
	const byName = Object.fromEntries(built.probes.map((probe) => [probe.name, probe]));
	assert.equal(byName.raw.preview, "ef");
	assert.equal(byName.bytes.preview, "gh");
	assert.equal(byName.padded.preview, "i");
});

test("C++: a marker's flush neither recurses into a printing streambuf nor throws", (t) => {
	const source = `#include <cstdio>
#include <iostream>
#include <streambuf>
struct Noisy : std::streambuf {
	int sync() override {
		printf("s");
		return 0;
	}
};
struct Failing : std::streambuf {
	int sync() override { return -1; }
};
int main() {
	Noisy noisy;
	std::streambuf *original = std::cout.rdbuf(&noisy);
	printf("a\\n");
	std::cout.rdbuf(original);
	Failing failing;
	std::cout.rdbuf(&failing);
	std::cout.exceptions(std::ios::badbit);
	printf("b\\n");
	std::cout.exceptions(std::ios::goodbit);
	std::cout.clear();
	std::cout.rdbuf(original);
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	assert.match(built.stdout, /a\n/);
	assert.match(built.stdout, /b\n/);
});

test("volatile char arrays still compile and run, in C and C++", (t) => {
	for (const [file, language] of [["main.c", "c"], ["main.cpp", "cpp"]]) {
		const built = buildAndRun(t, {
			[file]: `int main(void) {
	volatile char text[3] = {'a', 'b', 'c'};
	return text[0] == 'a' ? 0 : 1;
}
`,
		}, language);
		if (!built) return;
		assert.ok(built.probes.some((probe) => probe.name === "text"));
	}
});

const lastOf = (probes) =>
	Object.fromEntries(probes.map((probe) => [probe.name, [probe.preview, probe.hits]]));

for (const lang of ["c", "cpp"]) {
	const label = lang === "c" ? "C" : "C++";
	const file = lang === "c" ? "main.c" : "main.cpp";
	test(`${label}: a probe-heavy loop finishes and ends on its last value`, (t) => {
		const source = `#include <stdio.h>
#include <pthread.h>
static int f(int n) {
	int y = n * 2;
	return y;
}
static void *work(void *arg) {
	for (int i = 0; i < 1000; i++) {
		int z = f(i);
		(void)z;
	}
	return arg;
}
int main(void) {
	int last = 0;
	for (int i = 0; i < 20000; i++) {
		int x = f(i);
		last = x;
	}
	printf("%d\\n", last);
	pthread_t threads[8];
	for (int i = 0; i < 8; i++) pthread_create(&threads[i], NULL, work, NULL);
	for (int i = 0; i < 8; i++) pthread_join(threads[i], NULL);
	return 0;
}
`;
		const built = buildAndRun(t, { [file]: source }, lang);
		if (!built) return;
		assert.match(built.stdout, /^39998\n/);
		// The last value with every hit counted, from a few hundred records
		// instead of 40,000; threads racing on one probe end on some
		// thread's last value.
		const last = lastOf(built.probes);
		assert.deepEqual(last.x, ["39998", 20000]);
		assert.deepEqual(last.y, ["1998", 28000]);
		assert.deepEqual(last.z, ["1998", 8000]);
		assert.ok(built.probes.length < 500, `${built.probes.length} records`);
	});

	test(`${label}: a loop past the first hits shows its last iteration`, (t) => {
		const source = `int main(void) {
	long total = 0;
	for (int i = 0; i < 500; i++) {
		total += i;
		long seen = total;
		(void)seen;
	}
	return 0;
}
`;
		const built = buildAndRun(t, { [file]: source }, lang);
		if (!built) return;
		assert.deepEqual(lastOf(built.probes).seen, ["124750", 500]);
	});

	test(`${label}: values past the first hits are sent on the way, not only at exit`, (t) => {
		const source = `#include <unistd.h>
int main(void) {
	for (int i = 0; i < 250; i++) {
		int tick = i;
		(void)tick;
	}
	usleep(400000);
	_exit(0);
}
`;
		const built = buildAndRun(t, { [file]: source }, lang);
		if (!built) return;
		// _exit skips the exit flush, and nothing is hit after the loop: the
		// last value went out by itself.
		const ticks = built.probes.filter((probe) => probe.name === "tick");
		assert.deepEqual([ticks.at(-1).preview, ticks.at(-1).hits], ["249", 250]);
		assert.ok(ticks.length < 110, `${ticks.length} records`);
	});

	test(`${label}: past the run-wide budget probes wait for the exit`, (t) => {
		const functions = Array.from({ length: 150 }, (_, n) =>
			`static int f${n}(int i) {\n\tint v${n} = i;\n\treturn v${n};\n}\n`).join("");
		const source = `${functions}int main(void) {
	int (*fs[150])(int) = {${Array.from({ length: 150 }, (_, n) => `f${n}`).join(", ")}};
	for (int i = 0; i < 100; i++)
		for (int k = 0; k < 150; k++) fs[k](i);
	return 0;
}
`;
		const built = buildAndRun(t, { [file]: source }, lang);
		if (!built) return;
		// 10,000 while the program ran, then each probe's waiting value.
		assert.ok(built.probes.length > 10_000 && built.probes.length <= 10_151, `${built.probes.length}`);
		const last = lastOf(built.probes);
		for (let n = 0; n < 150; n++) assert.deepEqual(last[`v${n}`], ["99", 100]);
	});
}

test("C++: a large value is formatted only up to its preview", (t) => {
	// Every hit is formatted now (its latest value is kept), so building
	// a whole million-item text to keep 512 bytes would cost every hit;
	// past the cut the stream refuses, and the rest of operator<< returns
	// at once. Whether it refused is what the program prints.
	const source = `#include <cstdio>
#include <ostream>
#include <vector>
static bool refused = false;
struct Big {
	std::vector<int> items = std::vector<int>(100000, 7);
};
std::ostream &operator<<(std::ostream &out, const Big &big) {
	for (int item : big.items) out << item << ',';
	refused = !out;
	return out;
}
int main() {
	Big big;
	for (int i = 0; i < 300; i++) {
		big.items[0] = i;
		Big copy = big;
		(void)copy;
	}
	std::printf("%d\\n", refused);
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	assert.equal(built.stdout.replace(/\u001E[^\u001F]*\u001F/g, ""), "1\n");
	const copies = built.probes.filter((probe) => probe.name === "copy");
	assert.equal(copies.at(-1).hits, 300);
	assert.ok(copies.at(-1).preview.startsWith("299,7,7,"), copies.at(-1).preview);
	assert.ok(copies.at(-1).preview.length <= 520);
	assert.equal(copies.at(-1).truncated, true);
});

test("C: a preview that escapes to twice its length is sent whole, as one valid line", (t) => {
	// 500 quotes escape to 1,000 characters; with a long name and `hits`
	// the record passed its 1,280-byte buffer, was cut (its newline lost)
	// and written with the bytes past the buffer's end.
	const name = `quotes_${"x".repeat(120)}`;
	const source = `#include <string.h>
int main(void) {
	char text[501];
	memset(text, '"', 500);
	text[500] = '\\0';
	char *${name} = text;
	(void)${name};
	int after = 1;
	(void)after;
	return 0;
}
`;
	const built = buildAndRun(t, { "main.c": source }, "c");
	if (!built) return;
	const quotes = built.probes.find((probe) => probe.name === name);
	assert.equal(quotes.preview, `"${'"'.repeat(500)}"`);
	assert.deepEqual(built.probes.map((probe) => probe.name), [name, "after"]);
});

// A write to fd 3 that hits the probe again before it returns: what a
// signal handler, or another thread, does while a value is being sent.
// The runtime is built to send its records with this function of the test.
// No local declarations in it: they would be probed, and write to fd 3
// themselves.
const REENTRANT = ["-D__ATOMIS_WRITE=test_write", "-include", join(import.meta.dirname, "test_write.h")];
const reentrantWrite = (trigger) => `#include <unistd.h>
static int reentered = 0;
static void probe_value(int v);
static int starts(const char *text, const char *needle) {
	return !*needle || (*text == *needle && starts(text + 1, needle + 1));
}
static int contains(const char *text, size_t length, const char *needle) {
	return length > 0 && (starts(text, needle) || contains(text + 1, length - 1, needle));
}
#ifdef __cplusplus
extern "C"
#endif
long test_write(int fd, const void *buffer, unsigned long length) {
	if (fd == 3 && !reentered && contains((const char *)buffer, length, "\\"name\\":\\"value\\"") &&
	    contains((const char *)buffer, length, "${trigger}")) {
		reentered = 1;
		probe_value(-1);
	}
	return write(fd, buffer, length);
}
static void probe_value(int v) {
	int value = v;
	(void)value;
}
`;

for (const lang of ["c", "cpp"]) {
	const label = lang === "c" ? "C" : "C++";
	const file = lang === "c" ? "main.c" : "main.cpp";
	test(`${label}: a hit that arrives while a value is being sent is the one kept`, (t) => {
		// Hit 150 is sent on the way; hit 151 arrives during that write. It
		// used to be dropped (the sender held the slot), and the last record
		// paired an older hit's value with the new count.
		const source = `${reentrantWrite('\\"hits\\":150,')}int main(void) {
	for (int i = 0; i < 150; i++) probe_value(i);
	usleep(400000);
	_exit(0);
}
`;
		const built = buildAndRun(t, { [file]: source }, lang, [], 0, REENTRANT);
		if (!built) return;
		const values = built.probes.filter((probe) => probe.name === "value");
		assert.deepEqual([values.at(-1).preview, values.at(-1).hits], ["-1", 151]);
	});

	test(`${label}: a hit that arrives while the exit flush sends is sent too`, (t) => {
		// Hit 150 waits for the exit; hit 151 arrives while it is sent.
		const source = `${reentrantWrite('\\"hits\\":150,')}int main(void) {
	for (int i = 0; i < 150; i++) probe_value(i);
	return 0;
}
`;
		const built = buildAndRun(t, { [file]: source }, lang, [], 0, REENTRANT);
		if (!built) return;
		const values = built.probes.filter((probe) => probe.name === "value");
		assert.deepEqual([values.at(-1).preview, values.at(-1).hits], ["-1", 151]);
	});
}

/** Whether this compiler can build and run a ThreadSanitizer program. */
function threadSanitizerWorks(compiler) {
	const dir = mkdtempSync(join(tmpdir(), "clive-tsan-"));
	try {
		const source = join(dir, "probe.c");
		writeFileSync(source, "int main(void) { return 0; }\n");
		const binary = join(dir, "probe");
		const compiled = spawnSync(compiler, ["-x", "c", "-fsanitize=thread", source, "-o", binary]);
		return compiled.status === 0 && spawnSync(binary).status === 0;
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
}

const THREADED_PROBES = {
	c: (rounds) => `#include <pthread.h>
static int go = 0;
static int step(int i) {
	int shared = i;
	return shared;
}
static void *work(void *arg) {
	/* 5 is __ATOMIC_SEQ_CST: a macro there would keep the probes after
	 * it out of the instrumenter's reach. */
	while (!__atomic_load_n(&go, 5)) {
	}
	long sum = 0;
	for (int i = 0; i < ${rounds}; i++) {
		int mine = step(i);
		sum += mine;
	}
	(void)sum;
	return arg;
}
int main(void) {
	pthread_t threads[8];
	for (int i = 0; i < 8; i++) pthread_create(&threads[i], NULL, work, NULL);
	__atomic_store_n(&go, 1, 5);
	for (int i = 0; i < 8; i++) pthread_join(threads[i], NULL);
	return 0;
}
`,
	cpp: (rounds) => `#include <atomic>
#include <thread>
#include <vector>
static std::atomic<bool> go{false};
static int step(int i) {
	int shared = i;
	return shared;
}
static void work() {
	while (!go.load()) {
	}
	long sum = 0;
	for (int i = 0; i < ${rounds}; i++) {
		int mine = step(i);
		sum += mine;
	}
	(void)sum;
}
int main() {
	std::vector<std::thread> threads;
	for (int i = 0; i < 8; i++) threads.emplace_back(work);
	go.store(true);
	for (auto &thread : threads) thread.join();
	return 0;
}
`,
};

/** Each probe's records leave in hit order, the last with every hit. */
function assertInHitOrder(probes, total) {
	for (const name of ["shared", "mine"]) {
		const hits = probes.filter((probe) => probe.name === name).map((probe) => probe.hits);
		for (let index = 1; index < hits.length; index++)
			assert.ok(hits[index] > hits[index - 1],
				`${name}: hit ${hits[index]} arrived after ${hits[index - 1]}`);
		assert.equal(hits.at(-1), total, `${name}: the last record is not the last hit`);
	}
}

for (const lang of ["c", "cpp"]) {
	const label = lang === "c" ? "C" : "C++";
	const file = lang === "c" ? "main.c" : "main.cpp";
	// Eight threads on two probes: a hit that found another storing the
	// value used to drop its own (the last record lost hits), two senders
	// wrote in either order (an older hit arrived last), and a value was
	// copied out while a hit wrote it (a data race).
	test(`${label}: threads probing at once send each probe in hit order, ending on the last hit`, (t) => {
		for (let run = 0; run < 2; run++) {
			const built = buildAndRun(t, { [file]: THREADED_PROBES[lang](20_000) }, lang);
			if (!built) return;
			assertInHitOrder(built.probes, 8 * 20_000);
		}
	});

	test(`${label}: threads probing at once race on nothing (ThreadSanitizer)`, (t) => {
		const compiler = lang === "cpp" ? "clang++" : "clang";
		if (spawnSync(compiler, ["--version"]).status !== 0 || !threadSanitizerWorks(compiler)) {
			t.skip(`${compiler} cannot build with -fsanitize=thread here`);
			return;
		}
		// A report makes the program exit 66, which buildAndRun refuses.
		const built = buildAndRun(t, { [file]: THREADED_PROBES[lang](2_000) }, lang, ["-fsanitize=thread", "-g"]);
		assert.doesNotMatch(built.stdout, /ThreadSanitizer/);
		assertInHitOrder(built.probes, 8 * 2_000);
	});
}

test("C: a plain print is rewritten to hold its stream until its marker is out", (t) => {
	const source = `#include <stdio.h>
int main(void) {
	int x = 1;printf("x %d (%s)\\n", x, ")");
	puts("p");
	fprintf(stderr, "e\\n");
	fprintf(stdout, "o\\n");
	for (int k = 0; k < 2; k++) {
		printf("k %d\\n", k);
	}
	int n = printf("n\\n");
	printf("a"), puts("b");
	fprintf(fopen("/dev/null", "w"), "f\\n");
	return n - 2;
}
`;
	const built = buildAndRun(t, { "main.c": source }, "c");
	if (!built) return;
	const lines = built.results["main.c"].generated.split("\n");
	assert.equal(lines[2], `\tint x = 1; ${lines[2].slice(12, lines[2].indexOf(");") + 2)}__atomis_printf_held("x %d (%s)\\n", x, ")"), __atomis_log_held(1, 1, 3, 12);`);
	assert.equal(lines[3], `\t__atomis_puts_held("p"), __atomis_log_held(1, 1, 4, 2);`);
	assert.equal(lines[4], `\t__atomis_fprintf_held(stderr, "e\\n"), __atomis_log_held(2, 1, 5, 2);`);
	assert.equal(lines[5], `\t__atomis_fprintf_held(stdout, "o\\n"), __atomis_log_held(1, 1, 6, 2);`);
	assert.equal(lines[7], `\t\t__atomis_printf_held("k %d\\n", k), __atomis_log_loop_held(1, 1, 8, 3, 7, 2, "k", k);`);
	// Not one print call on its own: the marker after it, as before.
	assert.match(lines[9], /^\tint n = printf\("n\\n"\); __atomis_probe\(/);
	assert.equal(lines[10], `\tprintf("a"), puts("b"), __atomis_log(1, 1, 11, 2);`);
	assert.equal(lines[11], `\tfprintf(fopen("/dev/null", "w"), "f\\n");`);
	// What a single thread writes is what it wrote before.
	assert.equal(
		built.stdout,
		`x 1 ())\n${marker("1:3:12")}p\n${marker("1:4:2")}o\n${marker("1:6:2")}` +
			`k 0\n${marker("1:8:3:7:2:k:0")}k 1\n${marker("1:8:3:7:2:k:1")}n\nab\n${marker("1:11:2")}`,
	);
});

test("C: a print the program defines or declares itself keeps the marker after it", () => {
	const defined = run(`#include <stdio.h>
#define puts(s) fputs(s, stdout)
static int printf(const char *format, ...) { return fputs(format, stdout); }
int main(void) {
	printf("a\\n");
	puts("b\\n");
	fprintf(stdout, "c\\n");
	return 0;
}
`, "c").generated;
	assert.match(defined, /\n\tprintf\("a\\n"\), __atomis_log\(1, 1, 5, 2\);\n/);
	assert.doesNotMatch(defined, /__atomis_puts_held/);
	assert.match(defined, /\n\t__atomis_fprintf_held\(stdout, "c\\n"\), __atomis_log_held\(1, 1, 7, 2\);\n/);
});

test("C++: plain prints are held; std::printf and a lambda's print are marked once", (t) => {
	const source = `#include <cstdio>
int main() {
	std::printf("s\\n");
	printf("p %d\\n", 1);
	auto f = []() { puts("l"); };
	f();
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	const generated = built.results["main.cpp"].generated;
	// With stubs nobody knows what `std::printf` is.
	const line = STUBS ? "" : ", __atomis_log(1, 1, 3, 2)";
	assert.ok(generated.includes(`\n\tstd::printf("s\\n")${line};\n`), generated);
	assert.match(generated, /\n\t__atomis_printf_held\("p %d\\n", 1\), __atomis_log_held\(1, 1, 4, 2\);\n/);
	assert.match(generated, /\{ __atomis_puts_held\("l"\), __atomis_log_held\(1, 1, 5, 18\); \}/);
	assert.equal(built.stdout, `s\n${STUBS ? "" : marker("1:3:2")}p 1\n${marker("1:4:2")}l\n${marker("1:5:18")}`);
});

const THREADED_PRINTS = {
	c: `#include <pthread.h>
#include <stdio.h>
static void *work(void *arg) {
	for (int k = 0; k < 200; k++) {
		printf("worker %ld step %d\\n", (long)arg, k);
	}
	return NULL;
}
int main(void) {
	pthread_t threads[8];
	for (long i = 0; i < 8; i++) pthread_create(&threads[i], NULL, work, (void *)i);
	for (int i = 0; i < 8; i++) pthread_join(threads[i], NULL);
	return 0;
}
`,
	cpp: `#include <cstdio>
#include <thread>
#include <vector>
static void work(int id) {
	for (int k = 0; k < 200; k++) {
		printf("worker %d step %d\\n", id, k);
	}
}
int main() {
	std::vector<std::thread> threads;
	for (int i = 0; i < 8; i++) threads.emplace_back(work, i);
	for (auto &thread : threads) thread.join();
	return 0;
}
`,
};

for (const lang of ["c", "cpp"]) {
	const label = lang === "c" ? "C" : "C++";
	const file = lang === "c" ? "main.c" : "main.cpp";
	// Eight threads printing at once: the line and its marker used to be two
	// writes, and another thread's line could land between them, so the
	// editor put each line on the wrong step (or the wrong statement).
	test(`${label}: threads printing at once keep each line with its own marker`, (t) => {
		const line = lang === "c" ? 5 : 6;
		const frame = new RegExp(
			`^worker \\d+ step (\\d+)\\n\\u001EATOMIS_LOG:1:${line}:3:${line - 1}:2:k:(\\d+)$`,
		);
		for (let run = 0; run < 3; run++) {
			const built = buildAndRun(t, { [file]: THREADED_PRINTS[lang] }, lang, ["-pthread"]);
			if (!built) return;
			const frames = built.stdout.split("\u001F");
			assert.equal(frames.pop(), "");
			assert.equal(frames.length, 8 * 200);
			for (const text of frames) {
				const match = frame.exec(text);
				assert.ok(match, `a line and its marker came apart: ${JSON.stringify(text.slice(0, 200))}`);
				assert.equal(match[1], match[2], `a line carries another step's marker: ${JSON.stringify(text)}`);
			}
		}
	});
}

test("C++: a held print flushes the program's std::cout buffer before it takes the stream", (t) => {
	// A custom buffer whose sync() waits for a thread that prints: flushed
	// with stdout already locked by the print, it waited for ever.
	const source = `#include <atomic>
#include <cstdio>
#include <iostream>
#include <thread>
std::atomic<bool> armed{false};
struct Buf : std::streambuf {
	int sync() override {
		if (armed.exchange(false)) {
			std::thread worker([] { printf("w\\n"); });
			worker.join();
		}
		return 0;
	}
};
int main() {
	Buf buf;
	std::streambuf *previous = std::cout.rdbuf(&buf);
	armed = true;
	printf("x\\n");
	std::cout.rdbuf(previous);
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp", [], 10_000);
	if (!built) return;
	assert.match(built.results["main.cpp"].generated, /__atomis_printf_held\("x\\n"\)/);
	assert.ok(built.stdout.includes("w\n"), JSON.stringify(built.stdout));
	assert.ok(built.stdout.includes(`x\n${marker("1:19:2")}`), JSON.stringify(built.stdout));
});

test("C++: a loop value's own operator<< runs with the stream let go", (t) => {
	// The preview of a class value runs the program's operator<<; this one
	// waits for a thread that prints. Previewed with stdout held, it hung.
	const source = `#include <cstdio>
#include <ostream>
#include <thread>
struct Item { int n; };
std::ostream &operator<<(std::ostream &out, const Item &item) {
	std::thread helper([] { printf("helper\\n"); });
	helper.join();
	return out << item.n;
}
int main() {
	Item items[] = {{1}, {2}};
	for (Item k : items) {
		printf("step\\n");
	}
	int numbers[] = {7};
	for (int n : numbers) {
		printf("number\\n");
	}
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp", [], 10_000);
	if (!built) return;
	assert.match(built.results["main.cpp"].generated, /__atomis_log_loop_held\(1, 1, 13, 3, 12, 2, "k", k\)/);
	assert.equal(built.stdout.split("step\n").length - 1, 2, JSON.stringify(built.stdout));
	assert.ok(built.stdout.includes(marker("1:13:3:12:2:k:2")), JSON.stringify(built.stdout));
	// A number's preview runs no code of the program's: it stays held.
	assert.ok(built.stdout.endsWith(`number\n${marker("1:17:3:16:2:n:7")}`), JSON.stringify(built.stdout));
});

/** Builds and runs a program that is made on the code of the runtime
 * itself, and gives back what it sent. */
function runInsideRuntime(body) {
	const dir = mkdtempSync(join(tmpdir(), "clive-inside-"));
	try {
		const source = join(dir, "inside.c");
		writeFileSync(source, `#include "${runtimePath("atomis_runtime.c")}"\n${body}`);
		const binary = join(dir, "inside");
		const compiled = spawnSync("clang", ["-std=gnu17", source, "-o", binary], { encoding: "utf8" });
		assert.equal(compiled.status, 0, compiled.stderr);
		const ran = spawnSync(binary, [], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe", "pipe"], timeout: 20_000 });
		assert.equal(ran.status, 0, ran.signal ?? ran.stderr);
		return String(ran.output[3]).trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
}

test("C: a store a fork interrupted is not sent from the child as a whole hit", () => {
	// The fork handler's view of a slot another thread was storing when the
	// program forked: version odd, fields half replaced. Its waiting hit
	// must not leave with those fields; a whole waiting one still does.
	const sent = runInsideRuntime(`static struct value text(const char *id, const char *shown) {
	return (struct value){.id = id, .name = "v", .type = "int", .type_length = -1, .text = shown, .length = length_of(shown)};
}
int main(void) {
	struct value first = text("torn", "first"), kept = text("whole", "kept");
	struct slot *torn = slot_of(first.id), *whole = slot_of(kept.id);
	store(torn, 1, &first);
	torn->version++;
	torn->hit = 2;
	torn->preview[0] = 0x6e726f74;
	store(whole, 1, &kept);
	after_fork();
	return 0;
}
`);
	assert.deepEqual(sent.map((probe) => [probe.probeId, probe.preview, probe.hits]), [["whole", "kept", 1]]);
});

test("C: a text that cannot go away is read without the kernel, and says the same", () => {
	// A safe read of the kernel is 0.5 us, and a loop does millions.
	const sent = runInsideRuntime(`#include <stdlib.h>
#include <string.h>
static double read_for(const char *text, const char *expected) {
	char out[__ATOMIS_PREVIEW_ROOM];
	int cut = 0;
	struct timespec from, to;
	double best = 1e9;
	for (int round = 0; round < 5; round++) {
		clock_gettime(CLOCK_MONOTONIC, &from);
		for (int i = 0; i < 20000; i++)
			if (__atomis_text_string(out, text, &cut) != (int)length_of(expected)) abort();
		clock_gettime(CLOCK_MONOTONIC, &to);
		const double took = (to.tv_sec - from.tv_sec) * 1e3 + (to.tv_nsec - from.tv_nsec) / 1e6;
		if (took < best) best = took;
	}
	for (size_t at = 0; at <= length_of(expected); at++) if (out[at] != expected[at]) abort();
	if (cut) abort();
	return best;
}
static char kept[] = "a text";
static void *in_a_thread(void *result) {
	char own[] = "a text";
	*(double *)result = read_for(own, "a text");
	return NULL;
}
int main(void) {
	char own[] = "a text", *heap = strdup("a text");
	const char *literal = "a text";
	double thread;
	pthread_t other;
	pthread_create(&other, NULL, in_a_thread, &thread);
	pthread_join(other, NULL);
	if (end_of_what_stays((uintptr_t)heap) || end_of_what_stays((uintptr_t)kept) || end_of_what_stays(1)) abort();
	dprintf(3, "{\\"heap\\":%f,\\"literal\\":%f,\\"stack\\":%f,\\"thread\\":%f}\\n",
	        read_for(heap, "a text"), read_for(literal, "a text"), read_for(own, "a text"), thread);
	return 0;
}
`);
	const { heap, literal, stack, thread } = sent[0];
	assert.ok(literal * 2 < heap, `${literal} ms, and ${heap} ms with the kernel`);
	if (process.platform === "darwin") {
		assert.ok(stack * 2 < heap, `${stack} ms, and ${heap} ms with the kernel`);
		assert.ok(thread * 2 < heap, `${thread} ms, and ${heap} ms with the kernel`);
	}
});

test("C++: a value takes no memory with the program's own operator new", (t) => {
	// A program that counts its allocations must count its own, and one that
	// has none left must go on.
	const source = `#include <cstdio>
#include <cstdlib>
#include <new>
#include <ostream>
#include <string>
static int allocations = 0;
void *operator new(std::size_t size) {
	allocations++;
	return std::malloc(size ? size : 1);
}
void operator delete(void *memory) noexcept { std::free(memory); }
void operator delete(void *memory, std::size_t) noexcept { std::free(memory); }
struct Point { int x, y; };
std::ostream &operator<<(std::ostream &out, const Point &point) { return out << point.x << ',' << point.y; }
int main() {
	allocations = 0;
	for (int i = 0; i < 200; i++) {
		int number = i;
		double real = i / 2.0;
		Point point = {i, number + (int)real};
		std::string word = "short";
		(void)point;
		std::printf("%d\\n", number);
	}
	return allocations == 0 ? 0 : 1;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	assert.deepEqual(lastOf(built.probes).point, ["199,298", 200]);
});

test("C and C++: probes and markers after a builtin macro in a function survive", () => {
	// `__ATOMIC_ACQUIRE` is spelled in <built-in>; the dump names the
	// input again only on its expansion location, which once went unread.
	const body = `	int x = 1;
	int a = __atomic_load_n(&x, __ATOMIC_ACQUIRE);
	int y = 2;
	printf("%d\\n", y);
	return a + y;
}
`;
	for (const [lang, head] of [
		["c", "#include <stdio.h>\nint main(void) {\n"],
		["cpp", "#include <cstdio>\nint main() {\n"],
	]) {
		const result = run(head + body, lang);
		const probes = result.probes.filter((probe) => probe.supported).map((probe) => `${probe.name}@${probe.originalRange.startLine}`);
		assert.deepEqual(probes, ["x@3", "a@4", "y@5"], lang);
		const lines = result.generated.split("\n");
		assert.match(lines[4], /^\tint y = 2; __atomis_probe\("[0-9a-f]+", 5, 6, "y", y\);$/, lang);
		assert.match(lines[5], /, __atomis_log(?:_held)?\(1, 1, 6, 2\);$/, lang);
	}
});

// A page of text with a page after it that nobody may read: a pointer to
// the end of the text is a good value, and reading through it is a crash.
const GUARDED = `#include <sys/mman.h>
#include <unistd.h>
static char *guarded(void) {
	size_t page = (size_t)sysconf(_SC_PAGESIZE);
	char *text = (char *)mmap(0, page * 2, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
	for (size_t at = 0; at < page; at++) text[at] = 'a';
	mprotect(text + page, page, PROT_NONE);
	return text;
}
`;

test("C: a char pointer is shown without the program's own memory being touched", (t) => {
	// The runtime goes first, so the headers have looked at these names by then.
	const source = `#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#include <errno.h>
#include <stdlib.h>
${GUARDED}
int main(void) {
	long page = sysconf(_SC_PAGESIZE);
	char *text = guarded();
	char *end = text + page;
	char *open = end - 3;
	char *wild = (char *)16;
	const char *none = NULL;
	const char *plain = "hi";
	const char *accents = "a\\u00f1o\\t1";
	const char *bytes = "\\xff\\x01\\xfe";
	errno = 7;
	const char *after = "errno";
	return errno == 7 && end && open && wild && !none && plain && accents && bytes && after ? 0 : 1;
}
`;
	const built = buildAndRun(t, { "main.c": source }, "c");
	if (!built) return;
	const shown = Object.fromEntries(built.probes.map((probe) => [probe.name, probe.preview]));
	assert.equal(shown.text, `"${"a".repeat(500)}"`);
	for (const name of ["end", "open", "wild", "bytes"])
		assert.match(shown[name], /^0x[0-9a-f]+$/, name);
	assert.equal(shown.none, "NULL");
	assert.equal(shown.plain, '"hi"');
	assert.equal(shown.accents, '"año\t1"');
});

test("C++: a char pointer is shown without the program's own memory being touched", (t) => {
	const source = `#include <cstdio>
#include <memory>
${GUARDED}
struct Keep { void operator()(char *) const {} };
auto keep(char *text) { return std::unique_ptr<char, Keep>(text); }
int main() {
	long page = sysconf(_SC_PAGESIZE);
	char *text = guarded();
	char *end = text + page;
	const unsigned char *raw = reinterpret_cast<unsigned char *>(end);
	const char *none = nullptr;
	const char *plain = "hi";
	auto owned = keep(end);
	for (const char *at = end - 1; at <= end; at++) {
		printf("x");
	}
	return end && raw && !none && plain && owned ? 0 : 1;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	const shown = Object.fromEntries(built.probes.map((probe) => [probe.name, probe.preview]));
	assert.match(shown.text, /^a{500,512}…?$/);
	for (const name of ["end", "raw", "owned"]) assert.match(shown[name], /^0x[0-9a-f]+$/, name);
	assert.equal(shown.none, "nullptr");
	assert.equal(shown.plain, "hi");
	assert.match(built.stdout, /:at:0x[0-9a-f]+\u001F$/);
});

test("C++: looking at a pointer to a stream buffer does not read it", (t) => {
	const source = `#include <cstdio>
#include <iostream>
#include <memory>
#include <sstream>
struct Node { int value; Node *next; };
std::ostream &operator<<(std::ostream &out, const Node *node) { return out << node->next->value; }
int main() {
	std::istringstream in("one two");
	std::streambuf *buffer = in.rdbuf();
	auto owned = std::make_unique<std::stringbuf>("three");
	std::string word;
	in >> word;
	Node last = {1, nullptr};
	Node *tail = &last;
	Node *past = nullptr;
	printf("%s %d %d %d\\n", word.c_str(), buffer->sgetc(), owned->sgetc(), tail->value + (past != nullptr));
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	assert.match(built.stdout, /^one 32 116 1\n/);
	const shown = Object.fromEntries(built.probes.map((probe) => [probe.name, probe.preview]));
	for (const name of ["buffer", "owned", "tail"]) assert.match(shown[name], /^0x[0-9a-f]+$/, name);
});

test("C: a loop's marker takes the variable its condition is about, or none", (t) => {
	const source = `#include <stdio.h>
static int next(int *n) { return ++*n < 3; }
struct Pair { int left; };
int main(void) {
	int k = 0, n = 0;
	struct Pair pair = {1};
	do {
		for (int j = 0; j < 1; j++) k++;
		printf("a\\n");
	} while (k < 2);
	do {
		printf("b\\n");
	} while (next(&n));
	while (next(&n) || n < 5) {
		printf("c\\n");
	}
	while (!(k > 2)) {
		printf("d\\n");
		k++;
	}
	while (pair.left > 0) {
		printf("e\\n");
		pair.left--;
	}
	for (n = 8; n < 9; n++) {
		printf("f\\n");
	}
	for (; n < 10; n++) {
		{
			const char *n = "inner";
			printf("g %s\\n", n);
		}
		printf("h\\n");
	}
	for (int i = 0; i < 1; i++) {
		int i = 5;
		printf("i %d\\n", i);
	}
	return 0;
}
`;
	const built = buildAndRun(t, { "main.c": source }, "c", ["-Wno-shadow"]);
	if (!built) return;
	const seen = built.stdout.split("\u001F").filter(Boolean).map((text) => {
		const [line, body] = text.split("\n\u001EATOMIS_LOG:");
		const fields = body.split(":");
		return `${line[0]} ${fields.length > 3 ? fields.slice(5).join("=") : "-"}`;
	});
	assert.deepEqual(seen, [
		"a k=1", "a k=2", "b -", "b -", "b -", "c -", "d k=2", "e pair=?", "f n=8", "g -", "h n=9", "i -",
	]);
});

test("C++: a loop's marker never names a function or something of a namespace", (t) => {
	const source = `#include <cstdio>
#include <sstream>
int step(int n) { return n; }
double step(double n) { return n; }
namespace shared { int left = 2; }
struct Queue {
	int left = 2;
	void drain() {
		while (left > 0) {
			printf("q\\n");
			left--;
		}
	}
};
int main() {
	int n = 2;
	while (step(n) > 0) {
		printf("a\\n");
		n--;
	}
	while (shared::left > 0) {
		printf("b\\n");
		shared::left--;
	}
	while (int more = step(shared::left + 1)) {
		printf("c\\n");
		shared::left -= more;
	}
	Queue queue;
	queue.drain();
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	assert.equal((built.stdout.match(/\u001E/g) ?? []).length, 7);
	assert.match(built.stdout, /c\n\u001EATOMIS_LOG:1:26:3:25:2:more:1\u001F/);
	assert.equal((built.stdout.match(/:(step|left|shared|n):/g) ?? []).length, 0);
});

test("C++: a stream statement gets its marker before its own semicolon", (t) => {
	const source = `#include <iostream>
#include <vector>
int main(int argc, char **) {
	for (int i = 0; i < 3; i++) {
		std::cout << "a;" << ';' << i << [] { int n = 1; return n; }(); if (i == 0) continue;
		std::cerr << "b\\n"; break;
	}
	std::cout << 1; std::cout << 2; // both; here
	std::vector<int> v = {7};
	for (int round = 0; round < 1; round++) {
		auto show = [](int x) {
			std::cout << x;
		};
		show(v[0]);
		struct Local {
			void show() {
				std::cout << 8;
			}
		} local;
		local.show();
		if (round == 0) {
			std::cout << 9;
		}
	}
	if (argc > 0) {
		std::cerr << "usage\\n"; return 0;
	}
	return 1;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp", ["-Wno-comma"]);
	if (!built) return;
	assert.equal(
		built.stdout,
		`a;;01${marker("1:5:3:4:2:i:0")}a;;11${marker("1:5:3:4:2:i:1")}` +
			`1${marker("1:8:2")}2${marker("1:8:18")}7${marker("1:12:4")}8${marker("1:17:5")}` +
			`9${marker("1:22:4:10:2:round:0")}`,
	);
	assert.match(built.results["main.cpp"].generated, /"usage\\n", __atomis_log\(2, 1, 26, 3\); return 0;/);
});

test("C++: a lambda is still a constant expression with a value inside", (t) => {
	const source = `#include <array>
#include <cstdio>
constexpr auto table = [] {
	std::array<int, 4> out{};
	for (int i = 0; i < 4; i++) {
		int square = i * i;
		out[i] = square;
	}
	return out;
}();
constexpr auto twice = [](int n) { int doubled = n * 2; return doubled; };
static_assert(twice(3) == 6);
template <int N> struct Sized { char room[N]; };
int main() {
	Sized<[] { int side = 3; return side; }()> sized{};
	int four = twice(2);
	printf("%d %d %zu\\n", table[3], four, sizeof sized.room);
	return 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	assert.match(built.stdout, /^9 4 3\n/);
	// Run as a function, it still has its value.
	const doubled = built.probes.filter((probe) => probe.name === "doubled");
	assert.deepEqual(doubled.map((probe) => probe.preview), ["4"]);
});

test("C: a program may have the names that the runtime needs", (t) => {
	// They are of the library only when their header is included. And a
	// function that the linker finds first in the program is not one to
	// send values with.
	const source = `extern int printf(const char *, ...);
struct timespec { int hours; };
typedef int size_t_of_mine;
enum { EINTR = 5, SIGNED, stdout_of_mine };
int read(void) { int size = 1; return size; }
void write(int n) { int doubled = n * 2; printf("write %d\\n", doubled); }
int strlen(const char *text) { int length = 0; while (text[length]) length++; return length; }
void *memcpy(void *to, const void *from, unsigned long size) { (void)from; (void)size; printf("memcpy\\n"); return to; }
int send = 3, time = 4, store = 5, flush = 6, slots = 7;
int main(void) {
	int errno = strlen("four");
	struct timespec spec = {2};
	char *text = "abc";
	double half = 0.5;
	for (int i = 0; i < 300; i++) { int each = i; (void)each; }
	write(errno + read() + send + time + store + flush + slots + EINTR + spec.hours);
	return text && half ? 0 : 1;
}
`;
	const built = buildAndRun(t, { "main.c": source }, "c", ["-Wno-builtin-requires-header", "-Wno-incompatible-library-redeclaration", "-fno-builtin"]);
	if (!built) return;
	assert.equal(built.stdout.replace(/\u001E[^\u001F]*\u001F/g, ""), "write 74\n");
	const last = lastOf(built.probes);
	assert.deepEqual([last.errno, last.text, last.half, last.each], [["4", 1], ['"abc"', 1], ["0.5", 1], ["299", 300]]);
});

test("C++: a program may have the names of headers that it does not include", (t) => {
	const source = `#include <iosfwd>
extern "C" int printf(const char *, ...);
using namespace std;
int count = 1, sort = 2, move_ = 3, thread = 4, atomic = 5, chrono = 6, cout = 7, string_ = 8, read = 9;
struct sstream { int size; };
int main() {
	int total = count + sort + move_ + thread + atomic + chrono + cout + string_ + read;
	const char *text = "abc";
	unsigned char byte = 200;
	__int128 wide = -170141183460469231LL;
	wide *= 1000;
	__int128 wider = wide;
	enum Colour { red = 3 } colour = red;
	int list[] = {1, -2};
	bool on = true;
	printf("%d\\n", total);
	return text && byte && wider && colour && list[0] && on ? 0 : 1;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	assert.match(built.stdout, /^45\n/);
	const shown = Object.fromEntries(built.probes.map((probe) => [probe.name, [probe.preview, probe.typeName]]));
	assert.deepEqual(shown, {
		total: ["45", "int"], text: ["abc", "const char *"], byte: ["200", "unsigned char"],
		wide: ["-170141183460469231", "__int128"], wider: ["-170141183460469231000", "__int128"],
		colour: ["3", "Colour"], list: ["{1, -2}", "int[2]"], on: ["1", "bool"],
	});
});

for (const lang of ["c", "cpp"]) {
	const label = lang === "c" ? "C" : "C++";
	const file = lang === "c" ? "main.c" : "main.cpp";
	test(`${label}: the thread that sends values does not disturb the program`, (t) => {
		// It is started by a loop, and then the program forks, waits for a
		// signal, has a handler with values, and leaves main without ending.
		const source = `#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <unistd.h>
static volatile sig_atomic_t alarms = 0;
static pthread_t main_thread;
static int elsewhere = 0;
static void on_alarm(int number) {
	int seen = alarms + 1;
	alarms = seen;
	if (!pthread_equal(pthread_self(), main_thread)) elsewhere = number;
}
static double work(int from) {
	double sum = 0;
	for (int i = from; i < from + 3000; i++) {
		double part = i / 7.0;
		void *memory = malloc((size_t)i % 512 + 1);
		free(memory);
		sum += part;
	}
	return sum;
}
int main(void) {
	main_thread = pthread_self();
	signal(SIGALRM, on_alarm);
	struct itimerval every = {{0, 500}, {0, 500}};
	setitimer(ITIMER_REAL, &every, NULL);
	double sum = work(0);
	for (int round = 0; round < 40; round++) {
		pid_t child = fork();
		if (child == 0) {
			alarm(5);
			_exit(work(round) > 0 ? 0 : 1);
		}
		int status = 0;
		while (waitpid(child, &status, 0) < 0) {
		}
		if (status != 0) return 3;
		sum += work(round);
	}
	while (alarms < 300) pause();
	struct itimerval never = {{0, 0}, {0, 0}};
	setitimer(ITIMER_REAL, &never, NULL);
	if (elsewhere || sum < 1) return 4;
	pthread_exit(NULL);
}
`;
		const built = buildAndRun(t, { [file]: source }, lang, [], 15_000);
		if (!built) return;
		assert.ok(built.probes.some((probe) => probe.name === "seen" && probe.hits >= 300));
	});
}

test("C++: templates and lambdas have one probe for each place", (t) => {
	// clang writes a template again for each type it is used with, and a
	// lambda again as its class: a value was taken once for each copy.
	const source = `#include <cstdio>
template <class T> T twice(T v) {
	T r = v * 2;
	std::printf("twice\\n");
	return r;
}
template <> long twice<long>(long v) {
	long special = v * 3;
	return special;
}
template <class T> struct Box {
	T value;
	T half() {
		T h = value / 2;
		return h;
	}
};
template <class T> constexpr T square(T v) {
	T s = v * v;
	return s;
}
int main() {
	twice(1);
	twice(2);
	twice(1.5);
	twice(7L);
	Box<int>{8}.half();
	Box<double>{9}.half();
	auto add = [](auto x) {
		auto d = x + 1;
		return d;
	};
	add(1);
	add(2.5);
	auto plain = [n = 4](int x) {
		int e = x + n;
		return e;
	};
	plain(1);
	int from = [](int x) { int inner = x; return inner; }(5);
	return square(from) == 25 ? 0 : 1;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp");
	if (!built) return;
	const names = built.results["main.cpp"].probes.map((probe) => probe.name).sort();
	assert.deepEqual(names, ["add", "d", "e", "from", "h", "inner", "plain", "r", "s", "special"]);
	const last = lastOf(built.probes);
	assert.deepEqual(
		[last.r, last.special, last.h, last.d, last.e, last.inner],
		[["3", 3], ["21", 1], ["4.5", 2], ["3.5", 2], ["5", 1], ["5", 1]],
	);
});

const REAL_HEADERS = { skip: STUBS && "only with the real headers" };

test("C: values and loops of the types of the library", REAL_HEADERS, (t) => {
	const source = `#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>
struct Pair { size_t a, b; };
int main(void) {
	size_t n = 3;
	uint32_t wide = 4000000000u;
	bool on = true;
	uint8_t bytes[4] = {1, 2, 250};
	struct Pair pairs[2] = {{1, 2}};
	FILE *out = stdout;
	struct timespec spec = {1, 2};
	register uint8_t quick[2] = {1, 2};
	for (size_t i = 0; i < n; i++) {
		printf("%zu\\n", i);
	}
	for (uint32_t j = 7; j < 9; j++) printf("%u\\n", j);
	if (on) puts("on");
	else puts("off");
	int value = ({ int inner = 2; printf("in\\n"); inner * 2; });
	(void)({ int last = 3; printf("%d\\n", last); });
	int written = ({ printf("four"); });
	switch (written) {
	case 4: puts("case");
		break;
	default: puts("other");
	}
	(void)sizeof quick;
	return out && spec.tv_nsec && pairs[0].a && wide && value ? 0 : 1;
}
`;
	const built = buildAndRun(t, { "main.c": source }, "c", ["-Wno-gnu-statement-expression"]);
	if (!built) return;
	const last = lastOf(built.probes);
	const shown = Object.fromEntries(Object.entries(last).map(([name, [preview]]) => [name, preview]));
	assert.deepEqual(shown, {
		n: "3", wide: "4000000000", on: "1", bytes: "{1, 2, 250, 0}", pairs: "<no preview>", out: "<no preview>",
		spec: "<no preview>", inner: "2", value: "4", last: "3", written: "4",
	});
	assert.equal(
		built.stdout,
		`0\n${marker("1:16:3:15:2:i:0")}1\n${marker("1:16:3:15:2:i:1")}2\n${marker("1:16:3:15:2:i:2")}` +
			`7\n${marker("1:18:35:18:2:j:7")}8\n${marker("1:18:35:18:2:j:8")}on\n${marker("1:19:10")}` +
			`in\n${marker("1:21:32")}3\n${marker("1:22:2")}fourcase\n${marker("1:25:10")}`,
	);
});

test("C++: values and loops of the types of the library", REAL_HEADERS, (t) => {
	const source = `#include <algorithm>
#include <array>
#include <atomic>
#include <deque>
#include <iostream>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <vector>
struct Point { int x, y; };
template <class T> std::ostream &operator<<(std::ostream &out, const std::vector<T> &all) {
	for (const auto &one : all) out << one << ' ';
	return out;
}
int main() {
	size_t n = 3;
	std::vector<int> v = {1, 2};
	std::vector<Point> points(4);
	std::vector<std::string> words = {"a", "b c"};
	std::vector<bool> bits = {true, false};
	std::vector<std::vector<int>> rows = {{1}, {2, 3}};
	std::vector<int> many(1000, 12345);
	std::map<std::string, int> ages = {{"ann", 30}, {"bob", 41}};
	std::set<char> letters = {'a'};
	std::array<double, 2> pair = {0.5, 2};
	std::deque<int> none;
	std::optional<int> some = 5;
	std::optional<int> empty;
	std::pair<int, std::string> both = {1, "x"};
	std::atomic<int> count = 9;
	std::mutex mutex;
	std::lock_guard<std::mutex> lock(mutex);
	auto &alias = v;
	std::string text = "whole";
	std::string_view view = text;
	for (size_t i = 0; i < n; i++) std::cout << i << std::string("!") << '\\n';
	for (int x : v) {
		int twice = x * 2;
		std::cout << twice << '\\n';
	}
	for (int round = 0; round < 1; round++) {
		std::for_each(v.begin(), v.end(), [](int x) { std::cout << x; });
	}
	if (n > 5) int unused = 5;
	std::cout << v << '\\n';
	std::cout.flush();
	return empty || none.size() ? 1 : 0;
}
`;
	const built = buildAndRun(t, { "main.cpp": source }, "cpp", ["-Wno-unused-variable", "-Wno-unused-but-set-variable"]);
	if (!built) return;
	const last = lastOf(built.probes);
	const shown = Object.fromEntries(Object.entries(last).map(([name, [preview]]) => [name, preview]));
	assert.match(shown.many, /^\{(?:12345, ){60,}(?:12345)?…\}$/);
	assert.ok(shown.many.length <= 512);
	assert.equal(built.probes.find((probe) => probe.name === "many").truncated, true);
	delete shown.many;
	assert.deepEqual(shown, {
		n: "3", v: "{1, 2}", points: "<4 items>", words: '{"a", "b c"}', bits: "{1, 0}", rows: "{{1}, {2, 3}}",
		ages: '{{"ann", 30}, {"bob", 41}}', letters: "{97}", pair: "{0.5, 2}", none: "{}", some: "5",
		empty: "nullopt", both: '{1, "x"}', count: "9", alias: "<2 items>", text: "whole", view: "whole", twice: "4",
	});
	assert.equal(
		built.stdout,
		`0!\n${marker("1:40:33:40:2:i:0")}1!\n${marker("1:40:33:40:2:i:1")}2!\n${marker("1:40:33:40:2:i:2")}` +
			`2\n${marker("1:43:3:41:2:x:1")}4\n${marker("1:43:3:41:2:x:2")}1${marker("1:46:49")}2${marker("1:46:49")}` +
			`${marker("1:46:3:45:2:round:0")}1 2 \n${marker("1:49:2")}`,
	);
});

test("C: a precompiled header that clang refuses is made again, and the program is read without it", REAL_HEADERS, () => {
	const dir = mkdtempSync(join(tmpdir(), "clive-stale-"));
	try {
		const header = join(dir, "h.h");
		const pch = join(dir, "h.pch");
		writeFileSync(header, "#include <stddef.h>\n");
		assert.equal(spawnSync("clang", [STANDARD.c, ...THREAD_ARGS, "-x", "c-header", header, "-o", pch]).status, 0);
		writeFileSync(`${pch}.toolchain`, "stamp");
		writeFileSync(header, "#include <stddef.h>\n#include <stdint.h>\n");
		const inputPath = join(dir, "main.c");
		const source = "#include <stddef.h>\nint main(void) {\n\tint n = 1;\n\treturn n;\n}\n";
		writeFileSync(inputPath, source);
		const result = instrument(source, { inputPath, pch, uri: "file:///main.c", lang: "c", autoInspect: true, manualIds: [], fileId: 1 });
		assert.deepEqual(result.probes.map((probe) => probe.name), ["n"]);
		assert.equal(existsSync(`${pch}.toolchain`), false);
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});
