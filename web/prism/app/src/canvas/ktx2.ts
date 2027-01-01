// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A KTX2 texture's header, read before anything is transcoded: a 2D picture
// of block-compressed levels in one of three encodings, each held to its own
// rule. What it costs once on a graphics card comes from its sizes alone.

import { plus, times, unfit } from "./checked.ts";

const IDENTIFIER = [0xab, 0x4b, 0x54, 0x58, 0x20, 0x32, 0x30, 0xbb, 0x0d, 0x0a, 0x1a, 0x0a];
const HEADER_BYTES = 80;
const LEVEL_BYTES = 24;
/** The most levels there are. */
export const KTX2_LEVELS = 13;
/** How long a data format descriptor is: its own length, and one basic block of 24 bytes and 16 for each of its samples. There is one, and one more where ETC1S has alpha: a block of UASTC is one whether or not it does. */
const [ONE_SAMPLE, TWO_SAMPLES] = [44, 60];
/** The colour models of a Basis Universal texture, as its data format descriptor names them. */
const ETC1S = 163;
const UASTC = 166;
/** The transfer function of sRGB, as a data format descriptor names it. */
const SRGB = 2;

export type Ktx2Encoding = "etc1s" | "uastc" | "uastc_zstd";

export interface Ktx2 {
  width: number;
  height: number;
  encoding: Ktx2Encoding;
  /** Its colours are as sRGB has them. Those of any other are linear, and are drawn as they are. */
  srgb: boolean;
  /** Each level's blocks, the largest first. */
  blocks: number[];
}

/** How many blocks a level of a texture this size has. */
const blocksAt = (width: number, height: number, level: number): number => times(Math.ceil(Math.max(1, width >> level) / 4), Math.ceil(Math.max(1, height >> level) / 4));

/** The blocks of each level of a texture this size that has `counted` of them in all: how many levels it has follows from that. */
export function blocksOf(width: number, height: number, counted: number): number[] {
  const blocks: number[] = [];
  for (let [level, left] = [0, counted]; level < KTX2_LEVELS && left >= blocksAt(width, height, level); level++) {
    const count = blocksAt(width, height, level);
    blocks.push(count);
    left -= count;
  }
  return blocks;
}

export const isKtx2 = (bytes: Uint8Array): boolean => bytes.length >= IDENTIFIER.length && IDENTIFIER.every((byte, at) => bytes[at] === byte);

