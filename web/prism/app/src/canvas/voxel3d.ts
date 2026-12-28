// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The sunlit world: a village of blocks between low hills. What is written
// on the canvas stands as signs and cottages, what is used there as
// workbenches with a lamp and a lever, and figures and pictures hang in
// frames of stone. Every block's face is a square of pixels painted here.

import {
  AdditiveBlending,
  BoxGeometry,
  BufferGeometry,
  Color,
  DirectionalLight,
  DoubleSide,
  Float32BufferAttribute,
  Fog,
  Group,
  HemisphereLight,
  type Material,
  Mesh,
  MeshBasicMaterial,
  MeshLambertMaterial,
  NearestFilter,
  NearestMipmapLinearFilter,
  OctahedronGeometry,
  PlaneGeometry,
  type Scene,
} from "three";

import { type Craft, Holdings, type Ink, type Raised, board, chance, hash, hung, painted, set } from "./art3d.ts";
import type { Palette } from "./colours.ts";
import type { Landmark, Link, Plan, Standing } from "./landmarks.ts";

// ── the blocks ─────────────────────────────────────────────────

type Tile = "grass" | "turf" | "dirt" | "stone" | "cobble" | "sand" | "log" | "rings" | "planks" | "brick" | "leaves" | "needles" | "plaster" | "snow" | "path" | "tools" | "red" | "slate" | "teal" | "straw" | "door" | "window" | "lamp" | "tall" | "poppy" | "daisy" | "birch" | "gold";
type Block = "grass" | "dirt" | "stone" | "cobble" | "sand" | "log" | "birch" | "planks" | "brick" | "leaves" | "needles" | "plaster" | "snow" | "path" | "tools" | "red" | "slate" | "teal" | "straw" | "door" | "window" | "lamp" | "gold";

const TILE = 16;
const ACROSS = 8;
const FONT = (size: number) => `800 ${size}px Nunito, ui-rounded, system-ui, sans-serif`;

/** A plain tile: one colour, each pixel a little lighter or darker. */
const grain = (colour: string, spread = 0.09): [string, number] => [colour, spread];
const GRAIN: Record<Tile, [string, number]> = {
  grass: grain("#6fae3d", 0.13), turf: grain("#8a6239"), dirt: grain("#8a6239", 0.12), stone: grain("#8d9095", 0.07), cobble: grain("#85888c", 0.05), sand: grain("#e2d39b", 0.05), log: grain("#6b4a2b", 0.1), rings: grain("#b48a55", 0.05), planks: grain("#b98a52", 0.06),
  brick: grain("#a4533f", 0.07), leaves: grain("#4b8a33", 0.2), needles: grain("#2f6240", 0.18), plaster: grain("#eee3c8", 0.035), snow: grain("#f3f7fb", 0.025), path: grain("#c3a066", 0.09), tools: grain("#a77843", 0.06), red: grain("#b5402f", 0.07), slate: grain("#4d5a70", 0.07),
  teal: grain("#2f7f7a", 0.07), straw: grain("#d3ab4d", 0.1), door: grain("#6e4526", 0.05), window: grain("#ffd884", 0.05), lamp: grain("#ffcf6b", 0.06), tall: grain("#000000", 0), poppy: grain("#000000", 0), daisy: grain("#000000", 0), birch: grain("#e6e3d8", 0.04), gold: grain("#f1c443", 0.08),
};
const TILES = Object.keys(GRAIN) as Tile[];

const shade = (colour: string, by: number): string => {
  const at = (from: number) => Math.round(Math.min(255, Math.max(0, Number.parseInt(colour.slice(from, from + 2), 16) * by)));
  return `rgb(${at(1)},${at(3)},${at(5)})`;
};

