// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's canvas as its home says it: the document's nodes and assets,
// what a batch and a screen's place hold, what a person points at, and the
// operations and streams that carry them. Every number is an integer, and
// every object is closed.

import type { AssetBytes } from "../kernel.ts";

export type NodeId = string;
export type AssetId = string;
/** `sha256:` and 64 lowercase hexadecimal digits. */
export type Blob = string;
export type Revision = number;
export type PersonId = string;
/** A digest of the home's: a control's face, a shape's geometry, a recipe's source. */
export type Digest = string;

/** Board units: one pixel at zoom 1. */
export interface Point {
  x: number;
  y: number;
}
export interface Rect {
  x: number;
  y: number;
  w: number;
  h: number;
}
/** In a scene: micrometres for a place, thousandths of a degree for a turn, millionths for a direction. */
export interface Vec3 {
  x: number;
  y: number;
  z: number;
}

export interface By {
  person: PersonId;
  through: "hand" | "aqua";
}

/** The board without `inside`; first there without `after`. */
export interface Spot {
  inside?: NodeId;
  after?: NodeId;
}

/** A place on a node. */
export interface Hold {
  node: NodeId;
  side?: "auto" | "top" | "right" | "bottom" | "left";
  node_index?: number;
  part_name?: string;
  point?: Vec3;
}

export interface Align {
  to: NodeId;
  side: "above" | "below" | "left_of" | "right_of" | "over";
  line_up?: LineUp;
  gap?: number;
}
export type LineUp = "start" | "center" | "end" | "stretch";

export interface Layout {
  flow?: "free" | "stack" | "row" | "grid";
  columns?: number;
  gap?: number;
  pad?: number;
  line_up?: LineUp;
}

export type Tone = "plain" | "good" | "warning" | "wrong";
/** `#rrggbb`, or a theme colour's name. */
export type Colour = string;

/** A figure: `value` with `decimals` of its digits behind the point. */
export interface Figure {
  value: number;
  decimals?: number;
}

export interface Pose {
  at?: Vec3;
  /** About X, then Y, then Z, each about the node's own turned axes. */
  turn?: Vec3;
  /** Thousandths. */
  scale?: number;
}

export interface Material {
  color?: Colour;
  metal?: number;
  rough?: number;
  opacity?: number;
  glow?: number;
  texture?: AssetId;
  blocky?: boolean;
}

export interface Column {
  key: string;
  title?: string;
  is?: "words" | "figure" | "date";
  decimals?: number;
}
export interface Row {
  key: string;
  cells?: Record<string, string | number>;
  about?: Hold;
  made?: Revision;
}
export interface Choice {
  key: string;
  label: string;
}
export interface FormField {
  key: string;
  label: string;
  is: "words" | "figure" | "date" | "one" | "many" | "yes_or_no";
  choices?: Choice[];
  needed?: boolean;
}
export interface Series {
  key: string;
  name?: string;
  values: number[];
}
export interface Param {
  key: string;
  label?: string;
  value: number;
  decimals?: number;
  unit?: string;
  least?: number;
  most?: number;
  step?: number;
}
export interface Moves {
  node: NodeId;
  param: string;
}

/** The closed catalog: what each kind holds. Every property may be left out of a `set`. */
export interface Kinds {
  card: { title?: string; text?: string; tone?: Tone; shows?: string; layout?: Layout };
  table: { columns?: Column[]; rows?: Row[]; sort_by?: string; falling?: boolean };
  form: { title?: string; fields?: FormField[]; send?: string };
  chart: { title?: string; drawn_as?: "line" | "bar" | "area" | "scatter" | "pie"; along?: string[]; series?: Series[]; decimals?: number; unit?: string };
  inspector: { of?: NodeId; shows?: string[] };
  slider: { label?: string; moves?: Moves; value?: number; least?: number; most?: number; step?: number; decimals?: number; unit?: string; tells?: boolean };
  toggle: { label?: string; moves?: Moves; is_on?: boolean; tells?: boolean };
  button: { label?: string; tone?: Tone };
  markdown: { text?: string };
  group: { title?: string; fill?: Colour; layout?: Layout; pose?: Pose };
  shape: { form?: "rectangle" | "rounded" | "ellipse" | "diamond" | "triangle" | "hexagon" | "cylinder" | "slanted"; text?: string; fill?: Colour; line?: Colour; width?: number; dashed?: boolean };
  note: { text?: string; fill?: Colour };
  connector: { from?: Hold; to?: Hold; form?: "straight" | "elbow" | "curve"; heads?: "none" | "end" | "start" | "both"; label?: string; line?: Colour; width?: number; dashed?: boolean };
  stroke: { points?: number[]; pen?: "pen" | "marker" | "highlighter"; line?: Colour; width?: number };
  image: { asset?: AssetId; says?: string; fit?: "contain" | "cover" };
  annotation: { about?: Hold; text?: string; tone?: Tone; resolved?: boolean };
  scene: { ground?: "none" | "grid" | "plain"; sky?: Colour; unit?: "mm" | "cm" | "m"; opens_at?: NodeId };
  solid: { form?: "cuboid" | "sphere" | "cylinder" | "cone" | "capsule" | "torus" | "plane" | "wedge"; size?: Vec3; pose?: Pose; material?: Material; again?: { count: Vec3; step: Vec3 } };
  voxels: { pose?: Pose; edge?: number; blocks?: { key: string; material?: Material }[]; fills?: { from: Vec3; to: Vec3; block?: string }[] };
  model: {
    pose?: Pose;
    asset?: AssetId;
    made_from?: Digest;
    recipe?: { made_with: string; source: string };
    params?: Param[];
    parts?: { node_index: number; material?: Material; hidden?: boolean }[];
    plays?: string;
    face?: string;
    watches_you?: boolean;
  };
  light: { form?: "sun" | "sky" | "point" | "spot"; color?: Colour; strength?: number; pose?: Pose; cone?: number };
  camera: { eye?: Vec3; looks_at?: Vec3; field?: number };
  measure: { from?: Hold; to?: Hold; along?: "x" | "y" | "z" };
}
export type KindName = keyof Kinds;
/** One object with one member: the kind, and its properties. */
export type Kind = { [Name in KindName]: { [Key in Name]: Kinds[Name] } }[KindName];

