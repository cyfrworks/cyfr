// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What this screen draws within. The home has passed every asset and batch
// against its own bounds; the same are checked here, from the document and
// an asset's facts, before a byte of it is asked for. What fails is drawn as
// a placeholder that says why. One ledger counts what is held decoded and
// drawn, across every scene, picture and surface of a canvas.

import { type Checked, checked, plus, times, unfit } from "./checked.ts";
import { type BlockBytes, blockFrom, blocksOf, ktx2Bytes } from "./ktx2.ts";
import type { Asset, AssetId, Blob, Kinds, Material, NodeId, NodeView, PreflightBudget } from "./types.ts";
import { kindOf, propsOf } from "./types.ts";

const MiB = 1024 * 1024;
/** The longest edge of a picture a home takes. */
export const EDGE = 4096;

/** A desk draws whatever a home accepts. */
export const DESK: PreflightBudget = {
  posture: "desk",
  asset_bytes: 20_000_000,
  assets: 64,
  assets_bytes: 200_000_000,
  asset_drawn: 1_000_000,
  scene_drawn: 3_000_000,
  asset_vertices: 1_000_000,
  gltf_nodes: 4096,
  morph_targets: 128,
  movements: 64,
  joints: 256,
  scenes: 8,
  scene_nodes: 1000,
  scene_lights: 8,
  again_copies: 10_000,
  scene_copies: 50_000,
  voxel_fills: 300,
  voxel_edge: 256,
  voxel_blocks: 262_144,
  texture_edge: EDGE,
  asset_texture_bytes: 192 * MiB,
  scene_texture_bytes: 256 * MiB,
  asset_geometry_bytes: 96 * MiB,
  scene_geometry_bytes: 256 * MiB,
  ledger_bytes: 512 * MiB,
};

/** A hand decides from an asset's facts before it asks for a byte. */
export const HAND: PreflightBudget = {
  ...DESK,
  posture: "hand",
  asset_drawn: 400_000,
  scene_drawn: 800_000,
  asset_vertices: 400_000,
  movements: 32,
  joints: 128,
  again_copies: 2000,
  scene_copies: 10_000,
  voxel_blocks: 65_536,
  texture_edge: 2048,
  asset_texture_bytes: 64 * MiB,
  scene_texture_bytes: 96 * MiB,
  asset_geometry_bytes: 32 * MiB,
  scene_geometry_bytes: 96 * MiB,
  ledger_bytes: 192 * MiB,
};

export const budgetOf = (posture: "desk" | "hand"): PreflightBudget => (posture === "hand" ? HAND : DESK);

/** The device pixel ratio that is drawn at. */
export const pixelRatio = (dpr: number): number => Math.min(dpr, 2);

const many = (count: number) => count.toLocaleString("en");

/** The screen's limit for one kind of geometry or for a mix. */
export function drawLimit(limit: number, scope: "model" | "scene", kind?: "triangles" | "points" | "line indices"): string {
  const triangles = many(Math.floor(limit / 2));
  if (kind) return `This screen draws at most ${kind === "triangles" ? triangles : many(limit)} ${kind} per ${scope}.`;
  return `This screen draws at most ${triangles} triangles or ${many(limit)} points or line indices per ${scope}. Triangles count twice toward the combined limit.`;
}

/** What an asset's facts say of it on this screen. */
export interface Fitted {
  /** A power of two this screen divides its longest pictures' edges by as it decodes. */
  shrink: number;
  /** The least its pictures take on this screen's graphics card. */
  texture_bytes: number;
  geometry_bytes: number;
  drawn: number;
}

/**
 * The least an asset's pictures can take here, from what its home counts of
 * them: nothing that would fit is refused for it, and its file says the rest.
 */
