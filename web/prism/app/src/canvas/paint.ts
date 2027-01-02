// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The board's first layer, painted on one 2D canvas: the grid, the plates of
// boxes and groups, shapes, connectors, ink and pictures, each at the
// rectangle its home resolved. Below a legible zoom a node is a proxy of
// itself. What is selected, the marquee, and where other people are lie
// over every layer, on a canvas of their own.

import { type Camera, LEGIBLE, type Size, meets } from "./camera.ts";
import type { Palette } from "./colours.ts";
import type { CanvasStore } from "./store.ts";
import type { Here, Hold, Kinds, NodeId, NodeView, Point, Placed } from "./types.ts";
import { kindOf, propsOf } from "./types.ts";

type Ink = CanvasRenderingContext2D;

export interface Painted {
  camera: Camera;
  size: Size;
  /** Device pixels to a CSS pixel, capped. */
  ratio: number;
  store: CanvasStore;
  palette: Palette;
  selected: readonly NodeId[];
  marquee: Placed | undefined;
  /** The other screens, and what each person is called. */
  others: readonly Here[];
  name(person: string): string;
  /** A picture that is ready to be drawn, by its node. */
  picture(node: NodeId): CanvasImageSource | undefined;
}

const GRID = 32;
export const FONT = "system-ui, sans-serif";
/** How wide the line of a stroke is that says nothing of it, as its home lays it out. */
export const STROKE_WIDTH = { pen: 2, marker: 5 };

/** Where a hold is on the board: the middle of the side it names, or of the node; inside a scene, the middle of the scene. */
export function holdPoint(store: CanvasStore, hold: Hold | undefined): Point | undefined {
  if (!hold) return undefined;
  let view = store.view(hold.node);
  while (view && !view.rect && view.inside !== undefined) view = store.view(view.inside);
  const rect = view && store.place(view.node);
  if (!rect) return undefined;
  const middle = { x: rect.x + rect.w / 2, y: rect.y + rect.h / 2 };
  if (view?.node !== hold.node) return middle;
  switch (hold.side) {
    case "top":
      return { x: middle.x, y: rect.y };
    case "bottom":
      return { x: middle.x, y: rect.y + rect.h };
    case "left":
      return { x: rect.x, y: middle.y };
    case "right":
      return { x: rect.x + rect.w, y: middle.y };
    default:
      return middle;
  }
}

/** The points a connector runs through, on the board. */
export function connectorPath(store: CanvasStore, connector: Kinds["connector"]): Point[] | undefined {
  const [from, to] = [holdPoint(store, connector.from), holdPoint(store, connector.to)];
  if (!from || !to) return undefined;
  if (connector.form !== "elbow") return [from, to];
  const middle = (from.x + to.x) / 2;
  return [from, { x: middle, y: from.y }, { x: middle, y: to.y }, to];
}

function outline(ink: Ink, form: Kinds["shape"]["form"], { x, y, w, h }: Placed): void {
  ink.beginPath();
  switch (form) {
    case "ellipse":
      ink.ellipse(x + w / 2, y + h / 2, w / 2, h / 2, 0, 0, Math.PI * 2);
      break;
    case "diamond":
      polygon(ink, [x + w / 2, y, x + w, y + h / 2, x + w / 2, y + h, x, y + h / 2]);
      break;
    case "triangle":
      polygon(ink, [x + w / 2, y, x + w, y + h, x, y + h]);
      break;
    case "hexagon":
      polygon(ink, [x + w / 4, y, x + (w * 3) / 4, y, x + w, y + h / 2, x + (w * 3) / 4, y + h, x + w / 4, y + h, x, y + h / 2]);
      break;
    case "slanted":
      polygon(ink, [x + w / 6, y, x + w, y, x + (w * 5) / 6, y + h, x, y + h]);
      break;
    case "cylinder": {
      const cap = Math.min(h / 4, 16);
      ink.ellipse(x + w / 2, y + cap, w / 2, cap, 0, Math.PI, 0);
      ink.lineTo(x + w, y + h - cap);
      ink.ellipse(x + w / 2, y + h - cap, w / 2, cap, 0, 0, Math.PI);
      ink.closePath();
      ink.moveTo(x + w, y + cap);
      ink.ellipse(x + w / 2, y + cap, w / 2, cap, 0, 0, Math.PI);
      break;
    }
    case "rounded":
      ink.roundRect(x, y, w, h, Math.min(16, w / 4, h / 4));
      break;
    default:
      ink.rect(x, y, w, h);
  }
}

