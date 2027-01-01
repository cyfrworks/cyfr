// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The walkthrough: a card that says what one thing on the screen is, with a
// ring round that thing. It asks nothing, holds no keyboard and dims nothing:
// the page under it stays live. It is offered once to whoever is new, where
// what its first card points at is before them, and started again by "Show me
// around", which stands where a page's help does. How far its person came is
// kept with them (`Appearance`), so another browser continues from there, and
// "done" once they left it or finished.
//
// `STEPS` holds every card whole, each word a person reads among them. The
// first and the last say how their Aqua stands. Whoever runs this CYFR ends
// at their Aqua's own page, where it is set up. Somebody who was invited and
// has no key is told at the first card what to do, is led to no page of
// Settings, and ends on today's thread, at what the page has them ask
// whoever invited them.
//
// While a card shows, what it points at is measured with each frame in which
// the page scrolled, was another size or was drawn again, and a few times a
// second besides, and the ring and the card are put where that is. The card
// stands beside what it points at and never over it.
// What is not on the screen is said by "Take me there", which goes where the
// person's own press of that page would.

import { aquaFace } from "../../shared/src/aqua.ts";
import { button, el, focuses } from "./dom.ts";
import { inviter } from "./first.ts";
import { AROUND, showsAroundBy } from "./help.ts";
import { keyed } from "./keyed.ts";
import type { Ground } from "./parts.ts";
import type { Place } from "./places.ts";

/** How their Aqua stands as a card is come to: it has a key for its model, it has none, or that is not known here: it could not be read, or a program answers for it, and its own page says how that stands. */
type Stands = "set_up" | "unset" | "unread";

/** Whom the cards are said to. */
export interface Told {
  /** Whether they run this CYFR, and so have the key to add themselves. */
  runs: boolean;
  /** Who invited them, by name, where that one is here still: whom they ask for a key. */
  invited?: string;
  stands: Stands;
  /** Whether the host has a bar of its own: then this CYFR's name opens nothing. */
  bar: boolean;
  /** Whether the thread that is open has a canvas, or the way to one. */
  canvas: boolean;
}

/** Whether they are a guest whose Aqua has no key: whoever runs the CYFR sets theirs up themselves. */
const asks = ({ runs, stands }: Told): boolean => !runs && stands === "unset";
/** What a thread's canvas is, or the way to one that nothing is on yet. */
const CANVAS = [".board", ".tabs", ".canvas-way"];

/** One card. */
interface Step {
  /** Where what it points at stands: the place to go to from `at`, or nothing for whoever is there. */
  to(at: Place | undefined): Place | undefined;
  /** What it points at: the first of these that is on the screen. */
  targets(told: Told): readonly string[];
  /** What the card stays off beside that, if it can: something to read or to press with it. */
  keeps?: readonly string[];
  says(told: Told): readonly [title: string, words: string];
  /** Whom it is shown to, where that is not everyone. */
  only?(told: Told): boolean;
}

/** On any thread. Today's is opened for whoever is elsewhere. */
const thread = (at: Place | undefined): Place | undefined => (at?.page === "thread" ? undefined : { page: "thread" });

/** The card of a thread's canvas. A thread that nothing was said in has neither the canvas nor the way to it, and a ring round its empty head would show nothing. */
const OF_CANVAS: Step = {
  to: thread,
  only: ({ canvas }) => canvas,
  targets: () => CANVAS,
  says: () => ["Every thread has a canvas", "Your Aqua puts what it makes there. It opens once something is on it."],
};

