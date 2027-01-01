// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The screen of a terminal: what a program wrote, as letters in rows, and what
// a key says to it. It knows no page, and whoever shows it draws it as text
// (terminal.ts). It is read only once a terminal is opened: the library that
// keeps it is larger than most of the application.
//
// A program that writes moves letters here and nothing else. Its links, titles,
// sounds and words for the clipboard are heard by nobody. It is answered two
// questions, which a menu asks: where its cursor is, and how large its screen
// is. Whatever else the library would answer is dropped with everything that it
// has to say (`onData`), which nobody listens to.

import { Unicode11Addon } from "@xterm/addon-unicode11/lib/addon-unicode11.mjs";
import type { IBufferCell, IBufferLine, IMarker } from "@xterm/headless";
import { Terminal } from "@xterm/headless/lib-headless/xterm-headless.mjs";

import { withAddresses } from "./addresses.ts";
import { Held } from "./held.ts";
import { URL_LENGTH } from "./markdown.ts";

/** How large a screen is, in letters. */
export interface Size {
  columns: number;
  rows: number;
}
/** Letters that look alike: `as` has the classes they are drawn by. Those of an address that can be opened say which, and whether it begins with them. */
export interface Piece {
  text: string;
  as: string;
  address?: { to: string; isFirst: boolean } | undefined;
}
/** One row. `joins` the row above where the program wrote on past the edge: both are one line. */
export interface Row {
  pieces: Piece[];
  joins: boolean;
}
/** What is to be drawn since it was asked last. */
export interface Drawing {
  /** The rows that went up out of the screen since, and whether those drawn before are gone. */
  past: Row[];
  isAnew: boolean;
  /** The last of those drawn before as they are now, where an address goes on from them: there may be more of it since. */
  again: Row[];
  /** How many of them are kept in all. */
  kept: number;
  rows: Row[];
  /** Where the next letter goes, which is where a way of writing has its window. */
  caret: { row: number; column: number };
}
/** A key as the browser tells of it. */
export type Pressed = Pick<KeyboardEvent, "key" | "code" | "ctrlKey" | "altKey" | "shiftKey" | "metaKey" | "getModifierState">;

/** How many rows that left the screen are kept: a program may write for days. */
const PAST = 2_000;
/** The most that waits to be read into the screen: of a program that writes faster than that the first of it goes, and never the last. */
const MOST_WAITING = 2_000_000;
/** How much of it is read before what there is to draw is told of. */
const AT_ONCE = 200_000;
/** How much the library is given in one piece. It leaves the page its turns between two of them and never within one, and two bytes may have it clear everything. */
const PIECE = 1_024;
/** What ends whatever a program was in the midst of saying, and how its letters looked. */
const BREAKS = new TextEncoder().encode("\u0018\u001b[0m");

/** The hues a program may give its letters, each drawn in a colour of CYFR's own: those can be read on either ground. */
const HUES = ["red", "yellow", "green", "cyan", "blue", "magenta"] as const;
type Hue = (typeof HUES)[number] | "muted" | undefined;
/** The first sixteen of a terminal's colours: black and white are the ink itself, and the grey between them is muted. */
const NAMED: Hue[] = [undefined, "red", "green", "yellow", "blue", "magenta", "cyan", undefined, "muted", "red", "green", "yellow", "blue", "magenta", "cyan", undefined];

/** Which hue a colour of its own is closest to. One that is next to none is the ink, or muted where it is neither light nor dark. */
function hueOf(red: number, green: number, blue: number): Hue {
  const [most, least] = [Math.max(red, green, blue), Math.min(red, green, blue)];
  if (most - least < most * 0.25 || most < 48) return most > 70 && most < 175 ? "muted" : undefined;
  const turn = most === red ? (green - blue) / (most - least) : most === green ? 2 + (blue - red) / (most - least) : 4 + (red - green) / (most - least);
  return HUES[Math.round(turn + 6) % 6];
}
const ofRgb = (colour: number): Hue => hueOf(colour >> 16, (colour >> 8) & 255, colour & 255);
/** Of the 256 colours: the sixteen, a cube of six steps each way, and greys. */
function ofPalette(colour: number): Hue {
  if (colour < 16) return NAMED[colour];
  if (colour > 231) return hueOf(...(Array(3).fill(8 + (colour - 232) * 10) as [number, number, number]));
  const step = (by: number) => [0, 95, 135, 175, 215, 255][Math.floor((colour - 16) / by) % 6] as number;
  return hueOf(step(36), step(6), step(1));
}
/** Whether a ground is marked, as a menu marks where one is: a program that paints its whole screen dark marks nothing. */
function isMarked(cell: IBufferCell): boolean {
  if (cell.isBgDefault()) return false;
  const colour = cell.getBgColor();
  if (cell.isBgPalette()) return colour !== 0 && colour !== 16 && (colour < 232 || colour > 236);
  return Math.max(colour >> 16, (colour >> 8) & 255, colour & 255) >= 64;
}