function polygon(ink: Ink, corners: number[]): void {
  for (let at = 0; at < corners.length; at += 2) ink[at === 0 ? "moveTo" : "lineTo"](corners[at] as number, corners[at + 1] as number);
  ink.closePath();
}

/** Words in the middle of a rectangle, on as many lines as they need and it has room for. */
function words(ink: Ink, text: string, { x, y, w, h }: Placed, colour: string, size = 14): void {
  ink.font = `${size}px ${FONT}`;
  ink.fillStyle = colour;
  ink.textAlign = "center";
  ink.textBaseline = "middle";
  const lines: string[] = [];
  for (const piece of text.split("\n")) {
    let line = "";
    for (const word of piece.split(" ")) {
      const longer = line === "" ? word : `${line} ${word}`;
      if (line !== "" && ink.measureText(longer).width > w - 16) {
        lines.push(line);
        line = word;
      } else line = longer;
    }
    lines.push(line);
  }
  const high = size * 1.35;
  const shown = lines.slice(0, Math.max(1, Math.floor(h / high)));
  shown.forEach((line, nth) => ink.fillText(line, x + w / 2, y + h / 2 + (nth - (shown.length - 1) / 2) * high, w - 8));
}

function head(ink: Ink, from: Point, to: Point, size: number): void {
  const turn = Math.atan2(to.y - from.y, to.x - from.x);
  ink.beginPath();
  ink.moveTo(to.x, to.y);
  ink.lineTo(to.x - size * Math.cos(turn - 0.45), to.y - size * Math.sin(turn - 0.45));
  ink.lineTo(to.x - size * Math.cos(turn + 0.45), to.y - size * Math.sin(turn + 0.45));
  ink.closePath();
  ink.fill();
}

/** The board's own space on a canvas: a board unit is `zoom` pixels of the screen. */
function onBoard(ink: Ink, { camera, size, ratio }: Painted): void {
  ink.setTransform(ratio * camera.zoom, 0, 0, ratio * camera.zoom, ratio * (size.width / 2 - camera.x * camera.zoom), ratio * (size.height / 2 - camera.y * camera.zoom));
}

/** Paints the whole of the first layer. */
export function paint(ink: Ink, painted: Painted): void {
  const { camera, size, ratio } = painted;
  ink.setTransform(ratio, 0, 0, ratio, 0, 0);
  ink.clearRect(0, 0, size.width, size.height);
  grid(ink, painted);
  onBoard(ink, painted);
  inside(ink, painted, undefined, { x: 0, y: 0 }, camera.seen(size, 64));
}

/** Paints what lies over every layer: what is selected, the marquee, and where other people are. */
export function paintOver(ink: Ink, painted: Painted): void {
  const { camera, size, ratio, store, palette } = painted;
  ink.setTransform(ratio, 0, 0, ratio, 0, 0);
  ink.clearRect(0, 0, size.width, size.height);
  onBoard(ink, painted);
  for (const node of painted.selected) {
    const rect = store.place(node);
    if (!rect) continue;
    ink.strokeStyle = palette.theme("accent");
    ink.lineWidth = 2 / camera.zoom;
    ink.setLineDash([]);
    ink.strokeRect(rect.x - 3, rect.y - 3, rect.w + 6, rect.h + 6);
  }
  if (painted.marquee) {
    const { x, y, w, h } = painted.marquee;
    ink.fillStyle = `${palette.theme("accent")}22`;
    ink.strokeStyle = palette.theme("accent");
    ink.lineWidth = 1 / camera.zoom;
    ink.fillRect(x, y, w, h);
    ink.strokeRect(x, y, w, h);
  }
  others(ink, painted);
}

