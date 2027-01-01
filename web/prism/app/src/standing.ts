// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How each program stands that a person's Aqua may use, as the program says
// itself: whether it is installed, and whether it is signed in. To ask is to
// start it for some seconds, so one is asked at a time, and what it said is
// kept until something changes, whichever page is open.

import { button, el, focuses } from "./dom.ts";
import type { Program, ProgramInstallAnswer, ProgramModelsAnswer, ProgramStatusAnswer, Unanswered } from "./gen/program.ts";
import { type Kernel, Refused } from "./kernel.ts";
import { KNOWN, type Known, MEGABYTES, knownOf } from "./known.ts";
import { type Ground, pill } from "./parts.ts";
import { SOUL } from "./settings/aqua.ts";
import { why } from "./thread.ts";
import { quoted } from "../../shared/src/names.ts";

type Tone = Parameters<typeof pill>[1];
/** What each way of standing is called, and its tone. */
const WORDS = {
  asking: ["Checking…"],
  installing: ["Installing…"],
  install_failed: ["Install failed", "bad"],
  missing: ["Not installed"],
  blocked: ["Can’t run", "bad"],
  outdated: ["Needs an update", "warn"],
  unversioned: ["Can’t tell its version", "warn"],
  no_answer: ["No answer", "warn"],
  unsaid: ["Not known yet"],
  signed_in: ["Ready", "good"],
  key: ["Ready", "good"],
  not_needed: ["Ready", "good"],
  signed_out: ["Needs sign-in", "warn"],
  unknown: ["Sign-in unconfirmed", "warn"],
  no_folder: ["Keeps no folder", "warn"],
} as const satisfies Record<string, readonly [says: string, tone?: Tone]>;
type State = keyof typeof WORDS;
/** What a person does next about a program: the one button of its row. */
export type Step = "install" | "update" | "sign_in" | "ask" | "aqua";
const STEPS: Record<Step, string> = { install: "Install", update: "Update", sign_in: "Sign in", ask: "Refresh", aqua: "Ask Aqua" };

/** How one program stands. */
export interface Standing {
  state: State;
  /** How it stood before it was asked once more. */
  was?: State | undefined;
  version?: string | undefined;
  /** The plan it is signed in with, where it names one. */
  plan?: string | undefined;
  /** What stands in the way, or what came of the last install. */
  why?: string | undefined;
  /** It can be brought up to date from here. */
  updates?: boolean;
  /** Nothing is installed or brought up to date from here: its person does that at its terminal. */
  isByHand?: boolean;
  /** It stands as it did before an install that had to wait, which `why` says what for. */
  isInUse?: boolean;
}

const NOT_DONE: Record<Extract<ProgramInstallAnswer, { not_done: unknown }>["not_done"]["why"], string> = {
  failed: "Check that it can connect to its maker’s hosts and that its folder has room, then try again.",
  signed_out: "Sign in to it first, then try again.",
  unsupported: "It can’t be installed or updated from here. Do it in its terminal, following its maker’s instructions.",
};
/** How a program stands that did not answer, by why it did not: its driver says that apart from the program's words. */
const UNANSWERED: Record<Unanswered["why"], State> = { signed_out: "signed_out", missing: "missing", outdated: "outdated", blocked: "blocked", failed: "no_answer" };
const BY_HAND = { why: NOT_DONE.unsupported, isByHand: true };
/** What a program said, between marks as its own. */
const itSaid = (says: string) => says && `It said: ${quoted(says, says.length)}`;
const ALL = (...parts: (string | false | undefined)[]) => parts.filter(Boolean).join(" ");

/** Why no program runs on a CYFR at all: nothing that runs them answers. */
const NOWHERE = "locus_unavailable";
/** Why an install is not begun while another goes on: whoever asks how it stands is told of that one. */
const GOES_ON = "program_being_installed";
/** Why nothing is installed while its terminal is open or an Aqua answers with it. What is there goes on, and nothing failed. */
const IN_USE = "program_in_use";
/** How long until a program that is being installed is asked about once more. */
const INSTALLS_MS = 3_000;
/** How long what a program said is taken for how it stands: a sign-in may end at its maker's at any time. What its person has still to do for it they may have done elsewhere since. */
const KEPT_MS = 10 * 60_000;
const UNDONE_MS = 30_000;
const UNDONE: readonly State[] = ["missing", "outdated", "signed_out", "unknown", "no_answer", "unsaid", "unversioned"];

