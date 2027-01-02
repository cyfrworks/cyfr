// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How the programs stand that a person's Aqua may use, whichever of its pages
// is open, by the one table there is of that (`standing.ts`). To ask one is to
// start it for some seconds, so one is asked at a time, for as long as a page
// shows it. All of it is of one session of one person: it is forgotten as
// they are signed out, and as the home begins again.

import type { Program, ProgramInstallAnswer } from "./gen/program.ts";
import { type Kernel, Refused } from "./kernel.ts";
import { isAquas, titleOf } from "./known.ts";
import { type Course, type Models, type Standing, type Step, after, cameOf, isAtRest, isReady, isStale, listedAt, standingOf, standsBy, unansweredBy } from "./standing.ts";
import { why } from "./thread.ts";

/** Why no program runs on a CYFR at all: nothing that runs them answers. */
const NOWHERE = "locus_unavailable";
/** Why an install is not begun while another goes on: whoever asks how it stands is told of that one. */
const GOES_ON = "program_being_installed";
/** Why nothing is done with a program that became another since its list was read. */
export const CHANGED = "program_changed";
/** How long until a program that is being installed is asked about once more. */
const INSTALLS_MS = 3_000;

type Name = string;
export const isRefusedFor = (error: unknown, reason: string): error is Refused => error instanceof Refused && error.refusal.reason === reason;
/** Whether what was to be done with `one` is the same with `other`. */
const isAlike = (one: Program, other: Program) => one.command === other.command && one.way === other.way && "kept" in one.folder === "kept" in other.folder;

/** The programs that one of the crew answered with, as whom each may be signed in now. */
async function answered(kernel: Pick<Kernel, "call">): Promise<ReadonlySet<Name>> {
  const names = new Set<Name>();
  for (let after: string | undefined, more = true; more; more = after !== undefined) {
    const { crew } = await kernel.call("crew.list", after ? { after } : {});
    for (const { brain, answered_at } of crew.members) if (answered_at !== undefined && "program" in brain) names.add(brain.program.name);
    after = crew.next;
  }
  return names;
}

export class Standings {
  readonly #kernel: Pick<Kernel, "call">;
  readonly #courses = new Map<Name, Course>();
  /** Each as its page had it last. */
  readonly #programs = new Map<Name, Program>();
  /** In which order they are asked. */
  #order: Name[] = [];
  /** The terminals that stood open as the list was read last, each with its program, and those that are known to have ended. */
  #open = new Map<string, Name>();
  readonly #over = new Set<string>();
  /** The turns that are known to have failed for their program. */
  readonly #failed = new Set<string>();
  /** Looks, acts and askings are counted on, whatever is forgotten: none has the number of another. */
  #nth = 0;
  #isLooking = false;
  /** When each is asked again that is being installed. */
  readonly #later = new Map<Name, ReturnType<typeof setTimeout>>();
  /** What models each is asked for now. */
  readonly #named = new Map<Name, { nth: number; came: Promise<unknown> }>();
  readonly #hears = new Map<() => void, () => unknown>();
  /** Who waits for each to have been asked. */
  #waits: { name: Name; done: () => void }[] = [];
  /** No program runs on this CYFR, as the last one that was to said, by its number. */
  #nowhere = { isSo: false, asOf: 0 };

  constructor(kernel: Pick<Kernel, "call">) {
    this.#kernel = kernel;
  }

  /** No program runs on this CYFR now. */
  get isAway(): boolean {
    return this.#nowhere.isSo;
  }