/** The board's ruling, as the theme has it. Coarser as it is seen from further off, so that it never crowds. */
function grid(ink: Ink, painted: Painted): void {
  const { camera, size, palette } = painted;
  let step = palette.grid === "dots" ? GRID : GRID * 4;
  while (step * camera.zoom < (palette.grid === "dots" ? 16 : 48)) step *= 4;
  const seen = camera.seen(size);
  const [left, top, right, bottom] = [Math.floor(seen.x / step), Math.floor(seen.y / step), Math.ceil((seen.x + seen.w) / step), Math.ceil((seen.y + seen.h) / step)];
  const at = (x: number, y: number) => camera.toScreen({ x: x * step, y: y * step }, size);
  const line = (from: Point, to: Point) => {
    // On the middle of a pixel, a line is one pixel wide.
    ink.moveTo(Math.round(from.x) + 0.5, Math.round(from.y) + 0.5);
    ink.lineTo(Math.round(to.x) + 0.5, Math.round(to.y) + 0.5);
  };
  ink.setLineDash([]);
  ink.fillStyle = ink.strokeStyle = palette.theme("grid");
  ink.lineWidth = 1;
  if (palette.grid === "dots") {
    for (let x = left; x <= right; x++) for (let y = top; y <= bottom; y++) {
      const dot = at(x, y);
      ink.fillRect(dot.x - 0.75, dot.y - 0.75, 1.5, 1.5);
    }
    return;
  }
  ink.beginPath();
  if (palette.grid === "chart") {
    // Meridians and parallels, with the sixteen winds from the middle of the board under them.
    ink.globalAlpha = 0.3;
    const middle = at(0, 0);
    const far = Math.hypot(size.width, size.height) + Math.hypot(middle.x, middle.y);
    for (let wind = 0; wind < 16; wind++) {
      if (wind % 4 === 0) continue;
      const turn = (wind * Math.PI) / 8;
      ink.moveTo(middle.x, middle.y);
      ink.lineTo(middle.x + far * Math.cos(turn), middle.y + far * Math.sin(turn));
    }
    ink.stroke();
    ink.globalAlpha = 0.5;
    ink.beginPath();
    for (let x = left; x <= right; x++) line({ ...at(x, 0), y: 0 }, { ...at(x, 0), y: size.height });
    for (let y = top; y <= bottom; y++) line({ ...at(0, y), x: 0 }, { ...at(0, y), x: size.width });
    ink.stroke();
    ink.globalAlpha = 1;
    // A cross where they meet, and a fourth of the way between, on the very pixels of the lines.
    for (let x = left; x <= right; x++) for (let y = top; y <= bottom; y++) {
      const meet = at(x, y);
      const mark = { x: Math.round(meet.x), y: Math.round(meet.y) };
      ink.fillRect(mark.x - 3, mark.y, 7, 1);
      ink.fillRect(mark.x, mark.y - 3, 1, 7);
      for (let part = 1; part < 4; part++) {
        ink.fillRect(Math.round(meet.x + (part * step * camera.zoom) / 4), mark.y - 1, 1, 3);
        ink.fillRect(mark.x - 1, Math.round(meet.y + (part * step * camera.zoom) / 4), 3, 1);
      }
    }
    return;
  }
  // Mats and paving are both laid in courses, each half a length on from the one above. A mat is two by one, bound along its long sides.
  const long = 2;
  for (let y = top; y <= bottom; y++) {
    line({ ...at(0, y), x: 0 }, { ...at(0, y), x: size.width });
    if (palette.grid === "mats") {
      const bound = at(0, y).y + 4;
      line({ x: 0, y: bound }, { x: size.width, y: bound });
    }
    const shift = Math.abs(y) % 2;
    for (let x = Math.floor(left / long) * long + shift; x <= right; x += long) line(at(x, y), at(x, y + 1));
  }
  ink.stroke();
  if (palette.grid !== "paving") return;
  for (let y = top; y <= bottom; y++) for (let x = Math.floor(left / long) * long + (Math.abs(y) % 2); x <= right; x += long) {
    const joint = at(x, y);
    ink.fillRect(joint.x - 1, joint.y - 1, 3, 3);
  }
}

