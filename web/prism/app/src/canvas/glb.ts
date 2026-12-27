// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A `.glb` or `.vrm` file, read from its bytes alone: one glTF 2.0 container,
// whose structure and counts are held to the home's own bounds before a
// typed array is made of any of it. Nothing here follows an address, and
// nothing decodes a pixel or a compressed vertex.

import { type Checked, checked, count, plus, times, unfit } from "./checked.ts";
import { type BlockBytes, type Ktx2, isKtx2, ktx2Bytes, readKtx2 } from "./ktx2.ts";
import { type Tags, readTags } from "./sculta.ts";
import type { PreflightBudget } from "./types.ts";

/** The extensions there are, and no others. */
export const EXTENSIONS: readonly string[] = [
  "KHR_materials_unlit",
  "KHR_materials_emissive_strength",
  "KHR_materials_ior",
  "KHR_materials_specular",
  "KHR_materials_clearcoat",
  "KHR_materials_sheen",
  "KHR_materials_transmission",
  "KHR_texture_basisu",
  "KHR_texture_transform",
  "VRM",
  "VRMC_vrm",
  "VRMC_materials_mtoon",
  "VRMC_springBone",
  "VRMC_node_constraint",
];
/** Geometry that only a decoder could check. */
const PACKED = ["KHR_draco_mesh_compression", "KHR_mesh_quantization", "EXT_meshopt_compression", "KHR_meshopt_compression"];

const JSON_BYTES = 4 * 1024 * 1024;
const JSON_DEPTH = 64;
const MOST = { accessors: 16_384, elements: 3_000_000, meshes: 1024, primitives: 2048, materials: 256, textures: 128, pictures: 64, skins: 32, channels: 4096, keyframes: 1_000_000, springs: 256, spring_joints: 1024, colliders: 256 };

type Held = Record<string, unknown>;
interface Named {
  name?: string;
  extensions?: Held;
  extras?: Held;
}
export interface GltfAccessor {
  bufferView?: number;
  byteOffset?: number;
  componentType: number;
  normalized?: boolean;
  count: number;
  type: string;
  sparse?: { count: number; indices: { bufferView: number; byteOffset?: number; componentType: number }; values: { bufferView: number; byteOffset?: number } };
}
export interface GltfPrimitive extends Named {
  attributes: Record<string, number>;
  indices?: number;
  material?: number;
  mode?: number;
  targets?: Record<string, number>[];
}
export interface GltfTextureInfo {
  index: number;
  texCoord?: number;
  scale?: number;
  strength?: number;
  extensions?: Held;
}
export interface GltfMaterial extends Named {
  pbrMetallicRoughness?: { baseColorFactor?: number[]; baseColorTexture?: GltfTextureInfo; metallicFactor?: number; roughnessFactor?: number; metallicRoughnessTexture?: GltfTextureInfo };
  normalTexture?: GltfTextureInfo;
  occlusionTexture?: GltfTextureInfo;
  emissiveTexture?: GltfTextureInfo;
  emissiveFactor?: number[];
  alphaMode?: "OPAQUE" | "MASK" | "BLEND";
  alphaCutoff?: number;
  doubleSided?: boolean;
}
export interface GltfNode extends Named {
  children?: number[];
  mesh?: number;
  skin?: number;
  matrix?: number[];
  translation?: number[];
  rotation?: number[];
  scale?: number[];
  weights?: number[];
}
export interface Gltf {
  asset?: { version?: string };
  extensionsUsed?: string[];
  extensionsRequired?: string[];
  extensions?: Held;
  scene?: number;
  scenes?: { nodes?: number[] }[];
  nodes?: GltfNode[];
  meshes?: (Named & { primitives: GltfPrimitive[]; weights?: number[] })[];
  accessors?: GltfAccessor[];
  bufferViews?: { buffer: number; byteOffset?: number; byteLength: number; byteStride?: number }[];
  buffers?: { byteLength: number; uri?: string }[];
  materials?: GltfMaterial[];
  textures?: (Named & { source?: number; sampler?: number })[];
  samplers?: { magFilter?: number; minFilter?: number; wrapS?: number; wrapT?: number }[];
  images?: (Named & { uri?: string; bufferView?: number; mimeType?: string })[];
  skins?: (Named & { joints: number[]; inverseBindMatrices?: number; skeleton?: number })[];
  animations?: (Named & { channels: { sampler: number; target: { node?: number; path: string } }[]; samplers: { input: number; output: number; interpolation?: string }[] })[];
}