function leastOf(asset: Asset, shrink: number, block: BlockBytes): number {
  const counted = plus(asset.texture_bytes);
  if (asset.media === "ktx2") {
    // The home counts 16 bytes for each block of every level. Its size and that say which levels it has, and so what is drawn of them.
    const [width, height] = [asset.width ?? 0, asset.height ?? 0];
    const level = Math.log2(shrink);
    return ktx2Bytes({ width, height, blocks: blocksOf(width, height, counted / 16) }, blockFrom({ width, height }, level, block), level);
  }
  if (!asset.model) return Math.ceil(counted / (shrink * shrink));
  // What is inside a model is not known before its file is. The least is that all of it is compressed and holds no level past the one that is drawn: of those down to it, that is 3 in 4s² - 1 where its edges are divided by s.
  return Math.ceil((counted * (block === 8 ? 0.5 : 1) * 3) / (4 * shrink * shrink - 1));
}

/**
 * Whether an asset fits this screen, from its facts alone: nothing is asked
 * of the home for one that does not.
 */
export function preflightAsset(asset: Asset, budget: PreflightBudget, block: BlockBytes): Checked<Fitted> {
  return checked(() => {
    if (asset.size > budget.asset_bytes) unfit(`It is ${many(asset.size)} bytes, and ${many(budget.asset_bytes)} is the most.`);
    const model = asset.model;
    const edge = model ? model.max_texture_edge : Math.max(asset.width ?? 0, asset.height ?? 0);
    if (edge > EDGE) unfit(`One of its pictures is ${many(edge)} pixels an edge, and ${many(EDGE)} is the most.`);
    let shrink = 1;
    while (edge / shrink > budget.texture_edge) shrink *= 2;
    const texture_bytes = leastOf(asset, shrink, block);
    if (texture_bytes > budget.asset_texture_bytes) unfit(`Its pictures take more memory than this screen gives one ${model ? "model" : "picture"}.`);
    if (!model) return { shrink, texture_bytes, geometry_bytes: 0, drawn: 0 };
    const over = (is: number, most: number, what: string) => is > most && unfit(`It has ${many(is)} ${what}, and this screen draws ${many(most)}.`);
    if (model.drawn > budget.asset_drawn) unfit(drawLimit(budget.asset_drawn, "model"));
    over(model.vertices, budget.asset_vertices, "points");
    over(model.nodes, budget.gltf_nodes, "parts");
    over(model.plays, budget.movements, "animations");
    over(model.joints, budget.joints, "joints in a skeleton");
    over(model.morphs, budget.morph_targets, "shapes of one mesh");
    if (model.geometry_bytes > budget.asset_geometry_bytes) unfit("Its shape takes more memory than this screen gives one model.");
    return { shrink, texture_bytes, geometry_bytes: model.geometry_bytes, drawn: model.drawn };
  });
}

/** How many of a solid `again` makes: so many along each axis, and one where it says nothing. */
export const copiesOf = (again: Kinds["solid"]["again"]): number => (again ? times(Math.max(1, again.x), Math.max(1, again.y), Math.max(1, again.z)) : 1);

/** The triangles a solid is drawn with, at most. */
export const SOLID_TRIANGLES: Record<NonNullable<Kinds["solid"]["form"]>, number> = { cuboid: 12, sphere: 960, cylinder: 128, cone: 96, capsule: 640, torus: 1536, plane: 2, wedge: 8 };

/** The blocks left standing after every fill, in a box of their own corners. */
export interface Grid {
  low: { x: number; y: number; z: number };
  size: { x: number; y: number; z: number };
  /** Each place's block: its place in the palette from 1, or 0 where nothing stands. */
  cells: Uint8Array;
  standing: number;
  /** The faces that can be seen: those no other block stands against. */
  faces: number;
}

