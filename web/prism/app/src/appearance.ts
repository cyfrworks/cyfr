// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How one person's Prism looks: their theme, and the way they walk a
// thread's canvas. It is a small file of theirs in their own CYFR. What
// they choose shows at once, whether or not the file can be written, and a
// choice that is not written yet outlasts whatever is read meanwhile. How
// far they were shown around is kept with it, so that it goes with them to
// another browser; that they are done with it is the end of it, which no
// step is written over.

import { fromBase64, joined, textOf } from "./blobs.ts";
import type { FileListAnswer } from "./gen/file.ts";
import { type Kernel, Refused } from "./kernel.ts";
import { type LensId, type ThemeId, isLens, isTheme } from "./themes.ts";

export const APPEARANCE_PATH = "data/prism-appearance.json";

/** The most the file is read of. A look is some fifty bytes: what is longer than this is no file of this page's. */
const MOST_BYTES = 65_536;

/** How far a person was shown around: the step they reached, or that they are done with it. */
export type Around = number | "done";

export interface Look {
  theme: ThemeId;
  lens: LensId;
  /** Nothing for whoever was never shown around. */
  around?: Around;
}
const FIELDS = ["theme", "lens", "around"] as const satisfies readonly (keyof Look)[];

/**
 * How the file stands: not read yet, as it is on the screen, being written,
 * written since this page opened, not reachable, or refused.
 */
export type Kept = "unread" | "current" | "saving" | "saved" | "away" | "unread_error" | "unsaved_error";

const FIRST: Look = { theme: "system", lens: "studio" };

/** What a file says of a look. What it does not say, or says of something there is not, is as it is at first. */
function lookIn(text: string): Look {
  let said: { theme?: unknown; lens?: unknown; around?: unknown } | undefined;
  try {
    const read: unknown = JSON.parse(text);
    if (typeof read === "object" && read !== null) said = read;
  } catch {
    // It is no look at all.
  }
  const around = said?.around;
  const isAround = around === "done" || (Number.isSafeInteger(around) && (around as number) >= 0);
  return { theme: isTheme(said?.theme) ? said.theme : FIRST.theme, lens: isLens(said?.lens) ? said.lens : FIRST.lens, ...(isAround && { around: around as Around }) };
}

/** A home that has no such file is one nothing was chosen in. One that offers no files is another thing. */
const isMissing = (error: unknown): boolean => error instanceof Refused && error.refusal.class === "not_found" && error.refusal.reason !== "not_offered_here";

export class Appearance {
  /** How the file stands, for whoever says so. */
  kept: Kept = "unread";
  readonly #kernel: Pick<Kernel, "call">;
  readonly #watchers = new Set<(look: Look) => void>();
  #look: Look = FIRST;
  /** What was chosen here and is not written yet, each choice on its own. */
  #chosen: Partial<Look> = {};
  /** Which choice of each this is: a write settles only the one it carried. */
  readonly #nth: Record<keyof Look, number> = { theme: 0, lens: 0, around: 0 };
  /** Whether the step that is not written yet is of a walk they began anew: that alone stands over "done". */
  #anew = false;
  /** The revision the file was last read or written at: 0 where there is none. */
  #seen: number | undefined;
  #live: boolean;
  /** One exchange with the home at a time. */
  #busy = false;
  /** The file is to be read before anything else is done with it. */
  #stale = true;
  /** Counts what was asked for: a refusal of something older ends nothing that was asked since. */
  #asked = 0;

  constructor(kernel: Pick<Kernel, "call">, live = false) {
    this.#kernel = kernel;
    this.#live = live;
  }

  get(): Look {
    return this.#look;
  }

  setTheme(theme: ThemeId): void {
    this.#choose({ theme });
  }

  setLens(lens: LensId): void {
    this.#choose({ lens });
  }

