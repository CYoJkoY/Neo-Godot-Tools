import { execFileSync } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as vscode from "vscode";
import { createLruCache } from "./lru_cache";

export function get_editor_data_dir(): string {
	// Godot 4 keeps editor settings under the platform's config directory:
	// APPDATA on Windows, Application Support on macOS, XDG_CONFIG_HOME on Linux.
	if (process.platform === "darwin") {
		const home = process.env["HOME"] ?? os.homedir();
		return path.join(home, "Library", "Application Support", "Godot");
	}
	if (process.platform === "win32") {
		const appdata = process.env["APPDATA"] ?? path.join(os.homedir(), "AppData", "Roaming");
		return path.join(appdata, "Godot");
	}
	const configHome = process.env["XDG_CONFIG_HOME"] || path.join(os.homedir(), ".config");
	// Godot 4 lowercases its directory name ("godot"); Linux paths are case sensitive.
	return path.join(configHome, "godot");
}

/** Resolved once per session: the project file and the directory holding it. */
interface ProjectLocation {
	file?: string;
	dir?: string;
}

const projectLocation: ProjectLocation = {};

const is_file = (target: string): boolean => fs.existsSync(target) && fs.statSync(target).isFile();

/** The workspace's `project.godot`: the only match, else the top-most one. */
const locate_workspace_project = async (): Promise<string | undefined> => {
	const files = await vscode.workspace.findFiles("**/project.godot", null);
	if (!files.length) return undefined;
	const best = files.reduce((a, b) => (a.fsPath.length <= b.fsPath.length ? a : b));
	return is_file(best.fsPath) ? best.fsPath : undefined;
};

export async function get_project_dir(): Promise<string | undefined> {
	if (projectLocation.dir && projectLocation.file) {
		return projectLocation.dir;
	}

	const file = await locate_project_file();
	if (!file) return undefined;
	const dir = path.dirname(file);
	// Windows drive letters are reported lowercase by `path.dirname`.
	const normalized = os.platform() === "win32" ? dir.charAt(0).toUpperCase() + dir.slice(1) : dir;
	projectLocation.file = file;
	projectLocation.dir = normalized;
	return normalized;
}

/** Resolution order: the workspace, then walking up from its first folder. */
async function locate_project_file(): Promise<string | undefined> {
	if (vscode.workspace.workspaceFolders === undefined) return undefined;
	const workspace = await locate_workspace_project();
	if (workspace) return workspace;
	const [first] = vscode.workspace.workspaceFolders;
	return first ? (find_project_file(first.uri.fsPath) ?? undefined) : undefined;
}

export async function get_project_file(): Promise<string | undefined> {
	if (projectLocation.dir === undefined || projectLocation.file === undefined) {
		await get_project_dir();
	}
	return projectLocation.file;
}

const projectVersionCache = new Map<string, string>();

/**
 * Reads `config/features` from `project.godot`. Only a 4.x entry counts: Godot 3
 * projects either have no such line or name the branch, and the version is used
 * to pick the debugger and the editor executable, not for display.
 */
const detect_project_version = (text: string): string => {
	const features = text.match(/config\/features=PackedStringArray\((.*)\)/)?.[0];
	return features?.match(/"([0-9]+\.[0-9]+)"/)?.[1] ?? "3.x";
};

export async function get_project_version(): Promise<string | undefined> {
	const file = await get_project_file();
	if (file === undefined) return undefined;
	return await read_project_version(file);
}

/** Reads (and caches) the version of the project that owns `filePath`. */
export async function project_version_for(filePath: string): Promise<string | undefined> {
	const file = find_project_file(filePath);
	if (file === null) return undefined;
	return await read_project_version(file);
}

async function read_project_version(file: string): Promise<string> {
	const cached = projectVersionCache.get(file);
	if (cached) return cached;

	const text = (await vscode.workspace.openTextDocument(vscode.Uri.file(file))).getText();
	const version = detect_project_version(text);
	projectVersionCache.set(file, version);
	return version;
}