/** Reads a KTX2 header. Throws `Unfit` where it is not a texture this renderer draws. */
export function readKtx2(bytes: Uint8Array, edge: number): Ktx2 {
  if (!isKtx2(bytes) || bytes.length < HEADER_BYTES) unfit("It is not a KTX2 texture.");
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const u32 = (at: number) => view.getUint32(at, true);
  const u64 = (at: number) => {
    const value = view.getBigUint64(at, true);
    return value <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(value) : unfit("Its texture points past the end of any file.");
  };
  /** A stretch of the file, which lies inside it. */
  const within = (offset: number, length: number) => (plus(offset, length) <= bytes.length ? offset : unfit("Its texture reaches past the end of its file."));

  const [vkFormat, width, height, depth, layers, faces, levels, scheme] = [u32(12), u32(20), u32(24), u32(28), u32(32), u32(36), u32(40), u32(44)];
  if (vkFormat !== 0) unfit("Its texture is in a format that is not drawn here.");
  if (depth !== 0 || layers !== 0 || faces !== 1) unfit("Its texture is not a flat picture.");
  if (width < 4 || height < 4 || width % 4 !== 0 || height % 4 !== 0) unfit("Its texture's edges are not multiples of four.");
  if (width > edge || height > edge) unfit(`Its texture is larger than ${edge} pixels an edge.`);
  if (levels < 1 || levels > KTX2_LEVELS || levels > Math.floor(Math.log2(Math.max(width, height))) + 1) unfit("Its texture has more levels than its size can have.");
  if (bytes.length < plus(HEADER_BYTES, times(levels, LEVEL_BYTES))) unfit("Its texture's levels are cut short.");

  const [dfdAt, dfdLength, kvdAt, kvdLength] = [u32(48), u32(52), u32(56), u32(60)];
  within(dfdAt, dfdLength);
  if ((dfdLength !== ONE_SAMPLE && dfdLength !== TWO_SAMPLES) || u32(dfdAt) !== dfdLength || u32(dfdAt + 4) !== 0 || u32(dfdAt + 8) >>> 16 !== dfdLength - 4) unfit("Its texture does not say how it is encoded.");
  const [model, transfer] = [bytes[dfdAt + 12], bytes[dfdAt + 14]];
  held(bytes.subarray(within(kvdAt, kvdLength), kvdAt + kvdLength), view, kvdAt);

  let encoding: Ktx2Encoding;
  if (scheme === 1 && model === ETC1S) {
    const [sgdAt, sgdLength] = [u64(64), u64(72)];
    if (sgdLength === 0) unfit("Its texture lacks the data to unpack it.");
    within(sgdAt, sgdLength);
    encoding = "etc1s";
  } else if (scheme === 0 && model === UASTC) encoding = "uastc";
  else if (scheme === 2 && model === UASTC) encoding = "uastc_zstd";
  else unfit("Its texture is encoded in a way that is not drawn here.");
  if (encoding !== "etc1s" && dfdLength !== ONE_SAMPLE) unfit("Its texture does not say how it is encoded.");

  const blocks: number[] = [];
  for (let level = 0; level < levels; level++) {
    const at = HEADER_BYTES + level * LEVEL_BYTES;
    const [offset, length, unpacked] = [u64(at), u64(at + 8), u64(at + 16)];
    within(offset, length);
    const count = blocksAt(width, height, level);
    // What BasisLZ unpacks to comes from the dimensions alone, as KTX2 requires of it.
    if (encoding === "etc1s" ? unpacked !== 0 : unpacked !== times(count, 16)) unfit("Its texture's levels are not the size its dimensions give.");
    if (encoding === "uastc" && length !== unpacked) unfit("Its texture's levels are not the size its dimensions give.");
    blocks.push(count);
  }
  return { width, height, encoding, srgb: transfer === SRGB, blocks };
}

/** What is said beside the texture: which way up it is, and which channel is which. */
function held(data: Uint8Array, view: DataView, from: number): void {
  const text = new TextDecoder("utf-8", { ignoreBOM: true });
  for (let at = 0; at < data.length; ) {
    const length = at + 4 <= data.length ? view.getUint32(from + at, true) : 0;
    const entry = data.subarray(at + 4, at + 4 + length);
    // Each is a word, a nul and what is said of it, which a nul may end.
    const end = entry.indexOf(0);
    if (end < 0 || entry.length < length) unfit("Its texture's notes are cut short.");
    const key = text.decode(entry.subarray(0, end));
    const value = text.decode(entry.subarray(end + 1)).replace(/\0$/, "");
    if (key === "KTXorientation" && value !== "rd") unfit("Its texture is upside down.");
    if (key === "KTXswizzle" && value !== "rgba") unfit("Its texture swaps its channels.");
    at += 4 + Math.ceil(length / 4) * 4;
  }
}

/** What a device's own format takes for a block: 8 or 16 compressed, or 64 where it has only plain pixels. */
export type BlockBytes = 8 | 16 | 64;

/** What a texture takes once it is on a graphics card, from `level` down: its blocks, or, as plain pixels, four bytes for each it has. */
export function ktx2Bytes({ width, height, blocks }: Pick<Ktx2, "width" | "height" | "blocks">, block: BlockBytes, level = 0): number {
  if (block !== 64) return times(plus(...blocks.slice(level)), block);
  return times(plus(...blocks.map((_, at) => (at < level ? 0 : times(Math.max(1, width >> at), Math.max(1, height >> at))))), 4);
}

/**
 * What a block of a texture takes where it is drawn from `level` down, on a
 * device whose own format takes `block`. A graphics card's blocks begin only
 * at a picture whose edges are multiples of four, which a smaller level's
 * need not be: such a one is drawn as plain pixels.
 */
export const blockFrom = ({ width, height }: Pick<Ktx2, "width" | "height">, level: number, block: BlockBytes): BlockBytes => ((width >> level) % 4 === 0 && (height >> level) % 4 === 0 ? block : 64);
