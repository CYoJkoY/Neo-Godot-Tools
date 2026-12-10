import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import * as vscode from "vscode";
import { DefinitionFallback } from "../fallback/definition.js";
import { ReferencesFallback } from "../fallback/references.js";
import { RenameFallback } from "../fallback/rename.js";
import { LanguageService } from "../language/service.js";
import type { GDFoldingRangeProvider } from "./folding_ranges.js";
import { createFoldingRangeProvider, symbolFoldingRanges } from "./folding_ranges.js";

interface StubSurface {
	__foldingRangeProviders: Array<{ selector: unknown; provider: unknown }>;
}

const stub = vscode as unknown as StubSurface;

function fakeDocument(file: string, source: string, version = 1): vscode.TextDocument {
	const lineStarts = [0];
	for (let index = 0; index < source.length; index++) if (source[index] === "\n") lineStarts.push(index + 1);
	const positionAt = (offset: number): vscode.Position => {
		const line = lineStarts.reduce((found, start, index) => (start <= offset ? index : found), 0);
		return new vscode.Position(line, offset - lineStarts[line]);
	};
	const offsetAt = (position: vscode.Position): number => lineStarts[position.line] + position.character;
	return {
		uri: vscode.Uri.file(file),
		fileName: file,
		languageId: "gdscript",
		version,
		getText: (range?: vscode.Range) => (range ? source.slice(offsetAt(range.start), offsetAt(range.end)) : source),
		offsetAt,
		positionAt,
		lineAt: (lineOrPosition: number | vscode.Position) => {
			const line = typeof lineOrPosition === "number" ? lineOrPosition : lineOrPosition.line;
			return { lineNumber: line, text: source.split("\n")[line] ?? "", range: new vscode.Range(line, 0, line, 0) };
		},
		getWordRangeAtPosition: () => undefined,
	} as unknown as vscode.TextDocument;
}

const token = {
	isCancellationRequested: false,
	onCancellationRequested: () => ({ dispose: () => {} }),
} as unknown as vscode.CancellationToken;

const context = (): vscode.ExtensionContext => ({ subscriptions: [] }) as unknown as vscode.ExtensionContext;

function service(): LanguageService {
	return new LanguageService(new DefinitionFallback(), new ReferencesFallback(), new RenameFallback());
}

const lines = (ranges: readonly vscode.FoldingRange[]): Array<[number, number]> =>
	ranges.map((range) => [range.start, range.end]);

describe("folding ranges", () => {
	it("folds outline blocks down to their last content line", () => {
		const ranges = symbolFoldingRanges([
			{ range: { start: { line: 0 }, end: { line: 3, character: 0 } } },
			{ range: { start: { line: 5 }, end: { line: 7, character: 4 } } },
			{ range: { start: { line: 9 }, end: { line: 9, character: 8 } } },
			{ range: { start: { line: 10 }, end: { line: 11, character: 0 } } },
		]);
		assert.deepEqual(lines(ranges), [
			[0, 2],
			[5, 7],
		]);
	});

	it("prefers native ranges for the synchronized document version", async () => {
		const language = service();
		try {
			const calls: unknown[][] = [];
			const provider = createFoldingRangeProvider(context(), {
				languageService: language,
				nativeDocuments: {
					queryFoldingRanges: async (...args) => {
						calls.push(args);
						return [{ startLine: 1, endLine: 4 }];
					},
				},
			});
			const document = fakeDocument("/game/player.gd", "func run():\n\tpass\n", 3);
			const ranges = await provider.provideFoldingRanges(document, {} as vscode.FoldingContext, token);
			assert.deepEqual(lines(ranges ?? []), [[1, 4]]);
			assert.deepEqual(calls, [[document.uri.toString(), document.getText(), 3]]);
		} finally {
			language.dispose();
		}
	});

	it("falls back to the TypeScript outline when the native query fails", async () => {
		const language = service();
		try {
			const provider = createFoldingRangeProvider(context(), {
				languageService: language,
				nativeDocuments: { queryFoldingRanges: async () => Promise.reject(new Error("offline")) },
			});
			const source = "func run():\n\tvar a = 1\n\tprint(a)\n";
			const ranges = await provider.provideFoldingRanges(
				fakeDocument("/game/fallback.gd", source),
				{} as vscode.FoldingContext,
				token,
			);
			assert.deepEqual(lines(ranges ?? []), [[0, 2]]);
		} finally {
			language.dispose();
		}
	});

	it("registers one folding provider and removes it on disposal", () => {
		const language = service();
		const subscriptions: Array<{ dispose: () => void }> = [];
		const before = stub.__foldingRangeProviders.length;
		const provider: GDFoldingRangeProvider = createFoldingRangeProvider(
			{ subscriptions } as unknown as vscode.ExtensionContext,
			{ languageService: language },
		);
		try {
			assert.equal(stub.__foldingRangeProviders.length, before + 1);
			const registered = stub.__foldingRangeProviders[before];
			assert.deepEqual(registered.selector, { language: "gdscript", scheme: "file" });
			assert.equal(registered.provider, provider);
			for (const entry of subscriptions) entry.dispose();
			assert.equal(stub.__foldingRangeProviders.length, before);
		} finally {
			language.dispose();
		}
	});
});
