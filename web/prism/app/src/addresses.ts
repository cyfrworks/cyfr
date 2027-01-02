// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The addresses on a program's screen that can be opened. One is known by its
// letters as they stand there, and by nothing that the program says of them:
// what is pressed is what is read. Where there is more or other than the plain
// letters of an address up to the next blank, none of it is one.

import { address, untrailed } from "../../shared/src/markdown.ts";
import type { Piece, Row } from "./screen.ts";

/** What closes a sentence that an address ends. What an address may end in itself, as a code of its maker's does, is no such thing. */
const CLOSES = ".,;:!?)]>\"'";
/** From where one begins, which is no place within a word, to the next blank or the frame that a program draws around what it writes. */
const RUN = /(?<![a-z0-9\ufffd])https:\/\/[^\s\u2500-\u257f]+/gi;
const FRAMES = /[\u2500-\u257f]/g;
/** The letters that an address has (RFC 3986). */
const LETTERS = /^[a-z0-9\-._~:/?#[\]@!$&'()*+,;=%]+$/i;
/** How far from its edge a program may end its lines that breaks them itself: of the screen, or of a frame of its own. */
const ROOM = 4;

/** An address, and where it stands: in which rows, from which letter on, and how many of them. */
interface Found {
  to: string;
  at: { row: number; from: number; length: number }[];
}

/** What a row says, as long as it is there. Whatever is no plain letter, nor a frame, is one that no address has. */
const lettersOf = ({ pieces }: Row): string => pieces.map(({ text }) => text.replace(/[^ -~\u2500-\u257f]/g, "\ufffd")).join("");

function found(rows: Row[], columns: number): Found[] {
  const said = rows.map(lettersOf);
  const all: Found[] = [];
  for (let first = 0, end = 0; first < rows.length; first = end) {
    // What the terminal broke at its edge is one line.
    for (end = first + 1; rows[end]?.joins; ) end++;
    const line = said.slice(first, end).join("");
    for (const { 0: run, index } of line.matchAll(RUN)) {
      const at: Found["at"] = [];
      for (let row = first, start = 0; row < end; start += (said[row++] as string).length) {
        const from = Math.max(index - start, 0);
        const length = Math.min(index + run.length - start, (said[row] as string).length) - from;
        if (length > 0) at.push({ row, from, length });
      }
      const more = end === first + 1 ? goesOn(rows, said, end, { from: index, to: index + run.length }, columns) : [];
      const whole = run + more.map(({ row, from, length }) => (said[row] as string).slice(from, from + length)).join("");
      // One that is cut short by its program is none.
      const letters = whole.endsWith("...") ? "" : untrailed(whole, CLOSES);
      const to = LETTERS.test(letters) ? address(letters) : undefined;
      if (to === undefined) continue;
      let left = letters.length;
      all.push({ to, at: [...at, ...more].flatMap((one) => {
        const length = Math.min(one.length, left);
        left -= length;
        return length > 0 ? [{ ...one, length }] : [];
      }) });
    }
  }
  return all;
}

/**
 * Where an address goes on that stands `from` a letter `to` another in the row before `row`, where its program breaks its
 * lines itself: then it ends at the program's edge, as each part of it but the last does, and each has its row alone.
 */
function goesOn(rows: Row[], said: string[], row: number, { from, to }: { from: number; to: number }, columns: number): Found["at"] {
  const rest = (said[row - 1] as string).slice(to);
  const frame = rest.search(FRAMES);
  if (rest.replace(FRAMES, "").trim() !== "" || (frame < 0 ? columns - to : frame) > ROOM) return [];
  const at: Found["at"] = [];
  for (let next = row; next < rows.length && !rows[next + 1]?.joins; next++) {
    const text = (said[next] as string).replace(FRAMES, " ");
    const part = text.trim();
    const begins = text.indexOf(part);
    if (!LETTERS.test(part) || begins > from || begins + part.length > to) break;
    at.push({ row: next, from: begins, length: part.length });
    if (begins + part.length < to) break;
  }
  return at;
}

/** `row` with the letters of an address, `length` from the one at `from` on, in pieces of their own. */
function parted({ pieces, joins }: Row, from: number, length: number, address: Piece["address"]): Row {
  let at = 0;
  return {
    joins,
    pieces: pieces.flatMap((piece) => {
      const { text } = piece;
      const [begins, ends] = [from, from + length].map((edge) => Math.min(text.length, Math.max(0, edge - at))) as [number, number];
      at += text.length;
      if (begins === ends) return [piece];
      const parts = [{ ...piece, text: text.slice(0, begins) }, { ...piece, text: text.slice(begins, ends), address }, { ...piece, text: text.slice(ends) }];
      return parts.filter((part) => part.text !== "");
    }),
  };
}

/** `rows` of a screen that is so many `columns` wide, with the addresses in them, and the first row that an address stands in which goes on in the row `into`. */
export function withAddresses(rows: Row[], columns: number, into = 0): { rows: Row[]; from: number } {
  const made = [...rows];
  let from = into;
  for (const { to, at } of found(rows, columns)) {
    at.forEach(({ row, from, length }, nth) => (made[row] = parted(made[row] as Row, from, length, { to, isFirst: nth === 0 })));
    const [first, last] = [at[0]?.row ?? into, at.at(-1)?.row ?? into];
    if (first < into && last >= into) from = Math.min(from, first);
  }
  return { rows: made, from };
}