/** Paints every tile, sixteen pixels a side. */
function tiles(ink: Ink): void {
  TILES.forEach((tile, nth) => {
    const [colour, spread] = GRAIN[tile];
    const falls = chance(hash(tile));
    const [left, top] = [(nth % ACROSS) * TILE, Math.floor(nth / ACROSS) * TILE];
    const dot = (x: number, y: number, of: string, w = 1, h = 1) => {
      ink.fillStyle = of;
      ink.fillRect(left + x, top + y, w, h);
    };
    const isPlant = tile === "tall" || tile === "poppy" || tile === "daisy";
    if (!isPlant) for (let x = 0; x < TILE; x++) for (let y = 0; y < TILE; y++) dot(x, y, shade(colour, 1 + (falls() - 0.5) * 2 * spread));
    const line = (y: number, by: number) => dot(0, y, shade(colour, by), TILE);
    if (tile === "turf") for (let x = 0; x < TILE; x++) dot(x, 0, shade("#6fae3d", 0.9 + falls() * 0.2), 1, 2 + Math.floor(falls() * 3));
    if (tile === "planks" || tile === "tools" || tile === "red" || tile === "slate" || tile === "teal" || tile === "door") for (let row = 0; row < 4; row++) {
      line(row * 4 + 3, 0.72);
      dot((row * 7 + 3) % TILE, row * 4, shade(colour, 0.76), 1, 3);
    }
    if (tile === "brick") for (let row = 0; row < 4; row++) {
      dot(0, row * 4 + 3, "#cbb9a4", TILE);
      for (let x = row % 2 === 0 ? 3 : 7; x < TILE; x += 8) dot(x, row * 4, "#cbb9a4", 1, 3);
    }
    if (tile === "cobble") for (const [x, y, w, h] of [[0, 0, 6, 5], [7, 0, 8, 4], [0, 6, 4, 5], [5, 5, 6, 6], [12, 5, 4, 5], [0, 12, 7, 4], [8, 12, 8, 4]] as const) {
      dot(x, y, shade(colour, 1.12), w, 1);
      dot(x, y + h - 1, shade(colour, 0.66), w, 1);
      dot(x + w - 1, y, shade(colour, 0.74), 1, h);
    }
    if (tile === "stone") for (let nth = 0; nth < 5; nth++) dot(Math.floor(falls() * 12), Math.floor(falls() * TILE), shade(colour, 0.82), 4);
    if (tile === "log") for (let x = 0; x < TILE; x += 3) dot(x, 0, shade(colour, 0.74), 1, TILE);
    if (tile === "birch") for (let nth = 0; nth < 7; nth++) dot(Math.floor(falls() * 12), Math.floor(falls() * TILE), "#3b3a36", 2 + Math.floor(falls() * 3));
    if (tile === "rings") for (let ring = 1; ring < 7; ring += 2) {
      ink.strokeStyle = shade(colour, 0.76);
      ink.strokeRect(left + ring + 0.5, top + ring + 0.5, TILE - 1 - ring * 2, TILE - 1 - ring * 2);
    }
    if (tile === "tools") {
      dot(2, 2, "#d9dde2", 5, 2);
      dot(4, 4, "#5b3b1e", 1, 8);
      dot(9, 3, "#d9dde2", 4, 4);
      dot(10, 7, "#5b3b1e", 2, 6);
    }
    if (tile === "door") dot(12, 8, "#f1c443", 2, 2);
    if (tile === "window") {
      dot(0, 0, "#5a3b20", TILE, 1);
      dot(0, 15, "#5a3b20", TILE, 1);
      dot(0, 0, "#5a3b20", 1, TILE);
      dot(15, 0, "#5a3b20", 1, TILE);
      dot(7, 0, "#6f4a29", 2, TILE);
      dot(0, 7, "#6f4a29", TILE, 2);
    }
    if (tile === "lamp") for (const at of [0, 15]) {
      dot(at, 0, "#7b5630", 1, TILE);
      dot(0, at, "#7b5630", TILE, 1);
    }
    if (isPlant) {
      for (let blade = 0; blade < (tile === "tall" ? 9 : 3); blade++) {
        const high = tile === "tall" ? 5 + Math.floor(falls() * 8) : 6;
        dot(tile === "tall" ? 1 + Math.floor(falls() * 14) : 6 + blade * 2, TILE - high, shade("#5c9a34", 0.8 + falls() * 0.4), 1, high);
      }
      if (tile !== "tall") {
        dot(5, 5, tile === "poppy" ? "#d8392b" : "#fbfbf2", 6, 5);
        dot(7, 6, tile === "poppy" ? "#2b1712" : "#f2c230", 2, 2);
      }
    }
  });
}

const FACES: Record<Block, readonly [top: Tile, side: Tile]> = {
  grass: ["grass", "turf"], dirt: ["dirt", "dirt"], stone: ["stone", "stone"], cobble: ["cobble", "cobble"], sand: ["sand", "sand"], log: ["rings", "log"], birch: ["rings", "birch"], planks: ["planks", "planks"], brick: ["brick", "brick"], leaves: ["leaves", "leaves"], needles: ["needles", "needles"],
  plaster: ["plaster", "plaster"], snow: ["snow", "snow"], path: ["path", "turf"], tools: ["tools", "planks"], red: ["red", "red"], slate: ["slate", "slate"], teal: ["teal", "teal"], straw: ["straw", "straw"], door: ["door", "door"], window: ["window", "window"], lamp: ["lamp", "lamp"], gold: ["gold", "gold"],
};
/** Blocks that shine by themselves. */
const SHINES = new Set<Block>(["window", "lamp"]);

type Corner = readonly [number, number, number];
/** The corners of each side of a block, the way round that faces out, with which way that is. */
const SIDES: readonly { out: Corner; corners: readonly [Corner, Corner, Corner, Corner] }[] = [
  { out: [0, 1, 0], corners: [[0, 1, 1], [1, 1, 1], [1, 1, 0], [0, 1, 0]] },
  { out: [0, -1, 0], corners: [[0, 0, 0], [1, 0, 0], [1, 0, 1], [0, 0, 1]] },
  { out: [0, 0, 1], corners: [[0, 0, 1], [1, 0, 1], [1, 1, 1], [0, 1, 1]] },
  { out: [0, 0, -1], corners: [[1, 0, 0], [0, 0, 0], [0, 1, 0], [1, 1, 0]] },
  { out: [1, 0, 0], corners: [[1, 0, 1], [1, 0, 0], [1, 1, 0], [1, 1, 1]] },
  { out: [-1, 0, 0], corners: [[0, 0, 0], [0, 0, 1], [0, 1, 1], [0, 1, 0]] },
];

/** Squares gathered into one shape. */
class Squares {
  readonly #at: number[] = [];
  readonly #out: number[] = [];
  readonly #uv: number[] = [];
  readonly #dim: number[] = [];
  readonly #index: number[] = [];

