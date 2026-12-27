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
const FLOAT = 5126;
/** What a renderer makes of a file's attributes: each by the name it is drawn under, and the form it has to have. */
export const ATTRIBUTES: Record<string, { as: string; type: string[]; component: number[] }> = {
  POSITION: { as: "position", type: ["VEC3"], component: [FLOAT] },
  NORMAL: { as: "normal", type: ["VEC3"], component: [FLOAT] },
  TANGENT: { as: "tangent", type: ["VEC4"], component: [FLOAT] },
  TEXCOORD_0: { as: "uv", type: ["VEC2"], component: [FLOAT, 5121, 5123] },
  TEXCOORD_1: { as: "uv1", type: ["VEC2"], component: [FLOAT, 5121, 5123] },
  COLOR_0: { as: "color", type: ["VEC3", "VEC4"], component: [FLOAT, 5121, 5123] },
  JOINTS_0: { as: "skinIndex", type: ["VEC4"], component: [5121, 5123] },
  WEIGHTS_0: { as: "skinWeight", type: ["VEC4"], component: [FLOAT, 5121, 5123] },
};
/** What a movement moves, and the form of what it moves it by. */
const PATHS: Record<string, string> = { translation: "VEC3", rotation: "VEC4", scale: "VEC3", weights: "SCALAR" };

const BAD = "It is not put together as a glTF file is.";
const isHeld = (value: unknown): value is Held => typeof value === "object" && value !== null && !Array.isArray(value);
const list = <Of>(value: Of[] | undefined): Of[] => (value === undefined ? [] : Array.isArray(value) ? value : unfit(BAD));
/** An object, where a file must have one. */
const held = (value: unknown): Held => (isHeld(value) ? value : unfit(BAD));
/** An object, or nothing. */
const perhaps = (value: unknown): Held | undefined => (value === undefined ? undefined : held(value));
/** The place of something among `length` of its kind. */
const within = (value: unknown, length: number, what: string): number => (count(value) < length ? (value as number) : unfit(`It names ${what} it does not hold.`));
const maybe = (value: unknown, length: number, what: string): number | undefined => (value === undefined ? undefined : within(value, length, what));
/** A number within `low` and `high`, or nothing. */
function figure(value: unknown, low = Number.NEGATIVE_INFINITY, high = Number.POSITIVE_INFINITY): number | undefined {
  if (value === undefined) return undefined;
  return typeof value === "number" && Number.isFinite(value) && value >= low && value <= high ? value : unfit("It holds a figure outside what glTF gives it.");
}
/** Exactly `length` numbers within `low` and `high`, or nothing. */
function figures(value: unknown, length: number, low?: number, high?: number): void {
  if (value === undefined) return;
  if (!Array.isArray(value) || value.length !== length) unfit(BAD);
  for (const one of value as unknown[]) if (figure(one, low, high) === undefined) unfit(BAD);
}
const among = (value: unknown, of: readonly unknown[]): void => void (value === undefined || of.includes(value) || unfit(BAD));

