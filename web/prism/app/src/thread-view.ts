// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread on a screen: what was said, the tiles placed in it, what is
// said next, its canvas beside all that, and how the thread itself is kept.
// A tile of a thread is its Aqua's content: what a person does with one is
// an ordinary call, and a look-alike of the kernel's own cards settles
// nothing. What a person picks out on the canvas goes with their next words.

import { Pictures, UNTYPED, fromBase64, picturedAs, textOf, toBase64 } from "./blobs.ts";
import { type CanvasView, canvasView } from "./canvas/board.ts";
import { LIGHTS, type Spoken } from "./canvas/landmarks.ts";
import { canvasPort } from "./canvas/port.ts";
import { standingsOf } from "./standings.ts";
import { type TileView, Tiles, tileView } from "./tiles.ts";
import { words } from "./catalog.ts";
import { type Child, type View, button, copyButton, el, floating, focuses, icon, isCovered, onceScrolled, sayings, shut, sure, uncovered } from "./dom.ts";
import { aquaFace, peek } from "../../shared/src/aqua.ts";
import { bubbles, symbol } from "./icons.ts";
import { isTab } from "../../shared/src/keys.ts";
import { apart, givenAt, quoted } from "../../shared/src/names.ts";
import { type Asked, type Desk, type Draft, Drafts, type Going, UNSENT_GOES, type Unsent } from "./drafts.ts";
import type { Attachment, Pointing } from "./gen/message.ts";
import type { Offered } from "./gen/share.ts";
import type { Attached, Author, PlacedTile, Unanswered } from "./gen/thread.ts";
import { type PickedFile, Refused } from "./kernel.ts";
import { keyed } from "./keyed.ts";
import { drawn } from "./markdown.ts";
import { Choices, type Ground, SAVED, bytes, facts, picker, row, when } from "./parts.ts";
import { nothingYet } from "./nothing.ts";
import { FILE_BYTES, type Item, type Said, type State, Thread, attachment, byOf, hasMessage, isShared, why } from "./thread.ts";
import { messageSendHasWords } from "./gen/message.ts";
import { TODAY, first } from "./first.ts";
import { aquaCalled, calledAs, crewSays, dressed, face, isTheAqua } from "./faces.ts";
import { help } from "./help.ts";
import { type Change, type Stands, dateOf, day, dayIn } from "./threads.ts";
import { SOUL } from "./settings/aqua.ts";
import { UNSEATED } from "./stopped.ts";
import { calledAt } from "./known.ts";
import { type Way, inHomesWords, isOfProgram, lent, unanswered } from "./unanswered.ts";

/** What a window hears as its person comes back to it. */
const SEEN = ["focus", "visibilitychange"];
/** The most files a message carries. */
export const FILES = 2;

/** How long messages that were covered are before somebody's eyes until they count as seen. */
const UNCOVERED_MS = 500;
/** How long one that was sent may be on its way before that is said: a home in reach answers sooner, and what was sent then stands in the thread. */
const ON_ITS_WAY_MS = 1_000;

/** What is told of the messages while they are out of sight. */
const NEWS = { waiting: (who: string) => `${who} is waiting for your answer`, working: (who: string) => `${who} is working`, new: () => "New messages" };

/** The threads whose canvas had something on it when this page last knew: such a thread opens with its canvas, before the home has said anew. */
const lain = new Set<string>();
/** No thread's canvas is known any more: whoever signs in next in this tab is shown nothing of the last one's. */
export const forgetsCanvases = (): void => lain.clear();

/** Whether the messages have a place of their own beside the canvas, or lie over it: as chosen in one thread, the next one opens. */
let pinned = true;

/** How the one that is shown stands as it is opened, and what is done with it above this page. */
export interface Kept extends Stands {
  /** This page opened the thread just made by its own create call. */
  fresh?: true;
  /** Something was said in a thread nobody had named: this is it. */
  known(thread: string): void;
  /** Has it changed. How it stands then is told by `stands`, to whichever page of it is open by then. */
  update(change: Change): Promise<void>;
  /** What was said of it is of before, or could not be read: it is to be asked again. */
  stale?(): void;
  /** Something was asked here of the person's Aqua alone, and is said in `thread`, today's. */
  asked?(thread: string): void;
  /** All of it up to `place` is in its person's view, in the window they are at. */
  sees?(place: number): void;
  /** Its person left it, the home said that they sit there no more, or that they do again, or who sits in it may be another. */
  changed(change: { gone?: true; over?: boolean }): void;
}

/** One thing of a thread as it is drawn. */
interface Shown {
  element: HTMLElement;
  item: Item;
  said?: Dated;
  /** Says anew whose it is: it is known by now, or they are called something else. */
  named(): void;
  /** Says anew when it was made, by the time zone there is now. */
  dated(): void;
  /** Shows the pictures of it that were sent from here: it is known by now that they were. */
  sent?(): void;
}
/** One file of a message's, as it is drawn. */
interface DrawnFile {
  element: HTMLElement;
  /** Shows a picture that was sent from here: it is known by now that it was. */
  sent(): void;
  /** Its line goes: how far down its text its person was is kept, and had again once it stands in another. */
  keepsPlace(): void;
  takesPlace(): void;
}
/** The line of the thread that a tile stands in, as it is drawn now. */
interface TileLine {
  signs(author: Author): string;
  called(name: string): void;
  waits(is: boolean): void;
}
/** One tile of the thread, as it is drawn, in the line it stands in now. */
interface DrawnTile {
  view: TileView;
  line: TileLine;
  /** What it told the line it stood in. */
  name?: string;
  asks: boolean;
}
/** When a message was said, as the home has it: its day, and the way to show that with its time or its time alone. */
interface Dated {
  day: string;
  begins(isFirst: boolean): void;
}

/** The longest that what came waits to be drawn where no screen is. */
const UNSEEN_MS = 250;
/** How long what somebody did by hand still moves the thread: a turn of the wheel and a key go on as a glide. */
const HAND_MS = 500;
/** What has the keyboard this soon after Tab has it by that. */
const TAB_MS = 50;
/** The keys that move what is read, each by its way. Space goes down, and up with Shift. */
const WAYS: Record<string, number> = { PageUp: -1, ArrowUp: -1, Home: -1, PageDown: 1, ArrowDown: 1, End: 1, " ": 1 };
const zoneNow = () => new Intl.DateTimeFormat().resolvedOptions().timeZone;

/** A thread's view. Today's is shown before it is known which thread it is, and is told once it is. */
export interface ThreadView extends View {
  adopt(thread: string): void;
  /** Its person came to answer: what they type goes into their message. */
  answers(): void;
  reach(live: boolean, restarted: boolean): void;
  /** The home said how it stands, or a change of it is on its way. */
  stands(now: Stands): void;
}

/** What a message says where its files are not drawn: its words, or which files it is of. */
export const spokenText = ({ body, attachments }: Pick<Said, "body" | "attachments">): string =>
  messageSendHasWords(body) ? body : (attachments?.length ? `Attached ${attachments.map(({ name }) => quoted(name)).join(", ")}.` : "");

