import * as fs from "node:fs";
import * as net from "node:net";
import * as path from "node:path";
import { StoppedEvent, TerminatedEvent } from "@vscode/debugadapter";
import { DebugProtocol } from "@vscode/debugprotocol";
import { debug, window } from "vscode";

import BBCodeToAnsi from "bbcode-to-ansi";
import {
	VERIFY_RESULT,
	ansi,
	createLogger,
	debug_source_uri,
	get_configuration,
	get_free_port,
	project_version_for,
	verify_godot_version,
} from "../../utils";
import { prompt_for_godot_executable } from "../../utils/prompts";
import { godot_child_process_options, killSubProcesses, subProcess } from "../../utils/subspawn";
import { GodotStackFrame, GodotStackVars, type GodotValue, type GodotVariable } from "../debug_runtime";
import { AttachRequestArguments, LaunchRequestArguments, pinnedScene } from "../debugger";
import { GodotDebugSession } from "./debug_session";
import { build_sub_values, parse_next_scene_node, split_buffers } from "./helpers";
import { VariantDecoder } from "./variables/variant_decoder";
import { VariantEncoder } from "./variables/variant_encoder";
import { RawObject } from "./variables/variants";

const log = createLogger("debugger.controller", { output: "Godot Debugger" });
const socketLog = createLogger("debugger.socket");
//initialize bbcodeParser and set default output color to grey
const bbcodeParser = new BBCodeToAnsi("\u001b[38;2;211;211;211m");

/** Reads a named field out of a Godot 3 stack frame entry. */
function frame_field(frame: GodotValue, name: string): GodotValue {
	return frame instanceof Map ? frame.get(name) : undefined;
}

/** Renders a protocol value as text. */
function as_string(value: GodotValue): string {
	if (typeof value === "string") return value;
	return value === undefined || value === null ? "" : `${value}`;
}

/** Reads a protocol value as a number. */
function as_number(value: GodotValue): number {
	return typeof value === "number" ? value : Number(value ?? 0);
}

/** Extra fields merged into a debugger output event body. */
interface OutputExtras {
	source?: { name: string };
	line?: GodotValue;
	group?: "start" | "startCollapsed" | "end";
}

class Command {
	public command = "";
	public paramCount = -1;
	public parameters: GodotValue[] = [];
	public complete = false;
	public threadId = 0;
}

export class ServerController {
	private commandBuffer: Buffer[] = [];
	private commandBufferIndex = 0;
	private encoder = new VariantEncoder();
	private decoder = new VariantDecoder();
	private draining = false;
	private exception = "";
	private server?: net.Server;
	private socket?: net.Socket;
	private steppingOut = false;
	private currentCommand?: Command;
	private didFirstOutput = false;

	public constructor(public session: GodotDebugSession) {}

	public break() {
		this.send_command("break");
	}

	public continue() {
		this.send_command("continue");
	}

	public next() {
		this.send_command("next");
	}

	public step() {
		this.send_command("step");
	}

	public step_out() {
		this.steppingOut = true;
		this.send_command("next");
	}

	public set_breakpoint(path_to: string, line: number) {
		this.send_command("breakpoint", [path_to, line, true]);
	}

	public remove_breakpoint(path_to: string, line: number) {
		this.session.debug_data.remove_breakpoint(path_to, line);
		this.send_command("breakpoint", [path_to, line, false]);
	}

	public request_inspect_object(object_id: bigint) {
		this.send_command("inspect_object", [object_id]);
	}

	public request_scene_tree() {
		this.send_command("request_scene_tree");
	}

	public request_stack_dump() {
		this.send_command("get_stack_dump");
	}

	public request_stack_frame_vars(frame_id: number) {
		this.send_command("get_stack_frame_vars", [frame_id]);
	}

	public set_object_property(objectId: bigint, label: string, newParsedValue: GodotValue) {
		this.send_command("set_object_property", [objectId, label, newParsedValue]);
	}

	public set_exception(exception: string) {
		this.exception = exception;
	}

