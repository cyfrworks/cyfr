// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The files a canvas may show, read as their home reads them. Beside each
// of the shared files stands what the home's inspector finds in it, or that
// it takes none of it (canvas.md §4.11). This application's own reader comes
// to the same verdict of every one, and to the same facts, and makes each
// model it takes ready to draw.

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync, readdirSync } from "node:fs";
import { test } from "node:test";

import { Mesh, RGBAFormat, Texture } from "three";

import { checked } from "../src/canvas/checked.ts";
import { type Inspected, inspectGlb, picture, uploadBytes } from "../src/canvas/glb.ts";
import { type Decode, buildModel } from "../src/canvas/gltf3d.ts";
import { DESK, preflightAsset } from "../src/canvas/preflight.ts";
import type { Asset, ModelFacts, Part } from "../src/canvas/types.ts";
import { EDGE } from "./card.ts";

interface Told {
  file: string;
  asset?: Asset;
  parts?: Part[];
  plays?: string[];
  refused?: string;
}

const FOLDER = new URL("../../../../tests/fixtures/canvas_assets/", import.meta.url);
const INDEX = "index.json";
const files = JSON.parse(readFileSync(new URL(INDEX, FOLDER), "utf8")).files as Told[];
const bytesOf = (file: string) => new Uint8Array(readFileSync(new URL(file, FOLDER)));
const isModel = (file: string) => /\.(glb|vrm)$/.test(file);

/** The bytes a home counts a compressed block at. */
const BLOCK = 16;
/** A name as it is told: one of 1 to 128 characters, or none. */
const told = (name: string | undefined): string | undefined => (name !== undefined && name !== "" && [...name].length <= 128 ? name : undefined);
const most = (counts: number[]) => Math.max(0, ...counts);

/** What this application finds in a model, by the names its home gives the same facts. */
function factsOf({ json, tags, ...read }: Inspected): ModelFacts {
  const nodes = json.nodes ?? [];
  return {
    drawn: read.drawn,
    vertices: read.vertices,
    geometry_bytes: read.geometry_bytes,
    max_texture_edge: read.max_texture_edge,
    nodes: nodes.length,
    parts: nodes.filter(({ mesh }) => mesh !== undefined).length,
    plays: (json.animations ?? []).length,
    joints: most((json.skins ?? []).map(({ joints }) => joints.length)),
    morphs: most((json.meshes ?? []).flatMap(({ primitives }) => primitives.map(({ targets }) => (targets ?? []).length))),
    surfaces: tags !== undefined,
    low: read.low,
    high: read.high,
  };
}

/** Any picture, as an engine that reads it would hand it over. */
const decodes = (async () => ({ format: RGBAFormat, width: 4, height: 4, levels: [{ data: new Uint8Array(64), width: 4, height: 4 }] })) as unknown as Decode;

/** Makes a model ready to draw, with all that moves in it and all it is drawn with being there. */
async function draws(file: Inspected): Promise<void> {
  const model = await buildModel(file, decodes);
  const { root, clips, dispose } = model.instance();
  for (const { name } of clips.flatMap(({ tracks }) => tracks)) {
    const [uuid, property] = name.split(".") as [string, string];
    const moved = root.getObjectByProperty("uuid", uuid) as unknown as Record<string, unknown> | undefined;
    assert.ok(moved?.[property], `it moves the ${property} of what has none`);
  }
  root.traverse((object) => {
    if (!(object instanceof Mesh)) return;
    // A shader knows a set of texture places only by a list that is sent with the mesh.
    for (const texture of Object.values(object.material as object)) if (texture instanceof Texture) assert.ok(object.geometry.getAttribute(["uv", "uv1", "uv2", "uv3"][texture.channel] ?? "none"), `it lays a texture by set ${texture.channel}`);
  });
  dispose();
  model.dispose();
}

test("every shared file has its verdict, and every verdict its file", () => {
  assert.deepEqual(files.map(({ file }) => file).sort(), readdirSync(FOLDER).filter((file) => file !== INDEX).sort());
  assert.deepEqual(files.filter(({ asset, refused }) => (asset === undefined) === (refused === undefined)), []);
});

for (const { file, asset, refused, parts, plays } of files) {
  if (refused !== undefined) {
    test(`${file} is refused here as its home refuses it (${refused})`, () => {
      const bytes = bytesOf(file);
      const read = isModel(file) ? inspectGlb(bytes, DESK, BLOCK, EDGE) : checked(() => picture(bytes, DESK, BLOCK));
      assert.ok("refused" in read, `${file} is taken here, and its home refuses it: ${refused}`);
      assert.notEqual(read.refused, "");
      if (refused === "asset_morph_work") assert.match(read.refused, /8,000,000 point adjustments/);
    });
    continue;
  }
  if (!asset) continue;
  test(`${file} is read here as its home reads it, and drawn`, async () => {
    const bytes = bytesOf(file);
    assert.deepEqual([bytes.length, `sha256:${createHash("sha256").update(bytes).digest("hex")}`], [asset.size, asset.blob]);
    assert.ok("ok" in preflightAsset(asset, DESK, BLOCK), "a desk draws what its home accepts");
    assert.equal(asset.model !== undefined, isModel(file));
    if (!asset.model) {
      const { media, width, height, charge } = picture(bytes, DESK, BLOCK);
      assert.deepEqual({ media, width, height, texture_bytes: charge }, { media: asset.media, width: asset.width, height: asset.height, texture_bytes: asset.texture_bytes });
      return;
    }
    const read = inspectGlb(bytes, DESK, BLOCK, EDGE);
    assert.ok("ok" in read, `its home takes it, and it is refused here: ${"refused" in read ? read.refused : ""}`);
    assert.deepEqual({ ...factsOf(read.ok), texture_bytes: read.ok.texture_bytes }, { ...asset.model, texture_bytes: asset.texture_bytes });
    const named = (read.ok.json.nodes ?? []).flatMap(({ mesh, name }, node_index) => (mesh === undefined ? [] : [{ node_index, ...(told(name) === undefined ? {} : { part_name: name }) }]));
    assert.deepEqual(named, parts);
    assert.deepEqual((read.ok.json.animations ?? []).flatMap(({ name }) => told(name) ?? []), plays);
    // Of what a graphics card is given of it, only the rows a card fills up by its own longest edge are more than the home counts.
    assert.ok(uploadBytes(read.ok, Number.MAX_SAFE_INTEGER) <= read.ok.geometry_bytes);
    await draws(read.ok);
  });
}