/** The models a program has, as it lists them. */
export type Models = Extract<ProgramModelsAnswer, { models: unknown }>["models"];

/** Whether `program` is one that an Aqua may use. */
export const isAquas = ({ way }: Pick<Program, "way">) => way === "brain";

/** What `known` is called as it is added beside `programs`: one of another use may have its name already. */
function freeName({ name }: Known, programs: readonly Program[]): string {
  const isTaken = (name: string) => programs.some(({ program }) => program === name);
  for (let nth = 2, free = name; ; free = `${name}-${nth++}`) if (!isTaken(free)) return free;
}
/** Those that CYFR knows and that are not among `programs` yet. */
export const addable = (programs: readonly Program[]): Known[] => KNOWN.filter((known) => !programs.some((one) => isAquas(one) && knownOf(one.command) === known));
/** What its maker calls `program`, or its person where CYFR does not know it. */
const makersTitle = (program: Program) => (isAquas(program) && knownOf(program.command)?.title) || program.program;
/** What `program` is called among `all`: what its maker calls it, and with the name it has here where there is another of those. */
export function titleOf(program: Program, all: readonly Program[]): string {
  const title = makersTitle(program);
  const isOnly = all.every((one) => one.program === program.program || makersTitle(one) !== title);
  return isOnly || title === program.program ? title : `${title} (${program.program})`;
}
/** What the person's program `name` is called in a sentence: what its maker calls it, or else what they do, between marks. */
export async function calledOf({ kernel }: Pick<Ground, "kernel">, name: string): Promise<string> {
  const all = await kernel.call("program.list", {}).then(({ programs }) => programs.programs, () => []);
  const program = all.find(({ program }) => program === name);
  return program && isAquas(program) && knownOf(program.command) ? titleOf(program, all) : quoted(name);
}
/** The one of `programs` that is `known`, where an Aqua may use it. */
export const thereOf = (known: Known, programs: readonly Program[]): Program | undefined => programs.find((one) => isAquas(one) && knownOf(one.command) === known);
/** Why a program is not added by a name that another has by then. */
const TAKEN = "program_exists";
/**
 * Has `known` be there, which its person signs for, and resolves to it as it is now and whether it is new. Another window
 * may have added it since this one was opened: that one is taken, and nobody signs for a second.
 */
export async function addsKnown({ kernel }: Ground, known: Known): Promise<{ program: Program; isNew: boolean } | undefined> {
  const reads = async () => (await kernel.call("program.list", {})).programs.programs;
  const all = await reads();
  const there = thereOf(known, all);
  if (there) return { program: there, isNew: false };
  try {
    const { created } = await kernel.call("program.create", { program: freeName(known, all), way: "brain", command: known.command, folder: { kept: { megabytes: MEGABYTES } } });
    const program = (await reads()).find(({ program }) => program === created.program);
    return program && { program, isNew: true };
  } catch (error) {
    const since = error instanceof Refused && error.refusal.reason === TAKEN ? thereOf(known, await reads()) : undefined;
    if (!since) throw error;
    return { program: since, isNew: false };
  }
}
/** The program that the person's Aqua uses, by its name, where it uses one and that can be read. */
export async function aquasProgram({ kernel }: Ground): Promise<string | undefined> {
  const { crew } = (await kernel.call("crew.inspect", { name: SOUL })).crew;
  const brain = crew.brain ?? crew.release.brain;
  return brain && "program" in brain ? brain.program.name : undefined;
}

/** What is known of the programs of a home's person, for as long as its pages are open. */
export class Standings {
  readonly #kernel: Pick<Kernel, "call">;
  /** What each said last, as it was then. One to be asked once more is of no time. */
  readonly #said = new Map<string, { revision: number; at: number; is: Standing }>();
  /** What goes on with each now. */
  readonly #going = new Map<string, "asking" | "installing">();
  /** Those that are still to be asked, the next one first, each with who waits for it. */
  #queue: { program: Program; done: (() => void)[] }[] = [];
  #isAsking = false;
  /** What models each listed, or that it is asked for them. */
  readonly #models = new Map<string, { revision: number; lists: Promise<Models | undefined> }>();
  readonly #hears = new Set<() => void>();
  /** No program runs on this CYFR now, as the last one that was to said. */
  isAway = false;

