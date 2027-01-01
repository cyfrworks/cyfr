// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How a picture is laid on what is drawn: which way up, read how, in which
// colours, and how many times the graphics card comes to hold it. What the
// ledger is charged is counted from a file's header, and is held here to the
// textures the renderer makes of that file.

import assert from "node:assert/strict";
import { test } from "node:test";

import { LinearFilter, LinearMipmapLinearFilter, LinearMipmapNearestFilter, Mesh, type MeshStandardMaterial, NearestFilter, NearestMipmapLinearFilter, NearestMipmapNearestFilter, NoColorSpace, RGBAFormat, SRGBColorSpace, Texture, Vector2 } from "three";

import { inspectGlb, picture } from "../src/canvas/glb.ts";
import { type Model, buildModel, textureOf } from "../src/canvas/gltf3d.ts";
import { Laid } from "../src/canvas/laid3d.ts";
import { DESK } from "../src/canvas/preflight.ts";
import { buildScene } from "../src/canvas/scene3d.ts";
import type { NodeView } from "../src/canvas/types.ts";
import { BLOB, GlbFile, SQUARE, ktx2, png, view } from "./canvas.ts";
import { EDGE } from "./card.ts";

const plain = { format: RGBAFormat, width: 4, height: 4, levels: [{ data: new Uint8Array(64), width: 4, height: 4 }] };
/** Every slot a material has for a texture, and whether it is a colour's. */
const SLOTS: [(index: number) => object, colour: boolean][] = [
  [(index) => ({ pbrMetallicRoughness: { baseColorTexture: { index } } }), true],
  [(index) => ({ pbrMetallicRoughness: { metallicRoughnessTexture: { index } } }), false],
  [(index) => ({ normalTexture: { index } }), false],
  [(index) => ({ occlusionTexture: { index } }), false],
  [(index) => ({ emissiveTexture: { index } }), true],
  [(index) => ({ extensions: { KHR_materials_specular: { specularTexture: { index } } } }), false],
  [(index) => ({ extensions: { KHR_materials_specular: { specularColorTexture: { index } } } }), true],
  [(index) => ({ extensions: { KHR_materials_clearcoat: { clearcoatTexture: { index } } } }), false],
  [(index) => ({ extensions: { KHR_materials_clearcoat: { clearcoatRoughnessTexture: { index } } } }), false],
  [(index) => ({ extensions: { KHR_materials_clearcoat: { clearcoatNormalTexture: { index } } } }), false],
  [(index) => ({ extensions: { KHR_materials_sheen: { sheenColorTexture: { index } } } }), true],
  [(index) => ({ extensions: { KHR_materials_sheen: { sheenRoughnessTexture: { index } } } }), false],
  [(index) => ({ extensions: { KHR_materials_transmission: { transmissionTexture: { index } } } }), false],
];

/** A square of `materials`, each on a part of its own. */
function square(images: Uint8Array[], more: object, materials: object[]): Uint8Array {
  const file = new GlbFile();
  for (const nth of materials.keys()) file.mesh(SQUARE.positions, SQUARE.indices, { primitive: { material: nth, attributes: { POSITION: file.list(new Float32Array(SQUARE.positions), "VEC3"), TEXCOORD_0: file.list(new Float32Array([0, 1, 1, 1, 1, 0, 0, 0]), "VEC2") } } });
  Object.assign(file.json, { images: images.map((bytes) => ({ bufferView: file.bytes(bytes) })), materials, ...more });
  file.json.scenes[0].nodes = [...materials.keys()];
  return file.done();
}
async function made(bytes: Uint8Array, reads: (media: string) => boolean = () => true) {
  const read = inspectGlb(bytes, DESK, 16, EDGE);
  if ("refused" in read) throw new Error(read.refused);
  return { file: read.ok, model: await buildModel(read.ok, async ({ media }) => (reads(media) ? { ...plain } : undefined as never)) };
}
/** Every texture the parts of a model are drawn with. */
function textures(model: Model): Texture[] {
  const found = new Set<Texture>();
  model.instance().root.traverse((object) => {
    if (object instanceof Mesh) for (const value of Object.values(object.material as object)) if (value instanceof Texture) found.add(value);
  });
  return [...found];
}
/** How many the graphics card comes to hold: three makes one there for each picture and each way of reading it (`getTextureCacheKey`). */
const held = (all: Texture[]) => new Set(all.map((one) => [one.source.uuid, one.wrapS, one.wrapT, one.magFilter, one.minFilter, one.anisotropy, one.format, one.type, one.generateMipmaps, one.premultiplyAlpha, one.flipY, one.unpackAlignment, one.colorSpace].join())).size;

