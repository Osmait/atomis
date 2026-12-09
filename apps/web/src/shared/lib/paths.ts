/**
 * Project path rules shared by file creation, folder creation and rename —
 * mirroring the server's `valid_project_path` (apps/server-rs/src/protocol.rs)
 * so invalid names fail inline in the tree instead of over the wire:
 * relative, at most 240 BYTES (the server measures bytes, not characters),
 * free of backslashes and control characters, no empty/`.`/`..` segments.
 *
 * `#` and `?` are refused here additionally: the server stores them fine,
 * but the file's Monaco model URI goes through `new URL`, which reads them
 * as fragment/query and silently truncates the path.
 */
const MAX_PATH_BYTES = 240;

export function isValidProjectPath(path: string): boolean {
	if (!path || path.startsWith("/") || path.includes("\\")) return false;
	if (path.includes("#") || path.includes("?")) return false;
	for (const character of path)
		if ((character.codePointAt(0) ?? 0) < 0x20) return false;
	if (new TextEncoder().encode(path).length > MAX_PATH_BYTES) return false;
	return !path
		.split("/")
		.some((part) => !part || part === "." || part === "..");
}

/** Folder names may be typed with a trailing slash; strip it before use. */
export function normalizeFolderName(raw: string): string {
	return raw.replace(/\/+$/, "");
}

/**
 * A path as a case-insensitive file system compares it (macOS, Windows):
 * `Main.py` and `main.py` are one file there, and so are the composed and
 * decomposed spellings of an accented name.
 */
function folded(path: string): string {
	return path.normalize("NFC").toLowerCase();
}

/**
 * Why no new or renamed file can take `path`, as a status line, or
 * undefined if one can — mirroring the server's `path_conflict`
 * (apps/server-rs/src/domain/session.rs). A file there already, in any
 * case; a folder of existing files; or an existing file where `path`
 * needs a folder (`main.py/x.py`). `renaming` is the file being renamed,
 * which may change the case of its own name.
 */
export function pathConflict(
	existing: readonly string[],
	path: string,
	renaming?: string,
): string | undefined {
	const target = folded(path);
	for (const other of existing) {
		const candidate = folded(other);
		if (candidate === target && other !== renaming)
			return `File ${other} already exists`;
		if (candidate.startsWith(`${target}/`)) return `${path} is a folder`;
		if (target.startsWith(`${candidate}/`))
			return `${other} is a file, not a folder`;
	}
	return undefined;
}