	private async start_game(args: LaunchRequestArguments) {
		log.info("Starting game process");

		let godotPath: string;
		let result: VERIFY_RESULT;
		if (args.editor_path) {
			log.info("Using 'editor_path' variable from launch.json");

			log.info(`Verifying version of '${args.editor_path}'`);
			result = verify_godot_version(args.editor_path, "3");
			godotPath = result.godotPath;
			log.info(`Verification result: ${result.status}, version: "${result.version}"`);

			switch (result.status) {
				case "WRONG_VERSION": {
					const projectVersion = (await project_version_for(path.join(args.project, "project.godot"))) ?? "3.x";
					const message = `Cannot launch debug session: The current project uses Godot v${projectVersion}, but the specified Godot executable is v${result.version}`;
					log.warn(message);
					window.showErrorMessage(message, "Ok");
					this.abort();
					return;
				}
				case "INVALID_EXE": {
					const message = `Cannot launch debug session: '${godotPath}' is not a valid Godot executable`;
					log.warn(message);
					window.showErrorMessage(message, "Ok");
					this.abort();
					return;
				}
				default: {
					break;
				}
			}
		} else {
			log.info("Using 'editorPath.godot3' from settings");

			const settingName = "editorPath.godot3";
			godotPath = get_configuration(settingName, "godot3");

			log.info(`Verifying version of '${godotPath}'`);
			result = verify_godot_version(godotPath, "3");
			godotPath = result.godotPath;
			log.info(`Verification result: ${result.status}, version: "${result.version}"`);

			switch (result.status) {
				case "WRONG_VERSION": {
					const projectVersion = (await project_version_for(path.join(args.project, "project.godot"))) ?? "3.x";
					const message = `Cannot launch debug session: The current project uses Godot v${projectVersion}, but the specified Godot executable is v${result.version}`;
					log.warn(message);
					prompt_for_godot_executable(message, settingName);
					this.abort();
					return;
				}
				case "INVALID_EXE": {
					const message = `Cannot launch debug session: '${godotPath}' is not a valid Godot executable`;
					log.warn(message);
					prompt_for_godot_executable(message, settingName);
					this.abort();
					return;
				}
			}
		}

		let command = `"${godotPath}" --path "${args.project}"`;
		const address = args.address.replace("tcp://", "");
		command += ` --remote-debug "${address}:${args.port}"`;

		if (args.profiling) command += " --profiling";
		if (args.debug_collisions) command += " --debug-collisions";
		if (args.debug_paths) command += " --debug-paths";
		if (args.frame_delay) command += ` --frame-delay ${args.frame_delay}`;
		if (args.time_scale) command += ` --time-scale ${args.time_scale}`;
		if (args.fixed_fps) command += ` --fixed-fps ${args.fixed_fps}`;

		if (args.scene && args.scene !== "main") {
			log.info(`Custom scene argument provided: ${args.scene}`);
			let filename = args.scene;
			if (args.scene === "current") {
				let path = window.activeTextEditor?.document.fileName;
				if (path === undefined) {
					const message = "No active editor. Open a file to launch it.";
					log.warn(message);
					window.showErrorMessage(message, "Ok");
					this.abort();
					return;
				}
				if (path.endsWith(".gd")) {
					path = path.replace(".gd", ".tscn");
					if (!fs.existsSync(path)) {
						const message = `Can't find associated scene file for ${path}`;
						log.warn(message);
						window.showErrorMessage(message, "Ok");
						this.abort();
						return;
					}
				}
				filename = path;
			}
			if (args.scene === "pinned") {
				if (!pinnedScene) {
					const message = "No pinned scene found";
					log.warn(message);
					window.showErrorMessage(message, "Ok");
					this.abort();
					return;
				}
				let path = pinnedScene.fsPath;
				if (path.endsWith(".gd")) {
					path = path.replace(".gd", ".tscn");
					if (!fs.existsSync(path)) {
						const message = `Can't find associated scene file for ${path}`;
						log.warn(message);
						window.showErrorMessage(message, "Ok");
						this.abort();
						return;
					}
				}
				filename = path;
			}
			command += ` "${filename}"`;
		}

		command += this.session.debug_data.get_breakpoint_string();

		if (args.additional_options) {
			command += ` ${args.additional_options}`;
		}

		log.info(`Launching game process using command: '${command}'`);
		const debugProcess = subProcess("debug", command, godot_child_process_options(process.platform, { shell: true }));

		// The listeners keep the child process from blocking on a full pipe.
		debugProcess.stdout.on("data", () => {});
		debugProcess.stderr.on("data", () => {});
		debugProcess.on("close", () => {});
	}

