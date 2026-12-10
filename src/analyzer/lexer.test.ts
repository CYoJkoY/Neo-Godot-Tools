import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { lexGDScript } from "./lexer.js";

describe("statement and string token boundaries", () => {
	it("preserves bitwise operators and the Godot 4 NodePath prefix", () => {
		const source = '~1 ^ 2; ^"Node"';
		const tokens = lexGDScript(source);
		assert.deepEqual(
			tokens.map((token) => token.value),
			["~", "1", "^", "2", ";", "^", '"Node"', ""],
		);
		assert.ok(tokens.every((token) => token.value === source.slice(token.start, token.end)));
	});
	it("keeps semicolons and multiline strings atomic with UTF-16 coordinates", () => {
		const source = 'var first := 1; var text := """😀\r\n# var fake := 2;\nend"""\r\nvar last := 3\n';
		const tokens = lexGDScript(source);
		assert.equal(tokens.filter((token) => token.value === ";").length, 1);
		const string = tokens.find((token) => token.kind === "string");
		assert.equal(string?.value, '"""😀\r\n# var fake := 2;\nend"""');
		assert.equal(tokens.find((token) => token.value === "last")?.line, 3);
		assert.equal(tokens.find((token) => token.value === "last")?.character, 4);
		assert.ok(
			tokens.every((token) => token.kind === "newline" || token.value === source.slice(token.start, token.end)),
		);
	});
	it("does not expose declarations inside single-quoted or unfinished triple strings", () => {
		for (const quote of ["'", '"']) {
			const source = `var text := ${quote.repeat(3)}first\nvar fake := 2;\n`;
			const tokens = lexGDScript(source);
			assert.equal(tokens.filter((token) => token.value === "var").length, 1);
			assert.equal(tokens.filter((token) => token.kind === "string").length, 1);
		}
	});
	it("advances positions after an escaped line break inside a string", () => {
		const source = 'var text := """a\\\r\nb"""\nvar after := 1';
		const tokens = lexGDScript(source);
		const after = tokens.find((token) => token.value === "after");
		assert.deepEqual({ line: after?.line, character: after?.character }, { line: 2, character: 4 });
	});
	it("keeps a stray escaped carriage return on the same line", () => {
		const source = '"a\\\rb"\nvar next := 1';
		const tokens = lexGDScript(source);
		const next = tokens.find((token) => token.value === "next");
		assert.deepEqual({ line: next?.line, character: next?.character }, { line: 1, character: 4 });
	});
});