/** Works out what a `voxels` leaves standing: its fills in order, one without a block emptying. */
export function voxelGrid(voxels: Kinds["voxels"], budget: PreflightBudget): Checked<Grid> {
  return checked(() => {
    const fills = voxels.fills ?? [];
    const blocks = voxels.blocks ?? [];
    if (fills.length > budget.voxel_fills) unfit(`It has ${many(fills.length)} fills, and ${many(budget.voxel_fills)} is the most.`);
    if (blocks.length > 255) unfit("It has more kinds of block than are drawn.");
    const span = (axis: "x" | "y" | "z") => {
      const all = fills.flatMap(({ from, to }) => [from[axis], to[axis]]);
      const [low, high] = all.length > 0 ? [Math.min(...all), Math.max(...all)] : [0, -1];
      if (!Number.isSafeInteger(low) || !Number.isSafeInteger(high) || high - low + 1 > budget.voxel_edge) unfit(`It is more than ${budget.voxel_edge} blocks along an edge.`);
      return [low, high - low + 1] as const;
    };
    const [[x, w], [y, h], [z, d]] = [span("x"), span("y"), span("z")];
    const cells = new Uint8Array(times(w, h, d));
    const at = (cx: number, cy: number, cz: number) => (cz * h + cy) * w + cx;
    for (const { from, to, block } of fills) {
      const palette = block === undefined ? 0 : blocks.findIndex(({ key }) => key === block) + 1;
      if (block !== undefined && palette === 0) unfit(`It fills with a block it doesn’t name: ${block}.`);
      const range = (axis: "x" | "y" | "z", low: number) => [Math.min(from[axis], to[axis]) - low, Math.max(from[axis], to[axis]) - low] as const;
      const [[x0, x1], [y0, y1], [z0, z1]] = [range("x", x), range("y", y), range("z", z)];
      for (let cz = z0; cz <= z1; cz++) for (let cy = y0; cy <= y1; cy++) cells.fill(palette, at(x0, cy, cz), at(x1, cy, cz) + 1);
    }
    let [standing, faces] = [0, 0];
    const stands = (cx: number, cy: number, cz: number) => cx >= 0 && cy >= 0 && cz >= 0 && cx < w && cy < h && cz < d && cells[at(cx, cy, cz)] !== 0;
    for (let cz = 0; cz < d; cz++) {
      for (let cy = 0; cy < h; cy++) {
        for (let cx = 0; cx < w; cx++) {
          if (cells[at(cx, cy, cz)] === 0) continue;
          standing++;
          for (const [dx, dy, dz] of [[1, 0, 0], [-1, 0, 0], [0, 1, 0], [0, -1, 0], [0, 0, 1], [0, 0, -1]] as const) if (!stands(cx + dx, cy + dy, cz + dz)) faces++;
        }
      }
    }
    if (standing > budget.voxel_blocks) unfit(`It leaves ${many(standing)} blocks standing, and this screen draws ${many(budget.voxel_blocks)}.`);
    return { low: { x, y, z }, size: { x: w, y: h, z: d }, cells, standing, faces };
  });
}

/** What a canvas as a whole comes to on this screen. */
export interface CanvasFit {
  /** Each asset that is past what a canvas holds, and why. */
  assets: Map<AssetId, string>;
  /** Each scene past the number a canvas has, and why. */
  scenes: Map<NodeId, string>;
}

/**
 * Holds a canvas to what one holds in all: its assets, in the order of their
 * names, up to their number and their bytes together, and its scenes, in
 * their order on the canvas, up to their number. What is past one is drawn
 * as a placeholder.
 */
export function preflightCanvas(assets: readonly Asset[], scenes: readonly NodeId[], budget: PreflightBudget): CanvasFit {
  const fit: CanvasFit = { assets: new Map(), scenes: new Map() };
  let bytes = 0;
  for (const [nth, asset] of assets.entries()) {
    bytes += asset.size;
    if (nth >= budget.assets) fit.assets.set(asset.asset, `This canvas has more than ${many(budget.assets)} files.`);
    else if (!Number.isSafeInteger(bytes) || bytes > budget.assets_bytes) fit.assets.set(asset.asset, `The files of this canvas are more than ${many(budget.assets_bytes)} bytes together.`);
  }
  for (const scene of scenes.slice(budget.scenes)) fit.scenes.set(scene, `This canvas has more than ${many(budget.scenes)} scenes.`);
  return fit;
}