	private stash?: Buffer;

	private on_data(buffer: Buffer) {
		const received = this.stash ? Buffer.concat([this.stash, buffer]) : buffer;
		this.stash = undefined;

		const buffers = split_buffers(received);
		for (const chunk of buffers) {
			const data = this.decoder.get_dataset(chunk)?.slice(1);
			if (data === undefined) {
				this.stash = Buffer.alloc(chunk.length);
				chunk.copy(this.stash);
				return;
			}
			this.parse_message(data);
		}
	}

	public async launch(args: LaunchRequestArguments) {
		log.info("Starting debug controller in 'launch' mode");

		this.server = net.createServer((socket) => {
			this.socket = socket;

			socket.on("data", this.on_data.bind(this));

			socket.on("close", () => {
				// log.debug("socket close");
				this.abort();
			});

			socket.on("end", () => {
				// log.debug("socket end");
				this.abort();
			});

			socket.on("error", () => {
				// log.debug("socket error");
				// this.session.sendEvent(new TerminatedEvent());
				// this.stop();
			});

			socket.on("drain", () => {
				// log.debug("socket drain");
				socket.resume();
				this.draining = false;
				this.send_buffer();
			});
		});

		if (args.port === -1) {
			args.port = await get_free_port();
		}

		this.server.listen(args.port, args.address);

		this.start_game(args);
	}

	public async attach(args: AttachRequestArguments) {
		log.info("Starting debug controller in 'attach' mode");

		this.server = net.createServer((socket) => {
			this.socket = socket;

			socket.on("data", this.on_data.bind(this));

			socket.on("close", () => {
				// log.debug("socket close");
				// this.session.sendEvent(new TerminatedEvent());
				// this.stop();
			});

			socket.on("end", () => {
				// log.debug("socket end");
				// this.session.sendEvent(new TerminatedEvent());
				// this.stop();
			});

			socket.on("error", () => {
				// log.error("socket error", error);
			});

			socket.on("drain", () => {
				// log.debug("socket drain");
				socket.resume();
				this.draining = false;
				this.send_buffer();
			});
		});

		this.server.listen(args.port, args.address);
	}

	private parse_message(dataset: GodotValue[]) {
		if (!this.currentCommand || this.currentCommand.complete) {
			this.currentCommand = new Command();
			const cmd = dataset.shift();
			this.currentCommand.command = typeof cmd === "string" ? cmd : "";
		}

		while (dataset && dataset.length > 0) {
			if (this.currentCommand.paramCount === -1) {
				const count = dataset.shift();
				this.currentCommand.paramCount = typeof count === "number" ? count : 0;
			} else {
				this.currentCommand.parameters.push(dataset.shift());
			}

			if (this.currentCommand.paramCount === this.currentCommand.parameters.length) {
				this.currentCommand.complete = true;
			}
		}

		if (this.currentCommand.complete) {
			socketLog.debug("rx:", [this.currentCommand.command, ...this.currentCommand.parameters]);
			this.handle_command(this.currentCommand);
		}
	}

