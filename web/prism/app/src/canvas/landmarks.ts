// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread as a place to walk through: what stands there, what it says, and
// where. Each item of the canvas is a landmark, each of the newest messages
// a light along the way in, and each person on the canvas stands before
// what they look at. It is worked out from the document alone, so the same
// thread is the same place each time, and nothing here draws.

import { called, figure, kindName, undrawn } from "./controls.ts";
import type { CanvasStore } from "./store.ts";
import type { Here, Hold, Kinds, NodeId, NodeView, Point } from "./types.ts";
import { kindOf, propsOf } from "./types.ts";

/** Something said in the thread, as a landmark tells it. */
export interface Spoken {
  id: string;
  who: string;
  says: string;
  /** An Aqua or the home wrote it, in Markdown. What a person wrote is the words as they wrote them. */
  isMarkdown?: boolean;
  at?: number;
}

/** What a landmark is built as. Each world has its own way of building one. */
export type Form = "sign" | "house" | "bench" | "frame" | "crystal" | "light";

/** What a control shows: a slider's place along its way, a switch that is on or off, or something to press or fill in. */
export type Dial = { level: number } | { on: boolean } | { press: true };

export interface Landmark {
  /** The node's own name, or a message's behind `#`. */
  id: string;
  node?: NodeId;
  message?: Spoken;
  form: Form;
  title: string;
  /** What kind of thing it is, in a word. */
  kind: string;
  /** What it says, as plain words. */
  words: string;
  /** The middle of it on the board. */
  at?: Point;
  /** The colour its author gave it, as the document names one. */
  tint?: string;
  dial?: Dial;
  /** What its frame reads as rows, the first of them as their heading. */
  rows?: string[][];
  series?: { values: readonly number[]; as: string };
  /** A picture that is ready, and which file it is of. */
  picture?: { of: string; image: CanvasImageSource & { width: number; height: number } };
}

/** What joins two landmarks. */
export interface Link {
  from: string;
  to: string;
}

export interface Place {
  x: number;
  z: number;
  /** How much of the ground it takes, from its middle. */
  radius: number;
}

/** Where everything stands: metres on the ground, with the way in at the higher `z`. */
export interface Plan {
  places: ReadonlyMap<string, Place>;
  /** The ground that is built on, from its middle, which is the origin. */
  half: { x: number; z: number };
  /** Where the lights along the way in begin. */
  gate: number;
}

export interface Survey {
  landmarks: Landmark[];
  links: Link[];
  /** Items there was no room for. */
  more: number;
}

/** The most items that stand at once. */
export const STANDING = 72;
/** How many of the newest messages light the way in. */
export const LIGHTS = 8;
/** How far before the items the first lights stand, and how far one pair is from the next. */
const GATE = 4;
const ROW = 5;
/** The longest a landmark's own words are. */
const WORDS = 600;

/** What is not a thing of its own on the ground: ink and a shape without a word are only drawn, and a line joins two others. */
const isDrawnOnly = (view: NodeView): boolean => {
  const shape = propsOf(view, "shape");
  return ["connector", "stroke"].includes(kindOf(view)) || (shape !== undefined && !shape.text && view.name === undefined);
};

const FORMS: Record<string, Form> = {
  note: "sign",
  annotation: "sign",
  shape: "sign",
  card: "house",
  markdown: "house",
  inspector: "house",
  form: "bench",
  button: "bench",
  slider: "bench",
  toggle: "bench",
  table: "frame",
  chart: "frame",
  image: "frame",
  scene: "crystal",
};
/** The least there is between two of them. */
const APART = 3;
const RADIUS: Record<Form, number> = { sign: 2.4, house: 4, bench: 2.6, frame: 3, crystal: 2.4, light: 1.2 };

/** Markdown as the words alone, on one line. */
export const plain = (markdown: string): string =>
  markdown
    .replace(/```[^\n]*\n?/g, " ")
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/^ {0,3}(?:#{1,6}|>|[-*+]|\d{1,9}[.)])\s+/gm, "")
    .replace(/[*_`~|]+/g, "")
    .replace(/\s+/g, " ")
    .trim();

