// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A `.glb` or `.vrm` file, read from its bytes alone: one glTF 2.0 container,
// whose structure and counts are held to the home's own bounds before a
// typed array is made of any of it. Nothing here follows an address, and
// nothing decodes a pixel or a compressed vertex.

import { type Checked, checked, count, own, plus, times, unfit } from "./checked.ts";
import { type BlockBytes, type Ktx2, blockFrom, isKtx2, ktx2Bytes, readKtx2 } from "./ktx2.ts";
import { Corners, NOWHERE, type Placing, type Triple, after, ofMatrix, ofSteps, place, plus as moved, times as scaled } from "./place.ts";
import { drawLimit } from "./preflight.ts";
import { type Tags, readTags } from "./sculta.ts";
import type { PreflightBudget, Vector } from "./types.ts";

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
const MAX_MORPH_WORK = 8_000_000;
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
  /** Of a KTX2 texture, its header, the level it is drawn from, and what a block of it takes from there down. */
  ktx2?: Ktx2 & { from: number; block: BlockBytes };
  /** What it takes on this screen's graphics card. */
  charge: number;
}

/** Whether a picture's colours are as sRGB has them. Every one an engine decodes is. */
export const isSrgb = ({ ktx2 }: Pick<Picture, "ktx2">): boolean => ktx2?.srgb !== false;

/** A picture of a file's, as the file has it drawn. */
export interface Drawn extends Picture {
  /** How many times it is on the graphics card: once for each way the file's materials lay it, and once where none does. */
  uploads: number;
}

/** What a file's own header says of it. */
export interface Inspected extends Glb {
  drawn: number;
  vertices: number;
  /** What is held of its geometry, as its home counts it (`ModelFacts.geometry_bytes`): what it is held to. */
  geometry_bytes: number;
  /** What this screen's graphics card is given of that, with the rows it fills up: what the ledger is charged. */
  upload_bytes: number;
  /** What its pictures take, as often as each is put there, as its home counts them (`Asset.texture_bytes`): what it is held to, and what the ledger is charged. */
  texture_bytes: number;
  max_texture_edge: number;
  /** The corners of all that is drawn before anything moves, in micrometres. */
  low: Vector;
  high: Vector;
  /** One for each of the file's `images`. */
  pictures: Drawn[];
  /** Its face tags, where they are whole. */
  tags: Tags | undefined;
}

const COMPONENT: Record<number, number> = { 5120: 1, 5121: 1, 5122: 2, 5123: 2, 5125: 4, 5126: 4 };
const TYPE: Record<string, number> = { SCALAR: 1, VEC2: 2, VEC3: 3, VEC4: 4, MAT2: 4, MAT3: 9, MAT4: 16 };
const FLOAT = 5126;
/** The bytes of one element: so many numbers, each so wide. A column of a matrix is filled up to a fourth byte (glTF 2.0 §3.6.2.4). */
function elementBytes(type: string, width: number): number {
  const [columns, rows] = type === "MAT2" ? [2, 2] : type === "MAT3" ? [3, 3] : type === "MAT4" ? [4, 4] : [1, own(TYPE, type) ?? unfit("It holds data of a type glTF does not have.")];
  return columns === 1 ? rows * width : columns * Math.ceil((rows * width) / 4) * 4;
}
/** What a renderer draws by of a file's attributes, each by the name it is drawn under. Of what a mesh says in several sets, it draws by the first, and of texture places by the first four. */
export const ATTRIBUTES: Record<string, string> = { POSITION: "position", NORMAL: "normal", TANGENT: "tangent", TEXCOORD_0: "uv", TEXCOORD_1: "uv1", TEXCOORD_2: "uv2", TEXCOORD_3: "uv3", COLOR_0: "color", JOINTS_0: "skinIndex", WEIGHTS_0: "skinWeight" };
/** How the numbers of a list are laid: in which of glTF's types, as which kind of number, and whether they are whole ones. Any other integer is a share of a whole, and is said to be. */
interface Form {
  type: string[];
  component: number[];
  whole?: true;
}
const PLACES: Form = { type: ["SCALAR"], component: [5121, 5123, 5125], whole: true };
const [NUMBERS, SHARES, EITHER_WAY] = [[FLOAT], [FLOAT, 5121, 5123], [FLOAT, 5120, 5121, 5122, 5123]];
/** The form of what is said of a point, whichever set of it that is, and of what a shape adds to it. */
const FORMS: Record<string, Form> = {
  POSITION: { type: ["VEC3"], component: NUMBERS },
  NORMAL: { type: ["VEC3"], component: NUMBERS },
  TANGENT: { type: ["VEC4"], component: NUMBERS },
  TEXCOORD: { type: ["VEC2"], component: SHARES },
  COLOR: { type: ["VEC3", "VEC4"], component: SHARES },
  JOINTS: { type: ["VEC4"], component: [5121, 5123], whole: true },
  WEIGHTS: { type: ["VEC4"], component: SHARES },
};
const MOVED: Record<string, Form> = {
  POSITION: { type: ["VEC3"], component: NUMBERS },
  NORMAL: { type: ["VEC3"], component: NUMBERS },
  TANGENT: { type: ["VEC3"], component: NUMBERS },
  TEXCOORD: { type: ["VEC2"], component: EITHER_WAY },
  COLOR: { type: ["VEC3", "VEC4"], component: EITHER_WAY },
};
/** What a movement moves, and the form of what it moves it by. */
const PATHS: Record<string, Form> = {
  translation: { type: ["VEC3"], component: NUMBERS },
  rotation: { type: ["VEC4"], component: EITHER_WAY },
  scale: { type: ["VEC3"], component: NUMBERS },
  weights: { type: ["SCALAR"], component: EITHER_WAY },
};
/** What an attribute says of a point, whichever set of it that is. */
const kindOf = (name: string): string => name.split("_", 1)[0] as string;
/** Which set of joints or of weights a name is of: it says one, as the number that is and nothing before it. */
const numbered = (name: string): string => /^[A-Z]+_(0|[1-9][0-9]*)$/.exec(name)?.[1] ?? unfit("One of its meshes has joints or weights and does not say which set of them.");

