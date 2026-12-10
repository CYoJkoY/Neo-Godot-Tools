import { writeFile, mkdir } from "node:fs/promises";
import * as path from "node:path";
import type { EngineApiData, EngineClassData, EngineMemberData } from "../src/language/engine_api/schema.js";
import type { IndexedParameter } from "../src/index/symbol.js";

export const ENGINE_API_SOURCES = [
	{ major: 3, version: "3.6.2", revision: "3cd3caab6779a7f3ec3bbeb9f200db50c735cfc8" },
	{ major: 4, version: "4.5.1", revision: "f62fdbde15035c5576dad93e586201f4d41ef0cb" },
] as const;

function decode(value: string): string {
	return value.replace(/&(#x[\da-f]+|#\d+|amp|lt|gt|quot|apos);/gi, (match, entity: string) => {
		if (entity.startsWith("#x")) return String.fromCodePoint(Number.parseInt(entity.slice(2), 16));
		if (entity.startsWith("#")) return String.fromCodePoint(Number.parseInt(entity.slice(1), 10));
		return ({ amp: "&", lt: "<", gt: ">", quot: '"', apos: "'" } as Record<string, string>)[entity] ?? match;
	});
}

function attributes(source: string): Readonly<Record<string, string>> {
	return Object.fromEntries(Array.from(source.matchAll(/([\w:]+)="([^"]*)"/g), (match) => [match[1], decode(match[2])]));
}

function section(xml: string, name: string): string {
	return xml.match(new RegExp(`<${name}>([\\s\\S]*?)</${name}>`))?.[1] ?? "";
}

function documentation(xml: string): string {
	return decode(xml.replace(/\r/g, "").split("\n").map((line) => line.trim()).join("\n").trim());
}

function entries(xml: string, tag: string): readonly { readonly attrs: Readonly<Record<string, string>>; readonly body: string }[] {
	return Array.from(xml.matchAll(new RegExp(`<${tag}\\b([^>]*?)(?:\\s*/>|>([\\s\\S]*?)</${tag}>)`, "g")),
		(match) => ({ attrs: attributes(match[1]), body: match[2] ?? "" }));
}

function parameter(attrs: Readonly<Record<string, string>>): IndexedParameter {
	return { name: attrs["name"], type: attrs["enum"] ?? attrs["type"], defaultValue: attrs["default"] };
}

function methods(xml: string, group: string, tag: string, kind: EngineMemberData["kind"]): EngineMemberData[] {
	return entries(section(xml, group), tag).map(({ attrs, body }) => ({
		name: attrs["name"], kind,
		returnType: entries(body, "return")[0]?.attrs["type"] ?? "void",
		parameters: [...entries(body, "param"), ...entries(body, "argument")].map(({ attrs: arg }) => parameter(arg)),
		static: attrs["qualifiers"]?.split(" ").includes("static") || undefined,
		documentation: documentation(section(body, "description")),
	}));
}

export function parseEngineClassXml(xml: string): EngineClassData {
	const attrs = attributes(xml.match(/<class\b([^>]+)>/)?.[1] ?? "");
	const constants: EngineMemberData[] = entries(section(xml, "constants"), "constant").map(({ attrs: item, body }) => ({
		name: item["name"], kind: "constant", type: item["enum"] ? `${attrs["name"]}.${item["enum"]}` : "int",
		enum: item["enum"], documentation: documentation(body),
	}));
	const enums: EngineMemberData[] = [...new Set(constants.map((member) => member.enum).filter((name): name is string => Boolean(name)))]
		.map((name) => ({ name, kind: "enum", type: `${attrs["name"]}.${name}` }));
	return {
		name: attrs["name"], inherits: attrs["inherits"] ?? "",
		documentation: documentation(section(xml, "brief_description")),
		...(section(xml, "constructors") ? { constructors: methods(xml, "constructors", "constructor", "function") } : {}),
		members: [
			...methods(xml, "methods", "method", "function"),
			...methods(xml, "signals", "signal", "signal"),
			...entries(section(xml, "members"), "member").map(({ attrs: item, body }): EngineMemberData => ({
				name: item["name"], kind: "variable", type: item["type"], documentation: documentation(body),
			})),
			...constants, ...enums,
		],
	};
}

async function download(url: string): Promise<Response> {
	const response = await fetch(url);
	if (!response.ok) return Promise.reject(new Error(`HTTP ${response.status}: ${url}`));
	return response;
}

function isTree(value: unknown): value is { readonly truncated: boolean; readonly tree: readonly { readonly path: string }[] } {
	if (!value || typeof value !== "object" || !("tree" in value) || !Array.isArray(value.tree)) return false;
	return "truncated" in value && value.truncated === false && value.tree.every((entry: unknown) =>
		Boolean(entry && typeof entry === "object" && "path" in entry && typeof entry.path === "string"));
}

async function generate(source: typeof ENGINE_API_SOURCES[number]): Promise<void> {
	const tree: unknown = await (await download(`https://api.github.com/repos/godotengine/godot/git/trees/${source.revision}?recursive=1`)).json();
	if (!isTree(tree)) return Promise.reject(new Error("Missing or truncated Godot source tree"));
	const paths = tree.tree.map((entry) => entry.path)
		.filter((file) => /^(doc\/classes\/|modules\/.*\/doc_classes\/)[^/]+\.xml$/.test(file)).sort();
	const classes: EngineClassData[] = [];
	const batches = Array.from({ length: Math.ceil(paths.length / 24) }, (_unused, index) => paths.slice(index * 24, (index + 1) * 24));
	await batches.reduce(async (previous, batch) => {
		await previous;
		const parsed = await Promise.all(batch.map(async (file) => parseEngineClassXml(await (await download(
			`https://raw.githubusercontent.com/godotengine/godot/${source.revision}/${file}`,
		)).text())));
		classes.push(...parsed);
	}, Promise.resolve());
	if (!classes.length || classes.some((entry) => !entry.name)) return Promise.reject(new Error("Invalid Godot API catalog"));
	const data: EngineApiData = { schemaVersion: 1, version: source.version, revision: source.revision,
		classes: classes.sort((a, b) => a.name < b.name ? -1 : Number(a.name > b.name)) };
	const directory = path.resolve(__dirname, "../src/language/engine_api/data");
	await mkdir(directory, { recursive: true });
	await writeFile(path.join(directory, `godot${source.major}.json`), `${JSON.stringify(data)}\n`);
	console.log(`Godot ${source.version}: ${classes.length} classes, ${classes.reduce((count, entry) => count + entry.members.length, 0)} members`);
}

if (require.main === module) {
	void ENGINE_API_SOURCES.reduce(async (previous, source) => { await previous; await generate(source); }, Promise.resolve())
		.catch((error: unknown) => { console.error(error); process.exitCode = 1; });
}
