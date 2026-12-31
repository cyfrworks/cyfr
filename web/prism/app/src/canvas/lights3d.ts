// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The lights of a scene. The document may say of a light no more than its
// form: all that it leaves out is said here and nowhere else, so that
// whatever a scene holds is seen. The `canvas` skill tells a model the same.

import { Color, DirectionalLight, HemisphereLight, Object3D, PointLight, type Sphere, SpotLight, Vector3 } from "three";

import type { Kinds } from "./types.ts";

/** A light of the document, and what stands in the scene where its pose has it. */
export interface Lamp {
  says: Kinds["light"];
  stand: Object3D;
}

/** From where a light comes that says neither where it is nor where it shines: above, and a little from the side a scene is first looked at from. */
const ABOVE = new Vector3(0.6, 1, 0.8).normalize();
/** How strong each is that does not say so. One that is at a place is as strong as brings the sun's light to the middle of the scene. */
const SUN = 2;
const SKY = 1.2;
/** The sky of a scene that has other lights and names none: what they leave dark is made out by it, and a lantern at night is what lights its room. */
const FAINT = 0.15;
/** How much of the scene's own reach a light may be nearer to its middle and still be as strong as from there: more than that would drown what is beside it. */
const NEAR = 0.5;
/** Degrees. */
const CONE = 45;
const RADIAN = Math.PI / 180;

/** A scene nobody lit is lit plainly, by a sun and a sky of which nothing is said. */
const PLAIN: readonly Lamp[] = (["sun", "sky"] as const).map((form) => ({ says: { form }, stand: new Object3D() }));

const sky = (tint: Color, strength: number) => new HemisphereLight(tint, new Color(0x666666), strength);

/** What lights a scene whose drawing is within `around`: the lights it names, and what it takes beside them to be seen. A light that names no colour is white, whatever the theme. */
export function lightsOf(lamps: readonly Lamp[], around: Sphere, colour: (colour: string) => string): Object3D[] {
  const { center, radius } = around;
  const aimed = (light: DirectionalLight | SpotLight, from: Vector3, to: Vector3): Object3D[] => {
    light.position.copy(from);
    light.target.position.copy(to);
    return [light, light.target];
  };
  const lit = ({ says, stand }: Lamp): Object3D[] => {
    const tint = new Color(says.color === undefined ? 0xffffff : colour(says.color));
    const said = says.strength === undefined ? undefined : says.strength / 1000;
    if (says.form === "sky") return [sky(tint, said ?? SKY)];
    const forward = says.pose?.turn && new Vector3(0, 0, -1).transformDirection(stand.matrixWorld);
    // Only its direction is a sun's: where it is said to be is nowhere in particular.
    if (says.form !== "point" && says.form !== "spot") return aimed(new DirectionalLight(tint, said ?? SUN), forward?.negate() ?? ABOVE, new Vector3());
    const at = says.pose?.at ? new Vector3().setFromMatrixPosition(stand.matrixWorld) : center.clone().addScaledVector(ABOVE, radius * 2);
    const far = at.distanceTo(center);
    const strength = said ?? SUN * Math.max(far, radius * NEAR) ** 2;
    if (says.form === "point") {
      const point = new PointLight(tint, strength, 0, 2);
      point.position.copy(at);
      return [point];
    }
    const to = forward ? at.clone().add(forward) : far > radius / 1000 ? center : at.clone().sub(ABOVE);
    return aimed(new SpotLight(tint, strength, 0, ((says.cone === undefined ? CONE : says.cone / 1000) * RADIAN) / 2, 0.3, 2), at, to);
  };
  const there = lamps.length > 0 ? lamps : PLAIN;
  return [...there.flatMap(lit), ...(there.some(({ says }) => says.form === "sky") ? [] : [sky(new Color(0xffffff), FAINT)])];
}
