import * as vscode from "vscode";
import type { DocumentHighlightProvider, ExtensionContext } from "vscode";
import { LanguageService } from "../language/service";

export interface DocumentHighlightProviderOptions {
	languageService: LanguageService;
}

export type GDDocumentHighlightProvider = DocumentHighlightProvider;

export function createDocumentHighlightProvider(
	context: ExtensionContext,
	options: DocumentHighlightProviderOptions,
): GDDocumentHighlightProvider {
	const provider: GDDocumentHighlightProvider = {
		provideDocumentHighlights(document, position, token): Promise<vscode.DocumentHighlight[] | undefined> {
			return options.languageService.getDocumentHighlights(document, position, token);
		},
	};
	context.subscriptions.push(
		vscode.languages.registerDocumentHighlightProvider({ language: "gdscript", scheme: "file" }, provider),
	);
	return provider;
}
