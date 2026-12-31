// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A graphics card for the canvas's tests in plain Node: a WebGL2 context
// that draws nothing and keeps count of what it was given, under the stage
// and the three.js a screen draws with.

import { registerHooks } from "node:module";

import { type BufferGeometry, Mesh } from "three";

import type { StageLoad } from "../src/canvas/viewport3d.ts";

// A bundle holds the Basis transcoder as bytes. No texture is transcoded here.
registerHooks({ load: (url, context, next) => (url.endsWith(".wasm") ? { format: "module", source: "export default new Uint8Array();", shortCircuit: true } : next(url, context)) });

/** The longest edge of a texture a card takes, where a test says nothing of it. */
export const EDGE = 16_384;

/** What a context calls a texture of layers in a program. */
const SAMPLER_2D_ARRAY = 0x8dc1;

export class Card {
  /** The bytes of each buffer it was given, and of each texture of layers. */
  readonly buffers: number[] = [];
  readonly layered: number[] = [];
  /** How many things it was asked to draw. */
  drawn = 0;
  /** Contexts that were given up. */
  lost = 0;
  /** Drawing what has this many places in its order throws. */
  spoils: number | undefined;
  /** How many stages were made to draw with it. */
  stages = 0;
  /** The geometry of each model that was made ready. It is not held here: whether it is still there says whether anything else holds it. */
  readonly shapes: WeakRef<BufferGeometry>[] = [];
  readonly #edge: number;

  constructor(edge = EDGE) {
    this.#edge = edge;
  }

  #context(): unknown {
    const draws = (_mode: string, count: number) => {
      if (count === this.spoils) throw new Error("it cannot be drawn");
      this.drawn++;
    };
    const answers: Record<string, (...given: any[]) => unknown> = {
      getContextAttributes: () => ({ alpha: true }),
      getExtension: (name) => (name === "WEBGL_lose_context" ? { loseContext: () => void this.lost++ } : {}),
      getParameter: (name) => ({ VERSION: "WebGL 2.0", SCISSOR_BOX: [0, 0, 1, 1], VIEWPORT: [0, 0, 1, 1], MAX_TEXTURE_SIZE: this.#edge })[name as string] ?? 16,
      getShaderPrecisionFormat: () => ({ precision: 23 }),
      // Every program here takes one thing: the texture of the shapes a part morphs to.
      getProgramParameter: (_, name) => (name === "LINK_STATUS" ? true : name === "ACTIVE_UNIFORMS" ? 1 : 0),
      getActiveUniform: () => ({ name: "morphTargetsTexture", type: SAMPLER_2D_ARRAY, size: 1 }),
      getUniformLocation: () => ({}),
      getProgramInfoLog: () => "",
      getShaderInfoLog: () => "",
      isContextLost: () => false,
      bufferData: (_, data) => void this.buffers.push(data.byteLength),
      texStorage3D: (_target, _levels, format, width, height, layers) => {
        if (format !== "RGBA32F") throw new Error(`${format} is counted nowhere here`);
        this.layered.push(width * height * layers * 16);
      },
      drawElements: draws,
    };
    // A constant is its own name here, and what a test does not look at is made or done without a word.
    return new Proxy({}, { get: (_, name: string) => answers[name] ?? (/^[A-Z\d_]+$/.test(name) ? name : () => (name.startsWith("create") ? {} : undefined)) });
  }

  /** Loads the stage a screen draws with, over this card. */
  readonly load: StageLoad = async (canvas, extensions) => {
    const { Stage } = await import("../src/canvas/stage3d.ts");
    const context = this.#context();
    Object.assign(canvas, { getContext: () => context });
    this.stages++;
    const stage = new Stage(canvas, extensions);
    const makes = stage.model.bind(stage);
    stage.model = async (...of) => {
      const model = await makes(...of);
      model.instance().root.traverse((part) => part instanceof Mesh && this.shapes.push(new WeakRef(part.geometry)));
      return model;
    };
    return stage;
  };
}
