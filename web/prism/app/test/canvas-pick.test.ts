// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person picks out in a scene: a ray that meets a part at rest says
// where in the file it met it; one that meets a part that is skinned,
// morphed or moving says only where in the scene; and a choice made by
// keyboard names no place at all.

import assert from "node:assert/strict";
import { test } from "node:test";

import { type Bone, type BufferAttribute, type BufferGeometry, CompressedTexture, DirectionalLight, Frustum, HemisphereLight, type Intersection, Line, Matrix4, Mesh, PerspectiveCamera, PointLight, Points, Raycaster, type Skeleton, SkinnedMesh, Sphere, SpotLight, Vector3, Vector4 } from "three";

import type { Extensions } from "../src/canvas/extensions.ts";
import { inspectGlb } from "../src/canvas/glb.ts";
import { buildModel, textureOf } from "../src/canvas/gltf3d.ts";
import { chosen, pickOf, pointing } from "../src/canvas/pick.ts";
import { Palette } from "../src/canvas/colours.ts";
import { DESK } from "../src/canvas/preflight.ts";
import { buildScene, castRay } from "../src/canvas/scene3d.ts";
import type { NodeView, Pick } from "../src/canvas/types.ts";
import type { Staging } from "../src/canvas/viewport3d.ts";
import { BLOB, GlbFile, SQUARE, view } from "./canvas.ts";
import { Card, EDGE } from "./card.ts";
import { Page } from "./page.ts";

const SCENE = view("yard", { scene: { ground: "grid", unit: "m" } }, { rect: { x: 0, y: 0, w: 640, h: 400 } });
const within = (node: string, is: NodeView["is"], more: Partial<NodeView> = {}) => view(node, is, { inside: "yard", ...more });

/** A scene of `nodes`, the model among them made from `file`. */
async function scene(nodes: NodeView[], file?: Uint8Array, whole = true, avatar?: Extensions["avatar"]) {
  const read = file ? inspectGlb(file, DESK, 16, EDGE) : undefined;
  if (read && "refused" in read) throw new Error(read.refused);
  const model = read ? await buildModel(read.ok) : undefined;
  const built = buildScene({ scene: SCENE, nodes, skipped: new Set(), budget: DESK, colour: (colour) => (colour?.startsWith("#") ? colour : "#888888"), model: () => (model && read ? { model, file: read.ok, blob: BLOB, tags: whole ? read.ok.tags : undefined } : undefined), pictures: new Map(), ...(avatar ? { avatar } : {}) });
  /** What a ray from `from`, looking down -Z, picks. */
  const pick = (from: [number, number, number]): { node: string; pick: Pick } | undefined => {
    const met = castRay(built, new Raycaster(new Vector3(...from), new Vector3(0, 0, -1)), () => whole);
    return met && { node: met.node, pick: pickOf(met.hit) };
  };
  return { built, pick };
}

/** A square plate, tagged as one flat face, with whatever else a test puts in the file. */
function plate(change: (file: GlbFile) => void = () => {}): Uint8Array {
  const file = new GlbFile();
  file.mesh(SQUARE.positions, SQUARE.indices, { name: "plate", mesh: { extras: { sculta_surfaces: [{ k: "plane" }, { k: "cyl" }] } }, primitive: { extras: { sculta_tri_surfaces: [[1, 2], [1, -1]] } } });
  change(file);
  return file.done();
}
const bracket = (more: object = {}) => within("bracket", { model: { asset: "bracket_r4", pose: { at: { x: 2_000_000, y: 0, z: 0 } }, ...more } });

test("a ray that meets a part at rest picks the asset, the part, its tagged face, and the place in the scene and in the file", async () => {
  const { pick } = await scene([bracket()], plate());
  // The model stands two metres along X: the file's own space begins there.
  assert.deepEqual(pick([2.75, 0.25, 5]), {
    node: "bracket",
    pick: { asset: BLOB, node_index: 0, part_name: "plate", surface: { index: 2, form: "cylinder" }, world: { x: 2_750_000, y: 250_000, z: 0 }, point: { x: 750_000, y: 250_000, z: 0 }, normal: { x: 0, y: 0, z: 1_000_000 } },
  });
  // The other triangle belongs to the first face, whichever way it faces.
  assert.deepEqual(pick([2.25, 0.75, 5])?.pick.surface, { index: 1, form: "plane" });
  assert.equal(pick([9, 9, 5]), undefined);
});

test("a face is marked only where the home's facts and the file agree that its tags are whole", async () => {
  const unsure = await scene([bracket()], plate(), false);
  const met = unsure.pick([2.75, 0.25, 5])?.pick;
  assert.deepEqual([met?.surface, met?.node_index, met?.point], [undefined, 0, { x: 750_000, y: 250_000, z: 0 }]);
  const broken = await scene([bracket()], plate((file) => (file.json.meshes[0].primitives[0].extras.sculta_tri_surfaces = [[5, 1]])));
  assert.deepEqual([broken.pick([2.75, 0.25, 5])?.pick.surface, broken.pick([2.75, 0.25, 5])?.pick.part_name], [undefined, "plate"]);
});

test("on a skinned part a pick says where in the scene it was met, and no place in the file", async () => {
  const skinned = plate((file) => {
    file.json.nodes.push({ name: "bone" });
    file.json.scenes[0].nodes = [0, 1];
    file.json.skins = [{ joints: [1] }];
    file.json.nodes[0].skin = 0;
    Object.assign(file.json.meshes[0].primitives[0].attributes, { JOINTS_0: file.list(new Uint8Array(16), "VEC4"), WEIGHTS_0: file.list(new Float32Array([1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0]), "VEC4") });
  });
  const { pick } = await scene([bracket()], skinned);
  assert.deepEqual(pick([2.75, 0.25, 5])?.pick, { asset: BLOB, node_index: 0, part_name: "plate", surface: { index: 2, form: "cylinder" }, world: { x: 2_750_000, y: 250_000, z: 0 } });
});

/** Hangs the plate of a file wholly on one bone, which "Carry" takes four metres along X in a second. */
function carry(file: GlbFile): void {
  const points = file.json.accessors[file.json.meshes[0].primitives[0].attributes.POSITION].count;
  file.json.nodes.push({ name: "bone" });
  file.json.scenes[0].nodes = [0, 1];
  file.json.skins = [{ joints: [1] }];
  file.json.nodes[0].skin = 0;
  Object.assign(file.json.meshes[0].primitives[0].attributes, { JOINTS_0: file.list(new Uint8Array(points * 4), "VEC4"), WEIGHTS_0: file.list(Float32Array.from({ length: points * 4 }, (_, nth) => (nth % 4 === 0 ? 1 : 0)), "VEC4") });
  file.json.animations = [{ name: "Carry", channels: [{ sampler: 0, target: { node: 1, path: "translation" } }], samplers: [{ input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array([0, 0, 0, 4, 0, 0]), "VEC3") }] }];
}
type Built = Awaited<ReturnType<typeof scene>>["built"];
/** Lets what plays in a scene play on, as a frame does. */
function play(built: Built, seconds: number): void {
  for (const mixer of built.mixers) mixer.update(seconds);
  built.scene.updateMatrixWorld(true);
}
function skinnedIn(built: Built): SkinnedMesh[] {
  const found: SkinnedMesh[] = [];
  built.scene.traverse((object) => object instanceof SkinnedMesh && found.push(object));
  return found;
}

test("a skinned part that its bones have carried away is met where it is drawn, and no longer where it stood", async () => {
  const { built, pick } = await scene([bracket({ plays: "Carry" })], plate(carry));
  // The model stands two metres along X, and the plate is met there before anything moves.
  assert.equal(pick([2.75, 0.25, 5])?.node, "bracket");
  play(built, 0.5);
  // Half a second in, its bone has carried it two metres on: a press where it is drawn meets it, and one where it stood meets nothing.
  assert.deepEqual([pick([4.75, 0.25, 5])?.pick.world, pick([2.75, 0.25, 5])], [{ x: 4_750_000, y: 250_000, z: 0 }, undefined]);
});

/** The parts of the models of a scene, whichever way they are drawn. */
function partsIn(built: Built): (Mesh | Line | Points)[] {
  const found: (Mesh | Line | Points)[] = [];
  built.scene.traverse((object) => object.userData.part && found.push(object as Mesh | Line | Points));
  return found;
}