const BAD = "It is not structured as a glTF file.";
const isHeld = (value: unknown): value is Held => typeof value === "object" && value !== null && !Array.isArray(value);
const list = <Of>(value: Of[] | undefined): Of[] => (value === undefined ? [] : Array.isArray(value) ? value : unfit(BAD));
/** An object, where a file must have one. */
const held = (value: unknown): Held => (isHeld(value) ? value : unfit(BAD));
/** An object, or nothing. */
const perhaps = (value: unknown): Held | undefined => (value === undefined ? undefined : held(value));
/** The place of something among `length` of its kind. */
const within = (value: unknown, length: number, what: string): number => (count(value) < length ? (value as number) : unfit(`It refers to ${what} it does not contain.`));
const maybe = (value: unknown, length: number, what: string): number | undefined => (value === undefined ? undefined : within(value, length, what));
/** Where something begins, which is at the first byte unless it says otherwise. */
const start = (value: unknown): number => (value === undefined ? 0 : count(value));
/** A number within `low` and `high`, or nothing. */
function figure(value: unknown, low = Number.NEGATIVE_INFINITY, high = Number.POSITIVE_INFINITY): number | undefined {
  if (value === undefined) return undefined;
  return typeof value === "number" && Number.isFinite(value) && value >= low && value <= high ? value : unfit("It holds a number outside the range glTF allows.");
}
/** Exactly `length` numbers within `low` and `high`, or nothing. */
function figures(value: unknown, length: number, low?: number, high?: number): void {
  if (value === undefined) return;
  if (!Array.isArray(value) || value.length !== length) unfit(BAD);
  for (const one of value as unknown[]) if (figure(one, low, high) === undefined) unfit(BAD);
}
const among = (value: unknown, of: readonly unknown[]): void => void (value === undefined || of.includes(value) || unfit(BAD));
/** Words, or nothing. */
const worded = (value: unknown): void => void (value === undefined || typeof value === "string" || unfit(BAD));

/** Opens the container: its lengths agree with the file, each chunk begins and ends on a fourth byte, with one JSON chunk and at most one binary chunk. */
export function readGlb(bytes: Uint8Array): Glb {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (bytes.length < 20 || view.getUint32(0, true) !== 0x46546c67) unfit("It is not a glTF file.");
  if (view.getUint32(4, true) !== 2) unfit("It is not glTF 2.0.");
  if (view.getUint32(8, true) !== bytes.length) unfit("Its length is not what it says it is.");
  const chunk = (at: number, type: number, what: string) => {
    const length = view.getUint32(at, true);
    if (view.getUint32(at + 4, true) !== type) unfit(`It has no ${what} where one belongs.`);
    if (length % 4 !== 0) unfit("Its parts are not aligned to four bytes.");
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
    said = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(text);
  } catch {
    unfit("Its description is not text.");
  }
  let json: unknown;
  try {
    json = JSON.parse(said);
  } catch {
    unfit("Its description cannot be read.");
  }
  // Read once more for what the engine's reader lets by: how deep it goes, and a member an object says twice, of which the engine would keep the last and say nothing.
  const open: (Set<string> | undefined)[] = [];
  for (let at = 0, named = false; at < said.length; at++) {
    const unit = said.charCodeAt(at);
    if (unit === 34) {
      const from = at;
      for (at++; said.charCodeAt(at) !== 34; at++) if (said.charCodeAt(at) === 92) at++;
      const members = open.at(-1);
      // A string where a member's name goes is one: it is compared as it reads, whichever way it is written.
      if (members && !named) {
        const name = JSON.parse(said.slice(from, at + 1)) as string;
        if (members.has(name)) unfit("Its description has the same name twice.");
        members.add(name);
        named = true;
      }
    } else if (unit === 123 || unit === 91) {
      open.push(unit === 123 ? new Set() : undefined);
      named = false;
      if (open.length > JSON_DEPTH) unfit("Its description is nested too deep.");
    } else if (unit === 125 || unit === 93) {
      open.pop();
      named = true;
    } else if (unit === 44) named = false;
  }
  return { json: structure(json, bin?.length ?? 0), bin };
}

/** A texture a material names, and how it is laid. */
function textured(value: unknown, textures: number): void {
  const info = perhaps(value);
  if (!info) return;
  within(info.index, textures, "a texture");
  if (info.texCoord !== undefined) count(info.texCoord);
  figure(info.scale);
  figure(info.strength, 0, 1);
  const moved = perhaps(perhaps(info.extensions)?.KHR_texture_transform);
  figures(moved?.offset, 2);
  figures(moved?.scale, 2);
  figure(moved?.rotation);
  if (moved?.texCoord !== undefined) count(moved.texCoord);
}

/**
 * Holds a description to the form glTF 2.0 gives it: every member that is
 * read later is of its kind, and every index names something the file
 * holds. Only what passes is read as a `Gltf`.
 */
