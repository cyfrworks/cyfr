// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a screen draws within: a model file held to the home's bounds from
// its header alone, a texture in one of three encodings, face tags that are
// whole or nothing, an asset's facts before a byte of it is asked for, and
// one ledger of what is on the graphics card.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { EXTENSIONS, type Inspected, JSON_BYTES, JSON_DEPTH, MAX_MORPH_WORK, MOST, inspectGlb, picture, readGlb } from "../src/canvas/glb.ts";
import { ktx2Bytes, readKtx2 } from "../src/canvas/ktx2.ts";
import { STROKE_WIDTH } from "../src/canvas/paint.ts";
import { DESK, HAND, Ledger, SOLID_TRIANGLES, pixelRatio, preflightAsset, preflightCanvas, preflightScene, voxelGrid } from "../src/canvas/preflight.ts";
import { checked } from "../src/canvas/checked.ts";
import { surfaceAt, surfacesOf } from "../src/canvas/sculta.ts";
import type { Asset, NodeView, PreflightBudget } from "../src/canvas/types.ts";
import { BLOB, GlbFile, SQUARE, glb, ktx2, model, png, view } from "./canvas.ts";
import { EDGE } from "./card.ts";

const refusedBy = (bytes: Uint8Array, budget = DESK): string => {
  const read = inspectGlb(bytes, budget, 16, EDGE);
  return "refused" in read ? read.refused : "";
};
const inspected = (bytes: Uint8Array, budget = DESK): Inspected => {
  const read = inspectGlb(bytes, budget, 16, EDGE);
  if ("refused" in read) throw new Error(read.refused);
  return read.ok;
};
const square = (change: (file: GlbFile) => void = () => {}): Uint8Array => {
  const file = new GlbFile();
  file.mesh(SQUARE.positions, SQUARE.indices, { name: "plate" });
  change(file);
  return file.done();
};

test("a model file is one glTF 2.0 container whose lengths agree with it", () => {
  const read = inspected(square());
  assert.deepEqual([read.drawn, read.vertices, read.geometry_bytes, read.texture_bytes, read.max_texture_edge, read.tags], [4, 4, 4 * 12 + 6 * 2, 0, 0, undefined]);
  const whole = square();
  assert.match(refusedBy(Uint8Array.from([...whole].with(0, 0x67).with(1, 0x67))), /isn’t a glTF file/);
  assert.match(refusedBy(glb({ asset: {} }, undefined, { version: 1 })), /isn’t glTF 2\.0/);
  assert.match(refusedBy(glb({ asset: {} }, undefined, { length: 9999 })), /length isn’t what it says/);
  assert.match(refusedBy(whole.subarray(0, whole.length - 4)), /length isn’t what it says/);
  assert.match(refusedBy(glb({}, undefined, { text: "[".repeat(65) + "]".repeat(65) })), /nested too deep/);
  assert.match(refusedBy(glb({}, undefined, { text: "{not json" })), /can’t be read/);
  // A second binary part is one too many.
  const twice = Uint8Array.from([...whole, 4, 0, 0, 0, 0x42, 0x49, 0x4e, 0, 0, 0, 0, 0]);
  new DataView(twice.buffer).setUint32(8, twice.length, true);
  assert.match(refusedBy(twice), /more than one binary part/);
  assert.match(refusedBy(new Uint8Array(DESK.asset_bytes + 1)), /larger than a canvas allows/);
});

test("the extensions there are number fourteen, and a file that requires another is refused whatever it is", () => {
  assert.equal(EXTENSIONS.length, 14);
  assert.deepEqual([...EXTENSIONS].sort(), ["KHR_materials_clearcoat", "KHR_materials_emissive_strength", "KHR_materials_ior", "KHR_materials_sheen", "KHR_materials_specular", "KHR_materials_transmission", "KHR_materials_unlit", "KHR_texture_basisu", "KHR_texture_transform", "VRM", "VRMC_materials_mtoon", "VRMC_node_constraint", "VRMC_springBone", "VRMC_vrm"]);
  for (const listed of EXTENSIONS) assert.equal(refusedBy(square((file) => (file.json.extensionsRequired = [listed]))), "", listed);
  // No name is taken for looking like one that is listed.
  for (const other of ["KHR_materials_volume", "KHR_materials_", "VRMC_vrm_animation", "KHR_lights_punctual", "EXT_texture_webp", "vrm", "*"]) assert.match(refusedBy(square((file) => (file.json.extensionsRequired = [other]))), /which isn’t drawn here/, other);
  for (const packed of ["KHR_draco_mesh_compression", "KHR_mesh_quantization", "EXT_meshopt_compression"]) assert.match(refusedBy(square((file) => (file.json.extensionsRequired = [packed]))), /packed geometry isn’t drawn here/, packed);
  // One that is only used, and is not listed, changes nothing: the file reads as core glTF.
  const used = inspected(square((file) => (file.json.extensionsUsed = ["KHR_materials_volume", "EXT_whatever"])));
  assert.deepEqual([used.drawn, used.vertices], [4, 4]);
});

test("a file names nothing outside itself: no address on a buffer or a picture, `data:` included", () => {
  assert.match(refusedBy(square((file) => (file.json.buffers[0].uri = "https://elsewhere.example/mesh.bin"))), /refers to data outside the file/);
  assert.match(refusedBy(square((file) => (file.json.buffers[0].uri = "data:application/octet-stream;base64,AAAA"))), /refers to data outside the file/);
  assert.match(refusedBy(square((file) => file.json.buffers.push({ byteLength: 4 }))), /refers to data outside the file/);
  assert.match(refusedBy(square((file) => (file.json.images = [{ uri: "data:image/png;base64,AAAA" }]))), /a link, not a picture/);
  assert.match(refusedBy(square((file) => (file.json.images = [{ uri: "cover.png" }]))), /a link, not a picture/);
});

test("every list lies inside its view and the file, every index names a point there is, and every point is somewhere", () => {
  assert.match(refusedBy(square((file) => (file.json.accessors[0].count = 400))), /reaches past its end/);
  assert.match(refusedBy(square((file) => (file.json.bufferViews[0].byteLength = 1 << 20))), /reaches past its end/);
  assert.match(refusedBy(square((file) => (file.json.accessors[1].count = 3_000_001))), /longer than 3,000,000/);
  assert.match(refusedBy(square((file) => (file.json.accessors[0].count = -1))), /too large for any screen/);
  assert.match(refusedBy(square((file) => (file.json.accessors[0].count = 2 ** 60))), /too large for any screen/);
  const far = new GlbFile();
  far.mesh(SQUARE.positions, [0, 1, 9]);
  assert.match(refusedBy(far.done()), /refers to a point it doesn’t contain/);
  const nowhere = new GlbFile();
  nowhere.mesh([0, 0, 0, 1, 0, 0, Number.NaN, 1, 0], [0, 1, 2]);
  assert.match(refusedBy(nowhere.done()), /points has no finite position/);
  assert.match(refusedBy(square((file) => delete file.json.meshes[0].primitives[0].attributes.POSITION)), /has no positions/);
  // A sparse list is held to the same views.
  assert.match(refusedBy(square((file) => (file.json.accessors[0].sparse = { count: 9, indices: { bufferView: 1, componentType: 5123 }, values: { bufferView: 0 } }))), /glTF doesn’t have|reaches past/);
});

