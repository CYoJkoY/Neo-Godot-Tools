import * as vscode from "vscode";
import type { GDScriptDiagnostic } from "../analyzer";
import type { LanguageService } from "../language/service";

function diagnostic(value: GDScriptDiagnostic): vscode.Diagnostic {
	const range = value.range;
	const result = new vscode.Diagnostic(
		new vscode.Range(range.start.line, range.start.character, range.end.line, range.end.character),
		value.message,
		value.severity === "error" ? vscode.DiagnosticSeverity.Error : vscode.DiagnosticSeverity.Warning,
	);
	result.source = "Neo Godot Tools (local parser)";
	return result;
}

export function createLocalDiagnostics(
	context: vscode.ExtensionContext,
	service: Pick<LanguageService, "files" | "onDidChangeIndex">,
): vscode.DiagnosticCollection {
	const collection = vscode.languages.createDiagnosticCollection("neoGodotTools.local");
	const publish = (uri: string): void => {
		const file = service.files.get(uri);
		const target = vscode.Uri.parse(uri);
		if (!file) {
			collection.delete(target);
			return;
		}
		const open = vscode.workspace.textDocuments.find((document) => document.uri.toString() === uri);
		if (open && open.getText() !== file.source) return;
		collection.set(target, file.diagnostics.map(diagnostic));
	};
	Array.from(service.files.values()).map((file) => publish(file.uri));
	context.subscriptions.push(collection, service.onDidChangeIndex(publish));
	return collection;
}