function structure(said: unknown, binary: number): Gltf {
  const json = held(said);
  if (held(json.asset).version !== "2.0") unfit("It is not glTF 2.0.");
  for (const names of [json.extensionsUsed, json.extensionsRequired]) for (const name of list(names as unknown[])) if (typeof name !== "string") unfit(BAD);
  const of = (name: string): Held[] => list(json[name] as unknown[]).map(held);
  const [buffers, views, accessors, images, samplers, textures, materials, meshes, nodes, skins, animations, scenes] = ["buffers", "bufferViews", "accessors", "images", "samplers", "textures", "materials", "meshes", "nodes", "skins", "animations", "scenes"].map(of) as [Held[], Held[], Held[], Held[], Held[], Held[], Held[], Held[], Held[], Held[], Held[], Held[]];

  if (buffers.length > 1 || buffers.some(({ uri }) => uri !== undefined)) unfit("It refers to data outside the file.");
  const declared = buffers[0] ? count(buffers[0].byteLength) : 0;
  if (declared > binary) unfit("Its binary part is shorter than it says.");
  for (const view of views) {
    if (count(view.buffer) !== 0 || buffers.length === 0) unfit("It refers to data outside the file.");
    if (plus(start(view.byteOffset), count(view.byteLength)) > declared) unfit("Its data reaches past its end.");
    if (view.byteStride !== undefined && (count(view.byteStride) < 4 || (view.byteStride as number) > 252 || (view.byteStride as number) % 4 !== 0)) unfit(BAD);
  }
  for (const accessor of accessors) {
    if (own(COMPONENT, accessor.componentType as number) === undefined || own(TYPE, accessor.type as string) === undefined) unfit("It holds data of a type glTF does not have.");
    count(accessor.count);
    start(accessor.byteOffset);
    maybe(accessor.bufferView, views.length, "data");
    among(accessor.normalized, [true, false]);
    const sparse = perhaps(accessor.sparse);
    if (!sparse) continue;
    const [indices, values] = [held(sparse.indices), held(sparse.values)];
    count(sparse.count);
    if (![5121, 5123, 5125].includes(indices.componentType as number)) unfit("It holds data of a type glTF does not have.");
    for (const part of [indices, values]) {
      within(part.bufferView, views.length, "data");
      start(part.byteOffset);
    }
  }
  const formed = (index: unknown, form: Form, what: string): Held => {
    const accessor = accessors[within(index, accessors.length, "data")] as Held;
    const isSaid = form.whole || accessor.componentType === FLOAT || accessor.normalized === true;
    return isSaid && form.type.includes(accessor.type as string) && form.component.includes(accessor.componentType as number) ? accessor : unfit(`It holds ${what} in a form glTF does not have.`);
  };

  for (const image of images) {
    if (image.uri !== undefined) unfit("One of its pictures is a link, not a picture.");
    within(image.bufferView, views.length, "a picture");
  }
  for (const sampler of samplers) for (const key of ["magFilter", "minFilter", "wrapS", "wrapT"]) if (sampler[key] !== undefined) count(sampler[key]);
  for (const texture of textures) {
    maybe(texture.source, images.length, "a picture");
    maybe(texture.sampler, samplers.length, "a way to lay a texture");
    maybe(perhaps(perhaps(texture.extensions)?.KHR_texture_basisu)?.source, images.length, "a picture");
  }
  for (const material of materials) {
    worded(material.name);
    const pbr = perhaps(material.pbrMetallicRoughness) ?? {};
    figures(pbr.baseColorFactor, 4, 0, 1);
    figure(pbr.metallicFactor, 0, 1);
    figure(pbr.roughnessFactor, 0, 1);
    figures(material.emissiveFactor, 3, 0, 1);
    figure(material.alphaCutoff, 0);
    among(material.alphaMode, ["OPAQUE", "MASK", "BLEND"]);
    among(material.doubleSided, [true, false]);
    const more = perhaps(material.extensions) ?? {};
    const [strength, ior, specular, clearcoat, sheen, transmission] = ["KHR_materials_emissive_strength", "KHR_materials_ior", "KHR_materials_specular", "KHR_materials_clearcoat", "KHR_materials_sheen", "KHR_materials_transmission"].map((name) => perhaps(more[name]) ?? {}) as [Held, Held, Held, Held, Held, Held];
    perhaps(more.KHR_materials_unlit);
    // A toon material is held to its own form where a file has one, whoever comes to draw by it.
    const toon = perhaps(more.VRMC_materials_mtoon) ?? {};
    for (const key of ["shadeColorFactor", "matcapFactor", "parametricRimColorFactor", "outlineColorFactor"]) figures(toon[key], 3, 0, 1);
    for (const key of ["shadingToonyFactor", "giEqualizationFactor", "rimLightingMixFactor", "outlineLightingMixFactor"]) figure(toon[key], 0, 1);
    for (const key of ["parametricRimFresnelPowerFactor", "outlineWidthFactor"]) figure(toon[key], 0);
    for (const key of ["shadingShiftFactor", "parametricRimLiftFactor", "uvAnimationScrollXSpeedFactor", "uvAnimationScrollYSpeedFactor", "uvAnimationRotationSpeedFactor"]) figure(toon[key]);
    figure(toon.renderQueueOffsetNumber, -9, 9);
    among(toon.outlineWidthMode, ["none", "worldCoordinates", "screenCoordinates"]);
    among(toon.transparentWithZWrite, [true, false]);
    for (const key of ["shadeMultiplyTexture", "shadingShiftTexture", "matcapTexture", "rimMultiplyTexture", "outlineWidthMultiplyTexture", "uvAnimationMaskTexture"]) textured(toon[key], textures.length);
    figure(strength.emissiveStrength, 0);
    // Nothing bends light less than a void does, which is 1, and 0 is the extension's own word for a surface that only reflects.
    if (ior.ior !== undefined && ior.ior !== 0 && (figure(ior.ior) as number) < 1) unfit("It holds a number outside the range glTF allows.");
    figure(specular.specularFactor, 0, 1);
    figures(specular.specularColorFactor, 3, 0);
    for (const key of ["clearcoatFactor", "clearcoatRoughnessFactor"]) figure(clearcoat[key], 0, 1);
    figures(sheen.sheenColorFactor, 3, 0, 1);
    figure(sheen.sheenRoughnessFactor, 0, 1);
    figure(transmission.transmissionFactor, 0, 1);
    for (const { info } of slots(material as GltfMaterial)) textured(info, textures.length);
  }

  /** How many shapes each mesh morphs between. */
  const shapes: number[] = [];
  for (const mesh of meshes) {
    const primitives = list(mesh.primitives as unknown[]).map(held);
    if (primitives.length === 0) unfit(BAD);
    for (const primitive of primitives) {
      const attributes = held(primitive.attributes);
      if (attributes.POSITION === undefined) unfit("One of its meshes has no positions.");
      const points = count(formed(attributes.POSITION, FORMS.POSITION as Form, "the points of a mesh").count);
      for (const [name, index] of Object.entries(attributes)) {
        // A name a file writes is looked up among the attributes there are, and among nothing every object has.
        const kind = kindOf(name);
        const form = own(FORMS, kind);
        const accessor = form ? formed(index, form, "what a mesh is made of") : (accessors[within(index, accessors.length, "data")] as Held);
        if (accessor.count !== points) unfit("One of its meshes has attributes of different lengths.");
        const beside = kind === "JOINTS" ? `WEIGHTS_${numbered(name)}` : kind === "WEIGHTS" ? `JOINTS_${numbered(name)}` : undefined;
        if (beside !== undefined && attributes[beside] === undefined) unfit("One of its meshes names its joints without their weights, or the weights without the joints.");
      }
      if (primitive.indices !== undefined) formed(primitive.indices, PLACES, "the order of a mesh's points");
      maybe(primitive.material, materials.length, "a material");
      among(primitive.mode, [0, 1, 2, 3, 4, 5, 6]);
      for (const target of list(primitive.targets as unknown[]).map(held)) {
        for (const [name, index] of Object.entries(target)) {
          const form = own(MOVED, kindOf(name));
          const accessor = form ? formed(index, form, "a shape of a mesh") : (accessors[within(index, accessors.length, "data")] as Held);
          if (accessor.count !== points) unfit("One of its meshes has attributes of different lengths.");
        }
      }
    }
    // All of them morph between as many shapes, or none does.
    const targets = list(primitives[0]?.targets as unknown[]).length;
    if (primitives.some((primitive) => list(primitive.targets as unknown[]).length !== targets)) unfit("The pieces of one of its meshes morph between different numbers of shapes.");
    if (mesh.weights !== undefined) figures(mesh.weights, targets);
    shapes.push(targets);
  }
  for (const node of nodes) {
    for (const child of list(node.children as unknown[])) within(child, nodes.length, "a part");
    const mesh = maybe(node.mesh, meshes.length, "a mesh");
    // What hangs on a skeleton is a mesh, and says of every point which joints hold it and how much.
    if (maybe(node.skin, skins.length, "a skeleton") !== undefined && (mesh === undefined || list((meshes[mesh] as Held).primitives as Held[]).some((primitive) => held(primitive.attributes).JOINTS_0 === undefined))) unfit("One of its parts uses a skeleton but names no joints.");
    figures(node.matrix, 16);
    figures(node.translation, 3);
    figures(node.rotation, 4, -1, 1);
    figures(node.scale, 3);
    if (node.weights !== undefined) figures(node.weights, mesh === undefined ? 0 : (shapes[mesh] as number));
    worded(node.name);
  }
  for (const skin of skins) {
    const joints = list(skin.joints as unknown[]);
    if (joints.length === 0) unfit(BAD);
    for (const joint of joints) within(joint, nodes.length, "a part");
    maybe(skin.skeleton, nodes.length, "a part");
    if (skin.inverseBindMatrices !== undefined && count(formed(skin.inverseBindMatrices, { type: ["MAT4"], component: NUMBERS }, "a skeleton's rest").count) < joints.length) unfit("One of its skeletons has fewer rest poses than joints.");
  }
  for (const animation of animations) {
    worded(animation.name);
    // A movement has courses, and things that follow them: one without either moves nothing, and is no movement.
    if (!Array.isArray(animation.channels) || !Array.isArray(animation.samplers) || animation.channels.length === 0 || animation.samplers.length === 0) unfit("One of its animations moves nothing.");
    const samplers = list(animation.samplers as unknown[]).map(held);
    for (const sampler of samplers) {
      formed(sampler.input, { type: ["SCALAR"], component: NUMBERS }, "the times of an animation");
      within(sampler.output, accessors.length, "data");
      among(sampler.interpolation, ["LINEAR", "STEP", "CUBICSPLINE"]);
    }
    for (const channel of list(animation.channels as unknown[]).map(held)) {
      const sampler = samplers[within(channel.sampler, samplers.length, "the sampler of an animation")] as Held;
      const target = held(channel.target);
      if (typeof target.path !== "string") unfit(BAD);
      const node = maybe(target.node, nodes.length, "a part");
      // One that names no node is of an extension there is none of, and moves nothing.
      if (node === undefined) continue;
      const form = own(PATHS, target.path) ?? unfit("One of its animations moves something glTF cannot animate.");
      const each = (sampler.interpolation === "CUBICSPLINE" ? 3 : 1) * (target.path === "weights" ? (shapes[(nodes[node] as Held).mesh as number] ?? 0) : 1);
      const output = formed(sampler.output, form, "an animation");
      if (output.count !== times(count((accessors[sampler.input as number] as Held).count), each)) unfit("One of its animations has a different number of times and values.");
    }
  }
  for (const scene of scenes) for (const node of list(scene.nodes as unknown[])) within(node, nodes.length, "a part");
  maybe(json.scene, scenes.length, "a scene");

  // What an avatar says of its parts names parts the file has.
  const more = perhaps(json.extensions) ?? {};
  const bones = perhaps(perhaps(perhaps(more.VRMC_vrm)?.humanoid)?.humanBones) ?? {};
  for (const bone of Object.values(bones)) within(held(bone).node, nodes.length, "a part");
  for (const bone of list(perhaps(perhaps(more.VRM)?.humanoid)?.humanBones as unknown[])) within(held(bone).node, nodes.length, "a part");
  const older = perhaps(perhaps(more.VRM)?.secondaryAnimation) ?? {};
  for (const group of list(older.boneGroups as unknown[])) for (const bone of list(held(group).bones as unknown[])) within(bone, nodes.length, "a part");
  for (const group of list(older.colliderGroups as unknown[])) {
    within(held(group).node, nodes.length, "a part");
    for (const collider of list(held(group).colliders as unknown[])) held(collider);
  }
  const spring = perhaps(more.VRMC_springBone) ?? {};
  for (const collider of list(spring.colliders as unknown[])) within(held(collider).node, nodes.length, "a part");
  for (const one of list(spring.springs as unknown[])) for (const joint of list(held(one).joints as unknown[])) within(held(joint).node, nodes.length, "a part");
  for (const node of nodes) {
    const constraint = perhaps(perhaps(perhaps(node.extensions)?.VRMC_node_constraint)?.constraint) ?? {};
    for (const kind of ["roll", "aim", "rotation"]) {
      const follows = perhaps(constraint[kind]);
      if (!follows) continue;
      within(follows.source, nodes.length, "a part");
      figure(follows.weight, 0, 1);
      if (kind === "roll") among(follows.rollAxis, ["X", "Y", "Z"]);
      if (kind === "aim") among(follows.aimAxis, ["PositiveX", "NegativeX", "PositiveY", "NegativeY", "PositiveZ", "NegativeZ"]);
    }
  }
  return json as Gltf;
}

