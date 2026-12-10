import { strict as assert } from "node:assert";
import { statSync } from "node:fs";
import { test } from "node:test";
import * as vscode from "vscode";

import { DefinitionFallback } from "../fallback/definition.js";
import { ReferencesFallback } from "../fallback/references.js";
import { RenameFallback } from "../fallback/rename.js";
import { LanguageService } from "../language/service.js";
import type { NativeDocumentCompletion } from "./native_documents.js";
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

const token = {
	isCancellationRequested: false,
	onCancellationRequested: () => ({ dispose() {} }),
} as unknown as vscode.CancellationToken;

const documentFor = (uri: vscode.Uri, text: string, version: number): vscode.TextDocument => {
	const lines = text.split("\n");
	const positionAt = (offset: number): vscode.Position => {
		let line = 0;
		let remaining = offset;
		while (line < lines.length && remaining > lines[line].length) {
			remaining -= lines[line].length + 1;
			line++;
		}
		return new vscode.Position(line, remaining);
	};
	const offsetAt = (position: vscode.Position): number =>
		lines.slice(0, position.line).reduce((total, line) => total + line.length + 1, 0) + position.character;
	const getWordRangeAtPosition = (position: vscode.Position, regex?: RegExp): vscode.Range | undefined => {
		const line = lines[position.line] ?? "";
		const word = regex ?? /[A-Za-z_][A-Za-z0-9_]*/;
		const global = new RegExp(word.source, word.flags.includes("g") ? word.flags : `${word.flags}g`);
		let last: RegExpExecArray | undefined;
		for (let match = global.exec(line); match !== null; match = global.exec(line)) {
			if (match.index > position.character) break;
			last = match;
			if (match[0].length === 0) global.lastIndex++;
		}
		if (last === undefined || position.character > last.index + last[0].length) return undefined;
		return new vscode.Range(position.line, last.index, position.line, last.index + last[0].length);
	};
	return {
		uri,
		version,
		languageId: "gdscript",
		getText: (range?: vscode.Range) =>
			range === undefined ? text : text.slice(offsetAt(range.start), offsetAt(range.end)),
		positionAt,
		offsetAt,
		getWordRangeAtPosition,
	} as unknown as vscode.TextDocument;
};

const sources: readonly string[] = [
	"func run():\n\tvar value := 1\n\tval\n",
	"class_name Player\nvar health: int\nfunc heal(amount: int) -> void:\n\tself.he\n",
	"class Base:\n\tvar speed := 1\nclass Player extends Base:\n\tfunc run():\n\t\tsuper.sp\n",
	"# 😀 keeps UTF-16 offsets honest\nfunc show(text: String) -> void:\n\tpass\nfunc run():\n\tshow(\"😀\")\n",
	"enum Mode:\n\tUP\n\tDOWN\nfunc run():\n\tMode.UP\n",
];

const labelsOf = (list: vscode.CompletionList | undefined): Set<string> =>
	new Set((list?.items ?? []).map((item) => item.label.toString()));

test("queries native completion against the TypeScript service", { skip: binarySkip }, async () => {
	const workspace = vscode.workspace as unknown as { findFiles: (include: string) => Promise<vscode.Uri[]> };
	const previousFindFiles = workspace.findFiles;
	workspace.findFiles = async () => [];
	const adapter = createZigBackend();
	const service = new LanguageService(new DefinitionFallback(), new ReferencesFallback(), new RenameFallback());
	try {
		assert.ok(adapter.queryCompletion);
		for (const [caseIndex, source] of sources.entries()) {
			const uri = vscode.Uri.file(`completion-${caseIndex}.gd`);
			service.files.update(uri.toString(), source, 1);
			service.symbols.update(uri.toString());
			service.bindings.update(uri.toString());
			const document = documentFor(uri, source, 1);
			const requiredAt = new Map<number, readonly string[]>();
			const requireAt = (needle: string, delta: number, names: readonly string[]): void => {
				const base = source.indexOf(needle);
				assert.ok(base >= 0, `missing ${needle}`);
				requiredAt.set(base + delta, names);
			};
			if (caseIndex === 0) requireAt("\tval", 2, ["value"]);
			if (caseIndex === 1) requireAt("self.he", 6, ["health", "heal"]);
			if (caseIndex === 2) requireAt("super.sp", 7, ["speed"]);
			for (let offset = 0; offset < source.length; offset++) {
				const expected = labelsOf(service.getCompletions(document, document.positionAt(offset), token));
				const actual: readonly NativeDocumentCompletion[] = await adapter.queryCompletion(
					uri.toString(),
					source,
					1,
					offset,
				);
				const label = `case ${caseIndex}, offset ${offset}`;
				for (const completion of actual) {
					assert.ok(completion.name.length > 0, label);
					assert.ok(completion.detail.length > 0, label);
					if (expected.size > 0) assert.ok(expected.has(completion.name), `${label}: ${completion.name}`);
				}
				const required = requiredAt.get(offset);
				if (required !== undefined) {
					const names = new Set(actual.map((completion) => completion.name));
					for (const name of required) assert.ok(names.has(name), `${label}: expected ${name}`);
				}
			}
			await adapter.closeDocument?.(uri.toString());
		}
		assert.equal(adapter.capabilities.completion, true);
	} finally {
		service.dispose();
		workspace.findFiles = previousFindFiles;
		await adapter.shutdown();
	}
});
