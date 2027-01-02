// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What CYFR comes with a way to for a person's Aqua: the programs it has a
// driver for, beside those that are there, and the services that it asks for a
// model with a key.

import type { Program } from "./gen/program.ts";
import { Refused } from "./kernel.ts";
import type { Ground } from "./parts.ts";
import { quoted } from "../../shared/src/names.ts";
import { KNOWN, type Known, adds, knownOf } from "../../shared/src/setups.ts";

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

/** Whether `program` is one that an Aqua may use. */
export const isAquas = ({ way }: Pick<Program, "way">) => way === "brain";

/** What `known` is called as it is added beside `programs`: one of another use may have its name already. */
function freeName({ name }: Known, programs: readonly Program[]): string {
  const isTaken = (name: string) => programs.some(({ program }) => program === name);
  for (let nth = 2, free = name; ; free = `${name}-${nth++}`) if (!isTaken(free)) return free;
}
/** The one of `programs` that is `known`, where an Aqua may use it. */
export const thereOf = (known: Known, programs: readonly Program[]): Program | undefined => programs.find((one) => isAquas(one) && knownOf(one.command) === known);
/** Those that CYFR knows and that are not among `programs` yet. */
export const addable = (programs: readonly Program[]): Known[] => KNOWN.filter((known) => !thereOf(known, programs));
/** What its maker calls `program`, or its person where CYFR does not know it. */
const makersTitle = (program: Program) => (isAquas(program) && knownOf(program.command)?.title) || program.program;
/** What `program` is called among `all`: what its maker calls it, and with the name it has here where there is another of those. */
export function titleOf(program: Program, all: readonly Program[]): string {
  const title = makersTitle(program);
  const isOnly = all.every((one) => one.program === program.program || makersTitle(one) !== title);
  return isOnly || title === program.program ? title : `${title} (${program.program})`;
}
/** What the person's program `name` is called in a sentence, where `all` are there: what its maker calls it, or else what they do, between marks. */
export function calledOf(name: string, all: readonly Program[]): string {
  const program = all.find(({ program }) => program === name);
  return program && isAquas(program) && knownOf(program.command) ? titleOf(program, all) : quoted(name);
}

/** The same, where nobody has read which there are. */
export const calledAt = ({ kernel }: Pick<Ground, "kernel">, name: string): Promise<string> =>
  kernel.call("program.list", {}).then(({ programs }) => calledOf(name, programs.programs), () => quoted(name));

/** Why a program is not added by a name that another has by then. */
const TAKEN = "program_exists";
/**
 * Has `known` be there, which its person signs for, and resolves to it as it is now and whether it is new. Another window
 * may have added it since this one was opened: that one is taken, and nobody signs for a second.
 */
export async function addsKnown({ kernel }: Pick<Ground, "kernel">, known: Known): Promise<{ program: Program; isNew: boolean } | undefined> {
  const reads = async () => (await kernel.call("program.list", {})).programs.programs;
  const all = await reads();
  const there = thereOf(known, all);
  if (there) return { program: there, isNew: false };
  try {
    const { created } = await kernel.call("program.create", adds(known, freeName(known, all)));
    const program = (await reads()).find(({ program }) => program === created.program);
    return program && { program, isNew: true };
  } catch (error) {
    const since = error instanceof Refused && error.refusal.reason === TAKEN ? thereOf(known, await reads()) : undefined;
    if (!since) throw error;
    return { program: since, isNew: false };
  }
}