/** The `depth` parent directories of `start`, closest first, root last. */
const parent_directories = (start: string, depth: number): readonly string[] => {
	const parent = path.dirname(start);
	if (parent === start || depth <= 0) return [];
	return [parent, ...parent_directories(parent, depth - 1)];
};

/**
 * `depth + directory -> owning project.godot`. Parsing a scene resolves one
 * `res://` path per scripted node from the same scene directory, and every walk
 * costs a `stat` per parent, so the repeated lookups are memoized. The short TTL
 * still picks up a project that appears or disappears while the editor runs.
 */
const projectFileCache = createLruCache<string, string | null>({ capacity: 256, ttlMs: 5_000 });

const projectCacheKey = (directory: string, depth: number): string => `${depth}\u0000${directory}`;

export function find_project_file(start: string, depth = 20): string | null {
	if (start === ".") {
		return is_file("project.godot") ? "project.godot" : null;
	}
	const directory = path.dirname(start);
	const key = projectCacheKey(directory, depth);
	const cached = projectFileCache.get(key);
	if (cached !== undefined) return cached;
	const found = parent_directories(start, depth + 1).find((parent) =>
		is_file(path.join(parent, "project.godot")),
	);
	const file = found ? path.join(found, "project.godot") : null;
	projectFileCache.set(key, file);
	return file;
}

/**
 * Directory of the project that owns `filePath`: the nearest `project.godot`
 * above it, else the VS Code workspace folder it belongs to.
 *
 * A scene inside a nested Godot project must not resolve `res://` against the
 * workspace root, which is an ancestor directory in a multi-project workspace.
 */
export function project_dir_for(filePath: string): string | undefined {
	const projectFile = find_project_file(filePath);
	if (projectFile) return path.dirname(projectFile);
	return vscode.workspace.getWorkspaceFolder(vscode.Uri.file(filePath))?.uri.fsPath;
}

/**
 * Project root for a directory a user configured (debugger `project` or a
 * workspace folder): the nearest project.godot at or above it, else the
 * directory itself. Unlike `project_dir_for`, a directory outside any project
 * never resolves to an unrelated workspace folder.
 */
export function project_root_for(directory: string): string {
	const projectFile = find_project_file(path.join(directory, "project.godot"));
	return projectFile ? path.dirname(projectFile) : directory;
}

/**
 * Maps a `res://` path onto a file inside the project that owns `filePath`.
 *
 * Godot treats `res://` as the project root, so `res://../outside.gd` is not a
 * resource of this project: it resolves to `undefined` instead of escaping.
 */
export function resolve_resource_file(filePath: string, resourcePath: string): string | undefined {
	if (!resourcePath.startsWith("res://")) return undefined;
	const directory = project_dir_for(filePath);
	if (directory === undefined) return undefined;
	const resolved = path.resolve(directory, resourcePath.slice("res://".length));
	const relative = path.relative(directory, resolved);
	if (relative === "" || relative === ".." || relative.startsWith(`..${path.sep}`)) return undefined;
	if (path.isAbsolute(relative)) return undefined;
	return resolved;
}

/** Converts `target` into its `res://` form, or `undefined` when it is outside the owning project. */
export function project_resource_path(filePath: string, target: string): string | undefined {
	const directory = project_dir_for(filePath);
	if (directory === undefined) return undefined;
	const relative = path.relative(directory, target);
	if (relative.length === 0 || relative === ".." || relative.startsWith(`..${path.sep}`)) return undefined;
	if (path.isAbsolute(relative)) return undefined;
	return `res://${relative.split(path.sep).join("/")}`;
}

export async function convert_resource_path_to_uri(resPath: string): Promise<vscode.Uri> {
	const dir = await get_project_dir();
	if (!dir) {
		throw new Error("Cannot convert resource path to uri: Could not find project directory");
	}
	return vscode.Uri.joinPath(vscode.Uri.file(dir), resPath.substring("res://".length));
}