export interface Glb {
  json: Gltf;
  bin: Uint8Array | undefined;
}

/** A picture inside a file, as its own header says it is. */
export interface Picture {
  media: "png" | "jpeg" | "webp" | "ktx2";
  bytes: Uint8Array;
  width: number;
  height: number;
  /** A power of two this screen divides its edges by as it decodes. */
  shrink: number;
  ktx2?: Ktx2;
  /** What it takes on this screen's graphics card. */
  charge: number;
}

/** What a file's own header says of it. */
export interface Inspected extends Glb {
  triangles: number;
  vertices: number;
  geometry_bytes: number;
  texture_bytes: number;
  max_texture_edge: number;
  /** One for each of the file's `images`. */
  pictures: Picture[];
  /** Its face tags, where they are whole. */
  tags: Tags | undefined;
}

const COMPONENT: Record<number, number> = { 5120: 1, 5121: 1, 5122: 2, 5123: 2, 5125: 4, 5126: 4 };
const TYPE: Record<string, number> = { SCALAR: 1, VEC2: 2, VEC3: 3, VEC4: 4, MAT2: 4, MAT3: 9, MAT4: 16 };

const list = <Of>(value: Of[] | undefined): Of[] => (value === undefined ? [] : Array.isArray(value) ? value : unfit("It is not put together as a glTF file is."));
const isHeld = (value: unknown): value is Held => typeof value === "object" && value !== null && !Array.isArray(value);

/** Opens the container: its lengths agree with the file, with one JSON chunk and at most one binary chunk. */
export function readGlb(bytes: Uint8Array): Glb {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (bytes.length < 20 || view.getUint32(0, true) !== 0x46546c67) unfit("It is not a glTF file.");
  if (view.getUint32(4, true) !== 2) unfit("It is not glTF 2.0.");
  if (view.getUint32(8, true) !== bytes.length) unfit("Its length is not what it says it is.");
  const chunk = (at: number, type: number, what: string) => {
    const length = view.getUint32(at, true);
    if (view.getUint32(at + 4, true) !== type) unfit(`It has no ${what} where one belongs.`);
    if (plus(at, 8, length) > bytes.length) unfit("It is cut short.");
    return bytes.subarray(at + 8, at + 8 + length);
  };
  const text = chunk(12, 0x4e4f534a, "description");
  if (text.length > JSON_BYTES) unfit("Its description is longer than 4 MiB.");
  let bin: Uint8Array | undefined;
  const after = 20 + text.length;
  if (after < bytes.length) {
    if (after + 8 > bytes.length) unfit("It is cut short.");
    bin = chunk(after, 0x004e4942, "binary part");
    if (after + 8 + bin.length !== bytes.length) unfit("It holds more than one binary part.");
  }
  let said: string;
  try {
    said = new TextDecoder("utf-8", { fatal: true }).decode(text);
  } catch {
    unfit("Its description is not text.");
  }
  let [depth, quoted] = [0, false];
  for (let at = 0; at < said.length; at++) {
    const unit = said.charCodeAt(at);
    if (quoted) {
      if (unit === 92) at++;
      else if (unit === 34) quoted = false;
    } else if (unit === 34) quoted = true;
    else if (unit === 123 || unit === 91) {
      if (++depth > JSON_DEPTH) unfit("Its description is nested too deep.");
    } else if (unit === 125 || unit === 93) depth--;
  }
  let json: unknown;
  try {
    json = JSON.parse(said);
  } catch {
    unfit("Its description cannot be read.");
  }
  if (!isHeld(json)) unfit("Its description cannot be read.");
  return { json: json as Gltf, bin };
}

