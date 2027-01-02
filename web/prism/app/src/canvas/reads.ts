// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a stream of a canvas says, held to being an item of that stream
// before a reader takes anything of it: the members each shape has and no
// other, whole numbers, names and hashes where the catalog has them, an
// asset with its facts, where a screen is down to each ID and number, and
// one kind there is for each node. What a kind's own properties hold is its
// home's to have checked, and is drawn as it is told. Each table names
// every member of its shape as `gen/canvas.ts` has it, and does not compile
// where it names another or leaves one out.

import type { Asset, Batch, BoardView, By, Change, Gone, Here, InScene, ModelFacts, NodeView, Placed, Point, Pose, Present, Rect, SceneView, Turn, Vector, Where } from "./types.ts";
import { EDGE } from "./preflight.ts";
import { KINDS } from "./types.ts";

type Held = Record<string, unknown>;
const isHeld = (value: unknown): value is Held => typeof value === "object" && value !== null && !Array.isArray(value);
const whole = (value: unknown, least = 0): boolean => Number.isSafeInteger(value) && (value as number) >= least;
const figure = (value: unknown): boolean => Number.isSafeInteger(value);
/** A whole number within what the catalog gives its kind. */
const within = (least: number, most: number) => (value: unknown): boolean => Number.isSafeInteger(value) && (value as number) >= least && (value as number) <= most;
const across = within(-1_000_000, 1_000_000);
const extent = within(1, 20_000);
const micrometres = within(-10_000_000_000, 10_000_000_000);
const millidegrees = within(-360_000, 360_000);
const count = within(0, 1_000_000);
/** The edge of a picture, in pixels. */
const edge = within(1, EDGE);
const words = (value: unknown): boolean => typeof value === "string";
/** A name its writer chose for a node or an asset: lower-case letters, digits, `_` and `-`, up to 64. */
const named = (value: unknown): boolean => typeof value === "string" && /^[a-z0-9_-]{1,64}$/.test(value);
/** `sha256:` and 64 lowercase hexadecimal digits. */
const hashed = (value: unknown): boolean => typeof value === "string" && /^sha256:[0-9a-f]{64}$/.test(value);
const MEDIA: readonly unknown[] = ["glb", "vrm", "png", "jpeg", "webp", "ktx2"];
/** The most a list of a `Where` holds. */
const PICKED = 32;
const DRAGS = 16;

/** What a member of a shape holds: whether it must be there, and what its value has to be. */
type Member = readonly ["needed" | "may", (value: unknown) => boolean];
const needed = (is: (value: unknown) => boolean): Member => ["needed", is];
const may = (is: (value: unknown) => boolean): Member => ["may", is];
const any = (): boolean => true;

/** A closed shape: each member it has, whether one must be there, and what each holds. */
function shape<Of>(members: { [Name in keyof Required<Of>]: Member }): (value: unknown) => value is Held {
  const table = members as Record<string, Member>;
  const all = Object.keys(table).filter((member) => (table[member] as Member)[0] === "needed");
  return (value): value is Held => isHeld(value) && Object.entries(value).every(([member, held]) => Object.hasOwn(table, member) && (table[member] as Member)[1](held)) && all.every((member) => Object.hasOwn(value, member));
}
/** One object with one member, of those `cases` names, which holds what its case says. */
function oneOf(cases: Record<string, (value: unknown) => boolean>): (value: unknown) => boolean {
  return (value) => {
    if (!isHeld(value)) return false;
    const [member, ...more] = Object.keys(value);
    return member !== undefined && more.length === 0 && Object.hasOwn(cases, member) && (cases[member] as (value: unknown) => boolean)(value[member]);
  };
}
const listOf = (is: (value: unknown) => boolean, most = Number.POSITIVE_INFINITY) => (value: unknown): boolean => Array.isArray(value) && value.length <= most && value.every(is);
const flag = (value: unknown): boolean => typeof value === "boolean";

