import { SymbolKind } from "vscode-languageclient";
import { getGDScriptBuiltins, getGDScriptBuiltinDocumentationClass } from "../language/semantic/gdscript_builtins";
import { parameterLabel } from "../index/symbol_label";
import type { GodotNativeSymbol } from "./documentation_types";
import type { EngineApi } from "../language/engine_api/catalog.js";
import { getEngineApi } from "../language/engine_api/catalog.js";
import { functionSignature } from "../index/symbol_label.js";
import type { IndexedSymbol } from "../index/symbol.js";

const RANGE = { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } };

function memberDocumentation(member: IndexedSymbol, className: string): GodotNativeSymbol {
	const kind = member.kind === "function" ? SymbolKind.Method : member.kind === "signal" ? SymbolKind.Event
		: member.kind === "enum" ? SymbolKind.Enum : member.kind === "constant" ? SymbolKind.Constant : SymbolKind.Property;
	const detail = member.kind === "function" ? functionSignature(member)
		: member.kind === "signal" ? `${className}.${member.name}(${member.parameters?.map(parameterLabel).join(", ") ?? ""})`
		: member.kind === "constant" ? `${className}.${member.name}: ${member.type ?? "int"} = `
		: `${className}.${member.name}: ${member.type ?? "Variant"}`;
	return { name: member.name, native_class: className, kind, detail, range: RANGE, selectionRange: RANGE, documentation: member.documentation };
}

export function localDocumentation(className: string, api: EngineApi = getEngineApi()): GodotNativeSymbol | undefined {
	const entry = api.getClass(className);
	if (entry) return {
		name: className, native_class: className, kind: SymbolKind.Class, range: RANGE, selectionRange: RANGE,
		documentation: entry.documentation, children: api.getOwnMembers(className).map((member) => memberDocumentation(member, className)),
		class_info: { name: className, inherits: api.classes.find((candidate) => candidate.name === className)?.inherits ?? "" },
	};
	if (className !== "@GlobalScope" && className !== "@GDScript") return undefined;
	return {
		name: className,
		native_class: className,
		kind: SymbolKind.Class,
		range: RANGE,
		selectionRange: RANGE,
		documentation: "Built-in functions from the local GDScript catalog. This catalog contains a subset of the engine API.",
		children: getGDScriptBuiltins()
			.filter((builtin) => getGDScriptBuiltinDocumentationClass(builtin.name) === className)
			.map((builtin): GodotNativeSymbol => ({
				name: builtin.name,
				native_class: className,
				kind: SymbolKind.Function,
				range: RANGE,
				selectionRange: RANGE,
				detail: `(${builtin.parameters.map(parameterLabel).join(", ")}) -> ${builtin.returnType ?? "void"}`,
				documentation: builtin.description,
			})),
	};
}
