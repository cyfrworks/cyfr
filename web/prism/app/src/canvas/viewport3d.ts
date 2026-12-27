// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The board's third layer: the scenes of a canvas, drawn by one WebGL2
// context through a region for each. Nothing of it is loaded until the first
// scene comes into view. A canvas and each scene are held to this screen's
// budget from the document and its assets' facts before a byte is asked for,
// and each file from its own header before anything is made of it; what
// does not fit is a placeholder that says why. One ledger counts what each
// scene has on the graphics card, by what was made for it. A lost context
// leaves each scene's last picture, and is made again from the document.

import { button, el } from "../dom.ts";
import { type Clock, CLOCK } from "./presence.ts";
import { checked } from "./checked.ts";
import type { Palette } from "./colours.ts";
import type { Extensions } from "./extensions.ts";
import { type Inspected, type Picture, inspectGlb, picture } from "./glb.ts";
import type { Model } from "./gltf3d.ts";
import type { BlockBytes } from "./ktx2.ts";
import { type Hit, pickOf } from "./pick.ts";
import { Ledger, budgetOf, pixelRatio, preflightCanvas, preflightScene } from "./preflight.ts";
import type { SceneInput } from "./scene3d.ts";
import { surfacesOf } from "./sculta.ts";
import type { CanvasStore, Told } from "./store.ts";
import type { AssetId, Blob, CanvasPort, NodeId, Pick, Point, Rect, Surface } from "./types.ts";
import { kindOf, propsOf } from "./types.ts";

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
  rect: Rect;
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
}

/** What a press in a scene met. */
export type Met = { node: NodeId; hit: Hit } | undefined;

/** What draws. It is loaded on first use. */
export interface Staging {
  resize(width: number, height: number, ratio: number): void;
  model(file: Inspected): Promise<Model>;
  /** A picture asset as a texture of a material. What it answers lets go of the texture and of what it was decoded to. */
  picture(read: Picture): Promise<{ dispose(): void }>;
  set(scene: NodeId, input: SceneInput): Seen;
  drop(scene: NodeId): void;
  frame(shown: readonly Region[], seconds: number): Map<NodeId, (Point | undefined)[]>;
  cast(region: Region, at: Point, surfaces: (node: NodeId) => boolean): Met | Promise<Met>;
  dispose(): void;
}

export interface Viewing {
  store: CanvasStore;
  port: CanvasPort;
  /** What the drawing surface covers: every scene's place is somewhere over it. */
  host: HTMLElement;
  palette: Palette;
  posture(): "desk" | "hand";
  /** A press in a scene met something of `node`. */
  picked(scene: NodeId, node: NodeId, pick: Pick): void;
  clock?: Clock;
  /** What this device's own texture format takes for a block. */
  block?: BlockBytes;
  /** What a host's build adds to what is drawn. */
  extensions?: Extensions;
  load?: (canvas: HTMLCanvasElement, extensions: Extensions) => Promise<Staging>;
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
/** A frame longer than this, in a hand, is drawn with fewer pixels. */
const SLOW_MS = 24;

const loadStage = async (canvas: HTMLCanvasElement, extensions: Extensions): Promise<Staging> => new (await import("./stage3d.ts")).Stage(canvas, extensions);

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

interface Shown {
  slot: HTMLElement;
  note: HTMLElement;
  views: HTMLElement;
  words: HTMLElement;
  poster: HTMLCanvasElement;
  /** When its last picture was taken. */
  posterAt: number;
  look?: Look;
  seen?: Seen;
  /** Every node it held when it was last made. */
  members: Set<NodeId>;
  /** Each making has its own number: what an earlier one asked for is dropped. */
  making: number;
  /** Calls off what the making there is has asked of the home. */
  calls: AbortController;
  models: Map<Blob, { model: Model; file: Inspected }>;
  textures: Map<AssetId, { dispose(): void }>;
  /** What it holds in the ledger, by what each charge is for. */
  charges: Map<string, number>;
  /** It was let go of to make room, and is drawn again when its person asks. */
  evicted: boolean;
}

export class Viewports {
  readonly ledger: Ledger;
  readonly #to: Viewing;
  readonly #clock: Clock;
  readonly #shown = new Map<NodeId, Shown>();
  readonly #canvas = el("canvas", { class: "cv-gl", "aria-hidden": "true" });
  readonly #resume = button("Draw 3D again", () => this.#remake(), { class: "cv-resume", hidden: "" });
  #stage: Staging | undefined;
  #loading: Promise<Staging | undefined> | undefined;
  #posture: "desk" | "hand";
  #asked = false;
  #last = 0;
  #slow = false;
  #sized = "";
  /** When the context was lost, each time. */
  #losses: number[] = [];
  #lost = false;
  #hidden = false;
  #waits: (() => void) | undefined;
  #ended = false;