test("a file's picture is charged once for each texture the graphics card makes of it: by how it is read, and in which colours", async () => {
  const image = ktx2({ width: 16, height: 8 });
  const once = 4 * 2 * 16;
  const colour = (index: number) => ({ pbrMetallicRoughness: { baseColorTexture: { index } } });
  const two = [{ source: 0, sampler: 0 }, { source: 0, sampler: 1 }];
  for (const [what, more, materials, times] of [
    ["one texture, named by two materials", { textures: [{ source: 0 }] }, [colour(0), colour(0)], 1],
    ["two textures that are read alike, one by saying nothing", { samplers: [{ minFilter: 9987, magFilter: 9729, wrapS: 10497 }, {}], textures: two }, [colour(0), colour(1)], 1],
    ["two that differ in a filter", { samplers: [{ minFilter: 9729 }, { minFilter: 9987 }], textures: two }, [colour(0), colour(1)], 2],
    ["two that differ in how they repeat", { samplers: [{ wrapT: 33071 }, { wrapT: 33648 }], textures: two }, [colour(0), colour(1)], 2],
    ["one read as a colour and as figures", { textures: [{ source: 0 }] }, [{ ...colour(0), normalTexture: { index: 0 } }], 2],
    ["one laid in two places", { textures: [{ source: 0 }] }, [colour(0), { pbrMetallicRoughness: { baseColorTexture: { index: 0, extensions: { KHR_texture_transform: { offset: [0.5, 0] } } } } }], 1],
    ["one that nothing lights", { textures: two, samplers: [{ minFilter: 9729 }, {}] }, [{ ...colour(0), emissiveTexture: { index: 1 }, extensions: { KHR_materials_unlit: {} } }], 1],
  ] as [string, object, object[], number][]) {
    const { file, model } = await made(square([image], more, materials));
    assert.deepEqual([file.pictures[0]?.uploads, held(textures(model)), file.texture_bytes, model.texture_bytes], [times, times, once * times, once * times], what);
  }
  // One that nothing is drawn with is held, and charged, once.
  const { file } = await made(square([image], { textures: [{ source: 0 }] }, [{}]));
  assert.deepEqual([file.pictures[0]?.uploads, file.texture_bytes], [1, once]);
});

test("a texture is laid by any of a mesh's first four sets of places, and by another is left out, said to be, and charged as one that nothing is drawn with", async () => {
  const moved = (texCoord: number) => ({ extensions: { KHR_texture_transform: { texCoord } } });
  const laid = (more: object) => {
    const file = new GlbFile();
    file.mesh(SQUARE.positions, SQUARE.indices, { primitive: { material: 0 } });
    const { attributes } = file.json.meshes[0].primitives[0];
    for (let set = 0; set < 6; set++) attributes[`TEXCOORD_${set}`] = file.list(new Float32Array(8).fill(set / 8), "VEC2");
    Object.assign(file.json, { images: [{ bufferView: file.bytes(png(8, 8)) }], textures: [{ source: 0 }], materials: [{ pbrMetallicRoughness: { baseColorTexture: { index: 0, ...more } } }] });
    return made(file.done());
  };
  for (const [more, set] of [[{}, 0], [{ texCoord: 1 }, 1], [{ texCoord: 2 }, 2], [{ texCoord: 3 }, 3], [{ texCoord: 4 }], [{ texCoord: 5 }], [{ texCoord: 5, ...moved(2) }, 2], [moved(3), 3], [moved(4)]] as [object, number?][]) {
    const { file, model } = await laid(more);
    const what = JSON.stringify(more);
    assert.deepEqual([textures(model).map(({ channel }) => channel), model.missing], [set === undefined ? [] : [set], set === undefined ? ["One of its pictures is laid out in a way that is not drawn here."] : []], what);
    assert.equal(file.pictures[0]?.uploads, 1);
    // Each set it can be laid by is sent with the mesh, as its file has it.
    const [mesh] = model.instance().root.getObjectsByProperty("isMesh", true) as Mesh[];
    assert.deepEqual(["uv", "uv1", "uv2", "uv3", "uv4"].map((name) => mesh?.geometry.getAttribute(name)?.getX(0)), [0, 1 / 8, 2 / 8, 3 / 8, undefined], what);
  }
});

