// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's canvas on a screen. Three layers lie over one plane: what is
// painted, the structured kinds as real elements, and the 3D scenes. Every
// node stands at the rectangle its home resolved; nothing here works out a
// layout or writes a measured size back. Only what is near the view is
// mounted, and an outline of everything stays on the page. In a hand the
// canvas opens as one column of its nodes, with the board one tap away.
// Whoever chose to walk the canvas as a world has that on the stage instead.

import type { Appearance } from "../appearance.ts";
import { type TileView, type Tiles, tileView } from "../tiles.ts";
import { type View, button, el, floating, focuses, sayings } from "../dom.ts";
import type { Posture } from "../layout.ts";
import { symbol } from "../icons.ts";
import type { Asks } from "../markdown.ts";
import { when } from "../parts.ts";
import { nothingYet } from "../nothing.ts";
import { LENSES } from "../themes.ts";
import { Camera, Gestures, LEGIBLE, STILL, type Size, type Under, common, freePlace, holds, meets, onScreen } from "./camera.ts";
import { Palette } from "./colours.ts";
import { checked } from "./checked.ts";
import { type Drawing, ELEMENTS, type Mounted, type Plot, aquaOf, called, calledAmong, mount, sliderFigure } from "./controls.ts";
import type { Extensions } from "./extensions.ts";
import { picture as readPicture } from "./glb.ts";
import { type Spoken, itemsOf } from "./landmarks.ts";
import { Outline } from "./outline.ts";
import { connectorPath, nearPath, paint, paintOver } from "./paint.ts";
import { POINTED, pointing } from "./pick.ts";
import { assetInterrupted } from "./port.ts";
import { type CanvasFit, budgetOf, pixelRatio, preflightAsset, preflightCanvas } from "./preflight.ts";
import { type Clock, CLOCK, Presence } from "./presence.ts";
import { Sent } from "./sent.ts";
import { CanvasStore, type Draft, type Notice, type Told, labelOf, saidOf } from "./store.ts";
import type { Acted, CanvasPort, NodeId, NodeView, Op, Part, Pick, Point, Pointing, Placed, Where } from "./types.ts";
import { ACTED, kindOf, propsOf } from "./types.ts";
import { type StageLoad, Viewports } from "./viewport3d.ts";
import { type WorldLoad, WorldView } from "./world.ts";

export interface CanvasOptions {
  port: CanvasPort;
  /** The tiles of the thread this is the canvas of. */
  tiles: Tiles;
  /** What its person filled in in forms of this canvas and did not send, where the thread keeps that beyond this view. */
  drafts?: Map<NodeId, Draft>;
  thread: string;
  live?: boolean;
  /** Whether others are seated in this thread. */
  shared: boolean;
  /** What a person is called. */
  name(person: string): string;
  asks: Asks;
  posture(): Posture;
  /** How its person's Prism looks, and which way they walk a canvas. Without it there is the board alone. */
  appearance?: Appearance;
  /** The newest of what was said in the thread, oldest first. */
  messages?(): readonly Spoken[];
  /** Shows a message among the others. */
  showMessage?(message: string): void;
  /** Opens the composer on a message to the person's own Aqua, aside the thread, with what they point at. Nothing is sent by it. */
  askAqua(pointing: Pointing): void;
  /** Answers what opens this home in its person's browser, where that is not where they are. */
  elsewhere?(): (() => void) | undefined;
  /**
   * What is picked out changed. `by` says whose doing it is: the person's
   * own hand, which picks out what goes with their next words, or the
   * home's, where something that was picked out is on the canvas no more.
   * The home's takes away from what goes with their words, and puts nothing
   * there.
   */
  pointed?(pointing: Pointing | undefined, by: "hand" | "home"): void;
  /** Whether anything lies on it, once the home has said, and again each time that is another. */
  holds?(some: boolean): void;
  clock?: Clock;
  /** What a host's build adds to what is drawn in 3D. */
  extensions?: Extensions;
  /** Decodes a picture of the board. The engine's own, unless a test gives another. */
  bitmap?: (picture: globalThis.Blob, sized: ImageBitmapOptions) => Promise<ImageBitmap>;
  load?: StageLoad;
  loadWorld?: WorldLoad;
  nextFrame?: (run: (ms: number) => void) => void;
}

/** A thread's canvas, and what of it is picked out. */
export interface CanvasView extends View {
  readonly store: CanvasStore;
  readonly presence: Presence;
  readonly viewports: Viewports;
  readonly camera: Camera;
  /** What goes with the person's words now, if anything is picked out. */
  pointing(): Pointing | undefined;
  /** Something was said in the thread. */
  spoke(): void;
  /** What people are called is another: whatever says who drew, used or stands somewhere says it anew, in its place. */
  named(): void;
  /** What is picked out goes with the person's next words, or was left out of them, or went with the last. */
  attached(goes: boolean): void;
  /** The home came into reach, anew or after it restarted, or went out of it. */
  reach(live: boolean, restarted?: boolean): void;
  /** The stage's size changed, or the posture did. */
  resize(): void;
}

/** How far past the view a node is still mounted, in pixels of the screen. */
const NEAR = 240;
/** The side of a note a hand adds and what stays free around it, in units of the board, and the most letters it says. The line above a node has room in what stays free. */
const NOTE_SIDE = 200;
const NOTE_GAP = 32;
const NOTE_CHARS = 2000;
/** How wide the line above a node comes to be at most, and how high: of one that says who used a control, which is always there, and of any other. They are the stylesheet's, in units of the board. */
const LINE_WIDE = 352;
const LINE_HIGH = { told: 84, other: 26 };
/** How long a notice stays. */
const NOTICE_MS = 8000;

/**
 * What a person did with a control, in words. An answer that picked among
 * choices names them by their place, and a place is read as the choice
 * standing there only where the form on this screen is the one that was
 * sent. Using a control is a change of its node at that revision, so that
 * is so exactly where the node's own `changed` is the sending's revision:
 * the node is neither older than the sending nor written since. How far
 * the canvas as a whole was read says nothing of one node, since its pages
 * need not agree on a revision. Of any other sending the places are said
 * as they were sent: the choices may stand in another order there, and
 * nothing here says in which.
 */
function does({ did, revision }: Acted, of: NodeView | undefined): string {
  if ("pressed" in did) return "Pressed";
  if ("moved" in did) return `Moved to ${did.moved}`;
  if ("switched" in did) return did.switched ? "Switched on" : "Switched off";
  const fields = propsOf(of, "form")?.fields ?? [];
  const asItWas = of?.changed === revision;
  // Its fields are called as the form calls them now, which may be otherwise than as it was sent: that is said.
  return `Sent: ${did.sent.map(({ key, value }) => {
    const field = fields.find((one) => one.key === key);
    return `${field ? labelOf(field) : key} = ${saidOf(value, asItWas ? field?.choices : [])}`;
  }).join("; ")}${asItWas ? "" : " (the form has changed since)"}`;
}

