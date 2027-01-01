// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The numbers that a program sends to its screen. Some of what it may say is
// done over and over, as often as a number in it says, and the library that
// keeps the screen does each of them one by one, however many there are: a few
// bytes would have the page stand still for as long as their writer likes. No
// such number counts for more than the screen has room for, and it is held to
// that before the library reads it.

import type { Size } from "./screen.ts";

/** How often there is room for what is done over and over, by the letter that ends its sequence. */
const ROOM: Record<string, (size: Size) => number> = {
  /** The letter before it, once more. */
  b: ({ columns, rows }) => columns * rows,
  /** On to the next stop of the tabulator, and back. */
  I: ({ columns }) => columns,
  Z: ({ columns }) => columns,
  /** A row put in, a row taken out, and the whole screen up and down by one. */
  L: ({ rows }) => rows,
  M: ({ rows }) => rows,
  S: ({ rows }) => rows,
  T: ({ rows }) => rows,
};
const ESCAPE = 0x1b;
const saying = new TextEncoder();

export class Held {
  /** Where the program is: in no sequence, after Escape, in one that had only numbers so far, or in one of another kind. */
  #at: "none" | "escape" | "numbers" | "other" = "none";
  /** The first number of it, and whether that goes on. */
  #number = 0;
  #isFirst = true;
  #last = 0;

  /**
   * `bytes`, which go on from those before, as the library may read them on a screen of `size`. A sequence whose number is too
   * large is said anew with one that is not, just before the letter that ends it: what was begun is over by that.
   *
   * It takes for a sequence whatever the library might: that drops what is no letter of any writing wherever it stands, and
   * does what has a meaning by itself in the midst of one.
   */
  held(bytes: Uint8Array, size: Size): Uint8Array {
    const parts: Uint8Array[] = [];
    let from = 0;
    for (let nth = 0; nth < bytes.length; nth++) {
      const code = bytes[nth] as number;
      // U+009B is both bytes of a beginning in one.
      const isBegun = (this.#at === "escape" && code === 0x5b) || (this.#last === 0xc2 && code === 0x9b);
      this.#last = code;
      if (isBegun) [this.#at, this.#number, this.#isFirst] = ["numbers", 0, true];
      else if (code === ESCAPE) this.#at = "escape";
      else if (code === 0x18 || code === 0x1a) this.#at = "none";
      else if (this.#at === "none" || code < 0x20 || code > 0x7e) continue;
      else if (this.#at === "escape") this.#at = "none";
      else if (code > 0x3f) {
        const room = this.#at === "numbers" ? ROOM[String.fromCharCode(code)]?.(size) : undefined;
        this.#at = "none";
        if (room === undefined || this.#number <= room) continue;
        parts.push(bytes.subarray(from, nth), saying.encode(`\u001b[${room}`));
        from = nth;
      } else if (code < 0x30 || code > 0x3b) this.#at = "other";
      else if (code > 0x39) this.#isFirst = false;
      else if (this.#isFirst) this.#number = this.#number * 10 + code - 0x30;
    }
    if (parts.length === 0) return bytes;
    parts.push(bytes.subarray(from));
    const all = new Uint8Array(parts.reduce((sum, { length }) => sum + length, 0));
    let at = 0;
    for (const part of parts) {
      all.set(part, at);
      at += part.length;
    }
    return all;
  }
}
