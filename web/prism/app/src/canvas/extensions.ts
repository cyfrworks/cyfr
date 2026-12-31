// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a host's build adds to the third layer: the parts of it that are
// more than this bundle's own source. Each has one place here to be given
// in. Where one is not given, what it would have drawn is said beside the
// scene, in words, and nothing is left out in silence.

import type { Raycaster } from "three";

import type { Inspected } from "./glb.ts";
import type { Instance } from "./gltf3d.ts";
import type { BuiltScene } from "./scene3d.ts";
import type { Kinds, NodeId } from "./types.ts";
import type { Met } from "./viewport3d.ts";

/** An avatar as it plays: its faces, its gaze and its springs, a frame at a time. */
export interface Avatar {
  update(seconds: number): void;
  dispose(): void;
}

export interface Extensions {
  /**
   * Plays an avatar: what `VRM`, `VRMC_vrm`, `VRMC_materials_mtoon`,
   * `VRMC_springBone` and `VRMC_node_constraint` say of a file, on one
   * node's own drawing of it, with the face and the gaze the node asks for.
   * Without it, an avatar stands as its file has it, and the scene says so.
   */
  avatar?(file: Inspected, instance: Instance, asked: Pick<Kinds["model"], "face" | "watches_you">): Avatar | undefined;
  /**
   * Finds what a ray meets in a scene, from a hierarchy built off the main
   * thread. Without it, the ray is cast where the scene is drawn.
   */
  picks?(scene: BuiltScene, ray: Raycaster, surfaces: (node: NodeId) => boolean): Met | Promise<Met>;
}
