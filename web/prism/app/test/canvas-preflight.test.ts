// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a screen draws within: a model file held to the home's bounds from
// its header alone, a texture in one of three encodings, face tags that are
// whole or nothing, an asset's facts before a byte of it is asked for, and
// one ledger of what is on the graphics card.

import assert from "node:assert/strict";
import { test } from "node:test";

import { EXTENSIONS, type Inspected, inspectGlb, readGlb } from "../src/canvas/glb.ts";
import { ktx2Bytes, readKtx2 } from "../src/canvas/ktx2.ts";
import { DESK, HAND, Ledger, pixelRatio, preflightAsset, preflightScene, voxelGrid } from "../src/canvas/preflight.ts";
import { checked } from "../src/canvas/checked.ts";
import { surfaceAt, surfacesOf } from "../src/canvas/sculta.ts";
import type { Asset } from "../src/canvas/types.ts";
import { BLOB, GlbFile, SQUARE, glb, ktx2, model, png, view } from "./canvas.ts";

const refusedBy = (bytes: Uint8Array, budget = DESK): string => {
  const read = inspectGlb(bytes, budget, 16);
  return "refused" in read ? read.refused : "";
};
const inspected = (bytes: Uint8Array, budget = DESK): Inspected => {
  const read = inspectGlb(bytes, budget, 16);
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
  assert.deepEqual([read.triangles, read.vertices, read.geometry_bytes, read.texture_bytes, read.max_texture_edge, read.tags], [2, 4, 4 * 12 + 6 * 2, 0, 0, undefined]);
  const whole = square();
  assert.match(refusedBy(Uint8Array.from([...whole].with(0, 0x67).with(1, 0x67))), /not a glTF file/);
  assert.match(refusedBy(glb({ asset: {} }, undefined, { version: 1 })), /not glTF 2\.0/);
  assert.match(refusedBy(glb({ asset: {} }, undefined, { length: 9999 })), /length is not what it says/);
  assert.match(refusedBy(whole.subarray(0, whole.length - 4)), /length is not what it says/);
  assert.match(refusedBy(glb({}, undefined, { text: "[".repeat(65) + "]".repeat(65) })), /nested too deep/);
  assert.match(refusedBy(glb({}, undefined, { text: "{not json" })), /cannot be read/);
  // A second binary part is one too many.
  const twice = Uint8Array.from([...whole, 4, 0, 0, 0, 0x42, 0x49, 0x4e, 0, 0, 0, 0, 0]);
  new DataView(twice.buffer).setUint32(8, twice.length, true);
  assert.match(refusedBy(twice), /more than one binary part/);
  assert.match(refusedBy(new Uint8Array(DESK.asset_bytes + 1)), /larger than a canvas takes/);
});

test("the extensions there are number fourteen, and a file that requires another is refused whatever it is", () => {
  assert.equal(EXTENSIONS.length, 14);
  assert.deepEqual([...EXTENSIONS].sort(), ["KHR_materials_clearcoat", "KHR_materials_emissive_strength", "KHR_materials_ior", "KHR_materials_sheen", "KHR_materials_specular", "KHR_materials_transmission", "KHR_materials_unlit", "KHR_texture_basisu", "KHR_texture_transform", "VRM", "VRMC_materials_mtoon", "VRMC_node_constraint", "VRMC_springBone", "VRMC_vrm"]);
  for (const listed of EXTENSIONS) assert.equal(refusedBy(square((file) => (file.json.extensionsRequired = [listed]))), "", listed);
  // No name is taken for looking like one that is listed.
  for (const other of ["KHR_materials_volume", "KHR_materials_", "VRMC_vrm_animation", "KHR_lights_punctual", "EXT_texture_webp", "vrm", "*"]) assert.match(refusedBy(square((file) => (file.json.extensionsRequired = [other]))), /which is not drawn here/, other);
  for (const packed of ["KHR_draco_mesh_compression", "KHR_mesh_quantization", "EXT_meshopt_compression"]) assert.match(refusedBy(square((file) => (file.json.extensionsRequired = [packed]))), /packed geometry is not drawn here/, packed);
  // One that is only used, and is not listed, changes nothing: the file reads as core glTF.
  const used = inspected(square((file) => (file.json.extensionsUsed = ["KHR_materials_volume", "EXT_whatever"])));
  assert.deepEqual([used.triangles, used.vertices], [2, 4]);
});