  add(corners: readonly Corner[], out: Corner, tile: Tile, dims: readonly number[]): void {
    const nth = TILES.indexOf(tile);
    const [column, row] = [nth % ACROSS, Math.floor(nth / ACROSS)];
    const first = this.#at.length / 3;
    // A hair within the tile, so that no neighbour of it shows at its edge.
    const [least, most] = [0.02, 0.98];
    corners.forEach((corner, which) => {
      this.#at.push(...corner);
      this.#out.push(...out);
      this.#uv.push((column + (which === 0 || which === 3 ? least : most)) / ACROSS, 1 - (row + (which < 2 ? most : least)) / ACROSS);
      const dim = dims[which] as number;
      this.#dim.push(dim, dim, dim);
    });
    // It is split along its lighter pair of corners, or a shadow in one corner would show the split.
    const [a, b, c, d] = dims as [number, number, number, number];
    this.#index.push(...(a + c >= b + d ? [0, 1, 2, 0, 2, 3] : [1, 2, 3, 1, 3, 0]).map((at) => first + at));
  }

  get isEmpty(): boolean {
    return this.#index.length === 0;
  }

  shape(): BufferGeometry {
    const shape = new BufferGeometry();
    shape.setAttribute("position", new Float32BufferAttribute(this.#at, 3));
    shape.setAttribute("normal", new Float32BufferAttribute(this.#out, 3));
    shape.setAttribute("uv", new Float32BufferAttribute(this.#uv, 2));
    shape.setAttribute("color", new Float32BufferAttribute(this.#dim, 3));
    shape.setIndex(this.#index);
    return shape;
  }
}

/** Blocks on a grid, and the sides of them that are seen. */
class Blocks {
  readonly #at = new Map<string, readonly [x: number, y: number, z: number, block: Block]>();

  put(x: number, y: number, z: number, block: Block | undefined): this {
    if (block) this.#at.set(`${x},${y},${z}`, [x, y, z, block]);
    else this.#at.delete(`${x},${y},${z}`);
    return this;
  }

  /** Fills from one corner to the other, both within. */
  fill(from: Corner, to: Corner, block: Block | undefined): this {
    for (let x = from[0]; x <= to[0]; x++) for (let y = from[1]; y <= to[1]; y++) for (let z = from[2]; z <= to[2]; z++) this.put(x, y, z, block);
    return this;
  }

  #has(x: number, y: number, z: number): boolean {
    return this.#at.has(`${x},${y},${z}`);
  }

  /** The sides that are seen, `edge` metres a block, about the middle of the block at the origin. */
  gather(solid: Squares, shining: Squares, edge: number, offset: Corner = [0, 0, 0]): void {
    for (const [x, y, z, block] of this.#at.values()) for (const { out, corners } of SIDES) {
      const [ox, oy, oz] = [x + out[0], y + out[1], z + out[2]];
      if (this.#has(ox, oy, oz)) continue;
      const dims = corners.map((corner) => {
        // A corner is darker by each block that closes it in, in the layer before this side.
        const turns = corner.map((on, axis) => (out[axis] !== 0 ? 0 : on === 1 ? 1 : -1)) as [number, number, number];
        const along = turns.flatMap((turn, axis) => (turn === 0 ? [] : [axis === 0 ? [turn, 0, 0] : axis === 1 ? [0, turn, 0] : [0, 0, turn]]));
        const near = [...along, turns].filter(([dx = 0, dy = 0, dz = 0]) => this.#has(ox + dx, oy + dy, oz + dz)).length;
        return 1 - near * 0.17;
      });
      const [top, side] = FACES[block];
      (SHINES.has(block) ? shining : solid).add(corners.map(([cx, cy, cz]) => [(x + cx - 0.5) * edge + offset[0], (y + cy) * edge + offset[1], (z + cz - 0.5) * edge + offset[2]] as const), out, out[1] === 0 ? side : top, SHINES.has(block) ? [1, 1, 1, 1] : dims);
    }
  }
}

// ── the world ──────────────────────────────────────────────────

const ROOFS: readonly Block[] = ["red", "slate", "teal", "straw"];
const WALLS: readonly Block[] = ["planks", "plaster", "brick"];
/** How far the land goes past what is built on. */
const LAND = 38;
/** How much further it goes toward whoever comes in. */
const FORE = 12;

export function voxel(scene: Scene): Craft {
  const kept = new Holdings();
  const atlas = kept.add(painted(TILE * ACROSS, TILE * ACROSS, tiles));
  atlas.magFilter = NearestFilter;
  atlas.minFilter = NearestMipmapLinearFilter;
  const solid = kept.add(new MeshLambertMaterial({ map: atlas, vertexColors: true }));
  const shining = kept.add(new MeshBasicMaterial({ map: atlas, color: new Color("#fff3d6"), vertexColors: true }));
  const plants = kept.add(new MeshLambertMaterial({ map: atlas, alphaTest: 0.5, side: DoubleSide }));

  // The sky is a painted fall of light, and the land goes into its lowest band.
  const HAZE = "#cfe6f5";
  scene.background = kept.add(painted(4, 256, (ink) => {
    const fall = ink.createLinearGradient(0, 0, 0, 256);
    [["#3f8fd8", 0], ["#79b9ea", 0.45], [HAZE, 0.8], ["#eaf5fb", 1]].forEach(([colour, at]) => fall.addColorStop(at as number, colour as string));
    ink.fillStyle = fall;
    ink.fillRect(0, 0, 4, 256);
  }));
  const fog = new Fog(HAZE, 60, 140);
  scene.fog = fog;
  const sun = kept.add(new DirectionalLight("#fff0cf", 2.7));
  sun.castShadow = true;
  sun.shadow.mapSize.set(2048, 2048);
  sun.shadow.bias = -0.0006;
  sun.shadow.normalBias = 0.03;
  scene.add(new HemisphereLight("#d5ebff", "#8b7a55", 1.55), sun, sun.target);

  const clouds = new Group();
  const cloud = kept.add(new MeshBasicMaterial({ color: "#ffffff", transparent: true, opacity: 0.88, fog: false }));
  const drift = chance(77);
  for (let nth = 0; nth < 11; nth++) {
    const puff = new Group();
    for (let part = 0; part < 4; part++) {
      const made = new Mesh(kept.add(new BoxGeometry(6 + Math.floor(drift() * 4) * 2, 1.6, 4 + Math.floor(drift() * 4) * 2)), cloud);
      made.position.set((part - 1.5) * 5, part % 2 === 0 ? 0 : 0.8, Math.floor(drift() * 3) * 2);
      puff.add(made);
    }
    puff.position.set((drift() - 0.5) * 190, 15 + drift() * 12, -58 - drift() * 60);
    clouds.add(puff);
  }
  const disc = new Mesh(kept.add(new PlaneGeometry(15, 15)), kept.add(new MeshBasicMaterial({ color: "#fff7d8", fog: false })));
  scene.add(clouds, disc);

  let land: { group: Group; holdings: Holdings } | undefined;

  const built = (blocks: Blocks, holdings: Holdings, edge = 0.5): Group => {
    const [plain, bright] = [new Squares(), new Squares()];
    blocks.gather(plain, bright, edge);
    const group = new Group();
    for (const [squares, material] of [[plain, solid], [bright, shining]] as const) {
      if (squares.isEmpty) continue;
      const mesh = new Mesh(holdings.add(squares.shape()), material as Material);
      mesh.castShadow = mesh.receiveShadow = true;
      group.add(mesh);
    }
    return group;
  };

  /** A wooden board with words on it, which turns to whoever looks. */
  const plank = (holdings: Holdings, width: number, height: number, colour: string, paints: (ink: Ink, w: number, h: number) => void, before = 0): Group => {
    const [w, h] = [Math.round(width * 110), Math.round(height * 110)];
    const face = board(holdings, painted(w, h, (ink) => {
      const falls = chance(hash(colour) + w);
      const cell = 11;
      for (let x = 0; x < w; x += cell) for (let y = 0; y < h; y += cell) {
        const isEdge = x < cell || y < cell || x + cell * 2 > w || y + cell * 2 > h;
        ink.fillStyle = shade(colour, (isEdge ? 0.6 : 1) * (0.97 + falls() * 0.06));
        ink.fillRect(x, y, cell, cell);
      }
      paints(ink, w, h);
    }), width, height, new MeshBasicMaterial());
    const back = new Mesh(holdings.add(new BoxGeometry(width, height, 0.24)), kept.once("wood", () => new MeshLambertMaterial({ color: "#7a5530" })));
    face.position.z = 0.13;
    back.castShadow = true;
    const group = new Group();
    group.add(back, face);
    // It hangs before the post it turns about.
    group.children.forEach((part) => void (part.position.z += before));
    return group;
  };

  const nameboard = (of: Landmark, holdings: Holdings, y: number, width = 5.4, before = 0): Group => {
    const made = plank(holdings, width, width * 0.27, "#e0bd83", (ink, w, h) => {
      ink.fillStyle = "#2c1b0c";
      set(ink, of.title, { x: 26, y: 14, w: w - 52, h: h - 28 }, [64, 56, 48, 42, 36], FONT);
    }, before);
    made.position.y = y;
    return made;
  };

  const beam = (holdings: Holdings, colour: string): Mesh => {
    const made = new Mesh(holdings.add(new BoxGeometry(0.42, 12, 0.42)), holdings.add(new MeshBasicMaterial({ color: colour, transparent: true, opacity: 0.34, blending: AdditiveBlending, depthWrite: false, fog: false })));
    // Light is nothing a pointer meets.
    made.raycast = () => {};
    return made;
  };

  const RAISES: Record<Landmark["form"], (of: Landmark, holdings: Holdings, palette: Palette) => Omit<Raised, "holdings">> = {
    sign(of, holdings, palette) {
      const group = built(new Blocks().fill([0, 0, 0], [0, 3, 0], "log").fill([-1, 0, -1], [1, 0, 1], "cobble").put(2, 0, 1, "leaves").put(-2, 0, 0, "leaves"), holdings);
      const colour = palette.of(of.tint, "yellow");
      const words = of.words || of.title;
      const face = plank(holdings, 4.6, 3, colour, (ink, w, h) => {
        ink.fillStyle = palette.on(colour);
        set(ink, words, { x: 34, y: 28, w: w - 68, h: h - 56 }, [64, 54, 46, 40, 34], FONT);
      }, 0.42);
      face.position.y = 3.3;
      group.add(face);
      return { group, top: 5, faces: [face] };
    },

    house(of, holdings) {
      const falls = chance(hash(of.id));
      const roof = ROOFS[Math.floor(falls() * ROOFS.length)] as Block;
      const wall = WALLS[Math.floor(falls() * WALLS.length)] as Block;
      const blocks = new Blocks();
      blocks.fill([-5, 0, -4], [5, 0, 4], "cobble").fill([-4, 1, -3], [4, 5, 3], wall).fill([-3, 1, -2], [3, 5, 2], undefined);
      for (const x of [-4, 4]) for (const z of [-3, 3]) blocks.fill([x, 1, z], [x, 5, z], "log");
      blocks.fill([-4, 5, 3], [4, 5, 3], "log").fill([-4, 5, -3], [4, 5, -3], "log");
      for (let step = 0; step <= 4; step++) {
        blocks.fill([-5, 5 + step, -5 + step], [5, 5 + step, -5 + step], roof).fill([-5, 5 + step, 5 - step], [5, 5 + step, 5 - step], roof);
        if (step > 0) for (const x of [-4, 4]) blocks.fill([x, 5 + step, -4 + step], [x, 5 + step, 4 - step], wall);
      }
      blocks.fill([-5, 10, 0], [5, 10, 0], roof).fill([0, 1, 3], [0, 3, 3], "door");
      for (const x of [-3, -2, 2, 3]) blocks.fill([x, 2, 3], [x, 3, 3], "window");
      for (const x of [-4, 4]) blocks.fill([x, 2, -1], [x, 3, 1], "window").put(x, 7, 0, "window");
      blocks.fill([3, 6, -3], [3, 12, -3], "brick").fill([-1, 0, 5], [1, 0, 5], "path");
      for (const x of [-3, -2, 2, 3]) blocks.put(x, 1, 4, x % 2 === 0 ? "leaves" : "needles");
      const group = built(blocks, holdings);
      const face = nameboard(of, holdings, 6.7);
      group.add(face);
      return { group, top: 7.6, faces: [face] };
    },

    bench(of, holdings, palette) {
      const blocks = new Blocks().fill([-3, 0, -3], [3, 0, 3], "cobble").fill([-2, 1, -1], [2, 2, 1], "planks").fill([-2, 3, -1], [2, 3, 1], "tools");
      for (const x of [-3, 3]) blocks.fill([x, 1, -3], [x, 4, -3], "log").put(x, 5, -3, "lamp");
      blocks.fill([-2, 1, -3], [2, 1, -3], "planks");
      const group = built(blocks, holdings);
      const dial = of.dial ?? { press: true };
      const isLit = "on" in dial ? dial.on : true;
      const colour = "on" in dial ? palette.theme(dial.on ? "green" : "gray") : "level" in dial ? palette.theme("blue") : "#ff5a3c";
      const glow = holdings.add(new MeshLambertMaterial({ color: colour, emissive: new Color(colour), emissiveIntensity: isLit ? 0.75 : 0.1 }));
      const wood = kept.once("pale", () => new MeshLambertMaterial({ color: "#efe2c4" }));
      const part = (width: number, height: number, deep: number, material: Material, x: number, y: number) => {
        const made = new Mesh(holdings.add(new BoxGeometry(width, height, deep)), material);
        made.position.set(x, y, 0.1);
        made.castShadow = true;
        group.add(made);
        return made;
      };
      if ("level" in dial) {
        part(2.3, 0.12, 0.3, wood, 0, 2.08);
        part(0.36, 0.5, 0.62, glow, -1 + dial.level * 2, 2.28);
        part(Math.max(0.04, dial.level * 2), 0.16, 0.34, glow, -1 + dial.level, 2.09);
      } else if ("on" in dial) {
        part(1.1, 0.24, 0.7, wood, 0, 2.12);
        const lever = part(0.2, 1, 0.2, glow, dial.on ? 0.3 : -0.3, 2.6);
        lever.rotation.z = dial.on ? -0.6 : 0.6;
      } else {
        part(1.3, 0.2, 1, wood, 0, 2.1);
        part(0.9, 0.3, 0.65, glow, 0, 2.32);
      }
      const light = beam(holdings, colour);
      light.position.y = 8.4;
      light.visible = isLit;
      group.add(light);
      const face = nameboard(of, holdings, 4.2, 4.4, 0.6);
      group.add(face);
      return { group, top: 5, faces: [face], moves: (at) => void ((light.material as MeshBasicMaterial).opacity = 0.27 + 0.1 * Math.sin(at * 2.2 + of.id.length)) };
    },

    frame(of, holdings) {
      const blocks = new Blocks().fill([-5, 0, -1], [5, 0, 1], "cobble").fill([-5, 1, 0], [5, 10, 0], "stone").fill([-5, 11, 0], [5, 11, 0], "cobble");
      for (const x of [-6, 6]) blocks.fill([x, 0, 0], [x, 10, 0], "cobble").put(x, 11, 0, "lamp");
      const group = built(blocks, holdings);
      const art = (ink: Ink) => {
        ink.fillStyle = "#f6ecd2";
        ink.fillRect(0, 0, 640, 560);
        ink.strokeStyle = "#e1b545";
        ink.lineWidth = 26;
        ink.strokeRect(13, 13, 614, 534);
        ink.strokeStyle = "#8d6420";
        ink.lineWidth = 6;
        ink.strokeRect(30, 30, 580, 500);
        ink.fillStyle = "#2c1b0c";
        set(ink, of.title, { x: 52, y: 46, w: 536, h: 84 }, [58, 48, 40, 34], FONT);
        hung(ink, of, { x: 58, y: 150, w: 524, h: 356 }, { ink: "#33271a", quiet: "#7b5f38", mark: "#2f7f7a" }, FONT);
      };
      for (const turn of [0, Math.PI]) {
        const face = board(holdings, painted(640, 560, art), 4.9, 4.3, new MeshBasicMaterial());
        face.position.set(0, 2.95, turn === 0 ? 0.28 : -0.28);
        face.rotation.y = turn;
        group.add(face);
      }
      return { group, top: 6.1, faces: [] };
    },

    crystal(of, holdings) {
      const group = built(new Blocks().fill([-3, 0, -3], [3, 0, 3], "cobble").fill([-2, 1, -2], [2, 1, 2], "stone").fill([-1, 2, -1], [1, 2, 1], "gold"), holdings);
      const shell = holdings.add(new MeshLambertMaterial({ color: "#6fe3f0", emissive: new Color("#1fa7c4"), emissiveIntensity: 0.9, transparent: true, opacity: 0.88, flatShading: true }));
      const cluster = new Group();
      for (const [x, y, z, size] of [[0, 0, 0, 1], [0.75, -0.45, 0.3, 0.42], [-0.7, -0.5, 0.25, 0.5], [0.1, -0.5, -0.75, 0.46]] as const) {
        const shard = new Mesh(holdings.add(new OctahedronGeometry(size)), shell);
        shard.position.set(x, y, z);
        shard.scale.y = 1.6;
        shard.castShadow = true;
        cluster.add(shard);
      }
      cluster.position.y = 3.2;
      const face = nameboard(of, holdings, 5.9, 4.4);
      group.add(cluster, face);
      return {
        group,
        top: 6.7,
        faces: [face],
        moves(at) {
          cluster.rotation.y = at * 0.5;
          cluster.position.y = 3.2 + Math.sin(at * 1.3) * 0.12;
        },
      };
    },

    light(of, holdings) {
      const side = hash(of.id) % 2 === 0 ? 1 : -1;
      const group = built(new Blocks().fill([0, 0, 0], [0, 7, 0], "log").put(side, 7, 0, "log").put(side * 2, 7, 0, "log").put(side * 2, 6, 0, "lamp").put(side, 0, 0, "needles"), holdings);
      const face = plank(holdings, 3.5, 1.35, "#ecd3a2", (ink, w, h) => {
        ink.fillStyle = "#8a3a1c";
        set(ink, of.title, { x: 22, y: 14, w: w - 44, h: 40 }, [34, 28], FONT, "left");
        ink.fillStyle = "#2c1b0c";
        set(ink, of.words, { x: 22, y: 54, w: w - 44, h: h - 68 }, [30, 26], FONT, "left");
      }, 0.5);
      face.position.y = 1.6;
      group.add(face);
      return { group, top: 4.2, heart: 1.6, faces: [face] };
    },
  };

  // ── the land ─────────────────────────────────────────────────

  /** Where the ways between joined things run, as the squares they cover. */
  const ways = (plan: Plan, links: readonly Link[]): Set<string> => {
    const over = new Set<string>();
    const tread = (x: number, z: number) => {
      for (const [dx, dz] of [[0, 0], [1, 0], [0, 1]] as const) over.add(`${Math.round(x) + dx},${Math.round(z) + dz}`);
    };
    for (const { from, to } of links) {
      const [one, other] = [plan.places.get(from), plan.places.get(to)];
      if (!one || !other) continue;
      const steps = Math.ceil(Math.hypot(other.x - one.x, other.z - one.z) * 1.5);
      for (let step = 0; step <= steps; step++) tread(one.x + ((other.x - one.x) * step) / steps, one.z + ((other.z - one.z) * step) / steps);
    }
    for (let z = Math.max(-2, plan.gate - 5); z < plan.half.z + LAND + FORE; z++) for (let x = -1; x <= 1; x++) over.add(`${x},${z}`);
    return over;
  };

  function lay(plan: Plan, links: readonly Link[]): void {
    if (land) {
      scene.remove(land.group);
      land.holdings.dispose();
    }
    const holdings = new Holdings();
    const group = new Group();
    land = { group, holdings };
    const { half } = plan;
    const size = Math.min(82, Math.max(half.x, half.z) + LAND);
    const over = ways(plan, links);
    // Hills from two layers of smooth chance, which are the same hills each time.
    const lattice = new Map<string, number>();
    const corner = (x: number, z: number) => {
      const key = `${x},${z}`;
      const held = lattice.get(key) ?? chance(hash(key))();
      lattice.set(key, held);
      return held;
    };
    const smooth = (x: number, z: number) => {
      const [left, back] = [Math.floor(x), Math.floor(z)];
      const ease = (part: number) => part * part * (3 - 2 * part);
      const [u, v] = [ease(x - left), ease(z - back)];
      return (corner(left, back) * (1 - u) + corner(left + 1, back) * u) * (1 - v) + (corner(left, back + 1) * (1 - u) + corner(left + 1, back + 1) * u) * v;
    };
    const heights = new Map<number, number>();
    const span = size * 2 + FORE + 3;
    const at = (x: number, z: number) => (x + size + 1) * span + z + size + 1;
    for (let x = -size - 1; x <= size + 1; x++) for (let z = -size - 1; z <= size + FORE + 1; z++) {
      const out = Math.hypot(Math.max(0, Math.abs(x) - half.x - 3), Math.max(0, Math.abs(z) - half.z - 3));
      const rise = Math.min(1, out / 15);
      const rough = smooth(x / 13 + 40, z / 13 + 40) * 0.75 + smooth(x / 5 + 90, z / 5 + 90) * 0.25;
      // Toward whoever comes in the land lies low, so that nothing hides what is built.
      const low = z > half.z ? 0.3 : 1;
      heights.set(at(x, z), out === 0 ? 0 : Math.max(-2, Math.round(rise * (rough * 15 - 4.4) * low)));
    }
    const height = (x: number, z: number) => heights.get(at(x, z)) ?? 0;
    const surface = (x: number, z: number, high: number): Block => (over.has(`${x},${z}`) && high === 0 ? "path" : high < 0 ? "sand" : high >= 8 ? "snow" : high >= 6 ? "stone" : "grass");
    const [ground, none] = [new Squares(), new Squares()];
    for (let x = -size; x <= size; x++) for (let z = -size; z <= size + FORE; z++) {
      const high = height(x, z);
      const [top, side] = FACES[surface(x, z, high)];
      const above = (dx: number, dz: number) => (height(x + dx, z + dz) > high ? 1 : 0);
      const dim = (dx: number, dz: number) => 1 - 0.15 * (above(dx, 0) + above(0, dz) + above(dx, dz));
      ground.add([[x - 0.5, high, z + 0.5], [x + 0.5, high, z + 0.5], [x + 0.5, high, z - 0.5], [x - 0.5, high, z - 0.5]], [0, 1, 0], top, [dim(-1, 1), dim(1, 1), dim(1, -1), dim(-1, -1)]);
      for (const { out, corners } of SIDES.slice(2)) {
        const low = height(x + out[0], z + out[2]);
        for (let level = high; level > low; level--) ground.add(corners.map(([cx, cy, cz]) => [x + cx - 0.5, level - 1 + cy, z + cz - 0.5] as const), out, level === high ? side : level > high - 3 && high < 6 ? "dirt" : "stone", [level - 1 === low ? 0.72 : 0.9, level - 1 === low ? 0.72 : 0.9, 1, 1]);
      }
    }
    const earth = new Mesh(holdings.add(ground.shape()), solid);
    earth.receiveShadow = true;
    earth.castShadow = true;
    const water = new Mesh(holdings.add(new PlaneGeometry(size * 2, size * 2 + FORE)), kept.once("water", () => new MeshLambertMaterial({ color: "#3f8fd0", emissive: new Color("#12456f"), transparent: true, opacity: 0.78 })));
    water.rotation.x = -Math.PI / 2;
    water.position.set(0, -0.3, FORE / 2);
    group.add(earth, water);

    // Trees and flowers stand where nothing is built and no way runs.
    const falls = chance(4729);
    const woods = new Squares();
    const flowers = new Squares();
    for (let x = -size + 4; x < size - 3; x += 5) for (let z = -size + 4; z < size - 3; z += 5) {
      const [tx, tz] = [x + Math.floor(falls() * 4), z + Math.floor(falls() * 4)];
      const [luck, kind, tall] = [falls(), falls(), falls()];
      const high = height(tx, tz);
      const isOut = Math.abs(tx) > half.x + 3 || Math.abs(tz) > half.z + 3;
      if (!isOut || high < 0 || high > 6 || luck > (tz > half.z ? 0.13 : 0.42)) continue;
      const trunk = 4 + Math.floor(tall * 3);
      const tree = new Blocks().fill([0, 0, 0], [0, trunk, 0], kind < 0.25 ? "birch" : "log");
      if (kind > 0.68) for (let ring = 0; ring < 4; ring++) {
        const reach = [3, 2, 2, 1][ring] as number;
        for (let dx = -reach; dx <= reach; dx++) for (let dz = -reach; dz <= reach; dz++) if (Math.abs(dx) + Math.abs(dz) <= reach + 1) tree.put(dx, trunk - 2 + ring * 2, dz, "needles");
        tree.put(0, trunk - 1 + ring * 2, 0, ring === 3 ? "needles" : "log");
      } else for (let dx = -2; dx <= 2; dx++) for (let dz = -2; dz <= 2; dz++) for (let dy = -1; dy <= 2; dy++) if (Math.abs(dx) + Math.abs(dz) + Math.max(0, dy) * 1.2 < 4.3 && (dx !== 0 || dz !== 0 || dy > 0)) tree.put(dx, trunk + dy, dz, "leaves");
      tree.gather(woods, woods, 0.8, [tx, high, tz]);
    }
    for (let nth = 0; nth < 420; nth++) {
      const [x, z, kind] = [Math.round((falls() - 0.5) * 2 * (half.x + 20)), Math.round((falls() - 0.5) * 2 * (half.z + 20)), falls()];
      const high = height(x, z);
      const isTaken = [...plan.places.values()].some((place) => Math.hypot(place.x - x, place.z - z) < place.radius + 0.6);
      if (isTaken || high < 0 || high > 5 || over.has(`${x},${z}`)) continue;
      const tile: Tile = kind < 0.66 ? "tall" : kind < 0.84 ? "poppy" : "daisy";
      const reach = 0.38;
      for (const [dx, dz] of [[reach, reach], [reach, -reach]] as const) flowers.add([[x - dx, high, z - dz], [x + dx, high, z + dz], [x + dx, high + 0.75, z + dz], [x - dx, high + 0.75, z - dz]], [0, 1, 0], tile, [1, 1, 1, 1]);
    }
    if (!woods.isEmpty) {
      const forest = new Mesh(holdings.add(woods.shape()), solid);
      forest.castShadow = forest.receiveShadow = true;
      group.add(forest);
    }
    if (!flowers.isEmpty) group.add(new Mesh(holdings.add(flowers.shape()), plants));
    scene.add(group);

    const reach = Math.max(half.x, half.z) + 16;
    sun.position.set(-reach * 0.75, reach * 1.15, reach * 0.62);
    Object.assign(sun.shadow.camera, { left: -reach, right: reach, top: reach, bottom: -reach, near: 1, far: reach * 4 });
    sun.shadow.camera.updateProjectionMatrix();
    disc.position.set(-90, 62, -120);
    disc.lookAt(0, 0, 0);
  }

  return {
    view: { azimuth: 0.4, polar: 1.03 },
    lay,
    // What a landmark is made as is all it is made from.
    key: ({ id, form, title, words, tint, dial, rows, series, picture }, palette) => JSON.stringify([id, form, title, words, form === "sign" ? palette.of(tint, "yellow") : "", form === "sign" ? palette.on(palette.of(tint, "yellow")) : "", dial, dial ? [palette.theme("green"), palette.theme("gray"), palette.theme("blue")] : "", rows, series, picture?.of]),
    raise(of, palette) {
      const holdings = new Holdings();
      return { ...RAISES[of.form](of, holdings, palette), holdings };
    },

    person({ name, colour }: Standing) {
      const holdings = new Holdings();
      const group = new Group();
      const figure = new Group();
      const [skin, cloth, legs] = ["#e0ac7e", colour, "#3a4668"].map((of) => holdings.add(new MeshLambertMaterial({ color: of })));
      const part = (w: number, h: number, d: number, material: Material | Material[], x: number, y: number) => {
        const made = new Mesh(holdings.add(new BoxGeometry(w, h, d)), material);
        made.position.set(x, y, 0);
        made.castShadow = true;
        figure.add(made);
        return made;
      };
      const eyes = holdings.add(painted(8, 8, (ink) => {
        ink.fillStyle = "#e0ac7e";
        ink.fillRect(0, 0, 8, 8);
        ink.fillStyle = "#59381f";
        ink.fillRect(0, 0, 8, 2);
        ink.fillStyle = "#ffffff";
        ink.fillRect(1, 4, 2, 1);
        ink.fillRect(5, 4, 2, 1);
        ink.fillStyle = "#26324f";
        ink.fillRect(2, 4, 1, 1);
        ink.fillRect(5, 4, 1, 1);
        ink.fillStyle = "#a9704c";
        ink.fillRect(3, 6, 2, 1);
      }));
      eyes.magFilter = NearestFilter;
      const hair = holdings.add(new MeshLambertMaterial({ color: "#59381f" }));
      const head = part(0.72, 0.72, 0.72, [skin, skin, hair, skin, holdings.add(new MeshLambertMaterial({ map: eyes })), hair] as Material[], 0, 2.16);
      part(0.78, 0.9, 0.4, cloth as Material, 0, 1.35);
      const arms = [-0.53, 0.53].map((x) => part(0.27, 0.86, 0.3, cloth as Material, x, 1.35));
      [-0.2, 0.2].map((x) => part(0.35, 0.9, 0.36, legs as Material, x, 0.45));
      const tag = plank(holdings, 3.2, 0.66, colour, (ink, w, h) => {
        const light = new Color(colour).getHSL({ h: 0, s: 0, l: 0 }).l > 0.6;
        ink.fillStyle = light ? "#1c1d20" : "#ffffff";
        set(ink, name, { x: 18, y: 12, w: w - 36, h: h - 24 }, [44, 38, 32, 27, 23], FONT);
      });
      tag.position.y = 3.15;
      group.add(figure, tag);
      return {
        group,
        holdings,
        top: 3.4,
        faces: [tag],
        moves(at) {
          head.rotation.x = Math.sin(at * 1.7) * 0.05;
          arms.forEach((arm, nth) => void (arm.rotation.x = Math.sin(at * 2.1 + nth * Math.PI) * 0.12));
        },
      };
    },

    moves(at, far) {
      clouds.position.x = ((at * 0.9 + 60) % 190) - 60;
      // The haze is behind what is built, however far off that is seen from.
      fog.near = far + 26;
      fog.far = far + 96;
    },

    dispose() {
      land?.holdings.dispose();
      kept.dispose();
    },
  };
}