const STEPS: readonly Step[] = [
  {
    to: thread,
    targets: () => [".composer"],
    // What a first page has its person do first.
    keeps: [".first .acts"],
    says: (told) => [
      "This is your Aqua",
      told.stands !== "unset"
        ? "Your assistant. Write to it here: it answers, remembers and makes things for you."
        : asks(told)
          ? `Your assistant. Ask ${told.invited ?? "an administrator"} to share a key, or connect one of your own, and it answers here.`
          : "Your assistant. You write to it here once it is set up, at the end of this tour.",
    ],
  },
  {
    to: thread,
    // In a hand the list is behind its button.
    targets: () => [".thread-rows", ".drawer"],
    says: () => ["Today and your threads", "Today is your thread with your Aqua, a new one each day. Your other threads are listed with it, and the ones you share with people here."],
  },
  OF_CANVAS,
  {
    to: thread,
    targets: () => [".rail"],
    says: () => ["Entries, Automation, Files", "Entries are what your Aqua can run or read. Automation starts them on a schedule, and Files holds your files."],
  },
  {
    to: thread,
    only: ({ bar }) => !bar,
    targets: () => [".home-way"],
    says: () => ["Your CYFRs", "This is the CYFR you are in. Press its name to go to another of yours."],
  },
  {
    to: (at) => (at?.page === "settings" ? undefined : { page: "settings", section: "devices" }),
    only: (told) => !asks(told),
    // In a hand the sections are behind their button.
    targets: () => [".secures", ".settings-sections-toggle"],
    says: () => ["Security", "Your devices and where you are signed in. Remove a device you no longer have, or sign out a browser."],
  },
  {
    to: (at) => (at?.page === "settings" && at.section === "aqua" ? undefined : { page: "settings", section: "aqua" }),
    only: (told) => !asks(told),
    targets: ({ stands }) => [stands === "unset" ? "#aqua-connect" : "#aqua-ready"],
    says: ({ stands }) =>
      stands === "set_up"
        ? ["Your Aqua is set up", "This says whether it can answer. Write to it in Today."]
        : stands === "unread"
          ? ["Your Aqua’s own page", "This says whether your Aqua can answer, and what it needs if it can’t."]
          : ["Set up your Aqua", "Connect a program or a key here. One is enough."],
  },
  {
    to: thread,
    only: asks,
    // What the page of a thread that nothing was said in has them do first: ask whoever invited them, or what it shows in that one's place. Where something was said, the thread's own line of an Aqua that couldn't answer, if there is one. Never the box: what is written there goes to the Aqua that has no key.
    targets: () => [".its-aqua .acts button", ".turn"],
    keeps: [".composer"],
    says: ({ invited }) => ["Your Aqua needs a key", `Ask ${invited ?? "an administrator of this CYFR"} to share a key with you, or connect one of your own in Settings.`],
  },
];

/** The cards `told` is shown, in their order. */
export const steps = (told: Told): readonly Step[] => STEPS.filter(({ only }) => only?.(told) ?? true);

/** The ring's distance from what it is round, the card's from the ring, and each one's from the screen's edge. */
const [RING, GAP, EDGE] = [5, 14, 16];
/** How much of what is pointed at has to be in sight for the ring to stand round it. */
const SEEN = 24;
/** How much of the ring's side a card has to share for its tip to point at the ring. */
const TIP = 24;
/** How long what is gone is waited for: as a page is drawn again, and after a press that goes to it. */
const [LOST_MS, GOING_MS] = [600, 2000];
/** How often it is looked again where what is pointed at stands, though nothing said that it moved. */
const BEAT_MS = 400;

interface Box {
  left: number;
  top: number;
  right: number;
  bottom: number;
}
/** Where a card stands: its corner, and where it is beside a ring, the side of the ring it is at and how far along that edge its tip points. */
export interface Placed {
  left: number;
  top: number;
  side?: "right" | "left" | "below" | "above";
  tip?: number;
}

/**
 * Where a card of `width` by `height` stands for the `ring` in the `view`: beside it and never over it, on the side that has the most room of those it fits
 * on, and along that side where it is off each of `clear` too, if it can be. In a `hand` it is above or below only. With no ring, or no room on any side,
 * it stands in the corner at the foot of the view.
 */
export function cardPlace({ ring, clear = [], width, height, view, hand }: { ring: Box | undefined; clear?: readonly Box[]; width: number; height: number; view: Box; hand: boolean }): Placed {
  const corner = { left: Math.max(view.left + EDGE, view.right - EDGE - width), top: Math.max(view.top + EDGE, view.bottom - EDGE - height) };
  if (!ring) return corner;
  /** Where along an edge from `from` to `to` something of `size` may begin, within the view from `low` to `high`: at the edge's start, at its end, and as far either way as it still meets the edge. */
  const along = (from: number, to: number, size: number, low: number, high: number): number[] => {
    const spots = [from, to - size, high - EDGE - size, low + EDGE].map((at) => Math.min(Math.max(at, low + EDGE), high - EDGE - size));
    return [...new Set(spots)].filter((at) => Math.min(at + size, to) - Math.max(at, from) >= Math.min(TIP, to - from));
  };
  /** How far along the card's edge its tip is, so that it points at the middle of what the card and the ring share. */
  const tip = (at: number, size: number, from: number, to: number) => Math.min(Math.max((Math.max(at, from) + Math.min(at + size, to)) / 2 - at - 7, 20), size - 34);
  const [tops, lefts] = [along(ring.top, ring.bottom, height, view.top, view.bottom), along(ring.left, ring.right, width, view.left, view.right)];
  const beside = (side: "right" | "left", left: number, room: number) => tops.map((top) => ({ side, left, top, tip: tip(top, height, ring.top, ring.bottom), room }));
  const over = (side: "below" | "above", top: number, room: number) => lefts.map((left) => ({ side, left, top, tip: tip(left, width, ring.left, ring.right), room }));
  const spots = [
    ...(hand ? [] : [...beside("right", ring.right + GAP, view.right - ring.right), ...beside("left", ring.left - GAP - width, ring.left - view.left)]),
    ...over("below", ring.bottom + GAP, view.bottom - ring.bottom),
    ...over("above", ring.top - GAP - height, ring.top - view.top),
  ];
  const fits = ({ left, top }: Placed) => left >= view.left + 8 && top >= view.top + 8 && left + width <= view.right - 8 && top + height <= view.bottom - 8;
  const clears = ({ left, top }: Placed) => clear.every((of) => left >= of.right || left + width <= of.left || top >= of.bottom || top + height <= of.top);
  const fitting = spots.filter(fits).sort((one, other) => other.room - one.room);
  const [most] = [...fitting.filter(clears), ...fitting];
  if (!most) return corner;
  const { room: _, ...placed } = most;
  return placed;
}