test("even unused accessors have finite floats and keep their sparse indices in order", () => {
  const unused = (value: number) => square((file) => { file.list(new Float32Array([value]), "SCALAR"); });
  assert.equal(refusedBy(unused(1.5)), "");
  assert.match(refusedBy(unused(Infinity)), /number that isn’t finite/);
  const sparse = (indices: number[]) => square((file) => {
    const indexView = file.bytes(Uint8Array.from(indices));
    const valueView = file.bytes(Uint8Array.of(2, 3));
    file.json.accessors.push({
      componentType: 5121, count: 4, type: "SCALAR",
      sparse: { count: 2, indices: { bufferView: indexView, componentType: 5121 }, values: { bufferView: valueView } },
    });
  });
  assert.equal(refusedBy(sparse([0, 2])), "");
  assert.match(refusedBy(sparse([2, 0])), /sparse indices are out of order/);
});

test("the parts of a file are a tree, and its counts are the home's own", () => {
  assert.match(refusedBy(square((file) => (file.json.nodes[0].children = [0]))), /aren’t a tree/);
  assert.match(refusedBy(square((file) => file.json.nodes.push({ children: [0] }, { children: [0] }))), /aren’t a tree/);
  assert.match(refusedBy(square((file) => file.json.nodes.push({ children: [2] }, { children: [1] }))), /aren’t a tree/);
  assert.match(refusedBy(square((file) => (file.json.nodes = Array.from({ length: 4097 }, () => ({}))))), /4,097 parts, and 4,096 is the most/);
  assert.match(refusedBy(square((file) => (file.json.materials = Array.from({ length: 257 }, () => ({}))))), /257 materials/);
  assert.match(refusedBy(square((file) => (file.json.skins = [{ joints: Array.from({ length: 257 }, () => 0) }]))), /257 joints in one skeleton/);
  const moving = (count: number) => (file: GlbFile) => {
    const course = { input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array(6), "VEC3") };
    file.json.animations = Array.from({ length: count }, () => ({ channels: [{ sampler: 0, target: { node: 0, path: "translation" } }], samplers: [course] }));
  };
  assert.match(refusedBy(square(moving(65))), /65 animations/);
  assert.deepEqual([refusedBy(square(moving(40))), /40 animations/.test(refusedBy(square(moving(40)), HAND))], ["", true]);
  assert.match(refusedBy(square((file) => (file.json.meshes[0].primitives[0].targets = Array.from({ length: 129 }, () => ({}))))), /129 shapes of one mesh/);
  assert.match(refusedBy(square((file) => (file.json.extensions = { VRMC_springBone: { springs: Array.from({ length: 257 }, () => ({})) } }))), /257 springs/);
  const endless = new GlbFile();
  endless.mesh(SQUARE.positions, SQUARE.indices);
  endless.json.materials = [{ emissiveFactor: ["endless", 0, 0] }];
  assert.match(refusedBy(endless.done((text) => text.replace('"endless"', "1e999"))), /a number outside the range glTF allows/);
  // A hand draws fewer joints and movements than a home takes.
  const skinned = square((file) => (file.json.skins = [{ joints: Array.from({ length: 200 }, () => 0) }]));
  assert.deepEqual([refusedBy(skinned), /200 joints/.test(refusedBy(skinned, HAND))], ["", true]);
});

test("a model over this screen's budget is refused from its header, before anything is made of it", () => {
  const big = new GlbFile();
  const points = Array.from({ length: 2760 }, (_, nth) => [nth, nth % 3, 0]).flat();
  big.mesh(points, Array.from({ length: 2760 }, (_, nth) => nth));
  const bytes = big.done();
  // A file of 38 KiB: 920 triangles, each with points of its own.
  assert.equal(Math.round(bytes.length / 1024), 38);
  assert.deepEqual([inspected(bytes).drawn, inspected(bytes).geometry_bytes], [1840, 2760 * 12 + 2760 * 2]);
  assert.match(refusedBy(bytes, { ...DESK, asset_drawn: 1839 }), /at most 919 triangles/);
  assert.match(refusedBy(bytes, { ...DESK, asset_vertices: 2759 }), /2,760 vertices.*Reduce/);
  assert.match(refusedBy(bytes, { ...DESK, asset_geometry_bytes: 38_639 }), /more memory than this screen gives one model/);
  assert.match(refusedBy(bytes, { ...DESK, asset_bytes: bytes.length - 1 }), /larger than a canvas allows/);
  // The same mesh drawn by two parts counts twice.
  big.json.nodes.push({ mesh: 0 });
  assert.equal(inspected(big.done()).drawn, 3680);
});

test("points and lines spend the draw budget on every use of their indices or vertices", () => {
  for (const mode of [0, 1, 2, 3]) {
    for (const indexed of [true, false]) {
      const bytes = square((file) => {
        const primitive = file.json.meshes[0].primitives[0];
        primitive.mode = mode;
        if (!indexed) delete primitive.indices;
        file.json.nodes.push({ mesh: 0 });
      });
      const cost = 2 * (indexed ? 6 : 4);
      assert.equal(inspected(bytes, { ...DESK, asset_drawn: cost }).drawn, cost);
      assert.match(refusedBy(bytes, { ...DESK, asset_drawn: cost - 1 }), new RegExp(`at most ${cost - 1} ${mode === 0 ? "points" : "line indices"}`));
    }
  }
});

test("clouds fit up to the vertex limit, and a wireframe can spend two indices per segment", () => {
  const model = (vertices: number, lineIndices?: number) => glb({
    asset: { version: "2.0" },
    accessors: [
      { type: "VEC3", componentType: 5126, count: vertices },
      ...(lineIndices === undefined ? [] : [{ type: "SCALAR", componentType: 5125, count: lineIndices }]),
    ],
    meshes: [{ primitives: [{ attributes: { POSITION: 0 }, ...(lineIndices === undefined ? { mode: 0 } : { mode: 1, indices: 1 }) }] }],
    nodes: [{ mesh: 0 }],
  });
  assert.equal(inspected(model(1_000_000), DESK).drawn, 1_000_000);
  assert.equal(inspected(model(400_000), HAND).drawn, 400_000);
  assert.equal(inspected(model(100_000, 600_000), DESK).drawn, 600_000);
});

test("a shared index list is read once and must fit each primitive's positions", (t) => {
  const shared = (points: number) => square((file) => {
    const position = file.list(new Float32Array(points * 3), "VEC3");
    const primitives = file.json.meshes[0].primitives;
    primitives.push({ attributes: { POSITION: position }, indices: primitives[0].indices });
  });
  const getUint16 = DataView.prototype.getUint16;
  const reads = t.mock.method(DataView.prototype, "getUint16", function (this: DataView, at: number, littleEndian?: boolean) {
    return getUint16.call(this, at, littleEndian);
  });
  assert.equal(inspected(shared(4)).drawn, 8);
  assert.equal(reads.mock.callCount(), SQUARE.indices.length);
  assert.match(refusedBy(shared(3)), /refers to a point it doesn’t contain/);
});

test("a mesh places its morphed points at each instance", () => {
  const file = new GlbFile();
  file.mesh([0, 0, 0, 1, 0, 0, 0, 1, 0], [0, 1, 2]);
  const shape = file.list(new Float32Array([0, 0, 1, 0, 0, 1, 0, 0, 1]), "VEC3");
  const mesh = file.json.meshes[0];
  mesh.primitives[0].targets = [{ POSITION: shape }];
  mesh.weights = [0.5];
  file.json.nodes[0].rotation = [0, 0, -Math.sin(Math.PI / 8), Math.cos(Math.PI / 8)];
  file.json.nodes.push({ mesh: 0, weights: [0.5], translation: [-3, 0, 0] });
  file.json.nodes.push({ mesh: 0, weights: [-1], translation: [-2, 4, 0] });
  const { low, high } = inspected(file.done());
  assert.deepEqual([low, high], [{ x: -3_000_000, y: -707_107, z: -1_000_000 }, { x: 707_107, y: 5_000_000, z: 500_000 }]);
});