  constructor(kernel: Pick<Kernel, "call">) {
    this.#kernel = kernel;
  }

  /** How `program` stands by now, or nothing where no program runs here. */
  of({ program, revision, folder }: Program): Standing | undefined {
    const last = this.#said.get(program);
    // It may have been changed elsewhere since this page read it: what it says of itself is newer then.
    const kept = last && last.revision >= revision ? last.is : undefined;
    const going = this.#going.get(program) ?? (!this.isAway && (!kept || last?.at === 0) ? "asking" : undefined);
    if (going === "asking" && kept?.state === "installing") return kept;
    if (going && "kept" in folder) return { ...(going === "asking" && kept && { ...kept, was: kept.state }), state: going };
    if (!("kept" in folder)) return { state: "no_folder", why: "Nothing can be installed and no sign-in is kept. Press Change to give it a folder." };
    return this.isAway ? undefined : kept;
  }

  /** Has each of `programs` asked that nothing is known of, or all of them `anew`, in this order, and nobody else. For a page that is left nobody is. */
  asks(programs: readonly Program[], anew = false): void {
    if (this.#hears.size === 0) return;
    if (anew) for (const { program } of programs) this.#ages(program);
    const isOld = ({ program, revision }: Program) => {
      const last = this.#said.get(program);
      return !last || last.revision < revision || last.is.state === "installing" || Date.now() - last.at > (last.is.isInUse || UNDONE.includes(last.is.state) ? UNDONE_MS : KEPT_MS);
    };
    const waited = this.#queue.filter(({ done }) => done.length > 0);
    const isWaited = ({ program }: Program) => waited.some((one) => one.program.program === program);
    const asked = programs.filter((one) => "kept" in one.folder && isOld(one) && !this.#going.has(one.program) && !isWaited(one));
    this.#queue = [...waited, ...asked.map((program) => ({ program, done: [] }))];
    if (asked.length > 0 && this.isAway) this.isAway = false;
    this.#tells();
    void this.#works();
  }

  /** Asks `program` once more, before the others that wait, as its person did or as something of it changed. Resolves once it was. */
  again(program: Program): Promise<void> {
    this.#ages(program.program);
    this.isAway = false;
    return new Promise((resolve) => {
      const waits = this.#queue.find((one) => one.program.program === program.program);
      this.#queue = [{ program, done: [...(waits?.done ?? []), resolve] }, ...this.#queue.filter((one) => one !== waits)];
      this.#tells();
      void this.#works();
    });
  }

  /** Installs `program`, or brings it up to date, which goes on whichever page is open. */
  async install(program: Program): Promise<void> {
    const { program: name, revision } = program;
    if (this.#going.get(name) === "installing") return;
    this.#going.set(name, "installing");
    this.isAway = false;
    this.#tells();
    const failed = (why: string, of: Partial<Standing> = {}): Standing => ({ state: "install_failed", why, ...of });
    const is = await this.#kernel.call("program.install", { program: name, seen: revision }).then(
      (answer): Standing | undefined => {
        if ("done" in answer) return undefined;
        const { why, says, version } = answer.not_done;
        // What helps is offered then: its sign-in, and nothing where it is its person's to do.
        return failed(ALL(NOT_DONE[why], itSaid(says)), { version, isByHand: why === "unsupported", ...(why === "signed_out" && { state: "signed_out" }) });
      },
      // Where nobody knows what came of it, the program does, and the home where another goes on.
      (error) => {
        if (this.#isNowhere(error) || !(error instanceof Refused) || error.refusal.class === "uncertain" || error.refusal.reason === GOES_ON) return undefined;
        const stood = this.#said.get(name)?.is;
        return error.refusal.reason === IN_USE && stood ? { ...stood, why: why(error, ""), isInUse: true } : failed(why(error, ""));
      },
    );
    this.#going.delete(name);
    if (is) this.#said.set(name, { revision, at: Date.now(), is });
    else if (!this.isAway) return this.again(program);
    this.#tells();
  }

  /** The models that `program` lists, or nothing where it lists none. It is started for that once, until something of it changes. */
  models({ program, revision }: Program): Promise<Models | undefined> {
    const there = this.#models.get(program);
    if (there?.revision === revision) return there.lists;
    const lists = this.#kernel.call("program.models", { program }).then(
      (answer) => {
        if ("models" in answer) return answer.models.models.length > 0 ? answer.models : undefined;
        // It may say by this what it could not say as it was asked whether it is signed in.
        const { why, says } = answer.unanswered;
        const last = this.#said.get(program);
        if (why !== "failed" && last?.revision === revision && last.is.state === "unknown") {
          last.is = { ...last.is, state: UNANSWERED[why], why: itSaid(says) };
          this.#tells();
        }
        return undefined;
      },
      () => void this.#models.delete(program),
    );
    this.#models.set(program, { revision, lists });
    return lists;
  }

  /** Tells `hears` of each change. Nobody is asked any more once nobody hears. Returns what ends the telling. */
  watch(hears: () => void): () => void {
    this.#hears.add(hears);
    return () => {
      this.#hears.delete(hears);
      if (this.#hears.size === 0) this.#queue = this.#queue.filter(({ done }) => done.length > 0);
    };
  }

  /** What `program` said is to be asked once more, and is known until then. */
  #ages(program: string): void {
    const last = this.#said.get(program);
    if (last) last.at = 0;
    this.#models.delete(program);
  }

  /** Has `program` asked after all that wait. */
  #asksAbout(program: Program): void {
    if (this.#queue.some((one) => one.program.program === program.program)) return;
    this.#queue.push({ program, done: [] });
    void this.#works();
  }

  #tells(): void {
    for (const hears of [...this.#hears]) hears();
  }

  /** Whether `error` says that nothing that runs programs is there. */
  #isNowhere(error: unknown): boolean {
    if (!(error instanceof Refused) || error.refusal.reason !== NOWHERE) return false;
    this.isAway = true;
    return true;
  }

  async #works(): Promise<void> {
    if (this.#isAsking) return;
    this.#isAsking = true;
    for (let next = this.#queue.shift(); next; next = this.#queue.shift()) {
      const { program, done } = next;
      // What installs it asks it afterwards.
      if (this.#going.get(program.program) !== "installing") await this.#look(program);
      for (const resolve of done) resolve();
      if (!this.isAway) continue;
      // The others would be told the same.
      for (const { done } of this.#queue.splice(0)) for (const resolve of done) resolve();
      this.#tells();
    }
    this.#isAsking = false;
  }

  async #look(program: Program): Promise<void> {
    const name = program.program;
    this.#going.set(name, "asking");
    this.#tells();
    const found = await this.#kernel.call("program.status", { program: name }).then(
      (answer) => ("status" in answer ? { revision: answer.status.revision, is: standing(answer.status) } : { revision: program.revision, is: { state: UNANSWERED[answer.unanswered.why], why: itSaid(answer.unanswered.says) } as Standing }),
      (error) => (this.#isNowhere(error) ? undefined : { revision: program.revision, is: { state: "no_answer", why: why(error, "It couldn’t be asked.") } as Standing }),
    );
    if (found) this.isAway = false;
    // An install that began meanwhile says by itself how that went.
    if (this.#going.get(name) === "asking") this.#going.delete(name);
    if (found) this.#said.set(name, { ...found, at: Date.now() });
    // The home says that it goes on, whoever began it and wherever. What comes of it is asked for.
    if (found?.is.state === "installing") setTimeout(() => this.#hears.size > 0 && this.#asksAbout(program), INSTALLS_MS);
    this.#tells();
  }
}

/** What a program says of itself, as one way of standing. */
function standing({ is, version, account, installs, updates }: Extract<ProgramStatusAnswer, { status: unknown }>["status"]): Standing {
  const of = { version, updates };
  switch (is) {
    case "installing":
      return { ...of, state: "installing" };
    case "missing":
      return { ...of, state: "missing", ...(!installs && BY_HAND) };
    case "blocked":
      return { ...of, state: "blocked", why: "Empty its folder, then install it again." };
    case "outdated":
      return { ...of, state: "outdated", ...(!updates && BY_HAND) };
    case "unknown":
      return { ...of, state: "unversioned" };
    case "available":
      return { ...of, state: account?.is ?? "unsaid", plan: account?.plan };
  }
}

const kept = new WeakMap<object, Standings>();
/** What is known of the programs at the home of `kernel`. */
export function standingsOf(kernel: Pick<Kernel, "call">): Standings {
  const there = kept.get(kernel) ?? new Standings(kernel);
  kept.set(kernel, there);
  return there;
}

/** What is said of `standing`: its word, and the plan where the program names one. A program that needs no sign-in says so. */
export function says({ state, plan }: Standing, program: Pick<Program, "command">): { word: string; tone?: Tone } {
  // One that cannot say whether it is signed in, and answers either way, is ready.
  const [word, tone] = WORDS[state === "unknown" && knownOf(program.command)?.isFree ? "not_needed" : state] as readonly [string, Tone?];
  const by = state === "signed_in" ? plan : state === "key" ? "your API key" : undefined;
  return { word: by ? `${word} · ${by}` : word, ...(tone && { tone }) };
}
/** Whether an Aqua is answered by a program that stands so, as far as the program says. */
export const isReady = (standing: Standing | undefined, program: Pick<Program, "command">) => standing !== undefined && says(standing, program).tone === "good";

/** What is to be done next about `program` as it stands. `isUsed` is whether the person's Aqua uses it: then one that cannot say whether it is signed in is asked something. */
export function stepOf(standing: Standing, program: Pick<Program, "command">, isUsed: boolean): { step: Step; says: string } | undefined {
  const next = (step: Step, says = STEPS[step]) => ({ step, says });
  switch (standing.state) {
    case "missing":
      return standing.isByHand ? undefined : next("install");
    case "install_failed":
      return standing.isByHand ? undefined : next("install", "Install again");
    case "outdated":
      return standing.isByHand ? undefined : next("update");
    case "signed_out":
      return next("sign_in");
    case "unknown":
      return knownOf(program.command)?.isFree ? undefined : next(isUsed ? "aqua" : "sign_in");
    case "no_answer":
    case "unsaid":
    case "unversioned":
      return next("ask");
    default:
      return undefined;
  }
}

/** A program's state and its next step as they stand in a row, drawn anew as they change. `does` is what the step does. */
export function stand(standings: Standings, program: Program, isUsed: () => boolean, does: (step: Step) => unknown): { state: HTMLElement; version: HTMLElement; next: HTMLElement; why: HTMLElement; draws(): void } {
  const state = el("div", { role: "status" });
  const version = el("div", {});
  const next = el("span", { class: "next-step" });
  const why = el("p", { class: "row-says quiet", hidden: "" });
  let [drawn, pressed]: [string, HTMLButtonElement | undefined] = ["", undefined];
  const draws = () => {
    const is = standings.of(program);
    const now = is && { ...says(is, program), version: is.version, why: is.why };
    // What is there already stays, with whatever is pointed at in it.
    if (JSON.stringify(now) !== drawn) {
      drawn = JSON.stringify(now);
      state.replaceChildren(...(now ? [pill(now.word, now.tone)] : []));
      version.textContent = now?.version ? `Version ${now.version}` : "";
      why.textContent = now?.why ?? "";
      why.hidden = !now?.why;
    }
    const isGoing = is?.state === "asking" || is?.state === "installing";
    // While it is asked the button stays that stood there, and takes no press.
    if (isGoing && pressed) return void (pressed.disabled = true);
    const step = is && stepOf(is, program, isUsed());
    if (step && pressed?.textContent === step.says) return void (pressed.disabled = false);
    const isAt = pressed !== undefined && document.activeElement === pressed;
    pressed = step && button(step.says, () => does(step.step));
    next.replaceChildren(...(pressed ? [pressed] : []));
    if (isAt) focuses(pressed);
  };
  draws();
  return { state, version, next, why, draws };
}

/** Says once, at the top of a page of programs, that none runs here now, for as long as that is so. `tries` asks them again, where the page has no other way to. */
export function away({ people }: Ground, standings: Standings, tries?: () => unknown): { element: HTMLElement; draws(): void } {
  const tell = people.me?.administrator ? "run cyfr status on its server" : "tell an administrator";
  const element = el("div", { class: "handed", role: "status", hidden: "" });
  const draws = () => {
    if (element.hidden === !standings.isAway) return;
    element.hidden = !standings.isAway;
    element.replaceChildren(...(standings.isAway ? [el("p", { class: "trouble" }, `This CYFR can’t run programs right now. Try again in a few minutes. If that doesn’t help, ${tell}.`), ...(tries ? [el("div", { class: "acts" }, button("Refresh", tries))] : [])] : []));
  };
  draws();
  return { element, draws };
}