test("every place a material has for a texture is counted as it is drawn, whether it is a colour's or not", async () => {
  for (const [nth, [says, colour]] of SLOTS.entries()) {
    // Beside a base colour of the same picture, one more that is a colour's is the same texture, and one of figures is another.
    const other = says(0) as { pbrMetallicRoughness?: object };
    const { file, model } = await made(square([png(8, 8)], { textures: [{ source: 0 }] }, [{ ...other, pbrMetallicRoughness: { baseColorTexture: { index: 0 }, ...other.pbrMetallicRoughness } }]));
    assert.deepEqual([file.pictures[0]?.uploads, held(textures(model))], colour ? [1, 1] : [2, 2], `${nth}`);
    assert.ok(textures(model).length > 1 || nth === 0, `${nth}: it is drawn with`);
  }
});

test("pictures past what a model may take are refused by what they take in all, and one that cannot be read takes nothing", async () => {
  const colour = (index: number) => ({ pbrMetallicRoughness: { baseColorTexture: { index } } });
  const twice = { samplers: [{ minFilter: 9729 }, {}], textures: [{ source: 0, sampler: 0 }, { source: 0, sampler: 1 }, { source: 1 }] };
  const bytes = square([ktx2({ width: 16, height: 16 }), png(16, 16)], twice, [colour(0), colour(1), colour(2)]);
  const [block, pixels] = [16 * 16, Math.ceil((16 * 16 * 4 * 4) / 3)];
  assert.ok("refused" in inspectGlb(bytes, { ...DESK, asset_texture_bytes: 2 * block + pixels - 1 }, 16, EDGE));
  assert.ok("ok" in inspectGlb(bytes, { ...DESK, asset_texture_bytes: 2 * block + pixels }, 16, EDGE));
  assert.equal((await made(bytes)).model.texture_bytes, 2 * block + pixels);
  const { model } = await made(bytes, (media) => media !== "ktx2");
  assert.deepEqual([model.texture_bytes, model.missing], [pixels, ["One of its compressed textures could not be read."]]);
});

test("a texture is read by the filter its file names, each of glTF's own, and by the smoothest where it names none", async () => {
  for (const [said, is] of [[9728, NearestFilter], [9729, LinearFilter], [9984, NearestMipmapNearestFilter], [9985, LinearMipmapNearestFilter], [9986, NearestMipmapLinearFilter], [9987, LinearMipmapLinearFilter], [undefined, LinearMipmapLinearFilter], [7, LinearMipmapLinearFilter]] as const) {
    const { model } = await made(square([png(8, 8)], { samplers: [{ ...(said === undefined ? {} : { minFilter: said }) }], textures: [{ source: 0, sampler: 0 }] }, [{ pbrMetallicRoughness: { baseColorTexture: { index: 0 } } }]));
    assert.deepEqual(textures(model).map(({ minFilter, magFilter }) => [minFilter, magFilter]), [[is, LinearFilter]], `${said}`);
  }
});

test("a KTX2 texture says whether its colours are linear, and is drawn in the ones it says", async () => {
  assert.deepEqual([2, 1, 0].map((transfer) => picture(ktx2({ transfer }), DESK, 16).ktx2?.srgb), [true, false, false]);
  const base = { pbrMetallicRoughness: { baseColorTexture: { index: 0 } } };
  const spaces = async (image: Uint8Array) => textures((await made(square([image], { textures: [{ source: 0 }] }, [{ ...base, normalTexture: { index: 0 } }]))).model).map(({ colorSpace }) => colorSpace).sort();
  assert.deepEqual(await spaces(ktx2({ transfer: 2 })), [NoColorSpace, SRGBColorSpace]);
  assert.deepEqual(await spaces(ktx2({ transfer: 1 })), [NoColorSpace, NoColorSpace]);
  // Its colours and its figures are one texture then, and it is charged as one.
  const { file, model } = await made(square([ktx2({ transfer: 1 })], { textures: [{ source: 0 }] }, [{ ...base, normalTexture: { index: 0 } }]));
  assert.deepEqual([file.pictures[0]?.uploads, held(textures(model))], [1, 1]);
});

// ── a scene's own materials ───────────────────────────────

const within = (node: string, is: NodeView["is"]) => view(node, is, { inside: "yard" });
const solid = (node: string, material: object) => within(node, { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 }, material: { texture: "flag", ...material } } });

