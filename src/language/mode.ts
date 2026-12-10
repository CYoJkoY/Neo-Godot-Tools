import { get_configuration } from "../utils";
import * as vscode from "vscode";
import { register_command } from "../utils";

export function createGodotIntegration<Connection>(connect: () => Connection): Connection | undefined {
	if (get_configuration<string>("languageServer.mode", "local") !== "hybrid") return undefined;
	return connect();
}

export function registerLocalLanguageCommands(context: vscode.ExtensionContext): void {
	const showStatus = (): Thenable<unknown> => vscode.window.showInformationMessage(
		"Local GDScript analysis is active. Godot is not required. To use the optional engine bridge, select hybrid language service mode and reload the extension.",
	);
	context.subscriptions.push(...["startLanguageServer", "stopLanguageServer", "checkStatus"]
		.map((command) => register_command(command, showStatus)));
}
