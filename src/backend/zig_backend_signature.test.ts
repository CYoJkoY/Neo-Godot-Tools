import { strict as assert } from "node:assert";
import { statSync } from "node:fs";
import { test } from "node:test";
import * as vscode from "vscode";

import { DefinitionFallback } from "../fallback/definition.js";
import { ReferencesFallback } from "../fallback/references.js";
import { RenameFallback } from "../fallback/rename.js";
import { LanguageService } from "../language/service.js";
import type { NativeDocumentSignature } from "./native_documents.js";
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
	return {
		uri,
		version,
		languageId: "gdscript",
		getText: (range?: vscode.Range) =>
			range === undefined ? text : text.slice(offsetAt(range.start), offsetAt(range.end)),
		positionAt,
		offsetAt,
	} as unknown as vscode.TextDocument;
};

const sources: readonly string[] = [
	"func heal(amount: int, target: Node = null) -> void:\n\tpass\nfunc run():\n\theal(1, )\n",
	"func outer(values: Array, flag: bool) -> void:\n\tpass\nfunc inner(first: int, second: int) -> void:\n\tpass\nfunc run():\n\touter(inner(1, 2), (3 + 4), )\n",
	"class Box:\n\tvar value: int\n\tfunc set_value(next: int) -> void:\n\t\tvalue = next\n\tfunc run():\n\t\tself.set_value(1)\n",
	"# 😀 keeps UTF-16 offsets honest\nfunc show(text: String) -> void:\n\tpass\nfunc run():\n\tshow(\"😀\")\n",
	"func maybe(first: int, second: int = 2, third: String = \"x\") -> int:\n\treturn first\nfunc run():\n\tmaybe(1, 2, \"\")\n",
];

test("queries native signature help against the TypeScript service", { skip: binarySkip }, async () => {
	const workspace = vscode.workspace as unknown as { findFiles: (include: string) => Promise<vscode.Uri[]> };
	const previousFindFiles = workspace.findFiles;
	workspace.findFiles = async () => [];
	const adapter = createZigBackend();
	const service = new LanguageService(new DefinitionFallback(), new ReferencesFallback(), new RenameFallback());
	try {
		assert.ok(adapter.querySignatureHelp);
		for (const [caseIndex, source] of sources.entries()) {
			const uri = vscode.Uri.file(`signature-${caseIndex}.gd`);
			service.files.update(uri.toString(), source, 1);
			service.symbols.update(uri.toString());
			service.bindings.update(uri.toString());
			const document = documentFor(uri, source, 1);
			for (let offset = 0; offset < source.length; offset++) {
				const expected = service.getSignatureHelp(document, document.positionAt(offset), token);
				const actual: NativeDocumentSignature | undefined = await adapter.querySignatureHelp(
					uri.toString(),
					source,
					1,
					offset,
				);
				const label = `case ${caseIndex}, offset ${offset}`;
				if (expected !== undefined) {
					assert.ok(actual, label);
					assert.equal(actual.label, expected.signatures[0]?.label, label);
					assert.deepEqual(
						actual.parameters,
						(expected.signatures[0]?.parameters ?? []).map((parameter) => parameter.label),
						label,
					);
					assert.equal(actual.activeParameter, expected.activeParameter, label);
					continue;
				}
				// The native binding engine may resolve a callee the TypeScript
				// index does not, but the answer must stay coherent.
				if (actual) {
					assert.ok(actual.label.length > 0, label);
					if (actual.parameters.length > 0) {
						assert.ok(actual.activeParameter < actual.parameters.length, label);
					}
				}
			}
			await adapter.closeDocument?.(uri.toString());
		}
		assert.equal(adapter.capabilities.signatureHelp, true);
	} finally {
		service.dispose();
		workspace.findFiles = previousFindFiles;
		await adapter.shutdown();
	}
});