/** The bytes a buffer view names, which lie inside the binary chunk. */
export function viewed({ json, bin }: Glb, index: number | undefined): Uint8Array {
  const view = list(json.bufferViews)[index ?? -1];
  if (!view) unfit("It refers to data it does not contain.");
  if (count(view.buffer) !== 0) unfit("It refers to data outside the file.");
  // A file with nothing beside its description may still name none of it.
  const held = bin ?? new Uint8Array();
  const [offset, length] = [count(view.byteOffset ?? 0), count(view.byteLength)];
  if (plus(offset, length) > held.length) unfit("Its data reaches past its end.");
  return held.subarray(offset, offset + length);
}

type Elements = Float32Array | Uint32Array | Uint16Array | Uint8Array | Int16Array | Int8Array;
const ARRAYS: Record<number, new (length: number) => Elements> = { 5120: Int8Array, 5121: Uint8Array, 5122: Int16Array, 5123: Uint16Array, 5125: Uint32Array, 5126: Float32Array };

function layout(glb: Glb, index: number): { accessor: GltfAccessor; width: number; size: number } {
  const accessor = list(glb.json.accessors)[index];
  if (!accessor) return unfit("It refers to data it does not contain.");
  const [width, size] = [own(COMPONENT, accessor.componentType), own(TYPE, accessor.type)];
  if (width === undefined || size === undefined) return unfit("It holds data of a type glTF does not have.");
  return { accessor, width, size };
}

/** What an accessor takes in memory, each element beside the last. */
function memory(glb: Glb, index: number): number {
  const { accessor, width } = layout(glb, index);
  return times(count(accessor.count), elementBytes(accessor.type, width));
}

/** Holds an accessor to its view and the binary chunk. */
function bounded(glb: Glb, index: number): void {
  const { accessor, width } = layout(glb, index);
  const each = elementBytes(accessor.type, width);
  const elements = count(accessor.count);
  if (elements > MOST.elements) unfit("It holds a list longer than 3,000,000.");
  // A list of none names no byte, wherever it says that it begins.
  if (accessor.bufferView !== undefined) {
    const data = viewed(glb, accessor.bufferView);
    const stride = count(list(glb.json.bufferViews)[accessor.bufferView]?.byteStride ?? 0) || each;
    if (stride < each) unfit(BAD);
    if (elements > 0 && plus(count(accessor.byteOffset ?? 0), times(elements - 1, stride), each) > data.length) unfit("Its data reaches past its end.");
  }
  if (accessor.sparse) {
    const { count: some, indices, values } = accessor.sparse;
    const narrow = own(COMPONENT, indices?.componentType);
    if (narrow === undefined || count(some) > elements || !values) unfit("It holds data of a type glTF does not have.");
    if (some === 0) return;
    if (plus(count(indices.byteOffset ?? 0), times(some, narrow as number)) > viewed(glb, indices.bufferView).length) unfit("Its data reaches past its end.");
    if (plus(count(values.byteOffset ?? 0), times(some, each)) > viewed(glb, values.bufferView).length) unfit("Its data reaches past its end.");
  }
}

/** The places a sparse list replaces. Its span has already been checked. */
function sparseIndex(glb: Glb, indices: NonNullable<GltfAccessor["sparse"]>["indices"]): (nth: number) => number {
  const data = viewed(glb, indices.bufferView);
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const from = indices.byteOffset ?? 0;
  if (indices.componentType === 5121) return (nth) => view.getUint8(from + nth);
  if (indices.componentType === 5123) return (nth) => view.getUint16(from + 2 * nth, true);
  return (nth) => view.getUint32(from + 4 * nth, true);
}