test("a picture inside a file is sized from its own first bytes, charged, and scaled down by a hand", () => {
  const pictured = (width: number, height: number) => square((file) => (file.json.images = [{ bufferView: file.bytes(png(width, height)), mimeType: "image/png" }]));
  const desk = inspected(pictured(4096, 1024));
  assert.deepEqual([desk.max_texture_edge, desk.pictures[0]?.shrink, desk.texture_bytes], [4096, 1, Math.ceil((4096 * 1024 * 4 * 4) / 3)]);
  const hand = inspected(pictured(4096, 1024), HAND);
  assert.deepEqual([hand.pictures[0]?.shrink, hand.texture_bytes], [2, Math.ceil((2048 * 512 * 4 * 4) / 3)]);
  assert.match(refusedBy(pictured(4097, 16)), /larger than 4096 pixels an edge/);
  assert.match(refusedBy(pictured(4096, 4096), { ...DESK, asset_texture_bytes: 1024 }), /pictures take more memory/);
  assert.match(refusedBy(square((file) => (file.json.images = [{ bufferView: file.bytes(Uint8Array.from([1, 2, 3, 4, 5, 6, 7, 8])) }]))), /a format that isn’t drawn here/);
  const basis = inspected(square((file) => (file.json.images = [{ bufferView: file.bytes(ktx2({ width: 256, height: 256 })) }])));
  assert.deepEqual([basis.pictures[0]?.media, basis.texture_bytes], ["ktx2", 64 * 64 * 16]);
});

test("a picture's header is read to its last byte and no further", () => {
  const size = (text: string) => {
    const read = checked(() => picture(Uint8Array.from(text, (letter) => letter.charCodeAt(0)), DESK, 16));
    return "ok" in read ? [read.ok.media, read.ok.width, read.ok.height] : read.refused;
  };
  const extended = "RIFF\x16\0\0\0WEBPVP8X\x0a\0\0\0\x10\0\0\0\xff\x07\0\0\0\0";
  assert.deepEqual(size(extended), ["webp", 2048, 1]);
  assert.match(String(size(extended.slice(0, -1))), /a format that isn’t drawn here/);
  // One pixel, without loss: its size is in the first five bytes of its only chunk.
  const lossless = "RIFF\x11\0\0\0WEBPVP8L\x05\0\0\0\x2f\0\0\0\0";
  assert.deepEqual(size(lossless), ["webp", 1, 1]);
  assert.match(String(size(lossless.replace("\x2f", "\x2e"))), /a format that isn’t drawn here/);
});

test("a list of none names no byte, whether or not the file holds any", () => {
  const empty = { asset: { version: "2.0" }, buffers: [{ byteLength: 0 }], bufferViews: [{ buffer: 0, byteLength: 0 }], accessors: [{ bufferView: 0, componentType: 5126, count: 0, type: "SCALAR" }] };
  assert.equal(refusedBy(glb(empty)), "");
  assert.match(refusedBy(glb({ ...empty, accessors: [{ ...empty.accessors[0], count: 1 }] })), /reaches past its end/);
});

test("the pieces of a mesh morph between as many shapes, none of them left out", () => {
  const morphing = (...counts: number[]) => square((file) => {
    const [mesh] = file.json.meshes;
    const [piece] = mesh.primitives;
    mesh.primitives = counts.map((count) => ({ ...piece, ...(count > 0 ? { targets: Array(count).fill({ POSITION: piece.attributes.POSITION }) } : {}) }));
  });
  for (const counts of [[0, 0], [1, 1], [2, 2]]) assert.equal(refusedBy(morphing(...counts)), "", counts.join());
  for (const counts of [[1, 0], [0, 1], [1, 2]]) assert.match(refusedBy(morphing(...counts)), /different numbers of shapes/, counts.join());
});

test("joints and weights each say which set they are, by its number", () => {
  const skinned = (set: string) => square((file) => {
    const { attributes } = file.json.meshes[0].primitives[0];
    Object.assign(attributes, { JOINTS_0: file.list(new Uint8Array(16), "VEC4"), WEIGHTS_0: file.list(new Float32Array(16), "VEC4") });
    Object.assign(attributes, { [`JOINTS${set}`]: attributes.JOINTS_0, [`WEIGHTS${set}`]: attributes.WEIGHTS_0 });
  });
  for (const set of ["_0", "_1", "_12"]) assert.equal(refusedBy(skinned(set)), "", set);
  for (const set of ["", "_", "_x", "_00", "_01", "_+1", "_-1"]) assert.match(refusedBy(skinned(set)), /which set of them/, set);
});

const readsKtx2 = (bytes: Uint8Array, edge = 4096) => checked(() => readKtx2(bytes, edge));
const whyNot = (bytes: Uint8Array, edge = 4096): string => {
  const read = readsKtx2(bytes, edge);
  return "refused" in read ? read.refused : "";
};

test("a KTX2 texture is a flat picture in one of three encodings, each held to its own rule", () => {
  // UASTC, plain: every level is its blocks times sixteen, packed and unpacked.
  const plain = readsKtx2(ktx2({ width: 64, height: 32, levels: 3 }));
  assert.deepEqual("ok" in plain && [plain.ok.encoding, plain.ok.blocks], ["uastc", [16 * 8, 8 * 4, 4 * 2]]);
  assert.match(whyNot(ktx2({ packed: (blocks) => blocks * 16 - 16 })), /aren’t the size its dimensions give/);
  // UASTC under Zstandard: what it unpacks to is fixed, whatever it weighs packed.
  const packed = readsKtx2(ktx2({ scheme: 2 }));
  assert.equal("ok" in packed && packed.ok.encoding, "uastc_zstd");
  assert.match(whyNot(ktx2({ scheme: 2, unpacked: (blocks) => blocks * 16 + 1 })), /aren’t the size its dimensions give/);
  // ETC1S under BasisLZ: every level says 0, as KTX2 requires, and its global data is in the file.
  const basis = readsKtx2(ktx2({ scheme: 1, model: 163, levels: 2 }));
  assert.deepEqual("ok" in basis && [basis.ok.encoding, basis.ok.blocks], ["etc1s", [256, 64]]);
  assert.match(whyNot(ktx2({ scheme: 1, model: 163, unpacked: (blocks) => blocks * 16 })), /aren’t the size its dimensions give/);
  assert.match(whyNot(ktx2({ scheme: 1, model: 163, sgd: 0 })), /lacks the data to unpack it/);
  // Any other pairing is no encoding there is.
  for (const [scheme, colour] of [[1, 166], [0, 163], [2, 163], [3, 166], [0, 1]] as const) assert.match(whyNot(ktx2({ scheme, model: colour })), /encoded in a way that isn’t drawn here/);
});

