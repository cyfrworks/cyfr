// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who is who here, and the one place a person becomes words. A home names
// people by their ids, and tells everyone it lets in the name each of them
// holds at their account's registry. A page says that name, and never an id.
//
// What everyone is called is read again as long as the page is open, and
// whatever says it is told to say it anew when it changed: a name on a page
// has this one source.

import { el } from "./dom.ts";
import type { AthanorGetAnswer } from "./gen/athanor.ts";
import type { Author, By } from "./gen/thread.ts";
import type { Kernel } from "./kernel.ts";
import { SOUL } from "./settings/aqua.ts";
import { type Choice, among, called } from "../../shared/src/names.ts";

export type Me = AthanorGetAnswer["athanor"];

/** How long after the names were read they are read again, while everyone shown has one. */
export const AGAIN_MS = 5 * 60_000;
/** How soon they are read again while someone shown has none: a home asks a registry about whoever just came in. After the last of these it is `AGAIN_MS`. */
export const SOON_MS = [2_000, 10_000, 60_000];

/** Runs `run` once, `ms` from now, and answers what calls it off. */
export type Later = (ms: number, run: () => void) => () => void;

const timer: Later = (ms, run) => {
  const waiting = setTimeout(run, ms);
  (waiting as { unref?(): void }).unref?.();
  return () => clearTimeout(waiting);
};

export class People {
  /** Who this page's person is. None until the home has said so: nothing is drawn as theirs before. */
  me: Me | undefined;
  /** Everyone of the home, each by the name they hold, or by none. */
  #names = new Map<string, string | undefined>();
  /** Whoever a page showed that the home had no name for. */
  readonly #nameless = new Set<string>();
  /** What says a name, each with what it is drawn on. */
  #says: { on: { isConnected?: boolean }; say: () => void }[] = [];
  /** The reading that was begun last, and what it failed by. */
  #reading: Promise<{ failed?: unknown }> = Promise.resolve({});
  #isReading = false;
  /** Whether the home was away, or did not say who is here, since that was read last. */
  #wasLost = false;
  /** Which reading is the last. */
  #nth = 0;
  #soon = 0;
  #calledOff: (() => void) | undefined;
  readonly #kernel: Pick<Kernel, "call">;
  /** Runs something in a while: what reads again by itself, here and on a page, waits by it. */
  readonly later: Later;

  constructor(kernel: Pick<Kernel, "call">, later: Later = timer) {
    this.#kernel = kernel;
    this.later = later;
  }

