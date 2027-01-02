// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The walkthrough: step by step, a box that says what one thing on the screen
// is, with a ring round that thing. It asks nothing, holds no keyboard and dims
// nothing: the page under it stays live. It is offered once to whoever is new, where
// what its first step points at is before them, and started again by "Show me
// around", which stands where a page's help does. How far its person came is
// kept with them (`Appearance`), so another browser continues from there, and
// "done" once they left it or finished: then it is gone in every window of
// theirs, and only "Show me around" begins it again.
//
// `STEPS` holds every step whole, each word a person reads among them. The
// first and the last say how their Aqua stands, and no step that says so is
// shown before that is read: the key that was pressed for it is busy until
// then. An Aqua is set up once one of the crew is it. Whoever sets theirs up
// themselves ends at its own page, where that is done. Somebody who was
// invited and has no key is told at the first step what to do, is led to no
// page of Settings, and ends on today's thread, at what the page has them
// ask whoever invited them. Somebody with a key that is shared with them and
// goes to a service is told what today's thread tells them (`keySays`).
//
// While a step shows, what it points at is measured with each frame in which
// the page scrolled, was another size or was drawn again, and a few times a
// second besides, and the ring and the box are put where that is. The box
// stands beside what the step points at and never over it.
// What is not on the screen is said by "Take me there", which goes where the
// person's own press of that page would.

import { aquaFace } from "../../shared/src/aqua.ts";
import { button, el, focuses } from "./dom.ts";
import { inviter, keySays } from "./first.ts";
import { FREE, FREE_WAY } from "./welcome.ts";
import { AROUND, showsAroundBy } from "./help.ts";
import type { Program } from "./gen/program.ts";
import { type Has, keyFor, keyed } from "./keyed.ts";
import { isAquas } from "./known.ts";
import type { Ground } from "./parts.ts";
import type { Place } from "./places.ts";
import { aquaStands } from "./standing.ts";
import { standingsOf } from "./standings.ts";

/**
 * How their Aqua stands as a step is come to, by the one rule of its own page (`aquaStands`): that page says it is ready, it says it is not set up,
 * or neither: it could not be read, its model is asked where nobody here knows, or a program answers for it of which it is not known here that it is
 * ready. The walkthrough asks no program how it stands: its own page does, and says so.
 */
type Stands = "set_up" | "unset" | "unread";

/** Whom the steps are said to. */
export interface Told {
  /** Whether they run this CYFR, and so have the key to add themselves. */
  runs: boolean;
  /** Who invited them, by name, where that one is here still: whom they ask for a key. */
  invited?: string;
  stands: Stands;
  /** What whoever has a key that goes to a service is told, while nobody is their Aqua: as today's thread says it. */
  shared?: string;
  /** Whether a program is ready while nobody is their Aqua: adding the first of the crew is what is left. */
  ready?: true;
  /** Whether the host has a bar of its own: then this CYFR's name opens nothing. */
  bar: boolean;
  /** Whether the thread that is open has a canvas, or the way to one. */
  canvas: boolean;
}

/** Whether they are a guest whose Aqua has no key: whoever runs the CYFR sets theirs up themselves, and so does whoever was given a key already. */
const asks = ({ runs, stands, shared, ready }: Told): boolean => !runs && stands === "unset" && shared === undefined && !ready;
/** What a thread's canvas is, or the way to one that nothing is on yet. */
const CANVAS = [".board", ".tabs", ".canvas-way"];

/** One step. */
interface Step {
  /** Where what it points at stands: the place to go to from `at`, or nothing for whoever is there. */
  to(at: Place | undefined): Place | undefined;
  /** What it points at: the first of these that is on the screen. */
  targets(told: Told): readonly string[];
  /** What the step's box stays off beside that, if it can: something to read or to press with it. */
  keeps?: readonly string[];
  says(told: Told): readonly [title: string, words: string];
  /** It says how their Aqua stands: that is read anew before it is shown. */
  tells?: true;
  /** Whom it is shown to, where that is not everyone. */
  only?(told: Told): boolean;
}