test("a file names nothing outside itself: no address on a buffer or a picture, `data:` included", () => {
  assert.match(refusedBy(square((file) => (file.json.buffers[0].uri = "https://elsewhere.example/mesh.bin"))), /names data outside itself/);
  assert.match(refusedBy(square((file) => (file.json.buffers[0].uri = "data:application/octet-stream;base64,AAAA"))), /names data outside itself/);
  assert.match(refusedBy(square((file) => file.json.buffers.push({ byteLength: 4 }))), /names data outside itself/);
  assert.match(refusedBy(square((file) => (file.json.images = [{ uri: "data:image/png;base64,AAAA" }]))), /an address, not a picture/);
  assert.match(refusedBy(square((file) => (file.json.images = [{ uri: "cover.png" }]))), /an address, not a picture/);
});

test("every list lies inside its view and the file, every index names a point there is, and every point is somewhere", () => {
  assert.match(refusedBy(square((file) => (file.json.accessors[0].count = 400))), /reaches past its end/);
  assert.match(refusedBy(square((file) => (file.json.bufferViews[0].byteLength = 1 << 20))), /reaches past its end/);
  assert.match(refusedBy(square((file) => (file.json.accessors[1].count = 3_000_001))), /longer than 3,000,000/);
  assert.match(refusedBy(square((file) => (file.json.accessors[0].count = -1))), /no screen can work with/);
  assert.match(refusedBy(square((file) => (file.json.accessors[0].count = 2 ** 60))), /no screen can work with/);
  const far = new GlbFile();
  far.mesh(SQUARE.positions, [0, 1, 9]);
  assert.match(refusedBy(far.done()), /names a point it does not hold/);
  const nowhere = new GlbFile();
  nowhere.mesh([0, 0, 0, 1, 0, 0, Number.NaN, 1, 0], [0, 1, 2]);
  assert.match(refusedBy(nowhere.done()), /points is nowhere/);
  assert.match(refusedBy(square((file) => delete file.json.meshes[0].primitives[0].attributes.POSITION)), /no place for its points/);
  // A sparse list is held to the same views.
  assert.match(refusedBy(square((file) => (file.json.accessors[0].sparse = { count: 9, indices: { bufferView: 1, componentType: 5123 }, values: { bufferView: 0 } }))), /glTF has none of|reaches past/);
});