/** The bytes a buffer view names, which lie inside the binary chunk. */
export function viewed({ json, bin }: Glb, index: number | undefined): Uint8Array {
  const view = list(json.bufferViews)[index ?? -1];
  if (!view || !bin) unfit("It names data it does not hold.");
  if (count(view.buffer) !== 0) unfit("It names data outside itself.");
  const [offset, length] = [count(view.byteOffset ?? 0), count(view.byteLength)];
  if (plus(offset, length) > bin.length) unfit("Its data reaches past its end.");
  return bin.subarray(offset, offset + length);
}

type Elements = Float32Array | Uint32Array | Uint16Array | Uint8Array | Int16Array | Int8Array;
const ARRAYS: Record<number, new (length: number) => Elements> = { 5120: Int8Array, 5121: Uint8Array, 5122: Int16Array, 5123: Uint16Array, 5125: Uint32Array, 5126: Float32Array };

function layout(glb: Glb, index: number): { accessor: GltfAccessor; width: number; size: number } {
  const accessor = list(glb.json.accessors)[index];
  if (!accessor) return unfit("It names data it does not hold.");
  const [width, size] = [COMPONENT[accessor.componentType], TYPE[accessor.type]];
  if (width === undefined || size === undefined) return unfit("It holds data of a kind glTF has none of.");
  return { accessor, width, size };
}

/** Holds an accessor to its view and the binary chunk, and answers the bytes it takes in memory. */
function bounded(glb: Glb, index: number): number {
  const { accessor, width, size } = layout(glb, index);
  const elements = count(accessor.count);
  if (elements > MOST.elements) unfit("It holds a list longer than 3,000,000.");
  if (accessor.bufferView !== undefined && elements > 0) {
    const data = viewed(glb, accessor.bufferView);
    const stride = count(list(glb.json.bufferViews)[accessor.bufferView]?.byteStride ?? 0) || width * size;
    if (plus(count(accessor.byteOffset ?? 0), times(elements - 1, stride), width * size) > data.length) unfit("Its data reaches past its end.");
  }
  if (accessor.sparse) {
    const { count: some, indices, values } = accessor.sparse;
    const narrow = COMPONENT[indices?.componentType];
    if (narrow === undefined || count(some) > elements || !values) unfit("It holds data of a kind glTF has none of.");
    if (plus(count(indices.byteOffset ?? 0), times(some, narrow as number)) > viewed(glb, indices.bufferView).length) unfit("Its data reaches past its end.");
    if (plus(count(values.byteOffset ?? 0), times(some, width * size)) > viewed(glb, values.bufferView).length) unfit("Its data reaches past its end.");
  }
  return times(elements, width * size);
}