/** Whether the renderer draws each part of the models of a scene for a camera close on the plate where it stands with its left edge at `x`. */
function drawnAt(built: Built, x: number): boolean[] {
  const camera = new PerspectiveCamera(25, 1, 0.05, 20);
  camera.position.set(x + 0.5, 0.5, 4);
  camera.updateMatrixWorld(true);
  const seen = new Frustum().setFromProjectionMatrix(new Matrix4().multiplyMatrices(camera.projectionMatrix, camera.matrixWorldInverse));
  return partsIn(built).map((part) => !part.frustumCulled || part.intersectsFrustum(seen));
}

test("a skinned part that is carried into the picture is drawn there, whatever moves it and wherever it was pressed for before", async () => {
  /** Hangs the bone from an arm, which "Carry" moves in its place. */
  const arm = (file: GlbFile) => {
    carry(file);
    file.json.nodes.push({ name: "arm", children: [1] });
    file.json.scenes[0].nodes = [0, 2];
    file.json.animations[0].channels[0].target.node = 2;
  };
  for (const [by, change] of Object.entries({ "its bone": carry, "what its bone hangs from": arm })) {
    const { built, pick } = await scene([bracket({ plays: "Carry" })], plate(change));
    // The first frame is drawn with the plate at two metres, off to the side of a camera that looks at five.
    drawnAt(built, 5);
    play(built, 0.75);
    assert.deepEqual([drawnAt(built, 5), pick([2.75, 0.25, 5]), pick([5.75, 0.25, 5])?.node], [[true], undefined, "bracket"], `carried by ${by}`);
    // And it is drawn where it began, once it is back there.
    play(built, 0.25);
    assert.deepEqual([drawnAt(built, 2), pick([2.75, 0.25, 5])?.node], [[true], "bracket"], `carried by ${by}`);
  }

  // So is an avatar's, whose bones its own runtime moves.
  const { built } = await scene([bracket()], plate(carry), true, (_, { nodes }) => ({ update: () => void nodes[1]?.position.setX(3), dispose: () => {} }));
  drawnAt(built, 5);
  built.avatars[0]?.update(0.75);
  built.scene.updateMatrixWorld(true);
  assert.deepEqual(drawnAt(built, 5), [true]);
});

test("a press meets a skinned part where it is drawn, and what stands behind it where it is not", async () => {
  // A crate stands three metres along X, in the picture. The plate begins at the scene's middle, out of it, and is carried three metres to stand before the crate.
  const crate = within("crate", { solid: { form: "cuboid", size: { x: 1_000_000, y: 1_000_000, z: 1_000_000 }, pose: { at: { x: 3_500_000, y: 500_000, z: -1_000_000 } } } });
  const model = (more: object) => within("bracket", { model: { asset: "bracket_r4", ...more } });
  const ways = {
    "a movement": () => scene([crate, model({ plays: "Carry" })], plate(carry)),
    "an avatar's own runtime": () => {
      let past = 0;
      return scene([crate, model({})], plate(carry), true, (_, { nodes }) => ({ update: (seconds) => void nodes[1]?.position.setX((4 * (past += seconds)) % 4), dispose: () => {} }));
    },
  };
  for (const [by, make] of Object.entries(ways)) {
    for (const first of ["drawn", "pressed"]) {
      const { built, pick } = await make();
      const seen = () => {
        const press = () => pick([3.75, 0.25, 5])?.node;
        if (first === "drawn") return { drawn: drawnAt(built, 3), met: press() };
        const met = press();
        return { drawn: drawnAt(built, 3), met };
      };
      const on = (seconds: number) => {
        for (const avatar of built.avatars) avatar.update(seconds);
        play(built, seconds);
        return seen();
      };
      const [away, before] = [{ drawn: [false], met: "crate" }, { drawn: [true], met: "bracket" }];
      assert.deepEqual([seen(), on(0.75), on(0.25), on(0.75)], [away, before, away, before], `carried by ${by}, ${first} first`);
    }
  }

  // One that nothing moves is drawn and met where it stands, and so is the crate where the plate does not stand before it.
  for (const [at, expected] of [[0, { drawn: [false], met: "crate" }], [3_000_000, { drawn: [true], met: "bracket" }]] as const) {
    const { built, pick } = await scene([crate, model({ pose: { at: { x: at, y: 0, z: 0 } } })], plate(carry));
    assert.deepEqual({ met: pick([3.75, 0.25, 5])?.node, drawn: drawnAt(built, 3) }, expected);
  }
});

test("a skinned part that nothing moves is drawn in the picture, and skipped out of it", async () => {
  const still = await scene([bracket()], plate(carry));
  assert.deepEqual([drawnAt(still.built, 2), drawnAt(still.built, 5)], [[true], [false]]);

  // What plays beside it, and moves none of its bones, changes nothing of that.
  const beside = await scene([bracket({ plays: "Carry" })], plate((file) => {
    carry(file);
    file.json.nodes.push({ name: "lamp" });
    file.json.scenes[0].nodes = [0, 1, 2];
    file.json.animations[0].channels[0].target.node = 2;
  }));
  play(beside.built, 0.75);
  assert.deepEqual([beside.built.mixers.length, drawnAt(beside.built, 2), drawnAt(beside.built, 5)], [1, [true], [false]]);
});

/** A sheet a metre each way, of a hundred squares each way: 20,000 triangles, named in no order that helps. Each is next to one from far across the sheet. */
function sheet(): { positions: number[]; order: number[] } {
  const [positions, order]: [number[], number[]] = [[], []];
  for (let y = 0; y <= 100; y++) for (let x = 0; x <= 100; x++) positions.push(x / 100, y / 100, 0);
  for (let y = 0; y < 100; y++) for (let x = 0; x < 100; x++) order.push(...[0, 1, 102, 0, 102, 101].map((corner) => y * 101 + x + corner));
  return { positions, order: Array.from({ length: 20_000 }, (_, nth) => (nth * 7_919) % 20_000).flatMap((nth) => order.slice(nth * 3, nth * 3 + 3)) };
}

test("a press on a large skinned model looks at the few points near the ray, and at none of a part that is hidden or far off", async () => {
  const { positions, order } = sheet();
  const file = new GlbFile();
  file.mesh(positions, order, { name: "sheet" });
  carry(file);
  const { built, pick } = await scene([bracket({ plays: "Carry" }), within("twin", { model: { asset: "bracket_r4", pose: { at: { x: 0, y: 3_000_000, z: 0 } }, plays: "Carry" } })], file.done());
  const parts = skinnedIn(built);
  const points = parts[0]?.geometry.getAttribute("position");
  assert.ok(points && parts.length === 2 && parts.every(({ geometry }) => geometry.getAttribute("position") === points));
  let looked = 0;
  const read = points.getX.bind(points);
  points.getX = (nth) => (looked++, read(nth));
  /** What a press met, and how many points it looked at for it. */
  const press = (x: number, y = 0.255) => ((looked = 0), { met: pick([x, y, 5])?.node, looked });

  const nothing = { met: undefined, looked: 0 };
  assert.deepEqual([press(9), press(9)], [nothing, nothing]);
  const still = press(2.755);
  assert.deepEqual([still.met, still.looked > 0 && still.looked < 1000], ["bracket", true], `${still.looked} points looked at`);
  // Its bones move, and it costs no more: where it stood, off to its side, or on it.
  play(built, 0.5);
  assert.deepEqual([press(2.755), press(9)], [nothing, nothing]);
  const moved = press(4.755);
  assert.deepEqual([moved.met, moved.looked], ["bracket", still.looked]);
  for (const part of parts) part.visible = false;
  assert.deepEqual(press(4.755), nothing);
});

/** Holds rays against a part, and against `whole`, which three.js has the same triangles of, one by one, where they are drawn: one at each corner of each triangle, a little inside it, down each way of the scene and aslant. Answers how many triangles were met. */
function metAlike(part: Mesh, whole: Mesh, order: readonly number[], as: string): number {
  const said = (hits: Intersection[]): unknown[] => hits.map(({ faceIndex, distance, face }) => [faceIndex, distance.toFixed(6), face?.normal.toArray().map((along) => along.toFixed(4))]);
  let met = 0;
  for (let nth = 0; nth < order.length; nth++) {
    const [near, ...far] = [0, 1, 2].map((on) => whole.getVertexPosition(order[nth - (nth % 3) + ((nth + on) % 3)] as number, new Vector3()).applyMatrix4(whole.matrixWorld)) as [Vector3, Vector3, Vector3];
    const at = near.clone().multiplyScalar(0.98).addScaledVector(far[0], 0.01).addScaledVector(far[1], 0.01);
    for (const along of [[1, 0, 0], [0, 1, 0], [0, 0, 1], [0.6, -0.5, -0.6]] as const) {
      const way = new Vector3(...along).normalize();
      const ray = new Raycaster(at.clone().addScaledVector(way, -9), way);
      const ours = said(ray.intersectObject(part, false));
      assert.deepEqual(ours, said(ray.intersectObject(whole, false)), `${as}, at corner ${nth}, along ${along}`);
      met += ours.length;
    }
  }
  return met;
}

