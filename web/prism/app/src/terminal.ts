// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A program's terminal: what it wrote, as its own screen has it (screen.ts), and
// whoever types to it. The screen is drawn as text in this page's own elements,
// in this page's own colours. Nothing a program writes is markup here, or a
// link, or a word of CYFR's: what CYFR says of it stands beneath the screen.
//
// What goes to the program is what its person types, and the answer to where the
// cursor is and how large the screen is.

import { fromBase64, toBase64 } from "./blobs.ts";
import { button, el, focuses } from "./dom.ts";
import { following } from "./following.ts";
import type { Input } from "./gen/program.ts";
import type { Kernel } from "./kernel.ts";
import { reading } from "./reading.ts";
import type { Drawing, Piece, Row, Screen, Size } from "./screen.ts";

/** What a terminal is where nothing says how much room there is. */
const USUAL: Size = { columns: 80, rows: 24 };
/** What a program is made for at least, and the most a home takes. */
const LEAST: Size = { columns: 20, rows: 5 };
const MOST = 1_000;
/** How long its window has to keep its size before the program is told of it. */
const SETTLES_MS = 200;
/** The least between one drawing and the next: a program that writes without an end leaves the page its turns. */
const DRAWS_MS = 40;
/** How long a screen has to keep still before what changed on it is read out, after how long that is though it does not, and the most of it that is. */
const HEARD_MS = 250;
const HEARD_LATEST_MS = 3_000;
const HEARD_MOST = 600;
/** How long nothing comes before what a program writes is taken to be of now: a home says first what it holds of before. */
const OF_NOW_MS = 300;
/**
 * How long after one call with what is typed the next one goes, with whatever was typed meanwhile. A home takes 1,200 a
 * minute for one terminal, of which this leaves some to its sizes and to another window of it.
 */
const APART_MS = 60;
/** How often a program is answered: one that asks without an end takes nothing of its person's from them. */
const ANSWERS = { burst: 10, a_second: 1 };
/** The most letters that one call types, which are 65,536 bytes at most, and that wait to be typed: no more than a terminal takes in a minute. */
const PIECE = 16_000;
const MOST_TYPED = 1_000_000;
/** What stands in the field while nothing is typed: some keyboards say Backspace by what is gone from there alone. */
const STANDS = " ";
/** The keys for whoever has no keyboard at hand, each with what it is called where it is no word. */
const KEYS: [string, string, string?][] = [["ArrowUp", "↑", "Up"], ["ArrowDown", "↓", "Down"], ["Enter", "Enter"], ["Escape", "Esc", "Escape"]];
/** How many of the lines that somebody pastes are shown to them. */
const PREVIEW = 8;

/** Whether its person marked something in `element`, as to copy it. */
function isMarkedIn(element: HTMLElement): boolean {
  const marked = getSelection();
  return marked?.isCollapsed === false && element.contains(marked.anchorNode);
}
const isMac = (): boolean => /^Mac/.test(globalThis.navigator?.platform ?? "");

export interface Shown {
  program: string;
  /** What its person knows it as, where that is not its name here. */
  called?: string | undefined;
  session: string;
  /** At which size it was opened from here just now: then all that it writes is of now. */
  opened?: Size | undefined;
}
export interface Hears {
  /** Gives the program what its person typed. Resolves to nothing where it was not given, and says why itself. */
  gives(input: Input): Promise<unknown>;
  /** Asks its person whether to open an address that the program wrote, which they pressed. */
  opens(address: string): void;
  /** The program wrote no more, and its session is over. */
  over(): void;
}
export interface Terminal {
  element: HTMLElement;
  /** What is scrolled and looked at of it. */
  log: HTMLElement;
  /** Brings it into view, and gives it the keyboard. */
  comes(): void;
  /** Whether its session is over. */
  readonly isOver: boolean;
  end(): void;
}

/** How wide and how high a letter of `log` is, and how many of them there is room for. Nothing where it is not laid out. */
function measured(log: HTMLElement): { letter: { width: number; height: number }; size: Size } | undefined {
  const probe = el("span", { class: "probe", "aria-hidden": "true" }, "0".repeat(100));
  log.append(probe);
  const { width, height } = probe.getBoundingClientRect();
  probe.remove();
  if (!(width > 0 && height > 0 && log.clientWidth > 0 && log.clientHeight > 0)) return undefined;
  const fits = (room: number, by: number, least: number) => Math.min(MOST, Math.max(least, Math.floor(room / by + 0.01)));
  return { letter: { width: width / 100, height }, size: { columns: fits(log.clientWidth, width / 100, LEAST.columns), rows: fits(log.clientHeight, height, LEAST.rows) } };
}
const screenOf = (program: string) => el("pre", { class: "screen", "aria-label": `What ${program} writes`, tabindex: "0" });

