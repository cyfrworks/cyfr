// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A part of a model that its joints carry or its morphs move, as a ray meets
// it. The triangles of its shape are parted in two by where they lie at rest,
// and each half again, down to a few that lie together. Of each such patch it
// is known, from when the file was made ready, where its points are at rest,
// how far each morph moves them, and where those are that each joint carries.
// Where a patch can be now follows from how much of each morph there is and
// from where its joints are, so that a ray looks at the points of those few
// patches alone that it may meet, however the part has moved. Whether the
// part is in the picture, and so drawn, goes by the same: what is drawn and
// what a ray meets are both told by the pose there is now, and by nothing
// kept from before.

import { type Bone, Box3, BufferAttribute, BufferGeometry, FrontSide, type Frustum, type FrustumArray, type Intersection, type Line, type Material, Matrix3, Matrix4, Mesh, Points, type Ray, type Raycaster, SkinnedMesh, Sphere, Triangle, Vector3, Vector4 } from "three";

/** The most triangles in a patch that is not parted further. */
const FEW = 64;

/** Where points of a shape are before anything moves them, and how far its morphs can. */
export interface Reach {
  /** The box around them at rest. */
  rest: Box3;
  /** The least and the most that each shape it morphs to moves one of them, along each axis: six figures for each. */
  morphs: Float32Array;
}

/** Triangles of a shape that lie together at rest. */
export interface Patch extends Reach {
  /** Each joint that carries a point of theirs, and the box around those points at rest. */
  carried: Map<number, Box3>;
  /** The least and the most that the weights of one point come to, and the most they come to without their signs. A file should have each at 1, and nothing holds it to that. */
  least: number;
  most: number;
  size: number;
  /** The two patches it is parted in, or its triangles, each by its place in the shape's order. */
  of: readonly [Patch, Patch] | Uint32Array;
}

/** The place in a shape's points of a corner, counted over its triangles. */
const cornerOf = ({ index }: BufferGeometry, nth: number): number => index?.getX(nth) ?? nth;

/** Widens how far morphs move some points by how far they move others. */
function spread(morphs: Float32Array, least: ArrayLike<number>, most: ArrayLike<number>, from: number): void {
  for (let along = 0; along < 3; along++) {
    morphs[from + along] = Math.min(morphs[from + along] as number, least[along] as number);
    morphs[from + 3 + along] = Math.max(morphs[from + 3 + along] as number, most[along] as number);
  }
}

function reachOf(shape: BufferGeometry, named: Iterable<number>): Reach {
  const [points, by] = [shape.getAttribute("position"), shape.morphAttributes.position ?? []];
  const made = { rest: new Box3(), morphs: Float32Array.from({ length: by.length * 6 }, (_, nth) => (nth % 6 < 3 ? Infinity : -Infinity)) };
  const at = new Vector3();
  const far: [number, number, number] = [0, 0, 0];
  for (const nth of named) {
    made.rest.expandByPoint(at.fromBufferAttribute(points, nth));
    for (const [which, to] of by.entries()) spread(made.morphs, at.fromBufferAttribute(to, nth).toArray(far), far, which * 6);
  }
  return made;
}

/** Takes a shape of lines or dots whole. */
export const strokesOf = (shape: BufferGeometry): Reach => reachOf(shape, shape.index?.array ?? new Uint32Array(shape.getAttribute("position").count).keys());

