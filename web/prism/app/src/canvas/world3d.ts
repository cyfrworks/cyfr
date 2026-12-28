// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's world as something to draw. What stands in it is built from
// the landmarks and from nothing else, each by the world's own craft, and a
// landmark that says what it said is left standing. The world has a
// renderer of its own, which is let go of with it, context and all.

import { Box3, Color, Mesh, type Material, MeshBasicMaterial, type Object3D, PCFShadowMap, PerspectiveCamera, Raycaster, RingGeometry, SRGBColorSpace, Scene, Vector2, Vector3, WebGLRenderer } from "three";

import { type Craft, Holdings, type Raised, lit } from "./art3d.ts";
import { citadel } from "./citadel3d.ts";
import type { Palette } from "./colours.ts";
import type { Plan, Standing, Survey } from "./landmarks.ts";
import type { Point } from "./types.ts";
import type { Look } from "./viewport3d.ts";
import { voxel } from "./voxel3d.ts";
import type { World, WorldId } from "./world.ts";

const FIELD = 42;
/** How far across, up and down the screen what stands there reaches when all of it is seen: to the edge is one, and over it is room for the sky. */
const ACROSS = 0.95;
const OVER = 0.68;
const UNDER = 0.94;
/** The nearest all of a world is looked at from, however little stands in it. */
const NEAREST = 16;
/** How quickly someone walks to where they look now, in metres a second. */
const WALK = 9;

interface Stands extends Raised {
  key: string;
  /** How far it is lifted, and how far it is to be. */
  lift: number;
  /** The room its boards take as they turn, at the size they are made: how far out each reaches, and from how low to how high, about where it turns. */
  boards: { y: number; reach: number; low: number; high: number }[];
  /** What it is lit with under a pointer, by what it is built with: its own, and let go of with it. */
  lit: Map<Material, Material>;
}
interface Walker extends Raised {
  key: string;
  to: Standing;
}

/** How much larger a board is drawn for whoever is `far` off across the ground: what is written on it stays legible from further. */
const LARGEST = 1.75;
const largerAt = (far: number): number => Math.min(LARGEST, Math.max(1, far / 34));
/** The room a board takes as it turns about its own middle. */
function turning(face: Object3D): Stands["boards"][number] {
  const { min, max } = new Box3().setFromObject(face);
  const { x, y, z } = face.position;
  return { y, reach: Math.hypot(Math.max(max.x - x, x - min.x), Math.max(max.z - z, z - min.z)), low: min.y - y, high: max.y - y };
}

/** Everything of a world but the surface it is drawn on. */
export class Realm {
  readonly scene = new Scene();
  readonly camera = new PerspectiveCamera(FIELD, 1, 0.3, 420);
  readonly #craft: Craft;
  readonly #stands = new Map<string, Stands>();
  readonly #walkers = new Map<number, Walker>();
  readonly #holdings = new Holdings();
  readonly #ring: Mesh;
  readonly #ray = new Raycaster();
  #plan: Plan = { places: new Map(), half: { x: 8, z: 8 }, gate: 8 };
  #ground = "";
  #size = { width: 1, height: 1 };
  #hovered: string | undefined;
  #chosen: string | undefined;
  #time = 0;
  /** Something that casts a shadow was built, let go of or moved. */
  isRecast = true;

