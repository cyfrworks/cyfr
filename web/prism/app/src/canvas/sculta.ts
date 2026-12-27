// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The faces a modeller tagged in a file: each mesh lists its faces, and
// each of its primitives says which face every triangle belongs to, in runs.
// The tags of a file are whole or they are nothing: one list that does not
// add up, and no face of the file is read.

import type { Gltf, GltfPrimitive } from "./glb.ts";
import { own } from "./checked.ts";
import type { Surface } from "./types.ts";

/** A face's form as the file writes it, and as a pick says it. */
const FORMS: Record<string, Surface["form"]> = { plane: "plane", cyl: "cylinder", cone: "cone", sphere: "sphere", torus: "torus" };
/** The most faces one mesh lists. */
const FACES = 65_535;

/** A file's face tags: of each tagged mesh, its faces' forms, and each primitive's runs as `count, code` in turn. */
export type Tags = ReadonlyMap<number, { forms: Surface["form"][]; runs: Int32Array[] }>;

/** The tags of a file, where every one of them holds. `triangles` says how many a primitive draws. */
export function readTags(json: Gltf, triangles: (primitive: GltfPrimitive) => number): Tags | undefined {
  const tags = new Map<number, { forms: Surface["form"][]; runs: Int32Array[] }>();
  for (const [index, mesh] of (json.meshes ?? []).entries()) {
    const listed = mesh.extras?.sculta_surfaces;
    const primitives = mesh.primitives ?? [];
    if (listed === undefined) {
      if (primitives.some((primitive) => primitive.extras?.sculta_tri_surfaces !== undefined)) return undefined;
      continue;
    }
    if (!Array.isArray(listed) || listed.length > FACES) return undefined;
    const forms: Surface["form"][] = [];
    for (const face of listed) {
      const form = own(FORMS, String((face as { k?: unknown } | null)?.k));
      if (form === undefined) return undefined;
      forms.push(form);
    }
    const runs: Int32Array[] = [];
    for (const primitive of primitives) {
      const said = primitive.extras?.sculta_tri_surfaces;
      if (!Array.isArray(said)) return undefined;
      const run = new Int32Array(said.length * 2);
      let sum = 0;
      for (const [nth, pair] of said.entries()) {
        const [count, code] = Array.isArray(pair) && pair.length === 2 ? (pair as unknown[]) : [];
        if (!Number.isSafeInteger(count) || !Number.isSafeInteger(code) || (count as number) < 1 || Math.abs(code as number) > forms.length) return undefined;
        run[nth * 2] = count as number;
        run[nth * 2 + 1] = code as number;
        sum += count as number;
        if (!Number.isSafeInteger(sum)) return undefined;
      }
      if (sum !== triangles(primitive)) return undefined;
      runs.push(run);
    }
    tags.set(index, { forms, runs });
  }
  return tags.size > 0 ? tags : undefined;
}

/** The tagged face a triangle of a primitive belongs to, if it has one. */
export function surfaceAt(tags: Tags | undefined, mesh: number, primitive: number, triangle: number): Surface | undefined {
  const tagged = tags?.get(mesh);
  const run = tagged?.runs[primitive];
  if (!tagged || !run) return undefined;
  for (let at = 0, first = 0; at < run.length; at += 2) {
    first += run[at] as number;
    if (triangle >= first) continue;
    const index = Math.abs(run[at + 1] as number);
    const form = tagged.forms[index - 1];
    return index === 0 || form === undefined ? undefined : { index, form };
  }
  return undefined;
}

/** Every tagged face of a mesh, in the order of its list. */
export const surfacesOf = (tags: Tags | undefined, mesh: number): Surface[] => (tags?.get(mesh)?.forms ?? []).map((form, nth) => ({ index: nth + 1, form }));
