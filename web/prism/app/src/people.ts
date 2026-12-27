// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who is who here. A home names people by their ids. An administrator may
// also read which account each is, and whoever shares a thread with someone
// is told theirs there; nobody else learns more than an id.

import type { AthanorGetAnswer } from "./gen/athanor.ts";
import type { Author } from "./gen/thread.ts";
import type { Kernel } from "./kernel.ts";

export type Me = AthanorGetAnswer["athanor"];

export class People {
  me: Me | undefined;
  readonly #accounts = new Map<string, string>();
  readonly #kernel: Pick<Kernel, "call">;

  constructor(kernel: Pick<Kernel, "call">) {
    this.#kernel = kernel;
  }

  /** Reads who this page's person is, and who else is here where they may know. What cannot be read leaves ids. */
  async read(): Promise<void> {
    try {
      this.me = (await this.#kernel.call("athanor.get", {})).athanor;
      for (let after: string | undefined; this.me.administrator; ) {
        const answer = await this.#kernel.call("door.list", { show: "people", ...(after ? { after } : {}) });
        if (!("people" in answer)) return;
        for (const { person, account } of answer.people.people) this.#accounts.set(person, account);
        const last = answer.people.people.at(-1)?.account;
        if (!answer.people.more || last === undefined || last === after) return;
        after = last;
      }
    } catch {
      // Each stays an id.
    }
  }

  /** Remembers which account someone is, as a thread they share said. */
  learn({ person, account }: { person: string; account: string }): void {
    this.#accounts.set(person, account);
  }

  /** What `person` is called on a screen. */
  name(person: string): string {
    if (person === this.me?.person) return "You";
    return this.#accounts.get(person) ?? `Someone (…${person.slice(-4)})`;
  }

  /** Who said something. */
  by(author: Author | undefined): string {
    if (!author || "person" in author) return author ? this.name(author.person) : "You";
    if ("home" in author) return "Your CYFR";
    return author.aqua === this.me?.person ? "Your Aqua" : `${this.name(author.aqua)}’s Aqua`;
  }
}