/** What the workspace says of itself to the walkthrough. */
export interface Shows {
  /** The page that is open. */
  at(): Place | undefined;
  /** Whether a card of CYFR's own is before its person, or nothing of theirs is shown at all: the walkthrough never lies over that. */
  isCovered(): boolean;
  /** The time, for what is waited for. */
  now?(): number;
}

const px = (at: number): string => `${Math.round(at)}px`;

/** The walkthrough of one workspace. `element` stands first in the page, so that whoever moves through it by the keyboard meets the card first. `offers` shows it to whoever is new, once it is known who is there. */
export function walkthrough(ground: Ground, shows: Shows): { element: HTMLElement; offers(): void } {
  const { appearance, people } = ground;
  const now = shows.now ?? (() => performance.now());
  const title = el("h2", {});
  const words = el("p", {});
  const count = el("div", { class: "walkthrough-count" });
  const back = button("Back", () => moves(at === undefined ? 0 : at - 1));
  const skip = button("Skip", () => leaves());
  const next = button("Next", () => (at === undefined || at + 1 >= list().length ? leaves() : moves(at + 1)), { class: "primary" });
  const there = button("Take me there", () => goes(), { class: "primary", hidden: "" });
  const tip = el("i", { class: "walkthrough-tip", "aria-hidden": "true" });
  // What it says is said as it comes and as it changes, to whoever does not see it: nothing of it takes the keyboard.
  const says = el("div", { class: "walkthrough-says", role: "status" }, el("div", { class: "walkthrough-head" }, aquaFace(), title), words);
  const card = el("section", { class: "walkthrough-card", "aria-label": AROUND }, tip, says, el("footer", {}, count, back, skip, next, there));
  const ring = el("div", { class: "walkthrough-ring", "aria-hidden": "true" });
  const element = el("div", { class: "walkthrough", hidden: "" }, card, ring);

  /** The card that is shown, by its place among those of this person. Nothing while none is. */
  let at: number | undefined;
  /** Whether it came by itself, and nobody has pressed anything of it: then it is drawn only where what it points at is. */
  let isOffer = false;
  /** Whom the cards are said to, as far as that is known. */
  let told: Told = { runs: false, stands: "unread", bar: true, canvas: false };
  /** Until when what is pointed at is waited for before it is said to be elsewhere. */
  let until = 0;
  /** Whether what is pointed at is still to be brought in sight, as after a press that goes to it. */
  let reveals = false;
  /** Whether what is pointed at is on the page, in sight or not. */
  let isThere = false;
  /** The key of the card that a press is owed the keyboard at, while the card is not drawn yet. */
  let owed: HTMLElement | undefined;
  /** Whether the next frame looks again, and what has one do so while nothing else does. */
  let isDue = false;
  let beat: ReturnType<typeof setInterval> | undefined;
  let reading = 0;
  let isAsked = false;

  const list = () => steps(told);
  const inCard = () => card.contains(document.activeElement);

  /** Writes what the card says: the words of its step as they are for this person now. */
  function draws(): void {
    const all = list();
    const step = at === undefined ? undefined : all[at];
    if (!step || at === undefined) return;
    const [named, said] = step.says(told);
    if (title.textContent !== named) title.textContent = named;
    if (words.textContent !== said) words.textContent = said;
    count.textContent = `${at + 1} of ${all.length}`;
    const isLast = at === all.length - 1;
    back.hidden = at === 0;
    skip.hidden = isLast;
    next.textContent = isLast ? "Done" : "Next";
    looks();
  }

  /** Reads anew how their Aqua stands and whom they ask: the first and the last card say it. It is done once that is known, as far as it can be. */
  function reads(): Promise<void> {
    const mine = ++reading;
    const is = { runs: people.me?.administrator === true, bar: ground.bar, canvas: told.canvas };
    told = { ...told, ...is };
    const stands = keyed(ground).then((found): Stands => (found === undefined || "program" in found ? "unread" : found.fits ? "set_up" : "unset"), (): Stands => "unread");
    const asks = inviter(ground).then((by) => by && people.name(by), () => undefined);
    return Promise.all([stands, asks]).then(([stands, invited]) => {
      if (mine !== reading) return;
      told = { ...is, canvas: told.canvas, stands, ...(invited && { invited }) };
      draws();
    });
  }

  /** Shows the card `step`, which nobody pressed for where it `offers` itself. */
  function comes(step: number, offers: boolean): void {
    // Its tip points at what the card before it was of, until this one's own thing is found.
    if (step !== at) tip.removeAttribute("data-side");
    [at, isOffer, until] = [step, offers, now() + LOST_MS];
    element.hidden = false;
    draws();
    if (beat !== undefined) return;
    beat = setInterval(looks, BEAT_MS);
    // It holds no program open that has nothing else to do.
    (beat as { unref?(): void }).unref?.();
  }

  /** Has the next frame look again where the ring and the card stand. Nothing is measured while nothing asks for it. */
  function looks(): void {
    if (isDue || at === undefined) return;
    isDue = true;
    requestAnimationFrame(() => {
      isDue = false;
      follows();
    });
  }

  /** A press moved to `step`: that is kept, its place is gone to, and the keyboard stays with the card it was pressed in. */
  function moves(step: number): void {
    comes(step, false);
    // Kept by its place among all the cards there are: a host that shows one more, or one fewer, continues at the same thing.
    appearance.setAround(STEPS.indexOf(list()[step] as Step));
    // They may have set their Aqua up meanwhile.
    if (step === 0 || step === list().length - 1) void reads();
    goes();
  }

  /** Goes to where the card's step stands, as the person's own press of that page does, and has what it points at be brought in sight. */
  function goes(): void {
    const step = at === undefined ? undefined : list()[at];
    if (!step) return;
    // A page that is gone to takes the keyboard: it is back at what was pressed, or at the card's main button where that is gone.
    const pressed = [back, next].find((made) => made === document.activeElement && !made.hidden) ?? next;
    const place = step.to(shows.at());
    if (place) ground.go(place);
    [until, reveals, owed] = [now() + GOING_MS, true, pressed];
    focuses(pressed, { preventScroll: true });
    looks();
  }

  /** Leaves the walkthrough for good. Whoever had the keyboard in the card has it on the page. */
  function leaves(): void {
    const had = inCard();
    at = owed = undefined;
    clearInterval(beat);
    beat = undefined;
    element.hidden = true;
    for (const part of [card, ring]) part.removeAttribute("data-placed");
    appearance.setAround("done");
    if (had) focuses(document.body.querySelector<HTMLElement>("main"), { preventScroll: true });
  }

  /** What the screen shows of itself, above the keyboard a phone raised. */
  function view(): Box {
    const seen = globalThis.visualViewport;
    const [left, top, width, height] = seen ? [seen.offsetLeft, seen.offsetTop, seen.width, seen.height] : [0, 0, innerWidth, innerHeight];
    return { left, top, right: left + width, bottom: top + height };
  }

  /** What the step points at, where enough of it is in sight: the box of the ring round it. Nothing for what is out of sight, and for what its page does not have. */
  function pointed(step: Step, seen: Box): Box | undefined {
    const target = step.targets(told).flatMap((selector) => [...document.body.querySelectorAll<HTMLElement>(selector)]).find((found) => found.checkVisibility());
    isThere = target !== undefined;
    if (!target) return undefined;
    if (reveals) {
      reveals = false;
      target.scrollIntoView({ block: "nearest", inline: "nearest" });
    }
    const of = target.getBoundingClientRect();
    const round = { left: Math.max(of.left - RING, seen.left + 3), top: Math.max(of.top - RING, seen.top + 3), right: Math.min(of.right + RING, seen.right - 3), bottom: Math.min(of.bottom + RING, seen.bottom - 3) };
    const inSight = Math.min(of.bottom, seen.bottom) - Math.max(of.top, seen.top);
    return inSight >= Math.min(SEEN, of.height) && round.right > round.left ? round : undefined;
  }

  const writes = (part: HTMLElement, name: "left" | "top" | "width" | "height", value: string) => void (part.style[name] !== value && (part.style[name] = value));
  const flags = (part: HTMLElement, name: string, value: string | undefined) => {
    if (value === undefined) return part.removeAttribute(name);
    if (part.getAttribute(name) !== value) part.setAttribute(name, value);
  };

  /** Puts the ring and the card where they stand by now. */
  function follows(): void {
    const step = at === undefined ? undefined : list()[at];
    if (!step) return;
    // Under a card of CYFR's own it is not there at all.
    const isCovered = shows.isCovered();
    if (element.hidden !== isCovered) element.hidden = isCovered;
    if (isCovered) return;
    // Whether the thread has a canvas is looked at for as long as its card is still to come, and then stays as it was found.
    const isAhead = STEPS.indexOf(step) < STEPS.indexOf(OF_CANVAS) && shows.at()?.page === "thread";
    const canvas = isAhead ? CANVAS.some((selector) => [...document.body.querySelectorAll<HTMLElement>(selector)].some((found) => found.checkVisibility())) : told.canvas;
    if (canvas !== told.canvas) {
      told = { ...told, canvas };
      draws();
    }
    const seen = view();
    const round = pointed(step, seen);
    if (round) until = now() + LOST_MS;
    const isAway = !round && !isOffer && now() > until;
    // One that is only drawn again, or on its way after a press, is waited for where the card stands.
    const waits = !round && !isAway;
    // The way there is offered to what is on another page, or out of sight on this one: what a page does not have is gone to by nothing.
    const leads = isAway && (isThere || step.to(shows.at()) !== undefined);
    if (there.hidden === leads) {
      const had = document.activeElement === there;
      there.hidden = !leads;
      next.classList.toggle("primary", !leads);
      if (had) focuses(next, { preventScroll: true });
    }
    flags(ring, "data-placed", round ? "" : undefined);
    if (round) {
      writes(ring, "left", px(round.left));
      writes(ring, "top", px(round.top));
      writes(ring, "width", px(round.right - round.left));
      writes(ring, "height", px(round.bottom - round.top));
    }
    if (waits) return void (isOffer && flags(card, "data-placed", undefined));
    const { width, height } = card.getBoundingClientRect();
    const clear = (step.keeps ?? []).flatMap((selector) => [...document.body.querySelectorAll<HTMLElement>(selector)]).flatMap((kept) => (kept.checkVisibility() ? [kept.getBoundingClientRect()] : []));
    const placed = cardPlace({ ring: round, clear, width, height, view: seen, hand: ground.posture() === "hand" });
    writes(card, "left", px(placed.left));
    writes(card, "top", px(placed.top));
    flags(tip, "data-side", placed.side);
    const isTall = placed.side === "right" || placed.side === "left";
    writes(tip, "top", placed.tip !== undefined && isTall ? px(placed.tip) : "");
    writes(tip, "left", placed.tip !== undefined && !isTall ? px(placed.tip) : "");
    flags(card, "data-placed", "");
    // A card that a press began takes the keyboard once it can, from the page that the press went to and from nothing else.
    const key = owed;
    owed = undefined;
    const has = document.activeElement;
    if (key && !key.hidden && !inCard() && (has === document.body || has?.tagName === "MAIN")) focuses(key, { preventScroll: true });
  }

  // Escape leaves it from within the card, and is nothing to it elsewhere.
  card.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return;
    event.preventDefault();
    event.stopPropagation();
    leaves();
  });
  showsAroundBy(() => moves(0));
  // What may move what is pointed at: the page scrolls, is another size, or is drawn again.
  addEventListener("resize", looks);
  addEventListener("scroll", looks, true);
  for (const moved of ["resize", "scroll"]) globalThis.visualViewport?.addEventListener(moved, looks);
  new MutationObserver(looks).observe(document.body, { subtree: true, childList: true, attributes: true });

  return {
    element,
    offers() {
      if (isAsked) return;
      isAsked = true;
      // Nothing is shown before it is read how far they came, and how their Aqua stands: one whose file cannot be read is shown nothing.
      const isRead = (): boolean => {
        if (appearance.kept !== "current" && appearance.kept !== "saved") return false;
        const { around } = appearance.get();
        if (around === "done") return true;
        void reads().then(() => {
          if (at !== undefined) return;
          const reached = list().findIndex((step) => STEPS.indexOf(step) >= (around ?? 0));
          comes(reached < 0 ? list().length - 1 : reached, around === undefined);
        });
        return true;
      };
      if (isRead()) return;
      const ends = appearance.subscribe(() => void (isRead() && ends()));
    },
  };
}