/** The plate of a box, framed as the theme frames one. */
function plate(ink: Ink, { palette }: Painted, { x, y, w, h }: Placed): void {
  const { frame } = palette;
  const round = frame === "plain" ? 10 : frame === "double" ? 4 : 2;
  ink.fillStyle = palette.theme("raised");
  ink.strokeStyle = palette.theme("line");
  ink.beginPath();
  ink.roundRect(x, y, w, h, round);
  ink.fill();
  ink.stroke();
  if (frame === "plain" || w < 48 || h < 48) return;
  if (frame === "double") {
    ink.globalAlpha = 0.6;
    ink.beginPath();
    for (const across of [y + 5, y + h - 5]) {
      ink.moveTo(x, across);
      ink.lineTo(x + w, across);
    }
    for (const down of [x + 5, x + w - 5]) {
      ink.moveTo(down, y);
      ink.lineTo(down, y + h);
    }
    ink.stroke();
    ink.globalAlpha = 1;
    ink.fillStyle = palette.theme("line");
    for (const cx of [x + 5, x + w - 5]) for (const cy of [y + 5, y + h - 5]) {
      ink.beginPath();
      ink.arc(cx, cy, 2.2, 0, Math.PI * 2);
      ink.fill();
    }
  } else if (frame === "scroll") {
    // The rods a scroll is wound on stand out a little on either side.
    ink.fillStyle = palette.theme("green");
    for (const rod of [y - 2, y + h - 3]) {
      ink.beginPath();
      ink.roundRect(x - 5, rod, w + 10, 5, 2.5);
      ink.fill();
    }
  } else {
    ink.globalAlpha = 0.45;
    ink.strokeRect(x + 5, y + 5, w - 10, h - 10);
    ink.globalAlpha = 1;
  }
}

/** Paints what a container holds, a container before what is in it, each where its rectangle puts it. */
function inside(ink: Ink, painted: Painted, container: NodeId | undefined, origin: Point, seen: Placed): void {
  for (const view of painted.store.inside(container)) {
    if (view.hidden || kindOf(view) === "connector") continue;
    if (!view.rect) continue;
    const rect = { x: origin.x + view.rect.x, y: origin.y + view.rect.y, w: view.rect.w, h: view.rect.h };
    if (!meets(rect, seen) && kindOf(view) !== "group") continue;
    if (painted.camera.zoom < LEGIBLE) proxy(ink, painted, view, rect);
    else one(ink, painted, view, rect);
    const kind = kindOf(view);
    if (kind !== "box" && kind !== "group") continue;
    ink.save();
    if (kind === "box") {
      ink.beginPath();
      ink.rect(rect.x, rect.y, rect.w, rect.h);
      ink.clip();
    }
    inside(ink, painted, view.node, rect, seen);
    ink.restore();
  }
  // A connector is laid last, over what it joins.
  for (const view of painted.store.inside(container)) if (!view.hidden && kindOf(view) === "connector") connector(ink, painted, propsOf(view, "connector") ?? {});
}

function proxy(ink: Ink, { palette, camera }: Painted, view: NodeView, rect: Placed): void {
  const kind = kindOf(view);
  const fill = kind === "note" ? palette.of(propsOf(view, "note")?.fill, "yellow") : kind === "shape" ? palette.of(propsOf(view, "shape")?.fill, "raised") : palette.theme("raised");
  ink.fillStyle = fill;
  ink.strokeStyle = palette.theme("line");
  ink.lineWidth = 1 / camera.zoom;
  ink.setLineDash([]);
  ink.beginPath();
  ink.roundRect(rect.x, rect.y, rect.w, rect.h, 6);
  ink.fill();
  ink.stroke();
  if (rect.w * camera.zoom >= 48) words(ink, view.name ?? kind, rect, palette.on(fill, "quiet"), Math.min(rect.h / 2, 12 / camera.zoom));
}