test("a KTX2 texture has edges of a multiple of four, at most thirteen levels and no more than its size can have, and lies inside its file", () => {
  assert.match(whyNot(ktx2({ width: 66 })), /aren’t multiples of four/);
  assert.match(whyNot(ktx2({ width: 8192, height: 8192 })), /larger than 4096 pixels/);
  assert.match(whyNot(ktx2({ width: 64, height: 64 }), 32), /larger than 32 pixels/);
  assert.match(whyNot(ktx2({ width: 64, height: 64, levels: 8 })), /more levels than its size can have/);
  assert.equal(whyNot(ktx2({ width: 4096, height: 4096, levels: 13, scheme: 2 })), "");
  assert.match(whyNot(ktx2({ width: 4096, height: 4096, levels: 14, scheme: 2 })), /more levels/);
  assert.match(whyNot(ktx2({ vkFormat: 37 })), /format that isn’t drawn here/);
  assert.match(whyNot(ktx2({ faces: 6 })), /isn’t a flat picture/);
  assert.match(whyNot(ktx2().subarray(0, 200)), /reaches past the end/);
  assert.equal(whyNot(ktx2({ notes: { KTXorientation: "rd", KTXswizzle: "rgba", KTXwriter: "a test" } })), "");
  assert.match(whyNot(ktx2({ notes: { KTXorientation: "ru" } })), /upside down/);
  assert.match(whyNot(ktx2({ notes: { KTXswizzle: "bgra" } })), /swaps its channels/);
  // What it is charged is the format this device picked: its blocks, or, as plain pixels, the pixels there are.
  const odd = readKtx2(ktx2({ width: 20, height: 12, levels: 3, scheme: 2 }), 4096);
  assert.deepEqual(odd.blocks, [5 * 3, 3 * 2, 2 * 1]);
  assert.deepEqual([8, 16, 64].map((block) => ktx2Bytes(odd, block as 8 | 16 | 64)), [23 * 8, 23 * 16, (20 * 12 + 10 * 6 + 5 * 3) * 4]);
});

/** A file with one mesh of two primitives, tagged as a modeller tags its faces. */
function tagged(faces: unknown, first: unknown, second: unknown = [[2, 0]]): Uint8Array {
  const file = new GlbFile();
  file.mesh(SQUARE.positions, SQUARE.indices, { name: "plate", mesh: { extras: { sculta_surfaces: faces } }, primitive: { extras: { sculta_tri_surfaces: first } } });
  file.json.meshes[0].primitives.push({ attributes: { POSITION: 0 }, indices: 1, ...(second === null ? {} : { extras: { sculta_tri_surfaces: second } }) });
  return file.done();
}

test("face tags give a triangle its face and form, with `cyl` read as a cylinder", () => {
  const { tags } = inspected(tagged([{ k: "plane" }, { k: "cyl" }, { k: "torus" }], [[1, 2], [1, -3]]));
  assert.deepEqual([surfaceAt(tags, 0, 0, 0), surfaceAt(tags, 0, 0, 1), surfaceAt(tags, 0, 1, 0), surfaceAt(tags, 0, 0, 2)], [{ index: 2, form: "cylinder" }, { index: 3, form: "torus" }, undefined, undefined]);
  assert.deepEqual(surfacesOf(tags, 0), [{ index: 1, form: "plane" }, { index: 2, form: "cylinder" }, { index: 3, form: "torus" }]);
});

test("face tags are whole or they are nothing: one list that does not hold, and no face of the file is read", () => {
  const faces = [{ k: "plane" }, { k: "cyl" }];
  const broken: [string, Uint8Array][] = [
    ["runs that don’t add up to the triangles", tagged(faces, [[1, 1]])],
    ["runs that pass the triangles", tagged(faces, [[2, 1], [1, 2]])],
    ["a code past the list", tagged(faces, [[2, 3]])],
    ["a code past the list, facing away", tagged(faces, [[2, -3]])],
    ["a count under one", tagged(faces, [[0, 1], [2, 1]])],
    ["a form there is none of", tagged([{ k: "plane" }, { k: "nurbs" }], [[2, 1]])],
    ["a run that is no pair", tagged(faces, [[2]])],
    ["a list that is no list", tagged({ k: "plane" }, [[2, 1]])],
    ["a primitive that says nothing", tagged(faces, [[2, 1]], null)],
    ["one broken primitive beside a whole one", tagged(faces, [[2, 1]], [[5, 1]])],
  ];
  for (const [what, bytes] of broken) {
    const read = inspected(bytes);
    // The file is still a model: it picks by part, point and normal.
    assert.deepEqual([read.tags, read.drawn, surfaceAt(read.tags, 0, 0, 0)], [undefined, 8, undefined], what);
  }
  const many = inspected(tagged(Array.from({ length: 65_536 }, () => ({ k: "plane" })), [[2, 1]]));
  assert.equal(many.tags, undefined);
  // Tags on a primitive of a mesh that lists no faces are broken too.
  const loose = new GlbFile();
  loose.mesh(SQUARE.positions, SQUARE.indices, { primitive: { extras: { sculta_tri_surfaces: [[2, 1]] } } });
  assert.equal(inspected(loose.done()).tags, undefined);
});

test("an asset's facts decide whether it fits, before a byte of it is asked for", () => {
  const fits = (asset: Asset, budget = DESK, block: 8 | 16 | 64 = 16) => preflightAsset(asset, budget, block);
  const refused = (asset: Asset, budget = DESK) => {
    const read = fits(asset, budget);
    return "refused" in read ? read.refused : "";
  };
  assert.deepEqual(fits(model({ texture_bytes: 4096 })), { ok: { shrink: 1, texture_bytes: 4096, geometry_bytes: 1024, drawn: 24 } });
  assert.match(refused(model({ size: 20_000_001 })), /20,000,001 bytes, and 20,000,000 is the most/);
  assert.match(refused(model({}, { drawn: 1_000_001 })), /at most 500,000 triangles or 1,000,000 points or line indices per model/);
  assert.match(refused(model({}, { vertices: 1_000_001 })), /points/);
  assert.match(refused(model({}, { geometry_bytes: 96 * 1024 * 1024 + 1 })), /shape takes more memory/);
  assert.match(refused(model({}, { nodes: 4097 })), /parts/);
  assert.match(refused(model({}, { morphs: 129 })), /shapes of one mesh/);
  // A hand draws less, of the very same facts.
  for (const [of, says] of [[{ drawn: 400_001 }, /at most 200,000 triangles or 400,000 points or line indices per model/], [{ vertices: 400_001 }, /points/], [{ plays: 33 }, /animations/], [{ joints: 129 }, /joints/], [{ geometry_bytes: 32 * 1024 * 1024 + 1 }, /shape takes more memory/]] as const) {
    assert.deepEqual([refused(model({}, of)), says.test(refused(model({}, of), HAND))], ["", true]);
  }
});

test("a hand decides from the longest edge inside a model what it would scale down, and whether it then fits", () => {
  const MiB = 1024 * 1024;
  const hand = (asset: Asset, block: 8 | 16 | 64 = 16) => preflightAsset(asset, HAND, block);
  // Within a hand's edge, nothing is scaled.
  assert.deepEqual(hand(model({ texture_bytes: 60 * MiB }, { max_texture_edge: 2048 })), { ok: { shrink: 1, texture_bytes: 60 * MiB, geometry_bytes: 1024, drawn: 24 } });
  // Past it, it is halved until it fits. What is left is a fifth of it at the least: a compressed picture that holds a level of half its edges, and none past that.
  const scaled = hand(model({ texture_bytes: 200 * MiB }, { max_texture_edge: 4096 }));
  assert.deepEqual("ok" in scaled && [scaled.ok.shrink, scaled.ok.texture_bytes], [2, 40 * MiB]);
  // Even at its least it would not fit: no file is asked for.
  const over = hand(model({ texture_bytes: 321 * MiB }, { max_texture_edge: 4096 }));
  assert.match("refused" in over ? over.refused : "", /pictures take more memory than this screen gives one model/);
  assert.match((preflightAsset(model({}, { max_texture_edge: 4097 }), DESK, 16) as { refused: string }).refused, /4,097 pixels an edge, and 4,096 is the most/);
  // A texture of its own costs what this device's format takes: half, the same, or four times what the home counted.
  const texture: Asset = { asset: "wood", blob: BLOB, media: "ktx2", size: 9000, texture_bytes: 16 * MiB, width: 4096, height: 4096 };
  assert.deepEqual(([8, 16, 64] as const).map((block) => (preflightAsset(texture, DESK, block) as { ok: { texture_bytes: number } }).ok.texture_bytes), [8 * MiB, 16 * MiB, 64 * MiB]);
  assert.match((preflightAsset(texture, { ...DESK, asset_texture_bytes: 64 * MiB - 1 }, 64) as { refused: string }).refused, /pictures take more memory/);
});

