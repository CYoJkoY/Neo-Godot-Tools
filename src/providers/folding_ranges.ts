import * as vscode from "vscode";
import type { ExtensionContext, FoldingRange, FoldingRangeProvider, TextDocument } from "vscode";
import type { ZigBackend } from "../backend/zig_backend";
import type { LanguageService } from "../language/service";

export interface FoldingRangeProviderOptions {
	languageService: LanguageService;
	nativeDocuments?: Pick<ZigBackend, "queryFoldingRanges">;
	nativeEnabled?: () => boolean;
}

export type GDFoldingRangeProvider = FoldingRangeProvider;

type OutlineRange = {
	readonly range: {
		readonly start: { readonly line: number };
		readonly end: { readonly line: number; readonly character: number };
	};
};

/** Outline regions with the same block-end rule the Zig backend uses. */
export function symbolFoldingRanges(symbols: readonly OutlineRange[]): FoldingRange[] {
	return symbols.flatMap(({ range }) => {
		if (range.end.line <= range.start.line) return [];
		const end = range.end.line - (range.end.character === 0 ? 1 : 0);
		if (end <= range.start.line) return [];
		return [new vscode.FoldingRange(range.start.line, end, vscode.FoldingRangeKind.Region)];
	});
}

export function createFoldingRangeProvider(
	context: ExtensionContext,
	options: FoldingRangeProviderOptions,
): GDFoldingRangeProvider {
	const nativeRanges = async (document: TextDocument): Promise<FoldingRange[] | undefined> => {
		if (options.nativeEnabled?.() === false) return undefined;
		const query = options.nativeDocuments?.queryFoldingRanges;
		if (query === undefined) return undefined;
		try {
			const ranges = await query(document.uri.toString(), document.getText(), document.version);
			return ranges.map((range) => new vscode.FoldingRange(range.startLine, range.endLine));
		} catch {
			return undefined;
		}
	};
	const provider: GDFoldingRangeProvider = {
		async provideFoldingRanges(document, _context, token): Promise<FoldingRange[]> {
			if (token.isCancellationRequested) return [];
			const version = document.version;
			const native = await nativeRanges(document);
			if (token.isCancellationRequested || document.version !== version) return [];
			if (native !== undefined) return native;
			await options.languageService.ensureDocumentIndexed(document);
			if (token.isCancellationRequested) return [];
			const uri = document.uri.toString();
			if (options.languageService.files.get(uri)?.source !== document.getText()) return [];
			return symbolFoldingRanges(options.languageService.getDocumentSymbols(uri));
		},
	};
	context.subscriptions.push(
		vscode.languages.registerFoldingRangeProvider({ language: "gdscript", scheme: "file" }, provider),
	);
	return provider;
}
