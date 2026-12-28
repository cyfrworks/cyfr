// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's world as something to draw. What stands in it is built from
// the landmarks and from nothing else, each by the world's own craft, and a
// landmark that says what it said is left standing. The world has a
// renderer of its own, which is let go of with it, context and all.

import { Color, Mesh, type Material, MeshBasicMaterial, type Object3D, PCFShadowMap, PerspectiveCamera, Raycaster, RingGeometry, SRGBColorSpace, Scene, Vector2, Vector3, WebGLRenderer } from "three";

import { type Craft, Holdings, type Raised, lit } from "./art3d.ts";
import { citadel } from "./citadel3d.ts";
import type { Palette } from "./colours.ts";
import type { Plan, Standing, Survey } from "./landmarks.ts";
import type { Point } from "./types.ts";
import { type Look, panned } from "./viewport3d.ts";
import { voxel } from "./voxel3d.ts";
import type { World, WorldId } from "./world.ts";

const FIELD = 42;
/** How far up and down the screen what stands there reaches when all of it is seen: to the edge is one. */
const OVER = 0.6;
const UNDER = 0.92;
/** How quickly someone walks to where they look now, in metres a second. */
const WALK = 9;

interface Stands extends Raised {
  key: string;
  /** How far it is lifted, and how far it is to be. */
  lift: number;
}
interface Walker extends Raised {
  key: string;
  to: Standing;
}

/** Everything of a world but the surface it is drawn on. */
export class Realm {
  readonly scene = new Scene();
  readonly camera = new PerspectiveCamera(FIELD, 1, 0.3, 420);
  readonly #craft: Craft;
  readonly #stands = new Map<string, Stands>();
  readonly #walkers = new Map<number, Walker>();
  readonly #holdings = new Holdings();
  readonly #lit = new Map<Material, Material>();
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
        this.#stands.set(landmark.id, { ...raised, key, lift: 0 });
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
    this.#stands.get(id)?.group.traverse((part: Object3D) => {
      if (!(part instanceof Mesh)) return;
      const { was } = part.userData as { was?: Material | Material[] };
      if (on && !was) {
        const made = part.material as Material | Material[];
        part.userData.was = made;
        const lights = (material: Material) => {
          const held = this.#lit.get(material) ?? this.#holdings.add(lit(material));
          this.#lit.set(material, held);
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

  around(): Look {
    const spots = [...this.#plan.places].flatMap(([id, { x, z, radius }]) => {
      const top = this.#stands.get(id)?.top ?? 4;
      return [-radius, radius].flatMap((side) => [new Vector3(x + side, 0, z + radius), new Vector3(x + side, top + 0.6, z)]);
    });
    let look: Look = { target: { x: 0, y: 2, z: 0 }, distance: 40, azimuth: this.#craft.view.azimuth, polar: this.#craft.view.polar, field: FIELD };
    if (spots.length === 0) return { ...look, distance: 26 };
    // Each turn centres what is seen and comes as near as takes all of it in, with room over it for the sky.
    for (let turn = 0; turn < 6; turn++) {
      this.#aim(look);
      const seen = spots.map((spot) => spot.clone().project(this.camera));
      const [left, right, low, high] = [Math.min(...seen.map(({ x }) => x)), Math.max(...seen.map(({ x }) => x)), Math.min(...seen.map(({ y }) => y)), Math.max(...seen.map(({ y }) => y))];
      const { width, height } = this.#size;
      look = panned(look, (-(left + right) / 4) * width, ((low + high) / 4 - (OVER - UNDER) / 4) * height, height);
      look = { ...look, target: { ...look.target, y: Math.max(0, look.target.y) }, distance: Math.min(150, Math.max(16, look.distance * Math.max((right - left) / 1.86, (high - low) / (OVER + UNDER)))) };
    }
    return look;
  }

  #aim({ target, distance, azimuth, polar }: Look): void {
    this.camera.position.set(target.x + distance * Math.sin(polar) * Math.sin(azimuth), Math.max(0.6, target.y + distance * Math.cos(polar)), target.z + distance * Math.sin(polar) * Math.cos(azimuth));
    this.camera.lookAt(target.x, target.y, target.z);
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
        // What is written stays legible from further off.
        face.scale.setScalar(Math.min(1.75, Math.max(1, Math.hypot(eye.x - x, eye.z - z) / 34)));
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
    this.#lit.clear();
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