test("the parts of a file are a tree, and its counts are the home's own", () => {
  assert.match(refusedBy(square((file) => (file.json.nodes[0].children = [0]))), /not a tree/);
  assert.match(refusedBy(square((file) => file.json.nodes.push({ children: [0] }, { children: [0] }))), /not a tree/);
  assert.match(refusedBy(square((file) => file.json.nodes.push({ children: [2] }, { children: [1] }))), /not a tree/);
  assert.match(refusedBy(square((file) => (file.json.nodes = Array.from({ length: 4097 }, () => ({}))))), /4,097 parts, and 4,096 is the most/);
  assert.match(refusedBy(square((file) => (file.json.materials = Array.from({ length: 257 }, () => ({}))))), /257 materials/);
  assert.match(refusedBy(square((file) => (file.json.skins = [{ joints: Array.from({ length: 257 }, () => 0) }]))), /257 joints in one skeleton/);
  assert.match(refusedBy(square((file) => (file.json.animations = Array.from({ length: 65 }, () => ({ channels: [], samplers: [] }))))), /65 movements/);
  assert.match(refusedBy(square((file) => (file.json.meshes[0].primitives[0].targets = Array.from({ length: 129 }, () => ({}))))), /129 shapes of one mesh/);
  assert.match(refusedBy(square((file) => (file.json.extensions = { VRMC_springBone: { springs: Array.from({ length: 257 }, () => ({})) } }))), /257 springs/);
  const endless = new GlbFile();
  endless.mesh(SQUARE.positions, SQUARE.indices);
  endless.json.materials = [{ emissiveFactor: ["endless", 0, 0] }];
  assert.match(refusedBy(endless.done((text) => text.replace('"endless"', "1e999"))), /a number that is none/);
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
  assert.deepEqual([inspected(bytes).triangles, inspected(bytes).geometry_bytes], [920, 2760 * 12 + 2760 * 2]);
  assert.match(refusedBy(bytes, { ...DESK, asset_triangles: 919 }), /920 triangles, and 919 is the most/);
  assert.match(refusedBy(bytes, { ...DESK, asset_vertices: 2759 }), /2,760 points/);
  assert.match(refusedBy(bytes, { ...DESK, asset_geometry_bytes: 38_639 }), /more memory than this screen gives one model/);
  assert.match(refusedBy(bytes, { ...DESK, asset_bytes: bytes.length - 1 }), /larger than a canvas takes/);
  // The same mesh drawn by two parts counts twice.
  big.json.nodes.push({ mesh: 0 });
  assert.equal(inspected(big.done()).triangles, 1840);
});

test("a picture inside a file is sized from its own first bytes, charged, and scaled down by a hand", () => {
  const pictured = (width: number, height: number) => square((file) => (file.json.images = [{ bufferView: file.bytes(png(width, height)), mimeType: "image/png" }]));
  const desk = inspected(pictured(4096, 1024));
  assert.deepEqual([desk.max_texture_edge, desk.pictures[0]?.shrink, desk.texture_bytes], [4096, 1, Math.ceil((4096 * 1024 * 4 * 4) / 3)]);
  const hand = inspected(pictured(4096, 1024), HAND);
  assert.deepEqual([hand.pictures[0]?.shrink, hand.texture_bytes], [2, Math.ceil((2048 * 512 * 4 * 4) / 3)]);
  assert.match(refusedBy(pictured(4097, 16)), /larger than 4096 pixels an edge/);
  assert.match(refusedBy(pictured(4096, 4096), { ...DESK, asset_texture_bytes: 1024 }), /pictures take more memory/);
  assert.match(refusedBy(square((file) => (file.json.images = [{ bufferView: file.bytes(Uint8Array.from([1, 2, 3, 4, 5, 6, 7, 8])) }]))), /no kind that is drawn here/);
  const basis = inspected(square((file) => (file.json.images = [{ bufferView: file.bytes(ktx2({ width: 256, height: 256 })) }])));
  assert.deepEqual([basis.pictures[0]?.media, basis.texture_bytes], ["ktx2", 64 * 64 * 16]);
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
  assert.match(whyNot(ktx2({ packed: (blocks) => blocks * 16 - 16 })), /not the size its dimensions give/);
  // UASTC under Zstandard: what it unpacks to is fixed, whatever it weighs packed.
  const packed = readsKtx2(ktx2({ scheme: 2 }));
  assert.equal("ok" in packed && packed.ok.encoding, "uastc_zstd");
  assert.match(whyNot(ktx2({ scheme: 2, unpacked: (blocks) => blocks * 16 + 1 })), /not the size its dimensions give/);
  // ETC1S under BasisLZ: every level says 0, as KTX2 requires, and its global data is in the file.
  const basis = readsKtx2(ktx2({ scheme: 1, model: 163, levels: 2 }));
  assert.deepEqual("ok" in basis && [basis.ok.encoding, basis.ok.blocks], ["etc1s", [256, 64]]);
  assert.match(whyNot(ktx2({ scheme: 1, model: 163, unpacked: (blocks) => blocks * 16 })), /not the size its dimensions give/);
  assert.match(whyNot(ktx2({ scheme: 1, model: 163, sgd: 0 })), /lacks what unpacks it/);
  // Any other pairing is no encoding there is.
  for (const [scheme, colour] of [[1, 166], [0, 163], [2, 163], [3, 166], [0, 1]] as const) assert.match(whyNot(ktx2({ scheme, model: colour })), /encoded in a way that is not drawn here/);
});