export const CONTROLS = ["card", "table", "form", "chart", "inspector", "slider", "toggle", "button", "markdown"] as const;
/** The kinds a person acts on with `canvas.act`. */
export const ACTED = ["button", "slider", "toggle", "form"] as const;
export const SCENE_KINDS = ["solid", "voxels", "model", "light", "camera", "measure"] as const;
/** The kinds that hold others. */
export const CONTAINERS = ["card", "group", "scene"] as const;

/** `{words}`, `{picked}`, or `{yes}`. */
export type Value = { words: string } | { picked: string[] } | { yes: boolean };
export interface Filled {
  key: string;
  value: Value;
}
export type Did = { pressed: Record<string, never> } | { moved: number } | { switched: boolean } | { sent: Filled[] };

export interface Acted {
  person: PersonId;
  revision: Revision;
  at: number;
  did: Did;
}

/** One node as it stands. `made`, `changed`, and `by` are this node's. */
export interface NodeView {
  node: NodeId;
  inside?: NodeId;
  order: number;
  name?: string;
  /** In the space of its container. Absent in a scene. */
  rect?: Rect;
  align_to?: Align;
  locked?: boolean;
  hidden?: boolean;
  is: Kind;
  made: Revision;
  changed: Revision;
  by: By;
  /** A control's: what it shows and asks, as a digest. */
  face?: Digest;
  /** A recipe model's. */
  source?: Digest;
  stale?: boolean;
  /** A `solid`'s or `voxels`'. */
  geometry?: Digest;
  /** A measure's, in micrometres. */
  length?: number;
  /** Who used it last. */
  acted?: Acted;
}

export const kindOf = (view: NodeView): KindName => Object.keys(view.is)[0] as KindName;
/** The properties of a node, when it is of `kind`. */
export function propsOf<Name extends KindName>(view: NodeView, kind: Name): Kinds[Name] | undefined {
  return (view.is as Partial<Kinds>)[kind];
}

export interface Outlined {
  node: NodeId;
  kind: KindName;
  inside?: NodeId;
  name?: string;
  rect?: Rect;
  changed: Revision;
}

export type Media = "glb" | "vrm" | "png" | "jpeg" | "webp" | "ktx2";

/** Counts, and the corners in micrometres. */
export interface ModelFacts {
  triangles: number;
  vertices: number;
  geometry_bytes: number;
  /** The longest edge of any picture inside, in pixels, or 0. */
  max_texture_edge: number;
  nodes: number;
  parts: number;
  plays: number;
  joints: number;
  morphs: number;
  /** Whether its face tags are whole. */
  surfaces: boolean;
  low: Vec3;
  high: Vec3;
}

export interface Asset {
  asset: AssetId;
  blob: Blob;
  media: Media;
  size: number;
  texture_bytes: number;
  width?: number;
  height?: number;
  model?: ModelFacts;
}

export interface Gone {
  node: NodeId;
  /** The revision that removed it last. */
  at: Revision;
}

export interface Batch {
  revision: Revision;
  /** Who made the revision. Who wrote a node last is that node's `by`. */
  by: By;
  at: number;
  nodes: NodeView[];
  gone: Gone[];
  assets: Asset[];
}

export type Change = { batch: Batch } | { reread: true };

