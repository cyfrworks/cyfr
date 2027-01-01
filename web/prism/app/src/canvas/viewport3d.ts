// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The board's third layer: the scenes of a canvas, drawn by one WebGL2
// context through a region for each. Nothing of it is loaded until the first
// scene comes into view. A canvas and each scene are held to this screen's
// budget from the document and its assets' facts before a byte is asked for,
// and each file from its own header before anything is made of it; what
// does not fit is a placeholder that says why. One ledger counts what each
// scene has on the graphics card, by what was made for it, and its last
// picture. A lost context leaves each scene that picture, or words that say
// there is none, and is made again from the document.

import { button, el, focuses } from "../dom.ts";
import { common, leftOf, onScreen } from "./camera.ts";
import { type Clock, CLOCK } from "./presence.ts";
import { checked, plus, times } from "./checked.ts";
import type { Palette } from "./colours.ts";
import type { Extensions } from "./extensions.ts";
import { type Inspected, type Picture, inspectGlb, picture } from "./glb.ts";
import type { Model } from "./gltf3d.ts";
import type { BlockBytes } from "./ktx2.ts";
import type { Laid } from "./laid3d.ts";
import { type Hit, pickOf } from "./pick.ts";
import { Pace } from "./pace.ts";
import { assetInterrupted } from "./port.ts";
import { type CanvasFit, Ledger, budgetOf, drawLimit, preflightCanvas, preflightScene, surfaced, unsurfaced } from "./preflight.ts";
import type { SceneInput } from "./scene3d.ts";
import { surfacesOf } from "./sculta.ts";
import type { CanvasStore, Told } from "./store.ts";
import type { AssetId, Blob, CanvasPort, NodeId, Pick, Point, Placed, Surface } from "./types.ts";
import { kindOf, propsOf } from "./types.ts";
import { quoted } from "../../../shared/src/names.ts";

/** A node as it is said among other words: by the name somebody gave it, or as `otherwise` where it has none. */
const among = (name: string | undefined, otherwise: string): string => (name === undefined ? otherwise : quoted(name));

/** Where a scene is looked at from: an orbit about a point, in metres and radians, with the field in degrees. */
export interface Look {
  target: { x: number; y: number; z: number };
  distance: number;
  azimuth: number;
  polar: number;
  field: number;
}

/** One scene's part of the drawing surface, in its CSS pixels from the top left. */
export interface Region {
  scene: NodeId;
  rect: Placed;
  look: Look;
}

/** What is said beside a scene's drawing. */
export interface Seen {
  bookmarks: { node: NodeId; name: string; look: Look }[];
  /** A look that takes in all of it. */
  around: Look;
  /** Something in it plays: it is drawn again each frame. */
  moves: boolean;
  /** Measures and annotations: the words that stand in it. */
  labels: { node: NodeId; says: string }[];
  /** The nodes whose avatar something plays. */
  played: NodeId[];
}

/** What a press in a scene met. */
export type Met = { node: NodeId; hit: Hit } | undefined;

/** What came of a frame: where the words of each scene that was drawn stand, and the scene that could not be, where there is one. Those after it were not drawn. */
export interface Frame {
  placed: Map<NodeId, (Point | undefined)[]>;
  failed?: NodeId;
}

/** What draws. It is loaded on first use. */
export interface Staging {
  /** What this device's own texture format takes for a block. */
  readonly block: BlockBytes;
  /** The longest edge of a texture this device's graphics card takes. */
  readonly edge: number;
  resize(width: number, height: number, ratio: number): void;
  /** Makes a model file ready to draw, unless `signal` calls it off first. */
  model(file: Inspected, signal: AbortSignal): Promise<Model>;
  /** A picture asset for the materials of one scene. */
  picture(read: Picture, signal: AbortSignal): Promise<Laid>;
  /** Makes a scene anew. What drew it before is let go of first. */
  set(scene: NodeId, input: SceneInput): Seen;
  drop(scene: NodeId): void;
  /** Draws each scene in its region. Once one could not be drawn, it holds what cannot be let go of, and draws no more. */
  frame(shown: readonly Region[], seconds: number): Frame;
  cast(region: Region, at: Point, surfaces: (node: NodeId) => boolean): Met | Promise<Met>;
  dispose(): void;
  /** Gives its context up for good, once it is disposed of: its surface is drawn on by nothing any more. */
  release(): void;
}
/** Loads what draws, and gives it `canvas` to draw on. Where nobody wants it by the time it is loaded, no context is made and nothing comes of it. */
export type StageLoad = (canvas: HTMLCanvasElement, extensions: Extensions, isWanted: () => boolean) => Promise<Staging | undefined>;

export interface Viewing {
  store: CanvasStore;
  port: CanvasPort;
  /** What the drawing surface covers: every scene's place is somewhere over it. */
  host: HTMLElement;
  palette: Palette;
  posture(): "desk" | "hand";
  /** A press in a scene met something of `node`, at the revision that was on the screen when it was made. */
  picked(scene: NodeId, node: NodeId, pick: Pick, revision: number): void;
  /** Opens this home in its person's browser, where that is not where they are. */
  elsewhere?: (() => (() => void) | undefined) | undefined;
  clock?: Clock;
  /** What a host's build adds to what is drawn. */
  extensions?: Extensions;
  load?: StageLoad;
  /** Runs before the next repaint. */
  nextFrame?: (run: (ms: number) => void) => void;
}

/** A context lost this often within a minute is not made again by itself. */
export const LOSSES = 3;
export const LOSS_WINDOW_MS = 60_000;
/** How long a lost context is waited for. */
export const RESTORE_MS = 5000;
/** How long a hidden app in a hand keeps what is on its graphics card. */
export const HIDDEN_MS = 30_000;
/** How old the last picture of a scene that plays may be. */
export const POSTER_MS = 1000;
/** The longest side of a scene's last picture, in its own pixels. */
export const POSTER_EDGE = 2048;
/** How large a scene's last picture is of what it would be, the first of these there is room for. */
const POSTER_PARTS = [1, 1 / 2, 1 / 4, 1 / 8];

/** What is said of what is drawn too slowly, over its last picture: of this computer as it is, and nothing of what it has. */
export const TOO_SLOW = "This computer draws this too slowly, so you see a still picture.";