function one(ink: Ink, painted: Painted, view: NodeView, rect: Placed): void {
  const { palette, camera } = painted;
  ink.setLineDash([]);
  ink.lineWidth = 1;
  switch (kindOf(view)) {
    case "box": {
      const box = propsOf(view, "box") ?? {};
      plate(ink, painted, rect);
      if (box.tone && box.tone !== "plain") {
        ink.fillStyle = palette.tone(box.tone);
        ink.beginPath();
        ink.roundRect(rect.x, rect.y, 4, rect.h, palette.frame === "plain" ? [10, 0, 0, 10] : 0);
        ink.fill();
      }
      return;
    }
    case "group": {
      const group = propsOf(view, "group") ?? {};
      ink.beginPath();
      ink.roundRect(rect.x, rect.y, rect.w, rect.h, 10);
      if (group.fill !== undefined) {
        ink.fillStyle = `${palette.of(group.fill, "raised")}66`;
        ink.fill();
      }
      ink.strokeStyle = palette.theme("line");
      ink.setLineDash([6, 6]);
      ink.stroke();
      return;
    }
    case "shape": {
      const shape = propsOf(view, "shape") ?? {};
      const fill = palette.of(shape.fill, "raised");
      outline(ink, shape.form, rect);
      ink.fillStyle = fill;
      ink.fill();
      ink.strokeStyle = palette.of(shape.line, "ink");
      ink.lineWidth = shape.width ?? 2;
      if (shape.dashed) ink.setLineDash([8, 6]);
      ink.stroke();
      if (shape.text) words(ink, shape.text, rect, palette.on(fill));
      return;
    }
    case "stroke": {
      const stroke = propsOf(view, "stroke") ?? {};
      const points = stroke.points ?? [];
      if (points.length < 2) return;
      ink.beginPath();
      for (let at = 0; at + 1 < points.length; at += 2) ink[at === 0 ? "moveTo" : "lineTo"](rect.x + (points[at] as number), rect.y + (points[at + 1] as number));
      if (points.length === 2) ink.lineTo(rect.x + (points[0] as number) + 0.01, rect.y + (points[1] as number));
      ink.strokeStyle = palette.of(stroke.line, "ink");
      ink.lineWidth = stroke.width ?? STROKE_WIDTH[stroke.pen ?? "pen"];
      ink.lineCap = "round";
      ink.lineJoin = "round";
      ink.stroke();
      return;
    }
    case "image": {
      const picture = painted.picture(view.node);
      if (picture) return ink.drawImage(picture, rect.x, rect.y, rect.w, rect.h);
      ink.fillStyle = palette.theme("ground");
      ink.strokeStyle = palette.theme("line");
      ink.fillRect(rect.x, rect.y, rect.w, rect.h);
      ink.strokeRect(rect.x, rect.y, rect.w, rect.h);
      return;
    }
    case "scene": {
      // The scene is drawn by the layer beneath this one: what was painted where it stands is taken away, and what is painted after lies over it.
      ink.clearRect(rect.x, rect.y, rect.w, rect.h);
      ink.beginPath();
      ink.rect(rect.x, rect.y, rect.w, rect.h);
      ink.strokeStyle = palette.theme("line");
      ink.lineWidth = 1 / camera.zoom;
      ink.stroke();
      return;
    }
  }
}

