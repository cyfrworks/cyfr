// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who is who here, and the one place a person becomes words. A home names
// people by their ids, and tells everyone it lets in the name each of them
// holds at their account's registry. A page says that name, and never an id.

import type { AthanorGetAnswer } from "./gen/athanor.ts";
import type { Author } from "./gen/thread.ts";
import type { Kernel } from "./kernel.ts";

export type Me = AthanorGetAnswer["athanor"];

export class People {
  /** Who this page's person is. None until the home has said so: nothing is drawn as theirs before. */
  me: Me | undefined;
  /** Everyone of the home, each by the name they hold, or by none. */
  #names = new Map<string, string | undefined>();
  /** Whom the home was asked about again, having named them nowhere. */
  readonly #sought = new Set<string>();
  #reading: Promise<void> | undefined;
  readonly #kernel: Pick<Kernel, "call">;
  readonly #changed: () => void;

  /** `changed` is told when names were read again after a page was drawn. */
  constructor(kernel: Pick<Kernel, "call">, changed: () => void = () => {}) {
    this.#kernel = kernel;
    this.#changed = changed;
  }

  /**
   * Reads who this page's person is, and then what everyone here is called.
   * It fails where the first cannot be read, for whoever draws to say so and
   * ask again. Names that cannot be read leave each person without one.
   */
  async read(): Promise<void> {
    this.me = (await this.#kernel.call("athanor.get", {})).athanor;
    await this.#named().catch(() => {});
  }

  /** Reads what everyone is called, once however many ask meanwhile. */
  #named(): Promise<void> {
    return (this.#reading ??= this.#everyone().finally(() => (this.#reading = undefined)));
  }

  async #everyone(): Promise<void> {
    const names = new Map<string, string | undefined>();
    for (let after: string | undefined, more = true; more; ) {
      const { everyone: page } = await this.#kernel.call("shared_thread.everyone", after ? { after } : {});
      for (const { person, name } of page.people) names.set(person, name);
      after = page.people.at(-1)?.person;
      more = page.more && after !== undefined;
    }
    this.#names = names;
  }

  /** Someone the home named nowhere came in since it was asked: it is asked once more. */
  #seeks(person: string): void {
    if (this.#sought.has(person)) return;
    this.#sought.add(person);
    void this.#named().then(this.#changed, () => {});
  }

  /** What `person` is called on a screen. */
  name(person: string): string {
    if (person === this.me?.person) return "You";
    const name = this.#names.get(person);
    if (name !== undefined) return `@${name}`;
    if (!this.#names.has(person)) this.#seeks(person);
    return `Someone (…${person.slice(-4)})`;
  }

  /** The name this page's person holds, or none. */
  get mine(): string | undefined {
    const name = this.me && this.#names.get(this.me.person);
    return name === undefined ? undefined : `@${name}`;
  }

  /** Everyone else of the home to choose among: each id with what they are called, in the order of that. */
  others(): [person: string, called: string][] {
    const others = [...this.#names.keys()].filter((person) => person !== this.me?.person);
    return others.map((person): [string, string] => [person, this.name(person)]).sort(([, one], [, other]) => one.localeCompare(other));
  }

  /** Who said something. */
  by(author: Author | undefined): string {
    if (!author || "person" in author) return author ? this.name(author.person) : "You";
    if ("home" in author) return "Your CYFR";
    return author.aqua === this.me?.person ? "Your Aqua" : `${this.name(author.aqua)}’s Aqua`;
  }
}