/** Takes a shape of triangles in patches. */
export function patchesOf(shape: BufferGeometry): Patch {
  const [points, joints, weights] = [shape.getAttribute("position"), shape.getAttribute("skinIndex"), shape.getAttribute("skinWeight")] as [BufferAttribute, BufferAttribute | undefined, BufferAttribute | undefined];
  const count = Math.floor((shape.index ?? points).count / 3);
  const [at, held, much] = [new Vector3(), new Vector4(), new Vector4()];
  /** The middle of each triangle, times three. */
  const middles = new Float64Array(count * 3);
  for (let place = 0; place < count * 3; place += 3) {
    const [a, b, c] = [cornerOf(shape, place), cornerOf(shape, place + 1), cornerOf(shape, place + 2)];
    middles[place] = points.getX(a) + points.getX(b) + points.getX(c);
    middles[place + 1] = points.getY(a) + points.getY(b) + points.getY(c);
    middles[place + 2] = points.getZ(a) + points.getZ(b) + points.getZ(c);
  }

  function few(triangles: Uint32Array): Patch {
    const named = new Set<number>();
    for (const nth of triangles) for (let corner = 0; corner < 3; corner++) named.add(cornerOf(shape, nth * 3 + corner));
    const made = { ...reachOf(shape, named), carried: new Map<number, Box3>(), least: Infinity, most: -Infinity, size: 0, of: triangles };
    if (!joints || !weights) return made;
    for (const nth of named) {
      at.fromBufferAttribute(points, nth);
      const by = held.fromBufferAttribute(joints, nth).toArray();
      let [sum, size] = [0, 0];
      for (const [which, weight] of much.fromBufferAttribute(weights, nth).toArray().entries()) {
        if (weight === 0) continue;
        sum += weight;
        size += Math.abs(weight);
        const joint = by[which] as number;
        let box = made.carried.get(joint);
        if (!box) made.carried.set(joint, (box = new Box3()));
        box.expandByPoint(at);
      }
      made.least = Math.min(made.least, sum);
      made.most = Math.max(made.most, sum);
      made.size = Math.max(made.size, size);
    }
    return made;
  }

  function patch(triangles: Uint32Array): Patch {
    if (triangles.length <= FEW) return few(triangles);
    const box = new Box3();
    for (const nth of triangles) box.expandByPoint(at.fromArray(middles, nth * 3));
    // They are parted at the middle of the longest way they lie, those before it first.
    const long = box.getSize(new Vector3()).toArray();
    const along = long.indexOf(Math.max(...long));
    const middle = box.getCenter(at).toArray()[along] as number;
    let before = 0;
    for (let place = 0; place < triangles.length; place++) {
      const nth = triangles[place] as number;
      if ((middles[nth * 3 + along] as number) >= middle) continue;
      triangles[place] = triangles[before] as number;
      triangles[before++] = nth;
    }
    // Those that lie all in one place are parted by their number.
    const cut = before || triangles.length >> 1;
    const [one, other] = [patch(triangles.subarray(0, cut)), patch(triangles.subarray(cut))];
    const morphs = one.morphs.slice();
    for (let from = 0; from < morphs.length; from += 6) spread(morphs, other.morphs.subarray(from), other.morphs.subarray(from + 3), from);
    const carried = new Map([...one.carried].map(([joint, around]) => [joint, around.clone()]));
    for (const [joint, around] of other.carried) carried.set(joint, (carried.get(joint) ?? new Box3()).union(around));
    return { rest: one.rest.clone().union(other.rest), morphs, carried, least: Math.min(one.least, other.least), most: Math.max(one.most, other.most), size: Math.max(one.size, other.size), of: [one, other] };
  }

  return patch(Uint32Array.from({ length: count }, (_, nth) => nth));
}

/** What a box is worked out with. It is asked for each part at every frame, and makes none of these anew. */
const [carry, stretch, moved, wider, middle, half, end, origin, shares] = [new Matrix4(), new Matrix3(), new Vector3(), new Vector3(), new Vector3(), new Vector3(), new Vector3(), new Vector3(), new Vector4()];

