// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// One scene of a canvas as something to draw: its solids, blocks, lights,
// measures and models, each made from what the document says and from
// nothing else. A scene is right-handed and Y-up; a length arrives in
// micrometres and is a metre for every 1,000,000 here. A ray that meets the
// drawing says which node, part and face it met, and where.

import {
  AnimationMixer,
  Box3,
  BoxGeometry,
  BufferAttribute,
  BufferGeometry,
  CapsuleGeometry,
  Color,
  ConeGeometry,
  CylinderGeometry,
  DirectionalLight,
  GridHelper,
  Group,
  HemisphereLight,
  InstancedMesh,
  type Intersection,
  Line,
  LineBasicMaterial,
  Matrix3,
  Matrix4,
  Mesh,
  MeshStandardMaterial,
  type Object3D,
  PlaneGeometry,
  PointLight,
  type Points,
  type Raycaster,
  Scene,
  SkinnedMesh,
  Sphere,
  SphereGeometry,
  SpotLight,
  type Texture,
  TorusGeometry,
  Vector3,
} from "three";

import type { Avatar, Extensions } from "./extensions.ts";
import type { Inspected } from "./glb.ts";
import type { Instance, Model, PartData } from "./gltf3d.ts";
import type { Laid } from "./laid3d.ts";
import { type Hit, METRE } from "./pick.ts";
import { blockMaterial, copiesOf, voxelGrid } from "./preflight.ts";
import { type Tags, surfaceAt } from "./sculta.ts";
import type { AssetId, Blob, Hold, Kinds, Material, NodeId, NodeView, Pose, PreflightBudget, Vector } from "./types.ts";
import { kindOf, propsOf } from "./types.ts";

/** What a scene is made from. */
export interface SceneInput {
  scene: NodeView;
  /** What the scene holds, at any depth, a container before what is in it. */
  nodes: readonly NodeView[];
  /** Nodes that are not drawn, each as a placeholder of its own. */
  skipped: ReadonlySet<NodeId>;
  budget: PreflightBudget;
  /** A colour as a page takes one. */
  colour(colour: string | undefined, otherwise: string): string;
  /** A model's file made ready, with its hash and its face tags where those are whole. */
  model(view: NodeView): { model: Model; file: Inspected; blob: Blob; tags: Tags | undefined } | undefined;
  /** Plays an avatar, where a host's build gives what does. */
  avatar?: Extensions["avatar"];
  /** The picture assets that are ready, for the materials that name them. What an earlier making of the scene was drawn with and this one is not is let go of. */
  pictures: ReadonlyMap<AssetId, Laid>;
}

/** A place a person can look from. */
export interface Bookmark {
  node: NodeId;
  name: string;
  eye: Vector3;
  looks_at: Vector3;
  /** Degrees. */
  field: number;
}

export interface Label {
  node: NodeId;
  /** Where it stands now: a note held to a part of a model stands where the part is, as it moves. Notes held to one part have this in common, so that it is worked out once for them all. */
  at(): Vector3;
  says: string;
}

export interface BuiltScene {
  scene: Scene;
  mixers: AnimationMixer[];
  /** The avatars that play in it. */
  avatars: Avatar[];
  /** The nodes whose avatar something plays. */
  played: Set<NodeId>;
  bookmarks: Bookmark[];
  /** Measures and annotations: words that stand at a place. */
  labels: Label[];
  /** The least sphere around what is drawn. */
  around: Sphere;
  sky: Color;
  dispose(): void;
}

/** What a drawn thing says of the node it belongs to. */
interface Owned {
  node: NodeId;
  of: Hit["of"];
  /** The space a pick's `point` is in: a model's asset root, or the node itself. */
  space: Object3D;
  tags?: Tags | undefined;
}

const metres = ({ x, y, z }: Vector): Vector3 => new Vector3(x / METRE, y / METRE, z / METRE);
const DEGREE = Math.PI / 180_000;
/** The micrometres in each unit a scene shows its lengths in. */
const UNITS: Record<NonNullable<Kinds["scene"]["unit"]>, number> = { mm: 1000, cm: 10_000, m: METRE, inch: 25_400 };