  /** Reads who this page's person is. It fails where the home does not say, for whoever draws to say so and ask again. */
  async know(): Promise<Me> {
    return (this.me = (await this.#kernel.call("athanor.get", {})).athanor);
  }

  /**
   * Reads what everyone is called, once however many ask meanwhile, and again
   * after a while. Names that cannot be read leave the ones there were.
   * Whatever says a name says it anew, once, if any is another, or if the
   * home was away meanwhile: what could not be read then is read by it. With
   * `anew`, as after somebody came or went, a reading that is under way counts
   * for nothing: it may be of before, and whoever waits for it waits for this one.
   */
  async refresh(anew = false): Promise<void> {
    await this.#refreshed(anew);
  }

  #refreshed(anew = false): Promise<{ failed?: unknown }> {
    if (this.#isReading && !anew) return this.#reading;
    const mine = ++this.#nth;
    const isLast = () => mine === this.#nth;
    this.#isReading = true;
    return (this.#reading = this.#everyone()
      .then(
        (names) => {
          if (!isLast()) return this.#reading;
          this.#keep(names);
          return {};
        },
        (failed: unknown) => {
          if (!isLast()) return this.#reading;
          this.#wasLost = true;
          return { failed };
        },
      )
      .finally(() => {
        if (!isLast()) return;
        this.#isReading = false;
        this.#again();
      }));
  }

  /** The home went away: once it says again who is here, all that says a name does so anew. */
  lost(): void {
    this.#wasLost = true;
  }

  async #everyone(): Promise<Map<string, string | undefined>> {
    const names = new Map<string, string | undefined>();
    for (let after: string | undefined, more = true; more; ) {
      const { everyone: page } = await this.#kernel.call("shared_thread.everyone", after ? { after } : {});
      for (const { person, name } of page.people) names.set(person, name);
      after = page.people.at(-1)?.person;
      more = page.more && after !== undefined;
    }
    return names;
  }

  #keep(names: Map<string, string | undefined>): void {
    const same = names.size === this.#names.size && [...names].every(([person, name]) => this.#names.has(person) && this.#names.get(person) === name);
    this.#names = names;
    for (const person of this.#nameless) if (names.get(person) !== undefined) this.#nameless.delete(person);
    // Whatever was left says nothing, and loads nothing, for a name that changes.
    this.tidy();
    const isBack = this.#wasLost;
    this.#wasLost = false;
    if (!same || isBack) for (const { say } of this.#says) say();
  }

  /**
   * Lets go of whatever says a name and hangs in no page, with all it holds.
   * It is asked for where nothing is made and still to be hung: as a page
   * took the last one's place, and as a reading ends.
   */
  tidy(): void {
    this.#says = this.#says.filter(({ on }) => on.isConnected !== false);
  }

  /** Reads the names again in a while: sooner, a few times, while someone shown has none. */
  #again(): void {
    this.#calledOff?.();
    const soon = this.#nameless.size > 0 ? SOON_MS[this.#soon] : undefined;
    if (soon !== undefined) this.#soon++;
    this.#calledOff = this.later(soon ?? AGAIN_MS, () => void this.refresh());
  }

  /**
   * Has `say` put what someone is called on a page, now and whenever names
   * change, for as long as `on`, which it draws on, is on the page: whoever
   * asks hangs it there before the page is another, and before a reading ends. Whatever
   * shows a name is drawn through this, so that all of them change together
   * and nothing else on the page is touched.
   */
  says(on: { isConnected?: boolean }, say: () => void): void {
    this.#says.push({ on, say });
    say();
  }

  /** A piece of a page that says what `person` is called, in the words `around` puts it in, and goes on saying it as that changes. */
  shows(person: string, around: (called: string) => string = (called) => called): HTMLElement {
    const shown = el("span", {});
    this.says(shown, () => void (shown.textContent = around(this.name(person))));
    return shown;
  }

  /** What `person` is called on a screen, now. What stays on a page says it through `says` or `shows`. */
  name(person: string): string {
    if (person === this.me?.person) return "You";
    const name = this.#names.get(person);
    if (name === undefined) this.#shown(person);
    return called(person, new Map([...[...this.#nameless].map((unknown): [string, undefined] => [unknown, undefined]), ...this.#names]), this.me?.person);
  }

  /** The name this page's person holds, as everyone else here reads it. None while the home has none for them, and then it is asked sooner, as of anyone. */
  get mine(): string | undefined {
    const name = this.me && this.#names.get(this.me.person);
    if (this.me && name === undefined) this.#shown(this.me.person);
    return name === undefined ? undefined : `@${name}`;
  }

  /** Whether `person` is here, as far as the home said who is. */
  has(person: string): boolean {
    return this.#names.has(person);
  }

  /** Everyone else of the home to choose among, but whoever `but` names, by what each is called as that is asked. Who is here is read anew, and it fails where that cannot be read. */
  async others(but: () => readonly string[] = () => []): Promise<() => Choice[]> {
    const { failed } = await this.#refreshed();
    if (failed !== undefined) throw failed;
    return () => {
      const left = [this.me?.person, ...but()];
      const found = [...this.#names.keys()].filter((person) => !left.includes(person)).map((person): Choice => [person, this.name(person)]);
      return found.sort(([, one], [, other]) => one.localeCompare(other));
    };
  }

  /** Someone without a name was shown: the home may have read theirs since, and is asked sooner. */
  #shown(person: string): void {
    if (this.#nameless.has(person)) return;
    this.#nameless.add(person);
    this.#soon = 0;
    if (!this.#isReading && this.#calledOff) this.#again();
  }

  /** Of the `all` others who sit somewhere, the first few of `some` and how many more there are, as one line: none where nobody else does. */
  among(some: string[], all: number): string | undefined {
    return among(some, all, (person) => this.name(person));
  }

  /** Who said something. What this person's own crew said is `by` one of them, called as they were then, with the role beside their name where they said it as the Aqua. Without that it is from before, or of a thread that others share: the Aqua's, whosever it is. */
  by(author: Author | undefined, by?: By): string {
    if (!author || "person" in author) return author ? this.name(author.person) : "You";
    if ("home" in author) return "This CYFR";
    if (author.aqua !== this.me?.person) return `${this.name(author.aqua)}’s Aqua`;
    return by?.title ?? "Your Aqua";
  }

  /** Whose face stands beside what `by` says who said: that of the one of this person's crew who said it, or the Aqua's own where nobody is named. No person has one, nor has the CYFR. */
  faced(author: Author | undefined, by?: By): string | undefined {
    if (!author || !("aqua" in author)) return undefined;
    return author.aqua === this.me?.person ? (by?.name ?? SOUL) : SOUL;
  }
}
