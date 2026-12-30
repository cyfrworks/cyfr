// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's canvas as its home says it. Every shape that crosses the wire
// is the catalog's own, as `gen/canvas.ts` has it: nothing of one is written
// a second time here. What is this file's own is what the renderer makes of
// them: a kind by its name, the way to the home, and what a screen draws
// within.

import type { Batch, Blob, Filled, Form, Kind, Model, NodeView, Operations as Catalogued, Present, Streams as Streamed } from "../gen/canvas.ts";
import type { AssetBytes } from "../kernel.ts";

export type * from "../gen/canvas.ts";

/** The name of a kind: the one member its object has. */
export type KindName = Kind extends infer One ? (One extends unknown ? keyof One : never) : never;
/** What each kind holds. Every property may be left out of a `set`. */
export type Kinds = { [Name in KindName]: Extract<Kind, Record<Name, unknown>>[Name] };

export type FormField = NonNullable<Form["fields"]>[number];
export type Param = NonNullable<Model["params"]>[number];
/** `{words}`, `{picked}`, or `{yes}`. */
export type Value = Filled["value"];
/** One screen that has the canvas open: whose it is, as the home names them, and where it is. */
export type Here = Present["here"][number];
export type Gone = Batch["gone"][number];

/** Every kind there is, by its name. */
export const KINDS: Record<KindName, true> = { card: true, table: true, form: true, chart: true, inspector: true, slider: true, toggle: true, button: true, markdown: true, group: true, shape: true, note: true, connector: true, stroke: true, image: true, annotation: true, scene: true, solid: true, voxels: true, model: true, light: true, camera: true, measure: true };

/** The kinds a person acts on with `canvas.act`. */
export const ACTED = ["button", "slider", "toggle", "form"] as const;

export const kindOf = (view: Pick<NodeView, "is">): KindName => Object.keys(view.is)[0] as KindName;
/** The properties of a node, when it is of `kind`. */
export function propsOf<Name extends KindName>(view: Pick<NodeView, "is"> | undefined, kind: Name): Kinds[Name] | undefined {
  return (view?.is as Partial<Kinds> | undefined)?.[kind];
}

/** The operations a canvas calls. An asset's bytes are asked of the host as one, and never called for. */
export type Operations = Omit<Catalogued, "canvas.asset">;
export type Streams = Streamed;

/** Who hears a stream. */
export interface Hears<Item> {
  item(item: Item, seq: string): void;
  end(reason: string, message?: string): void;
}

/** The canvas's way to its home: the calls and streams of its family, and its assets. */
export interface CanvasPort {
  call<Name extends keyof Operations>(op: Name, args: Operations[Name]["args"]): Promise<Operations[Name]["answer"]>;
  /** Reads a stream, after `cursor` when one is given. Returns what ends the reading. */
  sub<Name extends keyof Streams>(stream: Name, subject: Streams[Name]["subject"], on: Hears<Streams[Name]["item"]>, cursor?: string): () => void;
  /** An asset's bytes. `called` calls the asking off while it waits. */
  asset(thread: string, blob: Blob, called?: AbortSignal): Promise<AssetBytes>;
}

/** What a renderer draws within, on a desk and in a hand. */
export interface PreflightBudget {
  posture: "desk" | "hand";
  asset_bytes: number;
  assets: number;
  assets_bytes: number;
  asset_triangles: number;
  scene_triangles: number;
  asset_vertices: number;
  gltf_nodes: number;
  morph_targets: number;
  movements: number;
  joints: number;
  scenes: number;
  scene_nodes: number;
  scene_lights: number;
  again_copies: number;
  scene_copies: number;
  voxel_fills: number;
  voxel_edge: number;
  voxel_blocks: number;
  /** Pixels. A hand scales a longer one down as it decodes; a desk refuses it. */
  texture_edge: number;
  asset_texture_bytes: number;
  scene_texture_bytes: number;
  asset_geometry_bytes: number;
  scene_geometry_bytes: number;
  /** Everything uploaded, across every mounted scene. */
  ledger_bytes: number;
}
