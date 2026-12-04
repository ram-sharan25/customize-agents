/**
 * Personal values from ~/.customize-agents/config (KEY=value lines,
 * # comments, a leading ~/ means the home directory), which install.sh
 * writes with the defaults below.  The same table as scripts/ca-config and
 * agent-sessions.el.  This directory has no index.ts, so Pi does not load
 * it as an extension.
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const DEFAULTS: Record<string, string> = {
	PLANS_DIR: "~/agent-plans",
	NOTES_DIR: "~/notes",
};

export const CONFIG_FILE = path.join(os.homedir(), ".customize-agents", "config");

function expandHome(value: string): string {
	if (value === "~") return os.homedir();
	if (value.startsWith("~/")) return path.join(os.homedir(), value.slice(2));
	return value;
}

/** KEY's value, or its default, as an absolute path; undefined for neither. */
export function configValue(key: string): string | undefined {
	let value = DEFAULTS[key];
	try {
		for (const line of fs.readFileSync(CONFIG_FILE, "utf8").split("\n")) {
			const m = /^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$/.exec(line);
			if (m && m[1] === key && m[2] !== "") value = m[2];
		}
	} catch {
		// No file: the default stands.
	}
	return value === undefined ? undefined : path.resolve(expandHome(value));
}

/** The planning workflow's workspace (PLANS_DIR). */
export function plansDir(): string {
	return configValue("PLANS_DIR")!;
}