  constructor(world: WorldId) {
    this.#craft = (world === "voxel" ? voxel : citadel)(this.scene);
    this.#ring = new Mesh(this.#holdings.add(new RingGeometry(0.93, 1, 64)), this.#holdings.add(new MeshBasicMaterial({ color: new Color(world === "voxel" ? "#fff6c2" : "#ffc765"), transparent: true, opacity: 0.9, depthWrite: false })));
    this.#ring.rotation.x = -Math.PI / 2;
    this.#ring.visible = false;
    this.scene.add(this.#ring);
  }

  resize(width: number, height: number): void {
    this.#size = { width, height };
    this.camera.aspect = width / Math.max(1, height);
    this.camera.updateProjectionMatrix();
  }

  set(survey: Survey, plan: Plan, palette: Palette): void {
    this.#plan = plan;
    const ground = JSON.stringify([plan.half, plan.gate, survey.links, survey.links.flatMap(({ from, to }) => [plan.places.get(from), plan.places.get(to)])]);
    if (ground !== this.#ground) {
      this.#craft.lay(plan, survey.links);
      this.#ground = ground;
      this.isRecast = true;
    }
    const wanted = new Set(survey.landmarks.map(({ id }) => id));
    for (const id of [...this.#stands.keys()]) if (!wanted.has(id)) this.#raze(id);
    for (const landmark of survey.landmarks) {
      const place = plan.places.get(landmark.id);
      if (!place) continue;
      const key = this.#craft.key(landmark, palette);
      if (this.#stands.get(landmark.id)?.key !== key) {
        this.#raze(landmark.id);
        const raised = this.#craft.raise(landmark, palette);
        raised.group.userData.landmark = landmark.id;
        this.scene.add(raised.group);
        this.#stands.set(landmark.id, { ...raised, key, lift: 0, boards: raised.faces.map(turning), lit: new Map() });
        this.isRecast = true;
      }
      const { group } = this.#stands.get(landmark.id) as Stands;
      if (group.position.x !== place.x || group.position.z !== place.z) this.isRecast = true;
      group.position.set(place.x, group.position.y, place.z);
    }
  }

  #raze(id: string): void {
    const stands = this.#stands.get(id);
    if (!stands) return;
    this.#lights(id, false);
    this.scene.remove(stands.group);
    for (const made of stands.lit.values()) made.dispose();
    stands.holdings.dispose();
    this.#stands.delete(id);
    if (this.#hovered === id) this.#hovered = undefined;
    this.isRecast = true;
  }

  people(standing: readonly Standing[]): void {
    const wanted = new Set(standing.map(({ screen }) => screen));
    for (const [screen, walker] of this.#walkers) {
      if (wanted.has(screen)) continue;
      this.scene.remove(walker.group);
      walker.holdings.dispose();
      this.#walkers.delete(screen);
    }
    for (const to of standing) {
      const key = `${to.name}\n${to.colour}`;
      const was = this.#walkers.get(to.screen);
      if (was?.key === key) {
        was.to = to;
        continue;
      }
      const raised = this.#craft.person(to);
      raised.group.position.set(was?.group.position.x ?? to.x, 0, was?.group.position.z ?? to.z);
      if (was) {
        this.scene.remove(was.group);
        was.holdings.dispose();
      }
      this.scene.add(raised.group);
      this.#walkers.set(to.screen, { ...raised, key, to });
    }
  }

  /** Lights a landmark from within, or puts it back as it was built. What is built with is shared, so what it is lit with stands in its place. */
  #lights(id: string, on: boolean): void {
    const stands = this.#stands.get(id);
    stands?.group.traverse((part: Object3D) => {
      if (!(part instanceof Mesh)) return;
      const { was } = part.userData as { was?: Material | Material[] };
      if (on && !was) {
        const made = part.material as Material | Material[];
        part.userData.was = made;
        const lights = (material: Material) => {
          const held = stands.lit.get(material) ?? lit(material);
          stands.lit.set(material, held);
          return held;
        };
        part.material = Array.isArray(made) ? made.map(lights) : lights(made);
      } else if (!on && was) {
        part.material = was;
        delete part.userData.was;
      }
    });
  }

  mark(hovered: string | undefined, chosen: string | undefined): void {
    if (hovered !== this.#hovered) {
      if (this.#hovered !== undefined) this.#lights(this.#hovered, false);
      if (hovered !== undefined) this.#lights(hovered, true);
      this.#hovered = hovered;
    }
    this.#chosen = chosen;
    const place = chosen === undefined ? undefined : this.#plan.places.get(chosen);
    this.#ring.visible = place !== undefined;
    if (!place) return;
    this.#ring.position.set(place.x, 0.07, place.z);
    this.#ring.scale.setScalar(place.radius);
  }

  /** The room each landmark takes where it stands, but for its boards. */
  #rooms(): Box3[] {
    return [...this.#plan.places].map(([id, { x, z, radius }]) => {
      const reach = radius * 1.25;
      return new Box3(new Vector3(x - reach, 0, z - reach), new Vector3(x + reach, this.#stands.get(id)?.top ?? 4, z + reach));
    });
  }

  around(): Look {
    const rooms = this.#rooms();
    const whole = rooms.reduce((all, room) => all.union(room), new Box3());
    const { azimuth, polar } = this.#craft.view;
    const middle = whole.isEmpty() ? new Vector3(0, 2, 0) : whole.getCenter(new Vector3());
    // The way the camera looks, and what is right of it and up from it. How near it may come is worked out along these, and nothing is projected.
    const back = new Vector3(Math.sin(polar) * Math.sin(azimuth), Math.cos(polar), Math.sin(polar) * Math.cos(azimuth));
    const right = new Vector3(Math.cos(azimuth), 0, -Math.sin(azimuth));
    const up = new Vector3().crossVectors(back, right);
    const tall = Math.tan((FIELD * Math.PI) / 360);
    const wide = tall * this.camera.aspect;
    const corners = rooms.flatMap(({ min, max }) => [min.x, max.x].flatMap((x) => [min.y, max.y].flatMap((y) => [min.z, max.z].map((z) => new Vector3(x, y, z)))));
    const boards = [...this.#stands].flatMap(([id, stands]) => {
      const place = this.#plan.places.get(id);
      return place ? stands.boards.map((board) => ({ ...board, x: place.x, z: place.z })) : [];
    });
    const [across, over_, under] = [wide * ACROSS, tall * OVER, tall * UNDER];
    /** How far back a point asks to be seen from. `reach` is how far about it, across the ground, what stands there goes. */
    const asks = (point: Vector3, target: Vector3, reach = 0) => {
      const from = point.clone().sub(target);
      const [x, y, near] = [from.dot(right), from.dot(up), from.dot(back)];
      const [level, steep] = [Math.sin(polar), Math.cos(polar)];
      // Of all that is within its reach, what asks for most lies partly to the side and partly nearer.
      return near + Math.max(Math.abs(x) / across + reach * Math.hypot(level, 1 / across), y / over_ + reach * Math.abs(level - steep / over_), -y / under + reach * Math.abs(level + steep / under));
    };
    /** How far back it stands from `target` for everything to be within the part of the screen that is theirs. */
    const enough = (target: Vector3) => {
      const bare = corners.reduce((far, corner) => Math.max(far, asks(corner, target)), NEAREST);
      const withBoards = (larger: (board: (typeof boards)[number]) => number) =>
        boards.reduce((far, board) => {
          const by = larger(board);
          return Math.max(far, ...[board.low, board.high].map((edge) => asks(new Vector3(board.x, board.y + edge * by, board.z), target, board.reach * by)));
        }, bare);
      // From far enough for the largest there are, they are no larger than they are there: so from nearer still they are smaller again, and each turn is far enough for the next.
      let far = withBoards(() => LARGEST);
      for (let turn = 0; turn < 4; turn++) {
        const eye = target.clone().addScaledVector(back, far);
        const nearer = withBoards(({ x, z }) => largerAt(Math.hypot(eye.x - x, eye.z - z)));
        if (nearer >= far) break;
        far = nearer;
      }
      return far;
    };
    let distance = enough(middle);
    // What is nearer is drawn larger, so the middle of the room is not the middle of the picture: it is moved there, and the distance worked out anew from where it is.
    for (let turn = 0; turn < 4 && corners.length > 0; turn++) {
      const seen = corners.map((corner) => {
        const from = corner.clone().sub(middle);
        const depth = distance - from.dot(back);
        return { x: from.dot(right) / depth / wide, y: from.dot(up) / depth / tall };
      });
      const [xs, ys] = [seen.map(({ x }) => x), seen.map(({ y }) => y)];
      const [off, over] = [(Math.min(...xs) + Math.max(...xs)) / 2, (Math.min(...ys) + Math.max(...ys)) / 2 - (OVER - UNDER) / 2];
      const moved = middle.clone().addScaledVector(right, off * distance * wide).addScaledVector(up, over * distance * tall);
      const next = enough(moved);
      // Only a move that brings it nearer is one.
      if (next >= distance) break;
      middle.copy(moved);
      distance = next;
    }
    return { target: { x: middle.x, y: middle.y, z: middle.z }, distance, azimuth, polar, field: FIELD };
  }

  #aim({ target, distance, azimuth, polar }: Look): void {
    this.camera.position.set(target.x + distance * Math.sin(polar) * Math.sin(azimuth), Math.max(0.6, target.y + distance * Math.cos(polar)), target.z + distance * Math.sin(polar) * Math.cos(azimuth));
    this.camera.lookAt(target.x, target.y, target.z);
    // What is looked at is always between the two ends of what is drawn.
    this.camera.near = Math.max(0.3, distance / 200);
    this.camera.far = distance + 420;
    this.camera.updateProjectionMatrix();
    this.camera.updateMatrixWorld(true);
  }

  near(id: string, from: Look): Look | undefined {
    const place = this.#plan.places.get(id);
    const stands = this.#stands.get(id);
    if (!place || !stands) return undefined;
    const { top, heart = Math.max(1.4, top * 0.46) } = stands;
    // From before it, whichever way round the look has gone so far.
    const turns = Math.round(from.azimuth / (Math.PI * 2)) * Math.PI * 2;
    const round = Math.min(0.55, Math.max(-0.55, from.azimuth - turns));
    return { target: { x: place.x, y: heart, z: place.z }, distance: 6 + top * 1.6, azimuth: turns + round, polar: 1.1, field: FIELD };
  }

  /** Moves everything on, and looks from `look`. */
  update(look: Look, seconds: number, still: boolean): void {
    this.#aim(look);
    if (!still) this.#time += seconds;
    this.#craft.moves(this.#time, look.distance);
    const eye = this.camera.position;
    const faces = (raised: Raised) => {
      for (const face of raised.faces) {
        const { x, z } = raised.group.position;
        face.rotation.y = Math.atan2(eye.x - x, eye.z - z) - raised.group.rotation.y;
        face.scale.setScalar(largerAt(Math.hypot(eye.x - x, eye.z - z)));
      }
    };
    for (const [id, stands] of this.#stands) {
      stands.moves?.(this.#time);
      const to = id === this.#hovered || id === this.#chosen ? 1 : 0;
      stands.lift = still ? to : stands.lift + (to - stands.lift) * Math.min(1, seconds * 10);
      stands.group.position.y = stands.lift * 0.22;
      stands.group.scale.setScalar(1 + stands.lift * 0.03);
      faces(stands);
    }
    for (const walker of this.#walkers.values()) {
      const { position } = walker.group;
      const [dx, dz] = [walker.to.x - position.x, walker.to.z - position.z];
      const far = Math.hypot(dx, dz);
      const step = still ? far : Math.min(far, WALK * seconds);
      if (far > 0.01) {
        position.x += (dx / far) * step;
        position.z += (dz / far) * step;
      }
      const ahead = far > 0.3 ? [dx, dz] : [walker.to.to.x - position.x, walker.to.to.z - position.z];
      walker.group.rotation.y = Math.atan2(ahead[0] as number, ahead[1] as number);
      walker.moves?.(this.#time);
      faces(walker);
    }
    if (this.#ring.visible) (this.#ring.material as MeshBasicMaterial).opacity = 0.65 + 0.25 * Math.sin(this.#time * 3);
  }

  at(id: string): Point | undefined {
    const stands = this.#stands.get(id);
    if (!stands) return undefined;
    const { x, y, z } = stands.group.position;
    const seen = new Vector3(x, y + stands.top + 0.4, z).project(this.camera);
    if (seen.z < -1 || seen.z > 1) return undefined;
    // A name keeps to the screen, though what it names is at its edge.
    const { width, height } = this.#size;
    return { x: Math.min(width - 60, Math.max(60, ((seen.x + 1) / 2) * width)), y: Math.min(height - 8, Math.max(30, ((1 - seen.y) / 2) * height)) };
  }

  pick(at: Point): string | undefined {
    const { width, height } = this.#size;
    this.#ray.setFromCamera(new Vector2((at.x / width) * 2 - 1, 1 - (at.y / height) * 2), this.camera);
    for (const { object } of this.#ray.intersectObjects([...this.#stands.values()].map(({ group }) => group), true)) {
      for (let part: Object3D | null = object; part; part = part.parent) if (typeof part.userData.landmark === "string") return part.userData.landmark;
    }
    return undefined;
  }

  dispose(): void {
    for (const id of [...this.#stands.keys()]) this.#raze(id);
    this.people([]);
    this.#craft.dispose();
    this.#holdings.dispose();
    this.scene.clear();
  }
}

/** Draws a world on `canvas`. It throws where the screen has no WebGL2 to draw with. */
export function mountWorld(canvas: HTMLCanvasElement, world: WorldId): World {
  const renderer = new WebGLRenderer({ canvas, antialias: true, powerPreference: "high-performance" });
  renderer.outputColorSpace = SRGBColorSpace;
  renderer.shadowMap.enabled = true;
  renderer.shadowMap.type = PCFShadowMap;
  // The sun and the moon stand still: a shadow is cast anew only when what casts it is another.
  renderer.shadowMap.autoUpdate = false;
  const realm = new Realm(world);
  return {
    resize(width, height, ratio) {
      renderer.setPixelRatio(ratio);
      renderer.setSize(width, height, false);
      realm.resize(width, height);
    },
    set: (survey, plan, palette) => realm.set(survey, plan, palette),
    people: (standing) => realm.people(standing),
    mark: (hovered, chosen) => realm.mark(hovered, chosen),
    around: () => realm.around(),
    near: (id, from) => realm.near(id, from),
    frame(look, seconds, still) {
      realm.update(look, seconds, still);
      if (realm.isRecast) renderer.shadowMap.needsUpdate = true;
      realm.isRecast = false;
      renderer.render(realm.scene, realm.camera);
    },
    at: (id) => realm.at(id),
    pick: (at) => realm.pick(at),
    dispose() {
      realm.dispose();
      renderer.dispose();
      // The context goes with it: a screen has only so many.
      renderer.forceContextLoss();
    },
  };
}