function connector(ink: Ink, { store, palette }: Painted, joined: Kinds["connector"]): void {
  const path = connectorPath(store, joined);
  if (!path) return;
  const [first, second] = [path[0] as Point, path[1] as Point];
  const [last, before] = [path.at(-1) as Point, path.at(-2) as Point];
  const colour = palette.of(joined.line, "ink");
  ink.strokeStyle = colour;
  ink.fillStyle = colour;
  ink.lineWidth = joined.width ?? 2;
  ink.setLineDash(joined.dashed ? [8, 6] : []);
  ink.beginPath();
  ink.moveTo(first.x, first.y);
  if (joined.form === "curve") {
    const bend = (last.x - first.x) / 2;
    ink.bezierCurveTo(first.x + bend, first.y, last.x - bend, last.y, last.x, last.y);
  } else for (const point of path.slice(1)) ink.lineTo(point.x, point.y);
  ink.stroke();
  ink.setLineDash([]);
  const heads = joined.heads ?? "end";
  const size = 8 + (joined.width ?? 2) * 2;
  if (heads === "end" || heads === "both") head(ink, joined.form === "curve" ? { x: last.x - 1, y: last.y } : before, last, size);
  if (heads === "both") head(ink, joined.form === "curve" ? { x: first.x + 1, y: first.y } : second, first, size);
  if (joined.label) {
    const middle = { x: (first.x + last.x) / 2, y: (first.y + last.y) / 2 };
    ink.font = `13px ${FONT}`;
    // The plate is as wide as the words and their margins: they stand on one line.
    const wide = ink.measureText(joined.label).width + 24;
    ink.fillStyle = palette.theme("ground");
    ink.fillRect(middle.x - wide / 2, middle.y - 11, wide, 22);
    words(ink, joined.label, { x: middle.x - wide / 2, y: middle.y - 11, w: wide, h: 22 }, palette.theme("ink"), 13);
  }
}

/** Where other people are: what each holds before letting go, what each picked, and each one's cursor with their name. */
function others(ink: Ink, { camera, size, ratio, store, palette, others, name }: Painted): void {
  const shown = others.filter(({ now }) => now.cursor || now.picked || now.drags);
  for (const [nth, { now }] of shown.entries()) {
    const colour = palette.person(nth);
    ink.strokeStyle = colour;
    ink.lineWidth = 2 / camera.zoom;
    ink.setLineDash([]);
    for (const node of now.picked ?? []) {
      // A reference to a node the document does not hold is ignored.
      const rect = store.place(node);
      if (rect) ink.strokeRect(rect.x - 5, rect.y - 5, rect.w + 10, rect.h + 10);
    }
    ink.setLineDash([4 / camera.zoom, 4 / camera.zoom]);
    for (const { node, rect } of now.drags ?? []) {
      const placed = store.place(node);
      const within = store.view(node)?.rect;
      // What is held is drawn where it is held, at the size it has where that says none.
      if (rect && placed && within) ink.strokeRect(placed.x - within.x + (rect.x ?? within.x), placed.y - within.y + (rect.y ?? within.y), rect.w ?? within.w, rect.h ?? within.h);
    }
  }
  ink.setTransform(ratio, 0, 0, ratio, 0, 0);
  ink.setLineDash([]);
  for (const [nth, { person, now }] of shown.entries()) {
    if (!now.cursor || !("board" in now.cursor)) continue;
    const at = camera.toScreen(now.cursor.board, size);
    const colour = palette.person(nth);
    ink.fillStyle = colour;
    ink.beginPath();
    polygon(ink, [at.x, at.y, at.x + 4, at.y + 15, at.x + 8, at.y + 10, at.x + 14, at.y + 9]);
    ink.fill();
    const called = name(person);
    ink.font = `12px ${FONT}`;
    const wide = ink.measureText(called).width + 10;
    ink.beginPath();
    ink.roundRect(at.x + 12, at.y + 14, wide, 18, 6);
    ink.fill();
    ink.fillStyle = palette.on(colour);
    ink.textAlign = "left";
    ink.textBaseline = "middle";
    ink.fillText(called, at.x + 17, at.y + 23);
  }
}

/** How near a point is to a line through `path`, in board units. */
export function nearPath(path: readonly Point[], point: Point): number {
  let least = Number.POSITIVE_INFINITY;
  for (let at = 0; at + 1 < path.length; at++) {
    const [from, to] = [path[at] as Point, path[at + 1] as Point];
    const [dx, dy] = [to.x - from.x, to.y - from.y];
    const along = Math.max(0, Math.min(1, ((point.x - from.x) * dx + (point.y - from.y) * dy) / (dx * dx + dy * dy || 1)));
    least = Math.min(least, Math.hypot(point.x - (from.x + along * dx), point.y - (from.y + along * dy)));
  }
  return least;
}