/** An accessor's elements, packed one after the other. Only what `inspectGlb` has bounded is read. */
export function elements(glb: Glb, index: number): { array: Elements; size: number; normalized: boolean } {
  const { accessor, width, size } = layout(glb, index);
  const Made = ARRAYS[accessor.componentType] as new (length: number) => Elements;
  const array = new Made(accessor.count * size);
  const read = (data: Uint8Array, from: number, stride: number, into: Elements, at: (nth: number) => number, some: number, component = accessor.componentType, each = size) => {
    const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
    const one = COMPONENT[component] as number;
    for (let nth = 0; nth < some; nth++) {
      for (let part = 0; part < each; part++) {
        const where = from + nth * stride + part * one;
        into[at(nth) * each + part] = component === 5126 ? view.getFloat32(where, true) : component === 5125 ? view.getUint32(where, true) : component === 5123 ? view.getUint16(where, true) : component === 5122 ? view.getInt16(where, true) : component === 5121 ? view.getUint8(where) : view.getInt8(where);
      }
    }
  };
  if (accessor.bufferView !== undefined) {
    const stride = glb.json.bufferViews?.[accessor.bufferView]?.byteStride || width * size;
    read(viewed(glb, accessor.bufferView), accessor.byteOffset ?? 0, stride, array, (nth) => nth, accessor.count);
  }
  if (accessor.sparse) {
    const { count: some, indices, values } = accessor.sparse;
    const which = new Uint32Array(some);
    read(viewed(glb, indices.bufferView), indices.byteOffset ?? 0, COMPONENT[indices.componentType] as number, which, (nth) => nth, some, indices.componentType, 1);
    if (which.some((nth) => nth >= accessor.count)) unfit("It names a vertex it does not hold.");
    read(viewed(glb, values.bufferView), values.byteOffset ?? 0, width * size, array, (nth) => which[nth] as number, some);
  }
  return { array, size, normalized: accessor.normalized === true };
}

/** How many triangles a primitive draws. */
export function trianglesOf(glb: Glb, primitive: GltfPrimitive): number {
  const drawn = count(list(glb.json.accessors)[primitive.indices ?? primitive.attributes?.POSITION ?? -1]?.count ?? 0);
  const mode = primitive.mode ?? 4;
  return mode === 4 ? Math.floor(drawn / 3) : mode === 5 || mode === 6 ? Math.max(0, drawn - 2) : 0;
}

/** A picture's kind and size, from its own first bytes. */
function pictured(bytes: Uint8Array): Pick<Picture, "media" | "width" | "height"> {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const tag = (at: number, text: string) => bytes.length >= at + text.length && [...text].every((letter, nth) => bytes[at + nth] === letter.charCodeAt(0));
  if (bytes.length >= 24 && view.getUint32(0) === 0x89504e47 && tag(12, "IHDR")) return { media: "png", width: view.getUint32(16), height: view.getUint32(20) };
  if (bytes.length >= 4 && bytes[0] === 0xff && bytes[1] === 0xd8) {
    for (let at = 2; at + 9 < bytes.length; ) {
      if (bytes[at] !== 0xff) break;
      const marker = bytes[at + 1] as number;
      if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) return { media: "jpeg", height: view.getUint16(at + 5), width: view.getUint16(at + 7) };
      at += 2 + view.getUint16(at + 2);
    }
    return unfit("One of its pictures does not say its size.");
  }
  if (bytes.length >= 30 && tag(0, "RIFF") && tag(8, "WEBP")) {
    if (tag(12, "VP8 ")) return { media: "webp", width: view.getUint16(26, true) & 0x3fff, height: view.getUint16(28, true) & 0x3fff };
    if (tag(12, "VP8L")) {
      const packed = view.getUint32(21, true);
      return { media: "webp", width: (packed & 0x3fff) + 1, height: ((packed >> 14) & 0x3fff) + 1 };
    }
    if (tag(12, "VP8X")) return { media: "webp", width: (view.getUint32(24, true) & 0xffffff) + 1, height: (view.getUint32(27, true) & 0xffffff) + 1 };
  }
  return unfit("One of its pictures is of no kind that is drawn here.");
}

