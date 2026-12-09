/**
 * Building Markdown (for Monaco hovers) out of text the app does not
 * control — compiler messages, program output, test names. Interpolated
 * as-is, that text is read as Markdown: `<int>` vanishes as an HTML tag, a
 * backtick ends the code span early, `![](https://…)` fetches a remote
 * image. These helpers make it render literally.
 */

/** Every ASCII punctuation mark Markdown can give a meaning to. */
const MARKDOWN_SPECIAL = /[\\`*_{}[\]()#+\-.!<>|~=&:]/g;

/** Plain text, shown exactly as written in running Markdown. */
export function escapeMarkdown(text: string): string {
	return text.replaceAll(MARKDOWN_SPECIAL, "\\$&");
}

/** The longest run of backticks in the text, so a fence can outlast it. */
function longestBacktickRun(text: string): number {
	let longest = 0;
	for (const run of text.match(/`+/g) ?? [])
		longest = Math.max(longest, run.length);
	return longest;
}

/**
 * An inline code span holding the text literally. The delimiter is one
 * backtick longer than any run inside, and padded with a space when the
 * text starts or ends with one — the rule CommonMark gives for that.
 * Newlines become spaces: a span is one line, and a blank line would end it.
 */
export function inlineCode(text: string): string {
	const flat = text.replaceAll(/\r?\n/g, " ");
	const fence = "`".repeat(longestBacktickRun(flat) + 1);
	const pad = flat.startsWith("`") || flat.endsWith("`") ? " " : "";
	return `${fence}${pad}${flat}${pad}${fence}`;
}

/** A fenced code block holding the text literally, whatever fences it has. */
export function codeBlock(text: string): string {
	const fence = "`".repeat(Math.max(3, longestBacktickRun(text) + 1));
	return `${fence}\n${text}\n${fence}`;
}

/**
 * Text that may span lines — a compiler message with a caret diagram. One
 * line is escaped inline; several go in a code block, where nothing needs
 * escaping: an indented line outside one is already a code block in
 * Markdown, and there the escapes would show as literal backslashes.
 */
export function plainText(text: string): string {
	return /\r?\n/.test(text.trimEnd()) ? codeBlock(text.trimEnd()) : escapeMarkdown(text);
}