  constructor(to: Viewing) {
    this.#to = to;
    this.#clock = to.clock ?? CLOCK;
    this.#posture = to.posture();
    this.ledger = new Ledger(budgetOf(this.#posture).ledger_bytes);
    this.#canvas.addEventListener("webglcontextlost", (event) => {
      event.preventDefault();
      this.contextLost();
    });
    this.#canvas.addEventListener("webglcontextrestored", () => this.contextRestored());
  }

  /** Whether anything of the third layer was loaded. */
  get loaded(): boolean {
    return this.#loading !== undefined;
  }

  /** A scene came into view, and is drawn where `slot` is. */
  show(scene: NodeId, slot: HTMLElement): void {
    if (this.#shown.get(scene)?.slot === slot) return;
    this.hide(scene);
    const shown: Shown = {
      slot,
      note: el("p", { class: "cv-scene-note", role: "status" }),
      views: el("div", { class: "cv-views" }),
      words: el("div", { class: "cv-words" }),
      poster: el("canvas", { class: "cv-poster", hidden: "" }),
      posterAt: Number.NEGATIVE_INFINITY,
      members: new Set(),
      making: 0,
      calls: new AbortController(),
      models: new Map(),
      textures: new Map(),
      charges: new Map(),
      evicted: false,
    };
    slot.setAttribute("tabindex", "0");
    slot.append(shown.poster, shown.words, shown.note, shown.views);
    this.#shown.set(scene, shown);
    this.#hands(scene, shown);
    void this.#make(scene);
  }

  /** A scene left the view: what it holds on the graphics card is let go. */
  hide(scene: NodeId): void {
    const shown = this.#shown.get(scene);
    if (!shown) return;
    this.#shown.delete(scene);
    this.#release(scene, shown);
    for (const part of [shown.poster, shown.words, shown.note, shown.views]) part.remove();
  }

  /** The document changed: each scene that holds what changed is made anew. */
  changed(told: Told): void {
    for (const [scene, shown] of this.#shown) {
      if (!this.#to.store.view(scene) || shown.evicted) continue;
      if (told.all || [...told.nodes].some((node) => shown.members.has(node) || this.#within(node, scene))) void this.#make(scene);
    }
  }

  /** The screen is held another way: the ledger holds what that way holds, and every scene is held to its budget anew. */
  postured(): void {
    const posture = this.#to.posture();
    if (posture === this.#posture) return;
    this.#posture = posture;
    this.ledger.shrink(budgetOf(posture).ledger_bytes, (scene) => this.#evict(scene));
    for (const [scene, shown] of this.#shown) if (!shown.evicted) void this.#make(scene);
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

  /** The scenes stand somewhere else on the screen: they are drawn there. */
  moved(): void {
    if (this.#stage && this.#shown.size > 0) this.#ask();
  }

  /** Looks at a scene from a place: a camera of the document, or the whole of it. */
  look(scene: NodeId, look: Look): void {
    const shown = this.#shown.get(scene);
    if (!shown) return;
    shown.look = { ...look, target: { ...look.target } };
    this.#ask();
  }

  /** The app is hidden: nothing is drawn, and in a hand what is on the graphics card is let go after a while. */
  hidden(): void {
    this.#hidden = true;
    if (this.#to.posture() === "hand") this.#waits = this.#clock.after(HIDDEN_MS, () => this.#letGo());
  }

  shownAgain(): void {
    this.#hidden = false;
    this.#waits?.();
    this.#waits = undefined;
    if (!this.#stage && this.#shown.size > 0 && !this.#lost) this.#remake();
    else this.#ask();
  }

  /** The context was lost: each scene shows its last picture, and it is waited for. */
  contextLost(): void {
    const now = this.#clock.now();
    this.#losses = [...this.#losses.filter((at) => now - at < LOSS_WINDOW_MS), now];
    this.#lost = true;
    for (const shown of this.#shown.values()) shown.poster.hidden = false;
    this.#waits?.();
    if (this.#losses.length >= LOSSES) return this.#giveUp();
    this.#waits = this.#clock.after(RESTORE_MS, () => this.#giveUp());
  }

  /** The context is back: what is on the graphics card is made again from the document, and its assets are asked for again. */
  contextRestored(): void {
    if (!this.#lost || !this.#resume.hidden) return;
    this.#waits?.();
    this.#waits = undefined;
    this.#remake();
  }

  /** Whether a control to draw again is shown, after losses this screen did not come back from. */
  get stopped(): boolean {
    return !this.#resume.hidden;
  }

  end(): void {
    this.#ended = true;
    this.#waits?.();
    for (const scene of [...this.#shown.keys()]) this.hide(scene);
    this.#stage?.dispose();
    this.#stage = undefined;
    this.#canvas.remove();
    this.#resume.remove();
  }

  #giveUp(): void {
    this.#waits = undefined;
    this.#resume.hidden = false;
    if (!this.#resume.parentElement) this.#to.host.append(this.#resume);
  }

  /** Lets go of everything on the graphics card, and of what drew it. Each scene keeps its last picture. */
  #letGo(): void {
    for (const [scene, shown] of this.#shown) {
      shown.poster.hidden = false;
      this.#release(scene, shown);
    }
    this.#stage?.dispose();
    this.#stage = undefined;
    this.#loading = undefined;
    // What draws next has no size yet, whatever the last one had.
    this.#sized = "";
    this.#last = 0;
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
    for (const texture of shown.textures.values()) texture.dispose();
    shown.models.clear();
    shown.textures.clear();
    shown.charges.clear();
    delete shown.seen;
    this.ledger.release(scene);
  }

  /** A scene is let go of to make room for another. Its last picture stays, with a way to draw it again. */
  #evict(scene: NodeId): void {
    const shown = this.#shown.get(scene);
    if (!shown) return;
    this.#release(scene, shown);
    shown.evicted = true;
    shown.poster.hidden = false;
    shown.note.textContent = "Not drawn just now, to make room for another scene.";
    shown.views.replaceChildren(button("Draw it again", () => this.#make(scene)));
  }

  /** Holds `bytes` in the ledger for one thing of a scene. What it already holds for that thing is kept, and only the difference is taken or given back. */
  #charge(scene: NodeId, shown: Shown, what: string, bytes: number): boolean {
    const held = shown.charges.get(what) ?? 0;
    if (bytes <= held) this.ledger.free(scene, held - bytes);
    else if (!this.ledger.reserve(scene, bytes - held, (other) => this.#evict(other))) return false;
    shown.charges.set(what, bytes);
    return true;
  }

  #uncharge(scene: NodeId, shown: Shown, what: string): void {
    this.ledger.free(scene, shown.charges.get(what) ?? 0);
    shown.charges.delete(what);
  }

  #within(node: NodeId, scene: NodeId): boolean {
    for (let above = this.#to.store.view(node)?.inside, depth = 0; above !== undefined && depth < 16; above = this.#to.store.view(above)?.inside, depth++) if (above === scene) return true;
    return false;
  }

  #whole(blob: Blob): boolean {
    return this.#to.store.assets().some((asset) => asset.blob === blob && asset.model?.surfaces === true);
  }

  #load(): Promise<Staging | undefined> {
    this.#loading ??= (async () => {
      try {
        if (!this.#canvas.parentElement) this.#to.host.append(this.#canvas);
        return (this.#stage = await (this.#to.load ?? loadStage)(this.#canvas, this.#to.extensions ?? {}));
      } catch {
        return undefined;
      }
    })();
    return this.#loading;
  }

  /**
   * Makes a scene from the document: the canvas and the scene held to the
   * budget first, then each file asked for and held to its own header, then
   * drawn. What the last making made and this one still shows is kept, with
   * its charge.
   */
  async #make(scene: NodeId): Promise<void> {
    const shown = this.#shown.get(scene);
    const { store, port, palette } = this.#to;
    const view = store.view(scene);
    if (!shown || !view || this.#lost) return;
    const making = ++shown.making;
    shown.calls.abort();
    const calls = (shown.calls = new AbortController());
    shown.evicted = false;
    const stale = () => this.#ended || shown.making !== making || this.#shown.get(scene) !== shown;
    const budget = budgetOf(this.#to.posture());
    const block = this.#to.block ?? 16;
    const extensions = this.#to.extensions ?? {};
    const nodes = [...store.outline(scene)].map((line) => line.view);
    shown.members = new Set(nodes.map(({ node }) => node));
    /** It is not drawn at all: what it held is let go, and why is said in its place. */
    const refuse = (why: string) => {
      this.#release(scene, shown);
      shown.making = making;
      shown.note.textContent = `This scene is not drawn: ${why}`;
    };

    const canvas = preflightCanvas(store.assets(), [...store.outline()].flatMap((line) => (kindOf(line.view) === "scene" ? [line.view.node] : [])), budget);
    const past = canvas.scenes.get(scene);
    if (past !== undefined) return refuse(past);
    const assetOf = (id: AssetId | undefined) => (id === undefined ? undefined : (canvas.assets.get(id) ?? store.asset(id)));
    const fit = preflightScene(nodes, assetOf, budget, block);
    if (fit.refused !== undefined) return refuse(fit.refused);
    const stage = await this.#load();
    if (stale()) return;
    if (!stage) return void (shown.note.textContent = "3D cannot be drawn on this screen.");
    const skipped = new Map(fit.placeholders);
    const notes = [...fit.notes];
    const blobOf = (node: NodeId) => {
      const asset = assetOf(propsOf(store.view(node) ?? view, "model")?.asset);
      return typeof asset === "object" ? asset.blob : undefined;
    };

    // What the last making held and this one does not is let go, with its charge, before anything new is taken.
    const wanted = new Set(nodes.flatMap((node) => (skipped.has(node.node) ? [] : (blobOf(node.node) ?? []))));
    for (const [blob, { model }] of shown.models) {
      if (wanted.has(blob)) continue;
      model.dispose();
      shown.models.delete(blob);
      this.#uncharge(scene, shown, `model:${blob}`);
    }
    for (const [id, texture] of shown.textures) {
      if (fit.textures.has(id)) continue;
      texture.dispose();
      shown.textures.delete(id);
      this.#uncharge(scene, shown, `texture:${id}`);
    }
    if (!this.#charge(scene, shown, "declared", fit.declared_bytes)) return refuse("there is no room left for it on this screen.");

    for (const node of nodes) {
      const blob = blobOf(node.node);
      if (kindOf(node) !== "model" || blob === undefined || skipped.has(node.node) || shown.models.has(blob)) continue;
      const what = `model:${blob}`;
      try {
        const { bytes } = await port.asset(store.thread, blob, calls.signal);
        if (stale()) return;
        const file = inspectGlb(new Uint8Array(bytes), budget, block);
        if ("refused" in file) skipped.set(node.node, file.refused);
        else if (!this.#charge(scene, shown, what, file.ok.geometry_bytes + file.ok.texture_bytes)) skipped.set(node.node, "There is no room left for it on this screen.");
        else {
          const model = await stage.model(file.ok);
          if (stale()) return model.dispose();
          shown.models.set(blob, { model, file: file.ok });
          notes.push(...model.missing);
          // An avatar is drawn as its file stands where nothing is given to play it.
          if (!extensions.avatar && (file.ok.json.extensionsUsed ?? []).some((name) => name === "VRM" || name.startsWith("VRMC_"))) notes.push(`${node.name ?? "An avatar"} stands at rest: its faces, its gaze and its springs are not drawn on this screen.`);
        }
      } catch {
        if (stale()) return;
        // What was taken for something that was never made is given back.
        this.#uncharge(scene, shown, what);
        skipped.set(node.node, "Its file could not be read from your CYFR.");
      }
    }

    for (const id of fit.textures.keys()) {
      const asset = store.asset(id);
      if (shown.textures.has(id) || !asset) continue;
      const what = `texture:${id}`;
      if (asset.media === "ktx2" && !extensions.transcode) {
        notes.push(`A material's picture is not drawn: ${id} is a compressed texture, which this screen cannot draw.`);
        continue;
      }
      try {
        const { bytes } = await port.asset(store.thread, asset.blob, calls.signal);
        if (stale()) return;
        // Its own first bytes say what it is and how large, whatever its facts said.
        const read = checked(() => picture(new Uint8Array(bytes), budget, block));
        if ("refused" in read) notes.push(`A material's picture is not drawn: ${read.refused}`);
        else if (!this.#charge(scene, shown, what, read.ok.charge)) notes.push("A material's picture is not drawn: there is no room left for it on this screen.");
        else {
          const made = await stage.picture(read.ok);
          if (stale()) return made.dispose();
          shown.textures.set(id, made);
        }
      } catch {
        if (stale()) return;
        this.#uncharge(scene, shown, what);
        notes.push(`A material's picture is not drawn: ${id} could not be read.`);
      }
    }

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
      texture: (asset) => shown.textures.get(asset) as never,
    });
    const opens = propsOf(view, "scene")?.opens_at;
    shown.look ??= { ...(shown.seen.bookmarks.find(({ node }) => node === opens)?.look ?? shown.seen.around) };
    shown.poster.hidden = true;
    for (const node of nodes) if (node.stale && !skipped.has(node.node)) notes.push(`${node.name ?? "A model"} is being made anew. This is its last result.`);
    shown.note.textContent = [...[...skipped].map(([node, why]) => `${store.view(node)?.name ?? node} is not drawn: ${why}`), ...new Set(notes)].join(" ");
    shown.views.replaceChildren(...[{ name: "Everything", look: shown.seen.around }, ...shown.seen.bookmarks].map(({ name, look }) => button(name, () => this.look(scene, look))));
    shown.words.replaceChildren(...shown.seen.labels.map(({ says }) => el("span", { class: "cv-word" }, says)));
    this.#ask();
  }

  /** Asks for one frame: a scene is drawn when something of it changed, moves, or is being turned. */
  #ask(): void {
    if (this.#asked || this.#ended) return;
    this.#asked = true;
    (this.#to.nextFrame ?? requestAnimationFrame)((ms) => {
      this.#asked = false;
      this.#draw(ms);
    });
  }

  #draw(ms: number): void {
    const stage = this.#stage;
    if (!stage || this.#lost || this.#hidden || this.#ended) return;
    const { host } = this.#to;
    const over = host.getBoundingClientRect();
    const elapsed = this.#last === 0 ? 0 : ms - this.#last;
    const hand = this.#to.posture() === "hand";
    if (hand && elapsed > 0) this.#slow = elapsed > SLOW_MS;
    const ratio = pixelRatio(globalThis.devicePixelRatio ?? 1) * (hand && this.#slow ? 0.75 : 1);
    const sized = `${over.width}x${over.height}@${ratio}`;
    if (sized !== this.#sized) stage.resize(over.width, over.height, ratio);
    this.#sized = sized;
    const regions: Region[] = [];
    let moves = false;
    for (const [scene, shown] of this.#shown) {
      if (!shown.seen || !shown.look) continue;
      const at = shown.slot.getBoundingClientRect();
      const rect = { x: at.x - over.x, y: at.y - over.y, w: at.width, h: at.height };
      if (rect.x + rect.w <= 0 || rect.y + rect.h <= 0 || rect.x >= over.width || rect.y >= over.height) continue;
      regions.push({ scene, rect, look: shown.look });
      this.ledger.viewed(scene);
      moves ||= shown.seen.moves;
    }
    const placed = stage.frame(regions, Math.min(elapsed, 100) / 1000);
    for (const { scene, rect } of regions) {
      const shown = this.#shown.get(scene) as Shown;
      (placed.get(scene) ?? []).forEach((at, nth) => {
        const word = shown.words.children[nth] as HTMLElement | undefined;
        if (!word) return;
        word.hidden = at === undefined;
        if (at) [word.style.left, word.style.top] = [`${at.x}px`, `${at.y}px`];
      });
      // Its last picture, for when it cannot be drawn: of a scene at rest whenever it is drawn, and of one that plays every so often, whatever the others do.
      if (shown.seen?.moves && ms - shown.posterAt < POSTER_MS) continue;
      shown.posterAt = ms;
      [shown.poster.width, shown.poster.height] = [Math.round(rect.w), Math.round(rect.h)];
      (shown.poster as Partial<HTMLCanvasElement>).getContext?.("2d")?.drawImage(this.#canvas, rect.x * ratio, rect.y * ratio, rect.w * ratio, rect.h * ratio, 0, 0, rect.w, rect.h);
    }
    this.#last = moves ? ms : 0;
    if (moves) this.#ask();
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
      this.#ask();
    };
    // A finger turns a scene only once a tap has given it the focus: until then it moves the board.
    slot.addEventListener("click", () => slot.focus());
    slot.addEventListener("pointerdown", (event: PointerEvent) => {
      if (event.pointerType === "touch" && document.activeElement !== slot) return;
      event.stopPropagation();
      slot.focus();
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
      const met = within && (await this.#stage?.cast(within, { x: event.clientX - within.rect.x, y: event.clientY - within.rect.y }, (node) => this.#whole(store.asset(propsOf(store.view(node) ?? ({ is: {} } as never), "model")?.asset)?.blob ?? "")));
      if (met && this.#shown.get(scene) === shown) this.#to.picked(scene, met.node, pickOf(met.hit));
    };
    slot.addEventListener("pointerup", (event: PointerEvent) => void up(event));
    slot.addEventListener("pointercancel", (event: PointerEvent) => void down.delete(event.pointerId));
    slot.addEventListener("wheel", (event: WheelEvent) => {
      if (document.activeElement !== slot) return;
      event.preventDefault();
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
