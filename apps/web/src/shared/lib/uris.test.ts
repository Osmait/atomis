import { describe, expect, it } from "vitest";
// Monaco's own Uri, so the canonical form under test is the real one.
import { URI as Uri } from "monaco-editor/base/common/uri.js";
import { findProjectFile, projectFileUri } from "./uris.js";

const base = "file:///tmp/atomis/abc/src/";
const canonical = (uri: string): string => Uri.parse(uri).toString();

describe("projectFileUri", () => {
	it("encodes a name the way the server does", () => {
		// The server's path_to_file_url keeps sub-delims and encodes the rest.
		expect(projectFileUri(base, "copy (1).py")).toBe(`${base}copy%20(1).py`);
		expect(projectFileUri(base, "a+b.go")).toBe(`${base}a+b.go`);
		expect(projectFileUri(base, "dir/ñ.rs")).toBe(`${base}dir/%C3%B1.rs`);
		expect(projectFileUri(base, "x[1].c")).toBe(`${base}x%5B1%5D.c`);
	});

	it("keeps a literal percent apart from what it would decode to", () => {
		const literal = projectFileUri(base, "a%41.py");
		expect(literal).toBe(`${base}a%2541.py`);
		expect(canonical(literal)).not.toBe(canonical(projectFileUri(base, "aA.py")));
	});
});

describe("findProjectFile", () => {
	const files = [
		{ path: "copy (1).py", uri: `${base}copy%20(1).py` },
		{ path: "main.py", uri: `${base}main.py` },
	];

	it("finds a file named in Monaco's encoding", () => {
		expect(findProjectFile(files, `${base}copy%20%281%29.py`, canonical)?.path).toBe(
			"copy (1).py",
		);
	});

	it("finds nothing for a URI outside the project", () => {
		expect(findProjectFile(files, "file:///elsewhere/main.py", canonical)).toBeUndefined();
	});
});