test("a KTX2 texture has edges of a multiple of four, at most thirteen levels and no more than its size can have, and lies inside its file", () => {
  assert.match(whyNot(ktx2({ width: 66 })), /not multiples of four/);
  assert.match(whyNot(ktx2({ width: 8192, height: 8192 })), /larger than 4096 pixels/);
  assert.match(whyNot(ktx2({ width: 64, height: 64 }), 32), /larger than 32 pixels/);
  assert.match(whyNot(ktx2({ width: 64, height: 64, levels: 8 })), /more levels than its size can have/);
  assert.equal(whyNot(ktx2({ width: 4096, height: 4096, levels: 13, scheme: 2 })), "");
  assert.match(whyNot(ktx2({ width: 4096, height: 4096, levels: 14, scheme: 2 })), /more levels/);
  assert.match(whyNot(ktx2({ vkFormat: 37 })), /format that is not drawn here/);
  assert.match(whyNot(ktx2({ faces: 6 })), /not a flat picture/);
  assert.match(whyNot(ktx2().subarray(0, 200)), /reaches past the end/);
  assert.equal(whyNot(ktx2({ notes: { KTXorientation: "rd", KTXswizzle: "rgba", KTXwriter: "a test" } })), "");
  assert.match(whyNot(ktx2({ notes: { KTXorientation: "ru" } })), /other way up/);
  assert.match(whyNot(ktx2({ notes: { KTXswizzle: "bgra" } })), /swaps its channels/);
  // What it is charged is the format this device picked: a block's blocks count is the ceiling of its edges over four.
  const odd = readKtx2(ktx2({ width: 20, height: 12, levels: 3, scheme: 2 }), 4096);
  assert.deepEqual(odd.blocks, [5 * 3, 3 * 2, 2 * 1]);
  assert.deepEqual([8, 16, 64].map((block) => ktx2Bytes(odd, block as 8 | 16 | 64)), [23 * 8, 23 * 16, 23 * 64]);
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
    ["runs that do not add up to the triangles", tagged(faces, [[1, 1]])],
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
    assert.deepEqual([read.tags, read.triangles, surfaceAt(read.tags, 0, 0, 0)], [undefined, 4, undefined], what);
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
  assert.deepEqual(fits(model({ texture_bytes: 4096 })), { ok: { shrink: 1, texture_bytes: 4096, geometry_bytes: 1024, triangles: 12 } });
  assert.match(refused(model({ size: 20_000_001 })), /20,000,001 bytes, and 20,000,000 is the most/);
  assert.match(refused(model({}, { triangles: 500_001 })), /500,001 triangles, and this screen draws 500,000/);
  assert.match(refused(model({}, { vertices: 1_000_001 })), /points/);
  assert.match(refused(model({}, { geometry_bytes: 96 * 1024 * 1024 + 1 })), /shape takes more memory/);
  assert.match(refused(model({}, { nodes: 4097 })), /parts/);
  assert.match(refused(model({}, { morphs: 129 })), /shapes of one mesh/);
  // A hand draws less, of the very same facts.
  for (const [of, says] of [[{ triangles: 200_001 }, /triangles/], [{ vertices: 400_001 }, /points/], [{ plays: 33 }, /movements/], [{ joints: 129 }, /joints/], [{ geometry_bytes: 32 * 1024 * 1024 + 1 }, /shape takes more memory/]] as const) {
    assert.deepEqual([refused(model({}, of)), says.test(refused(model({}, of), HAND))], ["", true]);
  }
});

