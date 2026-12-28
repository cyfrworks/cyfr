// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How one person's Prism looks: their theme, and the way they walk a
// thread's canvas. It is a small file of theirs in their own CYFR. What
// they choose shows at once, whether or not the file can be written, and a
// choice that is not written yet outlasts whatever is read meanwhile.

import { fromBase64 } from "./blobs.ts";
import { type Kernel, Refused } from "./kernel.ts";
import { type LensId, type ThemeId, isLens, isTheme } from "./themes.ts";

export const APPEARANCE_PATH = "data/prism-appearance.json";

export interface Look {
  theme: ThemeId;
  lens: LensId;
}

/**
 * How the file stands: not read yet, as it is on the screen, being written,
 * written since this page opened, not reachable, or refused.
 */
export type Kept = "unread" | "current" | "saving" | "saved" | "away" | "unread_error" | "unsaved_error";

const FIRST: Look = { theme: "system", lens: "studio" };

/** What a file says of a look. What it does not say, or says of something there is not, is as it is at first. */
function lookIn(text: string): Look {
  let said: { theme?: unknown; lens?: unknown } | undefined;
  try {
    const read: unknown = JSON.parse(text);
    if (typeof read === "object" && read !== null) said = read;
  } catch {
    // It is no look at all.
  }
  return { theme: isTheme(said?.theme) ? said.theme : FIRST.theme, lens: isLens(said?.lens) ? said.lens : FIRST.lens };
}

/** A home that has no such file is one nothing was chosen in. One that offers no files is another thing. */
const isMissing = (error: unknown): boolean => error instanceof Refused && error.refusal.class === "not_found" && error.refusal.reason !== "not_offered_here";

export class Appearance {
  /** How the file stands, for whoever says so. */
  kept: Kept = "unread";
  readonly #kernel: Pick<Kernel, "call">;
  readonly #watchers = new Set<(look: Look) => void>();
  #look: Look = FIRST;
  /** What was chosen here and is not written yet. */
  #chosen: Partial<Look> = {};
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
    this.#show({ ...this.#look, ...change });
    if (this.#live) void this.#settle();
    else this.#stands("away");
  }

  #show(look: Look): void {
    const isSame = look.theme === this.#look.theme && look.lens === this.#look.lens;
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

  /** Reads the file. What was chosen here and is not written stands over what it says. */
  async #read(): Promise<boolean> {
    this.#stale = false;
    try {
      const { piece } = await this.#kernel.call("file.read", { path: APPEARANCE_PATH });
      const { content, revision } = piece;
      this.#seen = revision;
      this.#show({ ...lookIn("text" in content ? content.text : new TextDecoder().decode(fromBase64(content.base64))), ...this.#chosen });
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
      const wrote = this.#chosen;
      const text = `${JSON.stringify({ version: 1, ...this.#look })}\n`;
      try {
        const answer = await this.#kernel.call("file.write", { path: APPEARANCE_PATH, content: { text }, ...(this.#seen === undefined ? {} : { seen: this.#seen }) });
        if ("written" in answer) {
          this.#seen = answer.written.revision;
          // What was chosen while this was on its way is written next.
          if (this.#chosen !== wrote) return true;
          this.#chosen = {};
          this.#stands("saved");
          return true;
        }
        if (!("changed" in answer)) break;
        if (!(await this.#read())) return false;
      } catch {
        break;
      }
    }
    this.#stale = true;
    this.#stands(this.#live ? "unsaved_error" : "away");
    return false;
  }
}