export function canvasView(options: CanvasOptions): CanvasView {
  const { thread, shared, name } = options;
  /** Nobody looks at it any more: nothing is read for it, and nothing that comes for it is drawn. */
  let ended = false;
  /**
   * One read of this generation is on its way at a time: its pages,
   * a model's parts and what people did with a control wait for one another
   * in the order they were asked. `still` is asked as a read's turn comes:
   * one that nobody waits for by then is not made, and comes to nothing.
   */
  let reads: Promise<unknown> = Promise.resolve();
  let reading = -1;
  function queued<Is>(run: () => Promise<Is>, still?: () => boolean): Promise<Is | undefined> {
    const generation = store.reading;
    if (reading !== generation) {
      reading = generation;
      reads = Promise.resolve();
    }
    const turn = () => (!ended && generation === store.reading && (!still || still()) ? run() : undefined);
    const next = reads.then(turn, turn);
    reads = next.catch(() => {});
    return next;
  }
  const port: CanvasPort = {
    call: (op, args) => (op === "canvas.read" ? (queued(() => options.port.call(op, args)) as never) : options.port.call(op, args)),
    sub: (stream, subject, on, cursor) => options.port.sub(stream, subject, on, cursor),
    asset: (of, blob, called) => options.port.asset(of, blob, called),
  };
  const clock = options.clock ?? CLOCK;
  const nextFrame = options.nextFrame ?? ((run: (ms: number) => void) => void globalThis.requestAnimationFrame?.(run));
  const palette = new Palette();
  const camera = new Camera();
  const gestures = new Gestures();

  const status = el("p", { class: "cv-standing quiet", role: "status" });
  const trouble = el("p", { class: "trouble", role: "alert" });
  const notices = el("ul", { class: "cv-notices", role: "status", "aria-label": "What wasn’t kept" });
  const ink = el("canvas", { class: "cv-ink", "aria-hidden": "true" });
  const plane = el("div", { class: "cv-plane" });
  const over = el("canvas", { class: "cv-over", "aria-hidden": "true" });
  const stage = el("div", { class: "cv-stage", tabindex: "0", role: "application", "aria-label": "The canvas. Drag to move items, scroll to pan, and use the outline to reach everything by keyboard." }, ink, plane, over);
  const stack = el("div", { class: "cv-stack", hidden: "" });
  const alone = el("div", { class: "cv-alone", hidden: "" });
  const acts = el("div", { class: "cv-acts", role: "dialog", "aria-label": "Everyone who used this", hidden: "" });
  const opened = el("div", { class: "cv-acts", role: "dialog", "aria-label": "Tile", hidden: "" });
  /** What stands there while there is nothing on it, not hidden either. The board beneath it is moved all the same. */
  /** Whether anything lies here, as it was last told: nothing is told before the home has said. */
  let lying: boolean | undefined;
  const bare = el("div", { class: "cv-bare", hidden: "" }, nothingYet("Nothing on the canvas yet", "Your Aqua can draw, write and build here. Ask it to, or press Add a note."));
  const body = el("div", { class: "cv-body" }, stage, stack, alone, bare, acts, opened);
  /** Which way the canvas is walked: as the board, or as a world. */
  const lens = () => options.appearance?.get().lens ?? "studio";
  const follow = el("input", { type: "checkbox" });
  const zoomed = el("output", { class: "cv-zoom" }, "100%");
  const flip = button("Canvas", () => {
    listed = !listed;
    sync();
  });
  /** What moves the board, and is of no use while a hand reads the canvas as a column. */
  const looks = [button("−", () => zoom(1 / 1.25), { "aria-label": "Zoom out" }), zoomed, button("+", () => zoom(1.25), { "aria-label": "Zoom in" }), button("Fit", fit, { title: "See everything" }), el("label", { class: "cv-follow", title: "Others in this thread see where you look" }, follow, "Let others follow")];
  /** What of those a world has no use for: it has no scale, and nobody follows a walk. */
  const flat = [zoomed, looks[4] as HTMLElement];
  /** What of the bar is used least: the board's scale, and who follows, which nobody can where a thread is one's own. Where the bar has no room for all it holds in one line, these stand together in a menu of their own. */
  const seldom = looks as HTMLElement[];
  const spare = el("div", { class: "form-panel" });
  const summary = el("summary", { title: shared ? "Zoom and follow" : "Zoom" }, el("span", {}, "More"), symbol("down"));
  /** What is said of the menu besides its name. */
  const besides = sayings();
  const more = floating(el("details", { class: "cv-more", hidden: "" }, summary, spare));
  /** Where the bar stood when it was last found too full for one line: it is tried anew once it stands elsewhere. */
  let fullAt: string | undefined;
  const lenses = LENSES.map(({ id, name: called, kind }) => ({ id, press: button(called.split(" ")[0] as string, () => options.appearance?.setLens(id), { title: `${called} (${kind})`, "aria-label": `${called}, ${kind}` }) }));
  /** A note of a person's own hand: their words, put on the board where they look. */
  const words = el("textarea", { rows: "3", maxlength: String(NOTE_CHARS), "aria-label": "What the note says", placeholder: "Write a note" });
  const sent = new Sent(words);
  const unadded = el("p", { class: "trouble", role: "alert" });
  const add: HTMLButtonElement = button("Add", addNote, { class: "send" });
  const adding = floating(el("details", { class: "cv-add" }, el("summary", {}, "Add a note"), el("div", { class: "form-panel" }, words, unadded, el("div", { class: "form-actions" }, add))));
  const undo = button("Undo", () => store.undo(), { title: "Undoes the last change you or your Aqua made since you opened this canvas", class: "cv-undo" });
  undo.replaceChildren(symbol("undo"), el("span", {}, "Undo"));
  const bar = el("header", { class: "cv-bar" }, el("strong", { class: "cv-name" }, "Canvas"), status, options.appearance && el("div", { class: "cv-lens", role: "group", "aria-label": "View" }, ...lenses.map(({ press }) => press)), ...looks, adding, undo, flip, more);

  const store = new CanvasStore(port, thread, notice, (person) => name(person) === "You", options.drafts);
  const presence = new Presence(
    port,
    thread,
    () => {
      marks();
      repaint();
      world.presenceChanged();
    },
    clock,
  );
  let size: Size = { width: 0, height: 0 };
  let selected: NodeId[] = [];
  /** Whether what is selected goes with the person's next words: they may leave it out, and it goes with one message alone. */
  let goes = false;
  /** What of the first selected node was picked out, and the revision it was picked at. */
  let picked: { revision: number; pick?: Pick; row?: string } | undefined;
  /** The node whose words a mouse selects: it was pressed twice, or by a finger, and not moved since. The words of any other move it. */
  let read: NodeId | undefined;
  const selects = (node: NodeId) => node === read && selected.length === 1 && selected[0] === node;
  let marquee: Placed | undefined;
  let cursor: Point | undefined;
  /** What a hand holds, each where it is held and which node of its name it is. */
  let dragging: Map<NodeId, { rect: Placed; made: number }> | undefined;
  let moving: { node: NodeId; value: number } | undefined;
  /** In a hand: the column of nodes, or the board. */
  let listed = true;
  let inspected: NodeId | undefined;
  let dirty = false;
  /** The board was fitted once to what was on it, if anything was. */
  let fitted = false;
  /** Its person had a hand on the board: they moved it, something on it, or what an item says. From then on it stays where they have it, until *Fit*. To pick something out is none: they may be about to ask of it. */
  let isTheirs = false;
  /** What stood on the board itself when that was last looked at. */
  let stood: ReadonlySet<NodeId> = new Set();
  const mounted = new Map<NodeId, { view: NodeView; why: string | undefined; made: Mounted }>();
  /** Nodes whose elements say something that is no longer so. */
  const old = new Set<NodeId>();
  /** Nodes whose drawing waits for an input method to finish. */
  const waiting = new Set<NodeId>();
  /** One decoding of a file as this screen holds it: what came of it, or why nothing did. What the ledger counts for it is its own, and goes with it. */
  interface Picture {
    bitmap?: ImageBitmap;
    why?: string;
    /** Calls off the reading of its file. */
    reading?: AbortController;
    /** Its file is being decoded, which nothing calls off: it is kept, with its room, until that has ended. */
    isDecoding?: true;
    /** The bytes it takes, where there was no room for them: it is read again once there is. */
    waits?: number;
    /** It is read again once the home is in reach. */
    retry?: true;
    /** A node that shows it is on the screen, and not only near it. */
    isSeen: boolean;
  }
  /** One picture for each way of decoding a file, however many nodes show it. */
  const pictures = new Map<string, Picture>();
  /** Which picture each image node near the view shows. A picture no node shows is let go of. */
  let showing = new Map<NodeId, string>();
  /** Which decoding of which file a picture is: a file decoded for a desk is not the one a hand holds. */
  const decoding = (blob: string) => `${blob}@${options.posture()}`;
  const pictureOf = (node: NodeId) => pictures.get(showing.get(node) ?? "");
  /** The charts there are, the one that lies over the others first. */
  let plots: Plot[] = [];
  /** What was last done with each control, as its home told it: for which node of the name and which revision, and the act once it is read. */
  const lastActs = new Map<NodeId, { of: string; act?: Acted; unread?: true }>();
  /** What became of the last use of each control: which node of its name it was, and what is said of it. */
  const statuses = new Map<NodeId, { made: number; says: string }>();
  /** What the canvas as a whole holds past what one may: worked out once for each change. */
  let whole: CanvasFit | undefined;
  const canvasFit = (): CanvasFit => (whole ??= preflightCanvas(store.assets(), [], budgetOf(options.posture())));

  const viewports = new Viewports({
    store,
    port,
    host: body,
    palette,
    posture: options.posture,
    picked: (_scene, node, pick, revision) => choose(node, pick, undefined, false, revision),
    elsewhere: options.elsewhere,
    clock,
    ...(options.extensions ? { extensions: options.extensions } : {}),
    ...(options.load ? { load: options.load } : {}),
    nextFrame,
  });

  const drawing: Drawing = {
    store,
    tiles: options.tiles,
    palette,
    ledger: viewports.ledger,
    name,
    shared,
    audience: shared ? "everyone here" : "you and your Aqua",
    asks: options.asks,
    // What is asked about is picked out, so that it is asked about no longer than it is there.
    askAqua: (about) => {
      const [node] = about.nodes;
      if (node !== undefined) choose(node);
      options.askAqua(view.pointing() ?? about);
    },
    showActs,
    showTile,
    lastAct,
    readLastAct: (node) => {
      lastActs.delete(node);
      mounted.get(node)?.made.attributed();
    },
    select: (node, row) => choose(node, undefined, row),
    moving: (node, value) => {
      moving = value === undefined ? undefined : { node, value };
      tell();
    },
    remove: (node) => removes([node]),
    inspect: (node) => {
      // From a world a scene is opened on the board, and never closed: there is none open there to close.
      if (world.isShown) return leaves(node);
      inspected = inspected === node ? undefined : node;
      sync();
    },
    said: (node, made, says) => {
      // It is said beside the control as it is drawn now, which may be another element than the one that was pressed.
      if (store.view(node)?.made !== made) return;
      statuses.set(node, { made, says });
      const drawn = mounted.get(node);
      if (drawn && drawn.view.made === made) drawn.made.status.textContent = says;
    },
    saying: (node, made) => (statuses.get(node)?.made === made ? (statuses.get(node)?.says ?? "") : ""),
  };

  const world = new WorldView({
    store,
    presence,
    palette,
    posture: options.posture,
    asks: options.asks,
    shared,
    name,
    messages: () => options.messages?.() ?? [],
    picture: (node) => {
      const of = showing.get(node);
      const held = pictureOf(node);
      return of !== undefined && held?.bitmap ? { of, image: held.bitmap } : undefined;
    },
    opened: () => {
      // Whoever looks at the board sees this screen's person at what they opened.
      const rect = world.node === undefined ? undefined : store.place(world.node);
      cursor = rect && { x: rect.x + rect.w / 2, y: rect.y + rect.h / 2 };
      sync();
      tell();
    },
    point: (node) => choose(node),
    askAqua: (node) => drawing.askAqua(pointing(store.revision, [node])),
    showMessage: (message) => options.showMessage?.(message),
    leave: leaves,
    elsewhere: options.elsewhere,
    clock,
    nextFrame,
    ...(options.loadWorld ? { load: options.loadWorld } : {}),
  });
  body.append(world.element);

  /** Has the board show `rect`, where its middle is out of sight. */
  function brings(rect: Placed): void {
    const middle = { x: rect.x + rect.w / 2, y: rect.y + rect.h / 2 };
    if (holds(camera.seen(size), middle)) return;
    isTheirs = true;
    [camera.x, camera.y] = [middle.x, middle.y];
    sync();
  }

  /** Goes back from a world to the board, and there looks at a scene where one is named. */
  function leaves(scene?: NodeId): void {
    if (scene !== undefined) inspected = scene;
    options.appearance?.setLens("studio");
  }

  /** Says on each slider where someone else holds it, before they let go. */
  function marks(): void {
    for (const [node, { view: drawn, made }] of mounted) {
      if (!made.remote) continue;
      const read = sliderFigure(store, propsOf(drawn, "slider") ?? {});
      made.remote(presence.others.flatMap(({ person, now }) => (now.moves?.node === node ? [`${name(person)}: ${read(now.moves.value)}`] : [])).join(", "));
    }
  }

  const outline = new Outline({
    store,
    choose: (node, pick) => {
      choose(node, pick);
      if (world.isShown) return world.lookAt(node);
      const rect = store.place(node);
      if (rect) brings(rect);
    },
    selected: () => selected,
    parts: async (blob) => {
      const parts: Part[] = [];
      for (let after: string | undefined; ; ) {
        const answer = await port.call("canvas.read", { thread, of: { parts: blob }, ...(after === undefined ? {} : { after }) });
        if (!("parts" in answer) || answer.parts.blob !== blob) throw new Error("This CYFR's answer about this file couldn’t be read.");
        parts.push(...answer.parts.parts);
        // A page may name movements alone: the parts go on after it. One that brings nothing at all, or leads nowhere new, is the last.
        const { next } = answer.parts;
        if (next === undefined || next === after || answer.parts.parts.length + answer.parts.plays.length === 0) break;
        after = next;
      }
      return parts;
    },
    faces: (blob, node_index) => viewports.faces(blob, node_index),
  });

  /**
   * Puts what was written on the board as a note, in the free place nearest
   * to the middle of what is looked at. What was typed stays until the home
   * has written it, and so does anything typed while it was on its way.
   */
  async function addNote(): Promise<void> {
    const text = words.value.trim();
    if (text === "") return focuses(words);
    unadded.textContent = "";
    // Some browsers give a button that is pressed no focus: whoever pressed it is at it all the same.
    focuses(add);
    add.disabled = true;
    sent.begin();
    const rect = freePlace(standing(), camera, NOTE_SIDE, NOTE_GAP);
    const unkept = await store.write([{ add: { node: `note-${crypto.randomUUID().slice(0, 8)}`, is: { note: { text } }, rect } }]);
    if (unkept === undefined) await sent.take();
    add.disabled = false;
    if (ended) return;
    if (unkept !== undefined) return void (unadded.textContent = unkept);
    if (!world.isShown) brings(rect);
    // Whoever went on to the field writes on in it.
    const at = document.activeElement;
    if (words.value.trim() !== "" || at === words) return;
    adding.open = false;
    // Whoever stayed at Add stays at the control. A button that is disabled may leave the focus to the page itself.
    if (at === add || at === document.body) focuses(adding.children[0] as HTMLElement);
  }

  /** Begins the reading again, where it ended and nothing reads it. */
  const again = button("Read it again", () => store.open(), { class: "cv-again", hidden: "" });
  const element = el("section", { class: "cv", "aria-label": "Canvas" }, bar, el("div", { class: "cv-banner" }, trouble, again), notices, body, outline.element, besides.element);

  // ── what is picked out ───────────────────────────────────────

  function choose(node: NodeId, pick?: Pick, row?: string, add = false, revision = store.revision): void {
    selected = [node, ...(add ? selected.filter((other) => other !== node) : [])].slice(0, POINTED);
    picked = { revision, ...(pick ? { pick } : {}), ...(row === undefined ? {} : { row }) };
    chosen();
  }

  /** How a node looks that is picked out, and one whose words are selected. */
  function dress(node: NodeId, { element }: Mounted): void {
    element.classList.toggle("cv-picked", selected.includes(node));
    element.classList.toggle("cv-selects", selects(node));
  }

  function chosen(): void {
    if (read !== undefined && !selects(read)) read = undefined;
    for (const [node, { made }] of mounted) dress(node, made);
    goes = selected.length > 0;
    options.pointed?.(view.pointing(), "hand");
    world.pickedChanged(goes ? selected : []);
    outline.draw();
    tell();
    repaint();
  }

  /** Takes nodes off the canvas. Whoever pressed what goes with them is on the board then. */
  function removes(nodes: readonly NodeId[]): void {
    store.remove(nodes);
    focuses(stage.hidden ? flip : stage);
  }

  function clear(): void {
    if (selected.length === 0) return;
    selected = [];
    picked = undefined;
    chosen();
  }

  // ── what is told ─────────────────────────────────────────────

  function tell(): void {
    const now: Where = {};
    if (cursor) now.cursor = { board: { x: Math.round(cursor.x), y: Math.round(cursor.y) } };
    if (selected.length > 0) now.picked = selected.slice(0, 32);
    if (dragging && dragging.size > 0) now.drags = [...dragging].slice(0, 16).map(([node, { rect }]) => ({ node, rect }));
    if (moving) now.moves = moving;
    now.view = { board: { center: { x: Math.round(camera.x), y: Math.round(camera.y) }, zoom: Math.round(camera.zoom * 1000) } };
    presence.tell(now);
  }

  function notice({ node, by, says }: Notice): void {
    const of = node === undefined ? undefined : store.view(node);
    const line = el("li", {}, `${of ? `${calledAmong(of)}: ` : ""}${says}${by ? ` It was ${by.through === "aqua" ? aquaOf(drawing, by.person) : name(by.person)}.` : ""}`);
    notices.append(line);
    clock.after(NOTICE_MS, () => line.remove());
  }

  /**
   * Reads what people did with a control, a page at a time, until `each`
   * has what it wants or there is no more. It is read for one node of one
   * reading: once the canvas is looked at no more, the reading began again,
   * the node is another, or `wanted` says nobody waits, no further page is
   * asked for and nothing is made of one that comes. Answers whether it was
   * read to its end.
   */
  async function readActs(of: NodeView, each: (page: readonly Acted[]) => void | boolean, wanted: () => boolean = () => true): Promise<boolean> {
    const reading = store.reading;
    const still = () => !ended && store.reading === reading && store.view(of.node)?.made === of.made && wanted();
    const node = of.node;
    for (let after: string | undefined; ; ) {
      // It is asked whether it is still wanted as its turn comes, and again as its answer does.
      const answer = await queued(() => options.port.call("canvas.read", { thread, of: { acts: node }, ...(after === undefined ? {} : { after }) }), still);
      if (answer === undefined || !still()) return false;
      if (!("acts" in answer) || each(answer.acts.acts) === true) return true;
      if (answer.acts.next === undefined || answer.acts.next === after || answer.acts.acts.length === 0) return true;
      after = answer.acts.next;
    }
  }

  /**
   * What was last done with a control: the act of the revision its node
   * names as the last. It is read of the home once for each such revision,
   * and when it is there the strip beside the control says it: the control
   * itself is not drawn anew, so what its person types into it is not
   * disturbed.
   */
  function lastAct(of: NodeView): Acted | "unread" | undefined {
    if (!of.acted) return undefined;
    const key = `${of.made}:${of.acted.last}`;
    const held = lastActs.get(of.node);
    if (held?.of === key) return held.unread ? "unread" : held.act;
    const mine: { of: string; act?: Acted; unread?: true } = { of: key };
    lastActs.set(of.node, mine);
    const { last } = of.acted;
    const finds = (page: readonly Acted[]): boolean => {
      const act = page.find(({ revision }) => revision === last);
      if (act) mine.act = act;
      return act !== undefined;
    };
    const wanted = () => lastActs.get(of.node) === mine;
    const drawn = () => {
      const made = mounted.get(of.node);
      return wanted() && made?.view.made === of.made && made.view.acted?.last === last ? made.made : undefined;
    };
    /** Says the act. One that did not come, or was in no page, is said to be unread, with the way to read it again, and is not taken for an act nobody did. */
    const says = () => {
      if (!mine.act) mine.unread = true;
      drawn()?.attributed();
    };
    void readActs(of, finds, wanted).then((read) => {
      if (read) says();
    }, says);
    return undefined;
  }

  /** The tile of the thread that is open over the board, and what ends its drawing. */
  let openTile: TileView | undefined;
  function closeTile(): void {
    openTile?.end?.();
    openTile = undefined;
    opened.hidden = true;
    opened.replaceChildren();
  }
  /** Opens a tile of the thread whole, where all of it is read and it is answered or dismissed. */
  function showTile(tile: string): void {
    closeTile();
    acts.hidden = true;
    openTile = tileView(options.tiles, tile, { aqua: (person) => aquaOf(drawing, person) });
    const close = button("Close", closeTile);
    opened.replaceChildren(openTile.element, close);
    opened.hidden = false;
    focuses(close);
  }

  /** Counts the lists that were asked for: one that is read for an earlier asking is drawn into nothing. */
  let listing = 0;
  /** Whose users the open list is of. */
  let actsOf: NodeId | undefined;
  /** Closes the open list, as its own key does. */
  let closesActs = () => {};
  acts.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || acts.hidden) return;
    event.stopPropagation();
    closesActs();
  });
  async function showActs(node: NodeId): Promise<void> {
    const of = store.view(node);
    if (!of) return;
    actsOf = node;
    const mine = ++listing;
    const list = el("ol", {});
    // The keyboard is in the list while it stands there, and back at what opened it once it is closed.
    const from = document.activeElement as HTMLElement | null;
    closesActs = () => {
      acts.hidden = true;
      if (from?.isConnected) focuses(from);
    };
    const close = button("Close", closesActs);
    acts.replaceChildren(el("h3", {}, `Everyone who used ${of ? called(of) : "this"}`), list, close);
    acts.hidden = false;
    focuses(close);
    try {
      const wanted = () => listing === mine && !acts.hidden;
      const read = await readActs(of, (page) => void list.append(...page.map((act) => el("li", {}, el("strong", {}, name(act.person)), ` · ${when(act.at)} · ${does(act, store.view(node))}`))), wanted);
      if (read && list.children.length === 0) list.append(el("li", { class: "quiet" }, "Nobody has used it yet."));
    } catch {
      if (!ended && listing === mine) list.append(el("li", { class: "trouble", role: "alert" }, "That couldn’t be read."));
    }
  }

  // ── the layers ───────────────────────────────────────────────

  function repaint(): void {
    if (dirty) return;
    dirty = true;
    nextFrame(() => {
      dirty = false;
      if (ended) return;
      const [screen, ratio] = [onScreen(body), pixelRatio(globalThis.devicePixelRatio ?? 1)];
      for (const plot of plots) plot.draw(screen, ratio);
      if (stage.hidden) return;
      // The layers are painted at the size the stage has now, whatever told of its last change.
      const now = stage.getBoundingClientRect();
      if (now.width !== size.width || now.height !== size.height) return view.resize();
      const [wide, high] = [Math.round(size.width * ratio), Math.round(size.height * ratio)];
      const painted = { camera, size, ratio, store, palette, selected, marquee, others: presence.others, name, picture: (node: NodeId) => pictureOf(node)?.bitmap };
      for (const [layer, paints] of [[ink, paint], [over, paintOver]] as const) {
        const context = (layer as Partial<HTMLCanvasElement>).getContext?.("2d");
        if (!context) continue;
        if (layer.width !== wide || layer.height !== high) [layer.width, layer.height] = [wide, high];
        paints(context, painted);
      }
    });
  }

  /** What is drawn stands elsewhere on the screen, or there is other room for it: the scenes, the charts and the layers are drawn again. */
  function redraw(): void {
    viewports.moved();
    repaint();
  }

  /** Why an image node's file is not one this screen reads at all, from its asset's facts. */
  function unfit(of: NodeView): string | undefined {
    const asset = store.asset(propsOf(of, "image")?.asset);
    if (!asset) return "its picture isn’t on this canvas.";
    if (asset.model || asset.media === "ktx2") return "its file isn’t a picture this canvas shows.";
    const past = canvasFit().assets.get(asset.asset);
    if (past !== undefined) return past;
    const fits = preflightAsset(asset, budgetOf(options.posture()), 16);
    return "refused" in fits ? fits.refused : undefined;
  }

  /** Why a node is not drawn as itself, where it is not: from its asset's facts, and from what became of its file. */
  function refusal(of: NodeView): string | undefined {
    const image = propsOf(of, "image");
    if (!image) return undefined;
    return unfit(of) ?? pictures.get(decoding(store.asset(image.asset)?.blob ?? ""))?.why;
  }

  /** Lets go of a picture: what reads it is called off, and what was decoded of it is closed and counted no more. One that is being decoded is let go of as that ends. */
  function dropPicture(of: string): void {
    const held = pictures.get(of);
    if (!held || held.isDecoding) return;
    pictures.delete(of);
    held.reading?.abort();
    held.bitmap?.close();
    viewports.ledger.release(held);
    if (held.bitmap && !ended) repaint();
  }

  /** There may be room for what there was none for: once whatever gave it is done, what waits is asked for again. */
  let easing = false;
  viewports.ledger.eased = () => {
    if (easing || ended) return;
    easing = true;
    queueMicrotask(() => {
      easing = false;
      if (ended) return;
      if ([...pictures.values()].some(({ waits }) => waits !== undefined)) sync();
      else redraw();
      world.changed();
    });
  };

  /**
   * Works out which pictures are looked at, and has each of them: those on
   * the screen before those that are only near it. A group is looked into
   * wherever its own frame is, since what it holds may reach past it, and a
   * box shows no more than itself. While the board is hidden or has no size
   * yet, and below a legible size, where a picture is drawn as a proxy, no
   * picture is read, and what was read is kept. The list of a hand says a
   * picture in words, and needs none.
   */
  function look(walks: boolean, column: boolean): void {
    const shows = new Map<NodeId, string>();
    const files = new Map<string, { blob: string; isSeen: boolean }>();
    const isDrawn = walks || (!stage.hidden && size.width > 0 && camera.zoom >= LEGIBLE);
    const looksAt = (of: NodeView, isSeen: boolean) => {
      const asset = store.asset(propsOf(of, "image")?.asset);
      if (!asset || unfit(of) !== undefined) return;
      const key = decoding(asset.blob);
      shows.set(of.node, key);
      files.set(key, { blob: asset.blob, isSeen: isSeen || files.get(key)?.isSeen === true });
    };
    const within = (container: NodeId | undefined, origin: Point, near: Placed, screen: Placed | undefined) => {
      for (const of of store.inside(container)) {
        if (of.hidden || !of.rect) continue;
        const kind = kindOf(of);
        const rect = { x: origin.x + of.rect.x, y: origin.y + of.rect.y, w: of.rect.w, h: of.rect.h };
        const box = kind === "box" ? common(rect, near) : undefined;
        if (kind === "image" && meets(rect, near)) looksAt(of, screen !== undefined && meets(rect, screen));
        else if (kind === "group") within(of.node, rect, near, screen);
        else if (box) within(of.node, rect, box, screen && common(rect, screen));
      }
    };
    // A world shows each picture on what stands for it, and the one its panel is open on before the others.
    if (walks) for (const of of itemsOf(store).items) kindOf(of) === "image" && looksAt(of, of.node === world.node);
    else if (!column) within(undefined, { x: 0, y: 0 }, camera.seen(size, NEAR), isDrawn ? camera.seen(size) : undefined);

    showing = shows;
    for (const of of [...pictures.keys()]) if (!files.has(of)) dropPicture(of);
    for (const [of, { isSeen }] of files) {
      const held = pictures.get(of);
      if (!held) continue;
      held.isSeen = isSeen;
      viewports.ledger[isSeen ? "viewed" : "unseen"](held);
    }
    if (isDrawn) for (const now of [true, false]) for (const [of, { blob, isSeen }] of files) if (isSeen === now) picture(of, blob, isSeen);
  }

  /** What is on the screen takes the room of what is not, and what is only near it none but what is free: two that are both looked at never take turns. */
  const roomFor = (held: Picture, bytes: number) => viewports.ledger.reserve(held, bytes, undefined, held.isSeen ? "unseen" : "none");

  /** Has a picture that is looked at read, unless it was: one there was no room for is read again once its room is taken. */
  function picture(of: string, blob: string, isSeen: boolean): void {
    const was = pictures.get(of);
    const held: Picture = { isSeen };
    if (was && (was.waits === undefined || store.away || !roomFor(held, was.waits))) return;
    pictures.set(of, held);
    if (store.away) Object.assign(held, { why: "its picture can’t be read while this CYFR is out of reach.", retry: true });
    else void readsPicture(of, blob, held);
  }

  /**
   * Reads a file and decodes it, once for all the nodes that show it: held
   * to its own first bytes, decoded at the size this screen holds it, and
   * counted in the ledger from before it is decoded until that has ended,
   * and for as long as what came of it is held. Its size is the one for how
   * the screen is held as it is asked for, which is what `of` names and what
   * its room is taken for, however the screen is held once its file is here.
   */
  async function readsPicture(of: string, blob: string, held: Picture): Promise<void> {
    const { ledger } = viewports;
    const budget = budgetOf(options.posture());
    /** Nothing is drawn of it, and every node that shows it says why in its place. */
    const refuse = (why: string) => {
      ledger.release(held);
      held.why = why;
      sync();
    };
    const { signal } = (held.reading = new AbortController());
    try {
      const { bytes } = await port.asset(thread, blob, signal);
      if (signal.aborted) return;
      delete held.reading;
      const read = checked(() => readPicture(new Uint8Array(bytes), budget, 16));
      if ("refused" in read) return refuse(read.refused);
      const { media, width, height, shrink } = read.ok;
      const [wide, high] = [Math.ceil(width / shrink), Math.ceil(height / shrink)];
      const takes = wide * high * 4;
      if (ledger.of(held) === 0 && !roomFor(held, takes)) {
        held.waits = takes;
        return refuse("this screen has no memory left for its picture.");
      }
      held.isDecoding = true;
      const sized: ImageBitmapOptions = shrink > 1 ? { resizeWidth: wide, resizeHeight: high, resizeQuality: "high" } : {};
      const bitmap = await (options.bitmap ?? createImageBitmap)(new Blob([bytes], { type: `image/${media}` }), sized);
      delete held.isDecoding;
      held.bitmap = bitmap;
      // Nobody looks at it any more: it goes as it comes.
      if (ended || ![...showing.values()].includes(of)) return dropPicture(of);
      ledger.settles(held, () => {
        bitmap.close();
        delete held.bitmap;
        held.waits = takes;
        held.why = "its picture was unloaded to make room for what you are looking at.";
      });
      repaint();
      world.changed();
    } catch (error) {
      if (signal.aborted) return;
      delete held.reading;
      delete held.isDecoding;
      if (ended) return dropPicture(of);
      if (assetInterrupted(error)) held.retry = true;
      refuse("its picture couldn’t be read.");
    }
  }

  /**
   * Puts a node at its rectangle. `seen` is what the boxes around it leave
   * to be seen, in its container's space: what the node says is cut to
   * that. Only that is ever cut: the strip beside a node has no part that
   * clips it, however deep the node lies.
   */
  function place(made: Mounted, rect: Placed | undefined, flowing: boolean, seen?: Placed): void {
    const { style } = made.element;
    made.element.classList.toggle("cv-flowing", flowing);
    [style.left, style.top, style.width, style.height] = flowing || !rect ? ["", "", "", ""] : [`${rect.x}px`, `${rect.y}px`, `${rect.w}px`, `${rect.h}px`];
    const within = (cut: number, most: number) => Math.min(most, Math.max(0, cut));
    const cut = !flowing && rect && seen ? [within(seen.y - rect.y, rect.h), within(rect.x + rect.w - seen.x - seen.w, rect.w), within(rect.y + rect.h - seen.y - seen.h, rect.h), within(seen.x - rect.x, rect.w)] : [];
    made.body.style.clipPath = cut.some((side) => side > 0) ? `inset(${cut.map((side) => `${side}px`).join(" ")})` : "";
    // Of a node that is cut away whole, nothing is said beside it either.
    made.element.classList.toggle("cv-cut", !!rect && cut.length > 0 && ((cut[0] as number) + (cut[2] as number) >= rect.h || (cut[1] as number) + (cut[3] as number) >= rect.w));
  }

  /** A mounting of a node is over, and all it holds is let go of: the place of its scene, the surface of its chart, and what its box hears of the home. */
  function unmount(node: NodeId): void {
    const held = mounted.get(node);
    mounted.delete(node);
    viewports.hide(node);
    held?.made.end?.();
  }

  /** One node as elements: made anew where its view is another, and left alone under an input method. */
  function shown(of: NodeView): Mounted {
    const why = refusal(of);
    const held = mounted.get(of.node);
    if (held && !old.has(of.node) && held.view.made === of.made && held.view.changed === of.changed && held.why === why) return held.made;
    // What is being composed is left under its caret, as long as it is this node's: another node of the name is drawn at once.
    if (held?.made.composing() && held.view.made === of.made) {
      waiting.add(of.node);
      return held.made;
    }
    old.delete(of.node);
    const made = mount(of, drawing, why);
    made.element.addEventListener("compositionend", () => waiting.delete(of.node) && sync());
    dress(of.node, made);
    if (held) {
      made.inside.append(...held.made.inside.children);
      held.made.element.replaceWith(made.element);
      unmount(of.node);
    }
    mounted.set(of.node, { view: of, why, made });
    return made;
  }

  /** Whether what the bar holds stands in more than one line. */
  const wraps = (): boolean => {
    const lines = new Set([...bar.children].map((part) => part.getBoundingClientRect()).filter(({ width }) => width > 0).map(({ top, height }) => Math.round(top + height / 2)));
    return lines.size > 1;
  };
  /**
   * Gives the bar one line where it can have it: what is used least goes
   * into a menu of its own, and comes back once the bar stands elsewhere and
   * has room for it. A menu that is open is left alone.
   */
  function fits(): void {
    const { left, width } = (bar.parentElement ?? bar).getBoundingClientRect();
    const stands = `${Math.round(left)} ${Math.round(width)} ${Math.round(bar.getBoundingClientRect().left)}`;
    if (more.open || (!more.hidden && stands === fullAt)) return;
    // What has the keyboard as its key is moved has it after: at that key in the bar, or at the menu that holds it now.
    const had = document.activeElement;
    const keeps = () => {
      if (had !== summary && !seldom.some((part) => part === had || part.contains(had))) return;
      focuses(more.hidden ? (had === summary ? seldom[0] : (had as HTMLElement)) : summary);
    };
    if (!more.hidden) {
      adding.before(...seldom);
      more.hidden = true;
    }
    if (!wraps() || seldom.every((part) => part.hidden)) return keeps();
    fullAt = stands;
    spare.append(...seldom);
    more.hidden = false;
    keeps();
  }

  /** Mounts what is near the view and lets go of what is not, each layer in its own way. */
  function sync(): void {
    const hand = options.posture() === "hand";
    const walks = lens() !== "studio";
    const column = hand && listed && !walks;
    flip.hidden = !hand || walks;
    flip.textContent = listed ? "Canvas" : "List";
    for (const one of looks) one.hidden = column || (walks && flat.includes(one)) || (one === looks[4] && !shared);
    for (const { id, press } of lenses) press.setAttribute("aria-pressed", String(id === lens()));
    if (inspected !== undefined && !store.view(inspected)) inspected = undefined;
    alone.hidden = inspected === undefined || walks;
    stage.hidden = column || walks || !alone.hidden;
    stack.hidden = !column || !alone.hidden;
    bare.hidden = walks || store.standing !== "live" || store.inside().length > 0;
    const some = store.standing === "live" ? store.inside().length > 0 : lying;
    if (some !== lying) options.holds?.((lying = some) as boolean);
    zoomed.textContent = `${Math.round(camera.zoom * 100)}%`;
    plane.style.transform = `translate(${size.width / 2 - camera.x * camera.zoom}px, ${size.height / 2 - camera.y * camera.zoom}px) scale(${camera.zoom})`;

    const wanted = new Set<NodeId>();
    const near = camera.seen(size, NEAR);
    viewports.postured();
    look(walks, column);
    /** What is shown one under another, at the size its words need. */
    const flows = column || walks;
    /** What is left to be seen inside a container, in its own space: a box shows no more than itself, and a group whatever the boxes around it do. */
    const inner = (box: boolean, rect: Placed, seen?: Placed): Placed | undefined => {
      const moved = seen && { x: seen.x - rect.x, y: seen.y - rect.y, w: seen.w, h: seen.h };
      if (!box) return moved;
      if (!moved) return { x: 0, y: 0, w: rect.w, h: rect.h };
      const [x, y] = [Math.max(0, moved.x), Math.max(0, moved.y)];
      return { x, y, w: Math.max(0, Math.min(rect.w, moved.x + moved.w) - x), h: Math.max(0, Math.min(rect.h, moved.y + moved.h) - y) };
    };
    /** Whether a node on the board is near the view, or of a group anything it holds, which may reach past it. */
    const isNear = (of: NodeView, rect: Placed): boolean => meets(rect, near) || (kindOf(of) === "group" && store.inside(of.node).some((one) => !one.hidden && one.rect && isNear(one, { ...one.rect, x: rect.x + one.rect.x, y: rect.y + one.rect.y })));
    const walk = (container: NodeId | undefined, into: HTMLElement, origin: Point, seen?: Placed, only?: NodeId) => {
      const row: HTMLElement[] = [];
      for (const of of only === undefined ? store.inside(container) : [store.view(only) as NodeView]) {
        if (of.hidden) continue;
        const kind = kindOf(of);
        const rect = of.rect && { x: origin.x + of.rect.x, y: origin.y + of.rect.y, w: of.rect.w, h: of.rect.h };
        // In the column every node has a line, and so has what a world's panel is open on. On the board only the kinds that are elements do, and a picture that is not drawn.
        if (!flows && !ELEMENTS.includes(kind) && refusal(of) === undefined) continue;
        // A scene that fills the stage is drawn wherever the board is looked at.
        const lone = of.node === inspected && !walks;
        if (!flows && !lone && (camera.zoom < LEGIBLE || !rect || (container === undefined && !isNear(of, rect)))) continue;
        const made = shown(of);
        wanted.add(of.node);
        if (lone) {
          viewports.show(of.node, made.body);
          continue;
        }
        place(made, of.rect, flows, seen);
        row.push(made.element);
        if (kind === "scene") !walks && viewports.show(of.node, made.body);
        else if (kind === "box" || kind === "group") walk(of.node, made.inside, rect ?? origin, of.rect && inner(kind === "box", of.rect, seen));
      }
      if (row.length !== into.children.length || row.some((one, nth) => into.children[nth] !== one)) into.replaceChildren(...row);
    };
    if (walks) {
      // Of a world, only the one node its panel is open on is shown as itself.
      if (world.node !== undefined && store.view(world.node)) walk(undefined, world.slot, { x: 0, y: 0 }, undefined, world.node);
      else world.slot.replaceChildren();
    } else walk(undefined, column ? stack : plane, { x: 0, y: 0 });
    const filling = walks || inspected === undefined || wanted.has(inspected) ? undefined : store.view(inspected);
    if (filling) {
      wanted.add(filling.node);
      viewports.show(filling.node, shown(filling).body);
    }
    for (const [node, { made }] of mounted) {
      if (wanted.has(node)) continue;
      unmount(node);
      made.element.remove();
      old.delete(node);
    }
    for (const node of [...lastActs.keys()]) if (!store.view(node)) lastActs.delete(node);
    plots = [...wanted].reverse().flatMap((node) => mounted.get(node)?.made.plot ?? []);
    // One scene alone fills the stage, in the same context.
    const lone = walks || inspected === undefined ? undefined : mounted.get(inspected)?.made;
    if (lone && lone.element.parentElement !== alone) alone.replaceChildren(button("Back to the canvas", () => drawing.inspect(inspected as NodeId), { class: "cv-back" }), lone.element);
    if (lone) place(lone, undefined, true);
    marks();
    redraw();
  }

  function told(change: Told): void {
    whole = undefined;
    if (change.all) for (const of of [...pictures.keys()]) dropPicture(of);
    for (const node of change.remade) statuses.delete(node);
    // What a hand holds of a node that is another by now, or gone, it holds no more.
    for (const held of [dragging, pressed?.from]) for (const [node, { made }] of held ?? []) if (change.all || store.view(node)?.made !== made) held?.delete(node);
    if (change.all) {
      statuses.clear();
      // Nothing of a reading that is over goes with anybody's words.
      if (selected.length > 0) options.pointed?.(undefined, "home");
      selected = [];
      picked = undefined;
      fitted = false;
    } else if (selected.some((node) => change.remade.has(node))) {
      // Nothing local carries over to another node of the same name.
      selected = selected.filter((node) => !change.remade.has(node));
      if (selected.length === 0 || change.remade.has(selected[0] as NodeId)) picked = undefined;
      options.pointed?.(view.pointing(), "home");
      world.pickedChanged(goes ? selected : []);
    }
    for (const node of change.nodes) old.add(node);
    // What shows another node's properties is drawn anew with it.
    for (const [node, { view: drawn }] of mounted) {
      const of = propsOf(drawn, "inspector")?.of ?? (propsOf(drawn, "slider") ?? propsOf(drawn, "toggle"))?.moves?.node;
      if (of !== undefined && change.nodes.has(of)) old.add(node);
    }
    const isReading = store.standing === "reading";
    status.textContent = store.away ? (isReading ? "Out of reach. This canvas loads once this CYFR is back." : "Out of reach. You see what was here last.") : isReading ? "Reading…" : "";
    trouble.textContent = store.trouble ?? "";
    undo.disabled = !store.undoes;
    // What is not followed, or is out of reach, is read and not written: it looks it, and says the way back.
    const ended = store.standing === "over" || store.standing === "fault";
    // Out of reach it cannot be read, and what went with its session is read again by itself.
    again.hidden = store.away || store.trouble === undefined;
    element.classList.toggle("cv-readonly", ended || store.away);
    if (store.standing === "live" && size.width > 0 && !world.isShown && (!fitted || isUnseen())) fit();
    stood = new Set(store.inside().map(({ node }) => node));
    viewports.changed(change);
    outline.draw();
    sync();
    world.changed();
  }

  /** Where everything stands that lies on the board itself. */
  const standing = (): Placed[] => store.inside().flatMap((of) => (of.rect && !of.hidden ? [of.rect] : []));
  /** All of the board, with the line above each node. */
  function everything(): Placed | undefined {
    const all = store.inside().flatMap((of) => {
      if (!of.rect || of.hidden) return [];
      const line = (ACTED as readonly string[]).includes(kindOf(of)) ? LINE_HIGH.told : LINE_HIGH.other;
      return [{ x: of.rect.x, y: of.rect.y - line, w: Math.max(of.rect.w, LINE_WIDE), h: of.rect.h + line }];
    });
    if (all.length === 0) return undefined;
    const [x, y] = [Math.min(...all.map((rect) => rect.x)), Math.min(...all.map((rect) => rect.y))];
    return { x, y, w: Math.max(...all.map((rect) => rect.x + rect.w)) - x, h: Math.max(...all.map((rect) => rect.y + rect.h)) - y };
  }

  /** How much of the stage something lies over: the bar floats over its head, and begins beside the messages where those lie over it too. */
  function covered(): { left: number; top: number } {
    const [on, over] = [onScreen(stage), onScreen(bar)];
    return { left: over.x - on.x, top: over.y + over.h - on.y };
  }

  /**
   * Whether something new was drawn that does not stand whole in sight, on a board that nobody moved yet and nobody is at:
   * whoever holds something of it, or writes in it, has it stay as it is. So does one that is too wide by now to be read whole.
   */
  function isUnseen(): boolean {
    if (isTheirs || stage.hidden || pressed || plane.contains(document.activeElement)) return false;
    const { left, top } = covered();
    const [all, whole] = [everything(), new Camera()];
    if (all) whole.fit(all, size, { left, top });
    if (whole.zoom < LEGIBLE) return false;
    const [from, to] = [camera.toBoard({ x: left, y: top }, size), camera.toBoard({ x: size.width, y: size.height }, size)];
    return store.inside().some(({ node, rect, hidden }) => rect && !hidden && !stood.has(node) && !(rect.x >= from.x && rect.y >= from.y && rect.x + rect.w <= to.x && rect.y + rect.h <= to.y));
  }

  function fit(): void {
    if (world.isShown) return world.fit();
    const all = everything();
    fitted = true;
    isTheirs = false;
    if (all) camera.fit(all, size, covered());
    sync();
    tell();
  }

  function zoom(factor: number, at: Point = { x: size.width / 2, y: size.height / 2 }): void {
    if (world.isShown) return world.zoom(factor);
    isTheirs = true;
    camera.zoomAt(factor, at, size);
    sync();
    tell();
  }

  /** The theme is another, or the device went from light to dark: what is painted is painted in its colours, and what shows one is drawn anew. */
  function recolour(): void {
    // Until it stands on the page the page's own colours are the ones it will have.
    if (!palette.read(element.isConnected ? element : document.documentElement)) return;
    for (const [node, { view: drawn }] of mounted) if (["note", "chart"].includes(kindOf(drawn))) old.add(node);
    if (viewports.loaded) viewports.changed({ nodes: new Set(), moved: new Set(), remade: new Set(), all: true });
    sync();
    world.changed();
  }

  /** The person walks the canvas another way. */
  function walked(): void {
    const now = lens();
    if (now === shownAs) return;
    shownAs = now;
    // Where a pointer was on the board is nowhere in a world.
    cursor = undefined;
    world.show(now === "studio" ? undefined : now);
    sync();
    // One of the two draws at a time, with one context.
    if (now !== "studio") viewports.rest();
    else view.resize();
    tell();
  }
  let shownAs = "studio";

  // ── a hand on the board ──────────────────────────────────────

  /** The node of the first layer under a point of the board: the one painted last, first. */
  function under(point: Point): NodeId | undefined {
    let found: NodeId | undefined;
    const walk = (container: NodeId | undefined) => {
      for (const of of store.inside(container)) {
        if (of.hidden) continue;
        const kind = kindOf(of);
        const rect = store.place(of.node);
        if (kind === "connector") {
          const path = connectorPath(store, propsOf(of, "connector") ?? {});
          if (path && nearPath(path, point) < 8 / camera.zoom) found = of.node;
        } else if (rect && holds(rect, point)) {
          found = of.node;
          if (kind === "box" || kind === "group") walk(of.node);
        }
      }
    };
    walk(undefined);
    return found;
  }

  const at = (event: { clientX: number; clientY: number }): Point => {
    const over = stage.getBoundingClientRect();
    return { x: event.clientX - over.x, y: event.clientY - over.y };
  };
  /** A pointer on a form, or on something to press or type into, picks nothing out: where a person types is told to nobody. */
  const quiet = (target: EventTarget | null): boolean => {
    for (let over = target as HTMLElement | null; over && over !== stage; over = over.parentElement) if (over.classList?.contains("cv-form") || ["button", "input", "label", "select", "textarea"].includes(over.tagName?.toLowerCase())) return true;
    return false;
  };
  /** Whether a pointer is on what a node itself says, or on a button. */
  const native = (target: EventTarget | null): boolean => {
    for (let over = target as HTMLElement | null; over && over !== stage; over = over.parentElement) {
      // A scene that has not the focus takes no gesture: what reaches the board from it is the board's, as on empty space.
      if (over.classList?.contains("cv-content")) return !over.parentElement?.classList?.contains("cv-scene");
      if (over.tagName?.toLowerCase() === "button") return true;
    }
    return false;
  };
  const nodeOf = (target: EventTarget | null): NodeId | undefined => {
    for (let over = target as HTMLElement | null; over && over !== stage; over = over.parentElement) if (over.getAttribute?.("data-node")) return over.getAttribute("data-node") as NodeId;
    return undefined;
  };
  /**
   * Whether a pointer that goes down there stays the node's own, so that
   * typing, pressing, scrolling and selecting work as anywhere: on a control
   * and on a scrollbar, under a finger, and on words that are selected or
   * cannot be moved. A mouse on any other words takes hold of their node.
   */
  const keeps = (event: MouseEvent, node: NodeId | undefined): boolean => {
    if (!native(event.target)) return false;
    const of = node === undefined ? undefined : store.view(node);
    if (!of || (event as PointerEvent).pointerType === "touch" || event.button !== 0 || of.locked || selects(of.node) || (ACTED as readonly string[]).includes(kindOf(of)) || quiet(event.target)) return true;
    // Whatever is in line with the words has no size of its own, and no scrollbar.
    const { clientWidth, clientHeight } = event.target as HTMLElement;
    return clientWidth > 0 && (event.offsetX > clientWidth || event.offsetY > clientHeight);
  };
  let pressed: { node: NodeId | undefined; add: boolean; from: Map<NodeId, { rect: Placed; made: number }> } | undefined;
  /**
   * What a hand lets go of lies over whatever on the board it was brought onto that is as large or larger, which would cover it.
   * What is smaller stays on it: it goes no higher than the first of that which lies on it, whatever larger thing it reaches into. Several keep the order they had.
   */
  function overThese(held: ReadonlyMap<NodeId, unknown>): Op[] {
    const board = store.inside();
    const ops: Op[] = [];
    let last: { node: NodeId; at: number } | undefined;
    for (const [nth, { node, rect }] of board.entries()) {
      if (!held.has(node) || !rect) continue;
      const isNear = ({ node: other, rect: its, hidden }: NodeView, at: number): boolean => at > nth && !held.has(other) && !hidden && its !== undefined && meets(its, rect);
      const isSmaller = ({ rect: its }: NodeView): boolean => its !== undefined && its.w * its.h < rect.w * rect.h;
      const on = board.findIndex((of, at) => isNear(of, at) && isSmaller(of));
      const at = Math.max(board.slice(0, on < 0 ? undefined : on).findLastIndex((of, at) => isNear(of, at) && !isSmaller(of)), last?.at ?? -1);
      if (at <= nth) continue;
      const after = last?.at === at ? last.node : (board[at] as NodeView).node;
      ops.push({ place: { node, at: { after } } });
      last = { node, at };
    }
    return ops;
  }
  /** Puts back what a hand held: nothing of it is written. */
  const dropped = () => {
    for (const node of dragging?.keys() ?? []) store.hold(node, undefined);
    [dragging, pressed] = [undefined, undefined];
  };

  /** Where a pointer went down last, and whether that was a finger. */
  let went = { at: { x: 0, y: 0 }, touch: false };
  stage.addEventListener("pointerdown", (event: PointerEvent) => {
    const [where, touch] = [at(event), event.pointerType === "touch"];
    went = { at: where, touch };
    // A second finger joins the first wherever it comes down, on a node's own words too.
    const on = nodeOf(event.target);
    if (!gestures.active && keeps(event, on)) {
      if (on === undefined || quiet(event.target)) return;
      // A finger on words never moves their node: from then on they are its own.
      if (touch) {
        read = on;
        const drawn = mounted.get(on);
        if (drawn) dress(on, drawn.made);
      }
      // What a mouse draws across selected words selects anew: of what is still selected it would take hold.
      else if (selects(on) && event.button === 0 && !event.shiftKey) getSelection()?.removeAllRanges();
      if (selected.includes(on)) return;
      return choose(on, undefined, undefined, event.shiftKey);
    }
    // A second finger ends what the first one held: the board is pinched, and nothing is moved.
    if (gestures.active) dropped();
    const node = on ?? under(camera.toBoard(where, size));
    const below: Under = node === undefined ? "empty" : selected.includes(node) ? "selected" : "node";
    // Until it moves, a mouse on words is theirs too: a row of a table that is pressed hears of it.
    if (touch || !native(event.target)) stage.setPointerCapture(event.pointerId);
    const first = !gestures.active;
    gestures.down(event.pointerId, where, touch, below, event.button === 1 || event.altKey);
    // A mouse moves the node it went down on: it is picked at once.
    if (node !== undefined && !touch && below === "node") choose(node, undefined, undefined, event.shiftKey);
    if (first) pressed = { node, add: event.shiftKey, from: new Map(selected.flatMap((one) => (store.view(one)?.rect && !store.view(one)?.locked ? [[one, { rect: store.view(one)?.rect as Placed, made: store.view(one)?.made as number }]] : []))) };
  });

  // A double click selects all that an item says. From then on its words are the mouse's, until one click on them selects nothing.
  stage.addEventListener("dblclick", (event: MouseEvent) => {
    const [on, to] = [nodeOf(event.target), at(event)];
    const isDrawn = Math.hypot(to.x - went.at.x, to.y - went.at.y) >= STILL;
    if (on === undefined || went.touch || isDrawn || !native(event.target) || keeps(event, on)) return;
    read = on;
    choose(on);
    const says = mounted.get(on)?.made.element.querySelector(".cv-content");
    if (says) getSelection()?.selectAllChildren(says);
  });
  stage.addEventListener("click", (event: MouseEvent) => {
    if (read === undefined || went.touch || event.detail !== 1 || nodeOf(event.target) !== read || getSelection()?.isCollapsed === false) return;
    read = undefined;
    chosen();
  });

  stage.addEventListener("pointermove", (event: PointerEvent) => {
    const where = at(event);
    // Where a person is in a form is told to nobody: a pointer over one is nowhere on the board.
    if (!gestures.active && quiet(event.target)) {
      if (cursor === undefined) return;
      cursor = undefined;
      return tell();
    }
    cursor = camera.toBoard(where, size);
    const motion = gestures.move(event.pointerId, where);
    if (!motion) return tell();
    stage.setPointerCapture(event.pointerId);
    if ("pan" in motion) isTheirs = true;
    if ("pan" in motion && !("pinch" in motion)) camera.pan(motion.pan.x, motion.pan.y);
    else if ("pinch" in motion) {
      camera.zoomAt(motion.pinch, motion.at, size);
      camera.pan(motion.pan.x, motion.pan.y);
    } else if ("marquee" in motion) {
      const [from, to] = [camera.toBoard({ x: motion.marquee.x, y: motion.marquee.y }, size), camera.toBoard({ x: motion.marquee.x + motion.marquee.w, y: motion.marquee.y + motion.marquee.h }, size)];
      marquee = { x: from.x, y: from.y, w: to.x - from.x, h: to.y - from.y };
    } else if (pressed) {
      if (read !== undefined) {
        read = undefined;
        for (const [node, { made }] of mounted) dress(node, made);
      }
      isTheirs = true;
      dragging = new Map();
      for (const [node, { rect, made }] of pressed.from) {
        const held = { ...rect, x: Math.round(rect.x + motion.drag.x / camera.zoom), y: Math.round(rect.y + motion.drag.y / camera.zoom) };
        dragging.set(node, { rect: held, made });
        store.hold(node, held);
      }
    }
    sync();
    tell();
  });

  const up = (event: PointerEvent, cancelled: boolean) => {
    const ended = gestures.up(event.pointerId);
    // A pointer let go of that the board never took is none of the board's.
    if (ended === "none" && !gestures.active) return;
    if (ended === "drag" && dragging) {
      const ops: Op[] = [...[...dragging].map(([node, { rect }]) => ({ set: { node, rect } })), ...overThese(dragging)];
      if (cancelled) for (const node of dragging.keys()) store.hold(node, undefined);
      // Each is written as the node it was when the hand took it.
      else if (ops.length > 0) void store.write(ops, new Map([...dragging].map(([node, { made }]) => [node, made])));
    } else if (ended === "marquee" && marquee) {
      const within = marquee;
      selected = store.inside().flatMap((of) => (of.rect && !of.hidden && meets(of.rect, within) ? [of.node] : [])).slice(0, POINTED);
      picked = selected.length > 0 ? { revision: store.revision } : undefined;
      chosen();
    } else if (ended === "press") {
      if (pressed?.node === undefined) clear();
      else choose(pressed.node, undefined, undefined, pressed.add);
    }
    if (ended !== "none") [dragging, marquee, pressed] = [undefined, undefined, undefined];
    sync();
    tell();
  };
  stage.addEventListener("pointerup", (event: PointerEvent) => up(event, false));
  stage.addEventListener("pointercancel", (event: PointerEvent) => up(event, true));
  stage.addEventListener("pointerleave", (event: PointerEvent) => {
    cursor = undefined;
    // One that left before it moved anything holds nothing any more: that it is let go is heard elsewhere.
    up(event, true);
    tell();
  });
  stage.addEventListener(
    "wheel",
    (event: WheelEvent) => {
      // A wheel that a scene with the focus turned to its own use moves nothing else.
      if (event.defaultPrevented || native(event.target)) return;
      event.preventDefault();
      isTheirs = true;
      if (event.ctrlKey || event.metaKey) camera.zoomAt(Math.exp(-event.deltaY * 0.01), at(event), size);
      else camera.pan(-event.deltaX, -event.deltaY);
      sync();
      tell();
    },
    { passive: false },
  );
  // What a wheel, a finger or a key scrolls within an item.
  stage.addEventListener("scroll", () => void (isTheirs = true), { capture: true, passive: true });
  stage.addEventListener("keydown", (event: KeyboardEvent) => {
    if (event.target !== stage) return;
    const pans: Record<string, [number, number]> = { ArrowLeft: [64, 0], ArrowRight: [-64, 0], ArrowUp: [0, 64], ArrowDown: [0, -64] };
    const by = pans[event.key];
    if (by) camera.pan(...by);
    else if (event.key === "+" || event.key === "=") camera.zoomAt(1.25, { x: size.width / 2, y: size.height / 2 }, size);
    else if (event.key === "-") camera.zoomAt(0.8, { x: size.width / 2, y: size.height / 2 }, size);
    else if (event.key === "0") return fit();
    else if (event.key === "Escape") return clear();
    else return;
    event.preventDefault();
    isTheirs = true;
    sync();
    tell();
  });
  // On the board or in the outline, and never where a person types or presses something. A Mac's own Delete is said to be Backspace.
  element.addEventListener("keydown", (event: KeyboardEvent) => {
    const on = event.target as HTMLElement;
    if (!["Delete", "Backspace"].includes(event.key) || selected.length === 0 || quiet(on) || !(stage.contains(on) || outline.element.contains(on))) return;
    event.preventDefault();
    store.remove(selected);
  });
  follow.addEventListener("change", () => {
    presence.followed = follow.checked;
    // Nobody shows where they look without seeing that they do, also while the key for it is in the menu.
    summary.toggleAttribute("data-followed", follow.checked);
    besides.of(summary, follow.checked && "Others follow where you look");
    tell();
  });

  const view: CanvasView = {
    element,
    store,
    presence,
    viewports,
    camera,
    pointing: () => (selected.length === 0 ? undefined : pointing(picked?.revision ?? store.revision, selected, { ...(picked?.pick ? { pick: picked.pick } : {}), ...(picked?.row === undefined ? {} : { row: picked.row }) })),
    reach(live, restarted = false) {
      if (!restarted && store.away === !live) return;
      for (const [of, held] of [...pictures]) {
        if ((live && held.retry) || (!live && held.reading)) dropPicture(of);
      }
      store.reach(live, restarted);
      viewports.reach(live);
      if (live) presence.open();
      else presence.lost();
      told({ nodes: new Set(), moved: new Set(), remade: new Set(), all: false });
    },
    spoke: () => world.changed(),
    named() {
      // A canvas nobody looks at draws nothing anew, and reads nothing for it.
      if (ended) return;
      for (const { made } of mounted.values()) made.attributed();
      openTile?.named();
      if (!acts.hidden && actsOf !== undefined) void showActs(actsOf);
      told({ nodes: new Set(), moved: new Set(), remade: new Set(), all: false });
      world.changed();
    },
    attached(now) {
      goes = now && selected.length > 0;
      world.pickedChanged(goes ? selected : []);
    },
    resize() {
      recolour();
      fits();
      if (!world.isShown) {
        const over = stage.getBoundingClientRect();
        size = { width: over.width, height: over.height };
        if (store.standing === "live" && !fitted && size.width > 0) return fit();
      }
      // The screen may be held another way by now, in a world too: what it holds is what that way holds.
      sync();
      world.resize();
    },
    end() {
      ended = true;
      observer?.disconnect();
      unwatch?.();
      scheme?.removeEventListener("change", recolour);
      world.end();
      document.removeEventListener?.("visibilitychange", seen);
      store.end();
      presence.end();
      viewports.end();
      for (const node of [...mounted.keys()]) unmount(node);
      closeTile();
      for (const of of [...pictures.keys()]) dropPicture(of);
    },
  };

  const seen = () => {
    if (document.visibilityState === "hidden") viewports.hidden();
    else {
      viewports.shownAgain();
      presence.shown();
    }
  };
  document.addEventListener?.("visibilitychange", seen);
  const observer = typeof ResizeObserver === "undefined" ? undefined : new ResizeObserver(() => view.resize());
  observer?.observe(body);
  // What scrolls in the list, or in a panel of a world, brings other scenes and charts onto the screen.
  body.addEventListener("scroll", redraw, { capture: true, passive: true });

  const unwatch = options.appearance?.subscribe(() => {
    recolour();
    walked();
  });
  const scheme = globalThis.matchMedia?.("(prefers-color-scheme: dark)");
  scheme?.addEventListener("change", recolour);
  palette.read(document.documentElement);
  walked();

  store.away = options.live === false;
  store.watch(told);
  store.open();
  if (!store.away) presence.open();
  return view;
}
