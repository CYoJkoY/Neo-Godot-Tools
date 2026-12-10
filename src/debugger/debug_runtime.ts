import * as path from "node:path";
import type { DebugProtocol } from "@vscode/debugprotocol";
import { debug_source_uri } from "../utils/godot_utils";
import { SceneTreeProvider } from "./scene_tree_provider";

/** A stack frame source: `res://` maps into the project, engine paths stay absolute. */
export function debug_source(project: string, file: string): DebugProtocol.Source {
	const uri = debug_source_uri(project, file);
	return { name: file, path: uri?.fsPath };
}

export interface GodotBreakpoint {
	file: string;
	id: number;
	line: number;
}

export interface GodotStackFrame {
	file: string;
	function: string;
	id: number;
	line: number;
}

export class GodotStackVars {
	public remaining = 0;

	constructor(
		public locals: GodotVariable[] = [],
		public members: GodotVariable[] = [],
		public globals: GodotVariable[] = [],
	) {}

	public reset(count = 0) {
		this.locals = [];
		this.members = [];
		this.globals = [];
		this.remaining = count;
	}

	public forEach(callbackfn: (value: GodotVariable, index: number, array: GodotVariable[]) => void) {
		this.locals.forEach(callbackfn);
		this.members.forEach(callbackfn);
		this.globals.forEach(callbackfn);
	}
}

/**
 * A value as it travels between the debug adapter and the debugger UI: a
 * decoded variant, a collection of them, or a plain JSON-ish value from the
 * wire. Every consumer narrows before use.
 */
export type GodotValue =
	| undefined
	| null
	| string
	| number
	| bigint
	| boolean
	| GodotValue[]
	| GodotVariable[]
	| GodotVariable
	| Map<GodotValue, GodotValue>
	| { [key: string]: GodotValue }
	| GDObject;

export interface GodotVariable {
	name: string;
	scope_path?: string;
	sub_values?: GodotVariable[];
	value: GodotValue;
	type?: number;
	id?: bigint;
}

/** Narrows a value to one of the decoded variants that can render itself. */
export function is_gd_object(value: GodotValue): value is GDObject {
	return (
		typeof value === "object" &&
		value !== null &&
		"stringify_value" in value &&
		"sub_values" in value &&
		"type_name" in value
	);
}

export interface GDObject {
	stringify_value(): string;
	sub_values(): GodotVariable[];
	type_name(): string;
}

export class RawObject extends Map<string, GodotValue> {
	constructor(public class_name: string) {
		super();
	}
}

export class ObjectId implements GDObject {
	constructor(public id: bigint) {}

	public stringify_value(): string {
		return `<${this.id}>`;
	}

	public sub_values(): GodotVariable[] {
		return [{ name: "id", value: this.id }];
	}

	public type_name(): string {
		return "Object";
	}
}

/** The parts of a debug session that the runtime data needs. */
export interface DebugSessionController {
	controller: {
		set_breakpoint(file: string, line: number): void;
		remove_breakpoint(file: string, line: number): void;
	};
}

export class GodotDebugData {
	private breakpoint_id = 0;
	private breakpoints: Map<string, GodotBreakpoint[]> = new Map();

	/** Top frame of the last stack trace, `undefined` until the first stop. */
	public last_frame?: GodotStackFrame;
	public last_frames: GodotStackFrame[] = [];
	public projectPath = "";
	public scene_tree?: SceneTreeProvider;
	public stack_count = 0;
	public stack_files: string[] = [];

	public constructor(public session: DebugSessionController) {}

	public set_breakpoint(path_to: string, line: number) {
		const bp = {
			file: path_to.replace(/\\/g, "/"),
			line: line,
			id: this.breakpoint_id++,
		};

		let bps: GodotBreakpoint[] | undefined = this.breakpoints.get(bp.file);
		if (!bps) {
			bps = [];
			this.breakpoints.set(bp.file, bps);
		}

		bps.push(bp);

		const out_file = this.get_breakpoint_path(bp.file);
		if (out_file) {
			this.session?.controller.set_breakpoint(out_file, line);
		}
	}

	public remove_breakpoint(pathTo: string, line: number) {
		const normalizedPath = pathTo.replace(/\\/g, "/");
		const bps = this.breakpoints.get(normalizedPath);

		if (bps) {
			const index = bps.findIndex((bp) => {
				return bp.line === line;
			});
			if (index !== -1) {
				const bp = bps[index];
				bps.splice(index, 1);
				this.breakpoints.set(normalizedPath, bps);
				const file = this.get_breakpoint_path(bp.file);
				if (file) {
					this.session?.controller.remove_breakpoint(file, bp.line);
				}
			}
		}
	}

	public get_all_breakpoints(): GodotBreakpoint[] {
		const output: GodotBreakpoint[] = [];
		for (const bp_array of Array.from(this.breakpoints.values())) {
			output.push(...bp_array);
		}
		return output;
	}

	public get_breakpoints(path: string) {
		return this.breakpoints.get(path.replace(/\\/g, "/")) || [];
	}

	public get_breakpoint_string() {
		const locations = this.get_all_breakpoints().flatMap((breakpoint) => {
			const resource = this.get_breakpoint_path(breakpoint.file);
			return resource ? [`${resource}:${breakpoint.line}`] : [];
		});
		return locations.length === 0 ? "" : ` --breakpoints "${locations.join(",")}"`;
	}

	public get_breakpoint_path(file: string) {
		if (this.projectPath === "") return undefined;
		const relativePath = path.relative(this.projectPath, file).replace(/\\/g, "/");
		if (relativePath.length !== 0 && relativePath !== ".." && !relativePath.startsWith("../") && !path.isAbsolute(relativePath)) {
			return `res://${relativePath}`;
		}
		return undefined;
	}

	/** The local file behind an engine-reported path, or `undefined` when it has none. */
	public local_path(file: string): string | undefined {
		return debug_source_uri(this.projectPath, file)?.fsPath;
	}
}
