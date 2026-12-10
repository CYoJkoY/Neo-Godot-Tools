import { strict as assert } from "node:assert";
import { afterEach, describe, it } from "node:test";
import * as vscode from "vscode";
import { __configuration } from "../../tools/vscode_stub.js";
import { createGodotIntegration, registerLocalLanguageCommands } from "./mode.js";

const SETTING = "neoGodotTools.languageServer.mode";

describe("language service activation without Godot", () => {
	afterEach(() => { delete __configuration[SETTING]; });
	it("does not construct an engine integration by default or in local mode", () => {
		const connect = (): never => assert.fail("engine sockets, timers and processes must not be created");
		assert.equal(createGodotIntegration(connect), undefined);
		__configuration[SETTING] = "local";
		assert.equal(createGodotIntegration(connect), undefined);
	});
	it("constructs the explicitly requested hybrid integration exactly once", () => {
		__configuration[SETTING] = "hybrid";
		let calls = 0;
		const integration = { connected: true };
		assert.equal(createGodotIntegration(() => { calls++; return integration; }), integration);
		assert.equal(calls, 1);
	});
	it("registers and disposes contributed server commands in local mode", async () => {
		const context = { subscriptions: [] as vscode.Disposable[] };
		registerLocalLanguageCommands(context as unknown as vscode.ExtensionContext);
		assert.equal(context.subscriptions.length, 3);
		try {
			await vscode.commands.executeCommand("neoGodotTools.startLanguageServer");
			await vscode.commands.executeCommand("neoGodotTools.stopLanguageServer");
			await vscode.commands.executeCommand("neoGodotTools.checkStatus");
		} finally { context.subscriptions.map((subscription) => subscription.dispose()); }
	});
});
