// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A picture asset as the materials of one scene draw it: a texture for each
// way it is laid and read, all over the one picture. Each is made when it is
// first asked for, and stays from one making of the scene to the next, so
// that what is on the graphics card is put there once.

import { NearestFilter, type Texture } from "three";

import { another } from "./gltf3d.ts";

export class Laid {
  readonly #shown: Texture;
  readonly #closes: () => void;
  readonly #ways = new Map<string, Texture>();

  /** `shown` has its first row where a model file has it, and `closes` lets go of what it was decoded to. */
  constructor(shown: Texture, closes: () => void = () => {}) {
    this.#shown = shown;
    this.#closes = closes;
  }

  /**
   * The texture that is read `blocky` or smooth, on a shape made here or on a
   * part of a model. A shape counts a picture's rows from the bottom, where
   * the picture has its first at the top: it is laid the other way up. A part
   * has its file's own places, which count from the top.
   */
  as(blocky: boolean, on: "shape" | "part"): Texture {
    const way = `${blocky} ${on}`;
    let made = this.#ways.get(way);
    if (!made) {
      made = another(this.#shown, (made) => {
        if (blocky) made.magFilter = made.minFilter = NearestFilter;
        if (on === "part") return;
        made.repeat.y = -1;
        made.offset.y = 1;
      });
      this.#ways.set(way, made);
    }
    return made;
  }

  /** Lets go of every texture of it but those a scene is drawn with, and of what they have on the graphics card. */
  keep(worn: ReadonlySet<Texture>): void {
    for (const [way, texture] of this.#ways) {
      if (worn.has(texture)) continue;
      texture.dispose();
      this.#ways.delete(way);
    }
  }

  dispose(): void {
    this.keep(new Set());
    this.#closes();
  }
}
