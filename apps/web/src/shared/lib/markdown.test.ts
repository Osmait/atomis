import { describe, expect, it } from "vitest";
import { codeBlock, escapeMarkdown, inlineCode, plainText } from "./markdown.js";

describe("escapeMarkdown", () => {
	it("escapes what Markdown would read as markup", () => {
		expect(escapeMarkdown("expected <int>, found *T")).toBe(
			"expected \\<int\\>, found \\*T",
		);
		expect(escapeMarkdown("![](https://x.test/a.png)")).toBe(
			"\\!\\[\\]\\(https\\://x\\.test/a\\.png\\)",
		);
		expect(escapeMarkdown("a `b` c\\d")).toBe("a \\`b\\` c\\\\d");
		expect(escapeMarkdown("plain words 42")).toBe("plain words 42");
	});
});

describe("inlineCode", () => {
	it("wraps in a single backtick when the text has none", () => {
		expect(inlineCode("[]u8")).toBe("`[]u8`");
	});

	it("outlasts backticks inside the text", () => {
		expect(inlineCode("a ` b")).toBe("``a ` b``");
		expect(inlineCode("x ``` y")).toBe("````x ``` y````");
	});

	it("pads text that starts or ends with a backtick", () => {
		expect(inlineCode("`x")).toBe("`` `x ``");
	});

	it("keeps the span on one line", () => {
		expect(inlineCode("a\n\nb")).toBe("`a  b`");
	});
});

describe("codeBlock", () => {
	it("fences with three backticks by default", () => {
		expect(codeBlock("assert failed")).toBe("```\nassert failed\n```");
	});

	it("uses a longer fence than any in the text", () => {
		expect(codeBlock("before\n```\nafter")).toBe(
			"````\nbefore\n```\nafter\n````",
		);
	});
});

describe("plainText", () => {
	it("escapes a single line inline", () => {
		expect(plainText("expected <int>")).toBe("expected \\<int\\>");
	});

	it("puts several lines in a code block, unescaped", () => {
		const message = "mismatched types\n    let x: i32 = s;\n                 ^ <int>";
		expect(plainText(message)).toBe(`\`\`\`\n${message}\n\`\`\``);
	});
});