const loadStage: StageLoad = async (canvas, extensions, isWanted) => {
  const { Stage } = await import("./stage3d.ts");
  return isWanted() ? new Stage(canvas, extensions) : undefined;
};

/** A look turned about what it looks at, by a stretch of the screen. */
export const turned = (look: Look, dx: number, dy: number): Look => ({ ...look, azimuth: look.azimuth - dx * 0.008, polar: Math.min(Math.PI - 0.05, Math.max(0.05, look.polar - dy * 0.008)) });
/** A look moved nearer or further. */
export const dollied = (look: Look, factor: number): Look => ({ ...look, distance: Math.min(1e5, Math.max(1e-3, look.distance * factor)) });
/** A look moved across what it sees, so that what was under a finger stays under it: by a stretch of a screen `height` pixels high. */
export function panned(look: Look, dx: number, dy: number, height: number): Look {
  const [sinA, cosA, sinP, cosP] = [Math.sin(look.azimuth), Math.cos(look.azimuth), Math.sin(look.polar), Math.cos(look.polar)];
  const each = (2 * look.distance * Math.tan((look.field * Math.PI) / 360)) / Math.max(1, height);
  const [right, up] = [-dx * each, dy * each];
  return { ...look, target: { x: look.target.x + cosA * right - cosP * sinA * up, y: look.target.y + sinP * up, z: look.target.z - sinA * right - cosP * cosA * up } };
}

/** A part of a side, as a style says it. */
const share = (part: number): string => `${part * 100}%`;

interface Shown {
  slot: HTMLElement;
  note: HTMLElement;
  views: HTMLElement;
  words: HTMLElement;
  poster: HTMLCanvasElement;
  /** Why it is not drawn, where that is for something of its own. */
  why?: string;
  /** What is said of it as it is drawn. */
  notes: string;
  /** When its last picture was taken. */
  posterAt: number;
  /** The part of the scene its last picture is of, in parts of the scene's own sides, while it has one. */
  crop?: Placed;
  /** Some of its last picture is on the screen, as the scene stands there now. */
  isPictured: boolean;
  look?: Look;
  seen?: Seen;
  /** Every node it held when it was last made. */
  members: Set<NodeId>;
  /** Each making has its own number: what an earlier one asked for is dropped. */
  making: number;
  /** Calls off what the making there is has asked of the home. */
  calls: AbortController;
  /** The making that is reading an asset, and whether assets need reading on recovery. */
  reading?: AbortSignal;
  retry: boolean;
  models: Map<Blob, { model: Model; file: Inspected }>;
  /** Each picture of its materials, by its file, and what it takes each time it is on the graphics card. */
  textures: Map<Blob, { laid: Laid; charge: number }>;
  /** What it holds in the ledger, by what each charge is for. */
  charges: Map<string, number>;
  /** Charges taken for what is still being made, each with the making that took it: it alone gives it back, or the making after it does. */
  pending: Map<string, number>;
  /** What its drawing on the screen was made of: which making of it that was, the revision of the document, and which node of its name each one in it was. A making that is under way changes none of it until it is drawn. */
  drawn?: { making: number; revision: number; mades: Map<NodeId, number> };
  /** Pictures of materials that are not drawn, each by its file, and why: nothing where it could not be read. */
  refused: Map<Blob, string | undefined>;
  /** It was let go of to make room, and is drawn again when its person asks. */
  evicted: boolean;
  /** Something in it could not be drawn: it is not tried again as it is, whatever has the other scenes made anew for it. */
  failed: boolean;
}

export class Viewports {
  readonly ledger: Ledger;
  readonly #to: Viewing;
  readonly #clock: Clock;
  readonly #shown = new Map<NodeId, Shown>();
  /** How its person left each scene they moved in: at a look, or at the whole of it. Any other is looked at from where it opens, as it is by now. */
  readonly #left = new Map<NodeId, Look | "whole">();
  /** What is drawn on. Another takes its place once its context was given up. */
  #canvas = this.#surface();
  readonly #resume = button("Draw 3D again", () => this.#remake(), { class: "cv-resume", hidden: "" });
  #stage: Staging | undefined;
  #loading: Promise<Staging | undefined> | undefined;
  #posture: "desk" | "hand";
  #asked = false;
  /** Something is drawn anew by the next frame, which may be asked for to see how long the last one took, and for nothing else. */
  #wants = false;
  #last = 0;
  readonly #pace = new Pace();
  /** The scene a hand turned last. */
  #turning: NodeId | undefined;
  #sized = "";
  /** When the context was lost, each time. */
  #losses: number[] = [];
  #lost = false;
  #hidden = false;
  /** What calls off the wait for a lost context to come back. */
  #restoring: (() => void) | undefined;
  /** What calls off the wait after which a hidden app in a hand lets go of the graphics card. The two waits run side by side, and neither ends the other. */
  #releasing: (() => void) | undefined;
  #ended = false;
  /** Counts what ends everything that is being made: a lost context, a stage let go of, the end. */
  #life = 0;
  /** Which scenes and files the canvas holds past what one may, as last worked out. */
  #eligible = "";
  /** Counts presses in scenes: an answer to an earlier one is dropped. */
  #picking = 0;