/** A skinned part whose points three.js has where the graphics card draws them: step for step the sum its shader works out (`skinning_vertex`), in figures of four. */
class AsDrawn extends SkinnedMesh {
  override applyBoneTransform<Of extends Vector3 | Vector4>(nth: number, point: Of): Of {
    const figures = (name: string) => new Vector4().fromBufferAttribute(this.geometry.getAttribute(name) as BufferAttribute, nth).toArray();
    const weights = figures("skinWeight");
    const from = new Vector4(point.x, point.y, point.z, 1).applyMatrix4(this.bindMatrix);
    const sum = new Vector4(0, 0, 0, 0);
    for (const [which, joint] of figures("skinIndex").entries()) sum.addScaledVector(from.clone().applyMatrix4(new Matrix4().multiplyMatrices((this.skeleton.bones[joint] as Bone).matrixWorld, this.skeleton.boneInverses[joint] as Matrix4)), weights[which] as number);
    const { x, y, z } = sum.applyMatrix4(this.bindMatrixInverse);
    return Object.assign(point, { x, y, z });
  }
}

test("a ray meets of a bent, morphed and unevenly weighted part just the triangles it goes through", async () => {
  // A strip a metre wide and four high, on two bones: its lower half on one, its upper half on the other, and between them on both.
  const file = new GlbFile();
  const [rows, positions, order]: [number, number[], number[]] = [81, [], []];
  for (let row = 0; row < rows; row++) positions.push(0, row / 20, 0, 1, row / 20, Math.sin(row / 9) / 4);
  for (let row = 0; row < rows - 1; row++) order.push(...[0, 1, 2, 1, 3, 2].map((corner) => row * 2 + corner));
  file.mesh(positions, order, { name: "strip" });
  const height = (nth: number) => Math.floor(nth / 2) / (rows - 1);
  const [mesh] = file.json.meshes;
  // The weights of a point come to anything from 0.8 to 1.2, and a joint may push a point away as well as pull it.
  const weights = Float32Array.from({ length: rows * 2 * 4 }, (_, nth) => {
    const up = Math.min(1, Math.max(0, height(nth >> 2) * 3 - 1));
    return [1 - up + 0.2 * Math.sin(nth), 1.6 * up, -0.6 * up, 0][nth % 4] as number;
  });
  Object.assign(mesh.primitives[0].attributes, { JOINTS_0: file.list(Uint8Array.from({ length: rows * 2 * 4 }, (_, nth) => [0, 1, 0, 0][nth % 4] as number), "VEC4"), WEIGHTS_0: file.list(weights, "VEC4") });
  mesh.primitives[0].targets = [{ POSITION: file.list(Float32Array.from({ length: rows * 2 * 3 }, (_, nth) => (1 + Math.sin(nth)) / 3), "VEC3") }];
  file.json.nodes.push({ name: "hip", children: [2] }, { name: "knee", translation: [0, 2, 0] });
  file.json.scenes[0].nodes = [0, 1];
  const under = new Matrix4().makeTranslation(0, -2, 0);
  file.json.skins = [{ joints: [1, 2], inverseBindMatrices: file.list(new Float32Array([...new Matrix4().elements, ...under.elements]), "MAT4") }];
  file.json.nodes[0].skin = 0;
  const { built } = await scene([within("bracket", { model: { asset: "bracket_r4", pose: { at: { x: 500_000, y: 0, z: 0 }, turn: { x: 10_000, y: 20_000, z: 5_000 }, scale: 1200 } } })], file.done());
  const [strip] = skinnedIn(built);
  assert.ok(strip);
  let met = 0;
  for (const [bend, much] of [[0, 0], [0.6, -0.7], [-1.4, 0], [0.3, 0.5]] as const) {
    strip.morphTargetInfluences = [much];
    strip.skeleton.bones[0]?.rotation.set(0.1, bend / 2, 0.2);
    strip.skeleton.bones[1]?.rotation.set(bend, 0, bend);
    strip.skeleton.bones[1]?.scale.set(1, 1.5, -1);
    built.scene.updateMatrixWorld(true);
    const whole = new AsDrawn(strip.geometry, strip.material);
    whole.bind(strip.skeleton, strip.bindMatrix);
    whole.morphTargetInfluences = [much];
    strip.matrixWorld.decompose(whole.position, whole.quaternion, whole.scale);
    whole.updateMatrixWorld(true);
    met += metAlike(strip, whole, order, `bent by ${bend} and morphed by ${much}`);
  }
  assert.ok(met > 1000, `${met} met`);
});

test("a ray meets of a part that its morphs alone have moved just the triangles it goes through, however much of each there is", async () => {
  // A strip a metre wide and four high, which one morph draws out and another bends.
  const file = new GlbFile();
  const [rows, positions, order]: [number, number[], number[]] = [81, [], []];
  for (let row = 0; row < rows; row++) positions.push(0, row / 20, 0, 1, row / 20, Math.sin(row / 9) / 4);
  for (let row = 0; row < rows - 1; row++) order.push(...[0, 1, 2, 1, 3, 2].map((corner) => row * 2 + corner));
  file.mesh(positions, order, { name: "strip" });
  const to = (moves: (x: number, y: number) => number[]) => ({ POSITION: file.list(Float32Array.from(Array.from({ length: rows * 2 }, (_, nth) => moves(positions[nth * 3] as number, positions[nth * 3 + 1] as number)).flat()), "VEC3") });
  file.json.meshes[0].primitives[0].targets = [to((x, y) => [x - 0.5, y, 0]), to((_, y) => [0, 0, Math.sin(y)])];
  const { built } = await scene([within("bracket", { model: { asset: "bracket_r4", pose: { at: { x: 500_000, y: 0, z: 0 }, turn: { x: 10_000, y: 20_000, z: 5_000 }, scale: 1200 } } })], file.done());
  const [strip] = partsIn(built);
  assert.ok(strip instanceof Mesh);
  let met = 0;
  for (const much of [[0, 0], [0.5, 1], [3, -2.5], [-2, 4]]) {
    strip.morphTargetInfluences = much;
    // three.js would first ask bounds that hold the part for no more than the whole of each morph: these leave out none of it.
    const whole = new Mesh(strip.geometry.clone(), strip.material);
    whole.geometry.boundingBox = null;
    whole.geometry.boundingSphere = new Sphere(new Vector3(), 1000);
    whole.morphTargetInfluences = much;
    whole.matrixWorld.copy(strip.matrixWorld);
    met += metAlike(strip, whole, order, `morphed by ${much}`);
  }
  assert.ok(met > 1000, `${met} met`);
});

test("a part that more than the whole of a morph, or less than none of it, has moved is drawn and met where it is, and not where it stood", async () => {
  /** The plate two metres along X, drawn in the way `mode` says, with a morph that takes it a metre further. */
  const file = (mode: number, change: (file: GlbFile) => void) => plate((file) => {
    Object.assign(file.json.meshes[0].primitives[0], { mode, targets: [{ POSITION: file.list(new Float32Array([1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0]), "VEC3") }] });
    if (mode < 4) delete file.json.meshes[0].primitives[0].extras;
    change(file);
  });
  for (const [as, mode] of Object.entries({ triangles: 4, dots: 0, "separate lines": 1, "a closed line": 2, "a line": 3 })) {
    for (const much of [4, -4]) {
      const seen = ({ built, pick }: Awaited<ReturnType<typeof scene>>) => [2, 2 + much].map((x) => ({ drawn: drawnAt(built, x), met: pick([x + 0.75, 0.25, 5])?.node }));
      const [there, away] = [{ drawn: [true], met: "bracket" }, { drawn: [false], met: undefined }];
      // Its file has it so.
      const rests = await scene([bracket()], file(mode, (file) => (file.json.meshes[0].weights = [much])));
      assert.deepEqual(seen(rests), [away, there], `${as}, at rest at ${much}`);
      // A movement brings it there, from where it stood and was seen and pressed first.
      const moves = await scene([bracket({ plays: "Grow" })], file(mode, (file) => (file.json.animations = [{ name: "Grow", channels: [{ sampler: 0, target: { node: 0, path: "weights" } }], samplers: [{ input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array([0, much * 2]), "SCALAR") }] }])));
      assert.deepEqual(seen(moves), [there, away], `${as}, before it moves to ${much}`);
      play(moves.built, 0.5);
      assert.deepEqual(seen(moves), [away, there], `${as}, moved to ${much}`);
    }
  }
});

