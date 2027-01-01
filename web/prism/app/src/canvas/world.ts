// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's canvas as a world on the stage: the drawing surface, what a
// pointer and a keyboard do there, the name over what is looked at, and the
// panel that opens on it. What draws is loaded when a world is first asked
// for, and all of it is let go of when its person looks another way. The
// panel holds the node itself, as the board draws it: a control in it is the
// one control there is.

import { isTab } from "../../../shared/src/keys.ts";
import { button, el, focuses } from "../dom.ts";
import type { Posture } from "../layout.ts";
import { type Asks, drawn } from "../markdown.ts";
import { when } from "../parts.ts";
import type { LensId } from "../themes.ts";
import type { Palette } from "./colours.ts";
import { type Landmark, type Plan, type Spoken, type Standing, type Survey, laid, people, standsAt, surveyed } from "./landmarks.ts";
import { Pace } from "./pace.ts";
import type { Clock, Presence } from "./presence.ts";
import type { CanvasStore } from "./store.ts";
import type { NodeId, Point } from "./types.ts";
import { propsOf } from "./types.ts";
import { type Look, LOSSES, LOSS_WINDOW_MS, RESTORE_MS, TOO_SLOW, dollied, panned, turned } from "./viewport3d.ts";

export type WorldId = Exclude<LensId, "studio">;

/** What draws one world. Every length of the screen is in its CSS pixels, from the top left. */
export interface World {
  resize(width: number, height: number, ratio: number): void;
  /** Builds what is new or another, and lets go of what is there no more. */
  set(survey: Survey, plan: Plan, palette: Palette): void;
  people(standing: readonly Standing[]): void;
  /** Lifts what is under a pointer, and rings what is chosen. */
  mark(hovered: string | undefined, chosen: string | undefined): void;
  /** A look that takes in everything. */
  around(): Look;
  /** A look at one landmark, from the side `from` is on. */
  near(id: string, from: Look): Look | undefined;
  /** Draws it from `look`, `seconds` on. `still` holds what moves by itself. */
  frame(look: Look, seconds: number, still: boolean): void;
  /** Where on the screen the name of a landmark goes. */
  at(id: string): Point | undefined;
  /** The landmark under a point of the screen. */
  pick(at: Point): string | undefined;
  dispose(): void;
}

/** Loads what draws a world, and draws it on `canvas`. Where nobody wants it by the time it is loaded, no context is made and nothing comes of it. */
export type WorldLoad = (canvas: HTMLCanvasElement, world: WorldId, isWanted: () => boolean) => Promise<World | undefined>;
const loadWorld: WorldLoad = async (canvas, world, isWanted) => {
  const { mountWorld } = await import("./stage3d.ts");
  return isWanted() ? mountWorld(canvas, world) : undefined;
};

export interface WorldOptions {
  store: CanvasStore;
  presence: Presence;
  palette: Palette;
  posture(): Posture;
  asks: Asks;
  shared: boolean;
  name(person: string): string;
  /** The newest of what was said, oldest first. */
  messages(): readonly Spoken[];
  picture(node: NodeId): Landmark["picture"];
  /** A panel opened on a node or closed: the board puts the node itself in `slot`. */
  opened(): void;
  /** Picks a node out, to go with the person's next words. */
  point(node: NodeId): void;
  askAqua(node: NodeId): void;
  showMessage(message: string): void;
  /** Goes back to the board, and looks at a scene there where one is named. */
  leave(scene?: NodeId): void;
  /** Opens this home in its person's browser, where that is not where they are. */
  elsewhere?: (() => (() => void) | undefined) | undefined;
  clock: Clock;
  nextFrame(run: (ms: number) => void): void;
  load?: WorldLoad;
}

/** A press that went further than this was no press. */
const STILL = 5;
/** What moves by itself is drawn this often, and no more: thirty times a second. */
const AMBIENT_MS = 32;
/** How quickly a look goes where it is going: most of the way in this long. */
const EASE_MS = 170;