/** What turns the letters around it, which would show a row otherwise than the program wrote it. */
const TURNS = /[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g;
/** The most marks that one letter carries, as far as it is drawn: a program may put any number on it. */
const MARKS = 8;
const marked = (letter: string) => (letter.length > MARKS ? [...letter].slice(0, MARKS).join("") : letter);
/** What every face for programs has as wide as any letter of it. Whatever else there is may be drawn by another face, and is held to its place. */
const isEven = (text: string) => /^[\u0020-\u007e\u00a0-\u00ff\u2500-\u259f]$/.test(text);

/** How the letter in `cell` is drawn, and whether the caret is at it. */
function looks(cell: IBufferCell, isCaret: boolean): string {
  const as: string[] = [];
  const hue = cell.isFgDefault() ? undefined : cell.isFgPalette() ? ofPalette(cell.getFgColor()) : ofRgb(cell.getFgColor());
  if (hue) as.push(hue);
  else if (cell.isDim()) as.push("muted");
  if (cell.isBold()) as.push("bold");
  if (cell.isItalic()) as.push("italic");
  if (cell.isUnderline()) as.push("underline");
  if (cell.isStrikethrough()) as.push("struck");
  if (cell.isInverse()) as.push("turned");
  else if (isMarked(cell)) as.push("marked");
  if (isCaret) as.push("caret");
  return as.join(" ");
}

/** One row as it is drawn: without the blanks at its end, unless the next one goes on with it. */
function rowOf(line: IBufferLine, size: number, goesOn: boolean, caret: number | undefined, cell: IBufferCell): Row {
  const pieces: Piece[] = [];
  /** How many of the pieces, and how much of the last, there is something to see of. */
  let seen = { pieces: 0, length: 0 };
  for (let at = 0; at < size; at++) {
    if (!line.getCell(at, cell)) break;
    const width = cell.getWidth();
    // The other half of a wide letter.
    if (width === 0) continue;
    const isCaret = caret === at || (width === 2 && caret === at + 1);
    // What is there and not to be seen is no text here either: whoever copies the row has what they saw.
    const text = (cell.isInvisible() ? "" : marked(cell.getChars().replace(TURNS, ""))) || " ".repeat(width);
    const own = isEven(text) ? "" : width === 2 ? "wide" : "narrow";
    const as = [looks(cell, isCaret), own].filter(Boolean).join(" ");
    const last = pieces.at(-1);
    if (last && last.as === as && own === "") last.text += text;
    else pieces.push({ text, as });
    const isBlank = text.trim() === "" && !isCaret && !/\b(?:turned|marked|underline|struck)\b/.test(as);
    if (!isBlank || goesOn) seen = { pieces: pieces.length, length: pieces.at(-1)?.text.length ?? 0 };
  }
  pieces.length = seen.pieces;
  const last = pieces.at(-1);
  if (last) last.text = last.text.slice(0, seen.length);
  return { pieces, joins: line.isWrapped };
}

const ARROWS: Record<string, string> = { ArrowUp: "A", ArrowDown: "B", ArrowRight: "C", ArrowLeft: "D", End: "F", Home: "H" };
const FIRST: Record<string, string> = { F1: "P", F2: "Q", F3: "R", F4: "S" };
const NUMBERED: Record<string, number> = { Insert: 2, Delete: 3, PageUp: 5, PageDown: 6, F5: 15, F6: 17, F7: 18, F8: 19, F9: 20, F10: 21, F11: 23, F12: 24 };
/** What Control makes of the keys that are no letter. */
const CONTROLS: Record<string, string> = { " ": "\0", "@": "\0", "2": "\0", "[": "\u001b", "3": "\u001b", "\\": "\u001c", "4": "\u001c", "]": "\u001d", "5": "\u001d", "^": "\u001e", "6": "\u001e", "_": "\u001f", "-": "\u001f", "/": "\u001f", "7": "\u001f", "8": "\u007f", "?": "\u007f" };

export class Screen {
  readonly #terminal: Terminal;
  readonly #cell: IBufferCell;
  readonly #changed: () => void;
  /** At the last row that was drawn of those that left the screen. */
  #drawn: IMarker | undefined;
  /** Whether everything is to be drawn again. */
  #isAnew = true;
  #hasCaret = true;
  /** What waits to be read, how much that is, and whether something of it is gone. */
  #waiting: Uint8Array[] = [];
  #size = 0;
  #isBroken = false;
  #isReading = false;
  #isOver = false;
  readonly #held = new Held();
  /** How many bytes came faster than they could be read. */
  missed = 0;

  /** `answers` has what a question of the program's is answered with, and `changed` is told that there is something to draw. */
  constructor({ columns, rows }: Size, on: { answers(text: string): void; changed(): void }) {
    this.#changed = on.changed;
    // Of all that may be asked of a window, how many letters it holds is the one thing that is heard here.
    const terminal = new Terminal({ cols: columns, rows, scrollback: PAST, allowProposedApi: true, logLevel: "off", windowOptions: { getWinSizeChars: true } });
    this.#terminal = terminal;
    // How many letters wide a sign is, as programs count it. What the library counts by itself is older than most signs in colour.
    terminal.loadAddon(new Unicode11Addon());
    terminal.unicode.activeVersion = "11";
    this.#cell = terminal.buffer.active.getNullCell();
    const { parser } = terminal;
    const caret = () => {
      const { cursorX, cursorY } = terminal.buffer.active;
      return `${cursorY + 1};${Math.min(cursorX + 1, terminal.cols)}R`;
    };
    parser.registerCsiHandler({ final: "n" }, ([asked]) => (asked === 6 && on.answers(`\u001b[${caret()}`), true));
    parser.registerCsiHandler({ prefix: "?", final: "n" }, ([asked]) => (asked === 6 && on.answers(`\u001b[?${caret()}`), true));
    parser.registerCsiHandler({ final: "t" }, ([asked]) => (asked === 18 && on.answers(`\u001b[8;${terminal.rows};${terminal.cols}t`), true));
    // The library says of every mode but this one how it stands.
    for (const [final, is] of [["h", true], ["l", false]] as const) {
      parser.registerCsiHandler({ prefix: "?", final }, (modes) => {
        if (modes.includes(25)) this.#hasCaret = is;
        return false;
      });
    }
    // A link would be underlined as one, and is none here.
    parser.registerOscHandler(8, () => true);
    terminal.buffer.onBufferChange(() => (this.#isAnew = true));
  }

  get size(): Size {
    return { columns: this.#terminal.cols, rows: this.#terminal.rows };
  }

  /** Reads what the program wrote, in the page's own turns. */
  write(bytes: Uint8Array): void {
    if (this.#isOver) return;
    this.#waiting.push(bytes);
    this.#size += bytes.length;
    while (this.#size > MOST_WAITING && this.#waiting.length > 1) {
      const { length } = this.#waiting.shift() as Uint8Array;
      this.#size -= length;
      this.missed += length;
      this.#isBroken = true;
    }
    this.#reads();
  }
  /** Some of what it wrote is not here: what it was in the midst of saying is over. */
  breaks(): void {
    this.write(BREAKS);
  }
  /** Gives the library what is to be read next. */
  #gives(bytes: Uint8Array): void {
    const held = this.#held.held(bytes, this.size);
    for (let at = 0; at < held.length; at += PIECE) this.#terminal.write(held.subarray(at, at + PIECE));
  }
  #reads(): void {
    if (this.#isReading || this.#waiting.length === 0) return;
    this.#isReading = true;
    if (this.#isBroken) this.#gives(BREAKS);
    this.#isBroken = false;
    let read = 0;
    while (read < AT_ONCE && this.#waiting.length > 0) {
      const bytes = this.#waiting.shift() as Uint8Array;
      read += bytes.length;
      this.#gives(bytes);
    }
    this.#terminal.write("", () => {
      this.#size -= read;
      this.#isReading = false;
      if (this.#isOver) return;
      this.#changed();
      this.#reads();
    });
  }
  resizes({ columns, rows }: Size): void {
    this.#terminal.resize(columns, rows);
    // What was written on past the edge is broken elsewhere now.
    this.#isAnew = true;
    this.#changed();
  }
  end(): void {
    this.#isOver = true;
    this.#terminal.dispose();
  }

  /** What is to be drawn since this was asked last, with the caret in it where it `isTyped` in. */
  drawing(isTyped: boolean): Drawing {
    const { active } = this.#terminal.buffer;
    const { cols, rows } = this.#terminal;
    const { baseY, cursorY } = active;
    const column = Math.min(active.cursorX, cols - 1);
    const row = (at: number, caret?: number): Row => {
      const line = active.getLine(at);
      return line ? rowOf(line, cols, active.getLine(at + 1)?.isWrapped === true, caret, this.#cell) : { pieces: [], joins: false };
    };
    // Those at the very top may be gone by now, and the last that was drawn with them.
    const isAnew = this.#isAnew || (this.#drawn?.isDisposed ?? false);
    const from = isAnew || !this.#drawn ? 0 : this.#drawn.line + 1;
    const caret = isTyped && this.#hasCaret ? column : undefined;
    // An address may have begun as far up as the longest goes.
    const top = Math.max(0, from - Math.ceil(URL_LENGTH / cols));
    const read = Array.from({ length: baseY + rows - top }, (_, nth) => row(top + nth, top + nth === baseY + cursorY ? caret : undefined));
    const { rows: all, from: first } = withAddresses(read, cols, from - top);
    if (isAnew || baseY > from) {
      this.#drawn?.dispose();
      this.#drawn = baseY > 0 ? this.#terminal.registerMarker(-1 - cursorY) : undefined;
    }
    this.#isAnew = false;
    return { past: all.slice(from - top, baseY - top), isAnew, again: all.slice(first, from - top), kept: baseY, rows: all.slice(baseY - top), caret: { row: cursorY, column } };
  }

  /** What `text` that is pasted says to the program: it may have asked to be told that it was no typing. */
  pasted(text: string): string {
    return this.#terminal.modes.bracketedPasteMode ? `\u001b[200~${text}\u001b[201~` : text;
  }

  /**
   * What a key says to the program. Nothing for one that is the browser's or the system's own, as those that copy and
   * paste, and for one that writes a letter: that comes into the field, by whatever way its person has of writing.
   */
  key(pressed: Pressed, isMac: boolean): string | undefined {
    const { key, code, ctrlKey: control, altKey: alt, shiftKey: shift, metaKey } = pressed;
    if (metaKey) return undefined;
    const held = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (control ? 4 : 0);
    const escaped = alt ? "\u001b" : "";
    const [arrow, first, numbered] = [ARROWS[key], FIRST[key], NUMBERED[key]];
    if (arrow) return held > 1 ? `\u001b[1;${held}${arrow}` : `\u001b${this.#terminal.modes.applicationCursorKeysMode ? "O" : "["}${arrow}`;
    if (first) return held > 1 ? `\u001b[1;${held}${first}` : `\u001bO${first}`;
    if (numbered) return `\u001b[${numbered}${held > 1 ? `;${held}` : ""}~`;
    if (key === "Enter") return `${escaped}\r`;
    if (key === "Escape") return `${escaped}\u001b`;
    if (key === "Backspace") return `${escaped}${control ? "\b" : "\u007f"}`;
    // WebKit names it by its place alone where Shift is held, on Linux.
    if (key === "Tab" || code === "Tab") return control || alt ? undefined : shift ? "\u001b[Z" : "\t";
    // With AltGr a letter is written, which some systems tell of as Control and Alt.
    if ([...key].length !== 1 || pressed.getModifierState("AltGraph")) return undefined;
    // A Mac writes letters with its Option key.
    if (!control) return alt && !isMac ? `\u001b${key}` : undefined;
    // On a keyboard of other letters the key is known by its place.
    const letter = /^[a-z]$/i.test(key) ? key.toLowerCase() : /^Key([A-Z])$/.exec(code)?.[1]?.toLowerCase();
    // Control and V paste, as everywhere. With Shift held it is the browser's.
    if (letter === "v" || (letter && shift)) return undefined;
    const said = letter ? String.fromCharCode(letter.charCodeAt(0) & 31) : CONTROLS[key];
    return said === undefined ? undefined : `${escaped}${said}`;
  }
}
