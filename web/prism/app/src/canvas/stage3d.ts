// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The one WebGL2 context a canvas draws its scenes with. A single renderer
// serves every scene that is on the screen, each through a scissored
// viewport of the same drawing surface, and fills the stage when one scene
// is looked at alone. It is loaded when the first scene comes into view, and
// compiles no shader but its own.

import basis from "three/examples/jsm/libs/basis/basis_transcoder.wasm";
import { PerspectiveCamera, Raycaster, RepeatWrapping, SRGBColorSpace, Vector2, Vector3, WebGLRenderer } from "three";

import type { Extensions } from "./extensions.ts";
import { type Drawable, type Model, buildModel, decode, textureOf } from "./gltf3d.ts";
import { type Inspected, type Picture, isSrgb } from "./glb.ts";
import type { BlockBytes } from "./ktx2.ts";
import { type BuiltScene, type SceneInput, buildScene, castRay } from "./scene3d.ts";
import { Laid } from "./laid3d.ts";
import { Transcoder } from "./transcoder.ts";
import type { NodeId, Point } from "./types.ts";
import type { Frame, Look, Met, Region, Seen } from "./viewport3d.ts";

/** The worlds a thread is walked in wait with the rest of what draws 3D. */
export { mountWorld } from "./world3d.ts";

export class Stage {
  readonly #renderer: WebGLRenderer;
  readonly #camera = new PerspectiveCamera();
  readonly #ray = new Raycaster();
  readonly #scenes = new Map<NodeId, BuiltScene>();
  readonly #extensions: Extensions;
  readonly #transcoder: Transcoder;
  #height = 0;

  constructor(canvas: HTMLCanvasElement, extensions: Extensions = {}) {
    this.#extensions = extensions;
    this.#renderer = new WebGLRenderer({ canvas, antialias: true, alpha: true, powerPreference: "high-performance" });
    this.#renderer.outputColorSpace = SRGBColorSpace;
    this.#renderer.autoClear = false;
    this.#transcoder = new Transcoder(this.#renderer.getContext() as WebGL2RenderingContext, basis);
  }

  /** What this device's own texture format takes for a block. */
  get block(): BlockBytes {
    return this.#transcoder.block;
  }

  /** The longest edge of a texture this device's graphics card takes. */
  get edge(): number {
    return this.#renderer.capabilities.maxTextureSize;
  }

  resize(width: number, height: number, ratio: number): void {
    this.#height = height;
    this.#renderer.setPixelRatio(ratio);
    this.#renderer.setSize(width, height, false);
  }