/** The picture a material is drawn with, where it names one. */
const pictured = (material: Material | undefined): { id: AssetId; blocky: boolean }[] => (material?.texture === undefined ? [] : [{ id: material.texture, blocky: material.blocky === true }]);
/** A block's material: blocky, unless it says it is not. */
export const blockMaterial = (material: Material | undefined): Material => ({ blocky: true, ...material });
/** Every picture the materials of a scene's own nodes name, and the ways it is read: blocky, smooth, or both. */
function materialTextures(nodes: readonly NodeView[]): Map<AssetId, Set<boolean>> {
  const ways = new Map<AssetId, Set<boolean>>();
  for (const { id, blocky } of nodes.flatMap((view) => [...pictured(propsOf(view, "solid")?.material), ...(propsOf(view, "voxels")?.blocks ?? []).flatMap((block) => pictured(blockMaterial(block.material))), ...(propsOf(view, "model")?.parts ?? []).flatMap((part) => pictured(part.material))])) ways.set(id, (ways.get(id) ?? new Set()).add(blocky));
  return ways;
}

/** What a scene comes to on this screen. */
export interface SceneFit {
  /** The scene as a whole is not drawn, and why. */
  refused?: string;
  /** Each node of it that is drawn as a placeholder, and why. */
  placeholders: Map<NodeId, string>;
  /** Each model asset it draws, once. */
  blobs: Map<Blob, Fitted>;
  /** Each picture file its materials are drawn with, once: the assets that name it, the ways it is read, blocky or smooth, and what it takes in all, held on the graphics card once for each way. One that does not fit is left out, and said. */
  textures: Map<Blob, Fitted & { assets: AssetId[]; ways: ReadonlySet<boolean> }>;
  /** What is said beside the scene of what it draws without. */
  notes: string[];
  drawn: number;
  /** What its solids and blocks take on the graphics card. */
  declared_bytes: number;
}

/**
 * Holds one scene to this screen's budget, from the document and its assets'
 * facts: its drawing cost, and what its shapes, its models and its materials'
 * pictures take together. A node that does not fit is a placeholder; a scene
 * whose sum does not fit is one as a whole. `assetOf` answers an asset of
 * the canvas by its name, or why the canvas does not hold it here.
 */