  /** Keeps how far they were shown around. That they are done with it is kept for good, here and in the file: a step is kept after it only where it begins the walk `anew`, by their own press. */
  setAround(around: Around, anew = false): void {
    if (around === this.#look.around || (this.#look.around === "done" && !anew)) return;
    this.#anew = around !== "done" && (anew || (this.#anew && "around" in this.#chosen));
    this.#choose({ around });
  }

  /** Hears of each change of the look, and of how the file stands. Returns what ends the hearing. */
  subscribe(watcher: (look: Look) => void): () => void {
    this.#watchers.add(watcher);
    return () => void this.#watchers.delete(watcher);
  }

  /** The home came into reach, anew or after it restarted, or went out of it. */
  reach(live: boolean, restarted = false): void {
    if (live === this.#live && !restarted) return;
    this.#live = live;
    if (live) return this.again();
    if (this.#isWaiting) this.#stands("away");
  }

  /** Reads the file again: it may have been changed from another device. */
  again(): void {
    this.#asked++;
    this.#stale = true;
    void this.#settle();
  }

  get #isWaiting(): boolean {
    return Object.keys(this.#chosen).length > 0;
  }

  #choose(change: Partial<Look>): void {
    this.#asked++;
    this.#chosen = { ...this.#chosen, ...change };
    for (const field of FIELDS) if (field in change) this.#nth[field]++;
    this.#show({ ...this.#look, ...change });
    if (this.#live) void this.#settle();
    else this.#stands("away");
  }

  /** What was chosen here and stands over what the file says, as `read`. A step does not stand over "done", which came from another window or device of theirs: it is chosen no more. */
  #over(read: Look): Partial<Look> {
    if (read.around === "done" && typeof this.#chosen.around === "number" && !this.#anew) {
      const { around: _, ...rest } = this.#chosen;
      this.#chosen = rest;
    }
    return this.#chosen;
  }

  #show(look: Look): void {
    const isSame = FIELDS.every((field) => look[field] === this.#look[field]);
    this.#look = look;
    const root = globalThis.document?.documentElement;
    if (look.theme === "system") root?.removeAttribute("data-theme");
    else root?.setAttribute("data-theme", look.theme);
    if (!isSame) this.#tell();
  }

  #stands(kept: Kept): void {
    if (this.kept === kept) return;
    this.kept = kept;
    this.#tell();
  }

  #tell(): void {
    for (const watcher of [...this.#watchers]) watcher(this.#look);
  }

  /** Reads what is to be read and writes what is to be written, until the file and the screen agree or the home says no. */
  async #settle(): Promise<void> {
    if (this.#busy) return;
    this.#busy = true;
    try {
      while (this.#live && (this.#stale || this.#isWaiting)) {
        const asked = this.#asked;
        const isDone = (!this.#stale || (await this.#read())) && (!this.#isWaiting || (await this.#write()));
        if (!isDone && asked === this.#asked) return;
      }
    } finally {
      this.#busy = false;
    }
  }

  /** The file whole, however many pieces its home gives it in, and the revision all of them are of. Rejects where it cannot be had whole. */
  async #whole(): Promise<{ text: string; revision: number }> {
    // It may be written between two pieces of it: then it is read once more, from its beginning.
    for (let tries = 0; tries < 2; tries++) {
      const parts: Uint8Array[] = [];
      let read = 0;
      let first: { revision: number; size: number } | undefined;
      for (let from: number | undefined = 0; from !== undefined; ) {
        const start: number = from;
        const { content, next, ...of } = (await this.#kernel.call("file.read", { path: APPEARANCE_PATH, ...(start > 0 ? { from: start } : {}) })).piece;
        first ??= of;
        const { revision, size } = first;
        if (of.revision !== revision) break;
        const part = "text" in content ? new TextEncoder().encode(content.text) : fromBase64(content.base64);
        read += part.length;
        // Each piece goes on from the one before, toward the one size all of them say, and the last ends there.
        if (of.size !== size || size > MOST_BYTES || (next === undefined ? read !== size : next !== read || next <= start || next >= size)) throw new Error("not read whole");
        parts.push(part);
        if (next === undefined) return { text: textOf(joined(parts)) ?? "", revision };
        from = next;
      }
    }
    throw new Error("changed as it was read");
  }

  /** Whether there is such a file: one that is not there is looked for in its folder, and not asked for, so that nobody is told of a refusal. */
  async #isThere(): Promise<boolean> {
    const at = APPEARANCE_PATH.lastIndexOf("/") + 1;
    const [folder, name] = [APPEARANCE_PATH.slice(0, at), APPEARANCE_PATH.slice(at)];
    // The names come in their order, a page at a time: it is looked for from just before its own until they are past it.
    for (let after: string | undefined = name.slice(0, -1); after !== undefined && after < name; ) {
      const { files, next }: FileListAnswer["files"] = (await this.#kernel.call("file.list", { folder, after })).files;
      if (files.some((one) => "file" in one && one.file.name === name)) return true;
      after = next;
    }
    return false;
  }

  /** Reads the file. What was chosen here and is not written stands over what it says, but for a step where it says they are done. One that is not read whole changes nothing, and is written over by nothing. */
  async #read(): Promise<boolean> {
    this.#stale = false;
    try {
      const { text, revision } = (await this.#isThere()) ? await this.#whole() : { text: "", revision: 0 };
      this.#seen = revision;
      const read = lookIn(text);
      this.#show({ ...read, ...this.#over(read) });
    } catch (error) {
      if (!isMissing(error)) {
        // It is asked for again once the home is back, or a person chooses.
        this.#stale = true;
        this.#stands(this.#live ? (this.#isWaiting ? "unsaved_error" : "unread_error") : "away");
        return false;
      }
      this.#seen = 0;
      this.#show({ ...FIRST, ...this.#chosen });
    }
    if (!this.#isWaiting && this.kept !== "saved") this.#stands("current");
    return true;
  }

  /** Writes the look as it is on the screen. Where the file was changed elsewhere it is read once more, and written over that. */
  async #write(): Promise<boolean> {
    this.#stands("saving");
    for (let tries = 0; tries < 2; tries++) {
      const carried = { ...this.#nth };
      const text = `${JSON.stringify({ version: 1, ...this.#look })}\n`;
      try {
        const answer = await this.#kernel.call("file.write", { path: APPEARANCE_PATH, content: { text }, ...(this.#seen === undefined ? {} : { seen: this.#seen }) });
        if ("written" in answer) {
          this.#seen = answer.written.revision;
          // Each choice it carried is settled. One made while it was on its way is written next, and alone: what is settled is the file's to say from now on.
          this.#chosen = Object.fromEntries(FIELDS.flatMap((field) => (field in this.#chosen && this.#nth[field] !== carried[field] ? [[field, this.#chosen[field]]] : [])));
          if (!this.#isWaiting) this.#stands("saved");
          return true;
        }
        if (!("changed" in answer)) break;
        if (!(await this.#read())) return false;
        // What it read may have left nothing to write.
        if (!this.#isWaiting) return true;
      } catch {
        break;
      }
    }
    this.#stale = true;
    this.#stands(this.#live ? "unsaved_error" : "away");
    return false;
  }
}