/** An accessor's elements, packed one after the other, and whether each number is a share of the most it can be: a fraction is itself, whatever is said of it. Only what `inspectGlb` has bounded is read. */
export function elements(glb: Glb, index: number): { array: Elements; size: number; normalized: boolean } {
  const { accessor, width, size } = layout(glb, index);
  const Made = ARRAYS[accessor.componentType] as new (length: number) => Elements;
  const array = new Made(accessor.count * size);
  const component = accessor.componentType;
  const read = (data: Uint8Array, from: number, stride: number, at: (nth: number) => number, some: number) => {
    const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
    for (let nth = 0; nth < some; nth++) {
      const target = at(nth) * size;
      for (let part = 0; part < size; part++) {
        const where = from + nth * stride + part * width;
        array[target + part] = component === 5126 ? view.getFloat32(where, true) : component === 5125 ? view.getUint32(where, true) : component === 5123 ? view.getUint16(where, true) : component === 5122 ? view.getInt16(where, true) : component === 5121 ? view.getUint8(where) : view.getInt8(where);
      }
    }
  };
  if (accessor.bufferView !== undefined) {
    const stride = glb.json.bufferViews?.[accessor.bufferView]?.byteStride || width * size;
    read(viewed(glb, accessor.bufferView), accessor.byteOffset ?? 0, stride, (nth) => nth, accessor.count);
  }
  if (accessor.sparse) {
    const { count: some, indices, values } = accessor.sparse;
    read(viewed(glb, values.bufferView), values.byteOffset ?? 0, width * size, sparseIndex(glb, indices), some);
  }
  return { array, size, normalized: accessor.normalized === true && component !== FLOAT };
}

/** How many triangles a primitive draws. */
export function trianglesOf(glb: Glb, primitive: GltfPrimitive): number {
  const drawn = drawnPoints(glb, primitive);
  const mode = primitive.mode ?? 4;
  return mode === 4 ? Math.floor(drawn / 3) : mode === 5 || mode === 6 ? Math.max(0, drawn - 2) : 0;
}

function drawnPoints(glb: Glb, primitive: GltfPrimitive): number {
  return count(list(glb.json.accessors)[primitive.indices ?? primitive.attributes.POSITION ?? -1]?.count ?? 0);
}

/** Every texture a material names, and whether it is a colour's. */
function slots(material: GltfMaterial): { info: GltfTextureInfo | undefined; colour: boolean }[] {
  const pbr = material.pbrMetallicRoughness ?? {};
  const more = (material.extensions ?? {}) as Record<string, Record<string, GltfTextureInfo | undefined> | undefined>;
  const [specular, clearcoat, sheen, transmission] = [more.KHR_materials_specular, more.KHR_materials_clearcoat, more.KHR_materials_sheen, more.KHR_materials_transmission];
  const colours = [pbr.baseColorTexture, material.emissiveTexture, specular?.specularColorTexture, sheen?.sheenColorTexture];
  const others = [pbr.metallicRoughnessTexture, material.normalTexture, material.occlusionTexture, specular?.specularTexture, clearcoat?.clearcoatTexture, clearcoat?.clearcoatRoughnessTexture, clearcoat?.clearcoatNormalTexture, sheen?.sheenRoughnessTexture, transmission?.transmissionTexture];
  return [...colours.map((info) => ({ info, colour: true })), ...others.map((info) => ({ info, colour: false }))];
}

/** The set of texture places a texture is laid by, as the material that names it says. */
export const setOf = (info: GltfTextureInfo): number => (perhaps(info.extensions?.KHR_texture_transform)?.texCoord as number | undefined) ?? info.texCoord ?? 0;
/** Whether a renderer lays a texture by the set `info` says. */
export const isLaid = (info: GltfTextureInfo): boolean => own(ATTRIBUTES, `TEXCOORD_${setOf(info)}`) !== undefined;

type GltfTexture = NonNullable<Gltf["textures"]>[number];

/** Which picture of its file a texture shows: its KTX2 one, where it has one. */
export function pictureOf(texture: GltfTexture): number {
  const basis = perhaps(texture.extensions?.KHR_texture_basisu)?.source;
  return typeof basis === "number" ? basis : (texture.source ?? -1);
}

const WRAPS = [10497, 33071, 33648] as const;
const MAGNIFIES = [9729, 9728] as const;
const MINIFIES = [9987, 9728, 9729, 9984, 9985, 9986] as const;
/** How a texture is read, by glTF's own numbers. What a file does not say, or says in no number of glTF's, is the first of each. */
export interface Sampler {
  wrapS: (typeof WRAPS)[number];
  wrapT: (typeof WRAPS)[number];
  magFilter: (typeof MAGNIFIES)[number];
  minFilter: (typeof MINIFIES)[number];
}
export function samplerOf(json: Gltf, texture: GltfTexture): Sampler {
  const said = json.samplers?.[texture.sampler ?? -1] ?? {};
  const one = <Of extends number>(of: readonly [Of, ...Of[]], is: number | undefined): Of => of.find((known) => known === is) ?? of[0];
  return { wrapS: one(WRAPS, said.wrapS), wrapT: one(WRAPS, said.wrapT), magFilter: one(MAGNIFIES, said.magFilter), minFilter: one(MINIFIES, said.minFilter) };
}

/** How many times each of `pictures` is put on the graphics card: the renderer makes one texture there for each way of reading one, and each colour space it is read in. */
function uploads(json: Gltf, pictures: readonly Picture[]): Drawn[] {
  const ways = pictures.map(() => new Set<string>());
  for (const material of json.materials ?? []) {
    // One that nothing lights is drawn by its colour alone, which is the first.
    for (const { info, colour } of material.extensions?.KHR_materials_unlit ? slots(material).slice(0, 1) : slots(material)) {
      const texture = json.textures?.[info?.index ?? -1];
      const shown = texture && pictures[pictureOf(texture)];
      if (info && isLaid(info) && shown) ways[pictures.indexOf(shown)]?.add([...Object.values(samplerOf(json, texture)), colour && isSrgb(shown)].join());
    }
  }
  return pictures.map((shown, nth) => ({ ...shown, uploads: Math.max(1, ways[nth]?.size ?? 0) }));
}