/** A picture as this screen would hold it: sized by its header, scaled where a hand must, and charged. */
export function picture(bytes: Uint8Array, budget: PreflightBudget, block: BlockBytes, most = 4096): Picture {
  if (isKtx2(bytes)) {
    const ktx2 = readKtx2(bytes, most);
    // A hand draws from the first level that fits it, where the texture has one.
    const level = Math.max(0, Math.ceil(Math.log2(Math.max(ktx2.width, ktx2.height) / budget.texture_edge)));
    if (level >= ktx2.blocks.length) unfit(`Its texture is larger than ${budget.texture_edge} pixels an edge, and holds no smaller copy.`);
    return { media: "ktx2", bytes, width: ktx2.width, height: ktx2.height, shrink: 2 ** level, ktx2, charge: ktx2Bytes(ktx2, block, level) };
  }
  const { media, width, height } = pictured(bytes);
  if (width < 1 || height < 1) unfit("One of its pictures has no size.");
  if (width > most || height > most) unfit(`One of its pictures is larger than ${most} pixels an edge.`);
  let shrink = 1;
  while (Math.max(width, height) / shrink > budget.texture_edge) shrink *= 2;
  // Four bytes a pixel, and a third more for its smaller copies.
  const charge = Math.ceil((times(Math.ceil(width / shrink), Math.ceil(height / shrink), 4) * 4) / 3);
  return { media, bytes, width, height, shrink, charge };
}

/**
 * Reads a model file's header and holds it to `budget`: the container, the
 * extensions it requires, its counts, every accessor inside its view, a
 * node graph that is a tree, every index and position, and what its
 * geometry and pictures take. Nothing is uploaded or decoded for it.
 */