function pose(object: Object3D, said: Pose | undefined): void {
  if (said?.at) object.position.copy(metres(said.at));
  if (said?.turn) object.rotation.set(said.turn.x * DEGREE, said.turn.y * DEGREE, said.turn.z * DEGREE, "XYZ");
  if (said?.scale !== undefined) object.scale.setScalar(said.scale / 1000);
}

/** A wedge: a box cut from one top edge to the opposite bottom edge. */
function wedge(): BufferGeometry {
  const [a, b, c, d, e, f] = [[-0.5, -0.5, -0.5], [0.5, -0.5, -0.5], [0.5, -0.5, 0.5], [-0.5, -0.5, 0.5], [-0.5, 0.5, -0.5], [0.5, 0.5, -0.5]] as const;
  const faces = [a, b, c, a, c, d, a, e, f, a, f, b, e, d, c, e, c, f, a, d, e, b, f, c];
  const made = new BufferGeometry();
  made.setAttribute("position", new BufferAttribute(new Float32Array(faces.flat()), 3));
  made.computeVertexNormals();
  return made;
}

function solidGeometry(form: Kinds["solid"]["form"], size: Vector3): BufferGeometry {
  const { x: w, y: h, z: d } = size;
  switch (form) {
    case "sphere":
      return new SphereGeometry(0.5, 32, 16).scale(w, h, d);
    case "cylinder":
      return new CylinderGeometry(0.5, 0.5, 1, 32).scale(w, h, d);
    case "cone":
      return new ConeGeometry(0.5, 1, 32).scale(w, h, d);
    case "capsule":
      return new CapsuleGeometry(w / 2, Math.max(0, h - w), 8, 16).scale(1, 1, d / (w || 1));
    case "torus":
      return new TorusGeometry(Math.max(0.0001, (w - h) / 2), h / 2, 16, 48).rotateX(Math.PI / 2).scale(1, 1, d / (w || 1));
    case "plane":
      return new PlaneGeometry(w, d).rotateX(-Math.PI / 2);
    case "wedge":
      return wedge().scale(w, h, d);
    default:
      return new BoxGeometry(w, h, d);
  }
}

/**
 * What widens a box to a shape of a model as it is drawn now, by the points
 * it draws: parts of a file may share one list of points, and each draws
 * those its own order names, or all of them where it has none. A shape that
 * is skinned or morphed is taken point by point, each where its morphs and
 * its bones have it. Any other has one box around its points, which goes
 * where the shape goes.
 */
function widening(shape: Mesh | Line | Points): (around: Box3) => void {
  const { index, morphAttributes } = shape.geometry;
  const points = shape.geometry.getAttribute("position");
  const named = new Uint8Array(points.count).fill(index ? 0 : 1);
  for (const nth of index?.array ?? []) named[nth] = 1;
  const drawn = Uint32Array.from(named.keys()).filter((nth) => named[nth] === 1);
  const [at, off] = [new Vector3(), new Vector3()];
  if (!(shape.userData.part as PartData).shaped) {
    const box = new Box3();
    for (const nth of drawn) box.expandByPoint(at.fromBufferAttribute(points, nth));
    return (around) => {
      shape.updateMatrixWorld();
      around.union(box.clone().applyMatrix4(shape.matrixWorld));
    };
  }
  const skinned = shape instanceof SkinnedMesh ? shape : undefined;
  return (around) => {
    for (const bone of skinned?.skeleton.bones ?? []) bone.updateWorldMatrix(true, false);
    shape.updateMatrixWorld();
    const morphs = (morphAttributes.position ?? []).map((by, nth) => ({ by, much: shape.morphTargetInfluences?.[nth] ?? 0 })).filter(({ much }) => much !== 0);
    for (const nth of drawn) {
      at.fromBufferAttribute(points, nth);
      for (const { by, much } of morphs) at.addScaledVector(off.fromBufferAttribute(by, nth), much);
      skinned?.applyBoneTransform(nth, at);
      around.expandByPoint(at.applyMatrix4(shape.matrixWorld));
    }
  };
}