const near = (one: Look, other: Look): boolean => Math.abs(one.distance - other.distance) + Math.abs(one.azimuth - other.azimuth) * 10 + Math.abs(one.polar - other.polar) * 10 + Math.hypot(one.target.x - other.target.x, one.target.y - other.target.y, one.target.z - other.target.z) < 0.02;
const between = (from: Look, to: Look, part: number): Look => {
  const go = (one: number, other: number) => one + (other - one) * part;
  return { target: { x: go(from.target.x, to.target.x), y: go(from.target.y, to.target.y), z: go(from.target.z, to.target.z) }, distance: go(from.distance, to.distance), azimuth: go(from.azimuth, to.azimuth), polar: go(from.polar, to.polar), field: to.field };
};
/** How far off a world is looked at from, and how far about its middle: past all that ever stands in one, seen through the narrowest screen. */
const FURTHEST = 900;
const ABOUT = 160;
/** A look from over the ground, and from no further than the world is drawn. */
const held = (look: Look): Look => ({ ...look, polar: Math.min(1.48, Math.max(0.12, look.polar)), distance: Math.min(FURTHEST, Math.max(6, look.distance)), target: { x: Math.min(ABOUT, Math.max(-ABOUT, look.target.x)), y: Math.min(14, Math.max(-14, look.target.y)), z: Math.min(ABOUT, Math.max(-ABOUT, look.target.z)) } });
const isStill = (): boolean => globalThis.matchMedia?.("(prefers-reduced-motion: reduce)").matches === true;

export class WorldView {
  readonly #to: WorldOptions;
  readonly #label = el("p", { class: "cv-world-label", "aria-hidden": "true", hidden: "" });
  readonly #said = el("p", { class: "unseen", role: "status" });
  readonly #note = el("p", { class: "cv-world-note", role: "status" });
  readonly #why = el("p", {});
  readonly #browses = button("Open in your browser", () => this.#to.elsewhere?.()?.(), { hidden: "" });
  readonly #failed: HTMLElement;
  readonly #ground = el("div", { class: "cv-world-ground", tabindex: "0", role: "application", "aria-label": "This thread as a place. Tab or the arrow keys go from item to item, Enter opens one, Escape closes it." });
  readonly #panel = el("section", { class: "cv-world-panel", role: "dialog", tabindex: "-1", hidden: "" });
  readonly element: HTMLElement;
  /** Where the board puts the node that is open. */
  readonly slot = el("div", { class: "cv-world-slot" });

  #canvas: HTMLCanvasElement | undefined;
  #world: World | undefined;
  #shown: WorldId | undefined;
  /** Counts what ends a loading: another world, a lost context, the end. */
  #life = 0;
  #losses: number[] = [];
  #waits: (() => void) | undefined;

  #survey: Survey = { landmarks: [], links: [], more: 0 };
  #plan: Plan = laid([]);
  /** The survey is not what the document says any more. */
  #stale = true;
  /** What is drawn is not what the survey says: that alone is a frame's to settle, whoever read the document meanwhile. */
  #old = true;
  #moved = true;
  #look: Look | undefined;
  #goal: Look | undefined;
  /** Its person has not looked anywhere of their own yet: the whole of it stays in view. */
  #whole = true;
  #hovered: string | undefined;
  #chosen: string | undefined;
  #open: string | undefined;
  /** Where a pointer is that nobody holds. */
  #over: Point | undefined;
  /** The next Tab leaves the world. */
  #leaving = false;
  #size = { width: 0, height: 0, ratio: 0 };
  #asked = false;
  #last = 0;
  readonly #pace = new Pace();
  /** Something of the look itself changed since it was last drawn. */
  #dirty = false;
  /** What stands in the world was built anew since all of it was last looked at. */
  #refits = false;
  /** The context is lost: nothing is drawn until there is another. */
  #lostNow = false;
  /** There is no world to be in, and what is said of that stands over the ground: nothing under it is reached. */
  #blocked = false;
  /** The parts of the open panel that say what its landmark says, each put right where it stands. */
  #parts: { kind: string; heading: HTMLElement; shows: HTMLElement; says: string; point?: HTMLButtonElement; pointed?: HTMLElement } | undefined;
  /** What goes with the person's next words. */
  #picked: readonly NodeId[] = [];