export function inspectGlb(bytes: Uint8Array, budget: PreflightBudget, block: BlockBytes): Checked<Inspected> {
  return checked(() => {
    if (bytes.length > budget.asset_bytes) unfit("It is larger than a canvas takes.");
    const glb = readGlb(bytes);
    const { json } = glb;

    for (const needed of list(json.extensionsRequired)) {
      if (PACKED.includes(needed)) unfit(`It needs ${needed}: packed geometry is not drawn here.`);
      if (!EXTENSIONS.includes(needed)) unfit(`It needs ${String(needed)}, which is not drawn here.`);
    }
    if (list(json.buffers).length > 1 || list(json.buffers).some(({ uri }) => uri !== undefined)) unfit("It names data outside itself.");
    if (list(json.images).some(({ uri }) => uri !== undefined)) unfit("One of its pictures is an address, not a picture.");

    const [accessors, meshes, nodes, skins, animations] = [list(json.accessors), list(json.meshes), list(json.nodes), list(json.skins), list(json.animations)];
    const primitives = meshes.flatMap((mesh) => list(mesh.primitives));
    const over = (is: number, most: number, what: string) => is > most && unfit(`It has ${is.toLocaleString("en")} ${what}, and ${most.toLocaleString("en")} is the most.`);
    over(accessors.length, MOST.accessors, "lists of data");
    over(meshes.length, MOST.meshes, "meshes");
    over(primitives.length, MOST.primitives, "mesh pieces");
    over(list(json.materials).length, MOST.materials, "materials");
    over(list(json.textures).length, MOST.textures, "textures");
    over(list(json.images).length, MOST.pictures, "pictures");
    over(skins.length, MOST.skins, "skeletons");
    over(nodes.length, budget.gltf_nodes, "parts");
    over(animations.length, budget.movements, "movements");
    over(plus(...animations.map(({ channels }) => list(channels).length)), MOST.channels, "moving properties");
    over(plus(...animations.flatMap(({ samplers }) => list(samplers).map(({ input }) => count(accessors[input]?.count ?? 0)))), MOST.keyframes, "keyframes");
    for (const skin of skins) over(list(skin.joints).length, budget.joints, "joints in one skeleton");
    for (const primitive of primitives) over(list(primitive.targets).length, budget.morph_targets, "shapes of one mesh");
    const spring = isHeld(json.extensions?.VRMC_springBone) ? json.extensions.VRMC_springBone : {};
    const springs = list(spring.springs as { joints?: unknown[] }[] | undefined);
    over(springs.length, MOST.springs, "springs");
    over(plus(...springs.map(({ joints }) => list(joints).length)), MOST.spring_joints, "spring joints");
    over(list(spring.colliders as unknown[] | undefined).length, MOST.colliders, "colliders");

    const taken = accessors.map((_, index) => bounded(glb, index));

    // A tree: every part has at most one parent, and none is its own.
    const parent = new Map<number, number>();
    nodes.forEach((node, index) => {
      for (const child of list(node.children)) {
        if (!nodes[child] || parent.has(child) || child === index) unfit("Its parts are not a tree.");
        parent.set(child, index);
      }
    });
    for (const start of parent.keys()) {
      let steps = 0;
      for (let at: number | undefined = start; at !== undefined; at = parent.get(at)) if (++steps > nodes.length) unfit("Its parts are not a tree.");
    }
    for (const node of nodes) {
      if (node.mesh !== undefined && !meshes[node.mesh]) unfit("It names a mesh it does not hold.");
      if (node.skin !== undefined && !skins[node.skin]) unfit("It names a skeleton it does not hold.");
    }
    (function finite(value: unknown): void {
      if (typeof value === "number" && !Number.isFinite(value)) unfit("It holds a number that is none.");
      if (typeof value === "object" && value !== null) for (const within of Object.values(value)) finite(within);
    })([json.materials, json.nodes]);

    const used = new Set<number>();
    let vertices = 0;
    for (const primitive of primitives) {
      const position = primitive.attributes?.POSITION;
      const held = accessors[position ?? -1];
      if (!held || held.type !== "VEC3" || held.componentType !== 5126) unfit("One of its meshes has no place for its points.");
      if (![0, 1, 2, 3, 4, 5, 6].includes(primitive.mode ?? 4)) unfit("One of its meshes is drawn in a way glTF has none of.");
      vertices = plus(vertices, held.count);
      for (const index of [...Object.values(primitive.attributes), ...list(primitive.targets).flatMap((target) => Object.values(target)), ...(primitive.indices === undefined ? [] : [primitive.indices])]) {
        if (!accessors[index]) unfit("It names data it does not hold.");
        used.add(index);
      }
    }
    const triangles = plus(...nodes.flatMap((node) => (node.mesh === undefined ? [] : list(meshes[node.mesh]?.primitives).map((primitive) => trianglesOf(glb, primitive)))));
    const geometry_bytes = plus(...[...used].map((index) => taken[index] as number));
    over(triangles, budget.asset_triangles, "triangles");
    over(vertices, budget.asset_vertices, "points");
    if (geometry_bytes > budget.asset_geometry_bytes) unfit("Its shape takes more memory than this screen gives one model.");

    // Only now is any of it read: every index names a point there is, and every point is somewhere.
    const whole = new Set<number>();
    for (const primitive of primitives) {
      const position = primitive.attributes.POSITION as number;
      if (!whole.has(position)) {
        whole.add(position);
        if (!elements(glb, position).array.every(Number.isFinite)) unfit("One of its points is nowhere.");
      }
      if (primitive.indices === undefined) continue;
      const indices = accessors[primitive.indices] as GltfAccessor;
      if (indices.type !== "SCALAR" || ![5121, 5123, 5125].includes(indices.componentType)) unfit("One of its meshes names its points in a way glTF has none of.");
      const points = (accessors[position] as GltfAccessor).count;
      if (elements(glb, primitive.indices).array.some((index) => index >= points)) unfit("It names a point it does not hold.");
    }

    const pictures = list(json.images).map((image) => picture(viewed(glb, image.bufferView), budget, block));
    const texture_bytes = plus(...pictures.map(({ charge }) => charge));
    if (texture_bytes > budget.asset_texture_bytes) unfit("Its pictures take more memory than this screen gives one model.");
    const max_texture_edge = Math.max(0, ...pictures.map(({ width, height }) => Math.max(width, height)));
    return { ...glb, triangles, vertices, geometry_bytes, texture_bytes, max_texture_edge, pictures, tags: readTags(json, (primitive) => trianglesOf(glb, primitive)) };
  });
}