/** Takes how far the morphs of a part move points of its shape now, by as much of each as there is: about `moved`, and at most `wider` off from there. Morphs that turn normals alone move none. */
function morph({ morphTargetInfluences = [] }: Mesh | Line | Points, { morphs }: Reach): void {
  moved.set(0, 0, 0);
  wider.set(0, 0, 0);
  for (let from = 0; from < morphs.length; from += 6) {
    const much = morphTargetInfluences[from / 6] ?? 0;
    if (much === 0) continue;
    middle.fromArray(morphs, from);
    half.fromArray(morphs, from + 3);
    moved.addScaledVector(middle, much / 2).addScaledVector(half, much / 2);
    wider.addScaledVector(half.sub(middle), Math.abs(much) / 2);
  }
}

/** Widens `around` to where `by` carries the points of a box at rest, once their morphs have moved them. */
function widen(around: Box3, rest: Box3, by: Matrix4): Box3 {
  stretch.setFromMatrix4(by);
  stretch.elements.forEach((much, place) => (stretch.elements[place] = Math.abs(much)));
  rest.getCenter(middle).add(moved).applyMatrix4(by);
  rest.getSize(half).multiplyScalar(0.5).add(wider).applyMatrix3(stretch);
  return around.expandByPoint(end.subVectors(middle, half)).expandByPoint(end.addVectors(middle, half));
}

/** The box in the scene that points of a part that no joint carries are within now, wherever in their own box they are. */
function around(part: Mesh | Line | Points, reach: Reach): Box3 {
  morph(part, reach);
  return widen(new Box3(), reach.rest, part.matrixWorld);
}

/** The triangles a ray may meet: those of the patches that can be where it goes. */
function* near(whole: Patch, ray: Ray, around: (patch: Patch) => Box3): Generator<number> {
  const waiting = [whole];
  for (let patch = waiting.pop(); patch; patch = waiting.pop()) {
    if (!ray.intersectsBox(around(patch))) continue;
    if (patch.of instanceof Uint32Array) yield* patch.of;
    else waiting.push(...patch.of);
  }
}

/** Holds a ray against triangles of a part, each where it is drawn now. */
function meet(part: Mesh, triangles: Iterable<number>, { ray, near, far }: Raycaster, met: Intersection[]): void {
  const local = ray.clone().applyMatrix4(new Matrix4().copy(part.matrixWorld).invert());
  // A triangle is met from behind only where that side of it is drawn.
  const culled = [part.material].flat().every(({ side }) => side === FrontSide);
  const [a, b, c] = [new Vector3(), new Vector3(), new Vector3()];
  for (const nth of triangles) {
    const [p, q, r] = [cornerOf(part.geometry, nth * 3), cornerOf(part.geometry, nth * 3 + 1), cornerOf(part.geometry, nth * 3 + 2)];
    const point = local.intersectTriangle(part.getVertexPosition(p, a), part.getVertexPosition(q, b), part.getVertexPosition(r, c), culled, new Vector3())?.applyMatrix4(part.matrixWorld);
    if (!point) continue;
    const distance = point.distanceTo(ray.origin);
    if (distance >= near && distance <= far) met.push({ distance, point, object: part, faceIndex: nth, face: { a: p, b: q, c: r, normal: Triangle.getNormal(a, b, c, new Vector3()), materialIndex: 0 } });
  }
}

/** A part that its morphs alone move, which is drawn and is met by a ray where they have it now. */
export class MorphedPart extends Mesh {
  readonly #whole: Patch;

  constructor(shape: BufferGeometry, material: Material, whole: Patch) {
    super(shape, material);
    this.#whole = whole;
  }

