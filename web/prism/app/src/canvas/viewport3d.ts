// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The board's third layer: the scenes of a canvas, drawn by one WebGL2
// context through a region for each. Nothing of it is loaded until the first
// scene comes into view. A scene is held to this screen's budget from the
// document and its assets' facts before a byte is asked for, and each file
// from its own header before anything is made of it; what does not fit is a
// placeholder that says why. A lost context leaves each scene's last
// picture, and is made again from the document.

import { button, el } from "../dom.ts";
import { type Clock, CLOCK } from "./presence.ts";
import type { Palette } from "./colours.ts";
import { type Inspected, inspectGlb } from "./glb.ts";
import type { Decode, Model } from "./gltf3d.ts";
import type { BlockBytes } from "./ktx2.ts";
import { type Hit, pickOf } from "./pick.ts";
import { Ledger, budgetOf, pixelRatio, preflightAsset, preflightScene } from "./preflight.ts";
import type { SceneInput } from "./scene3d.ts";
import { surfacesOf } from "./sculta.ts";
import type { CanvasStore, Told } from "./store.ts";
import type { AssetId, Blob, CanvasPort, Material, NodeId, NodeView, Pick, Point, Rect, Surface } from "./types.ts";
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

/** What draws. It is loaded on first use. */
export interface Staging {
  resize(width: number, height: number, ratio: number): void;
  model(file: Inspected, decodes?: Decode): Promise<Model>;
  picture(bytes: Uint8Array<ArrayBuffer>, media: string, shrink: { width: number; height: number } | undefined): Promise<{ dispose(): void }>;
  set(scene: NodeId, input: SceneInput): Seen;
  drop(scene: NodeId): void;
  frame(shown: readonly Region[], seconds: number): Map<NodeId, (Point | undefined)[]>;
  cast(region: Region, at: Point, surfaces: (node: NodeId) => boolean): { node: NodeId; hit: Hit } | undefined;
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
  load?: (canvas: HTMLCanvasElement) => Promise<Staging>;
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
/** A frame longer than this, in a hand, is drawn with fewer pixels. */
const SLOW_MS = 24;

const loadStage = async (canvas: HTMLCanvasElement): Promise<Staging> => new (await import("./stage3d.ts")).Stage(canvas);

interface Shown {
  slot: HTMLElement;
  note: HTMLElement;
  views: HTMLElement;
  words: HTMLElement;
  poster: HTMLCanvasElement;
  look?: Look;
  seen?: Seen;
  /** Every node it held when it was last made. */
  members: Set<NodeId>;
  /** Each making has its own number: what an earlier one asked for is dropped. */
  making: number;
  models: Map<Blob, { model: Model; file: Inspected }>;
  textures: Map<AssetId, { dispose(): void }>;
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
    this.ledger = new Ledger(budgetOf(to.posture()).ledger_bytes);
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
    const shown: Shown = { slot, note: el("p", { class: "cv-scene-note", role: "status" }), views: el("div", { class: "cv-views" }), words: el("div", { class: "cv-words" }), poster: el("canvas", { class: "cv-poster", hidden: "" }), members: new Set(), making: 0, models: new Map(), textures: new Map() };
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
      if (!this.#to.store.view(scene)) continue;
      if (told.all || [...told.nodes].some((node) => shown.members.has(node) || this.#within(node, scene))) void this.#make(scene);
    }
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

  /** Lets go of everything on the graphics card. Each scene keeps its last picture. */
  #letGo(): void {
    for (const [scene, shown] of this.#shown) {
      shown.poster.hidden = false;
      this.#release(scene, shown);
    }
    this.#stage?.dispose();
    this.#stage = undefined;
    this.#loading = undefined;
  }

  #remake(): void {
    this.#letGo();
    this.#lost = false;
    this.#resume.hidden = true;
    for (const scene of this.#shown.keys()) void this.#make(scene);
  }

  #release(scene: NodeId, shown: Shown): void {
    shown.making++;
    this.#stage?.drop(scene);
    for (const { model } of shown.models.values()) model.dispose();
    for (const texture of shown.textures.values()) texture.dispose();
    shown.models.clear();
    shown.textures.clear();
    delete shown.seen;
    this.ledger.release(scene);
  }