/** How large a terminal is that is shown in `place`: a program is opened at that size. */
export function sizeIn(place: HTMLElement): Size {
  const log = screenOf("");
  const made = el("div", { class: "terminal-view" }, el("div", { class: "typing" }, log));
  place.append(made);
  const { size } = measured(log) ?? { size: USUAL };
  made.remove();
  return size;
}

/** Everything that tells one drawn row from another. */
const keyOf = ({ pieces, joins }: Row): string => JSON.stringify([joins, pieces]);
const wordsOf = ({ pieces }: Row): string => pieces.map(({ text }) => text).join("");
/** The letters of a row, without what marks it or counts in it. */
const lettersOf = (row: Row): string => wordsOf(row).replace(/\P{L}/gu, "");

/** How much a row stands out: by how much of it is muted, as it is or a colour, and by the letters that are strong or on a ground of their own. */
function standsOut({ pieces }: Row): number {
  let [all, sum] = [0, 0];
  for (const { text, as } of pieces) {
    const { length } = text.trim();
    all += length;
    sum += length * (/\b(?:bold|turned|marked)\b/.test(as) ? 3 : /\bmuted\b/.test(as) ? 0 : as.replace(/\b(?:caret|wide|narrow)\b/g, "").trim() === "" ? 1 : 2);
  }
  return all === 0 ? 0 : sum / all;
}

/**
 * What is read out of a screen that `was` and `is` now: each row that says something new. Where a menu only marks another of
 * its rows, that is the one which stands out now, and not the one that did. One row alone that is marked otherwise, or counts
 * on, says something only where its person `pressed` a key for it: else it is something that turns or runs down.
 */
export function heard(was: Row[], is: Row[], pressed = true): string {
  const changed = is.flatMap((row, nth) => {
    const before = was[nth];
    const isSame = before !== undefined && keyOf(before) === keyOf(row);
    return isSame || !/[\p{L}\p{N}]/u.test(wordsOf(row)) ? [] : [{ nth, row, isMark: before !== undefined && lettersOf(row) !== "" && lettersOf(before) === lettersOf(row) }];
  });
  const marks = changed.filter(({ isMark }) => isMark).map(({ row }) => standsOut(row));
  const most = marks.length === 1 && !pressed ? Infinity : Math.max(...marks);
  let [text, last] = ["", -1];
  for (const { nth, row, isMark } of changed) {
    // Where nothing tells which of them is marked, each is said.
    if (isMark && standsOut(row) !== most) continue;
    // A line that goes on past the edge is one.
    text += `${text === "" ? "" : row.joins && nth === last + 1 ? "" : "\n"}${wordsOf(row).replace(/\s+/g, " ").trim()}`;
    last = nth;
  }
  return text.slice(-HEARD_MOST);
}

/** Lines that are pasted, as a terminal is typed them: nothing in them says anything to it but where one ends. */
function linesOf(text: string): string[] {
  const lines = text.replace(/\r\n?/g, "\n").replace(/[\u0000-\u0008\u000b-\u001f\u007f-\u009f]/g, "").split("\n");
  // Whoever copies a line has its end with it, and sends it by Enter.
  while (lines.length > 1 && lines.at(-1) === "") lines.pop();
  return lines;
}