export interface Newer {
  node: NodeId;
  /** A property, or `gone`, `there`, `kind`, `place`, `locked`. */
  what: string;
  revision: Revision;
  by: By;
}

export interface Part {
  node_index: number;
  part_name?: string;
}

export type SurfaceForm = "plane" | "cylinder" | "cone" | "sphere" | "torus";
export interface Surface {
  /** Its place among the part's faces, from 1. */
  index: number;
  form: SurfaceForm;
}

export interface Pick {
  /** Of a model: the hash of the asset that was on the screen. */
  asset?: Blob;
  /** Of a `solid` or `voxels`: the `NodeView.geometry` that was on the screen. */
  geometry?: Digest;
  node_index?: number;
  part_name?: string;
  surface?: Surface;
  /** Where a ray met it, in the scene's space. */
  world?: Vec3;
  /** The same place, and which way the face looks, in the node's own space. */
  point?: Vec3;
  normal?: Vec3;
}

export interface Pointing {
  revision: Revision;
  /** Up to 32, the one last picked first. */
  nodes: NodeId[];
  spot?: Point;
  row?: string;
  pick?: Pick;
}

export interface Still {
  nodes: NodeId[];
  spot?: Point;
  row?: string;
  pick?: Pick;
}

export interface Where {
  cursor?: { board: Point } | { scene: { scene: NodeId; point: Vec3 } };
  /** Up to 32. */
  picked?: NodeId[];
  /** Only while its person lets others follow. */
  view?: { board: { center: Point; zoom: number } } | { scene: { scene: NodeId; eye: Vec3; looks_at: Vec3 } };
  /** Up to 16: where something is held before it is let go. */
  drags?: { node: NodeId; rect?: Rect; pose?: Pose }[];
  /** A slider before it is let go. */
  moves?: { node: NodeId; value: number };
}

/** One screen that has the canvas open: whose it is, as the home names them, and where it is. */
export interface Here {
  screen: string;
  person: PersonId;
  now: Where;
}

export interface Present {
  /** This screen, in the stream's first item. */
  you?: string;
  /** Everyone there as the stream opened has been told. */
  done?: true;
  here: Here[];
  left: string[];
}

export type Op =
  | { add: { node: NodeId; at?: Spot; name?: string; rect?: Rect; align_to?: Align; is: Kind } }
  | { set: { node: NodeId; name?: string; rect?: Rect; align_to?: Align; locked?: boolean; hidden?: boolean; to?: Kind; without?: string[] } }
  | { place: { node: NodeId; at: Spot } }
  | { remove: NodeId }
  | { bring: { asset: AssetId; file: string; seen: Revision } }
  | { undo: Revision };

export type Look = { outline: Record<string, never> } | { nodes: NodeId[] } | { pointed: Pointing } | { acts: NodeId } | { parts: Blob };

export interface Operations {
  "canvas.read": {
    args: { thread: string; of?: Look; after?: string };
    answer:
      | { canvas: { revision: Revision; nodes: NodeView[]; assets: Asset[]; next?: string } }
      | { outline: { revision: Revision; nodes: Outlined[]; next?: string } }
      | { pointed: { revision: Revision; first: "same" | "changed" | "remade" | "gone"; still: Still; node?: NodeView; asset?: Asset } }
      | { acts: { revision: Revision; acts: Acted[]; next?: string } }
      | { parts: { blob: Blob; parts: Part[]; plays: string[]; next?: string } };
  };
  "canvas.apply": {
    args: { thread: string; base: Revision; ops: Op[] };
    answer:
      | { applied: { revision: Revision; replaced: Newer[]; more: number } }
      | { changed: { revision: Revision; newer: Newer[]; more: number } }
      | { asked: { card: string } };
  };
  "canvas.act": {
    args: { thread: string; node: NodeId; seen: Digest; did: Did };
    answer: { acted: { revision: Revision; told: boolean } } | { changed: { revision: Revision } };
  };
  "canvas.tell": {
    args: { thread: string; screen: string; now: Where };
    answer: { told: Record<string, never> };
  };
}

export interface Streams {
  "canvas.changes": Change;
  "canvas.presence": Present;
}

/** Who hears a stream. */
export interface Hears<Item> {
  item(item: Item, seq: string): void;
  end(reason: string): void;
}

/** The canvas's way to its home: the calls and streams of its family, and its assets. */
export interface CanvasPort {
  call<Name extends keyof Operations>(op: Name, args: Operations[Name]["args"]): Promise<Operations[Name]["answer"]>;
  /** Reads a stream, after `cursor` when one is given. Returns what ends the reading. */
  sub<Name extends keyof Streams>(stream: Name, subject: { thread: string }, on: Hears<Streams[Name]>, cursor?: string): () => void;
  asset(thread: string, blob: Blob): Promise<AssetBytes>;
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