/**
 * Resolves `res://` against a known project directory, refusing paths that
 * escape it. Debug sessions can target a project other than the workspace's,
 * so they cannot use the workspace-scoped `convert_resource_path_to_uri`.
 */
export function resource_path_to_uri(projectDir: string | undefined, resPath: string): vscode.Uri | undefined {
	if (!projectDir || !resPath.startsWith("res://")) return undefined;
	const resolved = path.resolve(projectDir, resPath.slice("res://".length));
	const relative = path.relative(projectDir, resolved);
	if (relative === "" || relative === ".." || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) {
		return undefined;
	}
	return vscode.Uri.file(resolved);
}

/**
 * File uri for a debugger-reported source path: `res://` maps into the session
 * project and absolute paths are kept. A relative engine path (for example
 * `core/object.cpp`) has no local file, so it yields `undefined` instead of a
 * bogus file inside the game project.
 */
export function debug_source_uri(projectDir: string | undefined, file: string): vscode.Uri | undefined {
	if (file.length === 0) return undefined;
	if (file.startsWith("res://")) return resource_path_to_uri(projectDir, file);
	if (path.isAbsolute(file)) return vscode.Uri.file(file);
	return undefined;
}

export async function convert_uri_to_resource_path(uri: vscode.Uri): Promise<string> {
	const dir = await get_project_dir();
	if (!dir) {
		throw new Error("Cannot convert uri to resource path: Could not find project directory");
	}
	const relative_path = path.normalize(path.relative(dir, uri.fsPath)).split(path.sep).join(path.posix.sep);
	return `res://${relative_path}`;
}

const uidCache = createLruCache<string, vscode.Uri | null>({ capacity: 256 });

/** A cached uid is only usable while the file it points at still exists. */
const cached_uid_uri = (uid: string): vscode.Uri | undefined => {
	const uri = uidCache.get(uid);
	if (uri && fs.existsSync(uri.fsPath)) return uri;
	if (uri) uidCache.delete(uid);
	return undefined;
};

/** Reads every `*.uid` file and caches the resource each one points at. */
async function scan_uid_files(): Promise<ReadonlyMap<string, vscode.Uri>> {
	const files = await vscode.workspace.findFiles("**/*.uid", null);
	const entries = await Promise.all(
		files.map(async (file): Promise<readonly [string, vscode.Uri] | undefined> => {
			const text = (await vscode.workspace.openTextDocument(file)).getText();
			const uid = text.match(/uid:\/\/([0-9a-z]*)/)?.[0];
			if (!uid) return undefined;
			const target = file.fsPath.slice(0, -".uid".length);
			if (!fs.existsSync(target)) return undefined;
			const uri = vscode.Uri.file(target);
			uidCache.set(uid, uri);
			return [uid, uri];
		}),
	);
	return new Map(entries.filter((entry) => entry !== undefined));
}

export async function convert_uids_to_uris(uids: readonly string[]): Promise<Map<string, vscode.Uri>> {
	const requested = uids.filter((uid) => uid.startsWith("uid://"));
	const resolved = new Map(
		requested.flatMap((uid): readonly (readonly [string, vscode.Uri])[] => {
			const uri = cached_uid_uri(uid);
			return uri ? [[uid, uri]] : [];
		}),
	);
	const missing = requested.filter((uid) => !resolved.has(uid));
	if (!missing.length) return resolved;

	const scanned = await scan_uid_files();
	return new Map(
		missing.flatMap((uid): readonly (readonly [string, vscode.Uri])[] => {
			const uri = scanned.get(uid);
			return uri ? [[uid, uri]] : [];
		}),
	);
}

export async function convert_uid_to_uri(uid: string): Promise<vscode.Uri | undefined> {
	const uris = await convert_uids_to_uris([uid]);
	return uris.get(uid);
}

export type VERIFY_STATUS = "SUCCESS" | "WRONG_VERSION" | "INVALID_EXE";
export type VERIFY_RESULT = {
	status: VERIFY_STATUS;
	godotPath: string;
	version?: string;
};