	private async handle_command(command: Command) {
		switch (command.command) {
			case "debug_enter": {
				const rawReason = command.parameters[1];
				const reason = typeof rawReason === "string" ? rawReason : "";
				if (reason !== "Breakpoint") {
					this.set_exception(reason);
				} else {
					this.set_exception("");
				}
				this.request_stack_dump();
				break;
			}
			case "debug_exit":
				break;
			case "message:click_ctrl":
				// TODO: what is this?
				break;
			case "performance":
				// TODO: what is this?
				break;
			case "message:scene_tree": {
				const tree = parse_next_scene_node(command.parameters);
				this.session.sceneTree?.fill_tree(tree);
				break;
			}
			case "message:inspect_object": {
				const rawId = command.parameters[0];
				let id = typeof rawId === "bigint" ? rawId : BigInt(Number(rawId ?? 0));
				const className = typeof command.parameters[1] === "string" ? command.parameters[1] : "";
				const rawProperties = command.parameters[2];
				const properties = Array.isArray(rawProperties) ? rawProperties : [];

				// message:inspect_object returns the id as an unsigned 64 bit integer, but it is decoded as a signed 64 bit integer,
				// thus we need to convert it to its equivalent unsigned value here.
				if (id < 0) {
					id = id + BigInt(2) ** BigInt(64);
				}

				const rawObject = new RawObject(className);
				for (const prop of properties) {
					if (!Array.isArray(prop)) continue;
					const name = prop[0];
					if (typeof name === "string") rawObject.set(name, prop[5]);
				}
				const inspectedVariable = { name: "", value: rawObject };
				build_sub_values(inspectedVariable);
				if (this.session.inspect_callbacks.has(BigInt(id))) {
					const callback = this.session.inspect_callbacks.get(BigInt(id));
					callback?.(inspectedVariable.name, inspectedVariable);
					this.session.inspect_callbacks.delete(BigInt(id));
				}
				this.session.set_inspection(id, inspectedVariable);
				break;
			}
			case "stack_dump": {
				const frames: GodotStackFrame[] = command.parameters.map((frame, i) => ({
					id: i,
					file: as_string(frame_field(frame, "file")),
					function: as_string(frame_field(frame, "function")),
					line: as_number(frame_field(frame, "line")),
				}));
				this.trigger_breakpoint(frames);
				this.request_scene_tree();
				break;
			}
			case "stack_frame_vars": {
				this.do_stack_frame_vars(command.parameters);
				break;
			}
			case "output": {
				if (!this.didFirstOutput) {
					this.didFirstOutput = true;
					// this.request_scene_tree();
				}
				for (const output of command.parameters) {
					if (!Array.isArray(output)) continue;
					for (const line of as_string(output[0]).split("\n")) {
						debug.activeDebugConsole.appendLine(bbcodeParser.parse(line));
					}
				}
				break;
			}
			case "error": {
				if (!this.didFirstOutput) {
					this.didFirstOutput = true;
				}
				this.handle_error(command);
				break;
			}
		}
	}

	handle_error(command: Command) {
		const rawParams = command.parameters[0];
		const params = Array.isArray(rawParams) ? rawParams : [];
		const e = {
			hr: as_number(params[0]),
			min: as_number(params[1]),
			sec: as_number(params[2]),
			msec: as_number(params[3]),
			func: as_string(params[4]),
			file: as_string(params[5]),
			line: as_number(params[6]),
			cond: as_string(params[7]),
			msg: as_string(params[8]),
			warning: params[9] === true,
			stack: [] as { msg: string; extras: OutputExtras }[],
		};
		const stackCount = as_number(command.parameters[1]);
		for (let i = 0; i < stackCount; i += 3) {
			const file = as_string(command.parameters[i + 2]);
			const func = as_string(command.parameters[i + 3]);
			const line = as_number(command.parameters[i + 4]);
			const msg = `${file}:${line} @ ${func}()`;
			const uri = debug_source_uri(this.session.debug_data.projectPath, file);
			const extras = {
				source: { name: uri?.toString() ?? "" },
				line: line,
			};
			e.stack.push({ msg: msg, extras: extras });
		}

		const time = `${e.hr}:${e.min}:${e.sec}.${e.msec}`;
		const location = `${e.file}:${e.line} @ ${e.func}()`;
		const color = e.warning ? "yellow" : "red";
		const lang = e.file.startsWith("res://") ? "GDScript" : "C++";

		const uri = debug_source_uri(this.session.debug_data.projectPath, e.file);
		const extras: OutputExtras = {
			source: { name: uri?.toString() ?? "" },
			line: e.line,
			group: "startCollapsed",
		};
		if (e.msg) {
			this.stderr(`${ansi[color]}${time} | ${e.func}: ${e.msg}`, extras);
			this.stderr(`${ansi.dim.white}<${lang} Error> ${ansi.white}${e.cond}`);
		} else {
			this.stderr(`${ansi[color]}${time} | ${e.func}: ${e.cond}`, extras);
		}
		this.stderr(`${ansi.dim.white}<${lang} Source> ${ansi.white}${location}`);

		if (stackCount !== 0) {
			this.stderr(`${ansi.dim.white}<Stack Trace>`, { group: "start" });
			for (const frame of e.stack) {
				this.stderr(`${ansi.white}${frame.msg}`, frame.extras);
			}
			this.stderr("", { group: "end" });
		}
		this.stderr("", { group: "end" });
	}

