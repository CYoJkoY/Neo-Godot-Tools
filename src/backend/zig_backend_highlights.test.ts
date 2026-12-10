import { strict as assert } from "node:assert";
import { statSync } from "node:fs";
import { test } from "node:test";

import { createBindingIndex } from "../index/bindings.js";
import { createFileIndex } from "../index/file_index.js";
import { createSymbolIndex } from "../index/symbol_index.js";
import { createTypeResolutionIndex } from "../index/type_resolution.js";
import { SemanticQueryEngine } from "../language/semantic/query_engine.js";
import type { NativeDocumentHighlight } from "./native_documents.js";
import { createZigBackend, resolveZigBackendExecutable, zigBackendRequiresBuiltBinary } from "./zig_backend.js";

const isRegularFile = (candidate: string): boolean => {
	try {
		return statSync(candidate).isFile();
	} catch {
		return false;
	}
};

const availability = resolveZigBackendExecutable(__dirname, process.env, process.platform, isRegularFile);
const requiresBinary = zigBackendRequiresBuiltBinary(process.env);
const binarySkip =
	availability.kind === "resolved" || requiresBinary
		? false
		: 'Zig backend binary not built. Run "npm run build:backend", set NEO_GODOT_TOOLS_REQUIRE_ZIG_BACKEND=1 to fail instead of skipping.';

const createEngine = (uri: string, source: string): SemanticQueryEngine => {
	const files = createFileIndex();
	const symbols = createSymbolIndex(files);
	const bindings = createBindingIndex(files);
	files.update(uri, source, 1);
	symbols.update(uri);
	bindings.update(uri);
	const types = createTypeResolutionIndex(files, symbols, bindings);
	return new SemanticQueryEngine(files, symbols, bindings, types);
};

interface HighlightShape {
	readonly start: number;
	readonly end: number;
}

const sortHighlights = (highlights: readonly HighlightShape[]): HighlightShape[] =>
	[...highlights].sort((left, right) => left.start - right.start || left.end - right.end);

const sources: readonly string[] = [
	"var health: int = 100\nfunc heal(amount: int) -> void:\n\thealth += amount\n\tvar local = health\n\tlocal = local + amount\n",
	"class Box:\n\tvar value: int\n\tfunc set_value(next: int):\n\t\tvalue = next\n\tfunc read():\n\t\treturn value\n",
	"class Base:\n\tvar speed: int\nclass Player extends Base:\n\tfunc run():\n\t\tself.speed = 1\n\t\tsuper.speed = 2\n",
	"class Outer:\n\tenum Mode { UP, DOWN }\n\tvar mode: Mode\n\tfunc pick():\n\t\tmode = Mode.UP\n",
	"var name = 1\nfunc f():\n\tvar name = 2\n\tname = 3\n",
	"# 😀 keeps UTF-16 offsets honest\nvar text = \"😀\"\nfunc show():\n\tprint(text)\n",
];

test("queries native highlights against TypeScript binding index", { skip: binarySkip }, async () => {
	const adapter = createZigBackend();
	try {
		const queryHighlights = adapter.queryHighlights;
		assert.ok(queryHighlights);
		for (const [caseIndex, source] of sources.entries()) {
			const uri = `file:///highlights-${caseIndex}.gd`;
			const engine = createEngine(uri, source);
			for (let offset = 0; offset < source.length; offset++) {
				const expected = engine.getReferences(uri, { offset }, true);
				const actual: readonly NativeDocumentHighlight[] = await queryHighlights(uri, source, 1, offset);
				const label = `case ${caseIndex}, offset ${offset}`;
				if (expected.confidence !== "exact") {
					// The native binding engine may resolve a binding the
					// TypeScript index does not; highlights must stay inside the
					// document and include the token under the cursor.
					if (actual.length > 0) {
						assert.ok(
							actual.every(
								(highlight: NativeDocumentHighlight) =>
									highlight.range.start.offset >= 0 &&
									highlight.range.end.offset <= source.length,
							),
							label,
						);
						assert.ok(
							actual.some(
								(highlight: NativeDocumentHighlight) =>
									highlight.range.start.offset <= offset &&
									offset <= highlight.range.end.offset,
							),
							label,
						);
					}
					continue;
				}
				assert.deepEqual(
					sortHighlights(
						actual.map((highlight: NativeDocumentHighlight) => ({
							start: highlight.range.start.offset,
							end: highlight.range.end.offset,
						})),
					),
					sortHighlights(
						(expected.value ?? [])
							.filter((reference) => reference.uri === uri)
							.map((reference) => ({
								start: reference.range.start.offset,
								end: reference.range.end.offset,
							})),
					),
					label,
				);
			}
			await adapter.closeDocument?.(uri);
		}
		assert.equal(adapter.capabilities.highlights, true);
	} finally {
		await adapter.shutdown();
	}
});