  #within(node: NodeId, scene: NodeId): boolean {
    for (let above = this.#to.store.view(node)?.inside, depth = 0; above !== undefined && depth < 16; above = this.#to.store.view(above)?.inside, depth++) if (above === scene) return true;
    return false;
  }

  #whole(blob: Blob): boolean {
    const { store } = this.#to;
    for (const { view } of store.outline()) {
      const asset = store.asset(propsOf(view, "model")?.asset);
      if (asset?.blob === blob) return asset.model?.surfaces === true;
    }
    return false;
  }

  #load(): Promise<Staging | undefined> {
    this.#loading ??= (async () => {
      try {
        if (!this.#canvas.parentElement) this.#to.host.append(this.#canvas);
        return (this.#stage = await (this.#to.load ?? loadStage)(this.#canvas));
      } catch {
        return undefined;
      }
    })();
    return this.#loading;
  }

  /** Makes a scene from the document: checked against the budget first, then its files asked for and checked, then drawn. */
  async #make(scene: NodeId): Promise<void> {
    const shown = this.#shown.get(scene);
    const { store, port, palette } = this.#to;
    const view = store.view(scene);
    if (!shown || !view || this.#lost) return;
    const making = ++shown.making;
    const stale = () => this.#ended || shown.making !== making || this.#shown.get(scene) !== shown;
    const budget = budgetOf(this.#to.posture());
    const block = this.#to.block ?? 16;
    const nodes = [...store.outline(scene)].map((line) => line.view);
    shown.members = new Set(nodes.map(({ node }) => node));
    const assetOf = (of: NodeView) => store.asset(propsOf(of, "model")?.asset);
    const fit = preflightScene(nodes, assetOf, budget, block);
    const notes: string[] = [];
    if (fit.refused !== undefined) {
      this.#release(scene, shown);
      shown.making = making;
      shown.note.textContent = `This scene is not drawn: ${fit.refused}`;
      return;
    }
    const stage = await this.#load();
    if (stale()) return;
    if (!stage) return void (shown.note.textContent = "3D cannot be drawn on this screen.");
    const skipped = new Map(fit.placeholders);

    // What the last making held and this one does not is let go before anything new is taken.
    const wanted = new Set(nodes.filter((node) => !skipped.has(node.node)).flatMap((node) => assetOf(node)?.blob ?? []));
    for (const [blob, { model }] of shown.models) {
      if (wanted.has(blob)) continue;
      model.dispose();
      shown.models.delete(blob);
    }
    this.ledger.release(scene);
    const release = (other: NodeId) => {
      const lost = this.#shown.get(other);
      if (!lost) return;
      lost.poster.hidden = false;
      lost.note.textContent = "Not drawn just now, to make room. Look at it to draw it again.";
      this.#release(other, lost);
    };
    let taken = this.ledger.reserve(scene, fit.declared_bytes, release);
    if (!taken) return void (shown.note.textContent = "This scene is not drawn: there is no room left for it on this screen.");
    for (const { file } of shown.models.values()) taken = this.ledger.reserve(scene, file.geometry_bytes + file.texture_bytes, release) && taken;

    for (const node of nodes) {
      const asset = assetOf(node);
      if (kindOf(node) !== "model" || !asset || skipped.has(node.node) || shown.models.has(asset.blob)) continue;
      try {
        const { bytes } = await port.asset(store.thread, asset.blob);
        if (stale()) return;
        const file = inspectGlb(new Uint8Array(bytes), budget, block);
        if ("refused" in file) skipped.set(node.node, file.refused);
        else if (!this.ledger.reserve(scene, file.ok.geometry_bytes + file.ok.texture_bytes, release)) skipped.set(node.node, "There is no room left for it on this screen.");
        else {
          const model = await stage.model(file.ok);
          if (stale()) return model.dispose();
          shown.models.set(asset.blob, { model, file: file.ok });
          notes.push(...model.missing);
        }
      } catch {
        if (stale()) return;
        skipped.set(node.node, "Its file could not be read from your CYFR.");
      }
    }

    const pictured = (material: Material | undefined) => (material?.texture === undefined ? [] : [material.texture]);
    const pictures = new Set(nodes.flatMap((node) => [...pictured(propsOf(node, "solid")?.material), ...(propsOf(node, "voxels")?.blocks ?? []).flatMap((entry) => pictured(entry.material)), ...(propsOf(node, "model")?.parts ?? []).flatMap((part) => pictured(part.material))]));
    for (const [id, texture] of shown.textures) {
      if (pictures.has(id)) continue;
      texture.dispose();
      shown.textures.delete(id);
    }
    for (const id of pictures) {
      const asset = store.asset(id);
      if (shown.textures.has(id) || !asset || asset.model || asset.media === "ktx2") continue;
      const fitted = preflightAsset(asset, budget, block);
      if ("refused" in fitted || !this.ledger.reserve(scene, fitted.ok.texture_bytes, release)) continue;
      try {
        const { bytes } = await port.asset(store.thread, asset.blob);
        if (stale()) return;
        const { shrink } = fitted.ok;
        const made = await stage.picture(new Uint8Array(bytes), asset.media, shrink > 1 && asset.width && asset.height ? { width: Math.ceil(asset.width / shrink), height: Math.ceil(asset.height / shrink) } : undefined);
        if (stale()) return made.dispose();
        shown.textures.set(id, made);
      } catch {
        if (stale()) return;
      }
    }

    shown.seen = stage.set(scene, {
      scene: view,
      nodes,
      skipped: new Set(skipped.keys()),
      budget,
      colour: (colour, otherwise) => palette.of(colour, otherwise),
      model: (of) => {
        const blob = assetOf(of)?.blob;
        const ready = blob === undefined ? undefined : shown.models.get(blob);
        return ready && blob !== undefined ? { model: ready.model, blob, tags: this.#whole(blob) ? ready.file.tags : undefined } : undefined;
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
      // Its last picture, for when it cannot be drawn.
      if (!moves) {
        [shown.poster.width, shown.poster.height] = [Math.round(rect.w), Math.round(rect.h)];
        (shown.poster as Partial<HTMLCanvasElement>).getContext?.("2d")?.drawImage(this.#canvas, rect.x * ratio, rect.y * ratio, rect.w * ratio, rect.h * ratio, 0, 0, rect.w, rect.h);
      }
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
    const turn = (dx: number, dy: number) => {
      if (!shown.look) return;
      shown.look.azimuth -= dx * 0.008;
      shown.look.polar = Math.min(Math.PI - 0.05, Math.max(0.05, shown.look.polar - dy * 0.008));
      this.#ask();
    };
    const nearer = (factor: number) => {
      if (!shown.look) return;
      shown.look.distance = Math.min(1e5, Math.max(1e-3, shown.look.distance * factor));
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
      if (down.size === 1) turn(dx, dy);
      else {
        const other = [...down].find(([id]) => id !== event.pointerId)?.[1] as Point;
        nearer(Math.hypot(was.x - other.x, was.y - other.y) / (Math.hypot(now.x - other.x, now.y - other.y) || 1));
      }
      down.set(event.pointerId, now);
    });
    const up = (event: PointerEvent) => {
      if (!down.delete(event.pointerId) || down.size > 0 || moved >= 4) return;
      const within = region();
      const met = within && this.#stage?.cast(within, { x: event.clientX - within.rect.x, y: event.clientY - within.rect.y }, (node) => this.#whole(this.#to.store.asset(propsOf(this.#to.store.view(node) ?? ({ is: {} } as NodeView), "model")?.asset)?.blob ?? ""));
      if (met) this.#to.picked(scene, met.node, pickOf(met.hit));
    };
    slot.addEventListener("pointerup", up);
    slot.addEventListener("pointercancel", (event: PointerEvent) => void down.delete(event.pointerId));
    slot.addEventListener("wheel", (event: WheelEvent) => {
      if (document.activeElement !== slot) return;
      event.preventDefault();
      nearer(Math.exp(event.deltaY * 0.001));
    });
    slot.addEventListener("keydown", (event: KeyboardEvent) => {
      const turns: Record<string, [number, number]> = { ArrowLeft: [12, 0], ArrowRight: [-12, 0], ArrowUp: [0, 12], ArrowDown: [0, -12] };
      const by = turns[event.key];
      if (by) turn(...by);
      else if (event.key === "+" || event.key === "=") nearer(0.9);
      else if (event.key === "-") nearer(1.1);
      else if (event.key === "Escape") slot.blur();
      else return;
      event.preventDefault();
    });
  }
}
