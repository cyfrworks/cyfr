// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A home for the canvas's tests in plain Node: it answers each call as a
// test says, keeps the streams that are read, and holds what was asked of
// it. Beside it, the files a canvas shows, put together a byte at a time.

import type { AssetBytes } from "../src/kernel.ts";
import type { Clock } from "../src/canvas/presence.ts";
import type { Asset, Batch, CanvasPort, Hears, Kind, ModelFacts, NodeView, Streams } from "../src/canvas/types.ts";
import { checkedCall } from "../../test/checked-calls.ts";
import { refusal } from "./home.ts";

type Json = Record<string, any>;

export const THREAD = "sth_01a09fee-045b-770b-b745-a62792bb8798";
export const BLOB = `sha256:${"9f2c1b7e".repeat(8)}`;

/** Every file named anywhere in what a node is: its own, and each material's picture. */
const files = (is: unknown): string[] => (typeof is !== "object" || is === null ? [] : Object.entries(is).flatMap(([member, held]) => ((member === "asset" || member === "texture") && typeof held === "string" ? [held] : files(held))));

export class FakeHome implements CanvasPort {
  readonly calls: [op: string, args: Json][] = [];
  readonly reading = new Map<string, { on: Hears<any>; cursor: string | undefined; stopped: boolean }>();
  readonly files = new Map<string, AssetBytes>();
  assetAnswer?: CanvasPort["asset"];
  /** The facts of each file it told of last. */
  readonly #facts = new Map<string, Asset>();
  /** What each operation answers, or how it does. */
  answers: Record<string, unknown>;

  constructor(answers: Record<string, unknown> = {}) {
    this.answers = answers;
  }

  async call(op: string, args: Json): Promise<any> {
    this.calls.push([op, args]);
    const why = checkedCall(op, args);
    if (why) throw refusal("invalid_argument", why, "invalid_argument");
    const answer = this.answers[op];
    const said = await (typeof answer === "function" ? answer(args) : answer);
    if (said === undefined || said instanceof Error) throw said ?? new Error(`no answer to ${op}`);
    for (const asset of (said as Json).canvas?.assets ?? []) this.#facts.set(asset.asset, asset);
    return said;
  }

  /** A canvas's home is followed for the cards of its thread changing, and says nothing of them here. */
  follow(): () => void {
    return () => {};
  }

  asked(op: string): Json[] {
    return this.calls.filter(([name]) => name === op).map(([, args]) => args);
  }

  sub(stream: string, _subject: object, on: Hears<any>, cursor?: string): () => void {
    const held = { on, cursor, stopped: false };
    this.reading.set(stream, held);
    return () => void (held.stopped = true);
  }