test("what an asset's facts say it takes is never more than its file comes to, and of a compressed texture is just that", () => {
  const facts = (width: number, height: number, texture_bytes: number, media: Asset["media"]): Asset => ({ asset: "wood", blob: BLOB, media, size: 9000, texture_bytes, width, height });
  for (const [width, height] of [[4096, 4096], [4096, 20], [36, 4096], [4096, 4], [2048, 2048], [2052, 12], [16, 8]] as const) {
    for (let levels = 1; levels <= Math.floor(Math.log2(Math.max(width, height))) + 1; levels++) {
      const file = ktx2({ width, height, levels, scheme: 2 });
      // What the home counts of it: 16 bytes for each block.
      const counted = picture(file, DESK, 16).charge;
      const inside = square((made) => (made.json.images = [{ bufferView: made.bytes(file) }]));
      for (const budget of [DESK, HAND]) {
        for (const block of [16, 64] as const) {
          const read = checked(() => picture(file, budget, block));
          if ("refused" in read) continue;
          const [alone, model_] = [preflightAsset(facts(width, height, counted, "ktx2"), budget, block), preflightAsset(model({ texture_bytes: counted }, { max_texture_edge: Math.max(width, height) }), budget, block)];
          const what = `${width} by ${height}, ${levels} levels, ${budget.posture}, ${block}`;
          assert.equal("ok" in alone && alone.ok.texture_bytes, read.ok.charge, what);
          const whole = inspectGlb(inside, budget, block, EDGE);
          assert.ok("ok" in model_ && "ok" in whole && model_.ok.texture_bytes <= whole.ok.texture_bytes, what);
        }
      }
    }
  }
  for (const [width, height] of [[4096, 1023], [4095, 4095], [2049, 3]] as const) {
    const [counted, here] = [picture(png(width, height), DESK, 16).charge, picture(png(width, height), HAND, 16).charge];
    const fitted = preflightAsset(facts(width, height, counted, "png"), HAND, 16);
    assert.ok("ok" in fitted && fitted.ok.texture_bytes <= here, `${width} by ${height}`);
  }
});

test("a hand takes a scene whose compressed textures fit as it draws them, whatever their larger levels come to, and refuses one that is past it", () => {
  const wood = (nth: number): Asset => ({ asset: `wood_${nth}`, blob: `sha256:${String(nth).repeat(64)}`, media: "ktx2", size: 9000, texture_bytes: picture(ktx2({ width: 4096, height: 4096, levels: 2, scheme: 2 }), DESK, 16).charge, width: 4096, height: 4096 });
  const box = (nth: number, blocky: boolean) => view(`box_${nth}_${blocky}`, { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 }, material: { texture: `wood_${nth}`, blocky } } }, { inside: "yard" });
  const assets = [1, 2, 3, 4].map(wood);
  const fits = (nodes: NodeView[]) => preflightScene(nodes, (id) => assets.find(({ asset }) => asset === id), HAND, 64);
  // Three textures, two of them read both ways: five of 2,048 pixels an edge, of 16 MiB each.
  const five = [box(1, false), box(1, true), box(2, false), box(2, true), box(3, false)];
  const fit = fits(five);
  assert.deepEqual([fit.refused, [...fit.textures.values()].reduce((sum, { texture_bytes }) => sum + texture_bytes, 0)], [undefined, 80 * 1024 * 1024]);
  assert.equal(fits([...five, box(3, true)]).refused, undefined);
  assert.match(fits([...five, box(3, true), box(4, false)]).refused ?? "", /pictures take more memory than this screen gives one scene/);
});

test("blocks are filled in order, a fill without a block empties, and only what is left standing is counted", () => {
  const hut = { edge: 500_000, blocks: [{ key: "plank" }, { key: "glass" }], fills: [{ from: { x: 0, y: 0, z: 0 }, to: { x: 7, y: 5, z: 7 }, block: "plank" }, { from: { x: 1, y: 1, z: 1 }, to: { x: 6, y: 5, z: 6 } }, { from: { x: 3, y: 2, z: 0 }, to: { x: 4, y: 3, z: 0 }, block: "glass" }] };
  const grid = voxelGrid(hut, DESK);
  assert.ok("ok" in grid);
  assert.deepEqual([grid.ok.size, grid.ok.standing], [{ x: 8, y: 6, z: 8 }, 8 * 6 * 8 - 6 * 5 * 6]);
  assert.equal(grid.ok.cells[(0 * 6 + 2) * 8 + 3], 2);
  const refused = (voxels: object, budget = DESK) => (voxelGrid(voxels, budget) as { refused?: string }).refused ?? "";
  assert.match(refused({ ...hut, fills: Array.from({ length: 301 }, () => hut.fills[0]) }), /301 fills, and 300 is the most/);
  assert.match(refused({ ...hut, fills: [{ from: { x: 0, y: 0, z: 0 }, to: { x: 256, y: 0, z: 0 }, block: "plank" }] }), /more than 256 blocks along an edge/);
  assert.match(refused({ ...hut, fills: [{ from: { x: 0, y: 0, z: 0 }, to: { x: 1, y: 1, z: 1 }, block: "stone" }] }), /a block it doesn’t name: stone/);
  const solid = { ...hut, fills: [{ from: { x: 0, y: 0, z: 0 }, to: { x: 63, y: 63, z: 31 }, block: "plank" }] };
  assert.deepEqual([refused(solid), /131,072 blocks standing, and this screen draws 65,536/.test(refused(solid, HAND))], ["", true]);
});

test("a scene is held to its sum, and what does not fit of it is a placeholder that says why", () => {
  const asset = model({}, { drawn: 600_000 });
  const of = (node: string, is: object, more: object = {}) => view(node, is as never, more);
  const nodes = [of("a", { model: { asset: "bracket_r4" } }), of("b", { model: { asset: "bracket_r4" } }), of("gone", { model: { asset: "nowhere" } }), of("grid", { solid: { form: "sphere", size: { x: 1, y: 1, z: 1 }, again: { x: 200, y: 100, z: 1, step: { x: 1, y: 1, z: 1 } } } }), of("box", { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 } } })];
  const assetOf = (id: string | undefined) => (id === "bracket_r4" ? asset : undefined);
  const desk = preflightScene(nodes, assetOf, DESK, 16);
  assert.deepEqual([desk.refused, [...desk.placeholders], desk.drawn, [...desk.blobs.keys()]], [undefined, [["gone", "Its model isn’t on this canvas."], ["grid", "It is copied 20,000 times, and this screen draws 10,000."]], 1_200_024, [BLOB]]);
  // Two uses of an asset count twice against a scene's drawing budget.
  const hand = preflightScene(nodes, assetOf, HAND, 16);
  assert.deepEqual([...hand.placeholders.keys()], ["a", "b", "gone", "grid"]);
  const sum = preflightScene([of("a", { model: { asset: "bracket_r4" } }), of("b", { model: { asset: "bracket_r4" } })], () => model({}, { drawn: 300_000 }), { ...HAND, scene_drawn: 599_999 }, 16);
  assert.match(sum.refused ?? "", /at most 299,999 triangles or 599,999 points or line indices per scene/);
  assert.match(preflightScene(Array.from({ length: 9 }, (_, nth) => of(`l${nth}`, { light: { form: "point" } })), () => undefined, DESK, 16).refused ?? "", /more than 8 lights/);
  assert.match(preflightScene(Array.from({ length: 1001 }, (_, nth) => of(`n${nth}`, { camera: {} })), () => undefined, DESK, 16).refused ?? "", /1,001 parts, and 1,000 is the most/);
  assert.match(preflightScene([of("m", { model: { recipe: { made_with: "sculta", source: "box(1)" } } })], () => undefined, DESK, 16).placeholders.get("m") ?? "", /hasn’t been made yet/);
});

