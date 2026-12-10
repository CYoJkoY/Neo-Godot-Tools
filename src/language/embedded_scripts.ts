import * as vscode from "vscode";
import type { ZigBackend } from "../backend/zig_backend.js";
import type { LanguageService } from "./service.js";

export const EMBEDDED_SCRIPT_SCHEME = "neo-godot-embedded";

export function embeddedScriptUri(source: string): vscode.Uri {
	return vscode.Uri.from({ scheme: EMBEDDED_SCRIPT_SCHEME, path: "/embedded.gd", fragment: source });
}

export function embeddedScriptSource(uri: vscode.Uri): string | undefined {
	if (uri.scheme !== EMBEDDED_SCRIPT_SCHEME) return undefined;
	try {
		const source = new URL(uri.fragment);
		return source.protocol === "file:" && source.hash.length > 1 && !source.search ? uri.fragment : undefined;
	} catch {
		return undefined;
	}
}

export function registerEmbeddedScripts(
	context: vscode.ExtensionContext,
	backend: ZigBackend,
	service: LanguageService,
): void {
	const changed = new vscode.EventEmitter<vscode.Uri>();
	context.subscriptions.push(changed, vscode.workspace.registerTextDocumentContentProvider(EMBEDDED_SCRIPT_SCHEME, {
		onDidChange: changed.event,
		async provideTextDocumentContent(uri, token) {
			const source = embeddedScriptSource(uri);
			if (source === undefined || token.isCancellationRequested) return "";
			const controller = new AbortController();
			const subscription = token.onCancellationRequested(() => controller.abort());
			try {
				const text = await backend.readEmbeddedScript?.(source, { signal: controller.signal });
				return token.isCancellationRequested ? "" : text ?? "";
			} catch {
				// A stopped sidecar only leaves the read-only view empty; the
				// owner document stays usable and a restart refreshes it.
				return "";
			} finally {
				subscription.dispose();
			}
		},
	}), service.onDidChangeIndex((owner) => fireChangedForOwner(vscode.workspace.textDocuments, owner, changed)));
}

/** Fires the change event for each embedded document that belongs to `owner` (or every one when it is empty). */
const fireChangedForOwner = (
	documents: readonly vscode.TextDocument[],
	owner: string | undefined,
	changed: vscode.EventEmitter<vscode.Uri>,
	index = 0,
): void => {
	const document = documents[index];
	if (document === undefined) return;
	const source = embeddedScriptSource(document.uri);
	if (source !== undefined && (!owner || vscode.Uri.parse(source).with({ fragment: "" }).toString() === owner)) {
		changed.fire(document.uri);
	}
	fireChangedForOwner(documents, owner, changed, index + 1);
};