  constructor(to: Viewing) {
    this.#to = to;
    this.#clock = to.clock ?? CLOCK;
    this.#posture = to.posture();
    this.ledger = new Ledger(budgetOf(this.#posture).ledger_bytes);
  }

  /** A drawing surface of its own. One whose context was given up says nothing more of any. */
  #surface(): HTMLCanvasElement {
    const canvas = el("canvas", { class: "cv-gl", "aria-hidden": "true" });
    canvas.addEventListener("webglcontextlost", (event) => {
      if (canvas !== this.#canvas) return;
      event.preventDefault();
      this.contextLost();
    });
    canvas.addEventListener("webglcontextrestored", () => canvas === this.#canvas && this.contextRestored());
    return canvas;
  }

  /** Nothing of the third layer is looked at for now, and something else draws: what draws it is let go of with its context, and made anew when a scene is next shown. */
  rest(): void {
    if (this.#ended || this.#shown.size > 0) return;
    this.#restoring?.();
    this.#restoring = undefined;
    this.#lost = false;
    this.#resume.hidden = true;
    this.#giveBack();
  }

  /** Whether anything of the third layer was loaded. */
  get loaded(): boolean {
    return this.#loading !== undefined;
  }

  /** A scene came into view, and is drawn where `slot` is. Until it is, its place says so. */
  show(scene: NodeId, slot: HTMLElement): void {
    if (this.#shown.get(scene)?.slot === slot) return;
    this.hide(scene);
    const shown: Shown = {
      slot,
      note: el("p", { class: "cv-scene-note", role: "status" }),
      views: el("div", { class: "cv-views" }),
      words: el("div", { class: "cv-words" }),
      poster: el("canvas", { class: "cv-poster", hidden: "" }),
      notes: "",
      posterAt: Number.NEGATIVE_INFINITY,
      isPictured: false,
      members: new Set(),
      making: 0,
      calls: new AbortController(),
      retry: false,
      models: new Map(),
      textures: new Map(),
      charges: new Map(),
      pending: new Map(),
      refused: new Map(),
      evicted: false,
      failed: false,
    };
    slot.setAttribute("tabindex", "0");
    slot.append(shown.poster, shown.words, shown.note, shown.views);
    this.#shown.set(scene, shown);
    this.#pace.anew();
    this.#stands(shown);
    this.#hands(scene, shown);
    void this.#make(scene);
  }

  /** A scene left the view: what it holds on the graphics card is let go. */
  hide(scene: NodeId): void {
    const shown = this.#shown.get(scene);
    if (!shown) return;
    this.#shown.delete(scene);
    this.#pace.anew();
    this.#release(scene, shown);
    unsurfaced(this.ledger, shown.poster);
    for (const part of [shown.poster, shown.words, shown.note, shown.views]) part.remove();
    // Where the last one was, nothing is drawn over it but the empty stage.
    if (this.#shown.size === 0) this.#ask();
  }

  /** Calls off reads when the home is lost and resumes interrupted scenes when it returns. */
  reach(live: boolean): void {
    for (const [scene, shown] of this.#shown) {
      if (live) {
        if (shown.retry && !shown.evicted) void this.#make(scene);
      } else if (shown.reading === shown.calls.signal) {
        shown.retry = true;
        shown.calls.abort();
      }
    }
  }

  /** The document changed: each scene that holds what changed is made anew. */
  changed(told: Told): void {
    // Which scenes and files a canvas has room for is a matter of all of them: where that changed, every scene is held to it anew.
    const fit = this.#canvasFit();
    const eligible = JSON.stringify([[...fit.scenes.keys()], [...fit.assets.keys()]]);
    const all = told.all || eligible !== this.#eligible;
    this.#eligible = eligible;
    // Another scene of the same name is nothing its person moved in.
    for (const node of told.remade) this.#left.delete(node);
    for (const [scene, shown] of this.#shown) {
      if (!this.#to.store.view(scene) || shown.evicted) continue;
      if (all || [...told.nodes].some((node) => shown.members.has(node) || this.#within(node, scene))) void this.#make(scene);
    }
  }

  /**
   * The screen is held another way: the ledger holds what that way holds.
   * What was made for the other way is let go of, with its charge, and every
   * scene is made anew at the size this way holds it. Its last picture stands
   * in until then.
   */
  postured(): void {
    const posture = this.#to.posture();
    if (posture === this.#posture) return;
    this.#posture = posture;
    for (const [scene, shown] of this.#shown) if (!shown.evicted) this.#rests(scene, shown);
    this.ledger.shrink(budgetOf(posture).ledger_bytes);
    for (const [scene, shown] of this.#shown) if (!shown.evicted) void this.#make(scene);
  }

  #canvasFit(): CanvasFit {
    const { store } = this.#to;
    return preflightCanvas(store.assets(), [...store.outline()].flatMap((line) => (kindOf(line.view) === "scene" ? [line.view.node] : [])), budgetOf(this.#to.posture()));
  }

  /** The tagged faces of a part of a model this screen has read, where the home and the file agree they are whole. */
  faces(blob: Blob, node_index: number): Surface[] {
    for (const { models } of this.#shown.values()) {
      const file = models.get(blob)?.file;
      const mesh = file?.json.nodes?.[node_index]?.mesh;
      if (file && mesh !== undefined && this.#whole(blob)) return surfacesOf(file.tags, mesh);
    }
    return [];
  }

  /** The scenes stand somewhere else on the screen: they are drawn there, and where they cannot be, what is seen of each last picture is worked out anew. */
  moved(): void {
    if (this.#shown.size > 0) this.#ask();
  }

  /** Its person looks at a scene from a place: a camera of the document, or the whole of it, which it then stays fitted to. */
  look(scene: NodeId, left: Look | "whole"): void {
    const shown = this.#shown.get(scene);
    if (!shown?.seen) return;
    this.#left.set(scene, left);
    this.#looks(scene, shown, shown.seen);
    this.#ask();
  }

  /** Has a scene be looked at from where its person left it, or else from where it opens: the camera it names, or the whole of it. */
  #looks(scene: NodeId, shown: Shown, { bookmarks, around }: Seen): void {
    const left = this.#left.get(scene);
    const opens = propsOf(this.#to.store.view(scene), "scene")?.opens_at;
    const look = left === "whole" ? around : (left ?? bookmarks.find(({ node }) => node === opens)?.look ?? around);
    shown.look = { ...look, target: { ...look.target } };
  }

  /** The app is hidden: nothing is drawn, and in a hand what is on the graphics card is let go after a while. */
  hidden(): void {
    this.#hidden = true;
    if (this.#to.posture() === "hand") {
      this.#releasing ??= this.#clock.after(HIDDEN_MS, () => {
        this.#releasing = undefined;
        this.#letGo();
      });
    }
  }

  shownAgain(): void {
    this.#hidden = false;
    this.#releasing?.();
    this.#releasing = undefined;
    if (!this.#stage && this.#shown.size > 0 && !this.#lost) this.#remake();
    else this.#ask();
  }

  /** The context was lost: each scene shows its last picture, and it is waited for. */
  contextLost(): void {
    const now = this.#clock.now();
    this.#losses = [...this.#losses.filter((at) => now - at < LOSS_WINDOW_MS), now];
    this.#lost = true;
    // Nothing that is still being made is drawn into a context that is gone: each scene keeps its last picture.
    this.#life++;
    for (const shown of this.#shown.values()) {
      shown.calls.abort();
      this.#stands(shown);
    }
    this.#restoring?.();
    if (this.#losses.length >= LOSSES) return this.#giveUp();
    this.#restoring = this.#clock.after(RESTORE_MS, () => this.#giveUp());
  }

  /** The context is back: what is on the graphics card is made again from the document, and its assets are asked for again. */
  contextRestored(): void {
    if (!this.#lost || !this.#resume.hidden) return;
    this.#restoring?.();
    this.#restoring = undefined;
    this.#remake();
  }

  /** Whether a control to draw again is shown, after losses this screen did not come back from. */
  get stopped(): boolean {
    return !this.#resume.hidden;
  }

  end(): void {
    this.#ended = true;
    this.#life++;
    this.#restoring?.();
    this.#releasing?.();
    for (const scene of [...this.#shown.keys()]) this.hide(scene);
    const stage = this.#stage;
    this.#stage = undefined;
    stage?.dispose();
    stage?.release();
    this.#canvas.remove();
    this.#resume.remove();
  }

  #giveUp(): void {
    this.#restoring = undefined;
    this.#resume.hidden = false;
    if (!this.#resume.parentElement) this.#to.host.append(this.#resume);
  }

  /** Lets go of everything on the graphics card, and of what drew it. Each scene keeps its last picture. */
  #letGo(): void {
    for (const [scene, shown] of this.#shown) this.#rests(scene, shown);
    this.#life++;
    this.#stage?.dispose();
    this.#stage = undefined;
    this.#loading = undefined;
    // What draws next has no size yet, whatever the last one had.
    this.#sized = "";
    this.#last = 0;
  }

  /** Lets go of everything on the graphics card, and of the context it was drawn with: what draws next has a surface of its own. */
  #giveBack(): void {
    const [stage, canvas] = [this.#stage, this.#canvas];
    this.#canvas = this.#surface();
    canvas.remove();
    this.#letGo();
    stage?.release();
  }

  #remake(): void {
    this.#letGo();
    this.#lost = false;
    this.#resume.hidden = true;
    for (const [scene, shown] of this.#shown) if (!shown.evicted) void this.#make(scene);
  }

  /** Lets go of everything a scene has on the graphics card and asked of the home: each thing by the one that made it. */
  #release(scene: NodeId, shown: Shown): void {
    shown.making++;
    shown.calls.abort();
    this.#stage?.drop(scene);
    for (const { model } of shown.models.values()) model.dispose();
    for (const { laid } of shown.textures.values()) laid.dispose();
    shown.models.clear();
    shown.textures.clear();
    shown.charges.clear();
    shown.pending.clear();
    shown.refused.clear();
    shown.retry = false;
    delete shown.reading;
    delete shown.seen;
    delete shown.drawn;
    this.ledger.release(scene);
  }

  /** A scene is let go of, and its last picture stands in its place. */
  #rests(scene: NodeId, shown: Shown): void {
    this.#release(scene, shown);
    this.#stands(shown);
  }

  /** A scene is not drawn at all: what it held is let go, and why is said in its place. */
  #refuse(scene: NodeId, shown: Shown, why: string): void {
    this.#release(scene, shown);
    shown.why = `This scene is not drawn: ${why}`;
    this.#unposter(shown);
  }

  /**
   * A scene could not be drawn: it is let go of, and says so in its place.
   * What drew it holds on to it all the same, and is given up with its
   * context. The other scenes are made anew for what draws next, and their
   * last pictures stand in until then.
   */
  #fails(scene: NodeId): void {
    const shown = this.#shown.get(scene) as Shown;
    // It is not tried again as it is. A making of it that is under way began from a later document, and begins again with the others.
    shown.failed = shown.making === shown.drawn?.making;
    this.#refuse(scene, shown, "something in it could not be drawn.");
    // There is nothing to look at from another place, and nothing for its words to stand by.
    shown.views.replaceChildren();
    shown.words.replaceChildren();
    this.#giveBack();
    for (const [other, { evicted, failed }] of this.#shown) if (!evicted && !failed) void this.#make(other);
  }

  /** A scene's last picture stands in its place. */
  #stands(shown: Shown): void {
    shown.poster.hidden = false;
    this.#says(shown);
  }

  /** Says beside a scene why it is not drawn, or what there is to say of it as it is. Where its last picture is to stand in its place and none of it is on the screen, that is said. */
  #says(shown: Shown): void {
    const isBlank = !shown.poster.hidden && !shown.isPictured;
    const says = shown.why ?? (isBlank ? "Not drawn just now, and there is no last picture to show." : shown.notes);
    // What is said already is not said again to whoever listens.
    if (shown.note.textContent !== says) shown.note.textContent = says;
  }

  /** A scene keeps no last picture. */
  #unposter(shown: Shown): void {
    unsurfaced(this.ledger, shown.poster);
    delete shown.crop;
    shown.isPictured = false;
    this.#says(shown);
  }

  /** A scene is let go of to make room for another. Its last picture stays, with a way to draw it again. */
  #evict(scene: NodeId): void {
    const shown = this.#shown.get(scene);
    if (!shown) return;
    shown.evicted = true;
    shown.why = "Not drawn just now, to make room for another scene.";
    this.#rests(scene, shown);
    shown.views.replaceChildren(button("Draw it again", () => this.#make(scene)));
  }

  /** Holds `bytes` in the ledger for one thing of a scene. What it already holds for that thing is kept, and only the difference is taken or given back. */
  #charge(scene: NodeId, shown: Shown, what: string, bytes: number): boolean {
    const held = shown.charges.get(what) ?? 0;
    if (bytes <= held) this.ledger.free(scene, held - bytes);
    else if (!this.ledger.reserve(scene, bytes - held, () => this.#evict(scene))) return false;
    shown.charges.set(what, bytes);
    return true;
  }

  #uncharge(scene: NodeId, shown: Shown, what: string): void {
    this.ledger.free(scene, shown.charges.get(what) ?? 0);
    shown.charges.delete(what);
  }

  /** A scene that moves is more than this computer draws: its last picture stands, with why, and what there is to do about it. */
  #tooSlow(scene: NodeId): void {
    const shown = this.#shown.get(scene) as Shown;
    shown.evicted = true;
    shown.why = TOO_SLOW;
    this.#rests(scene, shown);
    const browses = this.#to.elsewhere?.();
    shown.views.replaceChildren(
      button("Try again", () => {
        this.#pace.anew();
        void this.#make(scene);
      }),
      ...(browses ? [button("Open in your browser", browses)] : []),
    );
  }

  #within(node: NodeId, scene: NodeId): boolean {
    for (let above = this.#to.store.view(node)?.inside, depth = 0; above !== undefined && depth < 16; above = this.#to.store.view(above)?.inside, depth++) if (above === scene) return true;
    return false;
  }

  #whole(blob: Blob): boolean {
    return this.#to.store.assets().some((asset) => asset.blob === blob && asset.model?.surfaces === true);
  }

  #load(): Promise<Staging | undefined> {
    const life = this.#life;
    this.#loading ??= (async () => {
      try {
        const canvas = this.#canvas;
        if (!canvas.parentElement) this.#to.host.append(canvas);
        const stage = await (this.#to.load ?? loadStage)(canvas, this.#to.extensions ?? {}, () => this.#life === life);
        // One that comes for a time that is over draws nothing, and holds nothing. A surface that is drawn on again keeps its context.
        if (this.#life !== life) {
          stage?.dispose();
          if (this.#ended || canvas !== this.#canvas) stage?.release();
          return undefined;
        }
        return (this.#stage = stage);
      } catch {
        return undefined;
      }
    })();
    return this.#loading;
  }

  /**
   * Makes a scene from the document. The canvas and the scene are held to
   * the budget from their facts; then each file is asked for and held to its
   * own header; then the scene is held to its budget again, by what its
   * files really take; and only then is anything put on the graphics card.
   * What the last making made and this one still shows is kept, with its
   * charge. What this one does not show is charged until the last drawing,
   * which stands meanwhile, is let go of: where there is no room for both,
   * that is before the new one is made, and its last picture stands in.
   */
  async #make(scene: NodeId): Promise<void> {
    const shown = this.#shown.get(scene);
    const { store, port, palette } = this.#to;
    const view = store.view(scene);
    if (!shown || !view || this.#lost) return;
    shown.failed = false;
    if (store.away) {
      shown.retry = true;
      return;
    }
    shown.retry = false;
    const making = ++shown.making;
    const life = this.#life;
    shown.calls.abort();
    const calls = (shown.calls = new AbortController());
    shown.evicted = false;
    const stale = () => calls.signal.aborted || this.#ended || this.#life !== life || shown.making !== making || this.#shown.get(scene) !== shown;
    const readAsset = async (blob: Blob) => {
      shown.reading = calls.signal;
      try {
        return await port.asset(store.thread, blob, calls.signal);
      } finally {
        if (shown.reading === calls.signal) delete shown.reading;
      }
    };
    const budget = budgetOf(this.#to.posture());
    const extensions = this.#to.extensions ?? {};
    const nodes = [...store.outline(scene)].map((line) => line.view);
    shown.members = new Set(nodes.map(({ node }) => node));
    // What an earlier making took for something it had not finished is given back: it will make nothing of it.
    for (const what of [...shown.pending.keys()]) this.#uncharge(scene, shown, what);
    shown.pending.clear();
    const refuse = (why: string) => this.#refuse(scene, shown, why);

    const canvas = this.#canvasFit();
    const past = canvas.scenes.get(scene);
    if (past !== undefined) return refuse(past);
    const assetOf = (id: AssetId | undefined) => (id === undefined ? undefined : (canvas.assets.get(id) ?? store.asset(id)));
    // Until something draws, what a block takes here is what a home counts.
    const counted = this.#stage?.block ?? 16;
    let fit = preflightScene(nodes, assetOf, budget, counted);
    if (fit.refused !== undefined) return refuse(fit.refused);
    const stage = await this.#load();
    if (stale()) return;
    if (!stage) {
      shown.why = "3D cannot be drawn on this screen.";
      return this.#says(shown);
    }
    if (store.away) {
      shown.retry = true;
      return;
    }
    const { block, edge } = stage;
    if (block !== counted) {
      fit = preflightScene(nodes, assetOf, budget, block);
      if (fit.refused !== undefined) return refuse(fit.refused);
    }
    const skipped = new Map(fit.placeholders);
    const blobOf = (node: NodeId) => {
      const asset = assetOf(propsOf(store.view(node) ?? view, "model")?.asset);
      return typeof asset === "object" ? asset.blob : undefined;
    };
    const models = nodes.filter((node) => kindOf(node) === "model" && !skipped.has(node.node) && blobOf(node.node) !== undefined);

    const wanted = new Set(models.map((node) => blobOf(node.node) as Blob));
    /** Pictures there turned out to be no room for. */
    const full = new Set<Blob>();
    /** How many times the graphics card comes to hold a picture of the scene's materials. */
    const uploads = (blob: Blob) => (full.has(blob) ? 0 : (fit.textures.get(blob)?.ways.size ?? 0));
    const held = (what: string) => shown.charges.get(what) ?? 0;
    /** Whether the drawing there is has anything this one will not. */
    const leaves = () => held("declared") > fit.declared_bytes || [...shown.models.keys()].some((blob) => !wanted.has(blob)) || [...shown.textures].some(([blob, { charge }]) => held(`texture:${blob}`) > charge * uploads(blob));
    /** Lets go of all that this drawing does not have, with its charge. The one before it is gone by now. */
    const settles = () => {
      this.#charge(scene, shown, "declared", Math.min(held("declared"), fit.declared_bytes));
      for (const [blob, { model }] of shown.models) {
        if (wanted.has(blob)) continue;
        model.dispose();
        shown.models.delete(blob);
        this.#uncharge(scene, shown, `model:${blob}`);
      }
      for (const [blob, { laid, charge }] of shown.textures) {
        this.#charge(scene, shown, `texture:${blob}`, Math.min(held(`texture:${blob}`), charge * uploads(blob)));
        if (uploads(blob) > 0) continue;
        laid.dispose();
        shown.textures.delete(blob);
        this.#uncharge(scene, shown, `texture:${blob}`);
      }
    };
    /** Takes a charge beside what the last drawing has, or in its place where there is no room for both. */
    const takes = (what: string, bytes: number): boolean => {
      if (bytes <= held(what)) return true;
      if (this.ledger.total + bytes - held(what) > this.ledger.limit && leaves()) {
        this.#stands(shown);
        delete shown.seen;
        delete shown.drawn;
        stage.drop(scene);
        for (const { laid } of shown.textures.values()) laid.keep(new Set());
        settles();
      }
      return this.#charge(scene, shown, what, bytes);
    };
    for (const blob of [...shown.refused.keys()]) if (!fit.textures.has(blob)) shown.refused.delete(blob);

    // Each file that is new to the scene is asked for and held to its own first bytes. Nothing is made of any yet.
    const files = new Map<Blob, Inspected>();
    for (const node of models) {
      const blob = blobOf(node.node) as Blob;
      if (skipped.has(node.node) || shown.models.has(blob) || files.has(blob)) continue;
      try {
        const { bytes } = await readAsset(blob);
        if (stale()) return;
        const file = inspectGlb(new Uint8Array(bytes), budget, block, edge);
        if ("refused" in file) for (const other of models) blobOf(other.node) === blob && skipped.set(other.node, file.refused);
        else files.set(blob, file.ok);
      } catch (error) {
        if (stale()) return;
        if (assetInterrupted(error)) shown.retry = true;
        for (const other of models) blobOf(other.node) === blob && skipped.set(other.node, "Its file could not be read from your CYFR.");
      }
    }
    const pictures = new Map<Blob, Picture>();
    const interrupted = new Set<Blob>();
    for (const blob of fit.textures.keys()) {
      if (shown.textures.has(blob) || shown.refused.has(blob)) continue;
      try {
        const { bytes } = await readAsset(blob);
        if (stale()) return;
        // Its own first bytes say what it is and how large, whatever its facts said.
        const read = checked(() => picture(new Uint8Array(bytes), budget, block));
        if ("refused" in read) shown.refused.set(blob, read.refused);
        else pictures.set(blob, read.ok);
      } catch (error) {
        if (stale()) return;
        if (assetInterrupted(error)) {
          shown.retry = true;
          interrupted.add(blob);
        } else shown.refused.set(blob, undefined);
      }
    }

    // The scene's sum again, by what its files really take: of each picture at the size this screen holds it.
    const fileOf = (blob: Blob) => shown.models.get(blob)?.file ?? files.get(blob);
    const drawn = models.filter((node) => !skipped.has(node.node));
    const blobs = [...new Set(drawn.map((node) => blobOf(node.node) as Blob))];
    const used = blobs.flatMap((blob) => fileOf(blob) ?? []);
    const sum = checked(() => ({
      geometry: plus(fit.declared_bytes, ...used.map((file) => file.geometry_bytes)),
      texture: plus(...blobs.map((blob) => shown.models.get(blob)?.model.texture_bytes ?? files.get(blob)?.texture_bytes ?? 0), ...[...shown.textures, ...pictures].map(([blob, { charge }]) => times(charge, uploads(blob)))),
      // Every use of a file counts, and so does what the scene draws without one.
      drawn: plus(fit.drawn, ...drawn.map((node) => Math.max(0, (fileOf(blobOf(node.node) as Blob)?.drawn ?? 0) - (fit.blobs.get(blobOf(node.node) as Blob)?.drawn ?? 0)))),
    }));
    if ("refused" in sum) return refuse(sum.refused);
    if (sum.ok.drawn > budget.scene_drawn) return refuse(drawLimit(budget.scene_drawn, "scene"));
    if (sum.ok.geometry > budget.scene_geometry_bytes) return refuse("Its shapes take more memory than this screen gives one scene.");
    if (sum.ok.texture > budget.scene_texture_bytes) return refuse("Its pictures take more memory than this screen gives one scene.");

    // Now it is made. A charge is taken before each thing is, and given back where the thing is never finished.
    if (!takes("declared", fit.declared_bytes)) return refuse("there is no room left for it on this screen.");
    // A picture that is kept is held as often as the scene now has it: read blocky as well as smooth, or one of them no more.
    for (const [blob, { charge }] of shown.textures) {
      if (takes(`texture:${blob}`, charge * uploads(blob))) continue;
      full.add(blob);
      shown.refused.set(blob, "there is no room left for it on this screen.");
    }
    /** Takes a charge, makes the thing, and keeps the charge only if the thing was made for this making. */
    const made = async <Is extends { dispose(): void }>(what: string, bytes: number, makes: () => Promise<Is>, keep: (is: Is) => void): Promise<"kept" | "full" | "failed" | "stale"> => {
      if (!takes(what, bytes)) return "full";
      shown.pending.set(what, making);
      /** Gives the charge back, unless a later making has taken it for its own by now. */
      const back = () => {
        if (shown.pending.get(what) !== making) return;
        shown.pending.delete(what);
        this.#uncharge(scene, shown, what);
      };
      try {
        const is = await makes();
        if (stale()) {
          is.dispose();
          back();
          return "stale";
        }
        // It is taken into the scene in the same breath it is found to be this making's: nothing can end between the two.
        shown.pending.delete(what);
        keep(is);
        return "kept";
      } catch {
        back();
        return stale() ? "stale" : "failed";
      }
    };
    for (const [blob, file] of files) {
      const users = models.filter((node) => blobOf(node.node) === blob && !skipped.has(node.node));
      const came = await made(`model:${blob}`, file.upload_bytes + file.texture_bytes, () => stage.model(file, calls.signal), (model) => {
        shown.models.set(blob, { model, file });
        // What a picture that could not be read was charged is given back.
        this.#charge(scene, shown, `model:${blob}`, file.upload_bytes + model.texture_bytes);
      });
      // What was kept is the scene's, and whatever ended the making since has let go of it with the scene.
      if (came === "stale" || stale()) return;
      if (came !== "kept") for (const node of users) skipped.set(node.node, came === "full" ? "There is no room left for it on this screen." : "It could not be made ready to draw.");
    }
    for (const [blob, read] of pictures) {
      const came = await made(`texture:${blob}`, read.charge * uploads(blob), () => stage.picture(read, calls.signal), (laid) => void shown.textures.set(blob, { laid, charge: read.charge }));
      if (came === "stale" || stale()) return;
      if (came !== "kept") shown.refused.set(blob, came === "full" ? "there is no room left for it on this screen." : undefined);
    }

    try {
      shown.seen = stage.set(scene, {
        scene: view,
        nodes,
        skipped: new Set(skipped.keys()),
        budget,
        colour: (colour, otherwise) => palette.of(colour, otherwise),
        model: (of) => {
          const blob = blobOf(of.node);
          const ready = blob === undefined ? undefined : shown.models.get(blob);
          return ready && blob !== undefined ? { model: ready.model, file: ready.file, blob, tags: this.#whole(blob) ? ready.file.tags : undefined } : undefined;
        },
        pictures: new Map([...shown.textures].flatMap(([blob, { laid }]) => (uploads(blob) > 0 ? (fit.textures.get(blob)?.assets ?? []).map((asset) => [asset, laid] as const) : []))),
        ...(extensions.avatar ? { avatar: extensions.avatar } : {}),
      });
    } catch {
      // Whatever of it was made is let go of, and its place says so.
      return refuse("it could not be put together.");
    }
    settles();
    // What is on the screen now is this: the document at this revision, with these nodes in it.
    shown.drawn = { making, revision: store.revision, mades: new Map(nodes.map(({ node, made: at }) => [node, at])) };
    this.#looks(scene, shown, shown.seen);
    shown.poster.hidden = true;

    // What is said beside the scene is said of what it holds now, each time it is made: what it draws without stays said.
    const missing = [...fit.textures].filter(([blob]) => shown.refused.has(blob) || interrupted.has(blob));
    const notes = [...fit.notes, ...missing.flatMap(([blob, { assets }]) => assets.map((asset) => `A material's picture is not drawn: ${shown.refused.get(blob) ?? `${asset} could not be read.`}`))];
    for (const node of drawn) {
      const ready = shown.models.get(blobOf(node.node) as Blob);
      if (!ready || skipped.has(node.node)) continue;
      const called = among(node.name, "A model");
      notes.push(...ready.model.missing.map((why) => `${called}: ${why}`));
      // An avatar is drawn as its file stands where nothing plays it.
      if ((ready.file.json.extensionsUsed ?? []).some((name) => name === "VRM" || name.startsWith("VRMC_")) && !shown.seen.played.includes(node.node)) notes.push(`${called} is shown at rest: its expressions, gaze and springs are not drawn on this screen.`);
      if (node.stale) notes.push(`${called} is being made again. This is its last result.`);
    }
    delete shown.why;
    shown.notes = [...[...skipped].map(([node, why]) => `${among(store.view(node)?.name, node)} is not drawn: ${why}`), ...new Set(notes)].join(" ");
    this.#says(shown);
    shown.views.replaceChildren(...[{ name: "Everything", look: "whole" as const }, ...shown.seen.bookmarks].map(({ name, look }) => button(name, () => this.look(scene, look))));
    shown.words.replaceChildren(...shown.seen.labels.map(({ says }) => el("div", { class: "cv-word" }, says)));
    this.#ask();
  }

  /** Asks for one frame: a scene is drawn when something of it changed, moves, or is being turned. */
  #ask(): void {
    this.#wants = true;
    this.#next();
  }

  #next(): void {
    if (this.#asked || this.#ended) return;
    this.#asked = true;
    (this.#to.nextFrame ?? requestAnimationFrame)((ms) => {
      this.#asked = false;
      this.#draw(ms);
    });
  }

  /**
   * Tells the ledger which scenes and which last pictures are looked at, puts
   * what is said of each scene where the scene is seen, and answers where
   * those that are drawn stand over `over`, and what is seen of each. One that
   * the boxes around it cut away whole keeps no last picture.
   */
  #looked(over: Placed): (Region & { seen: Placed })[] {
    const regions: (Region & { seen: Placed })[] = [];
    const within = (of: Placed): Placed => ({ ...of, x: of.x - over.x, y: of.y - over.y });
    for (const [scene, shown] of this.#shown) {
      const [rect, left] = [onScreen(shown.slot), leftOf(shown.slot)];
      const seen = left && common(left, over);
      if (!left) this.#unposter(shown);
      const { crop } = shown;
      shown.isPictured = !!seen && !!crop && common(seen, { x: rect.x + crop.x * rect.w, y: rect.y + crop.y * rect.h, w: crop.w * rect.w, h: crop.h * rect.h }) !== undefined;
      this.ledger[seen ? "viewed" : "unseen"](scene);
      this.ledger[shown.isPictured ? "viewed" : "unseen"](shown.poster);
      this.#says(shown);
      if (!seen) continue;
      const inset = (part: number, whole: number) => `calc(${share(part / whole)} + 8px)`;
      Object.assign(shown.note.style, { left: inset(seen.x - rect.x, rect.w), right: inset(rect.x + rect.w - seen.x - seen.w, rect.w), bottom: inset(rect.y + rect.h - seen.y - seen.h, rect.h) });
      if (shown.seen && shown.look) regions.push({ scene, rect: within(rect), seen: within(seen), look: shown.look });
    }
    return regions;
  }

  #draw(ms: number): void {
    if (this.#ended) return;
    const isSlow = this.#pace.frame(ms);
    // Nothing is there to be drawn: a hand has just turned something, and may go on.
    if (!this.#wants) return this.#pace.isTurned(ms) ? this.#next() : this.#pace.pauses();
    this.#wants = false;
    const over = onScreen(this.#to.host);
    const regions = this.#looked(over);
    const stage = this.#stage;
    if (!stage || this.#lost || this.#hidden) return this.#pace.pauses();
    const elapsed = this.#last === 0 ? 0 : ms - this.#last;
    const { ratio } = this.#pace;
    const sized = `${over.w}x${over.h}@${ratio}`;
    if (sized !== this.#sized) stage.resize(over.w, over.h, ratio);
    this.#sized = sized;
    const moves = regions.some(({ scene }) => this.#shown.get(scene)?.seen?.moves);
    const { placed, failed } = stage.frame(regions, Math.min(elapsed, 100) / 1000);
    for (const { scene, rect, seen } of regions) {
      const shown = this.#shown.get(scene) as Shown;
      const words = placed.get(scene);
      // One that was not drawn keeps the last picture it had.
      if (!words) continue;
      words.forEach((at, nth) => {
        const word = shown.words.children[nth] as HTMLElement | undefined;
        if (!word) return;
        word.hidden = at === undefined;
        if (at) [word.style.left, word.style.top] = [`${at.x}px`, `${at.y}px`];
      });
      // Its last picture, for when it cannot be drawn: of a scene at rest whenever it is drawn, and of one that plays every so often, whatever the others do.
      if (shown.seen?.moves && ms - shown.posterAt < POSTER_MS) continue;
      shown.posterAt = ms;
      // Of what is seen of it, as it is drawn there and no larger than the longest side a poster has, or than there is room for, at its own place in the scene.
      const dense = Math.min(ratio, POSTER_EDGE / seen.w, POSTER_EDGE / seen.h);
      const sizes = POSTER_PARTS.map((part) => [Math.max(1, Math.round(seen.w * dense * part)), Math.max(1, Math.round(seen.h * dense * part))] as const);
      if (!sizes.some(([wide, high]) => surfaced(this.ledger, shown.poster, wide, high, () => this.#unposter(shown)))) {
        this.#unposter(shown);
        continue;
      }
      const crop = (shown.crop = { x: (seen.x - rect.x) / rect.w, y: (seen.y - rect.y) / rect.h, w: seen.w / rect.w, h: seen.h / rect.h });
      shown.isPictured = true;
      Object.assign(shown.poster.style, { left: share(crop.x), top: share(crop.y), width: share(crop.w), height: share(crop.h) });
      const ink = (shown.poster as Partial<HTMLCanvasElement>).getContext?.("2d");
      const { width, height } = shown.poster;
      ink?.clearRect(0, 0, width, height);
      ink?.drawImage(this.#canvas, seen.x * ratio, seen.y * ratio, seen.w * ratio, seen.h * ratio, 0, 0, width, height);
    }
    if (failed !== undefined) return this.#fails(failed);
    this.#last = moves ? ms : 0;
    const isTurned = this.#pace.isTurned(ms);
    if (isSlow) for (const { scene } of regions) if (this.#shown.get(scene)?.seen?.moves || (isTurned && scene === this.#turning)) this.#tooSlow(scene);
    if (moves) this.#ask();
    else if (isTurned) this.#next();
    // What is being made takes this computer's time as well, which says nothing of how quickly it draws.
    if (!(moves || isTurned) || [...this.#shown.values()].some(({ reading, pending }) => reading || pending.size > 0)) this.#pace.pauses();
  }

  /** A scene takes gestures once a tap has given it the focus: one pointer turns it, two move nearer and across, and a press that did not move picks. */
  #hands(scene: NodeId, shown: Shown): void {
    const { slot } = shown;
    const down = new Map<number, Point>();
    let moved = 0;
    const region = (): Region | undefined => {
      const at = slot.getBoundingClientRect();
      return shown.look ? { scene, rect: { x: at.x, y: at.y, w: at.width, h: at.height }, look: shown.look } : undefined;
    };
    const looks = (change: (look: Look) => Look) => {
      if (!shown.look) return;
      shown.look = change(shown.look);
      this.#left.set(scene, shown.look);
      this.#pace.turns();
      this.#turning = scene;
      this.#ask();
    };
    // A finger turns a scene only once a tap has given it the focus: until then it moves the board.
    slot.addEventListener("click", () => focuses(slot));
    slot.addEventListener("pointerdown", (event: PointerEvent) => {
      // A press on a button of its own is that button's, which gets no click where the scene takes hold of the pointer.
      if (shown.views.contains(event.target as Node)) return;
      if (event.pointerType === "touch" && document.activeElement !== slot) return;
      event.stopPropagation();
      focuses(slot);
      slot.setPointerCapture(event.pointerId);
      down.set(event.pointerId, { x: event.clientX, y: event.clientY });
      if (down.size === 1) moved = 0;
    });
    slot.addEventListener("pointermove", (event: PointerEvent) => {
      const was = down.get(event.pointerId);
      if (!was) return;
      const now = { x: event.clientX, y: event.clientY };
      const [dx, dy] = [now.x - was.x, now.y - was.y];
      moved += Math.abs(dx) + Math.abs(dy);
      if (down.size === 1) looks((look) => turned(look, dx, dy));
      else {
        // Two fingers: their spread moves nearer and further, and their middle moves across.
        const other = [...down].find(([id]) => id !== event.pointerId)?.[1] as Point;
        const high = slot.getBoundingClientRect().height;
        looks((look) => panned(dollied(look, Math.hypot(was.x - other.x, was.y - other.y) / (Math.hypot(now.x - other.x, now.y - other.y) || 1)), dx / 2, dy / 2, high));
      }
      down.set(event.pointerId, now);
    });
    const up = async (event: PointerEvent) => {
      if (!down.delete(event.pointerId) || down.size > 0 || moved >= 4) return;
      const within = region();
      const { store } = this.#to;
      // What the press was made on is what is drawn, which may be older than the document while the scene is being made anew.
      const [picking, drawn, reading] = [++this.#picking, shown.drawn, store.reading];
      if (!drawn) return;
      const met = within && (await this.#stage?.cast(within, { x: event.clientX - within.rect.x, y: event.clientY - within.rect.y }, (node) => this.#whole(store.asset(propsOf(store.view(node), "model")?.asset)?.blob ?? "")));
      // An answer that comes once the scene was made anew, the node is another, or a newer press was made, is of nothing on the screen.
      if (!met || this.#shown.get(scene) !== shown || picking !== this.#picking || shown.drawn !== drawn || store.reading !== reading) return;
      // It names the node that was drawn, at the revision it was drawn from: of a node that is another by now, it names nothing.
      if (store.view(met.node)?.made === undefined || store.view(met.node)?.made !== drawn.mades.get(met.node)) return;
      this.#to.picked(scene, met.node, pickOf(met.hit), drawn.revision);
    };
    slot.addEventListener("pointerup", (event: PointerEvent) => void up(event));
    slot.addEventListener("pointercancel", (event: PointerEvent) => void down.delete(event.pointerId));
    slot.addEventListener("wheel", (event: WheelEvent) => {
      if (document.activeElement !== slot) return;
      // It is this scene's: the board behind it does not move with it.
      event.preventDefault();
      event.stopPropagation();
      looks((look) => dollied(look, Math.exp(event.deltaY * 0.001)));
    });
    slot.addEventListener("keydown", (event: KeyboardEvent) => {
      const turns: Record<string, [number, number]> = { ArrowLeft: [12, 0], ArrowRight: [-12, 0], ArrowUp: [0, 12], ArrowDown: [0, -12] };
      const by = turns[event.key];
      if (by) looks((look) => turned(look, ...by));
      else if (event.key === "+" || event.key === "=") looks((look) => dollied(look, 0.9));
      else if (event.key === "-") looks((look) => dollied(look, 1.1));
      else if (event.key === "Escape") slot.blur();
      else return;
      event.preventDefault();
    });
  }
}