  constructor(to: WorldOptions) {
    this.#to = to;
    this.#failed = el("div", { class: "cv-world-failed", role: "alert", hidden: "" }, this.#why, el("div", { class: "acts" }, button("Try 3D again", () => {
      this.#pace.anew();
      this.#again();
      focuses(this.#ground, { preventScroll: true });
    }), this.#browses, button("Back to Studio", () => to.leave(), { class: "primary" })));
    this.element = el("div", { class: "cv-world", hidden: "" }, this.#ground, this.#label, this.#note, this.#said, this.#panel, this.#failed);
    this.#hands();
  }

  /** The node the panel is open on, if it is on one. */
  get node(): NodeId | undefined {
    return this.#open === undefined ? undefined : this.#landmark(this.#open)?.node;
  }

  /** Whether a world is what the stage shows. */
  get isShown(): boolean {
    return this.#shown !== undefined;
  }

  /** Shows a world in place of the board, or lets go of the one there is. */
  show(world: WorldId | undefined): void {
    if (world === this.#shown) return;
    const wasShown = this.#shown !== undefined;
    this.#shown = world;
    this.#pace.anew();
    this.element.hidden = world === undefined;
    this.#losses = [];
    if (world === undefined) {
      this.#drop();
      this.#block(false);
      this.#close();
      this.#chosen = this.#hovered = this.#look = this.#goal = undefined;
      this.#whole = true;
      return;
    }
    if (!wasShown) this.#stale = true;
    this.#read();
    this.#again();
  }

  /** The document or what was said changed. */
  changed(): void {
    if (!this.#shown) return;
    this.#stale = this.#old = true;
    // Whoever reads a panel reads it as it is now, whether or not the world is drawn meanwhile.
    if (this.#open !== undefined) this.#read();
    this.#ask();
  }

  /** Someone came, went or looked elsewhere. */
  presenceChanged(): void {
    if (!this.#shown) return;
    this.#moved = true;
    this.#ask();
  }

  /** What goes with the person's next words is another: the panel says whether its node does. */
  pickedChanged(picked: readonly NodeId[]): void {
    this.#picked = picked;
    const { node } = this;
    const goes = node !== undefined && picked.includes(node);
    this.#parts?.point?.setAttribute("aria-pressed", String(goes));
    if (this.#parts?.pointed) this.#parts.pointed.textContent = goes ? "It goes with your next message." : "";
  }

  resize(): void {
    if (this.#shown) this.#ask();
  }

  fit(): void {
    if (!this.#world) return;
    this.#whole = true;
    this.#goal = this.#world.around();
    this.#ask();
  }

  zoom(factor: number): void {
    this.#looks((look) => dollied(look, 1 / factor));
  }

  /** Goes to a node, or to what it is inside, and opens it. */
  lookAt(node: NodeId): void {
    if (this.#blocked) return;
    this.#read();
    const id = standsAt(this.#to.store, this.#survey, node);
    if (id !== undefined) this.#opens(id);
  }

  end(): void {
    this.#shown = undefined;
    this.#drop();
    this.#open = undefined;
  }

  // ── what draws ───────────────────────────────────────────────

  /** Lets go of what draws, with everything it has on the graphics card, and of its context. */
  #drop(): void {
    this.#life++;
    this.#waits?.();
    this.#waits = undefined;
    this.#lostNow = false;
    const world = this.#world;
    this.#world = undefined;
    this.#canvas?.remove();
    this.#canvas = undefined;
    world?.dispose();
    this.#label.hidden = true;
  }

  /** Begins the world anew, on a drawing surface of its own. */
  #again(): void {
    this.#drop();
    const world = this.#shown;
    if (!world) return;
    const life = this.#life;
    const canvas = el("canvas", { class: "cv-world-canvas", "aria-hidden": "true" });
    this.#canvas = canvas;
    canvas.addEventListener("webglcontextlost", (event) => {
      if (life !== this.#life) return;
      event.preventDefault();
      this.#lost();
    });
    canvas.addEventListener("webglcontextrestored", () => life === this.#life && this.#again());
    this.#ground.replaceChildren(canvas);
    this.#block(false);
    this.#note.textContent = "Building the world…";
    (this.#to.load ?? loadWorld)(canvas, world, () => life === this.#life).then(
      (made) => {
        // One that comes once its person looks another way draws nothing, and holds nothing.
        if (life !== this.#life || !made) return made?.dispose();
        this.#world = made;
        this.#size = { width: 0, height: 0, ratio: 0 };
        this.#last = 0;
        this.#old = this.#moved = true;
        this.#tellMore();
        this.#ask();
      },
      () => life === this.#life && this.#fails("3D cannot be drawn on this screen."),
    );
  }

  /** The context was lost. It is waited for, with nothing drawn, and the world is built again in the one that comes. */
  #lost(): void {
    this.#lostNow = true;
    const now = this.#to.clock.now();
    this.#losses = [...this.#losses.filter((at) => now - at < LOSS_WINDOW_MS), now];
    this.#note.textContent = "3D stopped. It starts again by itself.";
    this.#waits?.();
    if (this.#losses.length >= LOSSES) return this.#fails("3D keeps stopping on this screen.");
    this.#waits = this.#to.clock.after(RESTORE_MS, () => this.#fails("3D stopped, and did not start again."));
  }

  /** It moves no more: what is on the screen stays there as a picture, under what is said of it. */
  #tooSlow(drawn: HTMLCanvasElement): void {
    const picture = el("canvas", { class: "cv-world-canvas", "aria-hidden": "true", width: String(drawn.width), height: String(drawn.height) });
    (picture as Partial<HTMLCanvasElement>).getContext?.("2d")?.drawImage(drawn, 0, 0);
    this.#fails(TOO_SLOW, picture);
  }

  /** There is no world to be in, and why. A last `picture` of it stands behind that, where there is one. */
  #fails(why: string, picture?: HTMLCanvasElement): void {
    this.#drop();
    if (picture) this.#ground.append(picture);
    this.#failed.toggleAttribute("data-over", picture !== undefined);
    this.#browses.hidden = !picture || !this.#to.elsewhere?.();
    this.#note.textContent = "";
    this.#why.textContent = `${why} Everything here is on the board in Studio too.`;
    // Whoever asked for the world, or was in it, goes on from what is said of it. Nobody is taken away from what they are writing elsewhere.
    const focused = document.activeElement as HTMLElement | null;
    let inPanel = false;
    for (let at = focused; at; at = at.parentElement) {
      if (at === this.#panel) {
        inPanel = true;
        break;
      }
    }
    const isWriting = focused !== null && !inPanel && ["textarea", "input"].includes(focused.tagName.toLowerCase());
    this.#close();
    this.#chosen = undefined;
    this.#block(true);
    if (!isWriting) focuses(this.#failed.querySelector<HTMLElement>(".primary"));
  }

  /** Lays what is said of a world that is not there over the ground, and takes the ground out of reach under it, or gives it back. */
  #block(on: boolean): void {
    this.#blocked = on;
    this.#failed.hidden = !on;
    this.#ground.inert = on;
    this.#ground.setAttribute("tabindex", on ? "-1" : "0");
  }

  #ask(): void {
    if (this.#asked || !this.#world || this.#lostNow) return;
    this.#asked = true;
    this.#to.nextFrame((ms) => {
      this.#asked = false;
      this.#draw(ms);
    });
  }

  /** Reads the document anew where it changed, and works out where everything stands. What is drawn is put right by the next frame. */
  #read(): void {
    if (!this.#stale) return;
    const { store, messages, picture } = this.#to;
    this.#survey = surveyed(store, messages(), picture);
    this.#plan = laid(this.#survey.landmarks);
    this.#stale = false;
    this.#moved = true;
    if (this.#chosen !== undefined && !this.#landmark(this.#chosen)) this.#chosen = undefined;
    const open = this.#open === undefined ? undefined : this.#landmark(this.#open);
    if (open) this.#tells(open);
    else this.#close();
    this.#tellMore();
  }

  /** Says at the foot of the world what is not to be seen in it. */
  #tellMore(): void {
    const { store } = this.#to;
    const { more, landmarks } = this.#survey;
    if (this.#world && !this.#lostNow) this.#note.textContent = more > 0 ? `${more} more in Studio` : landmarks.length === 0 && store.standing === "live" ? "Nothing is on this canvas yet." : "";
  }

  /** Has what draws stand as the document says now, where it does not yet. */
  #builds(world: World): void {
    this.#read();
    if (!this.#old) return;
    world.set(this.#survey, this.#plan, this.#to.palette);
    this.#old = false;
    this.#refits = true;
  }

  #draw(ms: number): void {
    const world = this.#world;
    if (!world || !this.#shown || this.#lostNow) return this.#pace.pauses();
    const { width, height } = this.#ground.getBoundingClientRect();
    // Out of sight, nothing is drawn: the next change of size asks again.
    if (width < 1 || height < 1) return this.#pace.pauses();
    const isSlow = this.#pace.frame(ms);
    const still = isStill();
    const elapsed = this.#last === 0 ? 16 : ms - this.#last;
    const isAmbient = !this.#goal && !this.#over && !this.#old && !this.#moved && this.#size.width === width && this.#size.height === height && !this.#dirty;
    if (isAmbient && (still || elapsed < AMBIENT_MS)) return this.#goesOn(ms, still);
    this.#last = ms;
    this.#dirty = false;

    const { ratio } = this.#pace;
    const isResized = this.#size.width !== width || this.#size.height !== height || this.#size.ratio !== ratio;
    if (isResized) {
      world.resize(width, height, ratio);
      this.#size = { width, height, ratio };
    }
    const { store, presence, palette, name } = this.#to;
    this.#builds(world);
    if (this.#moved) {
      world.people(people(presence.others, store, this.#survey, this.#plan, name, (nth) => palette.person(nth)));
      this.#moved = false;
    }
    if (this.#whole && (this.#refits || isResized)) this.#goal = world.around();
    this.#refits = false;
    this.#look ??= this.#goal ?? world.around();
    if (this.#goal) {
      this.#look = still || near(this.#look, this.#goal) ? this.#goal : between(this.#look, this.#goal, 1 - Math.exp(-Math.min(elapsed, 100) / EASE_MS));
      if (this.#look === this.#goal) this.#goal = undefined;
    }
    if (this.#over) {
      this.#hovers(world.pick(this.#over));
      this.#over = undefined;
    }
    world.mark(this.#hovered, this.#open ?? this.#chosen);
    world.frame(this.#look, Math.min(elapsed, 100) / 1000, still);
    this.#names(world);
    if (isSlow && this.#canvas) return this.#tooSlow(this.#canvas);
    this.#goesOn(ms, still);
  }

  /** The next frame follows at once while something moves by itself, is on its way, or was just turned. */
  #goesOn(ms: number, still: boolean): void {
    if (this.#goal || !still || this.#pace.isTurned(ms)) this.#ask();
    else this.#pace.pauses();
  }

  /** The name over what is under the pointer, or else over what is chosen. */
  #names(world: World): void {
    const id = this.#hovered ?? (this.#open === undefined ? this.#chosen : undefined);
    const of = id === undefined ? undefined : this.#landmark(id);
    const at = of && world.at(of.id);
    this.#label.hidden = !at;
    if (!of || !at) return;
    const says = `${of.title} · ${of.kind}`;
    if (this.#label.textContent !== says) this.#label.textContent = says;
    this.#label.style.transform = `translate(${Math.round(at.x)}px, ${Math.round(at.y)}px) translate(-50%, -100%)`;
  }

  // ── what a hand does ─────────────────────────────────────────

  #landmark(id: string): Landmark | undefined {
    return this.#survey.landmarks.find((one) => one.id === id);
  }

  #hovers(id: string | undefined): void {
    this.#hovered = id;
    this.#ground.style.cursor = id === undefined ? "" : "pointer";
  }

  #looks(change: (look: Look) => Look): void {
    const from = this.#goal ?? this.#look;
    if (!from) return;
    this.#whole = false;
    this.#goal = undefined;
    this.#look = held(change(from));
    this.#pace.turns();
    this.#dirty = true;
    this.#ask();
  }

  /** Goes and stands before a landmark, with room beside it for the panel. */
  #goes(id: string): void {
    const from = this.#goal ?? this.#look;
    const world = this.#world;
    if (!from || !world) return;
    // It is gone to where it stands now, though no frame was drawn since it moved.
    if (!this.#lostNow) this.#builds(world);
    const look = world.near(id, from);
    if (!look) return;
    this.#whole = false;
    const { width, height } = this.#size;
    this.#goal = this.#to.posture() === "hand" ? panned(dollied(look, 1.35), 0, this.#open === undefined ? 0 : -height * 0.17, height) : panned(look, this.#open === undefined ? 0 : -Math.min(190, width * 0.18), 0, height);
    this.#ask();
  }

  #choose(id: string): void {
    this.#chosen = id;
    this.#leaving = false;
    const of = this.#landmark(id);
    if (of) this.#said.textContent = `${of.title}, ${of.kind}`;
    this.#goes(id);
  }

  #opens(id: string): void {
    const of = this.#landmark(id);
    if (!of) return;
    this.#open = this.#chosen = id;
    this.#leaving = false;
    this.slot.replaceChildren();
    this.#parts = undefined;
    this.#tells(of);
    this.#panel.hidden = false;
    this.#panel.scrollTop = 0;
    this.#to.opened();
    this.#goes(id);
    focuses(this.#panel, { preventScroll: true });
  }

  /**
   * Has the open panel say what its landmark says now. The node itself, in
   * its slot, is the board's to draw: it stays where it is, with whatever a
   * person is typing into it, and only what the panel says around it is put
   * right.
   */
  #tells(of: Landmark): void {
    const { heading, says, shows } = this.#about(of);
    const title = `${of.title}, ${of.kind}`;
    if (this.#panel.getAttribute("aria-label") !== title) this.#panel.setAttribute("aria-label", title);
    if (this.#parts?.kind !== of.kind) this.#lays(of);
    const parts = this.#parts;
    if (!parts) return;
    if (parts.heading.textContent !== heading) parts.heading.textContent = heading;
    if (parts.says === says) return;
    parts.says = says;
    parts.shows.replaceChildren(...shows());
  }

  /** Lays out the panel for a landmark of its kind: its heading, what is said of it, the node's own place, and what can be done with it. */
  #lays(of: Landmark): void {
    const { shared, point, askAqua, leave, showMessage } = this.#to;
    const { message, node, form } = of;
    const heading = el("h3", {});
    const shows = el("div", { class: "cv-world-shows" });
    const top = el("header", {}, heading, button("Close", () => this.#shut(), { class: "cv-world-close" }));
    this.#parts = { kind: of.kind, heading, shows, says: "" };
    if (message || node === undefined) {
      this.#panel.replaceChildren(top, shows, el("div", { class: "acts" }, message && button("Show in Messages", () => showMessage(message.id), { class: "primary" })));
      return;
    }
    const points = button("Point in chat", () => point(node), { class: "primary", "aria-pressed": "false" });
    const pointed = el("p", { class: "quiet cv-world-pointed", role: "status" });
    Object.assign(this.#parts, { point: points, pointed });
    const acts = el("div", { class: "acts" }, points, shared && button("Ask my Aqua", () => askAqua(node), { class: "cv-world-ask" }), form === "crystal" && button("Open in Studio", () => leave(node)));
    this.#panel.replaceChildren(top, shows, this.slot, acts, pointed);
    this.pickedChanged(this.#picked);
  }

  /** What the panel says of a landmark: its heading, and the rest as elements, with the words that tell one saying from another. */
  #about(of: Landmark): { heading: string; says: string; shows(): HTMLElement[] } {
    const { store, asks, picture } = this.#to;
    const { message, node } = of;
    if (message) {
      const said = message.says.length > 1200 ? `${message.says.slice(0, 1200)}…` : message.says;
      return {
        heading: message.who,
        says: JSON.stringify([said, message.isMarkdown, message.at]),
        // What a person wrote is shown as they wrote it. What an Aqua wrote is Markdown.
        shows: () => [el("div", { class: "cv-world-said" }, ...(message.isMarkdown ? drawn(said, asks) : [el("p", { class: "cv-text" }, said)])), ...(message.at === undefined ? [] : [el("p", { class: "quiet cv-world-when" }, when(message.at))])],
      };
    }
    const view = node === undefined ? undefined : store.view(node);
    if (!view || node === undefined) return { heading: of.title, says: "", shows: () => [] };
    const kinds = ["note", "annotation", "markdown", "button", "slider", "toggle", "inspector"] as const;
    // What says its own name is headed by what it is.
    const isNamed = kinds.some((kind) => propsOf(view, kind)) || (propsOf(view, "box") ?? propsOf(view, "form") ?? propsOf(view, "chart"))?.title !== undefined;
    const shape = propsOf(view, "shape");
    const isScene = propsOf(view, "scene") !== undefined;
    const shown = picture(node);
    // A picture or a shape is not an element of the board: what stands in for it there says nothing more here.
    this.slot.classList.toggle("cv-world-bare", shown !== undefined || shape !== undefined || isScene);
    return {
      heading: isNamed ? of.kind : of.title,
      says: JSON.stringify([shape?.text, isScene, shown && [shown.of, of.words || of.title]]),
      shows: () => {
        const parts: HTMLElement[] = [];
        if (shown) {
          const copy = el("canvas", { class: "cv-world-picture", role: "img", "aria-label": of.words || of.title });
          const shrink = Math.min(1, 720 / shown.image.width);
          [copy.width, copy.height] = [Math.round(shown.image.width * shrink), Math.round(shown.image.height * shrink)];
          (copy as Partial<HTMLCanvasElement>).getContext?.("2d")?.drawImage(shown.image, 0, 0, copy.width, copy.height);
          parts.push(copy);
        }
        if (shape?.text) parts.push(el("p", { class: "cv-text" }, shape.text));
        if (isScene) parts.push(el("p", { class: "quiet" }, "A 3D scene of its own. It is looked at in Studio."));
        return parts;
      },
    };
  }

  /** Closes the panel. The board takes the node back out of it. */
  #close(): void {
    if (this.#open === undefined) return;
    this.#open = undefined;
    this.#panel.hidden = true;
    this.#panel.replaceChildren();
    this.#parts = undefined;
    this.#to.opened();
  }

  /** Its person closed the panel: the keyboard goes back to the ground. */
  #shut(): void {
    this.#close();
    focuses(this.#ground, { preventScroll: true });
    this.#dirty = true;
    this.#ask();
  }

  #steps(by: 1 | -1, wraps: boolean): boolean {
    this.#read();
    const { landmarks } = this.#survey;
    if (landmarks.length === 0) return false;
    const at = landmarks.findIndex(({ id }) => id === this.#chosen);
    const next = at < 0 ? (by > 0 ? 0 : landmarks.length - 1) : at + by;
    if (!wraps && (next < 0 || next >= landmarks.length)) return false;
    this.#choose((landmarks[(next + landmarks.length) % landmarks.length] as Landmark).id);
    return true;
  }

  #hands(): void {
    const ground = this.#ground;
    const down = new Map<number, Point>();
    let went = 0;
    let pans = false;
    const at = (event: { clientX: number; clientY: number }): Point => {
      const over = ground.getBoundingClientRect();
      return { x: event.clientX - over.x, y: event.clientY - over.y };
    };
    ground.addEventListener("pointerdown", (event: PointerEvent) => {
      if (this.#blocked) return;
      focuses(ground, { preventScroll: true });
      ground.setPointerCapture(event.pointerId);
      down.set(event.pointerId, at(event));
      if (down.size > 1) return void (went = STILL);
      went = 0;
      pans = event.shiftKey || event.button === 1 || event.button === 2;
    });
    ground.addEventListener("pointermove", (event: PointerEvent) => {
      const now = at(event);
      const was = down.get(event.pointerId);
      if (!was) {
        if (event.pointerType !== "touch") this.#over = now;
        return this.#ask();
      }
      const [dx, dy] = [now.x - was.x, now.y - was.y];
      went += Math.abs(dx) + Math.abs(dy);
      const high = this.#size.height || 1;
      if (went < STILL) return;
      if (down.size === 1) this.#looks((look) => (pans ? panned(look, dx, dy, high) : turned(look, dx, dy)));
      else {
        const other = [...down].find(([id]) => id !== event.pointerId)?.[1] as Point;
        this.#looks((look) => panned(dollied(look, Math.hypot(was.x - other.x, was.y - other.y) / (Math.hypot(now.x - other.x, now.y - other.y) || 1)), dx / 2, dy / 2, high));
      }
      down.set(event.pointerId, now);
    });
    ground.addEventListener("pointerup", (event: PointerEvent) => {
      if (!down.delete(event.pointerId) || down.size > 0 || went >= STILL || event.button === 2) return;
      const id = this.#world?.pick(at(event));
      if (id !== undefined) this.#opens(id);
      else if (this.#open !== undefined) this.#shut();
      else this.#chosen = undefined;
      this.#dirty = true;
      this.#ask();
    });
    ground.addEventListener("pointercancel", (event: PointerEvent) => void down.delete(event.pointerId));
    ground.addEventListener("pointerleave", () => {
      this.#over = undefined;
      this.#hovers(undefined);
      this.#dirty = true;
      this.#ask();
    });
    ground.addEventListener("contextmenu", (event) => event.preventDefault());
    ground.addEventListener(
      "wheel",
      (event: WheelEvent) => {
        event.preventDefault();
        this.#looks((look) => dollied(look, Math.exp(event.deltaY * (event.ctrlKey ? 0.01 : 0.0012))));
      },
      { passive: false },
    );
    ground.addEventListener("blur", () => void (this.#leaving = false));
    ground.addEventListener("keydown", (event: KeyboardEvent) => {
      const { key } = event;
      if (this.#blocked) return;
      if (isTab(event)) {
        if (this.#leaving || !this.#steps(event.shiftKey ? -1 : 1, false)) return;
      } else if (key === "ArrowRight" || key === "ArrowDown") this.#steps(1, true);
      else if (key === "ArrowLeft" || key === "ArrowUp") this.#steps(-1, true);
      else if ((key === "Enter" || key === " ") && this.#chosen !== undefined) this.#opens(this.#chosen);
      else if (key === "+" || key === "=") this.zoom(1.2);
      else if (key === "-") this.zoom(1 / 1.2);
      else if (key === "0") this.fit();
      else if (key === "Escape") {
        if (this.#open !== undefined) this.#shut();
        else {
          this.#chosen = undefined;
          this.#leaving = true;
          this.#dirty = true;
          this.#ask();
        }
      } else return;
      event.preventDefault();
    });
    this.#panel.addEventListener("keydown", (event) => {
      // An Escape that an input method takes is what it is typing given up, and not the panel.
      if (event.key !== "Escape" || event.isComposing || event.keyCode === 229) return;
      event.preventDefault();
      event.stopPropagation();
      this.#shut();
    });
  }
}