/** Where a control stands, or that it waits to be pressed. A slider or a switch that moves a model's figure shows that. */
function dialOf(view: NodeView, store: CanvasStore): Dial | undefined {
  const slider = propsOf(view, "slider");
  const toggle = propsOf(view, "toggle");
  const moves = (slider ?? toggle)?.moves;
  const moved = moves && propsOf(store.view(moves.node), "model")?.params?.find(({ key }) => key === moves.param);
  if (toggle) return { on: moved ? (moved.value ?? 0) !== 0 : toggle.is_on === true };
  if (!slider) return propsOf(view, "button") || propsOf(view, "form") ? { press: true } : undefined;
  const { least = 0, most = 100, value = 0 } = moved ?? slider;
  return { level: most > least ? Math.min(1, Math.max(0, (value - least) / (most - least))) : 0 };
}

function wordsOf(view: NodeView): string {
  const table = propsOf(view, "table");
  const chart = propsOf(view, "chart");
  const form = propsOf(view, "form");
  const slider = propsOf(view, "slider");
  const text = propsOf(view, "note")?.text ?? propsOf(view, "annotation")?.text ?? propsOf(view, "shape")?.text ?? propsOf(view, "card")?.text ?? propsOf(view, "markdown")?.text ?? propsOf(view, "image")?.says;
  if (text !== undefined) return plain(text).slice(0, WORDS);
  if (table) return `${table.rows?.length ?? 0} rows`;
  if (chart) return (chart.series ?? []).map(({ key, label }) => label ?? key).join(", ").slice(0, WORDS);
  if (form) return (form.fields ?? []).map(({ key, label }) => label ?? key).join(", ").slice(0, WORDS);
  return slider && !slider.moves ? figure(slider.value ?? 0, slider.decimals) : "";
}

/** What kind of thing a node is, in the words of a world. What is said aloud beside a control of the board is the board's own. */
const kindIn = (view: NodeView): string => (kindOf(view) === "toggle" ? "Toggle" : kindName(view));

/** The name of a landmark. Markdown with none of its own is called by its first words, and what has no words at all by its kind. */
function titleOf(view: NodeView): string {
  const toggle = propsOf(view, "toggle");
  if (toggle) return plain(view.name ?? toggle.label ?? "") || kindIn(view);
  const text = propsOf(view, "markdown")?.text;
  if (view.name === undefined && text !== undefined) return plain(text.split("\n").find((line) => plain(line) !== "") ?? "").slice(0, 48) || called(view);
  return plain(called(view)) || kindIn(view);
}

/** What a chart shows in its frame: the figures of its first series that has any, or of a pie's parts. One that is not drawn says why in the first row, and its figures in those below. */
function framed(chart: Kinds["chart"]): Pick<Landmark, "rows" | "series"> {
  const why = undrawn(chart);
  if (why) return { rows: [[why.says], ...why.parts.map(({ label, says }) => [label, says])] };
  const series = (chart.series ?? []).map(({ values }) => values ?? []);
  return { series: { values: chart.drawn_as === "pie" ? series.map(([first]) => first ?? 0) : (series.find((values) => values.length > 0) ?? []).slice(0, 24), as: chart.drawn_as ?? "line" } };
}

function landmark(view: NodeView, store: CanvasStore, picture: (node: NodeId) => Landmark["picture"]): Landmark {
  const kind = kindOf(view);
  const rect = store.place(view.node);
  const table = propsOf(view, "table");
  const chart = propsOf(view, "chart");
  const dial = dialOf(view, store);
  const shown = kind === "image" ? picture(view.node) : undefined;
  const tint = propsOf(view, "note")?.fill ?? propsOf(view, "shape")?.fill;
  return {
    id: view.node,
    node: view.node,
    form: FORMS[kind] ?? "sign",
    title: titleOf(view),
    kind: kindIn(view),
    words: wordsOf(view),
    ...(rect ? { at: { x: rect.x + rect.w / 2, y: rect.y + rect.h / 2 } } : {}),
    ...(tint === undefined ? {} : { tint }),
    ...(dial ? { dial } : {}),
    ...(table ? { rows: [(table.columns ?? []).map(({ key, label }) => label ?? key), ...(table.rows ?? []).slice(0, 5).map(({ cells }) => [...(cells ?? [])])].map((row) => row.slice(0, 3)) } : {}),
    ...(chart ? framed(chart) : {}),
    ...(shown ? { picture: shown } : {}),
  };
}

