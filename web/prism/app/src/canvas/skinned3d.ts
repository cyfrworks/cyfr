// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A part of a model that its joints carry, as a ray meets it. The triangles
// of its shape are parted in two by where they lie at rest, and each half
// again, down to a few that lie together. Of each such patch it is known,
// from when the file was made ready, where at rest the points are that each
// joint carries. Where a patch can be now follows from where its joints
// are, so that a ray looks at the points of those few patches alone that it
// may meet, however the part has moved. Whether the part is in the picture,
// and so drawn, goes by the same: what is drawn and what a ray meets are
// both told by where the joints are now, and by nothing kept from before.

import { type Bone, Box3, type BufferAttribute, type BufferGeometry, FrontSide, type Frustum, type FrustumArray, type Intersection, type Material, Matrix3, Matrix4, type Ray, type Raycaster, SkinnedMesh, Triangle, Vector3, Vector4 } from "three";

/** The most triangles in a patch that is not parted further. */
const FEW = 64;

/** A box by its middle and by how far it reaches from there. */
interface Reach {
  middle: Vector3;
  half: Vector3;
}

/** Triangles of a shape that lie together at rest. */
interface Patch {
  /** Each joint that carries a point of theirs, and the box around those points at rest. */
  carried: Map<number, Box3>;
  /** The least and the most that the weights of one point come to, and the most they come to without their signs. A file should have each at 1, and nothing holds it to that. */
  least: number;
  most: number;
  size: number;
  /** The two patches it is parted in, or its triangles, each by its place in the shape's order. */
  of: readonly [Patch, Patch] | Uint32Array;
}

/** What a ray knows of a shape, for every part that is drawn of it. */
export interface Patches {
  whole: Patch;
  /** How far each shape that it morphs to moves its points. */
  morphs: Reach[];
}

const reachOf = (box: Box3): Reach => ({ middle: box.getCenter(new Vector3()), half: box.getSize(new Vector3()).multiplyScalar(0.5) });

/** The place in a shape's points of a corner, counted over its triangles. */
const cornerOf = ({ index }: BufferGeometry, nth: number): number => index?.getX(nth) ?? nth;

/** Takes a skinned shape in patches. */
export function patchesOf(shape: BufferGeometry): Patches {
  const [points, joints, weights] = [shape.getAttribute("position"), shape.getAttribute("skinIndex"), shape.getAttribute("skinWeight")] as [BufferAttribute, BufferAttribute, BufferAttribute];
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
    const made = { carried: new Map<number, Box3>(), least: Infinity, most: -Infinity, size: 0, of: triangles };
    for (let corner = 0; corner < triangles.length * 3; corner++) {
      const nth = cornerOf(shape, (triangles[Math.floor(corner / 3)] as number) * 3 + (corner % 3));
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
    const carried = new Map([...one.carried].map(([joint, around]) => [joint, around.clone()]));
    for (const [joint, around] of other.carried) carried.set(joint, (carried.get(joint) ?? new Box3()).union(around));
    return { carried, least: Math.min(one.least, other.least), most: Math.max(one.most, other.most), size: Math.max(one.size, other.size), of: [one, other] };
  }

  const morphs = (shape.morphAttributes.position ?? []).map((by) => {
    const box = new Box3();
    for (let nth = 0; nth < by.count; nth++) box.expandByPoint(at.fromBufferAttribute(by, nth));
    return reachOf(box);
  });
  return { whole: patch(Uint32Array.from({ length: count }, (_, nth) => nth)), morphs };
}

/** What a patch's box is worked out with. It is asked for each part at every frame, and makes none of these anew. */
const [carry, stretch, moved, wider, middle, half, end] = [new Matrix4(), new Matrix3(), new Vector3(), new Vector3(), new Vector3(), new Vector3(), new Vector3()];

/** A skinned part, which is drawn and is met by a ray where its joints have it now. */
export class SkinnedPart extends SkinnedMesh {
  readonly #patches: Patches;

  constructor(shape: BufferGeometry, material: Material, patches: Patches) {
    super(shape, material);
    this.#patches = patches;
  }

  override intersectsFrustum(frustum: Frustum | FrustumArray): boolean {
    return frustum.intersectsBox(this.#around(this.#patches.whole));
  }

  override raycast({ ray, near, far }: Raycaster, met: Intersection[]): void {
    const local = ray.clone().applyMatrix4(new Matrix4().copy(this.matrixWorld).invert());
    // A triangle is met from behind only where that side of it is drawn.
    const culled = [this.material].flat().every(({ side }) => side === FrontSide);
    const [a, b, c] = [new Vector3(), new Vector3(), new Vector3()];
    for (const nth of this.#near(ray)) {
      const [p, q, r] = [cornerOf(this.geometry, nth * 3), cornerOf(this.geometry, nth * 3 + 1), cornerOf(this.geometry, nth * 3 + 2)];
      const point = local.intersectTriangle(this.getVertexPosition(p, a), this.getVertexPosition(q, b), this.getVertexPosition(r, c), culled, new Vector3())?.applyMatrix4(this.matrixWorld);
      if (!point) continue;
      const distance = point.distanceTo(ray.origin);
      if (distance >= near && distance <= far) met.push({ distance, point, object: this, faceIndex: nth, face: { a: p, b: q, c: r, normal: Triangle.getNormal(a, b, c, new Vector3()), materialIndex: 0 } });
    }
  }

  /** The triangles a ray may meet: those of the patches that can be where it goes. */
  *#near(ray: Ray): Generator<number> {
    const waiting = [this.#patches.whole];
    for (let patch = waiting.pop(); patch; patch = waiting.pop()) {
      if (!ray.intersectsBox(this.#around(patch))) continue;
      if (patch.of instanceof Uint32Array) yield* patch.of;
      else waiting.push(...patch.of);
    }
  }

  /** The box in the scene that a patch is within now, wherever in their own boxes its points are. */
  #around(patch: Patch): Box3 {
    // Its morphs move a point before its joints carry it: at most so far, and no further.
    moved.set(0, 0, 0);
    wider.set(0, 0, 0);
    for (const [nth, by] of this.#patches.morphs.entries()) {
      const much = this.morphTargetInfluences?.[nth] ?? 0;
      moved.addScaledVector(by.middle, much);
      wider.addScaledVector(by.half, Math.abs(much));
    }
    const { bones, boneInverses } = this.skeleton;
    const around = new Box3();
    for (const [joint, box] of patch.carried) {
      carry.multiplyMatrices((bones[joint] as Bone).matrixWorld, boneInverses[joint] as Matrix4).multiply(this.bindMatrix);
      stretch.setFromMatrix4(carry);
      stretch.elements.forEach((by, place) => (stretch.elements[place] = Math.abs(by)));
      box.getCenter(middle).add(moved).applyMatrix4(carry);
      box.getSize(half).multiplyScalar(0.5).add(wider).applyMatrix3(stretch);
      around.expandByPoint(end.subVectors(middle, half)).expandByPoint(end.addVectors(middle, half));
    }
    // A point is the sum of where each joint carries it, by their weights: it lies about the middle of all those places times what its weights come to, and no further off than their size allows.
    around.getCenter(middle);
    around.getSize(half).multiplyScalar(patch.size / 2);
    around.makeEmpty();
    for (const sum of [patch.least, patch.most]) around.expandByPoint(end.copy(middle).multiplyScalar(sum).sub(half)).expandByPoint(end.copy(middle).multiplyScalar(sum).add(half));
    return around;
  }
}
