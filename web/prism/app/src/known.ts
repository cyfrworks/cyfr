// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What CYFR comes with a way to for a person's Aqua: the programs it has a
// driver for, and the services that it asks for a model with a key.

/** A program that CYFR knows, as its driver is shipped (`drivers.json`). */
export interface Known {
  /** The word its command begins with. It is known by that alone, whatever its person calls it. */
  driver: string;
  /** What it is called as CYFR adds it. */
  name: string;
  /** Its maker's name for it. */
  title: string;
  command: string;
  /** It answers without a sign-in too, by free models of its own. */
  isFree: boolean;
  /** The providers it asks with a key that it is never shown. */
  asks: readonly string[];
}
const known = (driver: string, name: string, title: string, program: string, asks: readonly string[], isFree = false): Known => ({ driver, name, title, command: `${driver} ${program}`, isFree, asks });
/** In the order in which a person is offered them. */
export const KNOWN: readonly Known[] = [
  known("cyfr-claude-code", "claude-code", "Claude Code", "claude", ["anthropic"]),
  known("cyfr-codex", "openai-codex", "OpenAI Codex", "codex", ["openai"]),
  known("cyfr-antigravity", "antigravity", "Antigravity", "agy", []),
  known("cyfr-opencode", "opencode", "OpenCode", "~/.opencode/bin/opencode", ["anthropic", "openai", "xai"], true),
  known("cyfr-grok", "grok", "Grok Build", "grok", ["xai"]),
];
/** How much the folder of a program may hold that CYFR adds. */
export const MEGABYTES = 5_120;

/** The driver that `command` begins with (`Driver::of`), or whatever it begins with. */
export const driverOf = (command: string) => (command.trim().split(/\s+/)[0] ?? "").replace(/^\/opt\/cyfr\/bin\//, "");
/** What CYFR knows of a program that runs `command`. */
export const knownOf = (command: string): Known | undefined => KNOWN.find(({ driver }) => driver === driverOf(command));
/** What a program asks of its person before it answers. */
export const need = ({ isFree }: Known) => (isFree ? "Free models, no sign-in needed" : "Your own plan");

/** A service whose models an Aqua uses by a key, through a reagent that every CYFR comes with. */
export interface Service {
  title: string;
  reagent: string;
  /** Where the key goes, and nowhere else. */
  host: string;
  /** The one its reagent's own example asks for. */
  model: string;
}
export const SERVICES: readonly Service[] = [
  { title: "OpenAI", reagent: "r:local.openai", host: "api.openai.com", model: "gpt-5.2" },
  { title: "OpenRouter", reagent: "r:local.openrouter", host: "openrouter.ai", model: "openai/gpt-5.2" },
];
