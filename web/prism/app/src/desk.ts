// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What stands beside the page: each tincture of the layout under a bar of
// the application's, and a thread's canvas in the page itself. The desk
// says where each frame goes, which are in sight and what covers them, and
// says it anew whenever something on the screen moved.

import { button, el, icon } from "./dom.ts";
import { Frames, type Wanted } from "./frames.ts";
import type { FrameBinding, FrameVerb, Kernel, Posture, Rect, Subject } from "./kernel.ts";
import { Layout, type Placed, type Placement, WHOLE, arranged, closed, covering, minimised, moved, opened, placedIn, unversioned } from "./layout.ts";

/** Below this many pixels across, a screen is held in a hand. */
const HAND = 720;

interface Slot {
  element: HTMLElement;
  title: HTMLElement;
  trouble: HTMLElement;
  /** Where the frame itself goes. */
  frame: HTMLElement;
}

export class Desk {
  /** The tinctures beside the page. */
  readonly pane = el("aside", { class: "pane", "aria-label": "Tinctures", hidden: "" });
  /** The tinctures that are open and out of sight. */
  readonly shelf = el("div", { class: "shelf", hidden: "" });
  readonly layout: Layout;
  readonly frames: Frames;
  readonly #stage: HTMLElement;
  readonly #page: HTMLElement;
  readonly #slots = new Map<string, Slot>();
  /** What a tincture was asked for on, while it is open. */
  readonly #subjects = new Map<string, Subject>();
  /** A canvas in the page: where its frame goes, by its key. */
  #canvas: { key: string; at: HTMLElement; changed(): void } | undefined;
  /** What of the application's lies over the stage. */
  #over: HTMLElement | undefined;
  /** The posture the slots were last made for. */
  #drawn: Posture | undefined;
  /** How a window stands while it is moved, before the home hears of it. */
  #moving: { tincture: string; to: Placement } | undefined;

  constructor(kernel: Kernel, stage: HTMLElement, page: HTMLElement, wanted: (verb: Wanted) => void) {
    this.#stage = stage;
    this.#page = page;
    this.frames = new Frames(kernel, {
      changed: () => this.#draw(),
      wanted: (verb) => wanted(verb),
      gone: (key) => this.#gone(key),
    });
    this.layout = new Layout(kernel, () => this.#draw());
  }

  get posture(): Posture {
    return innerWidth < HAND ? "hand" : "desk";
  }

  heard(verb: FrameVerb): void {
    this.frames.heard(verb);
  }

  /** Opens a tincture beside the page, or brings it back. Asked for on another subject than it is open on, it is opened anew: a page is told of its subject as it begins. */
  open(tincture: string, subject?: Subject): void {
    const key = unversioned(tincture);
    if (subject && JSON.stringify(this.#subjects.get(key)) !== JSON.stringify(subject)) {
      this.#subjects.set(key, subject);
      if (this.#slots.has(key)) {
        this.frames.close(key);
        this.#begin(key);
      }
    }
    void this.layout.change((document) => opened(document, this.posture, key));
  }

  #begin(tincture: string): void {
    void this.frames.open(tincture, tincture, "tincture", this.#subjects.get(tincture));
  }

  close(tincture: string): void {
    void this.layout.change((document) => closed(document, this.posture, tincture));
  }

  /** Has the canvas `entry` draw a thread at `at`, in the page, until the page is another. */
  canvas(entry: string, binding: Exclude<FrameBinding, "tincture">, at: HTMLElement, changed: () => void, subject?: Subject): () => void {
    const key = `canvas ${JSON.stringify(binding)}`;
    this.#canvas = { key, at, changed };
    void this.frames.open(key, entry, binding, subject);
    return () => {
      this.#canvas = undefined;
      this.frames.close(key);
    };
  }

  held(at: HTMLElement) {
    return this.#canvas?.at === at ? this.frames.get(this.#canvas.key) : undefined;
  }

  /** Something of the application's lies over the stage, or nothing does. */
  cover(over: HTMLElement | undefined): void {
    this.#over = over;
    this.place();
  }

  /**
   * A frame ended that nobody here closed: its page did, or the home that
   * was opened anew, and nothing says which. The tincture is put out of
   * sight, a press away: a home that restarts takes nobody's screen apart.
   */
  #gone(key: string): void {
    const slot = this.#slots.get(key);
    if (!slot) return;
    slot.element.remove();
    this.#slots.delete(key);
    void this.layout.change((document) => minimised(document, this.posture, key));
  }

  /** The tinctures as they stand, with one that is being moved where it is now. */
  #placed(): Placed[] {
    const moving = this.#moving;
    const { document } = this.layout;
    return placedIn(moving ? moved(document, this.posture, moving.tincture, moving.to) : document, this.posture);
  }