export function preflightScene(nodes: readonly NodeView[], assetOf: (asset: AssetId | undefined) => Asset | string | undefined, budget: PreflightBudget, block: BlockBytes): SceneFit {
  const fit: SceneFit = { placeholders: new Map(), blobs: new Map(), textures: new Map(), notes: [], drawn: 0, declared_bytes: 0 };
  const sum = checked(() => {
    if (nodes.length > budget.scene_nodes) unfit(`It holds ${many(nodes.length)} parts, and ${many(budget.scene_nodes)} is the most.`);
    if (nodes.filter((view) => kindOf(view) === "light").length > budget.scene_lights) unfit(`It has more than ${budget.scene_lights} lights.`);
    let [copies, drawn] = [0, 0];
    for (const view of nodes) {
      const one = checked(() => {
        const solid = propsOf(view, "solid");
        const voxels = propsOf(view, "voxels");
        if (solid) {
          const made = copiesOf(solid.again);
          if (made > budget.again_copies) unfit(`It is copied ${many(made)} times, and this screen draws ${many(budget.again_copies)}.`);
          copies = plus(copies, solid.again ? made : 0);
          const triangles = SOLID_TRIANGLES[solid.form ?? "cuboid"] ?? 12;
          // One shape, and a place for each copy of it.
          fit.declared_bytes = plus(fit.declared_bytes, times(triangles, 96), times(made, 64));
          return times(made, triangles, 2);
        }
        if (voxels) {
          const grid = voxelGrid(voxels, budget);
          if ("refused" in grid) return unfit(grid.refused);
          fit.declared_bytes = plus(fit.declared_bytes, 1152, times(grid.ok.standing, 64));
          return times(grid.ok.faces, 4);
        }
        const model = propsOf(view, "model");
        if (!model) return 0;
        const asset = assetOf(model.asset);
        if (typeof asset === "string") return unfit(asset);
        if (!asset) return model.recipe ? unfit("It hasn’t been made yet.") : unfit("Its model isn’t on this canvas.");
        if (!asset.model) return unfit("Its file isn’t a model.");
        const fitted = preflightAsset(asset, budget, block);
        if ("refused" in fitted) return unfit(fitted.refused);
        fit.blobs.set(asset.blob, fitted.ok);
        return fitted.ok.drawn;
      });
      if ("refused" in one) fit.placeholders.set(view.node, one.refused);
      else drawn = plus(drawn, one.ok);
    }
    for (const [id, read] of materialTextures(nodes.filter((view) => !fit.placeholders.has(view.node)))) {
      const one = checked(() => {
        const asset = assetOf(id);
        if (typeof asset === "string") return unfit(asset);
        if (!asset || asset.model) return unfit("It isn’t a picture on this canvas.");
        const fitted = preflightAsset(asset, budget, block);
        if ("refused" in fitted) return unfit(fitted.refused);
        const held = fit.textures.get(asset.blob);
        const ways = new Set([...(held?.ways ?? []), ...read]);
        fit.textures.set(asset.blob, { ...fitted.ok, texture_bytes: times(fitted.ok.texture_bytes, ways.size), assets: [...(held?.assets ?? []), id], ways });
      });
      if ("refused" in one) fit.notes.push(`A material's picture isn’t drawn: ${one.refused}`);
    }
    if (copies > budget.scene_copies) unfit(`It makes ${many(copies)} copies, and this screen draws ${many(budget.scene_copies)}.`);
    if (drawn > budget.scene_drawn) unfit(drawLimit(budget.scene_drawn, "scene"));
    const taken = [...fit.blobs.values(), ...fit.textures.values()];
    if (plus(fit.declared_bytes, ...taken.map(({ geometry_bytes }) => geometry_bytes)) > budget.scene_geometry_bytes) unfit("Its shapes take more memory than this screen gives one scene.");
    if (plus(...taken.map(({ texture_bytes }) => texture_bytes)) > budget.scene_texture_bytes) unfit("Its pictures take more memory than this screen gives one scene.");
    return drawn;
  });
  if ("refused" in sum) fit.refused = sum.refused;
  else fit.drawn = sum.ok;
  return fit;
}

/** What holds something in the ledger: a scene by its name, or the very thing that is held. */
export type Holder = NodeId | object;
/**
 * What may be let go of to make room: anything, for a scene its person
 * opened; what is not on the screen, for something that is; and nothing, for
 * what is only near it.
 */
export type Over = "all" | "unseen" | "none";

interface Holding {
  bytes: number;
  /** Lets go of it. Without one it is still being made, and nothing takes its room before that has ended. */
  release: (() => void) | undefined;
  isSeen: boolean;
}

/**
 * One running total of what a canvas holds: the geometry and texture bytes
 * on the graphics card of every mounted scene, each picture of the board as
 * it is decoded, and the surfaces charts and scenes' last pictures are drawn
 * on. Each holder has its own bytes, and only it gives them back. What would
 * pass the total first releases what is not on the screen, and of that what
 * was looked at longest ago; where even that is not enough nothing is
 * released, and it is not made.
 */
export class Ledger {
  /** The most it holds: a desk's, or a hand's. */
  limit: number;
  /** Runs when there may be room for what there was none for: bytes were given back, or what holds them may now be let go of. */
  eased: () => void = () => {};
  /** What each holder has, the one looked at longest ago first. */
  readonly #held = new Map<Holder, Holding>();
  #total = 0;

  constructor(limit: number) {
    this.limit = limit;
  }

  get total(): number {
    return this.#total;
  }

  of(holder: Holder): number {
    return this.#held.get(holder)?.bytes ?? 0;
  }

  /** `holder` is on the screen: it is the last to be released. */
  viewed(holder: Holder): void {
    const held = this.#held.get(holder);
    if (held === undefined) return;
    held.isSeen = true;
    this.#held.delete(holder);
    this.#held.set(holder, held);
  }