/** A picture's kind and size, from its own first bytes. */
function pictured(bytes: Uint8Array): Pick<Picture, "media" | "width" | "height"> {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const tag = (at: number, text: string) => bytes.length >= at + text.length && [...text].every((letter, nth) => bytes[at + nth] === letter.charCodeAt(0));
  // Its first chunk, which is a header of 13 bytes and ends with a checksum.
  if (tag(0, "\x89PNG\r\n\x1a\n\0\0\0\rIHDR") && bytes.length >= 33) return { media: "png", width: view.getUint32(16), height: view.getUint32(20) };
  if (tag(0, "\xff\xd8")) {
    for (let at = 2; bytes[at] === 0xff; ) {
      // Any number of the same may come before a marker.
      while (bytes[at] === 0xff) at++;
      const marker = bytes[at++] ?? 0;
      // A stuffed byte, a restart, another start or end, or pixels before any frame said how large it is.
      if (marker <= 0x01 || (marker >= 0xd0 && marker <= 0xda) || at + 2 > bytes.length) break;
      const length = view.getUint16(at);
      if (length < 2 || at + length > bytes.length) break;
      if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
        if (length < 7) break;
        return { media: "jpeg", height: view.getUint16(at + 3), width: view.getUint16(at + 5) };
      }
      at += length;
    }
    return unfit("One of its pictures does not say its size.");
  }
  if (tag(0, "RIFF") && tag(8, "WEBP") && bytes.length >= 20) {
    const [whole, size] = [view.getUint32(4, true), view.getUint32(16, true)];
    // The first chunk of it, all of which is in the file.
    const holds = (least: number) => size >= least && 20 + size <= 8 + whole && 8 + whole <= bytes.length;
    const three = (at: number) => view.getUint16(at, true) + ((bytes[at + 2] as number) << 16) + 1;
    // A frame that stands by itself, and is no change to another.
    if (tag(12, "VP8 ") && holds(10) && (view.getUint8(20) & 1) === 0 && tag(23, "\x9d\x01\x2a")) return { media: "webp", width: view.getUint16(26, true) & 0x3fff, height: view.getUint16(28, true) & 0x3fff };
    if (tag(12, "VP8L") && holds(5) && view.getUint8(20) === 0x2f) {
      const packed = view.getUint32(21, true);
      return { media: "webp", width: (packed & 0x3fff) + 1, height: ((packed >> 14) & 0x3fff) + 1 };
    }
    if (tag(12, "VP8X") && holds(10)) return { media: "webp", width: three(24), height: three(27) };
  }
  return unfit("One of its pictures is in a format that is not drawn here.");
}

