import * as fs from "node:fs";
import * as net from "node:net";
import * as path from "node:path";
import { StoppedEvent, TerminatedEvent } from "@vscode/debugadapter";
import { DebugProtocol } from "@vscode/debugprotocol";
import BBCodeToAnsi from "bbcode-to-ansi";
import { debug, window } from "vscode";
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
import { GodotStackFrame, type GodotValue, GodotVariable } from "../debug_runtime";
import { AttachRequestArguments, LaunchRequestArguments, pinnedScene } from "../debugger";
import { GodotDebugSession } from "./debug_session";
import { get_sub_values, parse_next_scene_node, split_buffers } from "./helpers";
import { VariablesManager } from "./variables/variables_manager";
import { DecodedVariant, VariantDecoder } from "./variables/variant_decoder";
import { VariantEncoder } from "./variables/variant_encoder";
import { ObjectId, RawObject } from "./variables/variants";

const log = createLogger("debugger.controller", { output: "Godot Debugger" });
const socketLog = createLogger("debugger.socket");
//initialize bbcodeParser and set default output color to grey
const bbcodeParser = new BBCodeToAnsi("\u001b[38;2;211;211;211m");

/** Extra fields merged into a debugger output event body. */
interface OutputExtras {
	source?: { name: string };
	line?: GodotValue;
	group?: "start" | "startCollapsed" | "end";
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

class Command {
	public command = "";
	public paramCount = -1;
	public parameters: DecodedVariant[] = [];
	public complete = false;
	public threadId = 0;
}

class GodotPartialStackVars {
	Locals: GodotVariable[] = [];
	Members: GodotVariable[] = [];
	Globals: GodotVariable[] = [];
	public remaining = 0;

	constructor(public stack_frame_id: number) {}

	public reset(remaining: number) {
		this.remaining = remaining;
		this.Locals = [];
		this.Members = [];
		this.Globals = [];
	}

	public append(
		name: string,
		godotScopeIndex: 0 | 1 | 2,
		type: number,
		value: DecodedVariant,
		sub_values?: GodotVariable[],
	) {
		const scope = [this.Locals, this.Members, this.Globals][godotScopeIndex];
		// const objectId = value instanceof ObjectId ? value : undefined; // won't work, unless the value is re-created through new ObjectId(godot_id)
		const godot_id = type === 24 && value instanceof ObjectId ? value.id : undefined;
		scope.push({ id: godot_id, name, value, type, sub_values } as GodotVariable);
		this.remaining--;
	}
}

export class ServerController {
	private commandBuffer: Buffer[] = [];
	private commandBufferIndex = 0;
	private encoder = new VariantEncoder();
	private decoder = new VariantDecoder();
	private draining = false;
	private exception = "";
	private threadId = 0;
	private server?: net.Server;
	private socket?: net.Socket;
	private steppingOut = false;
	private didFirstOutput = false;
	private partialStackVars?: GodotPartialStackVars;
	/** Major and point are reported by the development server; only minor gates behaviour. */
	public projectVersionMajor = 0;
	private projectVersionMinor = 0;
	public projectVersionPoint = 0;

	public constructor(public session: GodotDebugSession) {}

	public setProjectVersion(projectVersion: string) {
		const versionParts = projectVersion.split(".").map(Number);
		this.projectVersionMajor = versionParts[0] || 0;
		this.projectVersionMinor = versionParts[1] || 0;
		this.projectVersionPoint = versionParts[2] || 0;
	}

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
		this.send_command("scene:inspect_object", [object_id]);
	}

	public request_scene_tree() {
		this.send_command("scene:request_scene_tree");
	}

	public request_stack_dump() {
		this.send_command("get_stack_dump");
	}

	public request_stack_frame_vars(stack_frame_id: number) {
		if (this.partialStackVars !== undefined) {
			log.warn(
				`Partial stack frames have been requested, while existing request hasn't been completed yet.Remaining stack_frames: ${this.partialStackVars.remaining} Current stack_frame_id: ${this.partialStackVars.stack_frame_id} Requested stack_frame_id: ${stack_frame_id}`,
			);
		}
		this.partialStackVars = new GodotPartialStackVars(stack_frame_id);
		this.send_command("get_stack_frame_vars", [stack_frame_id]);
	}