test("a skinned part whose weights do not add up to one is met where it is drawn", async () => {
  // The plate stands two metres along X, on a bone that has not moved. The graphics card draws each point of it as far from the part's own origin as its weights come to, times how far the point is.
  for (const [sum, inside, outside] of [[0.5, [2.4, 0.4], [1.4, 0.4]], [2, [3.75, 1.75], [5.75, 1.75]], [1, [2.75, 0.75], [3.25, 0.75]]] as const) {
    const { built, pick } = await scene([bracket()], plate((file) => {
      carry(file);
      file.json.meshes[0].primitives[0].attributes.WEIGHTS_0 = file.list(new Float32Array([sum, 0, 0, 0, sum, 0, 0, 0, sum, 0, 0, 0, sum, 0, 0, 0]), "VEC4");
    }));
    const press = ([x, y]: readonly [number, number]) => pick([x, y, 5])?.pick.world;
    assert.deepEqual([press(inside), press(outside)], [{ x: inside[0] * 1_000_000, y: inside[1] * 1_000_000, z: 0 }, undefined], `weights of ${sum}`);
    assert.deepEqual([drawnAt(built, 2), drawnAt(built, 5)], [[true], [false]], `weights of ${sum}`);
  }
});

test("a skinned part with a morph that turns only its normals is drawn and met where it stands, and nothing of it is looked at elsewhere", async () => {
  /** The plate two metres along X, on a bone that has not moved, with `targets` made for it. */
  const file = (targets: (file: GlbFile) => object[], weights: number[]) => plate((file) => {
    carry(file);
    const [mesh] = file.json.meshes;
    mesh.primitives[0].attributes.NORMAL = file.list(new Float32Array([0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1]), "VEC3");
    Object.assign(mesh.primitives[0], { targets: targets(file) });
    mesh.weights = weights;
  });
  const turns = (file: GlbFile) => ({ NORMAL: file.list(new Float32Array([0, 0.25, 0, 0, 0.25, 0, 0, 0.25, 0, 0, 0.25, 0]), "VEC3") });
  const moves = (file: GlbFile) => ({ POSITION: file.list(new Float32Array([1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0]), "VEC3") });
  for (const [as, stands, bytes] of [
    ["turned", 2, file((file) => [turns(file)], [-2])],
    // Beside it, a morph that moves its points counts as much as it is named to, in the order the file has them.
    ["turned, and then moved", 6, file((file) => [turns(file), moves(file)], [-2, 4])],
    ["moved, and then turned", 6, file((file) => [moves(file), turns(file)], [4, -2])],
  ] as const) {
    const { built, pick } = await scene([bracket()], bytes);
    const points = skinnedIn(built)[0]?.geometry.getAttribute("position");
    assert.ok(points);
    let looked = 0;
    const read = points.getX.bind(points);
    points.getX = (nth) => (looked++, read(nth));
    const press = (x: number) => ((looked = 0), { met: pick([x, 0.25, 5])?.node, looked: looked > 0 });
    assert.deepEqual([drawnAt(built, stands), press(stands + 0.75)], [[true], { met: "bracket", looked: true }], as);
    assert.deepEqual([drawnAt(built, stands + 20), press(stands + 20.75)], [[false], { met: undefined, looked: false }], as);
  }
});

test("a press on a large morphed model looks at the few points near the ray, and drawing it looks at none", async () => {
  // Two morphs: one spreads the sheet out to every side, and one bows it.
  const { positions, order } = sheet();
  const file = new GlbFile();
  file.mesh(positions, order, { name: "sheet" });
  const to = (moves: (x: number, y: number) => number[]) => ({ POSITION: file.list(Float32Array.from(Array.from({ length: positions.length / 3 }, (_, nth) => moves(positions[nth * 3] as number, positions[nth * 3 + 1] as number)).flat()), "VEC3") });
  file.json.meshes[0].primitives[0].targets = [to((x, y) => [x, y, 0]), to((x) => [0, 0, x * x])];
  const { built, pick } = await scene([bracket()], file.done());
  const [part] = partsIn(built);
  const points = part?.geometry.getAttribute("position");
  assert.ok(part && points);
  let looked = 0;
  const read = points.getX.bind(points);
  points.getX = (nth) => (looked++, read(nth));
  const press = ([x, y]: readonly [number, number]) => ((looked = 0), { met: pick([x, y, 5])?.node, looked });
  for (const [much, inside, outside] of [[[0, 0], [2.755, 0.255], [3.755, 0.255]], [[3, -2], [5.755, 3.255], [6.755, 0.255]], [[-3, 2], [0.505, -1.755], [2.755, 0.255]]] as const) {
    part.morphTargetInfluences = [...much];
    looked = 0;
    drawnAt(built, 2);
    assert.equal(looked, 0);
    const met = press(inside);
    assert.deepEqual([met.met, met.looked > 0 && met.looked < 1000], ["bracket", true], `${met.looked} points looked at, morphed by ${much}`);
    assert.deepEqual(press(outside), { met: undefined, looked: 0 }, `morphed by ${much}`);
  }
});

test("on a morphed part, and on one that a movement moves, a pick has the scene's place alone", async () => {
  const morphed = await scene([bracket()], plate((file) => (file.json.meshes[0].primitives[0].targets = [{ POSITION: file.list(new Float32Array(12), "VEC3") }])));
  assert.deepEqual(Object.keys(morphed.pick([2.75, 0.25, 5])?.pick ?? {}).sort(), ["asset", "node_index", "part_name", "surface", "world"]);

  const moving = plate((file) => {
    file.json.nodes.push({ name: "arm", children: [0] });
    file.json.scenes[0].nodes = [1];
    file.json.animations = [{ name: "Wave", channels: [{ sampler: 0, target: { node: 1, path: "translation" } }], samplers: [{ input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array(6), "VEC3") }] }];
  });
  // While it plays, the plate hangs from an arm that moves: it is not where the file has it.
  const playing = await scene([bracket({ plays: "Wave" })], moving);
  assert.deepEqual([playing.built.mixers.length, playing.pick([2.75, 0.25, 5])?.pick.point, playing.pick([2.75, 0.25, 5])?.pick.world], [1, undefined, { x: 2_750_000, y: 250_000, z: 0 }]);
  // The same file at rest is met in the file's own space.
  const still = await scene([bracket()], moving);
  assert.deepEqual([still.built.mixers.length, still.pick([2.75, 0.25, 5])?.pick.point], [0, { x: 750_000, y: 250_000, z: 0 }]);
});

test("a solid and a block world are picked by the geometry the view on the screen named, in the node's own space", async () => {
  const hut = { edge: 500_000, blocks: [{ key: "plank", material: { color: "#a9784a", rough: 900 } }], fills: [{ from: { x: 0, y: 0, z: 0 }, to: { x: 1, y: 1, z: 1 }, block: "plank" }] };
  const { pick } = await scene([
    within("crate", { solid: { form: "cuboid", size: { x: 1_000_000, y: 1_000_000, z: 1_000_000 }, pose: { at: { x: -3_000_000, y: 0, z: 0 } } } }, { geometry: "sha256:crate" }),
    within("hut", { voxels: hut }, { geometry: "sha256:hut" }),
    within("sun", { light: { form: "sun", strength: 3000, pose: { turn: { x: -50_000, y: 30_000, z: 0 } } } }),
  ]);
  assert.deepEqual(pick([-3.25, 0.1, 5]), { node: "crate", pick: { geometry: "sha256:crate", world: { x: -3_250_000, y: 100_000, z: 500_000 }, point: { x: -250_000, y: 100_000, z: 500_000 }, normal: { x: 0, y: 0, z: 1_000_000 } } });
  // The hut is two blocks of half a metre each way: its near face is a metre from its far corner.
  assert.deepEqual(pick([0.75, 0.75, 5]), { node: "hut", pick: { geometry: "sha256:hut", world: { x: 750_000, y: 750_000, z: 1_000_000 }, point: { x: 750_000, y: 750_000, z: 1_000_000 }, normal: { x: 0, y: 0, z: 1_000_000 } } });
});