/** A picture as this screen would hold it: sized by its header, scaled where a hand must, and charged. */
export function picture(bytes: Uint8Array, budget: PreflightBudget, block: BlockBytes, most = 4096): Picture {
  if (isKtx2(bytes)) {
    const ktx2 = readKtx2(bytes, most);
    // A hand draws from the first level that fits it, where the texture has one.
    const level = Math.max(0, Math.ceil(Math.log2(Math.max(ktx2.width, ktx2.height) / budget.texture_edge)));
    if (level >= ktx2.blocks.length) unfit(`Its texture is larger than ${budget.texture_edge} pixels an edge, and holds no smaller copy.`);
    const takes = blockFrom(ktx2, level, block);
    return { media: "ktx2", bytes, width: ktx2.width, height: ktx2.height, shrink: 2 ** level, ktx2: { ...ktx2, from: level, block: takes }, charge: ktx2Bytes(ktx2, takes, level) };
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

/** What of a shape a screen draws by, and what one point of either takes there: a texel of four numbers. */
const OF_SHAPES = ["POSITION", "NORMAL"] as const;
const TEXEL_BYTES = 16;

/** What the shapes a primitive morphs to are laid out by on a screen: what they look along where one says that, and where they go where one says either, for a graphics card draws no shape without places. */
export const laidBy = (targets: NonNullable<GltfPrimitive["targets"]>) => OF_SHAPES.filter((name) => targets.some((target) => target[name] !== undefined || (name === "POSITION" && target.NORMAL !== undefined)));

/** What the triangles of a strip or a fan take once they are written out: three places each, in numbers as wide as its points need. */
function writtenBytes(glb: Glb, primitive: GltfPrimitive): number {
  if (primitive.mode !== 5 && primitive.mode !== 6) return 0;
  const points = count(list(glb.json.accessors)[primitive.attributes.POSITION as number]?.count ?? 0);
  return times(trianglesOf(glb, primitive), 3, points > 65_535 ? 4 : 2);
}

/**
 * What a desk holds of the geometry of a file, counted as its home counts it
 * (`ModelFacts.geometry_bytes`), and what every screen holds the file to.
 * `uploadBytes` is never more, but for the rows a graphics card fills up.
 *
 * Each accessor counts once, `count` times the size of its element, however
 * many parts of the file name it and whether or not one does. What only
 * shapes name does not count by itself: the shapes a primitive morphs to are
 * laid out for it alone, whichever share an accessor, a texel for each point
 * in each. The order a strip or a fan is written out to counts beside the one
 * its file has.
 */
export function geometryBytes(glb: Glb): number {
  const { json } = glb;
  const accessors = list(json.accessors);
  const [ofShapes, ofOthers] = [new Set<number>(), new Set<number>()];
  const adds = (among: Set<number>, index: unknown) => void (typeof index === "number" && Number.isSafeInteger(index) && index >= 0 && index < accessors.length && among.add(index));
  const made: number[] = [];
  for (const primitive of list(json.meshes).flatMap((mesh) => list(mesh.primitives))) {
    for (const index of [...Object.values(primitive.attributes), primitive.indices]) adds(ofOthers, index);
    const targets = list(primitive.targets);
    for (const target of targets) for (const name of OF_SHAPES) adds(ofShapes, target[name]);
    made.push(times(laidBy(targets).length, TEXEL_BYTES, targets.length, count(accessors[primitive.attributes.POSITION as number]?.count ?? 0)), writtenBytes(glb, primitive));
  }
  for (const skin of list(json.skins)) adds(ofOthers, skin.inverseBindMatrices);
  for (const sampler of list(json.animations).flatMap((animation) => list(animation.samplers))) for (const index of [sampler.input, sampler.output]) adds(ofOthers, index);
  const once = [...accessors.keys()].filter((index) => !ofShapes.has(index) || ofOthers.has(index));
  return plus(...once.map((index) => memory(glb, index)), ...made);
}

/**
 * What a screen puts on its graphics card of a file's geometry, counted from
 * its header as `buildModel` makes it: one buffer for each accessor a part
 * is drawn by, whichever parts name it; the triangles of a strip or a fan
 * written out, three points each, in place of the order the file has; and
 * the shapes each primitive morphs to, with places of zeros where they turn
 * its normals alone. Those go there as one texture, a layer for each shape
 * and a texel for each place or direction in it: a layer that is longer than
 * `edge`, the longest edge of a texture there, is as many rows of that
 * length as it takes, the last filled up. No home knows that edge, and a home
 * counts what nothing is drawn by, so this is another figure than
 * `geometryBytes`: a ledger is charged it, and no file is refused for it.
 */
export function uploadBytes(glb: Glb, edge: number): number {
  const accessors = list(glb.json.accessors);
  const buffers = new Set<number>();
  const made: number[] = [];
  for (const primitive of list(glb.json.meshes).flatMap((mesh) => list(mesh.primitives))) {
    for (const [name, index] of Object.entries(primitive.attributes)) if (own(ATTRIBUTES, name) !== undefined) buffers.add(index);
    const points = count(accessors[primitive.attributes.POSITION as number]?.count ?? 0);
    const mode = primitive.mode ?? 4;
    if (mode === 5 || mode === 6) made.push(writtenBytes(glb, primitive));
    else if (primitive.indices !== undefined) buffers.add(primitive.indices);
    const targets = list(primitive.targets);
    const texels = times(laidBy(targets).length, points);
    made.push(times(texels > edge ? times(Math.ceil(texels / edge), edge) : texels, TEXEL_BYTES, targets.length));
  }
  // A buffer is made of an accessor's numbers one beside the other, without what fills a matrix's columns up.
  const packed = (index: number) => {
    const { accessor, width, size } = layout(glb, index);
    return times(count(accessor.count), size, width);
  };
  return plus(...[...buffers].map(packed), ...made);
}

/**
 * The nodes of a file as the tree they are: what each does to what is under
 * it, with all above it after that, and how many there are from each down,
 * itself among them. A node under two others, or under itself, is refused.
 */
function tree(nodes: readonly GltfNode[]): { placed: Placing[]; below: number[] } {
  const TREE = "Its parts are not a tree.";
  const above = new Map<number, number>();
  nodes.forEach((node, index) => {
    for (const child of list(node.children)) {
      if (above.has(child)) unfit(TREE);
      above.set(child, index);
    }
  });
  // From the roots down, each after the one it is under. What goes round in a ring is under no root, and is not reached.
  const order = [...nodes.keys()].filter((index) => !above.has(index));
  const placed: Placing[] = nodes.map(() => NOWHERE);
  for (let next = 0; next < order.length; next++) {
    const index = order[next] as number;
    const node = nodes[index] as GltfNode;
    const own = node.matrix ? ofMatrix(node.matrix) : ofSteps((node.translation ?? [0, 0, 0]) as unknown as Triple, (node.rotation ?? [0, 0, 0, 1]) as unknown as [number, number, number, number], (node.scale ?? [1, 1, 1]) as unknown as Triple);
    const over = above.get(index);
    placed[index] = after(over === undefined ? NOWHERE : (placed[over] as Placing), own);
    order.push(...list(node.children));
  }
  if (order.length !== nodes.length) unfit(TREE);
  const below = nodes.map(() => 1);
  for (const index of order.toReversed()) {
    const over = above.get(index);
    if (over !== undefined) below[over] = (below[over] as number) + (below[index] as number);
  }
  return { placed, below };
}

/** The greatest place each list names in another, or -1 of one that is empty: each is read once, whoever names it. */
function greatestOf(glb: Glb): (index: number) => number {
  const read = new Map<number, number>();
  return (index) => {
    let last = read.get(index);
    if (last === undefined) {
      last = -1;
      for (const place of elements(glb, index).array) last = Math.max(last, place);
      read.set(index, last);
    }
    return last;
  };
}

/** The exact corners of the morphed points placed by each node or held by its joints. */
function corners(glb: Glb, placed: readonly Placing[], greatest: (index: number) => number): Corners {
  const { json } = glb;
  const [meshes, skins] = [list(json.meshes), list(json.skins)];
  const found = new Corners();
  const shapes = new Map<string, Float64Array[]>();
  const jointPlaces = new Map<number, readonly Placing[]>();
  const jointsOf = (index: number) => {
    let joints = jointPlaces.get(index);
    if (!joints) {
      const skin = skins[index] as NonNullable<Gltf["skins"]>[number];
      const inverses = skin.inverseBindMatrices === undefined ? undefined : elements(glb, skin.inverseBindMatrices).array;
      joints = skin.joints.map((joint, nth) => after(placed[joint] as Placing, inverses ? ofMatrix(inverses, nth * 16) : NOWHERE));
      jointPlaces.set(index, joints);
    }
    return joints;
  };
  let morphWork = 0;
  const charge = (points: number, shapes: number) => {
    morphWork = plus(morphWork, times(points, shapes));
    if (morphWork > MAX_MORPH_WORK) unfit(`Its starting shapes take more than ${MAX_MORPH_WORK.toLocaleString("en")} point adjustments.`);
  };
  for (const [index, node] of list(json.nodes).entries()) {
    if (node.mesh === undefined) continue;
    const mesh = meshes[node.mesh] as NonNullable<Gltf["meshes"]>[number];
    const weights = node.weights ?? mesh.weights ?? [];
    const last = weights.findLastIndex((weight) => weight !== 0);
    const key = `${node.mesh}:${weights.slice(0, last + 1).join(",")}`;
    let shape = shapes.get(key);
    if (!shape) {
      shape = mesh.primitives.map((primitive) => morphed(glb, primitive, weights, charge));
      shapes.set(key, shape);
    }
    if (node.skin === undefined) {
      const by = placed[index] as Placing;
      for (const points of shape) {
        for (let at = 0; at < points.length; at += 3) found.take(place(by, triple(points, at)));
      }
    } else {
      const joints = jointsOf(node.skin);
      // Every set of joints is the skeleton's, though what is drawn hangs by the first alone.
      for (const { attributes } of mesh.primitives) for (const [name, index] of Object.entries(attributes)) if (kindOf(name) === "JOINTS" && greatest(index) >= joints.length) unfit("One of its meshes uses a joint its skeleton does not have.");
      for (const [nth, points] of shape.entries()) hang(glb, mesh.primitives[nth] as GltfPrimitive, points, joints, found);
    }
  }
  return found;
}

const triple = (array: ArrayLike<number>, at: number): Triple => [array[at] as number, array[at + 1] as number, array[at + 2] as number];

function morphed(glb: Glb, primitive: GltfPrimitive, weights: readonly number[], charge: (points: number, shapes: number) => void): Float64Array {
  const position = primitive.attributes.POSITION as number;
  const count = (glb.json.accessors?.[position] as GltfAccessor).count;
  const active = list(primitive.targets).flatMap((target, nth) => (target.POSITION !== undefined && nth < weights.length && weights[nth] !== 0 ? [[target.POSITION, weights[nth] as number] as const] : []));
  charge(count, active.length);
  const points = Float64Array.from(elements(glb, position).array);
  for (const [index, weight] of active) {
    const shape = elements(glb, index).array;
    for (let at = 0; at < points.length; at++) points[at] = (points[at] as number) + (shape[at] as number) * weight;
  }
  return points;
}

function hang(glb: Glb, primitive: GltfPrimitive, points: Float64Array, joints: readonly Placing[], found: Corners): void {
  const by = elements(glb, primitive.attributes.JOINTS_0 as number).array;
  const much = elements(glb, primitive.attributes.WEIGHTS_0 as number);
  const share = much.normalized ? 2 ** (8 * much.array.BYTES_PER_ELEMENT) - 1 : 1;
  for (let nth = 0; nth * 3 < points.length; nth++) {
    const at = triple(points, nth * 3);
    let held: Triple = [0, 0, 0];
    for (let which = 0; which < 4; which++) {
      const index = nth * 4 + which;
      const joint = joints[by[index] as number] as Placing;
      held = moved(held, scaled(place(joint, at), (much.array[index] as number) / share));
    }
    found.take(held);
  }
}

/**
 * Reads a model file's header and holds it to `budget`: the container, the
 * form of everything in it, the extensions it requires, its counts, every
 * accessor inside its view, a node graph that is a tree, every index and
 * position, and what its geometry and pictures take once they are drawn, on
 * a graphics card that takes `block` bytes for a block of a texture and
 * textures of up to `edge` texels an edge. Nothing is uploaded or decoded for
 * it.
 */
export function inspectGlb(bytes: Uint8Array, budget: PreflightBudget, block: BlockBytes, edge: number): Checked<Inspected> {
  return checked(() => {
    if (bytes.length > budget.asset_bytes) unfit("It is larger than a canvas allows.");
    const glb = readGlb(bytes);
    const { json } = glb;

    for (const needed of list(json.extensionsRequired)) {
      if (PACKED.includes(needed)) unfit(`It needs ${needed}: packed geometry is not drawn here.`);
      if (!EXTENSIONS.includes(needed)) unfit(`It needs ${String(needed)}, which is not drawn here.`);
    }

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
    over(animations.length, budget.movements, "animations");
    over(plus(...animations.map(({ channels }) => list(channels).length)), MOST.channels, "moving properties");
    over(plus(...animations.flatMap(({ samplers }) => list(samplers).map(({ input }) => count(accessors[input]?.count ?? 0)))), MOST.keyframes, "keyframes");
    for (const skin of skins) over(list(skin.joints).length, budget.joints, "joints in one skeleton");
    for (const primitive of primitives) over(list(primitive.targets).length, budget.morph_targets, "shapes of one mesh");
    // An avatar's springs are counted in whichever of its two forms a file writes them.
    const spring = isHeld(json.extensions?.VRMC_springBone) ? json.extensions.VRMC_springBone : {};
    const older = isHeld(json.extensions?.VRM) && isHeld(json.extensions.VRM.secondaryAnimation) ? json.extensions.VRM.secondaryAnimation : {};
    // The newer form lists every joint of a spring. The older names where each chain begins, and all that hangs from there swings with it.
    const { placed, below } = tree(nodes);
    const springs = [...list(spring.springs as { joints?: unknown[] }[] | undefined).map(({ joints }) => list(joints).length), ...list(older.boneGroups as { bones?: number[] }[] | undefined).map(({ bones }) => plus(...list(bones).map((bone) => below[bone] ?? 0)))];
    over(springs.length, MOST.springs, "springs");
    over(plus(...springs), MOST.spring_joints, "spring joints");
    over(plus(list(spring.colliders as unknown[] | undefined).length, ...list(older.colliderGroups as { colliders?: unknown[] }[] | undefined).map(({ colliders }) => list(colliders).length)), MOST.colliders, "colliders");

    for (const index of accessors.keys()) bounded(glb, index);

    const points = meshes.map((mesh) => plus(...mesh.primitives.map((primitive) => (accessors[primitive.attributes.POSITION as number] as GltfAccessor).count)));
    const drawCost = meshes.map((mesh) => mesh.primitives.reduce<[number, number, number]>(([triangles, points, lines], primitive) => {
      const mode = primitive.mode ?? 4;
      if (mode === 0) return [triangles, plus(points, drawnPoints(glb, primitive)), lines];
      if (mode < 4) return [triangles, points, plus(lines, drawnPoints(glb, primitive))];
      return [plus(triangles, times(2, trianglesOf(glb, primitive))), points, lines];
    }, [0, 0, 0]));
    const instances = nodes.flatMap((node) => (node.mesh === undefined ? [] : [node.mesh]));
    // What a screen holds, or what it draws where that is more: a mesh is held once whether or not a part draws it, and drawn by each that does.
    const vertices = Math.max(plus(...instances.map((mesh) => points[mesh] as number)), plus(...points));
    const [triangles, dots, lines] = instances.reduce<[number, number, number]>(([triangles, dots, lines], mesh) => {
      const [moreTriangles, moreDots, moreLines] = drawCost[mesh] as [number, number, number];
      return [plus(triangles, moreTriangles), plus(dots, moreDots), plus(lines, moreLines)];
    }, [0, 0, 0]);
    const drawn = plus(triangles, dots, lines);
    const [geometry_bytes, upload_bytes] = [geometryBytes(glb), uploadBytes(glb, edge)];
    if (vertices > budget.asset_vertices) unfit(`It has ${vertices.toLocaleString("en")} vertices. Reduce them to ${budget.asset_vertices.toLocaleString("en")} or fewer.`);
    if (drawn > budget.asset_drawn) {
      const kind = dots === 0 && lines === 0 ? "triangles" : triangles === 0 && lines === 0 ? "points" : triangles === 0 && dots === 0 ? "line indices" : undefined;
      unfit(drawLimit(budget.asset_drawn, "model", kind));
    }
    if (geometry_bytes > budget.asset_geometry_bytes) unfit("Its shape takes more memory than this screen gives one model.");

    // Only after the memory check are the lists read. Each index list's maximum is shared by every primitive that uses it.
    const positions = new Set(primitives.map((primitive) => primitive.attributes.POSITION));
    for (const [index, accessor] of accessors.entries()) {
      if (accessor.sparse) {
        const at = sparseIndex(glb, accessor.sparse.indices);
        let last = -1;
        for (let nth = 0; nth < accessor.sparse.count; nth++) {
          const index = at(nth);
          if (index >= accessor.count) unfit("It refers to a vertex it does not contain.");
          if (index <= last) unfit("Its sparse indices are out of order.");
          last = index;
        }
      }
      if (accessor.componentType === FLOAT && !elements(glb, index).array.every(Number.isFinite)) unfit(positions.has(index) ? "One of its points has no finite position." : "It holds a number that is not finite.");
    }
    const greatest = greatestOf(glb);
    for (const primitive of primitives) {
      if (primitive.indices === undefined) continue;
      const points = (accessors[primitive.attributes.POSITION as number] as GltfAccessor).count;
      const width = COMPONENT[(accessors[primitive.indices] as GltfAccessor).componentType] as number;
      if (greatest(primitive.indices) >= Math.min(points, 2 ** (8 * width) - 1)) unfit("It refers to a point it does not contain.");
    }

    const { low, high } = corners(glb, placed, greatest).micrometres();

    const pictures = uploads(json, list(json.images).map((image) => picture(viewed(glb, image.bufferView), budget, block)));
    for (const texture of list(json.textures)) {
      const basis = perhaps(texture.extensions?.KHR_texture_basisu)?.source as number | undefined;
      if (basis !== undefined && pictures[basis]?.media !== "ktx2") unfit("One of its textures says that a picture is KTX2, which it is not.");
    }
    const texture_bytes = plus(...pictures.map(({ charge, uploads }) => times(charge, uploads)));
    if (texture_bytes > budget.asset_texture_bytes) unfit("Its pictures take more memory than this screen gives one model.");
    const max_texture_edge = Math.max(0, ...pictures.map(({ width, height }) => Math.max(width, height)));
    return { ...glb, drawn, vertices, geometry_bytes, upload_bytes, texture_bytes, max_texture_edge, low, high, pictures, tags: readTags(json, (primitive) => trianglesOf(glb, primitive)) };
  });
}
