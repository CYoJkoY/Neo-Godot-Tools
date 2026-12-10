import { strict as assert } from "node:assert";
import * as os from "node:os";
import * as path from "node:path";
import { describe, it } from "node:test";
import * as vscode from "vscode";
import { GodotDebugData, debug_source } from "./debug_runtime.js";

describe("debug source and breakpoint paths", () => {
	const project = path.join(os.tmpdir(), "ngdt-debug-runtime-project");

	it("maps res:// sources and preserves absolute engine sources", () => {
		assert.equal(debug_source(project, "res://scripts/player.gd").path, vscode.Uri.file(path.join(project, "scripts", "player.gd")).fsPath);
		assert.equal(debug_source(project, "core/object.cpp").path, undefined);
		assert.equal(debug_source(project, "res://../outside.gd").path, undefined);
	});

	it("emits breakpoints only for files inside the configured project", () => {
		const registered: string[] = [];
		const session = {
			controller: {
				set_breakpoint: (file: string, line: number) => registered.push(`${file}:${line}`),
				remove_breakpoint: (file: string, line: number) => registered.push(`-${file}:${line}`),
			},
		};
		const data = new GodotDebugData(session);
		data.projectPath = project;
		const local = path.join(project, "scripts", "player.gd");
		data.set_breakpoint(local, 12);
		assert.equal(data.get_breakpoints(local).length, 1);
		assert.equal(data.get_breakpoints(local.replace(/\\/g, "/")).length, 1);
		data.set_breakpoint(path.join(project, "..", "outside.gd"), 3);
		assert.deepEqual(registered, ["res://scripts/player.gd:12"]);
		assert.equal(data.get_breakpoint_string(), ` --breakpoints "res://scripts/player.gd:12"`);
		data.remove_breakpoint(local, 12);
		assert.equal(data.get_breakpoints(local).length, 0);
		assert.deepEqual(registered, ["res://scripts/player.gd:12", "-res://scripts/player.gd:12"]);
	});
});
