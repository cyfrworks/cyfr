// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The drawings that the faces of a crew are put together from, as the build
// hands them to the application (`app/src/faces.ts`). They are those of the
// scroll that every athanor begins with, and are read there: its
// `skills/avatars/SKILL.md` says how a part is drawn, and `set.json` how the
// parts fit.
//
// What is handed over is written anew from what was read, and holds shapes in
// plain colours and nothing else: a drawing with anything more in it fails the
// build. Each stands there as it looks small, in a line of text, and as it
// looks large, in a row of its own.

import { readFile, readdir } from "node:fs/promises";

const SCROLL = new URL("../../seed/entries/local/s/cyfr/", import.meta.url);

/** The size in pixels that each look is drawn for. */
const SIZES = [28, 48];

const SHAPES = new Set(["g", "path", "circle", "ellipse", "rect"]);
const COLOURED = new Set(["fill", "stroke"]);
const PLAIN = new Set(["cx", "cy", "d", "fill-opacity", "height", "r", "rx", "ry", "stroke-linecap", "stroke-linejoin", "stroke-opacity", "stroke-width", "transform", "width", "x", "y"]);
/** What says how a shape is drawn, and is no part of it. */
const ASIDE = new Set(["data-from", "data-below", "data-layer"]);
/** What the `svg` itself says beside the paint of all that is in it. */
const HEAD = new Map([["xmlns", /^http:\/\/www\.w3\.org\/2000\/svg$/], ["viewBox", /^0 0 512 512$/], ["data-place", /^canvas$/], ["data-main", /^#[0-9a-f]{6}$/], ["data-accent", /^#[0-9a-f]{6}$/]]);

/** A colour is written as one, or by its name with the one it has where nobody chose another. */
const COLOUR = /^(?:none|#[0-9a-f]{6}|var\(--(?:main|accent|glow|glow-core|fur|line|snout|ear|shade), #[0-9a-f]{6}\))$/;
const VALUE = /^[A-Za-z0-9 .,()+-]+$/;

/** The shapes that `text`, the drawing `file`, holds, under the paint that its `svg` gives them all. */
export function read(text, file) {
  const wrong = (what) => new Error(`${file} ${what}`);
  const open = [{ tag: undefined, children: [] }];
  let at = 0;
  for (const { 0: whole, 1: closes, 2: tag, 3: says, 4: ended, index } of text.matchAll(/<(\/?)([^\s<>/]+)([^<>]*?)(\/?)>/g)) {
    if (text.slice(at, index).trim() !== "") throw wrong("holds text");
    at = index + whole.length;
    const within = open.at(-1);
    if (closes) {
      if (within.tag !== tag) throw wrong(`closes ${tag}, which is not open`);
      open.pop();
      continue;
    }
    const isHead = open.length === 1;
    if (isHead ? tag !== "svg" || within.children.length > 0 : !SHAPES.has(tag)) throw wrong(`holds ${tag}`);
    const shape = { tag, attributes: [], aside: {}, children: [] };
    const left = says.replace(/\s([A-Za-z-]+)="([^"]*)"/g, (_, name, value) => {
      if (isHead && HEAD.has(name)) {
        if (!HEAD.get(name).test(value)) throw wrong(`says ${name} is ${value}`);
        shape.aside[name] = value;
      } else if (!isHead && ASIDE.has(name)) shape.aside[name] = value;
      else if (COLOURED.has(name) ? COLOUR.test(value) : PLAIN.has(name) && VALUE.test(value)) shape.attributes.push([name, value]);
      else throw wrong(`says ${name} is ${value}`);
      return "";
    });
    if (left.trim() !== "") throw wrong(`holds ${left.trim()}`);
    within.children.push(shape);
    if (!ended) open.push(shape);
  }
  const [svg] = open[0].children;
  if (open.length > 1 || !svg || text.slice(at).trim() !== "") throw wrong("is no whole drawing");
  return svg;
}

/** `shape` as text, as it looks at `size`. A group with nothing in it then is nothing. */
function written({ tag, attributes, aside, children }, size) {
  if (size < Number(aside["data-from"] ?? 0) || size >= Number(aside["data-below"] ?? Infinity)) return "";
  const says = attributes.map(([name, value]) => ` ${name}="${value}"`).join("");
  if (tag !== "g") return `<${tag}${says}/>`;
  const inside = children.map((child) => written(child, size)).join("");
  return inside && `<g${says}>${inside}</g>`;
}

/** What of a drawing stands behind the whole character, and what before what was drawn until then. */
const layers = (svg, size) =>
  [true, false].map((isBehind) => written({ ...svg, tag: "g", children: svg.children.filter(({ aside }) => (aside["data-layer"] === "behind") === isBehind) }, size));

/** `colour` mixed with white, so that `share` of it is left. */
const paler = (colour, share) => `#${[1, 3, 5].map((at) => Math.round(parseInt(colour.slice(at, at + 2), 16) * share + 255 * (1 - share)).toString(16).padStart(2, "0")).join("")}`;

/**
 * All that a face is put together from: the size of what it is drawn on, the colours of a character with what each is
 * called, the lights and the colours a part's own two are chosen from, and for each slot, from the back to the front, its
 * parts by their names, each with the two colours of its own that it has.
 */
export async function drawings(scroll = SCROLL) {
  const [version, ...others] = await readdir(scroll);
  if (version === undefined || others.length > 0) throw new Error(`${scroll.pathname} holds ${others.length + (version === undefined ? 0 : 1)} versions, and the faces are drawn from one`);
  const folder = new URL(`${version}/skills/avatars/`, scroll);
  const { canvas, slots, palette, arcane, swatches } = JSON.parse(await readFile(new URL("set.json", folder), "utf8"));
  // A colour of the set is six hexadecimal digits and nothing else: it is written into every picture as it stands here. Each is chosen by its name.
  for (const colour of [...swatches, ...arcane.swatches].map(({ colour }) => colour).concat(palette.choices.flatMap(({ colours }) => Object.values(colours)))) {
    if (typeof colour !== "string" || !/^#[0-9a-f]{6}$/.test(colour)) throw new Error(`set.json says a colour is ${JSON.stringify(colour)}`);
  }
  for (const { name, title } of [...palette.choices, ...swatches, ...arcane.swatches, ...slots.map(({ slot, title }) => ({ name: slot, title }))]) {
    if (typeof name !== "string" || !/^[a-z0-9-]{1,64}$/.test(name)) throw new Error(`set.json calls something ${JSON.stringify(name)}`);
    if (typeof title !== "string" || !/^[A-Za-z][A-Za-z ]{0,31}$/.test(title)) throw new Error(`set.json titles ${name} ${JSON.stringify(title)}`);
  }
  const named = (all) => all.map(({ name, title, colour }) => [name, title, colour]);
  const [{ colour: glow }] = arcane.swatches;
  return {
    canvas,
    colours: palette.choices.map(({ colours }) => ({ ...colours, glow, "glow-core": paler(glow, 0.35) })),
    furs: palette.choices.map(({ name, title }) => [name, title]),
    glows: named(arcane.swatches),
    swatches: named(swatches),
    slots: await Promise.all(slots.map(async ({ slot, title, always, view }) => {
      const names = (await readdir(new URL(`${slot}/`, folder))).sort();
      const parts = await Promise.all(names.map(async (name) => {
        const svg = read(await readFile(new URL(`${slot}/${name}`, folder), "utf8"), `${slot}/${name}`);
        const tones = Object.fromEntries(["main", "accent"].flatMap((tone) => (svg.aside[`data-${tone}`] ? [[tone, svg.aside[`data-${tone}`]]] : [])));
        return [name.replace(/\.svg$/, ""), ...SIZES.map((size) => layers(svg, size)), tones];
      }));
      return { slot, title, always, view, parts };
    })),
  };
}