/**
 * The nodes that stand in a thread's world, what joins them, and how many
 * there was no room for. A group is only the ground of what it holds, and
 * what a card or a scene holds is inside it: the card is one landmark, and
 * is opened to reach the rest.
 */
export function itemsOf(store: CanvasStore): { items: NodeView[]; joins: Kinds["connector"][]; more: number } {
  const [items, joins]: [NodeView[], Kinds["connector"][]] = [[], []];
  let more = 0;
  const walk = (container?: NodeId): void => {
    for (const view of store.inside(container)) {
      if (view.hidden) continue;
      const connector = propsOf(view, "connector");
      if (connector) joins.push(connector);
      if (kindOf(view) === "group") walk(view.node);
      else if (isDrawnOnly(view)) continue;
      else if (items.length >= STANDING) more++;
      else items.push(view);
    }
  };
  walk();
  return { items, joins, more };
}

/** What stands in a thread's world, and what each of it says. */
export function surveyed(store: CanvasStore, messages: readonly Spoken[], picture: (node: NodeId) => Landmark["picture"] = () => undefined): Survey {
  const { items, joins, more } = itemsOf(store);
  const landmarks = items.map((view) => landmark(view, store, picture));
  const standing = new Set(landmarks.map(({ id }) => id));
  /** The landmark a hold is of: the node itself, or what it is inside. */
  const holder = (hold: Hold | undefined): string | undefined => {
    for (let node = hold?.node, depth = 0; node !== undefined && depth < 16; node = store.view(node)?.inside, depth++) if (standing.has(node)) return node;
    return undefined;
  };
  const joined = joins.flatMap(({ from, to }) => {
    const [one, other] = [holder(from), holder(to)];
    return one !== undefined && other !== undefined && one !== other ? [{ from: one, to: other }] : [];
  });
  const lights = messages.slice(-LIGHTS).map((message): Landmark => ({ id: `#${message.id}`, message, form: "light", title: message.who, kind: "Message", words: (message.isMarkdown ? plain(message.says) : message.says.replace(/\s+/g, " ").trim()).slice(0, WORDS) }));
  return { landmarks: [...landmarks, ...lights], links: joined, more };
}

/** The landmark of a node, or of what holds it. */
export function standsAt(store: CanvasStore, survey: Survey, node: NodeId | undefined): string | undefined {
  for (let at = node, depth = 0; at !== undefined && depth < 16; at = store.view(at)?.inside, depth++) if (survey.landmarks.some(({ id }) => id === at)) return at;
  return undefined;
}

/**
 * Where each landmark stands. The items keep the order they have on the
 * board, drawn together so that a wide board is still a walk, and moved
 * apart until none stands in another. The same items stand in the same
 * places, whatever order they are told in.
 */