/** Makes a scene of the document ready to draw. */
export function buildScene(input: SceneInput): BuiltScene {
  const made: { dispose(): void }[] = [];
  try {
    return assemble(input, made);
  } catch (error) {
    // What was made of a scene that could not be finished is let go of, every piece of it.
    for (const one of made) one.dispose();
    throw error;
  }
}

function assemble(input: SceneInput, made: { dispose(): void }[]): BuiltScene {
  const { nodes, skipped, colour } = input;
  const said = propsOf(input.scene, "scene") ?? {};
  const scene = new Scene();
  const mixers: AnimationMixer[] = [];
  const avatars: Avatar[] = [];
  const played = new Set<NodeId>();
  /** The textures its materials are drawn with. */
  const worn = new Set<Texture>();
  const bookmarks: Bookmark[] = [];
  const objects = new Map<NodeId, Object3D>([[input.scene.node, scene]]);
  /** The parts of each model that is drawn, by their place in its file. */
  const parts = new Map<NodeId, readonly (Object3D | undefined)[]>();
  const drawn = new Group();
  scene.add(drawn);

  /**
   * A material of the document's, for a shape made here or for a part of a
   * model.
   *
   * What is seen through is `opacity` alone. A solid of full opacity covers
   * what is behind it whatever its picture's alpha says, and writes its
   * depth, so that nothing is sorted for it. One of less is blended, by its
   * opacity and its picture's alpha together.
   */
  function material(of: Material | undefined, on: "shape" | "part" = "shape"): MeshStandardMaterial {
    const tint = new Color(colour(of?.color, "gray"));
    const map = of?.texture === undefined ? undefined : input.pictures.get(of.texture)?.as(of.blocky === true, on);
    if (map) worn.add(map);
    const opacity = (of?.opacity ?? 1000) / 1000;
    // What glows gives off its own colour, whatever lights it. What does not gives off none.
    const glow = of?.glow === undefined ? new Color(0x000000) : new Color(colour(of.glow, "raised"));
    const one = new MeshStandardMaterial({ color: tint, metalness: (of?.metal ?? 0) / 1000, roughness: (of?.rough ?? 700) / 1000, opacity, transparent: opacity < 1, emissive: glow, ...(map ? { map } : {}) });
    made.push(one);
    return one;
  }
  const owned = (object: Object3D, owner: Owned) => void (object.userData.owner = owner);

  for (const view of nodes) {
    if (view.hidden || skipped.has(view.node)) continue;
    const holder = objects.get(view.inside ?? "") ?? drawn;
    const within = holder === scene ? drawn : holder;
    const kind = kindOf(view);
    if (kind === "group") {
      const group = new Group();
      pose(group, propsOf(view, "group")?.pose);
      within.add(group);
      objects.set(view.node, group);
    } else if (kind === "solid") {
      const solid = propsOf(view, "solid") ?? {};
      const owner = new Group();
      pose(owner, solid.pose);
      const shape = solidGeometry(solid.form, metres(solid.size ?? { x: METRE, y: METRE, z: METRE }));
      made.push(shape);
      const [count, step] = [solid.again ?? { x: 1, y: 1, z: 1 }, metres(solid.again?.step ?? { x: 0, y: 0, z: 0 })];
      const copies = copiesOf(solid.again);
      let mesh: Mesh;
      if (copies === 1) mesh = new Mesh(shape, material(solid.material));
      else {
        const many = new InstancedMesh(shape, material(solid.material), copies);
        let nth = 0;
        for (let x = 0; x < Math.max(1, count.x); x++) for (let y = 0; y < Math.max(1, count.y); y++) for (let z = 0; z < Math.max(1, count.z); z++) many.setMatrixAt(nth++, new Matrix4().makeTranslation(x * step.x, y * step.y, z * step.z));
        made.push(many);
        mesh = many;
      }
      owned(mesh, { node: view.node, of: { geometry: view.geometry }, space: owner });
      owner.add(mesh);
      within.add(owner);
      objects.set(view.node, owner);
    } else if (kind === "voxels") {
      const voxels = propsOf(view, "voxels") ?? {};
      const grid = voxelGrid(voxels, input.budget);
      if ("refused" in grid) continue;
      const owner = new Group();
      pose(owner, voxels.pose);
      const edge = (voxels.edge ?? METRE) / METRE;
      const box = new BoxGeometry(edge, edge, edge);
      made.push(box);
      const { low, size, cells } = grid.ok;
      const at = (x: number, y: number, z: number) => (x < 0 || y < 0 || z < 0 || x >= size.x || y >= size.y || z >= size.z ? 0 : (cells[(z * size.y + y) * size.x + x] as number));
      const places: Matrix4[][] = (voxels.blocks ?? []).map(() => []);
      for (let z = 0; z < size.z; z++) {
        for (let y = 0; y < size.y; y++) {
          for (let x = 0; x < size.x; x++) {
            const block = at(x, y, z);
            // A block with another against every face is seen by nobody.
            if (block === 0 || (at(x + 1, y, z) && at(x - 1, y, z) && at(x, y + 1, z) && at(x, y - 1, z) && at(x, y, z + 1) && at(x, y, z - 1))) continue;
            places[block - 1]?.push(new Matrix4().makeTranslation((low.x + x + 0.5) * edge, (low.y + y + 0.5) * edge, (low.z + z + 0.5) * edge));
          }
        }
      }
      for (const [nth, block] of (voxels.blocks ?? []).entries()) {
        const stand = places[nth] ?? [];
        if (stand.length === 0) continue;
        const many = new InstancedMesh(box, material(blockMaterial(block.material)), stand.length);
        stand.forEach((place, index) => many.setMatrixAt(index, place));
        owned(many, { node: view.node, of: { geometry: view.geometry }, space: owner });
        made.push(many);
        owner.add(many);
      }
      within.add(owner);
      objects.set(view.node, owner);
    } else if (kind === "light") {
      const light = propsOf(view, "light") ?? {};
      const tint = new Color(colour(light.color, "raised"));
      const strength = (light.strength ?? 1000) / 1000;
      const holder3 = new Group();
      pose(holder3, light.pose);
      const forward = new Vector3(0, 0, -1).applyEuler(holder3.rotation);
      if (light.form === "sky") within.add(new HemisphereLight(tint, new Color(0x444444), strength));
      else if (light.form === "point") holder3.add(new PointLight(tint, strength, 0, 2));
      else if (light.form === "spot") {
        const spot = new SpotLight(tint, strength, 0, ((light.cone ?? 45_000) * DEGREE) / 2, 0.3, 2);
        spot.target.position.copy(forward);
        holder3.add(spot, spot.target);
      } else {
        const sun = new DirectionalLight(tint, strength);
        sun.position.copy(forward).multiplyScalar(-1);
        within.add(sun, sun.target);
      }
      within.add(holder3);
    } else if (kind === "camera") {
      const camera = propsOf(view, "camera") ?? {};
      if (camera.eye && camera.looks_at) bookmarks.push({ node: view.node, name: view.name ?? "View", eye: metres(camera.eye), looks_at: metres(camera.looks_at), field: (camera.field ?? 50_000) / 1000 });
    } else if (kind === "model") {
      const model = propsOf(view, "model") ?? {};
      const ready = input.model(view);
      if (!ready) continue;
      const owner = new Group();
      pose(owner, model.pose);
      const instance: Instance = ready.model.instance();
      made.push(instance);
      owner.add(instance.root);
      for (const part of model.parts ?? []) {
        for (const child of instance.nodes[part.node_index]?.children ?? []) {
          if (!child.userData.part) continue;
          if (part.hidden) child.visible = false;
          if (part.material && child instanceof Mesh) child.material = material(part.material, "part");
        }
      }
      const avatar = input.avatar?.(ready.file, instance, { ...(model.face === undefined ? {} : { face: model.face }), ...(model.watches_you === undefined ? {} : { watches_you: model.watches_you }) });
      if (avatar) {
        played.add(view.node);
        avatars.push(avatar);
        made.push(avatar);
      }
      instance.root.traverse((object) => object.userData.part && owned(object, { node: view.node, of: { asset: ready.blob }, space: instance.root, tags: ready.tags }));
      const clip = model.plays === undefined ? undefined : instance.clips.find(({ name }) => name === model.plays);
      if (clip) {
        const mixer = new AnimationMixer(instance.root);
        mixer.clipAction(clip).play();
        mixers.push(mixer);
        // What a movement moves is not at rest, and neither is anything below it.
        for (const track of clip.tracks) instance.root.getObjectByProperty("uuid", track.name.slice(0, track.name.indexOf(".")))?.traverse((object) => void (object.userData.moving = true));
      }
      // The renderer works out a skinned part's bounds at its first frame alone, and skips what they say is out of view. One that moves is drawn whatever they say, and an avatar may move any it has.
      instance.root.traverse((object) => {
        if (object instanceof SkinnedMesh && (avatar || [object, ...object.skeleton.bones].some(({ userData }) => userData.moving === true))) object.frustumCulled = false;
      });
      parts.set(view.node, instance.nodes);
      within.add(owner);
      objects.set(view.node, owner);
    }
  }
  scene.updateMatrixWorld(true);

  const plays = mixers.length > 0 || avatars.length > 0;
  const middles = new Map<Object3D, () => Vector3>();
  /**
   * The middle of a part of a model, which is its own shapes and none of the
   * parts under it, or its own place where they draw nothing. Where something
   * plays it is worked out anew each time it is asked for.
   */
  const middleOf = (part: Object3D): (() => Vector3) => {
    let middle = middles.get(part);
    if (!middle) {
      const shapes = (part.children.filter((shape) => shape.userData.part) as (Mesh | Line | Points)[]).map(widening);
      const now = () => {
        part.updateWorldMatrix(true, false);
        const around = new Box3();
        for (const widen of shapes) widen(around);
        return around.isEmpty() ? new Vector3().setFromMatrixPosition(part.matrixWorld) : around.getCenter(new Vector3());
      };
      const first = now();
      middles.set(part, (middle = plays ? now : () => first));
    }
    return middle;
  };
  /** Where a hold is in the scene: its point in its node's own space, or the middle of the part of the model it names, or the node's middle. */
  const held = (hold: Hold | undefined): (() => Vector3) | undefined => {
    const object = hold ? objects.get(hold.node) : undefined;
    if (!hold || !object || object === scene) return undefined;
    const part = hold.point || hold.node_index === undefined ? undefined : parts.get(hold.node)?.[hold.node_index];
    if (part) return middleOf(part);
    const at = hold.point ? object.localToWorld(metres(hold.point)) : new Box3().setFromObject(object).getCenter(new Vector3());
    return () => at;
  };
  const labels: Label[] = [];
  const stroke = new LineBasicMaterial({ color: new Color(colour("accent", "accent")) });
  made.push(stroke);
  for (const view of nodes) {
    if (view.hidden || skipped.has(view.node)) continue;
    const measure = propsOf(view, "measure");
    const annotation = propsOf(view, "annotation");
    if (measure) {
      const [from, to] = [held(measure.from)?.(), held(measure.to)?.()];
      if (!from || !to) continue;
      // Along one axis of the scene, it runs as far as its other end reaches along that axis.
      const along = measure.along ?? "straight";
      const end = along === "straight" ? to : from.clone();
      if (along !== "straight") end[along] = to[along];
      const line = new BufferGeometry().setFromPoints([from, end]);
      made.push(line);
      drawn.add(new Line(line, stroke));
      const unit = said.unit ?? "m";
      const length = (view.length ?? Math.round(from.distanceTo(end) * METRE)) / UNITS[unit];
      const middle = from.clone().lerp(end, 0.5);
      labels.push({ node: view.node, at: () => middle, says: `${Number(length.toFixed(3))} ${unit === "inch" ? "in" : unit}` });
    } else if (annotation) {
      const at = held(annotation.about);
      if (at) labels.push({ node: view.node, at, says: `${annotation.resolved ? "✓ " : ""}${annotation.text ?? ""}` });
    }
  }

  const box = new Box3().setFromObject(drawn);
  const around = box.isEmpty() ? new Sphere(new Vector3(), 1) : box.getBoundingSphere(new Sphere());
  around.radius = Math.max(around.radius, 0.05);
  if (said.ground === "grid" || said.ground === "floor") {
    // A square of the grid is the power of ten that suits what stands on it: a metre under a hut, a centimetre under a bracket.
    const span = 10 ** Math.floor(Math.log10(around.radius)) * 40;
    const ground = said.ground === "grid" ? new GridHelper(span, 40, colour("quiet", "quiet"), colour("line", "line")) : new Mesh(new PlaneGeometry(span, span).rotateX(-Math.PI / 2), material({ color: "ground", rough: 1000 }));
    ground.position.y = Math.min(0, box.isEmpty() ? 0 : box.min.y);
    if (ground instanceof GridHelper) made.push(ground);
    else made.push(ground.geometry);
    scene.add(ground);
  }
  // A scene nobody lit is lit plainly, so that it is seen.
  if (!nodes.some((view) => kindOf(view) === "light" && !view.hidden)) {
    const sun = new DirectionalLight(0xffffff, 2);
    sun.position.set(0.6, 1, 0.8);
    scene.add(new HemisphereLight(0xffffff, 0x666666, 1.2), sun);
  }
  scene.updateMatrixWorld(true);
  for (const laid of input.pictures.values()) laid.keep(worn);
  return { scene, mixers, avatars, played, bookmarks, labels, around, sky: new Color(colour(said.sky, "ground")), dispose: () => made.forEach((one) => one.dispose()) };
}