function resolve_windows_executable(target: string): string | undefined {
	if (process.platform !== "win32" || path.isAbsolute(target)) {
		return target;
	}

	try {
		const output = execFileSync("where.exe", [target], {
			encoding: "utf8",
			windowsHide: true,
		}).trim();
		const candidates = output
			.split(/\r?\n/)
			.map((candidate) => candidate.trim())
			.filter((candidate) => candidate.toLowerCase().endsWith(".exe"));
		return candidates.find((candidate) => fs.existsSync(candidate));
	} catch {
		return undefined;
	}
}

/** `undefined` when the executable cannot be run at all. */
function read_executable_version(target: string): string | undefined {
	try {
		return execFileSync(target, ["--version"], { encoding: "utf8", windowsHide: true }).trim();
	} catch {
		return undefined;
	}
}

const against_workspace = (target: string): string =>
	path.resolve(vscode.workspace.workspaceFolders?.[0]?.uri.fsPath ?? "", target);

export function verify_godot_version(godotPath: string, expectedVersion: "3" | "4" | string): VERIFY_RESULT {
	const cleaned = clean_godot_path(godotPath);
	const target = resolve_windows_executable(cleaned) ?? cleaned;
	// A relative path is tried against the workspace when it is not on PATH.
	const fallback = path.isAbsolute(target) ? target : against_workspace(target);
	// PATH resolution is the normal case for a bare name such as `godot`; only use
	// the workspace-relative path when that executable could not be run at all.
	const primaryOutput = read_executable_version(target);
	const resolved = primaryOutput === undefined ? fallback : target;
	const output = primaryOutput ?? (fallback === target ? undefined : read_executable_version(fallback));
	if (output === undefined) {
		return { status: "INVALID_EXE", godotPath: resolved };
	}

	const match = output.match(/^(([34])\.([0-9]+)(?:\.[0-9]+)?)/m);
	if (!match) {
		return { status: "INVALID_EXE", godotPath: resolved };
	}
	return match[2] === expectedVersion
		? { status: "SUCCESS", godotPath: resolved, version: match[1] }
		: { status: "WRONG_VERSION", godotPath: resolved, version: match[1] };
}

export function clean_godot_path(godotPath: string): string {
	const unquoted = expand_environment_references(godotPath).replace(/^["']/, "").replace(/["']$/, "").trim();
	const home = os.homedir();
	const expanded = expand_home_directory(unquoted, home);
	if (os.platform() !== "darwin" || !expanded.toLowerCase().endsWith(".app")) return expanded;
	const bundle = expanded.replace(/[\\/]+$/, "");
	return macOS_bundle_executable(bundle) ?? path.join(bundle, "Contents", "MacOS", "Godot");
}

/** Replaces a leading `~` with the home directory, keeping the rest of the path intact. */
function expand_home_directory(target: string, home: string): string {
	const rest = target.match(/^~[\\/]?(.*)$/)?.[1];
	if (rest === undefined) return target;
	return rest.length > 0 ? path.join(home, ...rest.split(/[\\/]/)) : home;
}

/** Replaces every `${env:VAR}` token; an unset variable stays visible for the user. */
function expand_environment_references(value: string): string {
	return value.replace(/\$\{env:(.+?)\}/g, (token, name: string) => process.env[name] ?? token);
}

/** The executable inside a macOS `.app`; its name is not always `Godot`. */
function macOS_bundle_executable(bundle: string): string | undefined {
	const macos_dir = path.join(bundle, "Contents", "MacOS");
	try {
		const candidates = fs
			.readdirSync(macos_dir, { withFileTypes: true })
			.filter((entry) => entry.isFile() || entry.isSymbolicLink())
			.map((entry) => path.join(macos_dir, entry.name));
		const preferred = candidates.find((candidate) => path.basename(candidate) === "Godot");
		return preferred ?? candidates[0];
	} catch {
		return undefined;
	}
}
