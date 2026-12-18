/**
 * Project file URIs. The server, the browser's `URL` and Monaco each encode
 * a file name their own way (`copy (1).py` is `copy%20(1).py` to the first
 * two and `copy%20%281%29.py` to Monaco), so URIs are built one way here —
 * the server's — and only ever compared in one canonical form.
 */

/** Bytes the server leaves as they are (util.rs `path_to_file_url`). */
const KEPT = /[A-Za-z0-9/\-._~!$&'()*+,;=:@]/;

/**
 * A project file's URI under the session's source root (`base`, ending in
 * `/`), encoded byte for byte as the server encodes it. `new URL(path, base)`
 * left `%`, `[` and `]` as typed: a file named `a%41.py` then shared one
 * Monaco model with a real `aA.py`.
 */
export function projectFileUri(base: string, path: string): string {
	let encoded = "";
	for (const byte of new TextEncoder().encode(path)) {
		const character = String.fromCodePoint(byte);
		encoded +=
			byte < 0x80 && KEPT.test(character)
				? character
				: `%${byte.toString(16).toUpperCase().padStart(2, "0")}`;
	}
	return base + encoded;
}

/**
 * The project file a URI names, in whichever encoding it arrives: the
 * server's, Monaco's, or a language server's own. `canonical` is Monaco's
 * `Uri.parse(uri).toString()`, passed in so this stays free of Monaco.
 */
export function findProjectFile<File extends { uri: string }>(
	files: readonly File[],
	uri: string,
	canonical: (uri: string) => string,
): File | undefined {
	const wanted = canonical(uri);
	return files.find((file) => canonical(file.uri) === wanted);
}
