import { strict as assert } from "node:assert";
import { statSync } from "node:fs";
import { test } from "node:test";
import { createBindingIndex } from "../index/bindings.js";
import { createFileIndex } from "../index/file_index.js";
import { createSymbolIndex } from "../index/symbol_index.js";
import { createTypeResolutionIndex } from "../index/type_resolution.js";
import { SemanticQueryEngine } from "../language/semantic/query_engine.js";
import type { NativeDocumentRenameEdit } from "./native_documents.js";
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
interface RangeShape {
	readonly start: number;
	readonly end: number;
}
const sortRanges = (ranges: readonly RangeShape[]): RangeShape[] =>
	[...ranges].sort((left, right) => left.start - right.start || left.end - right.end);
const identifierAt = (source: string, offset: number): string | undefined => {
	for (const match of source.matchAll(/[A-Za-z_][A-Za-z0-9_]*/g)) {
		const start = match.index;
		if (start <= offset && offset <= start + match[0].length) return match[0];
	}
	return undefined;
};
const sources: readonly string[] = [
	"var health: int = 100\nfunc heal(amount: int) -> void:\n\thealth += amount\n\tvar local = health\n\tlocal = local + amount\n",
	"class Box:\n\tvar value: int\n\tfunc set_value(next: int):\n\t\tvalue = next\n\tfunc read():\n\t\treturn value\n",
	"class Base:\n\tvar speed: int\nclass Player extends Base:\n\tfunc run():\n\t\tself.speed = 1\n\t\tsuper.speed = 2\n",
	"# 😀 keeps UTF-16 offsets honest\nvar text = \"😀\"\nfunc show():\n\tprint(text)\n",
];

test("native rename matches the TypeScript reference set where it is exact", { skip: binarySkip }, async () => {
	const adapter = createZigBackend();
	try {
		const rename = adapter.renameDocument;
		assert.ok(rename);
		for (const [caseIndex, source] of sources.entries()) {
			const uri = `file:///rename-${caseIndex}.gd`;
			const engine = createEngine(uri, source);
			for (let offset = 0; offset < source.length; offset++) {
				const expected = engine.getReferences(uri, { offset }, true);
				const edits: readonly NativeDocumentRenameEdit[] = await rename.call(
					adapter,
					uri,
					source,
					1,
					offset,
					"renamed",
				);
				const label = `case ${caseIndex}, offset ${offset}`;
				assert.ok(edits.every((edit) => edit.newName === "renamed"), label);
				if (expected.confidence !== "exact") {
					if (edits.length > 0) {
						const word = identifierAt(source, offset);
						assert.ok(word, label);
						assert.ok(
							edits.some(
								(edit) => edit.range.start.offset <= offset && offset <= edit.range.end.offset,
							),
							label,
						);
					}
					continue;
				}
				assert.deepEqual(
					sortRanges(
						edits.map((edit) => ({
							start: edit.range.start.offset,
							end: edit.range.end.offset,
						})),
					),
					sortRanges(
						(expected.value ?? []).map((reference) => ({
							start: reference.range.start.offset,
							end: reference.range.end.offset,
						})),
					),
					label,
				);
			}
			await adapter.closeDocument?.(uri);
		}
		assert.equal(adapter.capabilities.rename, true);
	} finally {
		await adapter.shutdown();
	}
});

test("native rename rejects identifiers that cannot be GDScript names", { skip: binarySkip }, async () => {
	const adapter = createZigBackend();
	try {
		const rename = adapter.renameDocument;
		assert.ok(rename);
		const source = "var speed = 1\nspeed = speed + 1\n";
		for (const newName of ["", "2fast", "has space", "if"]) {
			await assert.rejects(rename.call(adapter, "file:///rename-invalid.gd", source, 1, 4, newName));
		}
	} finally {
		await adapter.shutdown();
	}
});