  override intersectsFrustum(frustum: Frustum | FrustumArray): boolean {
    return frustum.intersectsBox(around(this, this.#whole));
  }

  override raycast(caster: Raycaster, met: Intersection[]): void {
    meet(this, near(this.#whole, caster.ray, (patch) => around(this, patch)), caster, met);
  }
}

/** A skinned part, which is drawn and is met by a ray where its joints have it now. */
export class SkinnedPart extends SkinnedMesh {
  readonly #whole: Patch;

  constructor(shape: BufferGeometry, material: Material, whole: Patch) {
    super(shape, material);
    this.#whole = whole;
  }

  override intersectsFrustum(frustum: Frustum | FrustumArray): boolean {
    return frustum.intersectsBox(this.#around(this.#whole));
  }

  override raycast(caster: Raycaster, met: Intersection[]): void {
    meet(this, near(this.#whole, caster.ray, (patch) => this.#around(patch)), caster, met);
  }

  /**
   * Carries a point by its joints to where the graphics card draws it. The
   * sum it takes of where they each carry it has for its fourth figure what
   * its weights come to, and the part's own origin counts that many times as
   * the sum is taken into the part's space. three.js counts it once here.
   */
  override applyBoneTransform<Of extends Vector3 | Vector4>(nth: number, point: Of): Of {
    super.applyBoneTransform(nth, point);
    const { x, y, z, w } = shares.fromBufferAttribute(this.geometry.getAttribute("skinWeight") as BufferAttribute, nth);
    const over = (x + y + z + w - 1) * (point instanceof Vector4 ? point.w : 1);
    const [right = 0, up = 0, out = 0] = this.bindMatrixInverse.elements.slice(12, 15);
    point.x += right * over;
    point.y += up * over;
    point.z += out * over;
    return point;
  }

  /** The box in the scene that a patch is within now, wherever in their own boxes its points are. */
  #around(patch: Patch): Box3 {
    // Its morphs move a point before its joints carry it: at most so far, and no further.
    morph(this, patch);
    const { bones, boneInverses } = this.skeleton;
    const around = new Box3();
    for (const [joint, box] of patch.carried) widen(around, box, carry.multiplyMatrices((bones[joint] as Bone).matrixWorld, boneInverses[joint] as Matrix4).multiply(this.bindMatrix));
    // A point is drawn as far from the part's origin as the sum of where each joint carries it from there, by their weights: it lies about the middle of all those places as seen from the origin, times what its weights come to, and no further off than their size allows.
    origin.setFromMatrixPosition(this.matrixWorld);
    around.getCenter(middle).sub(origin);
    around.getSize(half).multiplyScalar(patch.size / 2);
    around.makeEmpty();
    for (const sum of [patch.least, patch.most]) around.expandByPoint(end.copy(origin).addScaledVector(middle, sum).sub(half)).expandByPoint(end.copy(origin).addScaledVector(middle, sum).add(half));
    return around;
  }
}

/** The same shape with its points where the morphs of a part have them now, and none left to move them. */
function standing({ geometry, morphTargetInfluences = [] }: Line | Points): BufferGeometry {
  const points = (geometry.getAttribute("position").array as Float32Array).slice();
  for (const [nth, much] of morphTargetInfluences.entries()) {
    const by = geometry.morphAttributes.position?.[nth]?.array;
    if (by && much !== 0) for (let at = 0; at < points.length; at++) points[at] = (points[at] as number) + (by[at] as number) * much;
  }
  const made = new BufferGeometry().setAttribute("position", new BufferAttribute(points, 3)).setIndex(geometry.index);
  // A ray is held against it only once it has met the bounds of the part: no others are worked out for it.
  made.boundingSphere = new Sphere(new Vector3(), Infinity);
  return made;
}

/** Has the lines or dots of a part drawn, and met by a ray, where their morphs have them now. */
export function morphed<Drawn extends Line | Points>(part: Drawn, reach: Reach): Drawn {
  const cast = part.raycast;
  part.intersectsFrustum = (frustum) => frustum.intersectsBox(around(part, reach));
  part.raycast = (caster, met) => {
    if (!caster.ray.intersectsBox(around(part, reach).expandByScalar(caster.params[part instanceof Points ? "Points" : "Line"].threshold))) return;
    // three.js holds a ray against their points as its shape has them: it is given the shape as it stands now.
    const hits: Intersection[] = [];
    cast.call(Object.create(part, { geometry: { value: standing(part) } }), caster, hits);
    for (const hit of hits) met.push({ ...hit, object: part });
  };
  return part;
}