/** Shows the terminal of a session and has its person type to it, until `end`. */
export function terminal(kernel: Pick<Kernel, "call" | "follow">, { program, called = program, session, opened }: Shown, on: Hears): Terminal {
  const words = el("span", {}, `Your keys go to ${called}. Press Ctrl+M to leave it.`);
  const described = `typing-${session}`;
  words.setAttribute("id", described);
  const log = screenOf(called);
  const field = el("textarea", { class: "types", "aria-label": `Type to ${called}`, "aria-describedby": described, autocomplete: "off", autocorrect: "off", autocapitalize: "none", spellcheck: "false", rows: "1" });
  const follow = following(log);
  const said = el("p", { class: "unseen", role: "status" });
  const notes = el("p", { class: "quiet", role: "status" });
  const asks = el("div", { class: "pasting" });
  const keys = el("div", { class: "acts keys" });

  let piece: typeof import("./screen.ts") | undefined;
  let screen: Screen | undefined;
  let [isEnded, isOver, isLive] = [false, false, false];
  /** What came before the screen was there to read it. */
  let early: (Uint8Array | "breaks")[] = [];

  // ── what is drawn ───────────────────────────────────────────

  const [past, now] = [el("span"), el("span")];
  const lines = el("div", { class: "lines" }, past, now);
  log.append(lines);
  interface Drawn {
    element: HTMLElement;
    row: Row;
    key: string;
    /** Where the keyboard comes to an address in it. */
    stops: HTMLElement[];
  }
  /** Where each of those leads. */
  const leads = new WeakMap<Element, string>();
  /** Whether the program had the keyboard as somebody pressed on its screen. */
  let isTypedTo = false;
  log.addEventListener("pointerdown", () => void (isTypedTo = document.activeElement === field));
  let before: Drawn[] = [];
  let rows: Drawn[] = [];
  let drawnAt = 0;
  let isAsked = false;
  let letter = { width: 0, height: 0 };

  /** A row as text: the browser breaks a line that goes on where the program's screen did, so whoever copies it has it whole. */
  function fills(drawn: Drawn, isFirst: boolean): void {
    const { joins, pieces } = drawn.row;
    drawn.stops = [];
    let last: { of: Piece["address"]; element: HTMLElement } | undefined;
    drawn.element.replaceChildren(...(isFirst || joins ? [] : ["\n"]), ...pieces.flatMap(({ text, as, address }) => {
      const made = as === "" ? text : el("span", { class: as }, text);
      if (!address) return [made];
      // Its letters may look one way and another.
      if (last && last.of === address) return last.element.append(made), [];
      last = { of: address, element: leadsTo(drawn, address) };
      last.element.append(made);
      return [last.element];
    }));
  }
  /** What is pressed of an address in one row. It stands in several where it is long: the keyboard comes to it once, at its beginning, which says all of it. */
  function leadsTo(drawn: Drawn, { to, isFirst }: NonNullable<Piece["address"]>): HTMLElement {
    const made = el("span", { class: "address", title: to, ...(isFirst ? { role: "link", tabindex: "0", "aria-label": to } : { "aria-hidden": "true" }) });
    const opens = (event: Event) => {
      event.preventDefault();
      event.stopPropagation();
      on.opens(to);
    };
    // Whoever marks some of it to copy it opens nothing, and whoever typed to the program goes on with that: a code is to be pasted there next.
    made.addEventListener("click", (event) => {
      if (isMarkedIn(log)) return;
      if (isTypedTo) focuses(field, { preventScroll: true });
      opens(event);
    });
    made.addEventListener("keydown", (event) => void (event.key === "Enter" && opens(event)));
    if (isFirst) {
      drawn.stops.push(made);
      leads.set(made, to);
    }
    return made;
  }
  function draws(): void {
    isAsked = false;
    if (!screen || isEnded) return;
    drawnAt = performance.now();
    const drawing = screen.drawing(!isOver);
    const at = document.activeElement;
    hears(drawing);
    follow.shortens(() => takes(drawing));
    drawing.rows.forEach((row, nth) => {
      const isFirst = nth === 0 && before.length === 0;
      const key = `${isFirst}${keyOf(row)}`;
      const is = rows[nth];
      if (is?.key === key) return;
      const drawn = (rows[nth] = { element: is?.element ?? el("span"), row, key, stops: [] });
      fills(drawn, isFirst);
      if (!is) now.append(drawn.element);
    });
    for (const gone of rows.splice(drawing.rows.length)) gone.element.remove();
    places(drawing.caret);
    follow.grows();
    // Whoever had come to an address is at it still, wherever it is drawn now.
    const to = at && !at.isConnected ? leads.get(at) : undefined;
    if (to !== undefined) focuses([...before, ...rows].flatMap(({ stops }) => stops).find((stop) => leads.get(stop) === to) ?? log, { preventScroll: true });
  }
  /** Puts the rows that left the screen over it, and lets go of those past keeping. */
  function takes({ past: more, isAnew, again, kept }: Drawing): void {
    if (isAnew) {
      past.replaceChildren();
      before = [];
    }
    again.forEach((row, nth) => {
      const at = before.length - again.length + nth;
      const drawn = before[at];
      if (!drawn || keyOf(drawn.row) === keyOf(row)) return;
      drawn.row = row;
      fills(drawn, at === 0);
    });
    const gone = Math.max(0, before.length + more.length - kept);
    for (const one of before.splice(0, gone)) one.element.remove();
    const first = before[0];
    if (gone > 0 && first) fills(first, true);
    const made = more.slice(Math.max(0, more.length - kept)).map((row, nth) => {
      const drawn: Drawn = { element: el("span"), row, key: "", stops: [] };
      fills(drawn, before.length === 0 && nth === 0);
      return drawn;
    });
    past.append(...made.map(({ element }) => element));
    before.push(...made);
  }
  /** Puts the field where the next letter goes: a way of writing has its window there. */
  function places({ row, column }: Drawing["caret"]): void {
    Object.assign(field.style, { left: `${column * letter.width}px`, bottom: `${(rows.length - 1 - row) * letter.height}px` });
  }
  function changes(): void {
    if (screen && screen.missed > 0) misses(screen);
    if (isAsked || isEnded) return;
    isAsked = true;
    const rests = DRAWS_MS - (performance.now() - drawnAt);
    if (rests <= 0) requestAnimationFrame(draws);
    else setTimeout(() => requestAnimationFrame(draws), rests);
  }

  // ── what is read out ────────────────────────────────────────

  /** The screen as whoever hears it knows it, and how many rows went up out of it since. */
  let known: Row[] = [];
  let latest: Row[] = [];
  let hearing: ReturnType<typeof setTimeout> | undefined;
  let typedAt = -Infinity;
  /** Since when something is there that was not read out. */
  let unheard: number | undefined;
  /** Its rows are broken elsewhere since it has another size, and say nothing new. */
  let isResized = false;
  /** Reads out what changed since it did so last. */
  function speaks(): void {
    clearTimeout(hearing);
    [hearing, unheard] = [undefined, undefined];
    // What they type themselves is said by the program that reads the page to them.
    const isTyped = performance.now() - typedAt < 2 * HEARD_MS;
    const before = isTyped ? known.map((row, nth) => (wordsOf(row).trim() !== "" && wordsOf(latest[nth] ?? row).startsWith(wordsOf(row).trimEnd()) ? (latest[nth] ?? row) : row)) : known;
    const text = isLive ? heard(before, latest, performance.now() - typedAt < HEARD_LATEST_MS) : "";
    known = latest;
    if (text !== "") said.replaceChildren(el("span", {}, text));
  }
  function hears({ rows: is, past: more, isAnew }: Drawing): void {
    if (isResized && hearing !== undefined) speaks();
    known = isAnew ? [] : known.slice(more.length);
    latest = is.map(({ pieces, joins }) => ({ joins, pieces: pieces.map(({ text, as }) => ({ text, as: as.replace(/ ?\bcaret\b/, "") })) }));
    if (isResized) known = latest;
    isResized = false;
    clearTimeout(hearing);
    unheard ??= performance.now();
    hearing = setTimeout(speaks, Math.max(0, Math.min(HEARD_MS, unheard + HEARD_LATEST_MS - performance.now())));
  }

  // ── what is typed ───────────────────────────────────────────

  /** Whether its person types to it here: then it is answered from here, and from no other page that only shows it. */
  let isTheirs = opened !== undefined;
  let waits = "";
  let isSending = false;
  let answered = { left: ANSWERS.burst, at: performance.now() };
  async function sends(): Promise<void> {
    if (isSending) return;
    isSending = true;
    while (waits !== "" && !isOver && !isEnded) {
      // A letter of two halves goes whole.
      const end = /[\ud800-\udbff]/.test(waits[PIECE - 1] ?? "") ? PIECE - 1 : PIECE;
      const piece = waits.slice(0, end);
      waits = waits.slice(end);
      const isGiven = await on.gives({ base64: toBase64(new TextEncoder().encode(piece)) });
      // What was typed after something that is lost would mean something else.
      if (isGiven === undefined) waits = "";
      await new Promise((resolve) => setTimeout(resolve, APART_MS));
    }
    isSending = false;
  }
  function types(text: string): void {
    if (text === "" || !screen || isOver || isEnded) return;
    isTheirs = true;
    typedAt = performance.now();
    follow.comes();
    if (waits.length + text.length > MOST_TYPED) return void (notes.textContent = "That’s too much to paste here.");
    waits += text;
    void sends();
  }
  /** What the program is answered. What it asked before anybody looked was answered then, or by nobody. */
  function answers(text: string): void {
    const at = performance.now();
    answered = { left: Math.min(ANSWERS.burst, answered.left + ((at - answered.at) / 1_000) * ANSWERS.a_second), at };
    if (!isLive || !isTheirs || isOver || answered.left < 1) return;
    answered.left -= 1;
    waits += text;
    void sends();
  }

  function pastes(text: string): void {
    const pasted = linesOf(text);
    const goes = () => types(screen?.pasted(pasted.join("\r")) ?? "");
    if (pasted.length === 1) return goes();
    const done = (run?: () => void) => () => {
      asks.replaceChildren();
      run?.();
      focuses(field, { preventScroll: true });
    };
    const more = pasted.length - PREVIEW;
    const yes = button(`Paste ${pasted.length} lines`, done(goes));
    asks.replaceChildren(
      el("p", {}, `Paste these ${pasted.length} lines? ${called} may act on each one as it arrives.`),
      el("pre", {}, [...pasted.slice(0, PREVIEW), ...(more > 0 ? [`… and ${more} more`] : [])].join("\n")),
      el("div", { class: "acts" }, yes, button("Don’t paste", done())),
    );
    focuses(yes);
  }
  /** What a way of writing put in the field, whole. */
  function writes(): void {
    const { value } = field;
    if (value === STANDS) return;
    field.value = STANDS;
    if (value === "") return types("\u007f");
    // What stands there is behind what was typed where the caret had come to be before it.
    const isBehind = value.endsWith(STANDS) && field.selectionEnd < value.length;
    const text = isBehind ? value.slice(0, -STANDS.length) : value.startsWith(STANDS) ? value.slice(STANDS.length) : value;
    if (text.includes("\n")) pastes(text);
    else types(text);
  }
  /** Leaves the keyboard to the page: what the program wrote is read from there, and Tab goes on. */
  const leaves = () => focuses(log, { preventScroll: true });

  field.value = STANDS;
  field.addEventListener("keydown", (event) => {
    // It belongs to a way of writing, and what comes of it is written into the field.
    if (event.isComposing || event.keyCode === 229) return;
    const { key, ctrlKey, altKey, shiftKey, metaKey } = event;
    const takes = () => (event.preventDefault(), event.stopPropagation());
    if (ctrlKey && !altKey && !shiftKey && !metaKey && key.toLowerCase() === "m") return takes(), leaves();
    // Further up is what left the screen: that is read, and no key of the program's.
    if (shiftKey && !ctrlKey && !altKey && (key === "PageUp" || key === "PageDown")) return takes(), log.scrollBy(0, (key === "PageUp" ? -0.9 : 0.9) * log.clientHeight);
    // What is marked on the page is copied, and nothing is interrupted by that.
    if (ctrlKey && key.toLowerCase() === "c" && isMarkedIn(log)) return;
    const text = screen?.key(event, isMac());
    if (text === undefined) return;
    takes();
    types(text);
  });
  field.addEventListener("input", (event) => void ((event as InputEvent).isComposing || writes()));
  field.addEventListener("compositionend", writes);
  for (const [name, of] of [["paste", "clipboardData"], ["drop", "dataTransfer"]] as const) {
    field.addEventListener(name, (event) => {
      event.preventDefault();
      pastes((event as unknown as Record<string, DataTransfer | null>)[of]?.getData("text/plain") ?? "");
    });
  }
  field.addEventListener("focus", () => void (isTheirs = true));
  // Whoever presses on the screen types there, unless they marked something on it.
  log.addEventListener("click", () => void (isOver || isMarkedIn(log) || focuses(field, { preventScroll: true })));
  for (const [key, label, name] of KEYS) {
    const made = button(label, () => types(screen?.key({ key, code: key, keyCode: 0, ctrlKey: false, altKey: false, shiftKey: false, metaKey: false, getModifierState: () => false }, false) ?? ""), { "aria-label": name });
    // The field keeps the keyboard, and a phone the one on its screen.
    made.addEventListener("pointerdown", (event) => event.preventDefault());
    keys.append(made);
  }

  // ── its size ────────────────────────────────────────────────

  let [size, settling]: [Size, ReturnType<typeof setTimeout> | undefined] = [opened ?? USUAL, undefined];
  /** Has the screen be as large as there is room, and the program know it. */
  function fits(isFirst = false): void {
    const found = measured(log);
    if (found) letter = found.letter;
    const next = found?.size ?? size;
    const isSame = next.columns === size.columns && next.rows === size.rows;
    size = next;
    // A little more than its letters take: a browser counts parts of a point its own way.
    if (letter.width > 0) lines.style.width = `${(size.columns + 0.5) * letter.width}px`;
    if (!isSame && screen) {
      isResized = true;
      screen.resizes(size);
    }
    if ((isSame && !isFirst) || isOver || !found) return;
    // It may be over by now, which is said where that is heard.
    void kernel.call("program.input", { program, session, input: { size } }).catch(() => {});
  }
  const sizes = new ResizeObserver(() => {
    clearTimeout(settling);
    settling = setTimeout(() => void (isEnded || fits()), SETTLES_MS);
  });

  // ── what comes ──────────────────────────────────────────────

  let missed = 0;
  function misses(from: { missed: number }): void {
    missed += from.missed;
    from.missed = 0;
    notes.textContent = `${missed === 1 ? "1 byte was" : `${missed.toLocaleString("en")} bytes were`} written too fast to show.`;
  }
  let nowIs: ReturnType<typeof setTimeout> | undefined;
  /** What is read from its beginning is first of before. */
  const isOfBefore = () => {
    isLive = false;
    clearTimeout(nowIs);
  };
  let anew = false;
  const output = reading(kernel, "this terminal", "program.output", { program, session }, {
    item(item) {
      // What is shown goes as the first of that comes: of a session that is over the home holds none, and says the end alone.
      if (anew && !("ended" in item)) {
        early = [];
        // What the one before has not read yet is never on this one.
        opens();
      }
      anew = false;
      if ("base64" in item) reads(fromBase64(item.base64));
      else if ("missed" in item) {
        misses({ missed: item.missed });
        reads("breaks");
      } else {
        isOver = field.disabled = true;
        notes.textContent = item.ended.reason || "It ended.";
        element.classList.add("over");
        typing.remove();
        field.removeAttribute("aria-describedby");
        asks.replaceChildren();
        if (document.activeElement === field || document.activeElement === document.body) leaves();
        changes();
        on.over();
      }
      if (isLive) return;
      clearTimeout(nowIs);
      nowIs = setTimeout(() => void (isLive = true), OF_NOW_MS);
    },
    reread() {
      anew = true;
      isOfBefore();
    },
    over: () => isOver,
    live(is) {
      field.disabled = !is;
    },
  });
  function reads(what: Uint8Array | "breaks"): void {
    if (!screen) early.push(what);
    else if (what === "breaks") screen.breaks();
    else screen.write(what);
  }

  /** What there is to know and to press for whoever types. */
  const typing = el("div", { class: "acts" }, el("p", { class: "quiet leaves" }, words), keys);
  const element = el("div", { class: "terminal-view" }, el("div", { class: "typing" }, field, follow.element), typing, asks, notes, output.element, said);
  /** Puts an empty screen there, once it was read how to keep one. */
  function opens(): void {
    if (!piece) return;
    screen?.end();
    screen = new piece.Screen(size, { answers, changed: changes });
  }
  async function begins(): Promise<void> {
    notes.textContent = "";
    try {
      piece = await import("./screen.ts");
    } catch {
      if (!isEnded) notes.replaceChildren("The terminal couldn’t be loaded. ", button("Try again", begins));
      return;
    }
    if (isEnded) return;
    size = opened ?? measured(log)?.size ?? size;
    opens();
    isLive ||= opened !== undefined;
    for (const what of early.splice(0)) reads(what);
    fits(!opened);
    sizes.observe(log);
  }
  void begins();

  return {
    element,
    log,
    comes() {
      element.scrollIntoView({ block: "nearest" });
      focuses(field, { preventScroll: true });
    },
    get isOver() {
      return isOver;
    },
    end() {
      isEnded = true;
      output.end();
      sizes.disconnect();
      for (const timer of [hearing, settling, nowIs]) clearTimeout(timer);
      screen?.end();
    },
  };
}