export function threadView(ground: Ground, kept: Kept, named?: string, live = true, desk: Desk = new Drafts(ground.kernel).at("")): ThreadView {
  const { kernel, people } = ground;
  const said = el("ol", { class: "said", "aria-label": "Messages", "aria-live": "polite" });
  const sends = el("span", {}, isShared(named) ? "Send the first message to everyone in this thread." : "");
  const blank = el("div", { class: "message-empty", hidden: "" }, nothingYet("No messages yet", sends));
  /** In its place, for whoever has said nothing here at all. */
  let begins: ReturnType<typeof first> | undefined;
  const history = el("p", { class: "message-empty quiet", role: "status", hidden: "" });
  // The journal has no end-of-replay notice. Only a fresh create confirms an empty thread.
  let empty = kept.fresh === true;
  /** How it stands, as the home last said. */
  let is: Stands = kept;
  /** Who answers here. Nothing is sent before it is known. */
  const isKnown = () => (is.answers ?? "known") === "known";
  /** Who answers what is said here next: the one of the crew it is with, as long as they are there. Nobody is named before that is known. */
  const answering = () => (!isKnown() || (named !== undefined && !is.listed) ? undefined : is.listed?.member !== undefined && is.listed.retired !== true ? calledAs(is.listed.member) : aquaCalled());
  /** Who said or placed `item`, of those that are not this page's person. */
  const signs = (item: Item, author: Author | undefined) => people.by(author, byOf(item));
  /** Whose face stands beside that. */
  const faced = (item: Item, author: Author | undefined) => people.faced(author, byOf(item));
  /** Who answers what was said here last: by their own name, whether as themselves or as the Aqua. */
  const answered = (turn = thread.state.turn) => turn?.by?.title ?? "Your Aqua";
  /** The turn that failed for want of a key, and what was found then: where its model is asked and the keys that are shared with its person, where none of theirs goes there. Not found before it was looked for. */
  let keyless: { turn: string; found?: { asked: string; lent: Offered[] } | "none" } | undefined;
  /** The turn that found its program being installed, and what that is called, once it was read. */
  let installing: { turn: string; called?: string } | undefined;
  /** Whether what is said of a turn is said anew as a name changes: it names whoever shares a key. */
  let namesWhoShares = false;
  /**
   * Why a turn failed, in words for who reads them. Of a key that is missing it is said once it is known whether one is
   * shared with them that goes elsewhere: they are not told to have one shared who have one. Of a program that is being
   * installed it is said by the name its maker has for it.
   */
  /** The turn whose program was told of last. */
  let toldOf: string | undefined;
  /** Has every page know that the program of a turn that failed for it may stand in another way: *Programs* says nothing else than the thread did. */
  function tellsOf({ id, program, by }: NonNullable<State["turn"]>): void {
    if (toldOf === id) return;
    toldOf = id;
    const standings = standingsOf(ground.kernel);
    if (program !== undefined) return standings.failed(program, id);
    void keyed(ground, by?.name).then((is) => void (is && "program" in is && standings.failed(is.program, id)), () => undefined);
  }
  function whyNot(last: State["turn"], who: string): { says: string; way?: Way; whole?: true } | undefined {
    if (last?.why === undefined) return undefined;
    if (isOfProgram(last.why)) tellsOf(last);
    const runs = people.me?.administrator === true;
    if (last.why === "program_installing" && last.program !== undefined) {
      if (installing?.turn !== last.id) {
        const mine: NonNullable<typeof installing> = (installing = { turn: last.id });
        void calledAt(ground, last.program).then((called) => {
          mine.called = called;
          if (installing === mine) draw(thread.state);
        });
      }
      return installing.called === undefined ? undefined : unanswered(last.why, runs, who, installing.called);
    }
    if (last.says !== undefined) return inHomesWords(last.says);
    if (last.why !== "key_missing") return unanswered(last.why, runs, who);
    if (keyless?.turn !== last.id) {
      const mine: NonNullable<typeof keyless> = (keyless = { turn: last.id });
      void keyed(ground, last.by?.name).catch(() => undefined).then((is) => {
        if (keyless !== mine) return;
        mine.found = is && "asked" in is && is.lent.length > 0 ? { asked: is.asked, lent: is.lent } : "none";
        const anew = () => draw(thread.state);
        if (mine.found === "none" || namesWhoShares) return anew();
        namesWhoShares = true;
        people.says(turn, anew);
      });
    }
    const { found } = keyless;
    if (found === undefined) return undefined;
    if (found === "none") return unanswered(last.why, runs, who);
    const { says, way } = lent(found.asked, found.lent, (person) => people.name(person));
    return { says: `${says} Then ask again.`, way };
  }
  /** The thread where what was asked here of the person's Aqua alone is answered, followed for how that goes. */
  let elsewhere: { of: Asked; thread: Thread } | undefined;
  /** To where it is answered. It is said here no more then. */
  const opens = button("Open it", () => {
    const { asked } = desk;
    desk.asked = undefined;
    if (asked) ground.go({ page: "thread", thread: asked.thread });
  });
  /** Who answers has their face there, with the bubbles, for as long as they are at it. */
  const at = el("span", { class: "answering", hidden: "" });
  const rises = bubbles();
  let turnOf: string | undefined;
  const turnWords = el("div");
  /** The turn for which its row was read again. */
  let relisted: string | undefined;
  /** The turn for which the crew was read again. */
  let recrewed: string | undefined;
  /** Where its person goes to have their Aqua answer again. */
  const turnWay = el("div");
  const turn = el("div", { class: "turn", role: "status", hidden: "" }, at, turnWords, turnWay);
  const trouble = el("p", { class: "trouble", role: "alert" });
  /** Where what is too large for a message goes instead. */
  const larger = el("div", { class: "acts", hidden: "" });
  let putting: readonly PickedFile[] | undefined;
  function puts(files: readonly PickedFile[] | undefined): void {
    if (files === putting) return;
    putting = files;
    larger.hidden = files === undefined;
    const it = files?.length === 1 ? "it" : "them";
    const thread = isShared(named) ? named : undefined;
    larger.replaceChildren(...(files ? [button(`Put ${it} in Files${thread ? ` and offer ${it} here` : ""}`, () => ground.go({ page: "files", puts: { files, ...(thread !== undefined && { thread }) } }))] : []));
  }
  /** Why nothing can be sent just now, though it can be written. */
  const waits = el("div", { class: "waits quiet", role: "status", hidden: "" });
  const body = el("textarea", { rows: "2", "aria-label": "Message" });
  /** Who reads what is written. It stands there whatever is in the box. */
  const readers = el("p", { class: "readers quiet", id: "message-readers" });
  /** The same as it becomes another, for whoever does not see it: said once for each change, and not as the thread opens. */
  const readersNow = el("p", { class: "unseen", role: "status" });
  const files = icon("Attach files", "attach", chooseFiles);
  const chosen = el("div", { class: "chosen", hidden: "" });
  const aside = el("input", { type: "checkbox" });
  /** The tick that has what is written go to the person's Aqua alone, with its words: both are pressed for it. */
  const asides = el("label", { class: "aside" }, aside, " Ask my Aqua alone");
  const send = button("Send", () => say(), { class: "send" });
  const stop = button("Stop", () => void thread.stop(), { hidden: "" });
  const pictures = new Pictures();
  /** The bytes of what was attached here, by the message that carried them: they are shown as they were, and not read back. */
  const sentHere = new Map<string, readonly Attachment[]>();
  /** Each thing in the thread as it is drawn: what did not change is not drawn anew. */
  let shown = new Map<number, Shown>();
  /** The time zone that the times are shown in. */
  let zone = zoneNow();
  /** The thread's tiles, once it is known which thread this is: the thread and its canvas draw the same ones. */
  let tiles: Tiles | undefined;
  let known = named;
  /** Nobody looks at it any more: a picture that comes now would be let go by nobody. */
  let over = false;
  /** Its person was let out: as this page says from then on, until it is opened anew. */
  let isOut = false;
  /** That it did not open was told. */
  let toldUnopened = false;
  /** The thread's canvas, once it is known which thread this is. */
  let canvas: CanvasView | undefined;
  /** Those that are going, and those that did not go. */
  const unsent = el("div", { class: "unsent", hidden: "" });
  /** Looks again once one that is on its way has been so for long enough to say it. */
  let looksAgain: ReturnType<typeof setTimeout> | undefined;
  /** Whether the canvas was told that what is picked out goes with the words. */
  let attached = false;
  const points = el("div", { class: "pointing quiet", role: "status", hidden: "" });
  const talk = el("section", { class: "talk", id: "thread-messages", "aria-label": "Messages" });
  const board = el("section", { class: "board", "aria-label": "Thread canvas", hidden: "" });
  /** In a hand one of the two is shown at a time, and these choose which. On a desk both stand side by side. */
  const messagesTab = button("Messages", () => shows("talk"));
  messagesTab.replaceChildren(aquaFace(), "Messages");
  const boardTab = button("On the canvas", () => shows("board"));
  const tabs = el("div", { class: "tabs", role: "group", "aria-label": "What is shown", hidden: "" }, messagesTab, boardTab);
  /** What is said at a way to the messages or to the canvas of what goes on there out of sight. */
  const unseen = sayings();
  const panes = el("div", { class: "panes", "data-shows": "talk" }, talk, board);
  /** The way to a canvas that nothing lies on, and away from it again: once something does, the canvas is there by itself. */
  const wayIn = button("Canvas", () => (isOpen ? (folds(), focuses(wayIn)) : unfolds("hand")), { class: "canvas-way", title: "Open this thread's canvas", "aria-pressed": "false", hidden: "" });
  wayIn.replaceChildren(symbol("canvas"), el("span", {}, "Canvas"));
  /** Said in a bar of its own over the box while something lies on a canvas that has not come: its person reads further up, or has something typed. */
  const comes = el("p", { class: "canvas-comes quiet", role: "status", hidden: "" }, "New on the canvas. ", button("Show canvas", () => unfolds("hand")));
  /** Whether the canvas has its place in the thread. */
  let isOpen = false;
  /** Whether its person gave it that place: what they opened stays, whatever the home then says. */
  let isTheirs = false;
  /** Whether a pointer is held down in the messages: a selection may be being drawn. */
  let isHeld = false;
  /** Whether something lies on a canvas that has not come, and neither it nor the word of it is there yet. */
  let isComing = false;
  /** Whether anything lies on it, once the home has said. */
  let holds: boolean | undefined;
  /** The panel's own controls. They have no use until there is a canvas beside it. */
  const panel = el("div", { class: "pane-tools", hidden: "" });
  const pin = icon("Keep beside the canvas", "pin", () => {
    pinned = !pinned;
    keepBeside();
    canvas?.resize();
  });
  // Its title says how it stands and what a press does, so it has a name besides.
  pin.setAttribute("aria-label", "Keep beside the canvas");
  const toggle = button("Hide messages", () => {
    keepMessages(panes.hasAttribute("data-canvas-wide"));
    canvas?.resize();
    focuses(toggle);
  }, { class: "pane-toggle", "aria-controls": "thread-messages" });
  const outlined = button("Outline", () => {
    if (outline(!board.hasAttribute("data-outlined"))) focuses(canvas?.element.querySelector<HTMLElement>(".cv-outline ul"));
  }, { class: "outline-toggle", title: "Everything on this canvas, by name", "aria-expanded": "false" });
  outlined.replaceChildren(symbol("list"), el("span", {}, "Outline"));
  board.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || !board.hasAttribute("data-outlined") || !(event.target as Element).closest(".cv-outline, .cv-bar")) return;
    outline(false);
    focuses(outlined);
  });

  /** The bar of the canvas's own controls, where the way to the outline stands, and the way back to messages that are hidden. */
  const bar = () => canvas?.element.children[0];

  function outline(open: boolean): boolean {
    board.toggleAttribute("data-outlined", open);
    outlined.setAttribute("aria-expanded", String(open));
    return open;
  }

  function keepBeside(): void {
    panes.toggleAttribute("data-pinned", pinned);
    pin.setAttribute("aria-pressed", String(pinned));
    pin.setAttribute("title", pinned ? "Beside the canvas: press to lay it over the canvas" : "Over the canvas: press to keep it beside the canvas");
  }

  function keepMessages(open: boolean): void {
    const label = open ? "Hide messages" : "Show messages";
    panes.toggleAttribute("data-canvas-wide", !open);
    toggle.setAttribute("aria-expanded", String(open));
    toggle.replaceChildren(symbol(open ? "close" : "threads"), el("span", {}, label));
    if (open) panel.append(toggle);
    else bar()?.prepend(toggle);
    looked();
  }

  /** Whether the messages are out of sight, with the canvas in their place. */
  const isAway = () => (ground.posture() === "hand" ? panes.getAttribute("data-shows") === "board" : panes.hasAttribute("data-canvas-wide"));
  /** That the thread's tiles are followed no more is said over the messages, and over the canvas while those are out of sight. */
  function tellStopped(): void {
    if (!tiles) return;
    const pane = isAway() ? canvas?.element.querySelector(".cv-banner") : talk;
    // Where it stands already it is left: put there anew it would be read out again, and lose the keyboard.
    if (tiles.stopped.parentElement === pane) return;
    if (pane === talk) talk.prepend(tiles.stopped);
    else pane?.append(tiles.stopped);
  }

  /** The newest that was drawn while the messages were in sight. */
  let read = 0;
  /** Until when nothing counts as seen: what lay over the messages may be gone because its person is on their way elsewhere. */
  let seesFrom = 0;
  const still = uncovered(() => {
    seesFrom = Date.now() + UNCOVERED_MS;
    (setTimeout(sees, UNCOVERED_MS) as { unref?(): void }).unref?.();
  });

  /** How much of the thread is below what they see. */
  const left = () => said.scrollHeight - said.scrollTop - said.clientHeight;
  const isAtEnd = () => left() < 48;
  /** Whether its person is at the end of the thread, and stays there whatever comes or gets its height later: a picture, a text, an answer that is still written. */
  let follows = true;
  /** Where the thread stood when that was last looked at, and how high its lines and its own box were. */
  let [top, lines, box] = [0, 0, 0];
  function notes(is: boolean): void {
    [follows, top, lines, box] = [is, said.scrollTop, said.scrollHeight, said.clientHeight];
  }
  /** When its person last moved the thread by hand, and which way: up (-1), down (1), or wherever what they went to is (0). */
  let hand = { at: -Infinity, way: 0 };
  const byHand = (way: number) => void (hand = { at: performance.now(), way });
  /** A wheel over the messages. With Ctrl it makes the page larger, and sideways it moves a line alone. */
  const wheeled = ({ deltaY, ctrlKey }: WheelEvent) => void (deltaY !== 0 && !ctrlKey && byHand(Math.sign(deltaY)));
  /** How high up the one finger was that lies on the messages: what it draws down goes up. */
  let finger: number | undefined;
  function fingered({ touches }: TouchEvent): void {
    const [at, was] = [touches.length === 1 ? touches[0]?.clientY : undefined, finger];
    finger = at;
    if (at !== undefined && was !== undefined && at !== was) byHand(Math.sign(was - at));
  }
  /** When Tab went down last. */
  let tabbed = -Infinity;
  /** A key that moves what is read, where it is no field's or button's own. */
  function steers(event: KeyboardEvent): void {
    const { key, shiftKey, target } = event;
    if (isTab(event)) tabbed = performance.now();
    const [at, way] = [target as HTMLElement, WAYS[key]];
    if (way === undefined || !(said.contains(at) || at.contains(said)) || at.closest("input, textarea, select") || (key === " " && at.closest("button, summary"))) return;
    byHand(key === " " && shiftKey ? -1 : way);
  }
  /** Whether a move of the thread by `went` is their hand's: they hold its scroll bar, or moved it that way a moment ago. */
  const isByHand = (went: number) => isHeld || (performance.now() - hand.at < HAND_MS && [0, Math.sign(went)].includes(hand.way));
  function toEnd(): void {
    reads = undefined;
    said.scrollTop = said.scrollHeight;
    notes(true);
  }
  /** Where its person reads, as lines went that they had before them: the first that was in view, how far below the edge it stood, and the `last` of the thread. They are had there again, and stay there until somebody moves the thread or all of it is before them. */
  let reads: { place: number; below: number; last: number } | undefined;
  /** Lines go, and the same may be drawn anew: all of them do where the thread is read from its start. */
  function keepsPlace(): void {
    for (const file of filed.values()) file.keepsPlace();
    for (const { view } of laid.values()) view.keepsPlace();
    if (said.contains(document.activeElement)) keyboard = document.activeElement as HTMLElement;
    // While the thread comes in again more lines go, as what an Aqua said is signed: where they read is known by then.
    if (follows || reads || said.clientHeight === 0) return;
    const last = [...shown.keys()].at(-1) ?? 0;
    const edge = said.getBoundingClientRect().top;
    for (const [place, { element }] of shown) {
      const { top: from, bottom } = element.getBoundingClientRect();
      if (bottom > edge) return void (reads = { place, below: from - edge, last });
    }
  }
  /** What had the keyboard in a line that went. It has it again once it stands in another, as a question's field does, unless its person went on to something else meanwhile. */
  let keyboard: HTMLElement | undefined;
  /** Has them at that line again as soon as it is there. Where it is gone, or ends before what they read of it, what stands in its place is at the edge. Once the thread is as long as it was and they are at its end, they follow it. */
  function takesPlace(): void {
    if (!reads || said.clientHeight === 0) return;
    const { place, below: stood, last } = reads;
    const [at, line] = [...shown].find(([one]) => one >= place) ?? [];
    if (line) {
      const { top: from, height } = line.element.getBoundingClientRect();
      const isThere = at === place && height + stood > 0;
      said.scrollTop += from - said.getBoundingClientRect().top - (isThere ? stood : Math.max(stood, 0));
    }
    const isThrough = ([...shown.keys()].at(-1) ?? 0) >= last && left() < 2;
    if (isThrough) reads = undefined;
    notes(isThrough);
  }
  /**
   * Looks where they are. What their hand does counts at once: up, however little, they follow the thread no more, and
   * down they do once they are at its end. Any other move that comes with another size of the lines or of their box is
   * the browser's, and whoever followed the thread does so yet: it pulls the thread up as there is less to scroll, and
   * may hold a line in its place, and says so only once something else may have grown. Without another size somebody
   * went there in a way that no hand is seen in, as by a search or a screen reader. Where the messages are not shown
   * they are where they were.
   */
  function looksWhere(): void {
    if (said.clientHeight === 0) return;
    const went = said.scrollTop - top;
    if (Math.abs(went) <= 1) {
      // Nobody moved it, or so slowly that it is told only with the next look. Where nothing is left below, they are at the end, unless not all lines are there yet.
      if (!reads && !follows && left() < 2) notes(true);
      return;
    }
    reads = undefined;
    const isThere = went > 0 ? isAtEnd() : left() < 2;
    const isOther = said.scrollHeight !== lines || said.clientHeight !== box;
    notes(isThere || (follows && !isByHand(went) && (isAtEnd() || isOther)));
  }
  function scrolled(): void {
    looksWhere();
    sees();
    tellBelow();
  }
  /** Hears of each line, and of the thread itself, that it has another size, before that is on the screen. */
  const sizes = new ResizeObserver(() => {
    if (follows) return toEnd();
    takesPlace();
    // A window that holds all of it now has nothing that moves, and nobody else would say so.
    if (follows) scrolled();
  });
  sizes.observe(said);

  /** The last of what was said when the end of the thread was last in view. */
  let ended = 0;
  /** The way to what was said since, while its person reads further up: it stays where they are, and says so at the foot. */
  const below = button("New ↓", toEnd, { class: "said-below", "aria-label": "New messages further down", hidden: "" });
  function tellBelow(): void {
    const last = thread.state.items.at(-1)?.place ?? 0;
    if (!reads && isAtEnd()) ended = last;
    below.hidden = last <= ended;
  }

  /** Tells how far its person has seen it: to its end, where that is in their view and they are at this window. */
  function sees(): void {
    if (over || isAway() || isCovered(said) || Date.now() < seesFrom || thread.last === 0 || document.visibilityState === "hidden" || !document.hasFocus()) return;
    if (!reads && isAtEnd()) kept.sees?.(thread.last);
  }

  /** Says at the way back to the messages what goes on there while they are out of sight. */
  function tellNews(): void {
    const { items, turn } = thread.state;
    const last = items.at(-1)?.place ?? 0;
    const away = isAway();
    if (!away) read = Math.max(read, last);
    const news = !away ? undefined : thread.waits ? "waiting" : thread.working ? "working" : last > read ? "new" : undefined;
    for (const way of [toggle, messagesTab]) {
      if (news) way.setAttribute("data-news", news);
      else way.removeAttribute("data-news");
      unseen.of(way, news && NEWS[news](answered(thread.waits)));
    }
    toggle.setAttribute("title", news ? NEWS[news](answered(thread.waits)) : (toggle.textContent ?? ""));
  }

  /** The messages may have come into sight or gone out of it: by a press, or because the window is a hand's now, or a desk's. */
  function looked(): void {
    tellNews();
    tellStopped();
    sees();
  }

  function shows(pane: "talk" | "board"): void {
    panes.setAttribute("data-shows", pane);
    if (pane === "board") news(false);
    for (const [nth, tab] of [...tabs.children].entries()) tab.setAttribute("aria-pressed", String((nth === 0) === (pane === "talk")));
    looked();
    canvas?.resize();
  }

  /** How the window was when it was last looked at. */
  let stood = ground.posture();
  /** What has the keyboard in the messages or on the canvas. A narrow window hides one of the two, which may take the keyboard from it before the window says that it is narrow: what lost it so is still meant here. */
  let hands: HTMLElement | undefined;
  panes.addEventListener("focusin", ({ target }) => void (hands = target as HTMLElement));
  panes.addEventListener("focusout", () => void (hands?.checkVisibility() && (hands = undefined)));
  /** The window is another size. As it becomes a hand's, where one of the two is shown, that is the one that its person is at: in the messages by whatever has the keyboard, and on the canvas by a field that they write in. */
  function resized(): void {
    const was = stood;
    stood = ground.posture();
    const at = hands as (HTMLElement & { type?: unknown }) | undefined;
    const is = at?.tagName.toLowerCase();
    const writes = is === "textarea" || (is === "input" && !["checkbox", "radio"].includes(String(at?.type)));
    if (was === "hand" || stood !== "hand" || !at || !(talk.contains(at) || (writes && board.contains(at)))) return looked();
    shows(talk.contains(at) ? "talk" : "board");
    if (document.activeElement !== at) focuses(at, { preventScroll: true });
  }

  const thread = new Thread(kernel, drawsSoon, named, people.me?.person, live);
  /** Changes what is being written, and nothing of any other draft. */
  const write = (change: Partial<Draft>) => {
    desk.write({ ...desk.draft, ...change });
    composes();
  };

  /** What each part of the desk was drawn of. */
  const drawnOf = new Map<HTMLElement, readonly unknown[]>();
  /** Draws a part anew where it is of something else than before, and leaves it alone otherwise: the thread is drawn with whatever comes, and its person may have the keyboard at a button there. */
  function redraws(part: HTMLElement, of: readonly unknown[], makes: () => Node[]): void {
    const was = drawnOf.get(part);
    if (was?.length === of.length && was.every((one, nth) => one === of[nth])) return;
    drawnOf.set(part, of);
    part.replaceChildren(...makes());
  }

  /** Takes a file off what is being written. Its button goes with it, so whoever pressed that has the keyboard at the file that stands in its place, or at the last, and at their message where none is left. */
  function takesOff(file: Attachment, nth: number): void {
    write({ files: desk.draft.files.filter((held) => held !== file) });
    const left = desk.draft.files.length;
    focuses(left === 0 ? body : (chosen.children[Math.min(nth, left - 1)] as HTMLElement));
  }

  /** Shows what lies on the thread's desk: what is being written, and what did not go. */
  function composes(): void {
    const { draft: { text, aside: alone, files: carried, pointing: to }, going, last, picking, isOver } = desk;
    if (body.value !== text) body.value = text;
    body.disabled = aside.disabled = isOver;
    files.disabled = isOver || picking !== undefined;
    aside.checked = alone;
    body.setAttribute("placeholder", !isShared(named) ? ["Say something", answering()].filter(Boolean).join(" to ") : alone ? "Ask something" : "Say something");
    if (isShared(named) && readers.getAttribute("data-alone") !== String(alone)) {
      const says = alone ? "Only you and your Aqua read this" : "Everyone in this thread reads this";
      // Who reads the next message changed, by the tick or since one for the Aqua alone was sent: whoever hears the page is told.
      if (readers.hasAttribute("data-alone")) readersNow.textContent = says;
      readers.setAttribute("data-alone", String(alone));
      readers.replaceChildren(alone ? aquaFace() : symbol("shared"), says);
    }
    chosen.hidden = carried.length === 0 && !picking;
    redraws(chosen, [picking !== undefined, ...carried], () => {
      // Two files may have one name: each is known by where it lies.
      const names = apart(carried.map(({ name }, nth) => [String(nth).padStart(6, "0"), name]));
      return [...carried.map((file, nth) => button(`${names[nth]?.[1]} ×`, () => takesOff(file, nth), { "aria-label": `Take ${names[nth]?.[1]} off` })), ...(picking ? [el("span", { class: "quiet", role: "status" }, "Waiting for the files you choose."), button("Don’t attach", () => desk.without())] : [])];
    });
    // What goes with the words is said above them, with the way to leave it out.
    const many = to?.nodes.length ?? 0;
    points.hidden = many === 0;
    redraws(points, [many], () => (many === 0 ? [] : [
      symbol("canvas"), el("div", {}, el("strong", {}, "Pointing"), ` · ${many === 1 ? "1 Canvas item" : `${many} Canvas items`}`),
      // It stays picked out.
      button("Leave it out", () => (write({ pointing: undefined }), focuses(body)), { "aria-label": "Leave it out of the next message" }),
    ]));
    if (attached !== many > 0) canvas?.attached((attached = many > 0));
    const late = lateOf(going);
    const { holds } = desk;
    unsent.hidden = late.length === 0 && desk.unsent.length === 0;
    redraws(unsent, [desk.live, isKnown(), holds, ...late.flatMap((one) => [one, one.left, one.why]), ...desk.unsent.flatMap((one) => [one, one.why, one.lost])], () => {
      const waiting = drawGoing(late);
      const others = desk.unsent.filter((one) => one !== holds).map(drawUnsent);
      // Those that wait for one that was given back stand right below it.
      return holds ? [...others, drawUnsent(holds), ...waiting] : [...waiting, ...others];
    });
    trouble.textContent = (isOut && thread.state.isUnopened ? UNSEATED : thread.state.trouble) ?? refused ?? last?.why ?? "";
    puts(last?.tooLarge);
    send.disabled = picking !== undefined || isOver || !isKnown() || !hasMessage(text, carried);
  }

  /**
   * Those that its person sent and that are not said yet. Out of reach they stand there from the press on, with that they
   * wait and for what: nothing that was sent is ever out of sight. So do those that wait for one that was given back, and
   * one that the home is asked again for. In reach one is in the thread within a moment, and is said to be on its way only
   * where that takes longer.
   */
  function lateOf(going: readonly Going[]): Going[] {
    clearTimeout(looksAgain);
    looksAgain = undefined;
    const now = Date.now();
    // All of them where they wait for something that is said there: for the home, for the one above, or for the home to be asked again.
    const waits = !desk.live || desk.holds !== undefined || going.some(({ why }) => why !== undefined);
    const late = going.filter(({ since }) => waits || now - since >= ON_ITS_WAY_MS);
    const next = going.find((one) => !late.includes(one));
    if (next && !over) {
      looksAgain = setTimeout(composes, next.since + ON_ITS_WAY_MS - now);
      (looksAgain as { unref?(): void }).unref?.();
    }
    return late;
  }

  /** The `late` ones, as they stand there. */
  function drawGoing(late: readonly Going[]): HTMLElement[] {
    if (late.length === 0) return [];
    const [it, they] = desk.holds
      ? ["Waiting for the message above. It sends once you send that again or discard it.", "Waiting for the message above. They send, in this order, once you send that again or discard it."]
      : ["Waiting to be sent. It sends automatically once this CYFR is back in reach.", "Waiting to be sent. They send automatically, in this order, once this CYFR is back in reach."];
    const says = desk.live && !desk.holds ? "On its way:" : late.length === 1 ? it : they;
    return [el("div", { role: "group", "aria-label": "Waiting to be sent" },
      el("p", { role: "status" }, el("strong", {}, says)),
      ...late.map((one) => {
        const whom = isShared(named) && (one.draft.aside ? "For your Aqua alone: " : "For everyone in this thread: ");
        // One that has left may have been said: only what never left is taken back.
        return el("div", { class: "going" },
          ...brief(one.draft, whom && el("strong", {}, whom)),
          // What the home said, where that was nothing of this one.
          ...(one.why === undefined ? [] : [el("p", {}, `${one.why} It is tried again automatically.`)]),
          ...(one.left ? [] : [el("div", { class: "acts" }, button("Take back", () => desk.back(one)))]),
        );
      }),
    )];
  }

  /** One that did not go, with whom it is for, as it was written: it is sent again as that, or dropped. */
  function drawUnsent(one: Unsent): HTMLElement {
    const whom = isShared(named) && (one.draft.aside ? "For your Aqua alone: " : "For everyone in this thread: ");
    const again = button("Send again", () => say(one));
    again.disabled = !isKnown();
    // Of one whose answer was lost nobody knows whether it was said: it is not called unsent.
    const what = one.lost ? "It isn’t known whether this was sent." : "Not sent.";
    return el("div", { role: "group", "aria-label": one.lost ? "Not known whether it was sent" : "Not sent" },
      el("p", { role: "alert" }, el("strong", {}, what), ` ${one.why}`),
      ...brief(one.draft, whom && el("strong", {}, whom)),
      el("div", { class: "acts" }, again, button("Discard", () => desk.drop(one))),
    );
  }

  /** What one is, after `says`: its words, of which the first are shown where they are many, and below them how many files go with it, and which. */
  const brief = ({ text, files }: Draft, says: Child): HTMLElement[] => {
    const carried = files.length > 0 && `${files.length === 1 ? "1 file" : `${files.length} files`}: ${files.map(({ name }) => name).join(", ")}`;
    return [text, carried].filter((line) => line !== false && line !== "").map((line, nth) => el("p", { class: "quiet" }, nth === 0 && says, line));
  };

  /** The thread's own element, once it is made. */
  let root: HTMLElement | undefined;
  /** Says on the thread whether it shows what its person does first: what stands on that page stands nowhere else on it. The page knows, and no engine has to work it out of what is in it. */
  const marks = () => void root?.toggleAttribute("data-first", begins !== undefined && !blank.hidden);
  function showHistory(state: State): void {
    const hasItems = state.items.length > 0;
    if (hasItems || state.turn !== undefined) empty = false;
    blank.hidden = !live || !empty;
    begins?.shown(!blank.hidden);
    marks();
    if (!isShared(named) && !begins) sends.textContent = ["Send a message to start working", answering()].filter(Boolean).join(" with ") + ".";
    history.hidden = hasItems || !blank.hidden || state.trouble !== undefined;
    history.textContent = history.hidden ? "" : live
      ? "Messages appear here as they come."
      : "This CYFR is out of reach. This thread’s messages show once it is back.";
  }

  /** What is picked out goes with what is being written. */
  function pointing(to: Pointing | undefined, by: "hand" | "home" = "hand"): void {
    // What left the canvas is taken out of what goes with the words. Where nothing goes with them, because it was sent or left out, nothing is put there by it.
    if (by === "home" && desk.draft.pointing === undefined) return;
    write({ pointing: to });
  }

  /** Whether words are an Aqua's or the home's, and so Markdown. What a person wrote is shown as they wrote it. */
  const isMarkdown = ({ mine, author }: Said): boolean => !mine && author !== undefined && !("person" in author);

  /** The newest of what stands in the thread, as a world tells it. What the home says in an Aqua's place nobody said. */
  const spoken = (): Spoken[] =>
    thread.state.items.filter((item): item is Exclude<Item, { stopped: true }> => !("stopped" in item) && !("said" in item && item.said.waits !== undefined)).slice(-LIGHTS).map((item) => ("said" in item ? { id: String(item.place), who: item.said.mine ? "You" : signs(item, item.said.author), says: spokenText(item.said), ...(isMarkdown(item.said) ? { isMarkdown: true } : {}), ...(item.said.at === undefined ? {} : { at: item.said.at }) } : { id: String(item.place), who: signs(item, item.tile.author), says: item.tile.title, at: item.tile.at }));

  /** Shows a message where it stands among the others, wherever they were. */
  function showMessage(id: string): void {
    keepMessages(true);
    shows("talk");
    const element = shown.get(Number(id))?.element;
    if (!element) return;
    element.setAttribute("tabindex", "-1");
    element.scrollIntoView({ block: "center" });
    focuses(element, { preventScroll: true });
  }

  /** Draws the canvas of the thread this is, over the application's one way out: read, followed and written as the home has it. */
  function draws(of: string): void {
    tiles = new Tiles(kernel, of, live, desk.answers);
    canvas = canvasView({
      port: canvasPort(kernel),
      tiles,
      drafts: desk.forms,
      thread: of,
      live,
      shared: isShared(of),
      name: (person) => people.name(person),
      asks: ground.asks,
      elsewhere: () => ground.elsewhere(),
      posture: ground.posture,
      appearance: ground.appearance,
      messages: spoken,
      showMessage,
      pointed: pointing,
      holds: (some) => lies(some, of),
      // Nothing is sent by it: the words are the person's to write, to their own Aqua alone, with what they asked about.
      askAqua(about) {
        write({ pointing: about, aside: true });
        keepMessages(true);
        shows("talk");
        focuses(body);
      },
    });
    board.replaceChildren(canvas.element);
    // The bar's own menu stays its last: the way to the outline stands before it.
    bar()?.insertBefore(outlined, canvas.element.querySelector(".cv-more"));
    ways();
    // Until the home has said, it stands as it last stood on this page.
    if (lain.has(of)) unfolds("home");
  }

  /**
   * Gives the canvas its place. By its person's `hand` it has the keyboard,
   * and in a hand the window; as the `home` says that something lies there
   * nothing of that moves.
   */
  function unfolds(by: "hand" | "home"): void {
    comes.hidden = true;
    isComing = false;
    isTheirs ||= by === "hand";
    if (!isOpen) {
      // Whoever followed the thread is at its end after it: every line is laid out anew as the canvas takes its room.
      const followed = follows;
      isOpen = true;
      board.hidden = tabs.hidden = panel.hidden = false;
      element.classList.add("drawn");
      wayIn.setAttribute("aria-pressed", "true");
      ways();
      tellStopped();
      canvas?.resize();
      if (followed) toEnd();
    }
    if (by === "home") return;
    shows("board");
    focuses(canvas?.element.querySelector<HTMLElement>(holds ? ".cv-bar button:not([hidden])" : ".cv-add summary"));
  }

  /**
   * Whether its person has their hands in the messages: something typed in
   * the box, an answer half written in a question's own field, wherever the
   * keyboard is by now, or words that are selected or being selected. None of
   * that is moved under them.
   */
  function isBusy(): boolean {
    const writes = () => [...laid.values()].some(({ view }) => view.isBegun());
    return hasMessage(body.value, desk.draft.files) || writes() || selects() || isHeld;
  }

  /** Whether words of the messages are selected. */
  function selects(): boolean {
    const picked = getSelection();
    return picked !== null && !picked.isCollapsed && picked.anchorNode !== null && talk.contains(picked.anchorNode);
  }

  /** Marks the way to the canvas in a hand's row as a thread with something new is marked, until its person has looked there. */
  function news(some: boolean): void {
    if (some) boardTab.setAttribute("data-news", "new");
    else boardTab.removeAttribute("data-news");
    unseen.of(boardTab, some && "New on the canvas");
  }

  /** The pointer that was held down in the messages is let go, wherever that was: a release outside this page is told by nothing but the next move without a button. */
  function released(): void {
    if (!isHeld) return;
    isHeld = false;
    settles();
  }
  const unheld = (event: PointerEvent) => void (event.buttons === 0 && released());

  /** The way in stands until the canvas is there with something on it. Where it had the keyboard as it goes, the message box has it. */
  function ways(): void {
    const had = document.activeElement === wayIn;
    wayIn.hidden = canvas === undefined || (holds === true && isOpen);
    if (had && wayIn.hidden) focuses(body);
  }

  /** Takes an empty canvas away again: the messages have the whole width. */
  function folds(): void {
    isOpen = isTheirs = false;
    board.hidden = tabs.hidden = panel.hidden = true;
    element.classList.remove("drawn");
    wayIn.setAttribute("aria-pressed", "false");
    keepMessages(true);
    shows("talk");
  }

  /**
   * The home said whether anything lies on the canvas. What lies there
   * brings it where its person is at the thread's end with their hands out
   * of the messages, the first time the home says so as every later time.
   * Anywhere else it waits for their word, so that nothing they read, type
   * or select moves. It does not go again as the last thing goes.
   */
  function lies(some: boolean, of: string): void {
    const isFirst = holds === undefined;
    holds = some;
    if (some) lain.add(of);
    else lain.delete(of);
    comes.hidden = true;
    // It stood open as this page last knew it, and the home says that nothing lies there now. What its person opened, or is in, stays.
    if (!some && isFirst && isOpen && !isTheirs && !board.contains(document.activeElement)) folds();
    ways();
    // In a hand, what came to lie there since the thread was opened is new to whoever looks at the messages, until they have looked.
    if (some && !isFirst && ground.posture() === "hand" && panes.getAttribute("data-shows") !== "board") news(true);
    isComing = some && !isOpen;
    settles();
  }

  /**
   * Brings a canvas that is due, or the word that it waits. Neither comes
   * while a pointer is held down in the messages or words are selected
   * there, since the word takes room over the box too: it is looked at
   * again as the pointer is let go and as the selection changes.
   */
  function settles(): void {
    if (!isComing || isHeld || selects()) return;
    isComing = false;
    // Where they are is looked at now: a place they have just gone to may not have been told yet.
    looksWhere();
    if (follows && !isBusy()) unfolds("home");
    else comes.hidden = false;
  }

  /** To whoever was let out, nothing says any more who reads it, and nothing of it can be changed. That it did not open is no word of that: the home says who sits there. */
  function outs(): void {
    const { isOver, isUnopened } = thread.state;
    if (isOut || !(isOver || (isUnopened && is.over))) return;
    isOut = readers.hidden = true;
    body.removeAttribute("aria-describedby");
    tools?.ends();
    head();
    if (isOver) kept.changed({ over: true });
  }

  /** Whether its person wrote here since it was opened: what comes from then on is new to them. */
  let wrote = false;
  /** The last place that was drawn: where the thread is read from its start, what comes up to there is nothing new. */
  let latest = 0;
  /** What came was not drawn yet. */
  let isDue = false;
  /** Draws all that comes until the screen is drawn next at once: a thread that opens is told of each thing in it by itself. Where no screen is drawn, as in a window behind another, it waits no longer than `UNSEEN_MS`. */
  function drawsSoon(): void {
    if (isDue) return;
    isDue = true;
    const draws = () => void (isDue && !over && draw(thread.state));
    requestAnimationFrame(draws);
    (setTimeout(draws, UNSEEN_MS) as { unref?(): void }).unref?.();
  }

  function draw(state: State): void {
    isDue = false;
    // What the home sends of it says that its person sits there again.
    if ((isOut || kept.over) && thread.last > 0 && !state.isOver && !state.isUnopened) return kept.changed({ over: false });
    const isTold = toldUnopened;
    toldUnopened = state.isUnopened === true;
    if (toldUnopened && !isTold) kept.changed({});
    outs();
    if (state.thread && !known) {
      kept.known((known = state.thread));
      draws(known);
    }
    // They may have gone somewhere since the page was last told.
    looksWhere();
    const stay = new Set(state.items);
    if ([...shown.values()].some(({ item }) => !stay.has(item))) keepsPlace();
    const now = new Map(state.items.map((item) => [item.place, shown.get(item.place)?.item === item ? (shown.get(item.place) as Shown) : drawItem(item)]));
    const isNew = now.size !== shown.size || [...now].some(([place, held]) => shown.get(place) !== held);
    // What its person sent from here is shown to them as it comes, wherever they had scrolled to: what others say meanwhile leaves the view where it is.
    const own = [...now].filter(([place, { item }]) => !shown.has(place) && "said" in item && item.said.mine).length;
    const isSent = sending > 0 && own > 0;
    if (isSent) [sending, wrote] = [Math.max(0, sending - own), true];
    const newest = [...now.keys()].at(-1) ?? 0;
    const came = wrote && follows && own === 0 ? [...now].filter(([place, { item }]) => place > latest && "said" in item) : [];
    latest = Math.max(latest, newest);
    for (const [place, held] of shown) {
      if (now.get(place) === held) continue;
      held.element.remove();
      sizes.unobserve(held.element);
    }
    for (const [place, { element }] of now) if (shown.get(place)?.element !== element) sizes.observe(element);
    shown = now;
    const here = zoneNow();
    if (zone !== here) for (const { dated } of now.values()) dated();
    zone = here;
    let before: string | undefined;
    for (const { said } of now.values()) {
      if (!said) continue;
      said.begins(said.day !== before);
      before = said.day;
    }
    if (isNew) {
      // Each new one is put where it belongs, and those that are there are left alone: put in anew, all of them would be laid out again and read out again.
      let next = said.firstElementChild;
      for (const { element } of now.values()) {
        if (element === next) next = next.nextElementSibling;
        else said.insertBefore(element, next);
      }
      for (const file of filed.values()) file.takesPlace();
      for (const { view } of laid.values()) view.takesPlace();
      if (keyboard?.isConnected) {
        if (document.activeElement === document.body) focuses(keyboard, { preventScroll: true });
        keyboard = undefined;
      }
      canvas?.spoke();
    }
    showHistory(state);
    // Who answers this one. Who answers next is as the one it is with stands now.
    const who = answered();
    const failed = whyNot(state.turn, who);
    // Where nothing is at fault, nothing says that they could not answer: neither while it is found out why that is.
    const unsaid = state.turn?.why !== undefined && failed === undefined;
    const did = failed?.whole ? failed.says : unsaid ? "" : [`${who} couldn’t answer.`, failed?.says].filter(Boolean).join(" ");
    // One that was answered since, or failed, takes nothing from what an older one waits for.
    const { waits } = thread;
    const does = [state.turn?.state === "failed" ? did : "", waits ? `${NEWS.waiting(answered(waits))}.` : thread.working ? `${who} is working…` : ""].filter(Boolean).join(" ");
    const isOnIt = thread.working || waits !== undefined;
    const { asked } = desk;
    if (elsewhere?.of !== asked) attends(asked);
    // The list was read before the one it is with was retired, or brought back.
    const { turn: last } = state;
    if (is.listed?.member !== undefined && last?.state === "working" && last.id !== relisted && (last.by?.as_aqua !== false) !== (is.listed.retired === true)) {
      relisted = last.id;
      kept.stale?.();
    }
    // The role moved, or somebody was called another, where this page did not hear of it: in another window. The home says who a turn is by, and a turn by somebody else as the Aqua than the page takes for it, or by another name, has the crew read again, once.
    if (last?.by && last.id !== recrewed && ((last.by.as_aqua && !isTheAqua(last.by.name)) || calledAs(last.by.name) !== last.by.title)) {
      recrewed = last.id;
      void dressed(kernel).catch(() => undefined);
    }
    const instead = isKnown() && is.listed?.retired === true && `${calledAs(is.listed.member ?? "")} is retired. Your Aqua answers here instead.`;
    const notice = [asked && says(asked), instead, does].filter(Boolean).join(" ");
    const noticeChanged = turnWords.textContent !== notice;
    if (noticeChanged) {
      turnWords.textContent = notice;
      if (!asked) turnWay.replaceChildren(...(failed?.way ? [leads(failed.way)] : []), ...(waits ? [answers()] : []));
      // It stays as it is while other words come to stand before it, and keeps the keyboard.
      else if (turnWay.children[0] !== opens) turnWay.replaceChildren(opens);
    }
    turn.hidden = notice === "";
    turn.setAttribute("data-standing", waits ? "waiting" : "");
    at.hidden = !isOnIt;
    rises.toggleAttribute("hidden", waits !== undefined);
    const of = (waits ?? state.turn)?.by?.name ?? SOUL;
    if (isOnIt && of !== turnOf) at.replaceChildren(face((turnOf = of)), rises);
    composes();
    stop.hidden = !thread.working;
    tellNews();
    // Read while it is at its end, a thread stays there, also as the turn notice takes up room. One that was scrolled back stays where it is.
    if (isSent || (follows && (isNew || noticeChanged))) toEnd();
    else takesPlace();
    // An answer that is longer than there is room for, as it stands last, is read from its beginning. Many that are not, and come at once, are not.
    const room = (said.lastElementChild?.getBoundingClientRect().bottom ?? 0) - said.getBoundingClientRect().top;
    const long = came.find(([, { element }]) => element.getBoundingClientRect().height > room);
    if (long) {
      reads = { place: long[0], below: 0, last: newest };
      takesPlace();
    }
    tellBelow();
    sees();
  }

  /** Follows the thread where `asked` is answered, and that of what was asked before no more. */
  function attends(asked: Asked | undefined): void {
    elsewhere?.thread.end();
    elsewhere = asked && { of: asked, thread: new Thread(kernel, drawsSoon, asked.thread, people.me?.person, live) };
  }

  /** How it goes with what was asked of the person's Aqua alone. A turn that was begun before it is of something else. */
  function says({ message, thread: of }: Asked): string {
    const on = dayIn(of);
    const where = on === day() ? "Today" : `your thread of ${dateOf(on)}`;
    switch (elsewhere?.thread.answering(givenAt(message))?.state) {
      case "answered": return `Your Aqua has answered you in ${where}.`;
      case "waiting":
      case "paused": return `Your Aqua is waiting for you in ${where}.`;
      case "failed": return `Your Aqua couldn’t answer you. See why in ${where}.`;
      case "stopped": return `Your Aqua was stopped before answering you in ${where}.`;
      default: return `Asked your Aqua alone. It answers in ${where}, where only you see it.`;
    }
  }

  /** The way to what their Aqua waits for an answer to, also once that was put off. */
  function answers(): HTMLElement {
    const way: HTMLElement = button("Answer", () => ground.answers(way));
    return way;
  }

  /** A button to where something is put right. */
  function leads([label, to]: Way): HTMLElement {
    return button(label, () => (to === "credential" ? asked(() => kernel.form("secret_form"), "That form couldn’t be opened.") : ground.go(to)));
  }

  /** No browser says that its time zone is another: it is looked at as its person comes back to the page, and with whatever is drawn. */
  const moved = () => void (zone !== zoneNow() && draw(thread.state));

  const drawItem = (item: Item): Shown => ({ item, ...("said" in item ? drawSaid(item.said, item) : "tile" in item ? drawTile(item.tile, item) : drawStopped(item)) });

  /** That a turn was stopped stands with what it was asked, whatever is asked after it. */
  const drawStopped = (item: Item): Omit<Shown, "item"> => ({ element: el("li", { class: "home" }, `${byOf(item)?.title ?? "Your Aqua"} was stopped before answering.`), named() {}, dated() {} });

  /** What waits for an Aqua that cannot begin is said in this page's words, as a turn's failing is, with the way to put it right for as long as it is the last that stands there. */
  function drawWaits(why: Unanswered): Omit<Shown, "item"> {
    const runs = people.me?.administrator === true;
    const words = el("span", {});
    const { way } = unanswered(why, runs, "");
    const element = el("li", { class: "home waits" }, words, way && leads(way));
    // The home says of nobody that they wait: who would answer is who answers here, by what they are called now.
    const named = () => void (words.textContent = unanswered(why, runs, answering() ?? "Your Aqua").says);
    named();
    crewSays(element, named);
    return { element, named, dated() {} };
  }

  function drawSaid(message: Said, item: Item): Omit<Shown, "item"> {
    if (message.waits !== undefined) return drawWaits(message.waits);
    const { id, mine, author, at, attachments = [] } = message;
    const cls = mine ? "mine" : author && "home" in author ? "home" : author && "person" in author ? "peer" : "theirs";
    const by = isShared(known) && !mine ? el("div", { class: "by" }) : undefined;
    const files = attachments.map((file, nth) => fileOf(file, id, nth));
    const sent = () => files.forEach((file) => file.sent());
    const hasWords = messageSendHasWords(message.body);
    const what = hasWords ? (isMarkdown(message) ? drawn(message.body, ground.asks) : [message.body]) : [];
    const line = el("li", { class: cls }, by, ...what, ...files.map(({ element }) => element), hasWords && copyButton("Copy", () => ground.asks.copy(message.body)));
    let whole = when(at);
    /** Whose face stands there. */
    let wears: { of: string; face: Element } | undefined;
    const named = () => {
      const who = mine ? "You" : signs(item, author);
      const of = mine ? undefined : faced(item, author);
      if (of !== wears?.of) {
        wears?.face.remove();
        wears = of === undefined ? undefined : { of, face: face(of) };
        if (wears) line.prepend(wears.face);
      }
      if (by) by.textContent = who;
      else line.setAttribute("data-by", who);
      line.setAttribute("title", [who, whole].filter(Boolean).join(", "));
    };
    people.says(line, named);
    if (at === undefined) return { element: line, named, sent, dated() {} };
    // A thread is drawn with each thing that comes, and long ones are long: the words are made once, for as long as the time zone is the same.
    const made = () => ({ day: new Date(at).toDateString(), time: new Date(at).toLocaleTimeString(undefined, { timeStyle: "short" }) });
    let { day, time } = made();
    let shows: boolean | undefined;
    return {
      element: line,
      named,
      sent,
      dated() {
        whole = when(at);
        ({ day, time } = made());
        shows = undefined;
        named();
      },
      said: {
        get day() {
          return day;
        },
        begins(isFirst) {
          if (shows !== isFirst) (by ?? line).setAttribute("data-at", (shows = isFirst) ? whole : time);
        },
      },
    };
  }

  /** Each file of the thread, by what the home says of it: drawn once, for as long as the thread is open. */
  const filed = new Map<string, DrawnFile>();
  /** The file as it is drawn already, where it is: a line that is drawn anew, as where the home has the thread read from its start, has what its person opened of it, or asked to see and waits for. */
  function fileOf(file: Attached, message: string, index: number): DrawnFile {
    const which = JSON.stringify([message, index, file.name, file.media_type, file.size]);
    const made = filed.get(which) ?? drawFile(file, message, index);
    filed.set(which, made);
    return made;
  }

  /** One file of a message's: what it is, itself once its person asks to see it, and the way to save it. */
  function drawFile(file: Attached, message: string, index: number): DrawnFile {
    const { name, media_type, size } = file;
    const element = el("figure", {});
    // That it is saved is said beside what saved it: the host says where only in its own window.
    const saved = el("span", { class: "quiet", role: "status" });
    const save = button("Save", async () => {
      saved.textContent = "";
      if (await asked(() => kernel.download({ kind: "attachment", thread: known as string, message, index }), "That file couldn’t be saved.")) saved.textContent = ` ${SAVED(ground.bar)}`;
    });
    const label = el("figcaption", { class: "file" }, `${name}, ${bytes(size)} `, save, saved);
    let isReading = false;
    const isShown = () => element.children.length > 1;
    /** Shows it, and puts it away again. It is one button, which stays where it is and can be pressed as its name says: whoever has the keyboard there keeps it. */
    const show = button("Show", async () => {
      if (isReading) return;
      if (isShown()) return puts();
      reads(true);
      const read = await asked(() => attachment(kernel, { thread: known as string, message, index }, () => over), "That file couldn’t be read.");
      reads(false);
      if (read) shows(read);
    });
    // A key that is held presses it once, and does not open and close it over and over.
    show.addEventListener("keydown", (event) => void (event.repeat && event.key === "Enter" && event.preventDefault()));
    /** A button that is disabled lets go of the keyboard: it is said to be, and does nothing meanwhile. */
    const reads = (is: boolean) => {
      isReading = is;
      if (is) show.setAttribute("aria-disabled", "true");
      else show.removeAttribute("aria-disabled");
    };
    // A picture is shown as one, and all else, what is only called a picture too, as the text it is: nothing in a file is run, followed or drawn as a page.
    const picture = picturedAs(media_type, name);
    const asText = (whole: Uint8Array<ArrayBuffer>) => {
      const text = textOf(whole);
      return text === undefined ? el("p", {}, "This file can’t be shown here. Save it to open it elsewhere.") : el("pre", {}, text);
    };
    /** How far down its text its person was. An element that is taken out of the page is at its first line again. */
    let down = 0;
    const text = () => element.querySelector("pre");
    const shows = (whole: Uint8Array<ArrayBuffer>) => {
      down = 0;
      puts(picture ? pictures.show(whole, picture, name, () => [asText(whole)]) : asText(whole));
    };
    /** Has `what` stand over the file's name, or nothing. */
    const puts = (what?: HTMLElement) => {
      for (const made of [...element.children]) if (made !== label) made.remove();
      if (what) element.prepend(what);
      show.textContent = what ? "Hide" : "Show";
    };
    label.append(show);
    element.append(label);
    // Whoever sent a picture from here sees it at once. What its person asked to be shown before that was known is shown, or on its way.
    const sent = () => {
      const here = sentHere.get(message)?.[index]?.base64;
      if (here === undefined || !picture || isReading || isShown()) return;
      show.remove();
      shows(fromBase64(here));
    };
    sent();
    return {
      element,
      sent,
      keepsPlace: () => void (element.isConnected && (down = text()?.scrollTop ?? 0)),
      takesPlace() {
        const shown = element.isConnected && down > 0 && text();
        if (shown) [shown.scrollTop, down] = [down, 0];
      },
    };
  }

  /** Why what was asked of a file or a form last was not done. It stands until something is asked anew, sent, or chosen to go with the words. */
  let refused: string | undefined;
  /** What `does` comes to, or nothing where it was refused, which is said. */
  async function asked<Done>(does: () => Promise<Done>, otherwise: string): Promise<Done | undefined> {
    refused = undefined;
    composes();
    try {
      return await does();
    } catch (error) {
      refused = why(error, otherwise);
      composes();
      return undefined;
    }
  }

  /** Each tile of the thread: drawn once, for as long as the thread is open. */
  const laid = new Map<string, DrawnTile>();
  /** The tile as it is drawn already, where it is: as a file does, it comes into a line that is drawn anew with what its person picked and wrote, for as long as it asks them the same. */
  function tileOf({ id, title, tile_kind, author }: PlacedTile, line: TileLine): TileView {
    const was = laid.get(id);
    if (was) {
      was.line = line;
      if (was.name !== undefined) line.called(was.name);
      line.waits(was.asks);
      return was.view;
    }
    const made: Omit<DrawnTile, "view"> & { view?: TileView } = { line, asks: false };
    made.view = tileView(tiles as Tiles, id, {
      aqua: (person) => made.line.signs({ aqua: person }),
      called: (name) => made.line.called((made.name = name)),
      waits: (is) => made.line.waits((made.asks = is)),
      placed: { title, tile_kind, by: () => made.line.signs(author) },
    });
    laid.set(id, made as DrawnTile);
    return made.view;
  }

  /** A tile where it was put, as the home has it now. A tile is heard of in a thread that is known. */
  function drawTile(tile: PlacedTile, item: Item): Omit<Shown, "item"> {
    const element = el("li", { class: "tile" });
    const called = (name: string) => element.setAttribute("aria-label", name);
    /** An Aqua looks over the edge of what it asks, for as long as that waits. None of the crew does. */
    const above = peek();
    // It comes up once. What is put into the thread anew, as each line is, would begin to move again.
    above.classList.add("comes");
    above.addEventListener("animationend", () => above.classList.remove("comes"));
    let asks = false;
    const looks = () => {
      // The Aqua looks over what is asked as the Aqua, whoever of the crew that is: over nothing that one of them asks as themselves.
      if (asks && "aqua" in tile.author && byOf(item)?.as_aqua !== false) element.prepend(above);
      else above.remove();
    };
    const waits = (is: boolean) => {
      asks = is;
      looks();
    };
    const view = tileOf(tile, { signs: (author) => signs(item, author), called, waits });
    element.append(view.element);
    const dated = () => element.setAttribute("title", when(tile.at));
    dated();
    const named = () => {
      view.named();
      looks();
    };
    people.says(element, named);
    return { element, named, dated };
  }

  /** How many its person sent from here that are not shown yet: more than one may wait for the home to be in reach. */
  let sending = 0;
  /** Sends what is written, or `again` one that did not go. */
  async function say(again?: Unsent): Promise<void> {
    if (!again) desk.write({ ...desk.draft, text: body.value });
    const { text, files } = again?.draft ?? desk.draft;
    // What is written stays, and is sent when its person sends it again, knowing to whom.
    if (!isKnown() || !hasMessage(text, files)) return;
    refused = undefined;
    sending++;
    // Its person has sent what they typed: a canvas that waited for that comes now.
    if (!comes.hidden) unfolds("home");
    const outcome = await desk.send(thread, again);
    if (!outcome || "why" in outcome) return void (sending = Math.max(0, sending - 1));
    // The thread may have said it already, before the home answered or with its answer.
    if (files.length > 0) sentHere.set(outcome.message, files);
    for (const { item, sent } of shown.values()) if ("said" in item && item.said.id === outcome.message) sent?.();
    if (outcome.asked) kept.asked?.(outcome.asked.thread);
  }
  aside.addEventListener("change", () => write({ aside: aside.checked }));
  /**
   * A switch beside the message that a hand pressed hands the keyboard back to the message, with what stands there and the
   * place in it as they were: what is typed next is the message. Left at the tick, its first space would take the tick away
   * again, and what was meant for one's Aqua alone would go to everyone; left at Send or Stop, which are gone or take nothing
   * once they are pressed, it would be lost. A click by a hand counts itself, and one that a key made counts nothing: whoever
   * came to the tick by the keyboard stays there, and Space turns it again. Send hands the keyboard back however it was
   * pressed: whoever sends by Space or Return at it goes on writing. Some browsers give a switch the keyboard only once the
   * click is over, so the message takes it after that.
   *
   * A finger on Stop is the one that hands nothing back: whoever stops an answer on a phone wants to read it, and the
   * keyboard on the screen, which comes up with the message box, would cover it. It stays as it was, down if it was down.
   */
  let isStopTouched = false;
  stop.addEventListener("pointerdown", (event) => void (isStopTouched = event.pointerType === "touch"));
  for (const pressed of [asides, send, stop]) {
    pressed.addEventListener("click", (event) => {
      const isByHand = (event as MouseEvent).detail > 0 && !(pressed === stop && isStopTouched);
      if (isByHand || pressed === send) setTimeout(() => focuses(body, { preventScroll: true }), 0);
    });
  }
  /**
   * At the tick itself Space turns it, and a key that writes goes to the message and is written there: whoever ticked it
   * by the keyboard and types on writes their message, and its first space takes no tick away. The box takes the keyboard
   * as the key goes down, and the browser writes the letter where the keyboard then is. Tab, the arrows and Escape stay
   * the tick's own, and so does a letter with Ctrl, Alt or Meta, which is a command; one that AltGr writes is written.
   */
  aside.addEventListener("keydown", (event) => {
    const writes = event.key.length === 1 && event.key !== " " && !event.isComposing && !event.metaKey && (!(event.ctrlKey || event.altKey) || event.getModifierState("AltGraph"));
    if (writes && !isCovered(asides)) focuses(body, { preventScroll: true });
  });
  body.addEventListener("input", () => write({ text: body.value }));
  body.addEventListener("keydown", (event) => {
    if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
      event.preventDefault();
      // A key that is held says nothing more: it was pressed before what is shown by now.
      if (!event.repeat) void say();
    }
  });

  /**
   * Has files chosen for what is being written. Once they are chosen, or the window was put away, the box has the keyboard
   * again, with the caret where it was: what is typed next is the message, and no key press goes to the button that opened
   * the window. Whoever went on to something else of the page meanwhile keeps that.
   */
  function chooseFiles(): void {
    refused = undefined;
    void picksFiles().then(() => {
      const at = document.activeElement;
      if (at === files || at === document.body || at === null) focuses(body, { preventScroll: true });
    });
  }

  function picksFiles(): Promise<void> {
    return desk.picks(async (called) => {
      let picked: PickedFile[];
      try {
        picked = await kernel.pick({ accept: [], many: true }, called);
      } catch (error) {
        return { files: [], why: why(error, "Files couldn’t be chosen.") };
      }
      const empty = picked.find(({ size, bytes }) => size === 0 || bytes.byteLength === 0);
      const withBytes = empty ? picked.filter(({ size, bytes }) => size > 0 && bytes.byteLength > 0) : picked;
      const [tooLarge, fits] = [withBytes.filter(({ size }) => size > FILE_BYTES), withBytes.filter(({ size }) => size <= FILE_BYTES)];
      if (desk.draft.files.length + fits.length > FILES) return { files: [], why: `A message can have at most ${FILES} files.` };
      const read = fits.map(({ name, media, bytes }) => ({ name, media_type: media || UNTYPED, base64: toBase64(new Uint8Array(bytes)) }));
      const [first] = tooLarge;
      if (first) return { files: read, why: `${tooLarge.length === 1 ? `${quoted(first.name)} is` : `${tooLarge.length} files are`} over ${bytes(FILE_BYTES)}, the limit for a message.`, tooLarge };
      return { files: read, ...(empty && { why: `${empty.name} is empty. Choose a file with content.` }) };
    });
  }

  const shared = isShared(named);
  /** The day this is the thread of, where it is one's: the one the list says, or today, before there is a thread. */
  const ofDay = () => is.day ?? (named === undefined ? day() : undefined);
  const heading = el("h1", {});
  // A shared one says under its title which it is, whatever it is titled: with whom it is, two people's or a group. Each has its line, and what is cut of either is in its hint.
  const kind = el("p", {});
  const crew = el("p", { class: "quiet crew" });
  const helps = el("div", { class: "page-help" });
  let helped = "";
  function head(): void {
    const other = is.with === undefined ? undefined : people.name(is.with);
    const of = ofDay();
    const called = of === day() ? "Today" : of !== undefined ? dateOf(of) : (is.title ?? other ?? (is.listed ? "No title" : shared ? "Shared thread" : "Thread"));
    heading.textContent = called;
    helps.hidden = of === undefined;
    const says = of === undefined ? "" : of === day() ? `${TODAY} Write to it below.` : "This is your thread with your Aqua from that day. You can still write here.";
    // What is open there stays, as long as it says the same.
    if (says !== helped) helps.replaceChildren(...((helped = says) ? [help(ground, says)] : []));
    if (of !== undefined) heading.removeAttribute("title");
    else heading.setAttribute("title", called);
    // With whom of the crew it is, whether or not that one is there still.
    const member = is.listed?.member;
    crew.hidden = member === undefined;
    if (member !== undefined) crew.replaceChildren(face(member, { retired: is.listed?.retired === true }), calledAs(member));
    kind.hidden = isOut || (is.kind === undefined && is.with === undefined);
    if (kind.hidden) return;
    kind.setAttribute("class", isOfTwo(is) ? "quiet with pair" : "quiet with");
    const others = people.among(is.others ?? [], (is.seated ?? 1) - 1);
    kind.textContent = isOfTwo(is) ? (other === undefined ? "Two people" : `With ${other}`) : others === undefined ? "Group" : `Group with ${others}`;
    kind.setAttribute("title", kind.textContent);
  }
  people.says(heading, head);
  crewSays(heading, head);
  const presence = el("div", { class: "seated", hidden: "" });
  const tools = ofDay() !== undefined || named === undefined ? undefined : manage(ground, kept, named, presence, live, () => desk.held().length > 0);
  const element = el(
    "section",
    { class: "thread" },
    el("header", { class: "thread-head" },
      shared ? el("div", { class: "thread-called" }, heading, kind) : heading, crew, helps, presence,
      tools?.element, wayIn, panel,
    ),
    tabs,
    panes,
    unseen.element,
  );
  root = element;
  marks();
  /** Says that nothing is sent until it is known who answers, and lets its person have that asked again where it could not be found out. */
  function wait(): void {
    const now = is.answers ?? "known";
    waits.hidden = now === "known";
    if (now === "known") waits.replaceChildren();
    else if (now === "asked") waits.replaceChildren("Finding out who answers here…");
    else waits.replaceChildren(el("div", {}, `Nothing can be sent yet: CYFR couldn’t check who answers here. ${now.unknown}`), button("Try again", () => {
      focuses(body);
      kept.stale?.();
    }));
  }

  talk.append(
    el("div", { class: "message-log" }, said, blank, history, below),
    turn,
    trouble,
    larger,
    comes,
    el("div", { class: "composer" },
      unsent, shared && readers, shared && readersNow, points, chosen, body, waits,
      el("div", { class: "compose-actions" },
        files,
        shared && asides,
        el("div", { class: "compose-send" }, stop, send),
      ),
    ),
  );
  if (shared) body.setAttribute("aria-describedby", readers.id);
  panel.append(pin);
  keepBeside();
  keepMessages(true);
  shows("talk");
  showHistory(thread.state);
  desk.shows = () => draw(thread.state);
  draw(thread.state);
  if (known) draws(known);
  addEventListener("resize", resized);
  addEventListener("focus", sees);
  document.addEventListener("visibilitychange", sees);
  said.addEventListener("scroll", onceScrolled(scrolled));
  said.addEventListener("wheel", wheeled, { passive: true });
  for (const touched of ["touchstart", "touchmove"] as const) said.addEventListener(touched, fingered, { passive: true });
  addEventListener("keydown", steers, true);
  // What Tab goes to is brought into view, up or down.
  said.addEventListener("focusin", () => void (performance.now() - tabbed < TAB_MS && byHand(0)));
  said.addEventListener("pointerdown", () => void (isHeld = true));
  addEventListener("pointerup", released);
  addEventListener("pointercancel", released);
  addEventListener("pointermove", unheld);
  document.addEventListener("selectionchange", settles);
  for (const seen of SEEN) addEventListener(seen, moved);
  // What the canvas says of who drew, used or spoke is said anew with their names.
  people.says(element, () => canvas?.named());
  // Who answers is said by their name: what says so is said once more as that becomes another.
  crewSays(element, () => draw(thread.state));
  return {
    element,
    adopt: (of) => thread.adopt(of),
    stands(now) {
      if (isOut && !now.over) return kept.changed({ over: false });
      is = now;
      // Today's is empty for as long as there is none.
      if (named === undefined) empty = is.empty !== undefined && thread.state.items.length === 0;
      if (is.empty === "first" && !begins) blank.replaceChildren((begins = first(ground)).element);
      marks();
      head();
      tools?.stands(now);
      wait();
      draw(thread.state);
    },
    anew() {
      begins?.again();
      return true;
    },
    answers: () => focuses(body, { preventScroll: true }),
    reach(reached, restarted) {
      if (restarted) empty = false;
      live = reached;
      tools?.reach(reached, restarted);
      canvas?.reach(live, restarted);
      tiles?.reach(live, restarted);
      thread.reach(live, restarted);
      elsewhere?.thread.reach(live, restarted);
      showHistory(thread.state);
    },
    end() {
      over = true;
      clearTimeout(looksAgain);
      desk.closes();
      begins?.shown(false);
      removeEventListener("resize", resized);
      removeEventListener("focus", sees);
      removeEventListener("pointerup", released);
      removeEventListener("pointercancel", released);
      removeEventListener("pointermove", unheld);
      document.removeEventListener("selectionchange", settles);
      removeEventListener("keydown", steers, true);
      still();
      document.removeEventListener("visibilitychange", sees);
      for (const seen of SEEN) removeEventListener(seen, moved);
      tools?.reach(false, false);
      sizes.disconnect();
      thread.end();
      elsewhere?.thread.end();
      tiles?.end();
      pictures.end();
      canvas?.end?.();
    },
  };
}