export function laid(landmarks: readonly Landmark[]): Plan {
  const items = landmarks.filter(({ form }) => form !== "light").sort((one, other) => (one.id < other.id ? -1 : 1));
  const lights = landmarks.filter(({ form }) => form === "light");
  const centres = items.map(({ at }) => at ?? { x: 0, y: 0 });
  const span = (values: number[]) => (values.length === 0 ? [0, 0] : [Math.min(...values), Math.max(...values)]) as [number, number];
  const [[west, east], [north, south]] = [span(centres.map(({ x }) => x)), span(centres.map(({ y }) => y))];
  const room = 12 * Math.sqrt(items.length);
  const scale = Math.min(1 / 30, (room * 1.4) / Math.max(1, east - west), room / Math.max(1, south - north));
  const spots = items.map(({ form }, nth) => ({
    x: ((centres[nth] as Point).x - (west + east) / 2) * scale,
    // It is seen from before and from above: further apart in depth, none stands behind another's name.
    z: ((centres[nth] as Point).y - (north + south) / 2) * scale * 1.35,
    radius: RADIUS[form],
  }));
  for (let turn = 0; turn < 80; turn++) {
    let isStill = true;
    for (let one = 0; one < spots.length; one++) for (let other = one + 1; other < spots.length; other++) {
      const [a, b] = [spots[one] as Place, spots[other] as Place];
      const [dx, dz] = [b.x - a.x, b.z - a.z];
      const apart = Math.hypot(dx, dz);
      const short = a.radius + b.radius + APART - apart;
      if (short <= 0) continue;
      isStill = false;
      // Two in one place go apart by their turn, not by chance.
      const [ux, uz] = apart > 0.01 ? [dx / apart, dz / apart] : [Math.cos(other * 2.4), Math.sin(other * 2.4)];
      a.x -= (ux * short) / 2;
      a.z -= (uz * short) / 2;
      b.x += (ux * short) / 2;
      b.z += (uz * short) / 2;
    }
    if (isStill) break;
  }
  const [[left, right], [back, front]] = [span(spots.flatMap(({ x, radius }) => [x - radius, x + radius])), span(spots.flatMap(({ z, radius }) => [z - radius, z + radius]))];
  const deep = front - back + (lights.length > 0 ? GATE + Math.ceil(lights.length / 2) * ROW : 0);
  // The middle of it all is the origin, in whole metres, so that what is built of blocks stands on them.
  const [midX, midZ] = [(left + right) / 2, back + deep / 2];
  const places = new Map<string, Place>(items.map(({ id }, nth) => {
    const { x, z, radius } = spots[nth] as Place;
    return [id, { x: Math.round(x - midX), z: Math.round(z - midZ), radius }];
  }));
  const gate = Math.round(front - midZ) + GATE;
  // The newest is nearest to the items, and they stand by turns on either side of the way.
  [...lights].reverse().forEach(({ id }, nth) => places.set(id, { x: nth % 2 === 0 ? -4 : 4, z: gate + Math.floor(nth / 2) * ROW, radius: RADIUS.light }));
  return { places, half: { x: Math.max(8, Math.ceil((right - left) / 2)), z: Math.max(8, Math.ceil(deep / 2)) }, gate };
}

/** One person in the world: which screen of theirs, what they are called, and where they stand. */
export interface Standing {
  screen: number;
  name: string;
  colour: string;
  x: number;
  z: number;
  /** Where they face. */
  to: { x: number; z: number };
}

/** Where each other person stands: by what they picked or point at, or else what they see the middle of. Whoever tells no place waits at the way in. */
export function people(others: readonly Here[], store: CanvasStore, survey: Survey, plan: Plan, name: (person: string) => string, colour: (nth: number) => string): Standing[] {
  const items = survey.landmarks.filter(({ at }) => at !== undefined);
  const nearest = (point: Point): string | undefined =>
    items.reduce<{ id?: string; far: number }>((best, { id, at }) => {
      const far = Math.hypot((at as Point).x - point.x, (at as Point).y - point.y);
      return far < best.far ? { id, far } : best;
    }, { far: Number.POSITIVE_INFINITY }).id;
  const taken = new Map<string, number>();
  return others.map(({ screen, person, now }, nth) => {
    const point = now.cursor && "board" in now.cursor ? now.cursor.board : undefined;
    const view = now.view && "board" in now.view ? now.view.board.center : undefined;
    const at = (point && nearest(point)) ?? standsAt(store, survey, now.picked?.[0] ?? now.moves?.node) ?? (view && nearest(view));
    const place = at === undefined ? undefined : plan.places.get(at);
    const before = taken.get(at ?? "") ?? 0;
    taken.set(at ?? "", before + 1);
    const called = { screen, name: name(person), colour: colour(nth) };
    if (!place) return { ...called, x: before * 1.8, z: plan.gate - 1, to: { x: 0, z: 0 } };
    // At its corner, where nobody hides what it says, and whoever comes after behind them.
    return { ...called, x: place.x + place.radius + 0.4, z: place.z + place.radius * 0.6 + before * 1.8, to: { x: place.x, z: place.z } };
  });
}