test("one ledger counts what is on the graphics card, and what would pass it releases the scenes looked at longest ago", () => {
  const MiB = 1024 * 1024;
  assert.deepEqual([DESK.ledger_bytes, HAND.ledger_bytes], [512 * MiB, 192 * MiB]);
  const ledger = new Ledger(HAND.ledger_bytes);
  const released: string[] = [];
  const release = (scene: string) => () => void released.push(scene);
  assert.ok(ledger.reserve("yard", 80 * MiB, release("yard")) && ledger.reserve("hall", 60 * MiB, release("hall")) && ledger.reserve("lab", 40 * MiB, release("lab")));
  ledger.viewed("yard");
  // The hall was looked at longest ago: it goes first, and that is enough.
  assert.equal(ledger.reserve("lab", 30 * MiB, release("lab")), true);
  assert.deepEqual([released, ledger.total, ledger.of("lab"), ledger.of("hall")], [["hall"], 150 * MiB, 70 * MiB, 0]);
  // What would not fit even alone is not made, and nothing is released for it.
  assert.equal(ledger.reserve("yard", 193 * MiB, release("yard")), false);
  assert.deepEqual([released, ledger.total], [["hall"], 150 * MiB]);
  // What fits only once every other scene is gone releases them all, and never the scene that asks.
  assert.equal(ledger.reserve("lab", 100 * MiB, release("lab")), true);
  assert.deepEqual([released, ledger.total, ledger.of("lab")], [["hall", "yard"], 170 * MiB, 170 * MiB]);
  assert.equal(ledger.reserve("lab", 23 * MiB, release("lab")), false);
  assert.equal(ledger.reserve("lab", Number.NaN, release("lab")), false);
  ledger.release("lab");
  assert.equal(ledger.total, 0);
});

test("the budgets are the home's bounds on a desk and less in a hand, and a screen is drawn at twice its pixels at most", () => {
  const MiB = 1024 * 1024;
  // What a home takes, a desk draws: both hold a canvas to one table.
  const bounds = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/canvas_bounds.json", import.meta.url), "utf8"));
  assert.deepEqual(Object.fromEntries(Object.keys(bounds.canvas).map((name) => [name, DESK[name as keyof PreflightBudget]])), bounds.canvas);
  const ofAFile = { asset_bytes: DESK.asset_bytes, asset_picture_edge: DESK.texture_edge, asset_texture_memory: DESK.asset_texture_bytes, asset_geometry_memory: DESK.asset_geometry_bytes, asset_drawn: DESK.asset_drawn, asset_vertices: DESK.asset_vertices, asset_nodes: DESK.gltf_nodes, asset_joints: DESK.joints, asset_movements: DESK.movements, asset_morphs: DESK.morph_targets };
  const described = { asset_description_long: JSON_BYTES, asset_description_deep: JSON_DEPTH, asset_morph_work: MAX_MORPH_WORK, ...Object.fromEntries(Object.entries(MOST).map(([name, most]) => [`asset_${name}`, most])) };
  // The home alone keeps their names.
  const { asset_names_long: _names, ...shared } = bounds.asset;
  assert.deepEqual({ ...ofAFile, ...described }, shared);
  assert.deepEqual([SOLID_TRIANGLES, STROKE_WIDTH], [bounds.solid_triangles, bounds.stroke_width]);
  assert.deepEqual([HAND.asset_drawn, HAND.scene_drawn, HAND.asset_vertices, HAND.texture_edge, HAND.voxel_fills, HAND.asset_geometry_bytes, HAND.scene_geometry_bytes, HAND.asset_texture_bytes, HAND.scene_texture_bytes], [400_000, 800_000, 400_000, 2048, 300, 32 * MiB, 96 * MiB, 64 * MiB, 96 * MiB]);
  assert.deepEqual([1, 1.5, 2, 3, 0.5].map(pixelRatio), [1, 1.5, 2, 2, 0.5]);
  assert.deepEqual(readGlb(glb({ asset: { version: "2.0" } })), { json: { asset: { version: "2.0" } }, bin: undefined });
});