test("a hand decides from the longest edge inside a model what it would scale down, and whether it then fits", () => {
  const MiB = 1024 * 1024;
  const hand = (asset: Asset, block: 8 | 16 | 64 = 16) => preflightAsset(asset, HAND, block);
  // Within a hand's edge, nothing is scaled.
  assert.deepEqual(hand(model({ texture_bytes: 60 * MiB }, { max_texture_edge: 2048 })), { ok: { shrink: 1, texture_bytes: 60 * MiB, geometry_bytes: 1024, triangles: 12 } });
  // Past it, it is halved until it fits, and the model is charged for what is left.
  const scaled = hand(model({ texture_bytes: 200 * MiB }, { max_texture_edge: 4096 }));
  assert.deepEqual("ok" in scaled && [scaled.ok.shrink, scaled.ok.texture_bytes], [2, 50 * MiB]);
  // Even at its least it would not fit: no file is asked for.
  const over = hand(model({ texture_bytes: 300 * MiB }, { max_texture_edge: 4096 }));
  assert.match("refused" in over ? over.refused : "", /pictures take more memory than this screen gives one model/);
  assert.match((preflightAsset(model({}, { max_texture_edge: 4097 }), DESK, 16) as { refused: string }).refused, /4,097 pixels an edge, and 4,096 is the most/);
  // A texture of its own costs what this device's format takes: half, the same, or four times what the home counted.
  const texture: Asset = { asset: "wood", blob: BLOB, media: "ktx2", size: 9000, texture_bytes: 16 * MiB, width: 2048, height: 2048 };
  assert.deepEqual(([8, 16, 64] as const).map((block) => (preflightAsset(texture, DESK, block) as { ok: { texture_bytes: number } }).ok.texture_bytes), [8 * MiB, 16 * MiB, 64 * MiB]);
  assert.match((preflightAsset({ ...texture, texture_bytes: 60 * MiB }, DESK, 64) as { refused: string }).refused, /pictures take more memory/);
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
  assert.match(refused({ ...hut, fills: [{ from: { x: 0, y: 0, z: 0 }, to: { x: 1, y: 1, z: 1 }, block: "stone" }] }), /a block it does not name: stone/);
  const solid = { ...hut, fills: [{ from: { x: 0, y: 0, z: 0 }, to: { x: 63, y: 63, z: 31 }, block: "plank" }] };
  assert.deepEqual([refused(solid), /131,072 blocks standing, and this screen draws 65,536/.test(refused(solid, HAND))], ["", true]);
});

test("a scene is held to its sum, and what does not fit of it is a placeholder that says why", () => {
  const asset = model({}, { triangles: 300_000 });
  const of = (node: string, is: object, more: object = {}) => view(node, is as never, more);
  const nodes = [of("a", { model: { asset: "bracket_r4" } }), of("b", { model: { asset: "bracket_r4" } }), of("gone", { model: { asset: "nowhere" } }), of("grid", { solid: { form: "sphere", size: { x: 1, y: 1, z: 1 }, again: { count: { x: 200, y: 100, z: 1 }, step: { x: 1, y: 1, z: 1 } } } }), of("box", { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 } } })];
  const assetOf = (node: { is: object }) => ((node.is as { model?: { asset: string } }).model?.asset === "bracket_r4" ? asset : undefined);
  const desk = preflightScene(nodes, assetOf, DESK, 16);
  assert.deepEqual([desk.refused, [...desk.placeholders], desk.triangles, [...desk.blobs.keys()]], [undefined, [["gone", "Its model is not on this canvas."], ["grid", "It is copied 20,000 times, and this screen draws 10,000."]], 600_012, [BLOB]]);
  // Two uses of an asset count twice against a scene's triangles: a hand has no room for both.
  const hand = preflightScene(nodes, assetOf, HAND, 16);
  assert.deepEqual([...hand.placeholders.keys()], ["a", "b", "gone", "grid"]);
  const sum = preflightScene([of("a", { model: { asset: "bracket_r4" } }), of("b", { model: { asset: "bracket_r4" } })], () => model({}, { triangles: 150_000 }), { ...HAND, scene_triangles: 299_999 }, 16);
  assert.match(sum.refused ?? "", /300,000 triangles, and this screen draws 299,999/);
  assert.match(preflightScene(Array.from({ length: 9 }, (_, nth) => of(`l${nth}`, { light: { form: "point" } })), () => undefined, DESK, 16).refused ?? "", /more than 8 lights/);
  assert.match(preflightScene(Array.from({ length: 1001 }, (_, nth) => of(`n${nth}`, { camera: {} })), () => undefined, DESK, 16).refused ?? "", /1,001 things, and 1,000 is the most/);
  assert.match(preflightScene([of("m", { model: { recipe: { made_with: "sculta", source: "box(1)" } } })], () => undefined, DESK, 16).placeholders.get("m") ?? "", /not been made yet/);
});

