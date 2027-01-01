// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The programs that CYFR has a driver for, and what one press adds of each.
// By that alone, and nothing that a person filled in, the application and its
// kernel know a call of that press from one of their own.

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
  /** What its own sign-in asks of its person, where nothing there says so: which answer is whose, or when it is done. */
  signIn?: string;
}
const known = (driver: string, name: string, title: string, program: string, asks: readonly string[], isFree = false, signIn?: string): Known => ({ driver, name, title, command: `${driver} ${program}`, isFree, asks, ...(signIn && { signIn }) });
/** In the order in which a person is offered them. */
export const KNOWN: readonly Known[] = [
  known("cyfr-claude-code", "claude-code", "Claude Code", "claude", ["anthropic"]),
  known("cyfr-codex", "openai-codex", "OpenAI Codex", "codex", ["openai"]),
  known("cyfr-antigravity", "antigravity", "Antigravity", "agy", [], false, "Sign in, then answer its first questions: its colours, its terms, and whether it trusts its folder. You are finished once it waits for a message."),
  known("cyfr-opencode", "opencode", "OpenCode", "~/.opencode/bin/opencode", ["anthropic", "openai", "xai"], true),
  known("cyfr-grok", "grok", "Grok Build", "grok", ["xai"], false, "Choose “Sign in with Grok” for a plan at Grok. “Sign in with Grok Build” signs in through cursor.com."),
];
/** How much the folder of a program may hold that CYFR adds. */
const MEGABYTES = 5_120;

/** The driver that `command` begins with (`Driver::of`), or whatever it begins with. */
export const driverOf = (command: string) => (command.trim().split(/\s+/)[0] ?? "").replace(/^\/opt\/cyfr\/bin\//, "");
/** What CYFR knows of a program that runs `command`. */
export const knownOf = (command: string): Known | undefined => KNOWN.find(({ driver }) => driver === driverOf(command));

/** What one press adds: `known`, called `program`, which keeps a folder and may reach every public host. */
export const adds = ({ command }: Known, program: string) => ({ program, way: "brain" as const, command, folder: { kept: { megabytes: MEGABYTES } } });
/** What `known` is called as it is added: by its name, or that and a number where another has the name. */
const isNameOf = ({ name }: Known, program: unknown) => typeof program === "string" && new RegExp(`^${name}(-[1-9][0-9]*)?$`).test(program);
/** The program that one press adds by this call of `program.create`, or nothing for one that its person filled in: their form sends what it is given too, if only that it is given nothing. */
export function addedBy({ program, way, command, folder, ...rest }: Record<string, unknown>): Known | undefined {
  if (Object.keys(rest).length > 0) return undefined;
  return KNOWN.find((known) => {
    const its = adds(known, "");
    return isNameOf(known, program) && way === its.way && command === its.command && JSON.stringify(folder) === JSON.stringify(its.folder);
  });
}