  /** Has the home say something on a stream that is still read. A change goes out with the facts of every file its nodes name, those told before among them. */
  says<Name extends keyof Streams>(stream: Name, item: Streams[Name]["item"]): void {
    const held = this.reading.get(stream);
    if (!held || held.stopped) return;
    if (!("batch" in item)) return held.on.item(item, "0");
    const { batch } = item;
    const given = new Set(batch.assets.map(({ asset }) => asset));
    const known = [...new Set(files(batch.nodes))].flatMap((asset) => (given.has(asset) ? [] : (this.#facts.get(asset) ?? [])));
    for (const asset of batch.assets) this.#facts.set(asset.asset, asset);
    held.on.item(known.length > 0 ? { batch: { ...batch, assets: [...batch.assets, ...known] } } : item, String(batch.revision));
  }

  ends(stream: "canvas.changes" | "canvas.presence", reason: string): void {
    const held = this.reading.get(stream);
    if (held && !held.stopped) held.on.end(reason);
  }

  readonly asset: CanvasPort["asset"] = async (thread, blob, signal) => {
    this.calls.push(["asset", { blob }]);
    const why = checkedCall("canvas.asset", { thread, blob });
    if (why) throw refusal("invalid_argument", why, "invalid_argument");
    if (this.assetAnswer) return this.assetAnswer(thread, blob, signal);
    const file = this.files.get(blob);
    if (!file) throw new Error("not_found");
    return file;
  };
}

/** A node as a home tells it. */
export const view = (node: string, is: Kind, more: Partial<NodeView> = {}): NodeView => ({ node, order: 0, is, made: 1, changed: 1, by: { person: "per_ana", through: "aqua" }, ...more });

export const page = (revision: number, nodes: NodeView[], more: Json = {}) => ({ canvas: { revision, nodes, assets: [], ...more } });
export const batch = (revision: number, nodes: NodeView[], gone: { node: string; at: number }[] = [], assets: Asset[] = []): { batch: Batch } => ({ batch: { revision, by: { person: "per_ana", through: "hand" }, at: 1_800_000_000_000, nodes, gone, assets } });

/** Something a test resolves when it chooses to. */
export function later<Is>(): { promise: Promise<Is>; resolve(value: Is): void } {
  let resolve!: (value: Is) => void;
  const promise = new Promise<Is>((done) => (resolve = done));
  return { promise, resolve };
}

export const settle = async (turns = 4) => {
  for (let turn = 0; turn < turns; turn++) await new Promise<void>((resolve) => setImmediate(resolve));
};

/** A clock a test moves by hand. */
export function clock() {
  const made = { at: 0, seen: true, waits: [] as { at: number; run: () => void }[] };
  const as: Clock = {
    now: () => made.at,
    after: (ms, run) => {
      const wait = { at: made.at + ms, run };
      made.waits.push(wait);
      return () => void (made.waits = made.waits.filter((one) => one !== wait));
    },
    shown: () => made.seen,
  };
  /** Lets `ms` pass, and runs what was waiting for it. */
  const pass = (ms: number) => {
    made.at += ms;
    for (const wait of made.waits.filter((one) => one.at <= made.at)) {
      made.waits = made.waits.filter((one) => one !== wait);
      wait.run();
    }
  };
  return { made, as, pass };
}

export const facts = (more: Partial<ModelFacts> = {}): ModelFacts => ({ drawn: 24, vertices: 24, geometry_bytes: 1024, max_texture_edge: 0, nodes: 1, parts: 1, plays: 0, joints: 0, morphs: 0, surfaces: false, low: { x: 0, y: 0, z: 0 }, high: { x: 1, y: 1, z: 1 }, ...more });
export const model = (more: Partial<Asset> = {}, of: Partial<ModelFacts> = {}): Asset => ({ asset: "bracket_r4", blob: BLOB, media: "glb", size: 4096, texture_bytes: 0, model: facts(of), ...more });

const TYPES: Record<string, number> = { SCALAR: 1, VEC2: 2, VEC3: 3, VEC4: 4, MAT4: 16 };
const COMPONENTS = new Map<Function, number>([[Float32Array, 5126], [Uint16Array, 5123], [Uint32Array, 5125], [Uint8Array, 5121]]);

/** Puts a `.glb` together: its description, and its binary part an accessor at a time. */
export class GlbFile {
  json: Json = { asset: { version: "2.0" }, accessors: [], bufferViews: [], buffers: [{ byteLength: 0 }], nodes: [], meshes: [], scenes: [{ nodes: [0] }], scene: 0 };
  #bin: number[] = [];

  /** Adds raw bytes as a view, and answers its index. */
  bytes(data: Uint8Array): number {
    while (this.#bin.length % 4 !== 0) this.#bin.push(0);
    this.json.bufferViews.push({ buffer: 0, byteOffset: this.#bin.length, byteLength: data.length });
    for (const byte of data) this.#bin.push(byte);
    return this.json.bufferViews.length - 1;
  }

  /** Adds a list of numbers, and answers its accessor's index. */
  list(values: Float32Array | Uint16Array | Uint32Array | Uint8Array, type: string): number {
    const view = this.bytes(new Uint8Array(values.buffer, values.byteOffset, values.byteLength));
    this.json.accessors.push({ bufferView: view, componentType: COMPONENTS.get(values.constructor), count: values.length / (TYPES[type] as number), type });
    return this.json.accessors.length - 1;
  }

  /** Adds a mesh of one primitive on a node of its own, and answers the node's index. */
  mesh(positions: number[], indices: number[], more: { name?: string; primitive?: Json; mesh?: Json; node?: Json } = {}): number {
    const primitive = { attributes: { POSITION: this.list(new Float32Array(positions), "VEC3") }, indices: this.list(new Uint16Array(indices), "SCALAR"), ...more.primitive };
    this.json.meshes.push({ primitives: [primitive], ...more.mesh });
    this.json.nodes.push({ mesh: this.json.meshes.length - 1, ...(more.name === undefined ? {} : { name: more.name }), ...more.node });
    return this.json.nodes.length - 1;
  }

  /** The file. `written` changes its description as text, for what no object can say. */
  done(written: (text: string) => string = (text) => text): Uint8Array {
    this.json.buffers[0].byteLength = this.#bin.length;
    return glb(this.json, this.#bin.length > 0 ? Uint8Array.from(this.#bin) : undefined, { text: written(JSON.stringify(this.json)) });
  }
}

/** A glTF container around a description and, where there is one, a binary part. */
export function glb(json: unknown, bin?: Uint8Array, more: { version?: number; length?: number; text?: string } = {}): Uint8Array {
  const pad = (data: Uint8Array, with_: number) => Uint8Array.from([...data, ...Array((4 - (data.length % 4)) % 4).fill(with_)]);
  const text = pad(new TextEncoder().encode(more.text ?? JSON.stringify(json)), 0x20);
  const binary = bin ? pad(bin, 0) : undefined;
  const length = 12 + 8 + text.length + (binary ? 8 + binary.length : 0);
  const whole = new Uint8Array(length);
  const data = new DataView(whole.buffer);
  data.setUint32(0, 0x46546c67, true);
  data.setUint32(4, more.version ?? 2, true);
  data.setUint32(8, more.length ?? length, true);
  data.setUint32(12, text.length, true);
  data.setUint32(16, 0x4e4f534a, true);
  whole.set(text, 20);
  if (binary) {
    data.setUint32(20 + text.length, binary.length, true);
    data.setUint32(24 + text.length, 0x004e4942, true);
    whole.set(binary, 28 + text.length);
  }
  return whole;
}

/** A square of two triangles in the plane of X and Y, one unit a side, facing +Z. */
export const SQUARE = { positions: [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0], indices: [0, 1, 2, 0, 2, 3] };

/** What each of ETC1's eight tables adds to a base colour, by the selector of a pixel. */
export const ETC1_ADDS = [[-8, -2, 2, 8], [-17, -5, 5, 17], [-29, -9, 9, 29], [-42, -13, 13, 42], [-60, -18, 18, 60], [-80, -24, 24, 80], [-106, -33, 33, 106], [-183, -47, 47, 183]];

/**
 * A block of UASTC of one colour, as an encoder writes it (its mode 8): the
 * colour, then the ETC1 block that is nearest it, which is all a transcoder
 * to ETC1 or ETC2 reads of it. A block that leaves that out is black there.
 */
export function uastcBlock([red, green, blue, alpha]: readonly [number, number, number, number]): Uint8Array {
  const near = { off: Infinity, table: 0, selector: 0, base: [0, 0, 0] };
  for (const [table, adds] of ETC1_ADDS.entries()) {
    for (const [selector, add] of adds.entries()) {
      const each = [red, green, blue].map((is) => {
        const offs = Array.from({ length: 32 }, (_, base) => Math.abs(Math.min(255, Math.max(0, ((base << 3) | (base >> 2)) + add)) - is));
        const off = Math.min(...offs);
        return { off, base: offs.indexOf(off) };
      });
      const off = each.reduce((sum, one) => sum + one.off ** 2, 0);
      if (off < near.off) Object.assign(near, { off, table, selector, base: each.map(({ base }) => base) });
    }
  }
  let [bits, at] = [0n, 0n];
  for (const [value, width] of [[0b1_0111, 5], [red, 8], [green, 8], [blue, 8], [alpha, 8], [1, 1], [near.table, 3], [near.selector, 2], ...near.base.map((base) => [base, 5])] as [number, number][]) {
    bits |= BigInt(value) << at;
    at += BigInt(width);
  }
  return Uint8Array.from({ length: 16 }, (_, nth) => Number((bits >> BigInt(nth * 8)) & 255n));
}

/** A KTX2 texture of plain UASTC with one level: a block of one colour at each place, by its column and its row from the top. */
export function painted(width: number, height: number, colour: (column: number, row: number) => readonly [number, number, number, number], said: { transfer?: number } = {}): Uint8Array {
  const made = ktx2({ width, height, alpha: true, ...said });
  const from = Number(new DataView(made.buffer).getBigUint64(80, true));
  for (let row = 0; row < height / 4; row++) for (let column = 0; column < width / 4; column++) made.set(uastcBlock(colour(column, row)), from + (row * (width / 4) + column) * 16);
  return made;
}

/** A KTX2 file's header, with levels of the sizes its encoding asks for unless a test says otherwise. */
export function ktx2(said: { transfer?: number; alpha?: boolean; width?: number; height?: number; levels?: number; scheme?: number; model?: number; vkFormat?: number; faces?: number; unpacked?: (blocks: number) => number; packed?: (blocks: number) => number; notes?: Record<string, string>; sgd?: number } = {}): Uint8Array {
  const { width = 64, height = 64, levels = 1, scheme = 0, model = 166, vkFormat = 0, faces = 1 } = said;
  const blocks = (level: number) => Math.ceil(Math.max(1, width >> level) / 4) * Math.ceil(Math.max(1, height >> level) / 4);
  const unpacked = said.unpacked ?? ((count: number) => (scheme === 1 ? 0 : count * 16));
  const packed = said.packed ?? ((count: number) => (scheme === 0 ? count * 16 : 8));
  const notes = Object.entries(said.notes ?? {}).flatMap(([key, value]) => {
    const entry = new TextEncoder().encode(`${key}\0${value}\0`);
    const padded = new Uint8Array(4 + Math.ceil(entry.length / 4) * 4);
    new DataView(padded.buffer).setUint32(0, entry.length, true);
    padded.set(entry, 4);
    return [...padded];
  });
  const sgd = said.sgd ?? (scheme === 1 ? 16 : 0);
  const head = 80 + levels * 24;
  const dfdAt = head;
  const kvdAt = dfdAt + 44;
  const sgdAt = Math.ceil((kvdAt + notes.length) / 8) * 8;
  let at = sgdAt + sgd;
  const put: [number, number, boolean?][] = [[12, vkFormat], [16, 1], [20, width], [24, height], [28, 0], [32, 0], [36, faces], [40, levels], [44, scheme], [48, dfdAt], [52, 44], [56, notes.length > 0 ? kvdAt : 0], [60, notes.length], [64, sgd > 0 ? sgdAt : 0, true], [72, sgd, true]];
  for (let level = 0; level < levels; level++) {
    const length = packed(blocks(level));
    put.push([80 + level * 24, at, true], [88 + level * 24, length, true], [96 + level * 24, unpacked(blocks(level)), true]);
    at += length;
  }
  const made = new Uint8Array(at);
  made.set([0xab, 0x4b, 0x54, 0x58, 0x20, 0x32, 0x30, 0xbb, 0x0d, 0x0a, 0x1a, 0x0a]);
  made.set(notes, kvdAt);
  const into = new DataView(made.buffer);
  for (const [where, value, wide] of put) wide ? into.setBigUint64(where, BigInt(value), true) : into.setUint32(where, value, true);
  into.setUint32(dfdAt, 44, true);
  // Its descriptor: version 2, of 40 bytes; the colour model, BT.709's primaries, sRGB unless it is said to be linear; blocks of 4 by 4; and one sample over all of a block's bits.
  made.set([2, 0, 40, 0, model, 1, said.transfer ?? 2, 0, 3, 3], dfdAt + 8);
  made.set([127, said.alpha ? 3 : 0], dfdAt + 30);
  into.setUint32(dfdAt + 40, 0xffff_ffff, true);
  return made;
}

/** A PNG's first bytes: enough to say how large it is. */
export function png(width: number, height: number): Uint8Array {
  const made = new Uint8Array(33);
  made.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52]);
  const data = new DataView(made.buffer);
  data.setUint32(16, width);
  data.setUint32(20, height);
  return made;
}
