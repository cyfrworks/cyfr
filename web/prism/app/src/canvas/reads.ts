// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a stream of a canvas says, held to being an item of that stream
// before a reader takes anything of it: the members each shape has and no
// other, whole numbers where the catalog has them, and one kind there is for
// each node. What a kind's own properties hold is its home's to have
// checked, and is drawn as it is told. Each table names every member of its
// shape as `gen/canvas.ts` has it, and does not compile where it names
// another or leaves one out.

import type { Batch, By, Change, Gone, Here, NodeView, Present, Where } from "./types.ts";
import { KINDS } from "./types.ts";

type Held = Record<string, unknown>;
const isHeld = (value: unknown): value is Held => typeof value === "object" && value !== null && !Array.isArray(value);
const whole = (value: unknown, least = 0): boolean => Number.isSafeInteger(value) && (value as number) >= least;
const words = (value: unknown): boolean => typeof value === "string";

/** A closed shape: each member it has, and whether one must be there. */
function shape<Of>(members: { [Member in keyof Required<Of>]: "needed" | "may" }): (value: unknown) => value is Held {
  const table = members as Record<string, "needed" | "may">;
  const needed = Object.keys(table).filter((member) => table[member] === "needed");
  return (value): value is Held => isHeld(value) && Object.keys(value).every((member) => Object.hasOwn(table, member)) && needed.every((member) => Object.hasOwn(value, member));
}

const isBy = shape<By>({ person: "needed", through: "needed" });
const isGone = shape<Gone>({ at: "needed", node: "needed" });
const isBatch = shape<Batch>({ assets: "needed", at: "needed", by: "needed", gone: "needed", nodes: "needed", revision: "needed" });
const isView = shape<NodeView>({ acted: "may", align_to: "may", by: "needed", changed: "needed", face: "may", geometry: "may", hidden: "may", inside: "may", is: "needed", length: "may", locked: "may", made: "needed", name: "may", node: "needed", order: "needed", rect: "may", source: "may", stale: "may" });
const isPresent = shape<Present>({ done: "may", here: "needed", left: "needed", you: "may" });
const isHere = shape<Here>({ now: "needed", person: "needed", screen: "needed" });
const isWhere = shape<Where>({ cursor: "may", drags: "may", moves: "may", picked: "may", view: "may" });

const by = (value: unknown): boolean => isBy(value) && words(value.person) && (value.through === "hand" || value.through === "aqua");
/** One node as a home tells it: of one kind there is, with the revisions that say which node it is and how new. */
function node(value: unknown): boolean {
  if (!isView(value) || !words(value.node) || !isHeld(value.is) || !by(value.by)) return false;
  const kinds = Object.keys(value.is);
  return kinds.length === 1 && Object.hasOwn(KINDS, kinds[0] as string) && isHeld(value.is[kinds[0] as string]) && whole(value.made) && whole(value.changed) && Number.isSafeInteger(value.order);
}

/** An item of `canvas.changes`, or nothing where what was said is none. */
export function readChange(item: unknown): Change | undefined {
  if (!isHeld(item) || Object.keys(item).length !== 1) return undefined;
  if (item.reread === true) return { reread: true };
  const { batch } = item;
  if (!isBatch(batch) || !whole(batch.revision) || !whole(batch.at) || !by(batch.by)) return undefined;
  const { nodes, gone, assets } = batch;
  if (!Array.isArray(nodes) || !Array.isArray(gone) || !Array.isArray(assets)) return undefined;
  return nodes.every(node) && gone.every((one) => isGone(one) && words(one.node) && whole(one.at)) && assets.every(isHeld) ? (item as unknown as Change) : undefined;
}

/** An item of `canvas.presence`, or nothing where what was said is none. */
export function readPresent(item: unknown): Present | undefined {
  if (!isPresent(item) || !Array.isArray(item.here) || !Array.isArray(item.left)) return undefined;
  if ((item.you !== undefined && !whole(item.you, 1)) || (item.done !== undefined && typeof item.done !== "boolean")) return undefined;
  const here = item.here.every((one) => isHere(one) && whole(one.screen, 1) && words(one.person) && isWhere(one.now));
  return here && item.left.every((screen) => whole(screen, 1)) ? (item as unknown as Present) : undefined;
}