  /** A picture as something to put on the graphics card: decoded by the engine, or, of a KTX2 texture, transcoded. */
  #decode(read: Picture, signal: AbortSignal): Promise<Drawable> {
    return read.media === "ktx2" ? this.#transcoder.transcode(read, signal) : decode(read);
  }

  /** Makes a model file ready to draw. */
  model(file: Inspected, signal: AbortSignal): Promise<Model> {
    return buildModel(file, (read) => this.#decode(read, signal));
  }

  /** A picture asset for the materials of one scene, at the size this screen holds it. */
  async picture(read: Picture, signal: AbortSignal): Promise<Laid> {
    const source = await this.#decode(read, signal);
    const made = textureOf(source);
    if (isSrgb(read)) made.colorSpace = SRGBColorSpace;
    made.flipY = false;
    made.wrapT = RepeatWrapping;
    return new Laid(made, () => (source as Partial<ImageBitmap>).close?.());
  }

  /** Makes a scene anew from the document, and answers what of it is said beside the drawing. */
  set(scene: NodeId, input: SceneInput): Seen {
    this.drop(scene);
    const built = buildScene(input);
    this.#scenes.set(scene, built);
    return {
      bookmarks: built.bookmarks.map(({ node, name, eye, looks_at, field }) => ({ node, name, look: lookFrom(eye, looks_at, field) })),
      around: { target: { x: built.around.center.x, y: built.around.center.y, z: built.around.center.z }, distance: built.around.radius * 2.6, azimuth: 0.6, polar: 1.1, field: 45 },
      moves: built.mixers.length > 0 || built.avatars.length > 0,
      played: [...built.played],
      labels: built.labels.map(({ node, says }) => ({ node, says })),
    };
  }

  /** Lets go of a scene, and of what it holds on the graphics card. */
  drop(scene: NodeId): void {
    this.#scenes.get(scene)?.dispose();
    this.#scenes.delete(scene);
  }

  #aim({ rect, look }: Region): void {
    const { target, distance, azimuth, polar, field } = look;
    this.#camera.fov = field;
    this.#camera.aspect = rect.w / Math.max(1, rect.h);
    this.#camera.near = Math.max(0.001, distance / 200);
    this.#camera.far = distance * 200;
    this.#camera.position.set(target.x + distance * Math.sin(polar) * Math.sin(azimuth), target.y + distance * Math.cos(polar), target.z + distance * Math.sin(polar) * Math.cos(azimuth));
    this.#camera.lookAt(target.x, target.y, target.z);
    this.#camera.updateProjectionMatrix();
    this.#camera.updateMatrixWorld(true);
  }

  /** Draws each scene that is on the screen into its own region, `seconds` on. Where one cannot be drawn it stops there: three.js holds on to what it was drawing as it stopped, and is not to draw again. */
  frame(shown: readonly Region[], seconds: number): Frame {
    const renderer = this.#renderer;
    const placed = new Map<NodeId, (Point | undefined)[]>();
    renderer.setScissorTest(false);
    renderer.setClearColor(0x000000, 0);
    renderer.clear();
    renderer.setScissorTest(true);
    for (const region of shown) {
      const built = this.#scenes.get(region.scene);
      const { rect } = region;
      if (!built || rect.w < 1 || rect.h < 1) continue;
      try {
        for (const mixer of built.mixers) mixer.update(seconds);
        for (const avatar of built.avatars) avatar.update(seconds);
        this.#aim(region);
        renderer.setViewport(rect.x, this.#height - rect.y - rect.h, rect.w, rect.h);
        renderer.setScissor(rect.x, this.#height - rect.y - rect.h, rect.w, rect.h);
        renderer.setClearColor(built.sky, 1);
        renderer.clear();
        renderer.render(built.scene, this.#camera);
        // Notes on one part stand at one place, worked out once a frame.
        const stands = new Map([...new Set(built.labels.map(({ at }) => at))].map((at) => [at, at()]));
        placed.set(
          region.scene,
          built.labels.map(({ at }) => {
            const seen = (stands.get(at) as Vector3).clone().project(this.#camera);
            return seen.z < -1 || seen.z > 1 ? undefined : { x: ((seen.x + 1) / 2) * rect.w, y: ((1 - seen.y) / 2) * rect.h };
          }),
        );
      } catch {
        return { placed, failed: region.scene };
      }
    }
    return { placed };
  }

  /** What a press at `at`, within a scene's region, met. */
  cast(region: Region, at: Point, surfaces: (node: NodeId) => boolean): Met | Promise<Met> {
    const built = this.#scenes.get(region.scene);
    if (!built) return undefined;
    this.#aim(region);
    this.#ray.setFromCamera(new Vector2((at.x / region.rect.w) * 2 - 1, 1 - (at.y / region.rect.h) * 2), this.#camera);
    return (this.#extensions.picks ?? castRay)(built, this.#ray, surfaces);
  }

  dispose(): void {
    for (const scene of [...this.#scenes.keys()]) this.drop(scene);
    this.#transcoder.dispose();
    this.#renderer.dispose();
  }

  /** Gives the context up: a screen has only so many. */
  release(): void {
    this.#renderer.forceContextLoss();
  }
}

/** Where a camera of the document looks from, as an orbit about what it looks at. */
function lookFrom(eye: Vector3, looks_at: Vector3, field: number): Look {
  const out = new Vector3().subVectors(eye, looks_at);
  const distance = out.length() || 1;
  return { target: { x: looks_at.x, y: looks_at.y, z: looks_at.z }, distance, azimuth: Math.atan2(out.x, out.z), polar: Math.acos(Math.max(-1, Math.min(1, out.y / distance))), field };
}