  /** `holder` is not on the screen: it gives way to what is. */
  unseen(holder: Holder): void {
    const held = this.#held.get(holder);
    if (!held?.isSeen) return;
    held.isSeen = false;
    this.eased();
  }

  /**
   * Takes `bytes` for `holder`, beside what it has, releasing of the others
   * what `over` says may be. `release` lets go of what `holder` has, when
   * room is made for another: without one its bytes are its own until it
   * `settles` or gives them back. Answers whether the bytes were taken.
   */
  reserve(holder: Holder, bytes: number, release?: () => void, over: Over = "all"): boolean {
    if (!Number.isSafeInteger(bytes) || bytes < 0) return false;
    const yields = over === "none" ? [] : this.#yields(over).filter(([other]) => other !== holder);
    if (this.#total + bytes - yields.reduce((sum, [, held]) => sum + held.bytes, 0) > this.limit) return false;
    this.#make(this.limit - bytes, yields);
    const held = this.of(holder);
    this.#held.delete(holder);
    this.#held.set(holder, { bytes: held + bytes, release, isSeen: over !== "none" });
    this.#total += bytes;
    return true;
  }

  /** What `holder` took bytes for is made: from now on `release` lets go of it when room is made for another. */
  settles(holder: Holder, release: () => void): void {
    const held = this.#held.get(holder);
    if (held === undefined) return;
    held.release = release;
    this.eased();
  }

  /** Gives back `bytes` that `holder` took: what was let go of, or was never made after all. */
  free(holder: Holder, bytes: number): void {
    const held = this.#held.get(holder);
    if (held === undefined) return;
    const back = Math.min(held.bytes, Math.max(0, bytes));
    held.bytes -= back;
    this.#total -= back;
    if (back > 0) this.eased();
  }

  /** Counts nothing for `holder` any more: it has let go of everything. */
  release(holder: Holder): void {
    this.free(holder, this.of(holder));
    this.#held.delete(holder);
  }

  /** The screen holds less than it did: holders are released, those that are not on it first, until what is left fits or is still being made. */
  shrink(limit: number): void {
    this.limit = limit;
    this.#make(limit, this.#yields("all"));
  }

  /** What may be let go of, in the order it is: what is not on the screen first, and the one looked at longest ago first. */
  #yields(over: Exclude<Over, "none">): [Holder, Holding][] {
    const made = [...this.#held].filter(([, { release }]) => release !== undefined);
    return [...made.filter(([, { isSeen }]) => !isSeen), ...(over === "all" ? made.filter(([, { isSeen }]) => isSeen) : [])];
  }

  /** Releases of `yields` until no more than `most` is held. */
  #make(most: number, yields: readonly [Holder, Holding][]): void {
    for (const [other, { release }] of yields) {
      if (this.#total <= most) break;
      this.release(other);
      release?.();
    }
  }
}

/**
 * Gives a drawing surface its size, counted in the ledger at four bytes a
 * pixel for as long as it has one. Where there is no room for it, it is left
 * as it is. `gone` runs once its size was taken from it to make room for
 * another. Answers whether it has the size.
 */
export function surfaced(ledger: Ledger, surface: HTMLCanvasElement, width: number, height: number, gone: () => void = () => {}): boolean {
  const [bytes, held] = [times(width, height, 4), ledger.of(surface)];
  if (bytes <= held) ledger.free(surface, held - bytes);
  else {
    const release = () => {
      surface.width = surface.height = 0;
      gone();
    };
    if (!ledger.reserve(surface, bytes - held, release, "unseen")) return false;
  }
  ledger.viewed(surface);
  if (surface.width !== width || surface.height !== height) [surface.width, surface.height] = [width, height];
  return true;
}

/** Takes a drawing surface's size from it, with what it was counted for. */
export function unsurfaced(ledger: Ledger, surface: HTMLCanvasElement): void {
  surface.width = surface.height = 0;
  ledger.release(surface);
}
