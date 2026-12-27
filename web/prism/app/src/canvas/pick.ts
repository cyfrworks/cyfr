// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person picks out, as it travels with their words. A pick says what
// was on the screen and guesses nothing: a place is there only when a ray
// met the drawing, and a place in the file only on a part that was at rest.

import type { Blob, Digest, NodeId, Pick, Point, Pointing, Revision, Surface, Vec3 } from "./types.ts";

/** The most nodes one pointing names. */
export const POINTED = 32;
/** The longest name of a part that is told. */
const PART_NAME = 128;
/** One metre, in a scene's units. */
export const METRE = 1_000_000;

/** A place or a direction as a renderer has it: metres, or a unit length. */
export interface Triple {
  x: number;
  y: number;
  z: number;
}

/** Where a ray met a drawing. */
export interface Hit {
  /** A model's asset, or a shape's geometry as the view that was drawn gave it. */
  of: { asset: Blob } | { geometry: Digest | undefined };
  /** The part that was hit: the index of its node in the file's `nodes`. */
  node_index?: number;
  part_name?: string;
  surface?: Surface;
  /** In the scene's space, in metres. */
  world: Triple;
  /** In the node's own space, in metres: for a model, its asset's root space, before `pose`. */
  point: Triple;
  /** Which way the face looks there, of unit length. */
  normal: Triple;
  /** Whether the part stood as its file has it: not skinned, morphed, or moved by what plays. */
  atRest: boolean;
}

const whole = ({ x, y, z }: Triple, unit: number): Vec3 => ({ x: Math.round(x * unit) || 0, y: Math.round(y * unit) || 0, z: Math.round(z * unit) || 0 });

function part(pick: Pick, of: Hit["of"], node_index?: number, part_name?: string, surface?: Surface): Pick {
  if ("asset" in of) pick.asset = of.asset;
  else if (of.geometry !== undefined) pick.geometry = of.geometry;
  if (node_index !== undefined) pick.node_index = node_index;
  if (part_name !== undefined && part_name !== "" && [...part_name].length <= PART_NAME) pick.part_name = part_name;
  if (surface) pick.surface = surface;
  return pick;
}

/** A pick a ray made. On a part that was not at rest it has `world` alone of the three places. */
export function pickOf(hit: Hit): Pick {
  const pick = part({}, hit.of, hit.node_index, hit.part_name, hit.surface);
  pick.world = whole(hit.world, METRE);
  if (hit.atRest) {
    pick.point = whole(hit.point, METRE);
    pick.normal = whole(hit.normal, METRE);
  }
  return pick;
}

/** A pick made from the outline or by keyboard: what was chosen, and no place, since none was hit. */
export const chosen = (of: Hit["of"], node_index?: number, part_name?: string, surface?: Surface): Pick => part({}, of, node_index, part_name, surface);

/** What goes with a person's words: the revision on the screen, what is selected with the one last picked first, and what of it was picked out. */
export function pointing(revision: Revision, selected: readonly NodeId[], more: { pick?: Pick; spot?: Point; row?: string } = {}): Pointing {
  const made: Pointing = { revision, nodes: selected.slice(0, POINTED) };
  if (more.spot) made.spot = { x: Math.round(more.spot.x), y: Math.round(more.spot.y) };
  if (more.row !== undefined) made.row = more.row;
  if (more.pick && Object.keys(more.pick).length > 0) made.pick = more.pick;
  return made;
}