test("a scene is built from what the document says: copies, places to look from, measures in the scene's unit, and what is hidden left out", async () => {
  const { built, pick } = await scene([
    within("post", { solid: { form: "cylinder", size: { x: 200_000, y: 2_000_000, z: 200_000 }, again: { x: 3, y: 1, z: 1, step: { x: 1_000_000, y: 0, z: 0 } } } }, { geometry: "sha256:post" }),
    within("ghost", { solid: { form: "sphere", size: { x: 1_000_000, y: 1_000_000, z: 1_000_000 }, pose: { at: { x: 0, y: 5_000_000, z: 0 } } } }, { hidden: true }),
    within("front", { camera: { eye: { x: 0, y: 1_000_000, z: 4_000_000 }, looks_at: { x: 0, y: 1_000_000, z: 0 }, field: 40_000 } }, { name: "Front" }),
    within("span", { measure: { from: { node: "post", point: { x: 0, y: 0, z: 0 } }, to: { node: "post", point: { x: 2_000_000, y: 0, z: 0 } } } }, { length: 2_000_000 }),
  ]);
  // Each copy is met where it stands.
  assert.deepEqual([0, 1, 2].map((nth) => pick([nth, 0.5, 5])?.node), ["post", "post", "post"]);
  assert.equal(pick([0, 5, 5]), undefined);
  assert.deepEqual(built.bookmarks.map(({ node, name, field, eye }) => [node, name, field, eye.toArray()]), [["front", "Front", 40, [0, 1, 4]]]);
  assert.deepEqual(built.labels.map(({ node, says, at }) => [node, says, at().toArray()]), [["span", "2 m", [1, 0, 0]]]);
});

test("a choice made by keyboard or from the outline names the part and the face, and never a place that was hit", () => {
  const picked = chosen({ asset: BLOB }, 3, "plate", { index: 4, form: "cylinder" });
  assert.deepEqual(picked, { asset: BLOB, node_index: 3, part_name: "plate", surface: { index: 4, form: "cylinder" } });
  assert.deepEqual(chosen({ geometry: "sha256:crate" }), { geometry: "sha256:crate" });
  // A name longer than 128 characters is left out: it identifies nothing.
  assert.deepEqual(chosen({ asset: BLOB }, 3, "n".repeat(129)), { asset: BLOB, node_index: 3 });
  assert.equal(chosen({ asset: BLOB }, 3, "n".repeat(128)).part_name?.length, 128);

  const many = Array.from({ length: 40 }, (_, nth) => `n${nth}`);
  const said = pointing(57, many, { pick: picked, row: "r7", spot: { x: 10.4, y: -3.6 } });
  assert.deepEqual([said.revision, said.nodes.length, said.nodes[0], said.row, said.spot, said.pick], [57, 32, "n0", "r7", { x: 10, y: -4 }, picked]);
  assert.deepEqual(pointing(57, ["bracket"]), { revision: 57, nodes: ["bracket"] });
});

test("which way a face looks is told by the inverse transpose of what moves its points: under a stretch it leans the other way", async () => {
  // A triangle that looks along (-1, 0, 1), on a part stretched to twice its width.
  const file = new GlbFile();
  file.mesh([0, 0, 0, 1, 0, 1, 0, 1, 0], [0, 1, 2], { name: "ramp", node: { scale: [2, 1, 1] } });
  const { pick } = await scene([within("ramp", { model: { asset: "bracket_r4" } })], file.done());
  const met = pick([0.5, 0.25, 5])?.pick;
  assert.deepEqual([met?.normal, met?.point], [{ x: -447_214, y: 0, z: 894_427 }, { x: 500_000, y: 250_000, z: 250_000 }]);
});

/** A file drawn once by a graphics card whose textures are up to `edge` texels an edge: what the card was given of its geometry, how much of that as textures, what its header says a screen makes of it and is charged for, what its home counts, and the geometry of each of its parts. */
async function ready(bytes: Uint8Array, edge = EDGE) {
  const card = new Card(edge);
  const stage = (await card.load(new Page("canvas") as never, {}, () => true)) as Staging;
  const read = inspectGlb(bytes, DESK, stage.block, stage.edge);
  if ("refused" in read) throw new Error(read.refused);
  const model = await stage.model(read.ok, new AbortController().signal);
  const { around } = stage.set("yard", { scene: view("yard", { scene: { ground: "none" } }), nodes: [bracket()], skipped: new Set(), budget: DESK, colour: () => "#888888", model: () => ({ model, file: read.ok, blob: BLOB, tags: undefined }), pictures: new Map() });
  assert.equal(stage.frame([{ scene: "yard", rect: { x: 0, y: 0, w: 320, h: 200 }, look: around }], 0).failed, undefined);
  const geometries: BufferGeometry[] = [];
  model.instance().root.traverse((object) => object instanceof Mesh && geometries.push(object.geometry));
  const packed = card.layered.reduce((sum, taken) => sum + taken, 0);
  return { given: card.buffers.reduce((sum, taken) => sum + taken, packed), packed, charged: read.ok.upload_bytes, counted: read.ok.geometry_bytes, geometries };
}

test("what a graphics card is given of a file's geometry is exactly what its header was charged for", async () => {
  const flat = await ready(plate());
  // A square without normals: its points and their order, and no normals made for it.
  assert.deepEqual([flat.given, flat.charged, flat.geometries.map((geometry) => Object.keys(geometry.attributes))], [4 * 12 + 6 * 2, 4 * 12 + 6 * 2, [["position"]]]);

  const morphed = await ready(plate((file) => {
    file.json.meshes[0].primitives[0].attributes.NORMAL = file.list(new Float32Array(12), "VEC3");
    file.json.meshes[0].primitives[0].targets = [{ POSITION: file.list(new Float32Array(12), "VEC3") }, { NORMAL: file.list(new Float32Array(12), "VEC3") }];
  }));
  // Two shapes, each with a place and a direction for every point, whichever of them it says: a texel of 16 bytes for each.
  assert.deepEqual([morphed.given, morphed.charged], [2 * 4 * 12 + 6 * 2 + 2 * 2 * 4 * 16, 2 * 4 * 12 + 6 * 2 + 2 * 2 * 4 * 16]);
});

test("the shapes a part morphs to are charged as the texture they are packed into, whose rows are filled up where one does not hold them", async () => {
  const shaped = (...shapes: string[][]) => plate((file) => {
    const [mesh] = file.json.meshes;
    mesh.primitives[0].attributes.NORMAL = file.list(new Float32Array(12), "VEC3");
    mesh.primitives[0].targets = shapes.map((names) => Object.fromEntries(names.map((name) => [name, file.list(new Float32Array(12), "VEC3")])));
  });
  const plain = 2 * 4 * 12 + 6 * 2;
  for (const [what, file, edge, texels] of [
    ["a place for each point", shaped(["POSITION"]), 16, 4],
    ["a place and a direction for each", shaped(["POSITION", "NORMAL"]), 16, 8],
    ["a direction for each, and a place of zeros beside it", shaped(["NORMAL"]), 16, 8],
    ["one row, full", shaped(["NORMAL"]), 8, 8],
    ["two rows for each of two shapes, the second of them nearly empty", shaped(["POSITION", "NORMAL"], ["POSITION"]), 7, 2 * 14],
    ["three rows", shaped(["NORMAL"]), 3, 9],
  ] as const) {
    const { given, packed, charged } = await ready(file, edge);
    assert.deepEqual([packed, given, charged], [texels * 16, plain + texels * 16, plain + texels * 16], what);
  }
  // A file is held to what its home counts of it, on whichever card: the rows one fills up are charged, and refuse nothing.
  for (const edge of [EDGE, 3]) {
    const { charged, counted } = await ready(shaped(["NORMAL"]), edge);
    const fits = (most: number) => "ok" in inspectGlb(shaped(["NORMAL"]), { ...DESK, asset_geometry_bytes: most }, 16, edge);
    assert.deepEqual([counted, charged, fits(counted), fits(counted - 1)], [plain + 8 * 16, plain + (edge === 3 ? 9 : 8) * 16, true, false]);
  }
});