test("one ledger counts what is on the graphics card, and what would pass it releases the scenes looked at longest ago", () => {
  const MiB = 1024 * 1024;
  assert.deepEqual([DESK.ledger_bytes, HAND.ledger_bytes], [512 * MiB, 192 * MiB]);
  const ledger = new Ledger(HAND.ledger_bytes);
  const released: string[] = [];
  const release = (scene: string) => void released.push(scene);
  assert.ok(ledger.reserve("yard", 80 * MiB, release) && ledger.reserve("hall", 60 * MiB, release) && ledger.reserve("lab", 40 * MiB, release));
  ledger.viewed("yard");
  // The hall was looked at longest ago: it goes first, and that is enough.
  assert.equal(ledger.reserve("lab", 30 * MiB, release), true);
  assert.deepEqual([released, ledger.total, ledger.of("lab"), ledger.of("hall")], [["hall"], 150 * MiB, 70 * MiB, 0]);
  // What would not fit even alone is not made, and nothing is released for it.
  assert.equal(ledger.reserve("yard", 193 * MiB, release), false);
  assert.deepEqual([released, ledger.total], [["hall"], 150 * MiB]);
  // What fits only once every other scene is gone releases them all, and never the scene that asks.
  assert.equal(ledger.reserve("lab", 100 * MiB, release), true);
  assert.deepEqual([released, ledger.total, ledger.of("lab")], [["hall", "yard"], 170 * MiB, 170 * MiB]);
  assert.equal(ledger.reserve("lab", 23 * MiB, release), false);
  assert.equal(ledger.reserve("lab", Number.NaN, release), false);
  ledger.release("lab");
  assert.equal(ledger.total, 0);
});

test("the budgets are the home's bounds on a desk and less in a hand, and a screen is drawn at twice its pixels at most", () => {
  const MiB = 1024 * 1024;
  assert.deepEqual([DESK.asset_triangles, DESK.scene_triangles, DESK.asset_vertices, DESK.texture_edge, DESK.voxel_fills, DESK.asset_geometry_bytes, DESK.scene_geometry_bytes, DESK.asset_texture_bytes, DESK.scene_texture_bytes], [500_000, 1_500_000, 1_000_000, 4096, 300, 96 * MiB, 256 * MiB, 192 * MiB, 256 * MiB]);
  assert.deepEqual([HAND.asset_triangles, HAND.scene_triangles, HAND.asset_vertices, HAND.texture_edge, HAND.voxel_fills, HAND.asset_geometry_bytes, HAND.scene_geometry_bytes, HAND.asset_texture_bytes, HAND.scene_texture_bytes], [200_000, 400_000, 400_000, 2048, 300, 32 * MiB, 96 * MiB, 64 * MiB, 96 * MiB]);
  assert.deepEqual([1, 1.5, 2, 3, 0.5].map(pixelRatio), [1, 1.5, 2, 2, 1]);
  assert.deepEqual(readGlb(glb({ asset: { version: "2.0" } })), { json: { asset: { version: "2.0" } }, bin: undefined });
});
