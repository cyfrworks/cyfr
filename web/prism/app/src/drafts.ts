// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person has written and not sent, for each thread apart: another
// thread, another page, and the application's next realm lose none of it.

import type { Attachment } from "./gen/message.ts";
import type { Kernel } from "./kernel.ts";

/** What stands in a thread's composer: the words, whether they are for the person's own Aqua alone, and the files that go with them. */
export interface Draft {
  text: string;
  aside: boolean;
  files: Attachment[];
}

/** One thread's draft, for the composer that writes it. */
export interface Desk {
  /** What was written and is not sent. What is on its way is not: it was sent, unless it comes back. */
  read(): Draft | undefined;
  keep(draft: Draft): void;
  /** What is kept is being sent. The answer is told whether it was said. What was written since is another draft, and stays. */
  sends(): (said: boolean) => void;
}

export class Drafts {
  /** By their threads, the one written last at the end. */
  readonly #kept = new Map<string, Draft>();
  readonly #sent = new Set<Draft>();
  readonly #kernel: Pick<Kernel, "draft">;

  constructor(kernel: Pick<Kernel, "draft">) {
    this.#kernel = kernel;
  }

  /** Takes up the words that the host held for this home. Another release of the application may have written them, in a way this one does not read. */
  restore(held: string): void {
    for (const [thread, text, aside] of read(held)) this.#kept.set(thread, { text, aside, files: [] });
  }

  of(thread: string): Desk {
    return {
      read: () => {
        const draft = this.#kept.get(thread);
        return draft && this.#sent.has(draft) ? undefined : draft;
      },
      keep: (draft) => {
        this.#kept.delete(thread);
        if (draft.text !== "" || draft.files.length > 0) this.#kept.set(thread, draft);
        this.#hold();
      },
      sends: () => {
        const sent = this.#kept.get(thread);
        if (sent) this.#sent.add(sent);
        return (said) => {
          if (!sent) return;
          this.#sent.delete(sent);
          if (!said || this.#kept.get(thread) !== sent) return;
          this.#kept.delete(thread);
          this.#hold();
        };
      },
    };
  }

  /** Has the host hold the words of all of them, or as many as it holds: the oldest give way. */
  #hold(): void {
    const held = [...this.#kept].filter(([, { text }]) => text !== "").map(([thread, { text, aside }]): Held => [thread, text, aside]);
    while (!this.#kernel.draft(held.length > 0 ? JSON.stringify(held) : "")) held.shift();
  }
}

/** A draft as the host holds it: its thread, its words, and whether they are for the person's own Aqua alone. */
type Held = [thread: string, text: string, aside: boolean];

function read(held: string): Held[] {
  try {
    const all: unknown = JSON.parse(held);
    return Array.isArray(all) ? all.filter((one): one is Held => Array.isArray(one) && one.length === 3 && typeof one[0] === "string" && typeof one[1] === "string" && typeof one[2] === "boolean") : [];
  } catch {
    return [];
  }
}