test("a part whose morph turns only its normals is drawn and pressed where it stands, and what its morph is packed into is charged for", async () => {
  const turned = plate((file) => {
    const [mesh] = file.json.meshes;
    mesh.primitives[0].attributes.NORMAL = file.list(new Float32Array([0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1]), "VEC3");
    mesh.primitives[0].targets = [{ NORMAL: file.list(new Float32Array([0.5, 0, 0, 0.5, 0, 0, 0.5, 0, 0, 0.5, 0, 0]), "VEC3") }];
    mesh.weights = [1];
  });
  const { given, charged, counted, geometries } = await ready(turned);
  // three.js draws a morph by its places, and throws where it has none: it is given one for every point, and none of them moves it.
  assert.deepEqual(geometries.map(({ morphAttributes: { position } }) => position?.map(({ array }) => [...array])), [[Array(12).fill(0)]]);
  // A texel for each point's direction and one for its place, on the card and by its home's count.
  const held = 2 * 4 * 12 + 6 * 2;
  assert.deepEqual([given, charged, counted], [held + 2 * 4 * 16, held + 2 * 4 * 16, held + 2 * 4 * 16]);
  const { built, pick } = await scene([bracket()], turned);
  assert.deepEqual([drawnAt(built, 2), drawnAt(built, 22), pick([2.75, 0.25, 5])?.pick.world, pick([4.75, 0.25, 5])], [[true], [false], { x: 2_750_000, y: 250_000, z: 0 }, undefined]);
});

test("two parts that name the same lists of a file are drawn from one buffer of each", async () => {
  const { given, charged, geometries } = await ready(plate((file) => {
    const [mesh] = file.json.meshes;
    mesh.primitives[0].attributes.NORMAL = file.list(new Float32Array(12), "VEC3");
    mesh.primitives.push({ attributes: { ...mesh.primitives[0].attributes }, indices: mesh.primitives[0].indices });
  }));
  assert.deepEqual([given, charged, geometries.length], [2 * 4 * 12 + 6 * 2, 2 * 4 * 12 + 6 * 2, 2]);
  const [one, other] = geometries as [BufferGeometry, BufferGeometry];
  assert.ok(one !== other && one.index !== null);
  assert.ok(one.getAttribute("position") === other.getAttribute("position") && one.getAttribute("normal") === other.getAttribute("normal") && one.index === other.index);
});

test("a strip or a fan is made with its triangles written out, and is charged for them, which its home counts beside the order its file has", async () => {
  const strip = new GlbFile();
  strip.mesh(SQUARE.positions, [0, 1, 3, 2], { primitive: { mode: 5 } });
  const fan = new GlbFile();
  fan.mesh(SQUARE.positions, [], { primitive: { mode: 6 } });
  // The fan has no order of its own: its points are drawn as they come.
  delete fan.json.meshes[0].primitives[0].indices;
  for (const [what, file, own, order] of [["a strip", strip, 4 * 2, [0, 1, 3, 3, 1, 2]], ["a fan", fan, 0, [0, 1, 2, 0, 2, 3]]] as const) {
    const bytes = file.done();
    const { given, charged, counted, geometries } = await ready(bytes);
    // A screen holds the points and two triangles of three places each. Its home counts the order its file has as well.
    assert.deepEqual([counted, charged, given], [4 * 12 + own + 2 * 3 * 2, 4 * 12 + 2 * 3 * 2, 4 * 12 + 2 * 3 * 2], what);
    assert.deepEqual([...(geometries[0]?.index?.array ?? [])], order, what);
    const fits = (most: number) => "ok" in inspectGlb(bytes, { ...DESK, asset_geometry_bytes: most }, 16, EDGE);
    assert.deepEqual([fits(counted), fits(counted - 1)], [true, false], what);
  }
});

test("a scene that is let go of lets go of each drawing's own skeleton", async () => {
  const skinned = plate((file) => {
    file.json.nodes.push({ name: "bone" });
    file.json.scenes[0].nodes = [0, 1];
    file.json.skins = [{ joints: [1] }];
    file.json.nodes[0].skin = 0;
    Object.assign(file.json.meshes[0].primitives[0].attributes, { JOINTS_0: file.list(new Uint8Array(16), "VEC4"), WEIGHTS_0: file.list(new Float32Array([1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0]), "VEC4") });
  });
  const { built } = await scene([bracket(), within("twin", { model: { asset: "bracket_r4" } })], skinned);
  const letGo: Skeleton[] = [];
  built.scene.traverse((object) => {
    if (!(object instanceof SkinnedMesh)) return;
    const dispose = object.skeleton.dispose.bind(object.skeleton);
    object.skeleton.dispose = () => (letGo.push(object.skeleton), dispose());
  });
  built.dispose();
  // Two nodes show the file, and each had a skeleton of its own.
  assert.deepEqual([letGo.length, new Set(letGo).size], [2, 2]);
});

test("a texture a transcoder made is put on the graphics card as the blocks it is, a level at a time, and a decoded picture as a picture", () => {
  const blocks = textureOf({ format: 37_808, width: 8, height: 8, levels: [{ data: new Uint8Array(64), width: 8, height: 8 }, { data: new Uint8Array(16), width: 4, height: 4 }] });
  assert.ok(blocks instanceof CompressedTexture);
  assert.deepEqual([blocks.format, blocks.mipmaps?.length, blocks.image.width, blocks.generateMipmaps], [37_808, 2, 8, false]);
  const plain = textureOf({ width: 4, height: 4 } as never);
  assert.deepEqual([plain instanceof CompressedTexture, plain.isTexture], [false, true]);
});

test("an avatar is played by what a host's build gives for it, with the face and the gaze its node asks for, and is let go of with its scene", async () => {
  const file = new GlbFile();
  file.mesh(SQUARE.positions, SQUARE.indices, { name: "body" });
  file.json.extensionsUsed = ["VRMC_vrm"];
  const read = inspectGlb(file.done(), DESK, 16, EDGE);
  assert.ok("ok" in read);
  const model = await buildModel(read.ok);
  const did: unknown[] = [];
  const nodes = [within("mika", { model: { asset: "bracket_r4", face: "happy", watches_you: true } }), within("kiko", { model: { asset: "bracket_r4" } })];
  const built = buildScene({
    scene: SCENE,
    nodes,
    skipped: new Set(),
    budget: DESK,
    colour: () => "#888888",
    model: () => ({ model, file: read.ok, blob: BLOB, tags: undefined }),
    pictures: new Map(),
    // It plays the one that asks for a face, and leaves the other as its file has it.
    avatar: (of, instance, asked) => (asked.face === undefined ? undefined : { update: (seconds) => void did.push(["update", seconds]), dispose: () => void did.push(["let go", of === read.ok, instance.nodes.length, asked]) }),
  });
  assert.deepEqual([[...built.played], built.avatars.length], [["mika"], 1]);
  built.avatars[0]?.update(0.5);
  built.dispose();
  assert.deepEqual(did, [["update", 0.5], ["let go", true, 1, { face: "happy", watches_you: true }]]);
});

test("a note held to a part of a model stands at that part, and one held to the model at its middle", async () => {
  const file = plate((file) => {
    file.mesh(SQUARE.positions, SQUARE.indices, { name: "arm", node: { translation: [4, 0, 0] } });
    file.json.scenes[0].nodes.push(1);
  });
  const note = (id: string, about: object) => within(id, { annotation: { text: id, about: { node: "bracket", ...about } } });
  const { built } = await scene([within("bracket", { model: { asset: "bracket_r4" } }), note("on the plate", { node_index: 0 }), note("on the arm", { node_index: 1 }), note("on it all", {}), note("at a point", { node_index: 1, point: { x: 1_000_000, y: 0, z: 0 } })], file);
  assert.deepEqual(built.labels.map(({ says, at }) => [says, at().toArray()]), [["on the plate", [0.5, 0.5, 0]], ["on the arm", [4.5, 0.5, 0]], ["on it all", [2.5, 0.5, 0]], ["at a point", [1, 0, 0]]]);
});