/** Opens the container: its lengths agree with the file, each chunk begins and ends on a fourth byte, with one JSON chunk and at most one binary chunk. */
export function readGlb(bytes: Uint8Array): Glb {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (bytes.length < 20 || view.getUint32(0, true) !== 0x46546c67) unfit("It is not a glTF file.");
  if (view.getUint32(4, true) !== 2) unfit("It is not glTF 2.0.");
  if (view.getUint32(8, true) !== bytes.length) unfit("Its length is not what it says it is.");
  const chunk = (at: number, type: number, what: string) => {
    const length = view.getUint32(at, true);
    if (view.getUint32(at + 4, true) !== type) unfit(`It has no ${what} where one belongs.`);
    if (length % 4 !== 0) unfit("Its parts do not end on a fourth byte.");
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
  return { json: structure(json, bin?.length ?? 0), bin };
}

/** A texture a material names, and how it is laid. */
function textured(value: unknown, textures: number): void {
  const info = perhaps(value);
  if (!info) return;
  within(info.index, textures, "a texture");
  maybe(info.texCoord, 8, "a set of texture places");
  figure(info.scale);
  figure(info.strength, 0, 1);
  const moved = perhaps(perhaps(info.extensions)?.KHR_texture_transform);
  figures(moved?.offset, 2);
  figures(moved?.scale, 2);
  figure(moved?.rotation);
  maybe(moved?.texCoord, 8, "a set of texture places");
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

  if (buffers.length > 1 || buffers.some(({ uri }) => uri !== undefined)) unfit("It names data outside itself.");
  const declared = buffers[0] ? count(buffers[0].byteLength) : 0;
  if (declared > binary) unfit("Its binary part is shorter than it says.");
  for (const view of views) {
    if (count(view.buffer) !== 0 || buffers.length === 0) unfit("It names data outside itself.");
    if (plus(count(view.byteOffset ?? 0), count(view.byteLength)) > declared) unfit("Its data reaches past its end.");
    if (view.byteStride !== undefined && (count(view.byteStride) < 4 || (view.byteStride as number) > 252 || (view.byteStride as number) % 4 !== 0)) unfit(BAD);
  }
  for (const accessor of accessors) {
    if (COMPONENT[accessor.componentType as number] === undefined || TYPE[accessor.type as string] === undefined) unfit("It holds data of a kind glTF has none of.");
    count(accessor.count);
    count(accessor.byteOffset ?? 0);
    maybe(accessor.bufferView, views.length, "data");
    among(accessor.normalized, [true, false]);
    const sparse = perhaps(accessor.sparse);
    if (!sparse) continue;
    const [indices, values] = [held(sparse.indices), held(sparse.values)];
    count(sparse.count);
    if (![5121, 5123, 5125].includes(indices.componentType as number)) unfit("It holds data of a kind glTF has none of.");
    for (const part of [indices, values]) {
      within(part.bufferView, views.length, "data");
      count(part.byteOffset ?? 0);
    }
  }
  const formed = (index: unknown, types: readonly string[], components: readonly number[], what: string): Held => {
    const accessor = accessors[within(index, accessors.length, "data")] as Held;
    return types.includes(accessor.type as string) && components.includes(accessor.componentType as number) ? accessor : unfit(`It holds ${what} in a form glTF has none of.`);
  };

  for (const image of images) {
    if (image.uri !== undefined) unfit("One of its pictures is an address, not a picture.");
    within(image.bufferView, views.length, "a picture");
  }
  for (const sampler of samplers) for (const key of ["magFilter", "minFilter", "wrapS", "wrapT"]) if (sampler[key] !== undefined) count(sampler[key]);
  for (const texture of textures) {
    maybe(texture.source, images.length, "a picture");
    maybe(texture.sampler, samplers.length, "a way to lay a texture");
    maybe(perhaps(perhaps(texture.extensions)?.KHR_texture_basisu)?.source, images.length, "a picture");
  }
  for (const material of materials) {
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
    for (const key of ["shadeColorFactor", "matcapFactor", "parametricRimColorFactor", "outlineColorFactor"]) figures(toon[key], 3, 0);
    for (const key of ["shadingShiftFactor", "shadingToonyFactor"]) figure(toon[key], -1, 1);
    for (const key of ["giEqualizationFactor", "rimLightingMixFactor", "outlineLightingMixFactor"]) figure(toon[key], 0, 1);
    for (const key of ["parametricRimFresnelPowerFactor", "outlineWidthFactor"]) figure(toon[key], 0);
    for (const key of ["parametricRimLiftFactor", "uvAnimationScrollXSpeedFactor", "uvAnimationScrollYSpeedFactor", "uvAnimationRotationSpeedFactor", "renderQueueOffsetNumber"]) figure(toon[key]);
    among(toon.outlineWidthMode, ["none", "worldCoordinates", "screenCoordinates"]);
    among(toon.transparentWithZWrite, [true, false]);
    for (const key of ["shadeMultiplyTexture", "shadingShiftTexture", "matcapTexture", "rimMultiplyTexture", "outlineWidthMultiplyTexture", "uvAnimationMaskTexture"]) textured(toon[key], textures.length);
    figure(strength.emissiveStrength, 0);
    figure(ior.ior, 0);
    figure(specular.specularFactor, 0, 1);
    figures(specular.specularColorFactor, 3, 0);
    for (const key of ["clearcoatFactor", "clearcoatRoughnessFactor"]) figure(clearcoat[key], 0, 1);
    figures(sheen.sheenColorFactor, 3, 0, 1);
    figure(sheen.sheenRoughnessFactor, 0, 1);
    figure(transmission.transmissionFactor, 0, 1);
    for (const named of [pbr.baseColorTexture, pbr.metallicRoughnessTexture, material.normalTexture, material.occlusionTexture, material.emissiveTexture, specular.specularTexture, specular.specularColorTexture, clearcoat.clearcoatTexture, clearcoat.clearcoatRoughnessTexture, clearcoat.clearcoatNormalTexture, sheen.sheenColorTexture, sheen.sheenRoughnessTexture, transmission.transmissionTexture]) textured(named, textures.length);
  }

  /** How many shapes each mesh morphs between. */
  const shapes: number[] = [];
  for (const mesh of meshes) {
    const primitives = list(mesh.primitives as unknown[]).map(held);
    if (primitives.length === 0) unfit(BAD);
    for (const primitive of primitives) {
      const attributes = held(primitive.attributes);
      if (attributes.POSITION === undefined) unfit("One of its meshes has no place for its points.");
      const points = count(formed(attributes.POSITION, ["VEC3"], [FLOAT], "the points of a mesh").count);
      for (const [name, index] of Object.entries(attributes)) {
        const form = ATTRIBUTES[name];
        const accessor = form ? formed(index, form.type, form.component, "what a mesh is made of") : (accessors[within(index, accessors.length, "data")] as Held);
        if (accessor.count !== points) unfit("One of its meshes says more of some points than of others.");
      }
      if ((attributes.JOINTS_0 === undefined) !== (attributes.WEIGHTS_0 === undefined)) unfit("One of its meshes names its joints without their weights, or the weights without the joints.");
      if (primitive.indices !== undefined) formed(primitive.indices, ["SCALAR"], [5121, 5123, 5125], "the order of a mesh's points");
      maybe(primitive.material, materials.length, "a material");
      among(primitive.mode, [0, 1, 2, 3, 4, 5, 6]);
      for (const target of list(primitive.targets as unknown[]).map(held)) {
        for (const [name, index] of Object.entries(target)) if (formed(index, name === "TANGENT" || name === "POSITION" || name === "NORMAL" ? ["VEC3"] : ["VEC2", "VEC3", "VEC4"], [FLOAT, 5120, 5121, 5122, 5123], "a shape of a mesh").count !== points) unfit("One of its meshes says more of some points than of others.");
        for (const name of ["POSITION", "NORMAL"]) if (target[name] !== undefined) formed(target[name], ["VEC3"], [FLOAT], "a shape of a mesh");
      }
    }
    const targets = list(primitives[0]?.targets as unknown[]).length;
    if (primitives.some((primitive) => list(primitive.targets as unknown[]).length !== targets)) unfit(BAD);
    if (mesh.weights !== undefined) figures(mesh.weights, targets);
    shapes.push(targets);
  }
  for (const node of nodes) {
    for (const child of list(node.children as unknown[])) within(child, nodes.length, "a part");
    const mesh = maybe(node.mesh, meshes.length, "a mesh");
    // What hangs on a skeleton is a mesh, and says of every point which joints hold it and how much.
    if (maybe(node.skin, skins.length, "a skeleton") !== undefined && (mesh === undefined || list((meshes[mesh] as Held).primitives as Held[]).some((primitive) => held(primitive.attributes).JOINTS_0 === undefined))) unfit("One of its parts hangs on a skeleton without saying by which joints.");
    figures(node.matrix, 16);
    figures(node.translation, 3);
    figures(node.rotation, 4, -1, 1);
    figures(node.scale, 3);
    if (node.weights !== undefined) figures(node.weights, mesh === undefined ? 0 : (shapes[mesh] as number));
    if (node.name !== undefined && typeof node.name !== "string") unfit(BAD);
  }
  for (const skin of skins) {
    const joints = list(skin.joints as unknown[]);
    if (joints.length === 0) unfit(BAD);
    for (const joint of joints) within(joint, nodes.length, "a part");
    maybe(skin.skeleton, nodes.length, "a part");
    if (skin.inverseBindMatrices !== undefined && count(formed(skin.inverseBindMatrices, ["MAT4"], [FLOAT], "a skeleton's rest").count) < joints.length) unfit("One of its skeletons has fewer rests than joints.");
  }
  for (const animation of animations) {
    // A movement has courses, and things that follow them: one without either moves nothing, and is no movement.
    if (!Array.isArray(animation.channels) || !Array.isArray(animation.samplers) || animation.channels.length === 0 || animation.samplers.length === 0) unfit("One of its movements moves nothing.");
    const samplers = list(animation.samplers as unknown[]).map(held);
    for (const sampler of samplers) {
      formed(sampler.input, ["SCALAR"], [FLOAT], "the times of a movement");
      within(sampler.output, accessors.length, "data");
      among(sampler.interpolation, ["LINEAR", "STEP", "CUBICSPLINE"]);
    }
    for (const channel of list(animation.channels as unknown[]).map(held)) {
      const sampler = samplers[within(channel.sampler, samplers.length, "the course of a movement")] as Held;
      const target = held(channel.target);
      const form = PATHS[target.path as string] ?? unfit("It moves something glTF has no movement for.");
      const node = maybe(target.node, nodes.length, "a part");
      const each = (sampler.interpolation === "CUBICSPLINE" ? 3 : 1) * (target.path === "weights" ? (shapes[(node === undefined ? undefined : (nodes[node] as Held).mesh) as number] ?? 0) : 1);
      const output = formed(sampler.output, [form], target.path === "translation" || target.path === "scale" ? [FLOAT] : [FLOAT, 5120, 5121, 5122, 5123], "a movement");
      if (output.count !== times(count((accessors[sampler.input as number] as Held).count), each)) unfit("One of its movements has more times than places, or fewer.");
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
    for (const kind of Object.values(constraint)) maybe(held(kind).source, nodes.length, "a part");
  }
  return json as Gltf;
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

/** The bytes a renderer makes of one primitive: every attribute it draws, its order of points, the normals it works out where the file has none, and each shape it morphs to. */
export function uploaded(glb: Glb, primitive: GltfPrimitive): number {
  const accessors = glb.json.accessors ?? [];
  const points = accessors[primitive.attributes.POSITION as number]?.count ?? 0;
  const bytes = (index: number) => {
    const accessor = accessors[index] as GltfAccessor;
    return times(accessor.count, TYPE[accessor.type] as number, COMPONENT[accessor.componentType] as number);
  };
  const mode = primitive.mode ?? 4;
  const drawn = Object.entries(primitive.attributes).map(([name, index]) => (ATTRIBUTES[name] ? bytes(index) : 0));
  // A strip or a fan is drawn as the triangles it makes, each naming its three points.
  if (mode === 5 || mode === 6) drawn.push(times(trianglesOf(glb, primitive), 3, points > 65_535 ? 4 : 2));
  else if (primitive.indices !== undefined) drawn.push(bytes(primitive.indices));
  if (mode >= 4 && primitive.attributes.NORMAL === undefined) drawn.push(times(points, 12));
  const targets = primitive.targets ?? [];
  for (const name of ["POSITION", "NORMAL"]) if (targets.some((target) => target[name] !== undefined)) drawn.push(times(targets.length, points, 12));
  return plus(...drawn);
}

/**
 * Reads a model file's header and holds it to `budget`: the container, the
 * form of everything in it, the extensions it requires, its counts, every
 * accessor inside its view, a node graph that is a tree, every index and
 * position, and what its geometry and pictures take once they are drawn.
 * Nothing is uploaded or decoded for it.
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
    // An avatar's springs are counted in whichever of its two forms a file writes them.
    const spring = isHeld(json.extensions?.VRMC_springBone) ? json.extensions.VRMC_springBone : {};
    const older = isHeld(json.extensions?.VRM) && isHeld(json.extensions.VRM.secondaryAnimation) ? json.extensions.VRM.secondaryAnimation : {};
    const springs = [...list(spring.springs as { joints?: unknown[] }[] | undefined).map(({ joints }) => list(joints).length), ...list(older.boneGroups as { bones?: unknown[] }[] | undefined).map(({ bones }) => list(bones).length)];
    over(springs.length, MOST.springs, "springs");
    over(plus(...springs), MOST.spring_joints, "spring joints");
    over(plus(list(spring.colliders as unknown[] | undefined).length, ...list(older.colliderGroups as { colliders?: unknown[] }[] | undefined).map(({ colliders }) => list(colliders).length)), MOST.colliders, "colliders");

    for (const index of accessors.keys()) bounded(glb, index);

    // A tree: every part has at most one parent, and none is its own.
    const parent = new Map<number, number>();
    nodes.forEach((node, index) => {
      for (const child of list(node.children)) {
        if (parent.has(child) || child === index) unfit("Its parts are not a tree.");
        parent.set(child, index);
      }
    });
    for (const start of parent.keys()) {
      let steps = 0;
      for (let at: number | undefined = start; at !== undefined; at = parent.get(at)) if (++steps > nodes.length) unfit("Its parts are not a tree.");
    }

    const vertices = plus(...primitives.map((primitive) => (accessors[primitive.attributes.POSITION as number] as GltfAccessor).count));
    const triangles = plus(...nodes.flatMap((node) => (node.mesh === undefined ? [] : list(meshes[node.mesh]?.primitives).map((primitive) => trianglesOf(glb, primitive)))));
    const geometry_bytes = plus(...primitives.map((primitive) => uploaded(glb, primitive)));
    over(triangles, budget.asset_triangles, "triangles");
    over(vertices, budget.asset_vertices, "points");
    if (geometry_bytes > budget.asset_geometry_bytes) unfit("Its shape takes more memory than this screen gives one model.");

    // Only now is any of it read: every index names a point there is, every point is somewhere, and every bone a skin names is one of its skeleton's.
    const whole = new Set<number>();
    for (const primitive of primitives) {
      const position = primitive.attributes.POSITION as number;
      if (!whole.has(position)) {
        whole.add(position);
        if (!elements(glb, position).array.every(Number.isFinite)) unfit("One of its points is nowhere.");
      }
      if (primitive.indices === undefined) continue;
      const points = (accessors[position] as GltfAccessor).count;
      if (elements(glb, primitive.indices).array.some((index) => index >= points)) unfit("It names a point it does not hold.");
    }
    for (const node of nodes) {
      const joints = node.skin === undefined ? undefined : skins[node.skin]?.joints.length;
      if (joints === undefined || node.mesh === undefined) continue;
      for (const primitive of list(meshes[node.mesh]?.primitives)) if (primitive.attributes.JOINTS_0 !== undefined && elements(glb, primitive.attributes.JOINTS_0).array.some((joint) => joint >= joints)) unfit("One of its meshes hangs on a joint its skeleton does not have.");
    }

    const pictures = list(json.images).map((image) => picture(viewed(glb, image.bufferView), budget, block));
    const texture_bytes = plus(...pictures.map(({ charge }) => charge));
    if (texture_bytes > budget.asset_texture_bytes) unfit("Its pictures take more memory than this screen gives one model.");
    const max_texture_edge = Math.max(0, ...pictures.map(({ width, height }) => Math.max(width, height)));
    return { ...glb, triangles, vertices, geometry_bytes, texture_bytes, max_texture_edge, pictures, tags: readTags(json, (primitive) => trianglesOf(glb, primitive)) };
  });
}