/** What a ray met first in a scene: the node it belongs to, and the hit. Nothing where it met nothing of the document's. */
export function castRay(built: BuiltScene, ray: Raycaster, surfaces: (owner: NodeId) => boolean): { node: NodeId; hit: Hit } | undefined {
  // What is hidden is not drawn, and is met by nothing.
  const hits: Intersection[] = [];
  built.scene.traverseVisible((object) => void ray.intersectObject(object, false, hits));
  for (const met of hits) {
    const owner = met.object.userData.owner as Owned | undefined;
    if (!owner) continue;
    const part = met.object.userData.part as PartData | undefined;
    let moving = false;
    for (let above: Object3D | null = met.object; above && !moving; above = above.parent) moving = above.userData.moving === true;
    const inward = new Matrix4().copy(owner.space.matrixWorld).invert();
    // A normal is turned by the inverse transpose of what moves the points: under a stretch it leans the other way.
    const normal = (met.face?.normal.clone() ?? new Vector3(0, 1, 0)).applyNormalMatrix(new Matrix3().getNormalMatrix(inward.clone().multiply(met.object.matrixWorld)));
    const surface = part && met.faceIndex != null && surfaces(owner.node) ? surfaceAt(owner.tags, part.mesh, part.primitive, met.faceIndex) : undefined;
    return {
      node: owner.node,
      hit: {
        of: owner.of,
        ...(part ? { node_index: part.node_index } : {}),
        ...(part?.part_name !== undefined ? { part_name: part.part_name } : {}),
        ...(surface ? { surface } : {}),
        world: met.point.clone(),
        point: met.point.clone().applyMatrix4(inward),
        normal,
        atRest: !moving && part?.shaped !== true,
      },
    };
  }
  return undefined;
}