test("a note on a part stands on that part's own shapes, not on the parts under it, and goes with the part as it moves", async () => {
  // The arm hangs under the plate, four metres along: each is a part of its own.
  const nested = plate((file) => {
    file.mesh(SQUARE.positions, SQUARE.indices, { name: "arm", node: { translation: [4, 0, 0] } });
    file.json.nodes[0].children = [1];
  });
  const note = (id: string, about: object) => within(id, { annotation: { text: id, about: { node: "bracket", ...about } } });
  const still = await scene([within("bracket", { model: { asset: "bracket_r4" } }), note("on the plate", { node_index: 0 }), note("on the arm", { node_index: 1 }), note("on it all", {})], nested);
  assert.deepEqual(still.built.labels.map(({ says, at }) => [says, at().toArray()]), [["on the plate", [0.5, 0.5, 0]], ["on the arm", [4.5, 0.5, 0]], ["on it all", [2.5, 0.5, 0]]]);

  // The plate hangs from an arm that a movement carries four metres in a second: half a second in, the note is where the plate is.
  const moving = plate((file) => {
    file.json.nodes.push({ name: "arm", children: [0] });
    file.json.scenes[0].nodes = [1];
    file.json.animations = [{ name: "Wave", channels: [{ sampler: 0, target: { node: 1, path: "translation" } }], samplers: [{ input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array([0, 0, 0, 4, 0, 0]), "VEC3") }] }];
  });
  const played = await scene([within("bracket", { model: { asset: "bracket_r4", plays: "Wave" } }), note("on the plate", { node_index: 0 })], moving);
  const [label] = played.built.labels;
  assert.deepEqual(label?.at().toArray(), [0.5, 0.5, 0]);
  played.built.mixers[0]?.update(0.5);
  assert.deepEqual(label?.at().toArray(), [2.5, 0.5, 0]);
});

test("a note on a part that its bones or its morphs carry stands where the part is drawn, and so does every note on it", async () => {
  /** The square at two metres along X, with a movement of a second: where the two notes on it stand as it starts and three quarters of the way through. */
  const places = async (change: (file: GlbFile) => void) => {
    const note = (id: string) => within(id, { annotation: { text: id, about: { node: "bracket", node_index: 0 } } });
    const { built } = await scene([bracket({ plays: "Wave" }), note("one"), note("another")], plate(change));
    const stand = () => built.labels.map(({ at }) => at().toArray());
    const first = stand();
    built.mixers[0]?.update(0.75);
    return { first, then: stand() };
  };
  const wave = (file: GlbFile, node: number, path: string, to: number[], type: string) => {
    file.json.animations = [{ name: "Wave", channels: [{ sampler: 0, target: { node, path } }], samplers: [{ input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array([...to.map(() => 0), ...to]), type) }] }];
  };
  /** A joint that goes four metres along X, and one that stays: `by` says which has each corner. */
  const skinned = (by: number[]) => (file: GlbFile) => {
    file.json.nodes.push({ name: "goes" }, { name: "stays" });
    file.json.scenes[0].nodes = [0, 1, 2];
    file.json.skins = [{ joints: [1, 2] }];
    file.json.nodes[0].skin = 0;
    Object.assign(file.json.meshes[0].primitives[0].attributes, { JOINTS_0: file.list(new Uint8Array(by.flatMap((joint) => [joint, 0, 0, 0])), "VEC4"), WEIGHTS_0: file.list(new Float32Array(by.flatMap(() => [1, 0, 0, 0])), "VEC4") });
    wave(file, 1, "translation", [4, 0, 0], "VEC3");
  };
  /** Each corner goes as far along X as `far` says. */
  const morphed = (far: number[], mode = 4) => (file: GlbFile) => {
    Object.assign(file.json.meshes[0].primitives[0], { mode, targets: [{ POSITION: file.list(new Float32Array(far.flatMap((x) => [x, 0, 0])), "VEC3") }] });
    if (mode !== 4) {
      delete file.json.meshes[0].primitives[0].indices;
      delete file.json.meshes[0].primitives[0].extras;
    }
    wave(file, 0, "weights", [1], "SCALAR");
  };
  const both = (from: number, then: number) => ({ first: [[from, 0.5, 0], [from, 0.5, 0]], then: [[then, 0.5, 0], [then, 0.5, 0]] });
  assert.deepEqual(
    {
      "a joint carries every corner": await places(skinned([0, 0, 0, 0])),
      "a joint draws out one side": await places(skinned([1, 0, 0, 1])),
      "every corner is morphed": await places(morphed([4, 4, 4, 4])),
      "a morph draws out one side": await places(morphed([0, 4, 4, 0])),
      "its dots are morphed": await places(morphed([4, 4, 4, 4], 0)),
      "its lines are morphed": await places(morphed([4, 4, 4, 4], 2)),
    },
    {
      "a joint carries every corner": both(2.5, 5.5),
      "a joint draws out one side": both(2.5, 4),
      "every corner is morphed": both(2.5, 5.5),
      "a morph draws out one side": both(2.5, 4),
      "its dots are morphed": both(2.5, 5.5),
      "its lines are morphed": both(2.5, 5.5),
    },
  );
});

test("a note on a part that is morphed and at rest stands where its file's own weights have it", async () => {
  const file = plate((file) => {
    file.json.meshes[0].primitives[0].targets = [{ POSITION: file.list(new Float32Array([4, 0, 0, 4, 0, 0, 4, 0, 0, 4, 0, 0]), "VEC3") }];
    file.json.meshes[0].weights = [0.25];
  });
  const { built } = await scene([bracket(), within("note", { annotation: { text: "here", about: { node: "bracket", node_index: 0 } } })], file);
  assert.deepEqual(built.labels.map(({ at }) => at().toArray()), [[3.5, 0.5, 0]]);
});

test("parts that share one list of points each have their note where that part is drawn, by the points its own order names", async () => {
  /** Two squares four metres apart in one list of points: `left` and `right` are parts that each draw one of them, in the way `mode` says. */
  const shared = async ({ mode = 4, order = SQUARE.indices, plays, change = () => {} }: { mode?: number; order?: number[]; plays?: number; change?: (file: GlbFile) => void } = {}) => {
    const file = new GlbFile();
    file.mesh([...SQUARE.positions, ...SQUARE.positions.map((at, nth) => at + (nth % 3 === 0 ? 4 : 0))], order, { name: "left", primitive: { mode } });
    const { POSITION } = file.json.meshes[0].primitives[0].attributes;
    file.json.meshes.push({ primitives: [{ attributes: { POSITION }, indices: file.list(new Uint16Array(order.map((nth) => nth + 4)), "SCALAR"), mode }] });
    file.json.nodes.push({ mesh: 1, name: "right" });
    file.json.scenes[0].nodes = [0, 1];
    change(file);
    const note = (id: string, node_index: number) => within(id, { annotation: { text: id, about: { node: "bracket", node_index } } });
    const { built, pick } = await scene([within("bracket", { model: { asset: "bracket_r4", ...(plays === undefined ? {} : { plays: "Wave" }) } }), note("left", 0), note("right", 1)], file.done());
    if (plays !== undefined) built.mixers[0]?.update(plays);
    built.scene.updateMatrixWorld(true);
    const stand = built.labels.map(({ at }) => at().toArray());
    // Lines and dots have no face to meet: what is picked is asked of triangles alone.
    return { stand, met: mode < 4 ? undefined : stand.map(([x = 0]) => pick([x, 0.25, 5])?.pick.part_name) };
  };
  const forBoth = (file: GlbFile, change: (mesh: { weights?: number[]; primitives: { targets?: object[]; attributes: object }[] }) => void) => file.json.meshes.forEach(change);
  /** Every point goes two metres along X, and is half the way there. */
  const morphed = (file: GlbFile) => {
    const POSITION = file.list(new Float32Array(Array.from({ length: 8 }, () => [2, 0, 0]).flat()), "VEC3");
    forBoth(file, (mesh) => {
      mesh.weights = [0.5];
      for (const primitive of mesh.primitives) primitive.targets = [{ POSITION }];
    });
  };
  /** One joint, a metre along X from where the points were made for it, has every point. */
  const skinned = (file: GlbFile) => {
    file.json.nodes.push({ name: "joint", translation: [1, 0, 0] });
    file.json.scenes[0].nodes = [0, 1, 2];
    file.json.skins = [{ joints: [2] }];
    for (const node of file.json.nodes.slice(0, 2)) node.skin = 0;
    const by = { JOINTS_0: file.list(new Uint8Array(32), "VEC4"), WEIGHTS_0: file.list(new Float32Array(Array.from({ length: 8 }, () => [1, 0, 0, 0]).flat()), "VEC4") };
    forBoth(file, (mesh) => mesh.primitives.forEach(({ attributes }) => Object.assign(attributes, by)));
  };
  /** The right part goes four metres along X in a second. */
  const moving = (file: GlbFile) => {
    file.json.animations = [{ name: "Wave", channels: [{ sampler: 0, target: { node: 1, path: "translation" } }], samplers: [{ input: file.list(new Float32Array([0, 1]), "SCALAR"), output: file.list(new Float32Array([0, 0, 0, 4, 0, 0]), "VEC3") }] }];
  };
  const at = (left: number, right: number) => ({ stand: [[left, 0.5, 0], [right, 0.5, 0]], met: ["left", "right"] });
  const unmet = (left: number, right: number) => ({ ...at(left, right), met: undefined });
  assert.deepEqual(
    {
      "at rest": await shared(),
      "as strips": await shared({ mode: 5, order: [0, 1, 3, 2] }),
      "as fans": await shared({ mode: 6, order: [0, 1, 2, 3] }),
      "as lines": await shared({ mode: 2, order: [0, 1, 2, 3] }),
      "as dots": await shared({ mode: 0, order: [0, 1, 2, 3] }),
      "as dots with no order, which are the whole list": await shared({ mode: 0, change: (file) => forBoth(file, (mesh) => mesh.primitives.forEach((primitive) => Reflect.deleteProperty(primitive, "indices"))) }),
      "one of them moving": await shared({ plays: 0.25, change: moving }),
      morphed: await shared({ change: morphed }),
      "morphed, as strips": await shared({ mode: 5, order: [0, 1, 3, 2], change: morphed }),
      skinned: await shared({ change: skinned }),
      "skinned and morphed": await shared({ change: (file) => (skinned(file), morphed(file)) }),
    },
    {
      "at rest": at(0.5, 4.5),
      "as strips": at(0.5, 4.5),
      "as fans": at(0.5, 4.5),
      "as lines": unmet(0.5, 4.5),
      "as dots": unmet(0.5, 4.5),
      "as dots with no order, which are the whole list": unmet(2.5, 2.5),
      "one of them moving": at(0.5, 5.5),
      morphed: at(1.5, 5.5),
      "morphed, as strips": at(1.5, 5.5),
      skinned: at(1.5, 5.5),
      "skinned and morphed": at(2.5, 6.5),
    },
  );
});