	public set_object_property(objectId: bigint, label: string, newParsedValue: GodotValue) {
		this.send_command("scene:set_object_property", [objectId, label, newParsedValue]);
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
			result = verify_godot_version(args.editor_path, "4");
			godotPath = result.godotPath;
			log.info(`Verification result: ${result.status}, version: "${result.version}"`);

			switch (result.status) {
				case "WRONG_VERSION": {
					const projectVersion = (await project_version_for(path.join(args.project, "project.godot"))) ?? "4.x";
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
			log.info("Using 'editorPath.godot4' from settings");

			const settingName = "editorPath.godot4";
			godotPath = get_configuration(settingName, "godot");

			log.info(`Verifying version of '${godotPath}'`);
			result = verify_godot_version(godotPath, "4");
			godotPath = result.godotPath;
			log.info(`Verification result: ${result.status}, version: "${result.version}"`);

			switch (result.status) {
				case "WRONG_VERSION": {
					const projectVersion = (await project_version_for(path.join(args.project, "project.godot"))) ?? "4.x";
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

		this.setProjectVersion(result.version || "");

		let command = `"${godotPath}" --path "${args.project}"`;
		const address = args.address.replace("tcp://", "");
		command += ` --remote-debug "tcp://${address}:${args.port}"`;

		if (args.profiling) command += " --profiling";
		if (args.single_threaded_scene) command += " --single-threaded-scene";
		if (args.debug_collisions) command += " --debug-collisions";
		if (args.debug_paths) command += " --debug-paths";
		if (args.debug_navigation) command += " --debug-navigation";
		if (args.debug_avoidance) command += " --debug-avoidance";
		if (args.debug_stringnames) command += " --debug-stringnames";
		if (args.frame_delay) command += ` --frame-delay ${args.frame_delay}`;
		if (args.time_scale) command += ` --time-scale ${args.time_scale}`;
		if (args.disable_vsync) command += " --disable-vsync";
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

			socketLog.debug("rx:", data[0]);
			const command = this.parse_message(data[0] as DecodedVariant[]);
			this.handle_command(command);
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

	private parse_message(dataset: DecodedVariant[]) {
		const command = new Command();
		let i = 0;
		command.command = dataset[i++] as string;
		if (this.projectVersionMinor >= 2) {
			command.threadId = dataset[i++] as number;
		}
		command.parameters = dataset[i++] as DecodedVariant[];
		return command;
	}

	private async handle_command(command: Command) {
		switch (command.command) {
			case "debug_enter": {
				const reason: string = command.parameters[1] as string;
				if (reason !== "Breakpoint") {
					this.set_exception(reason);
				} else {
					this.set_exception("");
				}
				this.request_stack_dump();
				this.request_scene_tree();
				// variables_manager should be recreated for each "debug_enter"
				this.session.variables_manager = new VariablesManager(this);
				break;
			}
			case "debug_exit":
				this.session.variables_manager = undefined;
				break;
			case "message:click_ctrl":
				// TODO: what is this?
				break;
			case "performance:profile_frame":
				// TODO: what is this?
				break;
			case "set_pid":
				this.threadId = command.threadId;
				break;
			case "scene:scene_tree": {
				const tree = parse_next_scene_node(command.parameters);
				this.session.sceneTree?.fill_tree(tree);
				break;
			}
			case "scene:inspect_object": {
				if (this.session.variables_manager === undefined) {
					log.error(
						"Unexpected 'scene:inspect_object' received. Should be inside 'debug_enter' / 'debug_exit'.",
					);
					return;
				}
				let godot_id = BigInt(command.parameters[0] as number);
				const className: string = command.parameters[1] as string;
				const properties = command.parameters[2] as [string, string, number, string, number, DecodedVariant][];

				// message:inspect_object returns the id as an unsigned 64 bit integer, but it is decoded as a signed 64 bit integer,
				// thus we need to convert it to its equivalent unsigned value here.
				if (godot_id < 0) {
					godot_id = godot_id + BigInt(2) ** BigInt(64);
				}

				// SceneDebuggerProperty is Pair<PropertyInfo, Variant>
				// PropertyInfo:
				// 	Variant::Type type = Variant::NIL;
				// 	String name; 															// prop[0]
				// 	StringName class_name; // For classes
				// 	PropertyHint hint = PROPERTY_HINT_NONE;
				// 	String hint_string;
				// 	uint32_t usage = PROPERTY_USAGE_DEFAULT;  // propp[4]
				// Variant:
				// 	Variant value; 														// prop[5]
				const rawObject = new RawObject(className);
				let category = "";
				for (const prop of properties) {
					const [name, , , , usage, value]: [string, string, number, string, number, DecodedVariant] = prop;
					if (usage === 128) {
						category = name;
						continue; // not a variable - just a category grouping element for UI for subsequent items
					}
					let var_name: string;
					if (category !== "") {
						var_name = `${category}/${name}`;
					} else {
						if (name.startsWith("Members/")) {
							var_name = name.slice("Members/".length);
						} else if (name.startsWith("Constants/")) {
							var_name = name.slice("Constants/".length);
						} else if (name.includes("/")) {
							var_name = name;
						} else {
							// extra check for potential override values:
							log.error(
								`Unknown property name: '${name}'. Expected it to start with "Members/" or "Constants/" or contain "/"`,
							);
							var_name = name;
						}
					}

					rawObject.set(var_name, value);
				}
				const sub_values = await get_sub_values(rawObject, this.session.variables_manager);

				// race condition here:
				// 0. DebuggerStop1 happens
				// 1. the DA may have sent the "inspect_object" message
				// 2. the vscode hit "continue"
				// 3. new breakpoint hit, DebuggerStop2 happens
				// 4. the godot server will return response for `1.` with "scene:inspect_object"
				// at this moment there is no way to tell if "scene:inspect_object" is for DebuggerStop1 or DebuggerStop2
				try {
					this.session.variables_manager?.resolve_variable(godot_id, className, sub_values);
				} catch (error) {
					log.error("Race condition error error in scene:inspect_object", error);
				}
				break;
			}
			case "stack_dump": {
				const frames: GodotStackFrame[] = [];

				for (let i = 1; i < command.parameters.length; i += 3) {
					frames.push({
						id: frames.length,
						file: command.parameters[i + 0] as string,
						line: command.parameters[i + 1] as number,
						function: command.parameters[i + 2] as string,
					});
				}

				this.trigger_breakpoint(frames);
				this.request_scene_tree();
				break;
			}
			case "stack_frame_vars": {
				/** first response to {@link request_stack_frame_vars} */
				if (this.partialStackVars === undefined) {
					log.warn("'stack_frame_vars' was received but `partialStackVars` is not initialized");
					break;
				}
				const remaining = command.parameters[0] as number;
				// init this.partialStackVars, which will be filled with "stack_frame_var" responses data
				this.partialStackVars.reset(remaining);
				break;
			}
			case "stack_frame_var": {
				if (this.partialStackVars === undefined) {
					log.error("Unexpected 'stack_frame_var' received. Should have received 'stack_frame_vars' first.");
					return;
				}
				if (this.session.variables_manager === undefined) {
					log.error("Unexpected 'stack_frame_var' received. Should be inside 'debug_enter' / 'debug_exit'.");
					return;
				}
				if (typeof command.parameters[0] !== "string") {
					log.error(
						`Unexpected parameter type for 'stack_frame_var'. Expected string for name, got ${typeof command.parameters[0]}`,
					);
					return;
				}
				if (
					typeof command.parameters[1] !== "number" ||
					(command.parameters[1] !== 0 && command.parameters[1] !== 1 && command.parameters[1] !== 2)
				) {
					log.error(
						`Unexpected parameter type for 'stack_frame_var'. Expected number for scope, got ${typeof command.parameters[1]}`,
					);
					return;
				}
				if (typeof command.parameters[2] !== "number") {
					log.error(
						`Unexpected parameter type for 'stack_frame_var'. Expected number for type, got ${typeof command.parameters[2]}`,
					);
					return;
				}
				const name: string = command.parameters[0];
				const scope: 0 | 1 | 2 = command.parameters[1]; // 0 = locals, 1 = members, 2 = globals
				const type: number = command.parameters[2];
				const value = command.parameters[3];
				const subValues: GodotVariable[] = await get_sub_values(value, this.session.variables_manager);
				this.partialStackVars.append(name, scope, type, value, subValues);

				if (this.partialStackVars.remaining === 0) {
					const stackVars = this.partialStackVars;
					this.partialStackVars = undefined;
					log.info("All partial 'stack_frame_var' are received.");
					// godot server doesn't send the frame_id for the stack_vars, assume the remembered stack_frame_id:
					const frame_id = BigInt(stackVars.stack_frame_id);
					const local_scopes_godot_id = -frame_id * 3n - 1n;
					const member_scopes_godot_id = -frame_id * 3n - 2n;
					const global_scopes_godot_id = -frame_id * 3n - 3n;

					this.session.variables_manager.resolve_variable(local_scopes_godot_id, "Locals", stackVars.Locals);
					this.session.variables_manager.resolve_variable(
						member_scopes_godot_id,
						"Members",
						stackVars.Members,
					);
					this.session.variables_manager.resolve_variable(
						global_scopes_godot_id,
						"Globals",
						stackVars.Globals,
					);
				}
				break;
			}
			case "output": {
				if (!this.didFirstOutput) {
					this.didFirstOutput = true;
					// this.request_scene_tree();
				}
				const console = debug.activeDebugConsole;
				const params = command.parameters[0] as DecodedVariant[];
				for (const output of params) {
					for (const line of ((output as string) || "").split("\n")) {
						console.appendLine(bbcodeParser.parse(line));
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
		const params = command.parameters;
		const e = {
			hr: as_number(params[0]),
			min: as_number(params[1]),
			sec: as_number(params[2]),
			msec: as_number(params[3]),
			file: as_string(params[4]),
			func: as_string(params[5]),
			line: as_number(params[6]),
			error: as_string(params[7]),
			desc: as_string(params[8]),
			warning: params[9] === true,
			stack: [] as { msg: string; extras: OutputExtras }[],
		};
		const stackCount = as_number(params[10]);
		for (let i = 0; i < stackCount; i += 3) {
			const file = as_string(params[11 + i]);
			const func = as_string(params[12 + i]);
			const line = as_number(params[13 + i]);
			const msg = `${file.slice("res://".length)}:${line} @ ${func}()`;
			const uri = debug_source_uri(this.session.debug_data.projectPath, file);
			const extras: OutputExtras = {
				source: { name: uri?.toString() ?? "" },
				line: line,
			};
			e.stack.push({ msg: msg, extras: extras });
		}

		const time = `${e.hr}:${e.min}:${e.sec}.${e.msec}`;
		let file = e.file;
		if (file.startsWith("res://")) {
			file = file.slice("res://".length);
		}
		const location = `${file}:${e.line}`;
		const color = e.warning ? "yellow" : "red";
		const lang = e.file.startsWith("res://") ? "GDScript" : "C++";

		const uri = debug_source_uri(this.session.debug_data.projectPath, e.file);
		const extras = {
			source: { name: uri?.toString() ?? "" },
			line: e.line,
			group: "startCollapsed",
		};
		if (e.desc) {
			this.stderr(`${ansi[color]}${time} | ${e.desc}`, extras);
			this.stderr(`${ansi.dim.white}<${lang} Error> ${ansi.white}${e.error}`);
		} else {
			this.stderr(`${ansi[color]}${time} | ${e.error}`, extras);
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

	stdout(output = "", extra = {}) {
		this.session.sendEvent({
			event: "output",
			body: {
				category: "stdout",
				output: output + ansi.reset,
				...extra,
			},
		} as DebugProtocol.OutputEvent);
	}

	stderr(output = "", extra = {}) {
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

	private send_command(command: string, parameters?: GodotValue[]) {
		const commandArray: GodotValue[] = [command];
		if (this.projectVersionMinor >= 2) {
			commandArray.push(this.threadId);
		}
		commandArray.push(parameters ?? []);
		socketLog.debug("tx:", commandArray, commandArray[2]);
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
}