	stdout(output = "", extra: OutputExtras = {}) {
		this.session.sendEvent({
			event: "output",
			body: {
				category: "stdout",
				output: output + ansi.reset,
				...extra,
			},
		} as DebugProtocol.OutputEvent);
	}

	stderr(output = "", extra: OutputExtras = {}) {
		this.session.sendEvent({
			event: "output",
			body: {
				category: "stderr",
				output: output + ansi.reset,
				...extra,
			},
		} as DebugProtocol.OutputEvent);
	}

	public abort() {
		log.info("Aborting debug controller");
		this.session.sendEvent(new TerminatedEvent());
		this.stop();
	}

	public stop() {
		log.info("Stopping debug controller");
		killSubProcesses("debug");

		this.socket?.destroy();
		this.server?.close((error) => {
			if (error) {
				log.error(error);
			}
			this.server?.unref();
			this.server = undefined;
		});
	}

	public trigger_breakpoint(stackFrames: GodotStackFrame[]) {
		let continueStepping = false;
		const stackCount = stackFrames.length;
		if (stackCount === 0) {
			// Engine code is being executed, no user stack trace
			this.session.debug_data.last_frames = [];
			this.session.sendEvent(new StoppedEvent("breakpoint", 0));
			return;
		}

		const file = this.session.debug_data.local_path(stackFrames[0].file);
		const line = stackFrames[0].line;

		if (this.steppingOut && file) {
			const breakpoint = this.session.debug_data.get_breakpoints(file).find((bp) => bp.line === line);
			if (!breakpoint) {
				if (this.session.debug_data.stack_count > 1) {
					continueStepping = this.session.debug_data.stack_count === stackCount;
				} else {
					const last = this.session.debug_data.last_frame;
					continueStepping = Boolean(
						last &&
							stackFrames[0].file === last.file &&
							stackFrames[0].function === last.function &&
							stackFrames[0].line >= last.line,
					);
				}
			}
		}

		this.session.debug_data.stack_count = stackCount;
		this.session.debug_data.last_frame = stackFrames[0];
		this.session.debug_data.last_frames = stackFrames;

		if (continueStepping) {
			this.next();
			return;
		}

		this.steppingOut = false;

		this.session.debug_data.stack_files = stackFrames.map((sf) => {
			return sf.file;
		});

		if (this.exception.length === 0) {
			this.session.sendEvent(new StoppedEvent("breakpoint", 0));
		} else {
			this.session.sendEvent(new StoppedEvent("exception", 0, this.exception));
		}
	}

	private send_command(command: string, parameters: GodotValue[] = []) {
		const commandArray: GodotValue[] = [command, ...parameters];
		socketLog.debug("tx:", commandArray);
		const buffer = this.encoder.encode_variant(commandArray);
		this.commandBuffer.push(buffer);
		this.send_buffer();
	}

	private send_buffer() {
		if (!this.socket) {
			return;
		}

		while (!this.draining && this.commandBufferIndex < this.commandBuffer.length) {
			const command = this.commandBuffer[this.commandBufferIndex++];
			this.draining = !this.socket.write(command);
		}
		if (this.commandBufferIndex === this.commandBuffer.length) {
			this.commandBuffer.length = 0;
			this.commandBufferIndex = 0;
		}
	}

	private do_stack_frame_vars(parameters: GodotValue[]) {
		const stackVars = new GodotStackVars();

		const localsRemaining = Number(parameters[0] ?? 0);
		const membersStart = 1 + localsRemaining * 2;
		const membersRemaining = Number(parameters[membersStart] ?? 0);
		const globalsStart = membersStart + 1 + membersRemaining * 2;
		const globalsRemaining = Number(parameters[globalsStart] ?? 0);

		const push_scope = (scope: GodotVariable[], count: number, start: number) => {
			let offset = start;
			for (let i = 0; i < count; i++) {
				const name = parameters[offset++];
				const value = parameters[offset++];
				if (typeof name === "string") scope.push({ name, value });
			}
		};
		push_scope(stackVars.locals, localsRemaining, 1);
		push_scope(stackVars.members, membersRemaining, membersStart + 1);
		push_scope(stackVars.globals, globalsRemaining, globalsStart + 1);

		// biome-ignore lint/complexity/noForEach: <custom forEach impl>
		stackVars.forEach((item) => build_sub_values(item));

		this.session.set_scopes(stackVars);
	}
}