test("a note on a part that draws nothing stands where the part is", async () => {
  // A strip of two points makes no triangle.
  const file = plate((file) => {
    file.mesh(SQUARE.positions, [0, 1], { name: "sliver", primitive: { mode: 5 }, node: { translation: [4, 0, 0] } });
    file.json.scenes[0].nodes.push(1);
  });
  const { built } = await scene([within("bracket", { model: { asset: "bracket_r4" } }), within("note", { annotation: { text: "here", about: { node: "bracket", node_index: 1 } } })], file);
  assert.deepEqual(built.labels.map(({ at }) => at().toArray()), [[4, 0, 0]]);
});

/** How much light falls at `at` on what lies there and faces `up`, by all the lights of a scene. */
function falls(built: ReturnType<typeof buildScene>, at: Vector3, up: Vector3): number {
  const place = (one: { matrixWorld: Matrix4 }) => new Vector3().setFromMatrixPosition(one.matrixWorld);
  let sum = 0;
  built.scene.traverse((one) => {
    if (one instanceof DirectionalLight) sum += one.intensity * Math.max(0, place(one).sub(place(one.target)).normalize().dot(up));
    else if (one instanceof HemisphereLight) sum += one.intensity * (one.groundColor.r + (one.color.r - one.groundColor.r) * (0.5 + 0.5 * up.y));
    else if (one instanceof PointLight || one instanceof SpotLight) {
      const from = place(one).sub(at);
      const isWithin = one instanceof PointLight || from.clone().normalize().dot(place(one).sub(place(one.target)).normalize()) > Math.cos(one.angle);
      if (isWithin) sum += (one.intensity / from.lengthSq()) * Math.max(0, from.clone().normalize().dot(up));
    }
  });
  return sum;
}

test("whatever is left out of a light, all of a scene is seen: what lies level is lit from above, and nothing is black", async () => {
  const [up, sides] = [new Vector3(0, 1, 0), [[1, 0, 0], [-1, 0, 0], [0, 0, 1], [0, 0, -1], [0, -1, 0]].map((side) => new Vector3(...(side as [number, number, number])))];
  // A bracket of two centimetres, a room and a hall, none of them about the middle of the scene.
  for (const edge of [20_000, 4_000_000, 60_000_000]) {
    const block = within("block", { solid: { form: "cuboid", size: { x: edge, y: edge, z: edge }, pose: { at: { x: 3 * edge, y: edge, z: 0 } } } });
    const metre = edge / 1_000_000;
    const top = new Vector3(3 * metre, 1.5 * metre, 0);
    const lit = async (light?: object, more: NodeView[] = []) => {
      const { built } = await scene([block, ...more, ...(light ? [within("light", { light } as NodeView["is"], more.length > 0 ? { inside: more[0]?.node as string } : {})] : [])]);
      return { top: falls(built, top, up), sides: sides.map((side) => falls(built, top, side)) };
    };
    const above = { at: { x: 3 * edge, y: 3 * edge, z: 0 } };
    for (const light of [undefined, { form: "sun" }, { form: "sun", pose: above }, { form: "sky" }, { form: "point" }, { form: "point", pose: above }, { form: "spot" }, { form: "spot", pose: above }, { form: "sun", color: "#ffffff" }]) {
      const { top: lies, sides: stands } = await lit(light);
      assert.ok(lies > 1 && lies < 6, `${edge} ${JSON.stringify(light)}: ${lies}`);
      assert.ok(Math.min(...stands) > 0.01, `${edge} ${JSON.stringify(light)}: ${stands.join(" ")}`);
    }
    // One that shines level, or up, as it says it does, leaves what lies level to the sky.
    for (const turn of [{ x: 0, y: 0, z: 0 }, { x: 90_000, y: 0, z: 0 }]) assert.equal((await lit({ form: "sun", pose: { turn } })).top, 0.15);
    // A group that is turned turns what is said of a light in it, and not what is left out.
    const over = within("over", { group: { pose: { turn: { x: 180_000, y: 0, z: 0 } } } });
    assert.equal((await lit({ form: "sun" }, [over])).top, (await lit({ form: "sun" })).top);
    assert.ok((await lit({ form: "sun", strength: 1000, pose: { turn: { x: 90_000, y: 0, z: 0 } } }, [over])).top > 1.14);
  }
  // A lantern at night lights its room, and the sky that nobody asked for is a small part of that.
  const floor = within("floor", { solid: { form: "cuboid", size: { x: 4_000_000, y: 100_000, z: 4_000_000 } } });
  const night = async (light: object) => falls((await scene([floor, within("light", { light } as NodeView["is"])])).built, new Vector3(0, 0.05, 0), up);
  for (const light of [{ form: "point", strength: 2000, pose: { at: { x: 0, y: 1_500_000, z: 0 } } }, { form: "sun", strength: 600, pose: { turn: { x: -90_000, y: 0, z: 0 } } }]) {
    const all = await night(light);
    assert.ok(all - 0.15 > 3 * 0.15, `${JSON.stringify(light)}: ${all}`);
  }
  // What is said is what is done: nothing is lit beside a sky that is dark.
  const { built } = await scene([within("sky", { light: { form: "sky", strength: 0 } })]);
  assert.equal(falls(built, new Vector3(), up), 0);
});

test("a light that names no colour is white in a light theme and in a dark one, and one that names a colour of the theme is of that", () => {
  for (const palette of [new Palette(false), new Palette(true)]) {
    const colours = (light: object) => {
      const { scene } = buildScene({ scene: SCENE, nodes: ["sun", "sky", "point", "spot"].map((form) => within(form, { light: { form, ...light } } as NodeView["is"])), skipped: new Set(), budget: DESK, colour: (colour, otherwise) => palette.of(colour, otherwise), model: () => undefined, pictures: new Map() });
      const found: string[] = [];
      scene.traverse((one) => {
        if (one instanceof DirectionalLight || one instanceof HemisphereLight || one instanceof PointLight || one instanceof SpotLight) found.push(`#${one.color.getHexString()}`);
      });
      return found;
    };
    assert.deepEqual(colours({}), Array(4).fill("#ffffff"));
    assert.deepEqual(colours({ color: "blue" }), Array(4).fill(palette.theme("blue")));
  }
});