/** A scene of `nodes` drawn with one picture, and the material each node's first mesh has. */
async function scene(nodes: NodeView[], flag = textureOf({ ...plain }), laid = new Laid(flag)) {
  const { file, model } = await made(square([png(8, 8)], { textures: [{ source: 0 }] }, [{ pbrMetallicRoughness: { baseColorTexture: { index: 0 } } }]));
  const built = buildScene({ scene: view("yard", { scene: {} }), nodes, skipped: new Set(), budget: DESK, colour: () => "#888888", model: () => ({ model, file, blob: BLOB, tags: undefined }), pictures: new Map([["flag", laid]]) });
  const of = (node: string): MeshStandardMaterial => {
    let found: MeshStandardMaterial | undefined;
    built.scene.traverse((object) => {
      if (object instanceof Mesh && object.userData.owner?.node === node) found ??= object.material as MeshStandardMaterial;
    });
    return found ?? assert.fail(`${node} is not drawn`);
  };
  return { built, flag, laid, of };
}
/** Which row of the picture a place shows, from the top at 0 to the bottom at 1. */
const row = (material: MeshStandardMaterial, v: number) => {
  material.map?.updateMatrix();
  return material.map?.transformUv(new Vector2(0.25, v)).y;
};

test("a picture stands upright on a shape, whose places count from the bottom, and on a model's part, whose places are its file's and count from the top", async () => {
  const { of } = await scene([solid("box", {}), within("own", { model: { asset: "plate" } }), within("plate", { model: { asset: "plate", parts: [{ node_index: 0, material: { texture: "flag" } }] } })]);
  // The top of a box is where its v is 1, and the top of a file's square is where its v is 0. Each shows the picture's first row.
  assert.deepEqual([row(of("box"), 1), row(of("box"), 0)], [0, 1]);
  assert.deepEqual([row(of("plate"), 0), row(of("plate"), 1)], [0, 1]);
  assert.deepEqual([row(of("own"), 0), row(of("own"), 1)], [0, 1]);
});

test("each material reads a shared picture its own way: one that is blocky leaves the others smooth, and the picture as it was", async () => {
  const nodes = [solid("blocky", { blocky: true }), solid("smooth", {}), within("part", { model: { asset: "plate", parts: [{ node_index: 0, material: { texture: "flag" } }] } })];
  for (const order of [nodes, [...nodes].reverse()]) {
    const { built, flag, laid, of } = await scene(order);
    assert.deepEqual(["blocky", "smooth", "part"].map((node) => [of(node).map?.magFilter, of(node).map?.minFilter]), [[NearestFilter, NearestFilter], [flag.magFilter, flag.minFilter], [flag.magFilter, flag.minFilter]]);
    assert.notEqual(flag.magFilter, NearestFilter);
    assert.deepEqual([flag.repeat.y, flag.offset.y], [1, 0]);
    // They are one picture, and the graphics card holds it twice: once for each way it is read.
    const maps = ["blocky", "smooth", "part"].map((node) => of(node).map as Texture);
    assert.deepEqual([new Set(maps.map(({ source }) => source)).size, held(maps)], [1, 2]);
    // They end with the picture, and not with one making of the scene.
    const ended: Texture[] = [];
    for (const one of maps) one.addEventListener("dispose", () => void ended.push(one));
    built.dispose();
    assert.equal(ended.length, 0);
    laid.dispose();
    assert.deepEqual(new Set(ended), new Set(maps));
  }
});

test("a scene that is made anew is drawn with the textures it had: none is put on the graphics card again, and a way of reading one that is no more is let go of", async () => {
  const [first, ended]: [Awaited<ReturnType<typeof scene>>, string[]] = [await scene([solid("one", {}), solid("two", { blocky: true })]), []];
  const { flag, laid } = first;
  const maps = ["one", "two"].map((node) => first.of(node).map as Texture);
  const was = maps.map(({ version, source }) => [version, source.version]);
  for (const [nth, map] of maps.entries()) map.addEventListener("dispose", () => void ended.push(["smooth", "blocky"][nth] as string));
  // The last drawing goes before the new one is made, as the stage has it.
  first.built.dispose();
  const second = await scene([solid("one", { rough: 100 }), solid("two", { blocky: true }), solid("three", {})], flag, laid);
  assert.deepEqual(["one", "two", "three"].map((node) => maps.indexOf(second.of(node).map as Texture)), [0, 1, 0]);
  assert.deepEqual([maps.map(({ version, source }) => [version, source.version]), ended], [was, []]);
  second.built.dispose();
  const third = await scene([solid("one", {})], flag, laid);
  assert.deepEqual([third.of("one").map, ended], [maps[0], ["blocky"]]);
});

test("a solid is seen through by its opacity alone: one of full opacity covers whatever its picture's alpha says, and one of less is blended", async () => {
  const { of } = await scene([solid("full", {}), solid("said", { opacity: 1000 }), solid("less", { opacity: 999 })]);
  assert.deepEqual(["full", "said", "less"].map((node) => [of(node).transparent, of(node).opacity, of(node).depthWrite, of(node).alphaTest]), [[false, 1, true, 0], [false, 1, true, 0], [true, 0.999, true, 0]]);
});