const isOfTwo = (is: Stands): boolean => is.with !== undefined || is.kind === "pair";
const AWAY = new Refused({ class: "unavailable", reason: "out_of_reach", message: "This CYFR is out of reach.", stage: "surface" });

/** How a thread is kept: its name, whether it is put away, and who sits in it. `isHeld` says whether something lies there that its person wrote and did not send. */
function manage(ground: Ground, kept: Kept, thread: string, presence: HTMLElement, live: boolean, isHeld: () => boolean) {
  const { kernel, people } = ground;
  const shared = isShared(thread);
  const trouble = el("p", { class: "trouble", role: "alert" });
  const does = async (run: () => Promise<unknown>, then = () => {}) => {
    trouble.textContent = "";
    try {
      await run();
      then();
    } catch (error) {
      trouble.textContent = why(error, "That couldn’t be done.");
    }
  };
  // One that nobody titled has none to change: what it is called by meanwhile is no title.
  const name = el("input", { "aria-label": "Title", maxlength: "120", placeholder: "No title" });
  let title = "";
  /** How it stands. */
  let known: Stands = kept;
  /** The home shows it to its person no more. */
  let isOver = false;
  /** Whether it is two people's, by what is known now: one that was opened by its address says so only once the list of threads was read. */
  const isPair = () => isOfTwo(known);
  const rename = button("Rename", () => name.value.trim() !== "" && does(() => kept.update({ title: name.value.trim() }), () => shut(folded)));
  /** Whether it is put away. Nothing is asked of that before it is known. */
  let archived: boolean | undefined;
  const putAway = button("", () => does(() => kept.update({ archived: !archived })));
  const seats = el("div", { class: "rows" });
  let seated: string[] = [];
  /** Says who sits here, by what each is called now. */
  function whoSits(): void {
    presence.replaceChildren(symbol(isPair() ? "person" : "shared"), el("div", {}, seated.length === 1 ? "1 person" : `${seated.length} people`));
    presence.setAttribute("title", seated.map((person) => people.name(person)).join(", "));
  }
  people.says(presence, whoSits);
  let reading = 0;
  const seatStatus = el("p", { class: "quiet", role: "status" });
  const again = button("Try again", () => read(), { hidden: "" });
  /** Each who sits here, and the way to end their seat, which two people's thread has not: it stays theirs. */
  function drawSeats(): void {
    seats.replaceChildren(
      ...seated.map((person) => {
        const isMe = person === people.me?.person;
        const leaves = () => does(() => kernel.call("shared_thread.remove", { thread, person }), () => (isMe ? kept.changed({ gone: true }) : (read(), kept.changed({}))));
        const who = el("span", {});
        people.says(who, () => void (who.textContent = people.name(person)));
        // Whoever leaves has what they wrote here and did not send go with their seat, and is told so before the second press.
        const lost = async () => ({ label: "Leave", seen: undefined, ...(isHeld() && { comes: UNSENT_GOES }) });
        return row(who, "", !isPair() && (isMe ? sure("Leave", leaves, { look: lost }) : sure("Remove", leaves)));
      }),
    );
  }
  /** Reads who sits here. It fails where that is not read whole, or where another reading or the loss of the home overtook it. */
  async function reads(): Promise<void> {
    if (!live) throw AWAY;
    const mine = ++reading;
    again.hidden = true;
    const here: string[] = [];
    // Who is said to sit here stays so while it is read once more.
    if (presence.hidden) seatStatus.textContent = "Loading people…";
    try {
      for (let more = true; more; ) {
        const after = here.at(-1);
        const { people: page } = await kernel.call("shared_thread.people", { thread, ...(after ? { after } : {}) });
        if (mine !== reading) throw AWAY;
        here.push(...page.people);
        more = page.more && page.people.length > 0;
      }
      const isSame = !presence.hidden && here.join() === seated.join();
      seated = here;
      presence.hidden = false;
      // A press that waits for its second is left as it is where nobody came or went.
      if (!isSame) drawSeats();
      whoSits();
      seatStatus.textContent = "";
    } catch (error) {
      if (mine === reading) {
        seatStatus.textContent = why(error, "People couldn’t be read.");
        again.hidden = false;
      }
      throw error;
    }
  }
  /** Reads who sits here, and, where someone may be added, who else is here with it: nobody is chosen before both are whole. */
  function read(): void {
    if (isPair() || !folded.open) return void reads().catch(() => {});
    void others.again(async () => {
      const [left] = await Promise.all([people.others(() => seated), reads()]);
      return left;
    });
  }
  /** Reads who sits here once more, because somebody may have come or gone. Whom one chooses from meanwhile stays, but for those who came. */
  function readsOn(): void {
    if (isPair() || (folded.open && others.state !== "whole")) return read();
    void reads().then(() => others.state === "whole" && others.anew(), () => {});
  }
  const others = new Choices("Nobody is left to add.", { ofPeople: true });
  const seat = picker("Who to add", others);
  /** Whom a press adds by now, or why it adds nobody. */
  const adds = (): { person: string } | { instead(): unknown } => {
    // Nobody is seated beside two people. The list may have said that it is theirs since this was drawn.
    if (isPair()) return { instead: shows };
    const person = seat.read();
    return person === undefined ? { instead: () => void (trouble.textContent = seat.wants() ?? "Choose who to add first.") } : { person };
  };
  const add = sure<string>("Add someone", (asked) => {
    const now = adds();
    if ("instead" in now) return now.instead();
    return does(() => kernel.call("shared_thread.add", { thread, person: asked }), () => (read(), kept.changed({}), seat.clear()));
  }, {
    async look() {
      trouble.textContent = "";
      const now = adds();
      return "instead" in now ? now : { label: `Add ${people.name(now.person)}`, seen: now.person, comes: words("shared_thread.add").sentence };
    },
  });
  const listens = el("input", { type: "checkbox" });
  listens.addEventListener("change", () => {
    const on = listens.checked;
    // It shows how it stands at the home, and not what was asked.
    listens.checked = !on;
    void does(() => kept.update({ aqua_listens: on }));
  });
  const listening = el("label", {}, listens, el("span", {}, "Your Aqua listens here"), el("small", {}, "It can read this thread while it works in your other threads. Otherwise it reads it only when you ask it here."));
  others.watch(() => void (add.disabled = others.state !== "whole"));
  add.disabled = true;
  const about = el("p", { class: "quiet" });
  const [retry, adding] = [el("div", { class: "filling" }), el("div", { class: "filling" })];
  /** What it was last shown as: two people's, or a group's. */
  let shownAs: boolean | undefined;
  /** Shows what can be done with who sits here, by what is known of it now. What does not change is left as it is, with a press that waits for its second. */
  function shows(): void {
    if (shownAs === isPair()) return;
    shownAs = isPair();
    about.textContent = shownAs ? "This thread is only for the two of you. Either of you can rename it." : `Anyone here can rename the thread, add someone or remove someone. When someone leaves or is removed: ${words("shared_thread.remove").sentence}`;
    // In a group the list of who can be added has the seats read again with it.
    retry.replaceChildren(...(shownAs ? [again] : []));
    adding.replaceChildren(...(shownAs ? [] : [el("label", {}, el("span", {}, "Who to add"), seat.element), el("div", { class: "acts" }, add)]));
    drawSeats();
  }
  const called = shared ? "People and settings" : "Thread settings";
  const folded = floating(el(
    "details",
    { class: "manage" },
    el("summary", { class: "icon", title: called }, symbol("dots")),
    el("div", { class: "form-panel", tabindex: "-1" },
      el("label", {}, el("span", {}, "Thread title"), name),
      el("div", { class: "acts" }, rename, putAway),
      ...(shared ? [
        about,
        seatStatus, retry,
        seats,
        adding,
        listening,
      ] : []),
      trouble,
    ),
  ));
  if (shared) {
    shows();
    read();
    people.says(folded, () => void ((folded.open || others.state === "whole") && others.anew()));
    folded.addEventListener("toggle", () => folded.open && read());
  }
  function stands(is: Stands): void {
    const now = is.title ?? "";
    // A day's has none, and nothing else of it is kept either.
    folded.hidden = isOver || is.listed?.kind === "daily";
    // What somebody has begun to type there stays.
    if (name.value === title) name.value = now;
    title = now;
    ({ archived } = is);
    putAway.textContent = archived === undefined ? "Archive or unarchive" : archived ? "Unarchive" : "Archive";
    // A change is of what is shown: nothing more is asked while one is on its way.
    rename.disabled = is.asks === true;
    putAway.disabled = is.asks === true || archived === undefined;
    listens.checked = is.aqua_listens === true;
    listens.disabled = is.asks === true;
    listening.hidden = is.aqua_listens === undefined;
    // Somebody may have been given a seat or have left. The row of a large group leaves some out, and says nothing of those.
    const isAnew = known.asking !== undefined && is.asking !== known.asking;
    const isOther = is.seated !== known.seated || is.others?.join() !== known.others?.join() || (is.others?.length ?? 0) < (is.seated ?? 0) - 1;
    known = is;
    if (shared) shows();
    if (shared && isAnew && (isOther || folded.open)) readsOn();
    whoSits();
  }
  stands(kept);
  return {
    element: folded,
    stands,
    ends(): void {
      isOver = folded.hidden = presence.hidden = true;
      live = false;
      reading++;
    },
    reach(reached: boolean, restarted: boolean): void {
      if (isOver || !shared || (live === reached && !restarted)) return;
      live = reached;
      reading++;
      if (live) return read();
      seatStatus.textContent = "This CYFR is out of reach.";
      others.lost(AWAY.message);
    },
  };
}