  /** Makes the slots what the layout says, and opens and closes what they show. */
  #draw(): void {
    const turned = this.#drawn !== this.posture;
    this.#drawn = this.posture;
    const placed = this.#placed();
    const named = new Set(placed.map(({ tincture }) => tincture));
    for (const key of [...this.#slots.keys()]) {
      if (named.has(key)) continue;
      this.#slots.get(key)?.element.remove();
      this.#slots.delete(key);
      // One that is only not of this posture opens on the same again in its own.
      if (!turned) this.#subjects.delete(key);
      this.frames.close(key);
    }
    for (const { tincture, minimised } of placed) {
      if (!this.#slots.has(tincture) && !minimised) {
        const slot = this.#slot(tincture);
        this.#slots.set(tincture, slot);
        this.pane.append(slot.element);
        this.#begin(tincture);
      }
      const [slot, held] = [this.#slots.get(tincture), this.frames.get(tincture)];
      if (!slot || !held) continue;
      slot.title.textContent = held.title;
      slot.element.setAttribute("aria-label", held.title);
      slot.trouble.hidden = held.trouble === undefined;
      slot.trouble.replaceChildren(...(held.trouble === undefined ? [] : [held.trouble, " ", button("Try again", () => this.#begin(tincture))]));
    }
    this.#canvas?.changed();
    this.place();
  }

  /** The screen is of another size. A desk and a hand each have tinctures of their own: where one became the other, what is open is made anew. */
  resized(): void {
    if (this.posture === this.#drawn) this.place();
    else this.#draw();
  }

  /** Says where everything goes, as the screen is now. */
  place(): void {
    const { clientWidth: width, clientHeight: height } = this.#stage;
    const placed = this.#placed();
    const { page, tinctures } = arranged(placed, width, height);
    this.#page.hidden = page === undefined;
    if (page) put(this.#page, page);
    const shown = new Map(tinctures.map(({ tincture, rect }, order) => [tincture, { rect, order }]));
    this.pane.hidden = tinctures.length === 0;
    for (const [tincture, { element }] of this.#slots) {
      const at = shown.get(tincture);
      element.hidden = at === undefined;
      if (!at) continue;
      put(element, at.rect);
      element.style.zIndex = String(at.order + 1);
    }
    // What is open and not in sight is a press away, whether it was put there or had no room.
    const away = placed.filter(({ tincture }) => !shown.has(tincture));
    this.shelf.hidden = away.length === 0;
    this.shelf.replaceChildren(...away.map(({ tincture }) => button(this.frames.get(tincture)?.title ?? tincture, () => this.open(tincture))));

    const over = this.#over ? [rectOf(this.#over)] : [];
    const { posture } = this;
    const say = (key: string, at: HTMLElement, isShown: boolean) => {
      const rect = rectOf(at);
      const covered = covering(rect, over);
      // A frame lies over all the application draws: what would cover one is only seen where the frame is not.
      this.frames.place(key, { rect, visible: isShown && covered.length === 0, posture, covered });
    };
    for (const [tincture, { frame }] of this.#slots) say(tincture, frame, shown.has(tincture));
    if (this.#canvas) say(this.#canvas.key, this.#canvas.at, page !== undefined);
  }

  #slot(tincture: string): Slot {
    const change = (to: Placement) => this.layout.change((document) => moved(document, this.posture, tincture, to));
    const title = el("strong", {}, tincture);
    const trouble = el("p", { class: "trouble", role: "alert", hidden: "" });
    const frame = el("div", { class: "slot" });
    const bar = el(
      "header",
      {},
      title,
      icon("To the left", "left", () => change({ placement: "tile", side: "left", share: 4000 })),
      icon("To the right", "right", () => change({ placement: "tile", side: "right", share: 4000 })),
      icon("In a window", "window", () => change({ placement: "window", geometry: { x: 2500, y: 1500, w: 5000, h: 6000 } })),
      icon("On the whole screen", "full", () => change({ placement: "full" })),
      icon("Out of sight", "away", () => this.layout.change((document) => minimised(document, this.posture, tincture))),
      button("Close", () => this.close(tincture)),
    );
    const corner = el("div", { class: "corner", "aria-hidden": "true" });
    const element = el("section", { class: "app" }, bar, trouble, frame, corner);
    this.#drags(tincture, bar, element, (from, x, y) => ({ ...from, x: from.x + x, y: from.y + y }));
    this.#drags(tincture, corner, element, (from, x, y) => ({ ...from, w: from.w + x, h: from.h + y }));
    return { element, title, trouble, frame };
  }

  /** Moves a window by `handle` as it is dragged, and tells the home once it is let go. */
  #drags(tincture: string, handle: HTMLElement, element: HTMLElement, by: (from: Geometry, x: number, y: number) => Geometry): void {
    let from: { x: number; y: number; geometry: Geometry } | undefined;
    handle.addEventListener("pointerdown", (event) => {
      const app = this.#placed().find((placed) => placed.tincture === tincture);
      if (app?.placement !== "window" || (event.target as HTMLElement).tagName === "BUTTON") return;
      const { clientWidth, clientHeight } = this.#stage;
      const [stage, at] = [rectOf(this.#stage), rectOf(element)];
      // From where it is drawn, which is no wider than the screen, and not from where it was once put.
      const geometry = { x: ((at.x - stage.x) / clientWidth) * WHOLE, y: ((at.y - stage.y) / clientHeight) * WHOLE, w: (at.width / clientWidth) * WHOLE, h: (at.height / clientHeight) * WHOLE };
      from = { x: event.clientX, y: event.clientY, geometry };
      handle.setPointerCapture(event.pointerId);
    });
    handle.addEventListener("pointermove", (event) => {
      if (!from) return;
      const { clientWidth, clientHeight } = this.#stage;
      const geometry = by(from.geometry, ((event.clientX - from.x) / clientWidth) * WHOLE, ((event.clientY - from.y) / clientHeight) * WHOLE);
      this.#moving = { tincture, to: { placement: "window", geometry: within(geometry) } };
      this.place();
    });
    const ends = () => {
      from = undefined;
      const moving = this.#moving;
      this.#moving = undefined;
      if (moving) void this.layout.change((document) => moved(document, this.posture, tincture, moving.to));
    };
    handle.addEventListener("pointerup", ends);
    handle.addEventListener("pointercancel", ends);
  }
}

type Geometry = { x: number; y: number; w: number; h: number };

/** `geometry` as a layout holds one: whole numbers, and all of it on the screen. */
function within({ x, y, w, h }: Geometry): Geometry {
  const side = (value: number, least: number) => Math.round(Math.min(WHOLE, Math.max(least, value)));
  return { x: side(x, 0), y: side(y, 0), w: side(w, 1), h: side(h, 1) };
}

const rectOf = (element: HTMLElement): Rect => {
  const { x, y, width, height } = element.getBoundingClientRect();
  return { x, y, width, height };
};

function put(element: HTMLElement, { x, y, width, height }: Rect): void {
  Object.assign(element.style, { left: `${x}px`, top: `${y}px`, width: `${width}px`, height: `${height}px` });
}