/** On any thread. Today's is opened for whoever is elsewhere. */
const thread = (at: Place | undefined): Place | undefined => (at?.page === "thread" ? undefined : { page: "thread" });

/** The step of a thread's canvas. A thread that nothing was said in has neither the canvas nor the way to it, and a ring round its empty head would show nothing. */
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
    tells: true,
    // Where it is not known how it stands, what is so for everybody, and no promise of an answer.
    says: (told) => [
      "This is your Aqua",
      told.stands === "set_up"
        ? "Your assistant. Write to it here: it answers, remembers and makes things for you."
        : told.stands === "unread"
          ? "Your assistant. You write to it here."
          : (told.shared ??
            (asks(told)
              ? `Your assistant. Ask ${told.invited ?? "an administrator"} to share a key, or set up your own (${FREE} is free, no account needed), and it’ll reply here.`
              : "Your assistant. You write to it here once it is set up. The last step shows you where.")),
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
    // What it uses is chosen at the head of that page, whether or not it is set up, with how that stands. Of one that is not known the page's own word is pointed at.
    // Where something is connected and nobody is the Aqua, the second step is what is left, and that is pointed at.
    targets: ({ stands, ready }) => [stands === "unread" ? "#aqua-ready" : stands === "unset" && ready ? "#aqua-crew" : "#aqua-connect"],
    tells: true,
    says: ({ stands, shared, ready }) =>
      stands === "set_up"
        ? ["Your Aqua is set up", "It’s one of your crew. Make someone else your Aqua here, or look here if it ever doesn’t answer."]
        : stands === "unread"
          ? ["Your Aqua’s own page", "This says whether your Aqua can answer, and what it needs if it can’t."]
          : ["Set up your Aqua", ready ? "Add your first crew member here. The first one is your Aqua." : (shared ?? "Connect a program or a key here. One is enough.")],
  },
  {
    to: thread,
    only: asks,
    // What the page of a thread that nothing was said in has them do first: ask whoever invited them, or what it shows in that one's place. Where something was said, the thread's own line of an Aqua that couldn't answer, if there is one. Never the box: what is written there goes to the Aqua that has no key.
    targets: () => [".its-aqua .acts button", ".turn"],
    keeps: [".composer"],
    tells: true,
    says: ({ invited }) => ["Your Aqua isn’t set up yet", `Ask ${invited ?? "an administrator of this CYFR"} to share a key, or set up your own under Settings → Your Aqua. ${FREE_WAY}.`],
  },
];

/** The steps `told` is shown, in their order. */
export const steps = (told: Told): readonly Step[] => STEPS.filter(({ only }) => only?.(told) ?? true);

/** The ring's distance from what it is round, the box's from the ring, and each one's from the screen's edge. */
const [RING, GAP, EDGE] = [5, 14, 16];
/** How much of what is pointed at has to be in sight for the ring to stand round it. */
const SEEN = 24;
/** How much of the ring's side a box has to share for its tip to point at the ring. */
const TIP = 24;
/** How long what is gone is waited for: as a page is drawn again, and after a press that goes to it. */
const [LOST_MS, GOING_MS] = [600, 2000];
/** How long a press that began it waits unseen for what its first step says: after that it is said why, where the step will stand. */
const WAIT_MS = 1000;
const WAITS = "Checking how your Aqua is set up…";
/** How often it is looked again where what is pointed at stands, though nothing said that it moved. */
const BEAT_MS = 400;

interface Box {
  left: number;
  top: number;
  right: number;
  bottom: number;
}
/** Where a step's box stands: its corner, and where it is beside a ring, the side of the ring it is at and how far along that edge its tip points. */
export interface Placed {
  left: number;
  top: number;
  side?: "right" | "left" | "below" | "above";
  tip?: number;
}

/**
 * Where a box of `width` by `height` stands for the `ring` in the `view`: beside it and never over it, on the side that has the most room of those it fits
 * on, and along that side where it is off each of `clear` too, if it can be. In a `hand` it is above or below only. With no ring, or no room on any side,
 * it stands in the corner at the foot of the view.
 */