const isVector = shape<Vector>({ x: needed(micrometres), y: needed(micrometres), z: needed(micrometres) });
const isTurn = shape<Turn>({ x: needed(millidegrees), y: needed(millidegrees), z: needed(millidegrees) });
const isPoint = shape<Point>({ x: needed(across), y: needed(across) });
const isPlaced = shape<Placed>({ x: needed(across), y: needed(across), w: needed(extent), h: needed(extent) });
const isRect = shape<Rect>({ x: may(across), y: may(across), w: may(extent), h: may(extent) });
/** A scale is in thousandths, and never nothing. */
const isPose = shape<Pose>({ at: may(isVector), scale: may(within(1, 1_000_000)), turn: may(isTurn) });
const isBy = shape<By>({ person: needed(words), through: needed((through) => through === "hand" || through === "aqua") });
const isGone = shape<Gone>({ at: needed(whole), node: needed(named) });
const isFacts = shape<ModelFacts>({ geometry_bytes: needed(whole), high: needed(isVector), joints: needed(count), low: needed(isVector), max_texture_edge: needed(within(0, 4096)), morphs: needed(count), nodes: needed(count), parts: needed(count), plays: needed(count), surfaces: needed(flag), drawn: needed(count), vertices: needed(count) });
const isAsset = shape<Asset>({ asset: needed(named), blob: needed(hashed), height: may(edge), media: needed((media) => MEDIA.includes(media)), model: may(isFacts), size: needed(whole), texture_bytes: needed(whole), width: may(edge) });
const isActed = shape<NonNullable<NodeView["acted"]>>({ last: needed(whole), people: needed(count) });
/** One kind there is, with what it holds as an object: what that is, its home has checked. */
const isKind = (value: unknown): boolean => isHeld(value) && Object.keys(value).length === 1 && Object.keys(value).every((kind) => Object.hasOwn(KINDS, kind) && isHeld(value[kind]));
/** One node as a home tells it: of one kind there is, with the revisions that say which node it is and how new, and a rectangle that is one where it has one. */
const isView = shape<NodeView>({ acted: may(isActed), align_to: may(isHeld), by: needed(isBy), changed: needed(whole), face: may(words), geometry: may(words), hidden: may(flag), inside: may(named), is: needed(isKind), length: may(whole), locked: may(flag), made: needed(whole), name: may(words), node: needed(named), order: needed(figure), rect: may(isPlaced), source: may(words), stale: may(flag) });
const isBatch = shape<Batch>({ assets: needed(listOf(isAsset)), at: needed(whole), by: needed(isBy), gone: needed(listOf(isGone)), nodes: needed(listOf(isView)), revision: needed(whole) });

const isInScene = shape<InScene>({ point: needed(isVector), scene: needed(named) });
const isBoardView = shape<BoardView>({ center: needed(isPoint), zoom: needed(within(1, 100_000)) });
const isSceneView = shape<SceneView>({ eye: needed(isVector), looks_at: needed(isVector), scene: needed(named) });
const isDrag = shape<NonNullable<Where["drags"]>[number]>({ node: needed(named), pose: may(isPose), rect: may(isRect) });
const isMoves = shape<NonNullable<Where["moves"]>>({ node: needed(named), value: needed(figure) });
/** Where a screen is: IDs and whole numbers alone, each list no longer than it may be. */
const isWhere = shape<Where>({ cursor: may(oneOf({ board: isPoint, scene: isInScene })), drags: may(listOf(isDrag, DRAGS)), moves: may(isMoves), picked: may(listOf(named, PICKED)), view: may(oneOf({ board: isBoardView, scene: isSceneView })) });
const isHere = shape<Here>({ now: needed(isWhere), person: needed(words), screen: needed((screen) => whole(screen, 1)) });
const isPresent = shape<Present>({ done: may(flag), here: needed(listOf(isHere)), left: needed(listOf((screen) => whole(screen, 1))), you: may((screen) => whole(screen, 1)) });

/** An item of `canvas.changes`, or nothing where what was said is none. */
export function readChange(item: unknown): Change | undefined {
  if (!isHeld(item) || Object.keys(item).length !== 1) return undefined;
  if (item.reread === true) return { reread: true };
  return isBatch(item.batch) ? (item as unknown as Change) : undefined;
}

/** An item of `canvas.presence`, or nothing where what was said is none. */
export function readPresent(item: unknown): Present | undefined {
  return isPresent(item) ? (item as unknown as Present) : undefined;
}