test("a description is held to the form glTF 2.0 gives it before anything is read as one", () => {
  const broken: [string, RegExp, (file: GlbFile) => void][] = [
    ["a description of another version", /isn’t glTF 2\.0/, (file) => (file.json.asset.version = "1.0")],
    ["no version at all", /isn’t structured|isn’t glTF 2\.0/, (file) => delete file.json.asset],
    ["a binary part shorter than it says", /shorter than it says/, (file) => void Object.defineProperty(file.json.buffers[0], "byteLength", { get: () => 4096, set() {}, enumerable: true })],
    ["a view of another buffer", /outside the file/, (file) => (file.json.bufferViews[0].buffer = 1)],
    ["a stride that is none", /isn’t structured/, (file) => (file.json.bufferViews[0].byteStride = 6)],
    ["data of a kind there is none of", /type glTF doesn’t have/, (file) => (file.json.accessors[0].componentType = 5130)],
    ["an accessor that is no object", /isn’t structured/, (file) => file.json.accessors.push("POSITION")],
    ["points that aren’t three numbers each", /form glTF doesn’t have/, (file) => (file.json.accessors[0].type = "VEC2")],
    ["an order of points in floats", /form glTF doesn’t have/, (file) => (file.json.accessors[1].componentType = 5126)],
    ["an attribute of another length than the points", /attributes of different lengths/, (file) => (file.json.meshes[0].primitives[0].attributes.NORMAL = file.list(new Float32Array(9), "VEC3"))],
    ["a material the file doesn’t hold", /a material it doesn’t contain/, (file) => (file.json.meshes[0].primitives[0].material = 2)],
    ["a texture a material names and the file lacks", /a texture it doesn’t contain/, (file) => (file.json.materials = [{ pbrMetallicRoughness: { baseColorTexture: { index: 0 } } }])],
    ["a texture an extension names and the file lacks", /a texture it doesn’t contain/, (file) => (file.json.materials = [{ extensions: { KHR_materials_clearcoat: { clearcoatTexture: { index: 3 } } } }])],
    ["a colour of three numbers", /isn’t structured/, (file) => (file.json.materials = [{ pbrMetallicRoughness: { baseColorFactor: [1, 1, 1] } }])],
    ["a roughness past one", /a number outside/, (file) => (file.json.materials = [{ pbrMetallicRoughness: { roughnessFactor: 7 } }])],
    ["an alpha mode there is none of", /isn’t structured/, (file) => (file.json.materials = [{ alphaMode: "GLASS" }])],
    ["a picture a texture names and the file lacks", /a picture it doesn’t contain/, (file) => (file.json.textures = [{ source: 4 }])],
    ["a compressed picture a texture names and the file lacks", /a picture it doesn’t contain/, (file) => (file.json.textures = [{ extensions: { KHR_texture_basisu: { source: 4 } } }])],
    ["a part a part names and the file lacks", /a part it doesn’t contain/, (file) => (file.json.nodes[0].children = [9])],
    ["a mesh a part names and the file lacks", /a mesh it doesn’t contain/, (file) => (file.json.nodes[0].mesh = 9)],
    ["a turn of three numbers", /isn’t structured/, (file) => (file.json.nodes[0].rotation = [0, 0, 1])],
    ["a joint that is no part", /a part it doesn’t contain/, (file) => (file.json.skins = [{ joints: [0, 7] }])],
    ["a skeleton with no joints", /isn’t structured/, (file) => (file.json.skins = [{ joints: [] }])],
    ["a skeleton with fewer rests than joints", /fewer rest poses than joints/, (file) => (file.json.skins = [{ joints: [0, 0], inverseBindMatrices: file.list(new Float32Array(16), "MAT4") }])],
    ["a movement whose course the file lacks", /the sampler of an animation/, (file) => (file.json.animations = [{ channels: [{ sampler: 2, target: { node: 0, path: "translation" } }], samplers: [{ input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array(6), "VEC3") }] }])],
    ["a movement with no courses", /moves nothing/, (file) => (file.json.animations = [{ channels: [{ sampler: 0, target: { node: 0, path: "translation" } }] }])],
    ["a movement that nothing follows", /moves nothing/, (file) => (file.json.animations = [{ samplers: [{ input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array(6), "VEC3") }] }])],
    ["a part on a skeleton that names no joints", /names no joints/, (file) => {
      file.json.skins = [{ joints: [0] }];
      file.json.nodes[0].skin = 0;
    }],
    ["joints without their weights", /joints without their weights/, (file) => (file.json.meshes[0].primitives[0].attributes.JOINTS_0 = file.list(new Uint8Array(16), "VEC4"))],
    ["weights without their joints", /joints without their weights/, (file) => (file.json.meshes[0].primitives[0].attributes.WEIGHTS_0 = file.list(new Float32Array(16), "VEC4"))],
    ["a skeleton on a part that draws nothing", /names no joints/, (file) => {
      file.json.skins = [{ joints: [0] }];
      file.json.nodes.push({ skin: 0 });
    }],
    ["a toon material's shade of two numbers", /isn’t structured/, (file) => (file.json.materials = [{ extensions: { VRMC_materials_mtoon: { shadeColorFactor: [1, 1] } } }])],
    ["a toon material's texture the file lacks", /a texture it doesn’t contain/, (file) => (file.json.materials = [{ extensions: { VRMC_materials_mtoon: { shadeMultiplyTexture: { index: 4 } } } }])],
    ["a toon material's outline of no kind there is", /isn’t structured/, (file) => (file.json.materials = [{ extensions: { VRMC_materials_mtoon: { outlineWidthMode: "glow" } } }])],
    ["an older avatar's spring on a part the file lacks", /a part it doesn’t contain/, (file) => (file.json.extensions = { VRM: { secondaryAnimation: { boneGroups: [{ bones: [0, 9] }] } } })],
    ["an older avatar with more springs than are drawn", /257 springs/, (file) => (file.json.extensions = { VRM: { secondaryAnimation: { boneGroups: Array.from({ length: 257 }, () => ({ bones: [0] })) } } })],
    ["an older avatar with more colliders than are drawn", /257 colliders/, (file) => (file.json.extensions = { VRM: { secondaryAnimation: { colliderGroups: [{ node: 0, colliders: Array.from({ length: 257 }, () => ({})) }] } } })],
    ["a movement of a part the file lacks", /a part it doesn’t contain/, (file) => (file.json.animations = [{ channels: [{ sampler: 0, target: { node: 5, path: "translation" } }], samplers: [{ input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array(6), "VEC3") }] }])],
    ["a movement of something that doesn’t move", /can’t animate/, (file) => (file.json.animations = [{ channels: [{ sampler: 0, target: { node: 0, path: "colour" } }], samplers: [{ input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array(6), "VEC3") }] }])],
    ["a movement with more times than places", /different number of times and values/, (file) => (file.json.animations = [{ channels: [{ sampler: 0, target: { node: 0, path: "translation" } }], samplers: [{ input: file.list(new Float32Array([0, 1, 2]), "SCALAR"), output: file.list(new Float32Array(6), "VEC3") }] }])],
    ["a turn that moves by three numbers", /form glTF doesn’t have/, (file) => (file.json.animations = [{ channels: [{ sampler: 0, target: { node: 0, path: "rotation" } }], samplers: [{ input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array(6), "VEC3") }] }])],
    ["a scene of a part the file lacks", /a part it doesn’t contain/, (file) => (file.json.scenes[0].nodes = [3])],
    ["an avatar's bone that is no part", /a part it doesn’t contain/, (file) => (file.json.extensions = { VRMC_vrm: { humanoid: { humanBones: { hips: { node: 12 } } } } })],
    ["a spring's joint that is no part", /a part it doesn’t contain/, (file) => (file.json.extensions = { VRMC_springBone: { springs: [{ joints: [{ node: 12 }] }] } })],
  ];
  for (const [what, says, change] of broken) assert.match(refusedBy(square(change)), says, what);
  // A joint a mesh hangs on is one its skeleton has.
  const hung = square((file) => {
    file.json.skins = [{ joints: [0] }];
    file.json.nodes[0].skin = 0;
    Object.assign(file.json.meshes[0].primitives[0].attributes, { JOINTS_0: file.list(Uint8Array.from([0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]), "VEC4"), WEIGHTS_0: file.list(new Float32Array(16), "VEC4") });
  });
  assert.match(refusedBy(hung), /a joint its skeleton doesn’t have/);
  // Each part of the container begins and ends on a fourth byte.
  const odd = square();
  const view = new DataView(odd.buffer);
  view.setUint32(12, view.getUint32(12, true) - 1, true);
  assert.match(refusedBy(odd), /aren’t aligned to four bytes/);
});

test("what a model is charged for its shape is each list its file holds, once, and for every part the shapes that part morphs to", () => {
  const charged = (bytes: Uint8Array) => inspected(bytes).geometry_bytes;
  const plain = 4 * 12 + 6 * 2;
  // A strip of four points draws two triangles, and is charged for the order its file has and for the one it is written out to.
  const strip = new GlbFile();
  strip.mesh(SQUARE.positions, [0, 1, 3, 2], { primitive: { mode: 5 } });
  assert.deepEqual([inspected(strip.done()).drawn, charged(strip.done())], [4, 4 * 12 + 4 * 2 + 2 * 3 * 2]);
  // Normals are charged where the file has them. So is a list nothing draws by, and one nothing names.
  assert.equal(charged(square((file) => Object.assign(file.json.meshes[0].primitives[0].attributes, { NORMAL: file.list(new Float32Array(12), "VEC3"), _ID: file.list(new Float32Array(4), "SCALAR") }))), plain + 4 * 12 + 4 * 4);
  assert.equal(charged(square((file) => file.list(new Float32Array(9), "VEC3"))), plain + 3 * 12);
  // Two parts that name the same lists hold them once.
  assert.equal(charged(square((file) => file.json.meshes[0].primitives.push({ ...file.json.meshes[0].primitives[0] }))), plain);
  // A shape is charged as a texel for the place of every point, and what only shapes name is not charged again as a list.
  assert.equal(charged(square((file) => (file.json.meshes[0].primitives[0].targets = [{ POSITION: file.list(new Float32Array(12), "VEC3") }, { POSITION: file.list(new Float32Array(12), "VEC3") }]))), plain + 2 * 4 * 16);
  // Two parts that morph by one list each have shapes of their own.
  assert.equal(charged(square((file) => {
    const [mesh] = file.json.meshes;
    mesh.primitives[0].targets = [{ POSITION: file.list(new Float32Array(12), "VEC3") }];
    mesh.primitives.push({ ...mesh.primitives[0] });
  })), plain + 2 * 4 * 16);
});