export function boxPlace({ ring, clear = [], width, height, view, hand }: { ring: Box | undefined; clear?: readonly Box[]; width: number; height: number; view: Box; hand: boolean }): Placed {
  const corner = { left: Math.max(view.left + EDGE, view.right - EDGE - width), top: Math.max(view.top + EDGE, view.bottom - EDGE - height) };
  if (!ring) return corner;
  /** Where along an edge from `from` to `to` something of `size` may begin, within the view from `low` to `high`: at the edge's start, at its end, and as far either way as it still meets the edge. */
  const along = (from: number, to: number, size: number, low: number, high: number): number[] => {
    const spots = [from, to - size, high - EDGE - size, low + EDGE].map((at) => Math.min(Math.max(at, low + EDGE), high - EDGE - size));
    return [...new Set(spots)].filter((at) => Math.min(at + size, to) - Math.max(at, from) >= Math.min(TIP, to - from));
  };
  /** How far along the box's edge its tip is, so that it points at the middle of what the box and the ring share. */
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

/** The walkthrough of one workspace. `element` stands first in the page, so that whoever moves through it by the keyboard meets the box first. `offers` shows it to whoever is new, once it is known who is there. */
export function walkthrough(ground: Ground, shows: Shows): { element: HTMLElement; offers(): void } {
  const { appearance, people, kernel } = ground;
  const now = shows.now ?? (() => performance.now());
  const title = el("h2", {});
  const words = el("p", {});
  const count = el("div", { class: "walkthrough-count" });
  const back: HTMLButtonElement = button("Back", () => turns(back, -1));
  const skip = button("Skip", () => leaves());
  const next: HTMLButtonElement = button("Next", () => turns(next, 1), { class: "primary" });
  const there = button("Take me there", () => goes(), { class: "primary", hidden: "" });
  const tip = el("i", { class: "walkthrough-tip", "aria-hidden": "true" });
  const keys = el("footer", {}, count, back, skip, next, there);
  const box = el("section", { class: "walkthrough-box", "aria-label": AROUND }, tip, el("div", { class: "walkthrough-head" }, aquaFace(), title), words, keys);
  const ring = el("div", { class: "walkthrough-ring", "aria-hidden": "true" });
  const drawn = el("div", { class: "walkthrough-drawn", hidden: "" }, box, ring);
  // What a step says is said as its box is drawn, to whoever does not see it: nothing of it takes the keyboard. A status is heard as its words change and
  // not as it comes with them, so this one stands in the page from the first, before any step does.
  const said = el("p", { class: "unseen", role: "status" });
  const element = el("div", { class: "walkthrough" }, said, drawn);

  /** The step that is shown. Nothing while none is. */
  let on: Step | undefined;
  /** Whether it came by itself, and nobody has pressed anything of it: then it is drawn only where what it points at is. */
  let isOffer = false;
  /** Whom the steps are said to, as far as that is known. */
  let told: Told = { runs: false, stands: "unread", bar: true, canvas: false };
  /** Until when what is pointed at is waited for before it is said to be elsewhere. */
  let until = 0;
  /** Whether what is pointed at is still to be brought in sight, as after a press that goes to it. */
  let reveals = false;
  /** Whether what is pointed at is on the page, in sight or not. */
  let isThere = false;
  /** The key of the box that a press is owed the keyboard at, while the box is not drawn yet, and what had the keyboard as it was pressed. */
  let owed: HTMLElement | undefined;
  let from: Element | null = null;
  /** Whether the next frame looks again, and what has one do so while nothing else does. */
  let isDue = false;
  let beat: ReturnType<typeof setInterval> | undefined;
  /** What is read of their Aqua by now, and which reading of it that is. */
  let read: Promise<void> = Promise.resolve();
  let reading = 0;
  /** Counts what was pressed: what one press waited for is nothing to the page once another came. */
  let pressed = 0;
  let isAsked = false;

  const list = () => steps(told);
  const inBox = () => box.contains(document.activeElement);
  const puts = (part: HTMLElement, text: string) => void (part.textContent !== text && (part.textContent = text));
  const hides = (part: HTMLElement, hidden: boolean) => void (part.hidden !== hidden && (part.hidden = hidden));

  /** Writes what the box says: the words of its step as they are for this person now. */
  function draws(): void {
    if (!on) return;
    const all = list();
    // What was read since may have taken this step from their way: they are at the one that stands in its place.
    if (!all.includes(on)) on = reached(STEPS.indexOf(on));
    const [named, stated] = on.says(told);
    const at = all.indexOf(on);
    const isLast = at === all.length - 1;
    puts(title, named);
    puts(words, stated);
    puts(count, `${at + 1} of ${all.length}`);
    // A key that goes with its step hands the keyboard to the one that stays.
    const had = [back, skip].find((key) => key === document.activeElement);
    hides(back, at === 0);
    hides(skip, isLast);
    puts(next, isLast ? "Done" : "Next");
    if (had?.hidden) focuses(next, { preventScroll: true });
    looks();
  }

  /** The step of their way that stands where the one at `index` of all of them does: that one, or the first after it, or their last. */
  const reached = (index: number): Step => {
    const all = list();
    return all.find((step) => STEPS.indexOf(step) >= index) ?? (all.at(-1) as Step);
  };

  /** The programs that the first of their crew could use, and a key that they have or are given, while nobody is their Aqua. */
  let programs: readonly Program[] = [];
  let key: Has | undefined;
  /** What ends the hearing of how those programs stand. */
  let unwatched: (() => void) | undefined;
  /** What is said of an Aqua that nobody is, by what there is for it: a key that one press uses before a program that is ready, and that before a key that may be for a model. */
  const aquaSays = (): Pick<Told, "shared" | "ready"> => {
    const says = () => ({ shared: keySays(key as Has, (person) => people.name(person)) });
    if (key && "service" in key) return says();
    if (programs.some((program) => standingsOf(kernel).serves(program))) return { ready: true };
    return key ? says() : {};
  };
  /** A program stands in another way: what the steps say of the Aqua is as it is by now. */
  const hears = () => {
    const now = aquaSays();
    if (told.stands !== "unset" || (now.ready === told.ready && now.shared === told.shared)) return;
    const { shared: _shared, ready: _ready, ...rest } = told;
    told = { ...rest, ...now };
    draws();
  };

  /** Reads anew how their Aqua stands and whom they ask: the first and the last step say it. It is done once that is known, as far as it can be. */
  function reads(): Promise<void> {
    const mine = ++reading;
    const is = { runs: people.me?.administrator === true, bar: ground.bar };
    // What their Aqua uses, with the program that it is where it uses one.
    const used = keyed(ground)
      .then(async (is) => {
        const isNobody = is !== undefined && "nobody" in is;
        const all = is && ("program" in is || isNobody) ? (await kernel.call("program.list", {})).programs.programs : [];
        return {
          is,
          program: is && "program" in is ? all.find(({ program }) => program === is.program) : undefined,
          // While nobody is their Aqua, a program that is ready is what the first of their crew uses, and so is a key of theirs that goes to a service, or one that is shared with them, in one press, and one that goes elsewhere if it is for a model.
          programs: isNobody ? all.filter(isAquas) : [],
          shared: isNobody ? await keyFor(ground).catch(() => undefined) : undefined,
        };
      })
      .catch(() => undefined);
    const by = inviter(ground).then((by) => by && people.name(by), () => undefined);
    read = Promise.all([used, by]).then(([uses, invited]) => {
      // One that was asked for since knows more.
      if (mine !== reading) return read;
      const aqua = aquaStands(uses, uses?.program, uses?.program && standingsOf(kernel).of(uses.program));
      const stands = aqua.is === "unset" ? "unset" : aqua.is === "ready" ? "set_up" : "unread";
      [programs, key] = [uses?.programs ?? [], uses?.shared];
      // How each of them stands says whether one is ready. It is heard for as long as the walk goes on, and asked once somebody hears.
      if (programs.length > 0) unwatched ??= standingsOf(kernel).watch(hears);
      standingsOf(kernel).asks(programs);
      told = { ...is, canvas: told.canvas, stands, ...(invited && { invited }), ...aquaSays() };
      draws();
    });
    return read;
  }

  /** Reads that, and has `key` be busy until it is known: what was pressed waits for what it leads to. Where no step stands yet and it takes long, why is said in the place of the step to come. */
  async function awaits(key: HTMLElement): Promise<void> {
    key.setAttribute("aria-busy", "true");
    const slow = setTimeout(() => void (key.getAttribute("aria-busy") === "true" && !on && !shows.isCovered() && waits()), WAIT_MS);
    await reads().finally(() => {
      clearTimeout(slow);
      key.removeAttribute("aria-busy");
      if (!on) rests();
    });
  }
  /** Says that it is being read whom the steps are said to: a box with no keys, at the foot of the screen, which is said too. */
  function waits(): void {
    puts(title, AROUND);
    puts(words, WAITS);
    [keys.hidden, drawn.hidden] = [true, false];
    tip.removeAttribute("data-side");
    const { width, height } = box.getBoundingClientRect();
    const placed = boxPlace({ ring: undefined, width, height, view: view(), hand: ground.posture() === "hand" });
    writes(box, "left", px(placed.left));
    writes(box, "top", px(placed.top));
    flags(box, "data-placed", "");
    puts(said, `${AROUND}. ${WAITS}`);
  }
  /** Nothing is waited for any more, and nothing of that is drawn. */
  function rests(): void {
    keys.hidden = false;
    drawn.hidden = true;
    box.removeAttribute("data-placed");
    puts(said, "");
  }

  /** Shows `step`, which nobody pressed for where it `offers` itself. */
  function comes(step: Step, offers: boolean): void {
    // Its tip points at what the step before it was of, until this one's own thing is found.
    if (step !== on) tip.removeAttribute("data-side");
    [on, isOffer, until] = [step, offers, now() + LOST_MS];
    [keys.hidden, drawn.hidden] = [false, false];
    draws();
    if (beat !== undefined) return;
    beat = setInterval(looks, BEAT_MS);
    // It holds no program open that has nothing else to do.
    (beat as { unref?(): void }).unref?.();
  }

  /** Has the next frame look again where the ring and the box stand. Nothing is measured while nothing asks for it. */
  function looks(): void {
    if (isDue || !on) return;
    isDue = true;
    requestAnimationFrame(() => {
      isDue = false;
      follows();
    });
  }

  /** The step `by` one from the one that is shown, in their way as it is known by now. */
  const beside = (by: 1 | -1): Step | undefined => {
    const at = on ? STEPS.indexOf(on) : -1;
    return by > 0 ? list().find((step) => STEPS.indexOf(step) > at) : list().findLast((step) => STEPS.indexOf(step) < at);
  };

  /** A press of `key` goes on `by` one step, or leaves after the last. Where the step to come says how their Aqua stands, that is read first: they may have set it up meanwhile, and are on another way then. */
  async function turns(key: HTMLElement, by: 1 | -1): Promise<void> {
    if (!on || key.getAttribute("aria-busy") === "true") return;
    const mine = ++pressed;
    if (beside(by)?.tells) await awaits(key);
    if (mine !== pressed || !on) return;
    const to = beside(by);
    if (to) moves(to);
    else if (by > 0) leaves();
  }

  /** A press moved to `step`, or began there `anew`: that is kept, its place is gone to, and the keyboard is with the box. */
  function moves(step: Step, anew = false): void {
    comes(step, false);
    // Kept by its place among all the steps there are: a host that shows one more, or one fewer, continues at the same thing.
    appearance.setAround(STEPS.indexOf(step), anew);
    goes();
  }

  /** Goes to where the step's thing stands, as the person's own press of that page does, and has it be brought in sight. */
  function goes(): void {
    const step = on;
    if (!step) return;
    // A page that is gone to takes the keyboard: it is back at what was pressed, or at the box's main key where that is gone or was pressed elsewhere.
    from = document.activeElement;
    const key = [back, next].find((made) => made === from && !made.hidden) ?? next;
    const place = step.to(shows.at());
    if (place) ground.go(place);
    [until, reveals, owed] = [now() + GOING_MS, true, key];
    focuses(key, { preventScroll: true });
    // The ring and the words move in one frame: the one that is painted next.
    follows();
  }

  /** Ends it here: nothing of it is drawn or said, and whoever had the keyboard in the box has it on the page. */
  function ends(): void {
    const had = inBox();
    on = owed = undefined;
    unwatched?.();
    unwatched = undefined;
    pressed++;
    clearInterval(beat);
    beat = undefined;
    drawn.hidden = true;
    said.textContent = "";
    for (const part of [box, ring]) part.removeAttribute("data-placed");
    if (had) focuses(document.body.querySelector<HTMLElement>("main"), { preventScroll: true });
  }

  /** Leaves the walkthrough for good. */
  function leaves(): void {
    ends();
    appearance.setAround("done");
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

  /** Has what the box says be said: once it is drawn, and again as its words change. */
  const states = () => puts(said, box.hasAttribute("data-placed") ? `${title.textContent}. ${words.textContent}` : "");

  /** Puts the ring and the box where they stand by now. */
  function follows(): void {
    const step = on;
    if (!step) return;
    // Under a card of CYFR's own it is not there at all.
    const isCovered = shows.isCovered();
    hides(drawn, isCovered);
    if (isCovered) return puts(said, "");
    // Whether the thread has a canvas is looked at for as long as its step is still to come, and then stays as it was found.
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
    // One that is only drawn again, or on its way after a press, is waited for where the box stands.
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
    if (waits) {
      if (isOffer) flags(box, "data-placed", undefined);
      return states();
    }
    const { width, height } = box.getBoundingClientRect();
    const clear = (step.keeps ?? []).flatMap((selector) => [...document.body.querySelectorAll<HTMLElement>(selector)]).flatMap((kept) => (kept.checkVisibility() ? [kept.getBoundingClientRect()] : []));
    const placed = boxPlace({ ring: round, clear, width, height, view: seen, hand: ground.posture() === "hand" });
    writes(box, "left", px(placed.left));
    writes(box, "top", px(placed.top));
    flags(tip, "data-side", placed.side);
    const isTall = placed.side === "right" || placed.side === "left";
    writes(tip, "top", placed.tip !== undefined && isTall ? px(placed.tip) : "");
    writes(tip, "left", placed.tip !== undefined && !isTall ? px(placed.tip) : "");
    flags(box, "data-placed", "");
    states();
    // The box of a step that a press began takes the keyboard once it can: from what was pressed for it, from the page that the press went to, and from
    // nothing that its person went to since.
    const key = owed;
    owed = undefined;
    const has = document.activeElement;
    const isFree = has === from || has === document.body || has?.tagName === "MAIN" || !(has as HTMLElement | null)?.checkVisibility();
    if (key && !key.hidden && !inBox() && isFree) focuses(key, { preventScroll: true });
  }

  // Escape leaves it from within the box, and is nothing to it elsewhere.
  box.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return;
    event.preventDefault();
    event.stopPropagation();
    leaves();
  });
  // Begun anew by the press of `key`, which waits for what the first step says of its person.
  showsAroundBy(async (key) => {
    if (key.getAttribute("aria-busy") === "true") return;
    const mine = ++pressed;
    await awaits(key);
    if (mine === pressed) moves(STEPS[0] as Step, true);
  });
  // They are done with it in another window, or on another device: it is gone from this one too.
  appearance.subscribe(({ around }) => void (around === "done" && on && ends()));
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
        void reads().then(() => void (on ?? comes(reached(around ?? 0), around === undefined)));
        return true;
      };
      if (isRead()) return;
      const ends = appearance.subscribe(() => void (isRead() && ends()));
    },
  };
}