  /** How `program` stands by now, or nothing where no program runs here. */
  of(program: Program): Standing | undefined {
    const is = standingOf(this.#courses.get(program.program), program);
    return this.isAway && is.state !== "no_folder" ? undefined : is;
  }

  /** The list of them was read: `all` are there, and what is not there any more is forgotten. */
  lists(all: readonly Program[]): void {
    const there = new Set(all.map(({ program }) => program));
    for (const name of [...this.#courses.keys()]) if (!there.has(name)) this.#forgets(name);
    for (const program of all) this.#has(program);
    const was = this.#open;
    this.#open = new Map(all.flatMap(({ program, sessions }) => sessions.filter(({ way }) => way === "terminal").map(({ session }) => [session, program] as const)));
    for (const [session, name] of was) if (!this.#open.has(session)) void this.ended(name, session);
    this.#tells();
  }

  /** Has each of `programs` asked that was not for a while, in this order, and before any other. */
  asks(programs: readonly Program[]): void {
    for (const program of programs) this.#has(program);
    this.#order = [...new Set([...programs.map(({ program }) => program), ...this.#order])];
    const owed = programs.filter(({ program }) => {
      const is = this.#courses.get(program);
      if (is && isStale(is, Date.now())) this.#step(program, { wanted: true });
      return this.#courses.get(program)?.isOwed;
    });
    // Whether any runs here by now, one of them says.
    if (owed.some(({ program }) => this.#isAskable(program))) this.#tries();
    this.#hearsCrew();
    this.#tells();
    void this.#works();
  }

  /**
   * Has each of `programs` asked anew, since it may stand in another way by what its person did, or as they want to know:
   * `isBare` says that its folder was emptied. What was asked before counts for nothing. Resolves once they were, or nobody
   * waits for that any more.
   */
  async again(programs: readonly Program[], isBare = false): Promise<void> {
    for (const program of programs) {
      this.#has(program);
      this.#step(program.program, { changed: true, isBare });
    }
    this.asks(programs);
    await Promise.all(programs.map(({ program }) => this.#asked(program)));
  }
  /**
   * The terminal `session` of the program called `name` ended. Every end goes through here: one that its program made, one
   * that is made on a page, and one in another window, which the list tells by having it no more. Whoever was there may have
   * signed in or out, or installed it: it is asked anew, once for each. Resolves as soon as it was, as `again` does.
   */
  ended(name: Name, session: string): Promise<void> {
    if (!this.#over.has(session)) {
      this.#over.add(session);
      this.#step(name, { changed: true });
      this.#begins(name);
      void this.#works();
    }
    return this.#asked(name);
  }
  /**
   * The `turn` of one of the crew failed for the program called `name`, as its thread says: it stands in another way than it
   * said last, whatever that was. It is asked anew, once for each turn and as soon as a page looks.
   */
  failed(name: Name, turn: string): void {
    if (this.#failed.has(turn)) return;
    this.#failed.add(turn);
    this.#step(name, { changed: true });
    this.#begins(name);
    void this.#works();
  }
  /** Something is done with `name` here: it is asked before any other after that, and whether any runs here is found out by it, where it is one that is asked. */
  #begins(name: Name): void {
    this.#order = [name, ...this.#order.filter((one) => one !== name)];
    if (this.#isAskable(name)) this.#tries();
    this.#tells();
  }
  #asked(name: Name): Promise<void> {
    return new Promise((done) => {
      this.#waits.push({ name, done });
      this.#rests();
    });
  }

  /** Installs `program`, or brings it up to date, which goes on whichever page is open. */
  async install(program: Program): Promise<void> {
    const { program: name } = program;
    this.#has(program);
    if (this.#courses.get(name)?.acts !== undefined) return;
    this.#begins(name);
    const nth = ++this.#nth;
    const was = this.#courses.get(name)?.stands?.state;
    this.#step(name, { acts: nth });
    this.#tells();
    const came = await this.asItIs(program, ({ revision }) => this.#kernel.call("program.install", { program: name, seen: revision })).then(
      (answer: ProgramInstallAnswer) => (this.#ran(nth, true), cameOf(answer, titleOf(program, [...this.#programs.values()]), was)),
      (error) => {
        if (this.#ran(nth, !isRefusedFor(error, NOWHERE))) return undefined;
        // Where nobody knows what came of it, the program does, and the home where another goes on.
        return !(error instanceof Refused) || error.refusal.class === "uncertain" || error.refusal.reason === GOES_ON ? undefined : { says: why(error, "") };
      },
    );
    this.#step(name, { did: nth, came });
    this.#tells();
    void this.#works();
  }

  /**
   * Does `act` with `program` as it is now. Where it became another since its list was read, the pages read that again, and
   * what was pressed goes on with it as it is, if that runs the same in the same way. Else its person looks at it first.
   */
  async asItIs<Made>(program: Program, act: (as: Program) => Promise<Made>): Promise<Made> {
    try {
      return await act(program);
    } catch (error) {
      if (!isRefusedFor(error, CHANGED)) throw error;
      const all = await this.#kernel.call("program.list", {}).then(({ programs }) => programs.programs, () => Promise.reject(error));
      for (const reads of this.#hears.values()) void reads();
      const now = all.find((one) => one.program === program.program);
      if (!now || now.revision === program.revision || !isAlike(now, program)) throw error;
      this.#has(now);
      return act(now);
    }
  }

  /** The models that `program` lists, or nothing where it lists none. It is started for that once, until it may have others. */
  async models(program: Program): Promise<Models | undefined> {
    const { program: name } = program;
    this.#has(program);
    for (let tries = 0; tries < 3; tries++) {
      const is = this.#courses.get(name);
      if (!is || this.#hears.size === 0) return undefined;
      if (is.models?.lists !== undefined && !is.models.isOld) break;
      // One that is asked already says it to everybody.
      const going = this.#named.get(name);
      await (going && going.nth === is.models?.asked ? going.came : this.#asksModels(name));
    }
    const lists = this.#courses.get(name)?.models?.lists;
    return lists === "none" ? undefined : lists;
  }
  /** Whether `program` is there for one of the crew to use: it is ready, or cannot say whether it is signed in and lists a model. */
  serves(program: Program): boolean {
    const is = this.of(program);
    return isReady(is, program) || (is?.state === "unknown" && this.listsAny(program));
  }
  /** Whether `program` listed a model as it was asked last. Where it was not since it was asked how it stands, it is now, unless that is still to be known. */
  listsAny(program: Program): boolean {
    const is = this.#courses.get(program.program);
    const models = is?.models;
    if (is && isAtRest(is) && (!models || models.isOld)) void this.models(program);
    return models?.lists !== undefined && models.lists !== "none";
  }

  /** Has the home say of those that cannot tell whether they are signed in which answered one of the crew, for as long as a page looks, and of none that is to be asked itself first. What it does not say stands as it was. */
  #hearsCrew(): void {
    const names = [...this.#courses].filter(([, is]) => is.stands?.state === "unknown" && isAtRest({ ...is, crew: undefined })).map(([name]) => name);
    if (names.length === 0 || this.#hears.size === 0) return;
    const nth = ++this.#nth;
    for (const name of names) this.#step(name, { crew: nth });
    void answered(this.#kernel).catch(() => undefined).then((those) => {
      for (const name of names) this.#step(name, { heard: nth, isAnswered: those?.has(name) });
      this.#tells();
    });
  }

  #asksModels(name: Name): Promise<unknown> {
    const nth = ++this.#nth;
    this.#step(name, { asks: nth });
    const came = this.#kernel.call("program.models", { program: name }).then(
      (answer) => this.#step(name, { named: nth, ...("models" in answer ? { models: answer.models.models.length > 0 ? answer.models : undefined } : { why: answer.unanswered.why === "failed" ? undefined : unansweredBy(answer.unanswered) }) }),
      () => this.#step(name, { named: nth }),
    ).then(() => {
      if (this.#named.get(name)?.nth === nth) this.#named.delete(name);
      this.#tells();
    });
    this.#named.set(name, { nth, came });
    return came;
  }

  /** Tells `hears` of each change, and has `reads` read the list once it is known to be of before. Nobody is asked any more once nobody hears. Returns what ends the telling. */
  watch(hears: () => void, reads: () => unknown = () => {}): () => void {
    const mine = () => hears();
    this.#hears.set(mine, reads);
    return () => {
      this.#hears.delete(mine);
      this.#rests();
    };
  }

  /** Forgets everything: it was of another session, or of the home as it ran before. What is still on its way is told to nobody. */
  forgets(): void {
    for (const name of [...this.#courses.keys()]) this.#forgets(name);
    this.#open.clear();
    this.#over.clear();
    this.#tries();
    this.#tells();
  }

  #forgets(name: Name): void {
    this.#courses.delete(name);
    this.#programs.delete(name);
    this.#order = this.#order.filter((one) => one !== name);
    this.#named.delete(name);
    this.#waitsFor(name);
  }

  /** A page has `program`. What comes late of one that was left begins nothing: its person may be signed out by then. */
  #has(program: Program): void {
    const { program: name, revision } = program;
    const is = this.#courses.get(name);
    if (is ? is.revision > revision : this.#hears.size === 0) return;
    this.#programs.set(name, program);
    if (!is) this.#courses.set(name, listedAt(revision));
    else this.#step(name, { listed: revision });
  }

  /** What is known of `name`, once `step` was heard of it. Of one that is forgotten nothing is. */
  #step(name: Name, step: Step): void {
    const was = this.#courses.get(name);
    if (!was) return;
    const is = after(was, step);
    this.#courses.set(name, is);
    if (is !== was) this.#waitsFor(name, is);
  }
  /** The home says of an install that it goes on, whoever began it and wherever. What comes of it is asked for. */
  #waitsFor(name: Name, is?: Course): void {
    clearTimeout(this.#later.get(name));
    this.#later.delete(name);
    if (is?.stands?.state !== "installing" || is.looks !== undefined || is.isOwed || is.acts !== undefined) return;
    this.#later.set(name, setTimeout(() => {
      if (this.#hears.size === 0) return;
      this.#step(name, { wanted: true });
      void this.#works();
    }, INSTALLS_MS));
  }

  /** What began as the `nth` came back, and `isThere` says whether anything that runs programs was there then. The last one that began says it for all. Returns whether there was nothing. */
  #ran(nth: number, isThere: boolean): boolean {
    if (nth >= this.#nowhere.asOf) this.#nowhere = { isSo: !isThere, asOf: nth };
    return !isThere;
  }
  /** One is tried from here on: nothing that began before says anything of that. */
  #tries(): void {
    this.#nowhere = { isSo: false, asOf: ++this.#nth };
  }

  #tells(): void {
    for (const hears of [...this.#hears.keys()]) hears();
    this.#rests();
  }
  /** Lets whoever waits go on for what is at rest, or is not asked any more. */
  #rests(): void {
    const isDone = (name: Name) => {
      const is = this.#courses.get(name);
      return this.#hears.size === 0 || this.isAway || !is || !this.#isAskable(name) || (!is.isOwed && is.looks === undefined);
    };
    const done = this.#waits.filter(({ name }) => isDone(name));
    this.#waits = this.#waits.filter((one) => !done.includes(one));
    for (const { done: goes } of done) goes();
  }

  /** The next one that is to be asked, for as long as anybody looks and any runs here. What installs it has it asked afterwards. */
  #next(): Name | undefined {
    if (this.#hears.size === 0 || this.isAway) return undefined;
    return this.#order.find((name) => {
      const is = this.#courses.get(name);
      return is?.isOwed === true && is.acts === undefined && this.#isAskable(name);
    });
  }
  /** One that no Aqua may use, or that keeps no folder, has nothing to say. */
  #isAskable(name: Name): boolean {
    const program = this.#programs.get(name);
    return program !== undefined && isAquas(program) && "kept" in program.folder;
  }
  async #works(): Promise<void> {
    if (this.#isLooking) return;
    this.#isLooking = true;
    for (let name = this.#next(); name !== undefined; name = this.#next()) await this.#looks(name);
    this.#isLooking = false;
  }
  async #looks(name: Name): Promise<void> {
    const nth = ++this.#nth;
    const revision = this.#courses.get(name)?.revision ?? 0;
    this.#step(name, { looks: nth });
    this.#tells();
    const as = await this.#kernel.call("program.status", { program: name }).then(
      (answer) => (this.#ran(nth, true), "status" in answer ? { revision: answer.status.revision, stands: standsBy(answer.status) } : { revision, stands: unansweredBy(answer.unanswered) }),
      (error) => (this.#ran(nth, !isRefusedFor(error, NOWHERE)) ? undefined : { revision, stands: { state: "no_answer", why: why(error, "It couldn’t be asked.") } as const }),
    );
    // Of one that counts for nothing any more nothing follows.
    const isCurrent = this.#courses.get(name)?.looks === nth;
    this.#step(name, { saw: nth, as: as && { ...as, at: Date.now() } });
    if (isCurrent && as) {
      if (as.stands.state === "unknown") this.#hearsCrew();
      // It is another than the one that the pages have.
      if (as.revision > (this.#programs.get(name)?.revision ?? Infinity)) for (const reads of this.#hears.values()) void reads();
    }
    this.#tells();
  }
}

const kept = new WeakMap<object, Standings>();
/** What is known of the programs at the home of `kernel`. */
export function standingsOf(kernel: Pick<Kernel, "call">): Standings {
  const there = kept.get(kernel) ?? new Standings(kernel);
  kept.set(kernel, there);
  return there;
}