test("a canvas is held to what one holds in all: sixty-four files, two hundred megabytes of them, and eight scenes", () => {
  const files = Array.from({ length: 66 }, (_, nth) => model({ asset: `a${String(nth).padStart(2, "0")}`, size: 1000 }));
  const many = preflightCanvas(files, [], DESK);
  assert.deepEqual([...many.assets.keys()], ["a64", "a65"]);
  assert.match(many.assets.get("a64") ?? "", /more than 64 files/);
  const heavy = preflightCanvas(Array.from({ length: 12 }, (_, nth) => model({ asset: `b${String(nth).padStart(2, "0")}`, size: 19_000_000 })), [], DESK);
  assert.deepEqual([[...heavy.assets.keys()], /more than 200,000,000 bytes together/.test(heavy.assets.get("b10") ?? "")], [["b10", "b11"], true]);
  const scenes = preflightCanvas([], Array.from({ length: 10 }, (_, nth) => `s${nth}`), DESK);
  assert.deepEqual([[...scenes.scenes.keys()], scenes.scenes.get("s8")], [["s8", "s9"], "This canvas has more than 8 scenes."]);
});

test("a scene's sum counts its shapes and the pictures of its materials, before any of them is asked for", () => {
  const MiB = 1024 * 1024;
  // Five pictures of a third of 64 MiB each: every one fits a hand alone, and together they pass its 96 MiB for a scene.
  const picture = (nth: number): Asset => ({ asset: `wood_${nth}`, blob: `sha256:${String(nth).repeat(64)}`, media: "png", size: 9000, texture_bytes: Math.ceil((64 * MiB) / 3), width: 2048, height: 2048 });
  const assets = new Map([1, 2, 3, 4, 5].map((nth) => [`wood_${nth}`, picture(nth)]));
  const boxes = [1, 2, 3, 4, 5].map((nth) => view(`box${nth}`, { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 }, material: { texture: `wood_${nth}` } } }));
  const hand = preflightScene(boxes, (id) => assets.get(id ?? ""), HAND, 16);
  assert.match(hand.refused ?? "", /pictures take more memory than this screen gives one scene/);
  const desk = preflightScene(boxes, (id) => assets.get(id ?? ""), DESK, 16);
  assert.deepEqual([desk.refused, [...desk.textures.keys()], desk.declared_bytes], [undefined, [...assets.values()].map(({ blob }) => blob), 5 * (12 * 96 + 64)]);
  // One file by two names is one picture, held once for each way either of them has it read.
  const [first, second] = [picture(1), { ...picture(1), asset: "oak" }];
  const boxed = (node: string, texture: string, blocky: boolean) => view(node, { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 }, material: { texture, blocky } } });
  const taken = (...nodes: NodeView[]) => [...preflightScene(nodes, (id) => [first, second].find(({ asset }) => asset === id), DESK, 16).textures].map(([blob, { assets: names, texture_bytes }]) => [blob, names, texture_bytes]);
  assert.deepEqual(taken(boxed("a", "wood_1", false), boxed("b", "oak", false)), [[first.blob, ["wood_1", "oak"], first.texture_bytes]]);
  assert.deepEqual(taken(boxed("a", "wood_1", false), boxed("b", "oak", true)), [[first.blob, ["wood_1", "oak"], 2 * first.texture_bytes]]);
  // What its solids and blocks take counts against the scene's shapes, with its models'.
  const crowded = preflightScene([view("m", { model: { asset: "bracket_r4" } }), view("c", { solid: { form: "torus", size: { x: 1, y: 1, z: 1 }, again: { x: 8, y: 8, z: 8, step: { x: 1, y: 1, z: 1 } } } })], () => model({}, { geometry_bytes: 96 * MiB - 100_000 }), { ...DESK, scene_geometry_bytes: 96 * MiB }, 16);
  assert.match(crowded.refused ?? "", /shapes take more memory than this screen gives one scene/);
  // A picture the canvas does not hold here is said, and the scene is drawn without it.
  const lone = preflightScene([boxes[0] as never], () => "This canvas has more than 64 files.", DESK, 16);
  assert.deepEqual([lone.refused, lone.textures.size, lone.notes], [undefined, 0, ["A material's picture isn’t drawn: This canvas has more than 64 files."]]);
});

test("the ledger gives back what was taken for something that was never made, and holds less when the screen does", () => {
  const ledger = new Ledger(DESK.ledger_bytes);
  const released: string[] = [];
  const MiB = 1024 * 1024;
  const release = (scene: string) => () => void released.push(scene);
  assert.ok(ledger.reserve("yard", 200 * MiB, release("yard")) && ledger.reserve("hall", 150 * MiB, release("hall")) && ledger.reserve("lab", 100 * MiB, release("lab")));
  ledger.free("lab", 40 * MiB);
  ledger.free("lab", 999 * MiB);
  assert.deepEqual([ledger.of("lab"), ledger.total], [0, 350 * MiB]);
  ledger.viewed("yard");
  // In a hand it holds 192 MiB: the scene looked at longest ago goes, and then the next, until what is left fits.
  ledger.shrink(HAND.ledger_bytes);
  assert.deepEqual([ledger.limit, released, ledger.total], [192 * MiB, ["hall", "lab", "yard"], 0]);
});

test("the ledger lets go of what is not on the screen before what is, of nothing that is still being made, and of nothing at all where that would not be enough", () => {
  const ledger = new Ledger(100);
  const released: unknown[] = [];
  const release = (holder: unknown) => () => void released.push(holder);
  const [made, making, near] = [{}, {}, {}];
  assert.ok(ledger.reserve(made, 30, release("made"), "unseen") && ledger.reserve(near, 30, release("near"), "none") && ledger.reserve(making, 30, undefined, "unseen"));
  // What is only near the screen takes free room alone, and what is on it only the room of what is not.
  assert.deepEqual([ledger.reserve({}, 11, undefined, "none"), ledger.reserve({}, 41, undefined, "unseen"), ledger.reserve("yard", 71)], [false, false, false]);
  assert.deepEqual([released, ledger.total], [[], 90]);
  const other = {};
  assert.deepEqual([ledger.reserve(other, 40, undefined, "unseen"), released, ledger.total], [true, ["near"], 100]);
  // It is let go of once it is made and somebody needs its room, and hears of room that comes.
  let eased = 0;
  ledger.eased = () => void eased++;
  ledger.settles(making, release("making"));
  ledger.unseen(making);
  ledger.unseen(making);
  assert.deepEqual([eased, ledger.reserve({}, 30, undefined, "unseen"), released], [2, true, ["near", "making"]]);
  // Only its owner gives back what was taken for it, and once.
  ledger.release(other);
  ledger.release(other);
  ledger.release(near);
  assert.equal(ledger.total, 60);
  // A smaller screen lets go of all it may, and what is still being made goes on.
  ledger.shrink(10);
  assert.deepEqual([released.at(-1), ledger.total], ["made", 30]);
});
