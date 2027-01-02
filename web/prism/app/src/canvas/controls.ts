// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The board's second layer: each structured kind of the closed catalog as
// real elements, so that selecting, copying, typing and assistive technology
// work as they do anywhere. A control names no function, operation or
// address: using one says what its person did, and nothing else. Who drew a
// node and who sees it stand in a strip outside what the node itself says.

import { type Tiles, tileView } from "../tiles.ts";
import { type Child, button, el } from "../dom.ts";
import { type Asks, drawn } from "../markdown.ts";
import { when } from "../parts.ts";
import { common, leftOf, onScreen } from "./camera.ts";
import type { Palette } from "./colours.ts";
import { FONT } from "./paint.ts";
import { pointing } from "./pick.ts";
import { type Ledger, surfaced, unsurfaced } from "./preflight.ts";
import { type CanvasStore, type Outcome, type Seen, labelOf } from "./store.ts";
import type { Acted, Did, FormField, KindName, Kinds, NodeId, NodeView, Param, Placed, Pointing, Revision, Unit, Value } from "./types.ts";
import { ACTED, kindOf, propsOf } from "./types.ts";
import { quoted } from "../../../shared/src/names.ts";

/** What the second layer is drawn with. */
export interface Drawing {
  store: CanvasStore;
  /** The thread's own tiles: a node that shows one draws it as the thread does. */
  tiles: Tiles;
  palette: Palette;
  /** Counts the surface of each chart. */
  ledger: Ledger;
  /** What a person is called. */
  name(person: string): string;
  /** Whether this is a shared thread: a press there starts nobody's Aqua. */
  shared: boolean;
  /** Who sees what is here: everyone seated in a shared thread, or the person and their Aqua. */
  audience: string;
  asks: Asks;
  /** Opens the composer on a message to the person's own Aqua, aside the thread, with this pointing. Nothing is sent by it. */
  askAqua(pointing: Pointing): void;
  /** Opens a tile of the thread whole, over the board: what its node leaves room for may be less than the tile says. */
  showTile(tile: string): void;
  /** Shows everyone who used a control. */
  showActs(node: NodeId): void;
  /** What was last done with a control, once it was read of the home, or that it could not be read: a node says only how many used it, and at which revision last. */
  lastAct(view: NodeView): Acted | "unread" | undefined;
  /** Reads anew what was last done with a control. */
  readLastAct(node: NodeId): void;
  /** Picks a node out, and a row of it. */
  select(node: NodeId, row?: string): void;
  /** A slider is held at `value`, or let go. */
  moving(node: NodeId, value: number | undefined): void;
  /** Takes a node off the canvas. */
  remove(node: NodeId): void;
  /** Fills the stage with a scene, or gives it back. */
  inspect(node: NodeId): void;
  /** What became of the last use of a control is said beside it, wherever it is drawn by then. */
  said(node: NodeId, made: Revision, says: string): void;
  /** What is said beside a control now. */
  saying(node: NodeId, made: Revision): string;
}

/** A node on the second layer. */
export interface Mounted {
  element: HTMLElement;
  /** What the node itself says: of a scene, where it is drawn. */
  body: HTMLElement;
  /** Where what the node holds goes. */
  inside: HTMLElement;
  /** Where what became of its last use is said. */
  status: HTMLElement;
  /** An input method is composing in it: it is not drawn anew under the caret. */
  composing(): boolean;
  /** Says anew who drew it, who sees it and who used it last, in the strip, and who put the tile there that it shows. All else the node itself says stays as it is, under whatever caret is in it. */
  attributed(): void;
  /** Says where someone else holds a slider, before they let go. */
  remote?(says: string): void;
  /** The drawing of a chart, which is there only while it is on the screen. */
  plot?: Plot;
  /** It is drawn no more: the surface of a chart, and what a box hears of the home, are let go of. */
  end?(): void;
}

/** What a chart is drawn on. */
export interface Plot {
  /** Draws what is within `screen` of it, at `ratio` pixels to one of the screen's, or lets go of its surface where nothing is. */
  draw(screen: Placed, ratio: number): void;
}

/** The kinds that are elements. The others are painted. */
export const ELEMENTS: readonly KindName[] = ["box", "table", "form", "chart", "inspector", "slider", "toggle", "button", "markdown", "note", "annotation", "group", "scene"];

/** A figure as it is read: `value` with `decimals` of its digits behind the point, and what it is a figure of. */
export const figure = (value: number, decimals = 0, unit?: string): string => `${(value / 10 ** decimals).toFixed(decimals)}${unit ? ` ${unit}` : ""}`;
const UNITS: Record<Unit, string> = { none: "", um: "µm", mm: "mm", cm: "cm", m: "m", inch: "in", deg: "°", percent: "%", count: "" };
/** A unit of the catalog's as it is read beside a figure. */
export const unitOf = (unit: Unit | undefined): string => (unit === undefined ? "" : UNITS[unit]);

const KIND: Record<KindName, string> = {
  box: "Box",
  table: "Table",
  form: "Form",
  chart: "Chart",
  inspector: "Inspector",
  slider: "Slider",
  toggle: "Toggle",
  button: "Button",
  markdown: "Text",
  group: "Group",
  shape: "Shape",
  note: "Note",
  connector: "Connector",
  stroke: "Ink",
  image: "Picture",
  annotation: "Annotation",
  scene: "3D scene",
  solid: "Solid",
  voxels: "Blocks",
  model: "Model",
  light: "Light",
  camera: "Camera",
  measure: "Measure",
};

/** What a node is called by what whoever drew it wrote, where they wrote anything. */
function named(view: NodeView): string | undefined {
  const kind = kindOf(view);
  const props = view.is[kind as keyof typeof view.is] as { title?: string; label?: string; says?: string; text?: string } | undefined;
  // Plain words a node shows are its name where it has none: the first line of them, cut short.
  const shown = kind === "note" || kind === "shape" || kind === "annotation" ? props?.text?.split("\n")[0]?.slice(0, 40) : undefined;
  return view.name ?? props?.title ?? props?.label ?? props?.says ?? (shown || undefined);
}
/** What a node is called by itself, in a row or a heading: by its kind where it has no name of its own. */
export const called = (view: NodeView): string => named(view) ?? kindName(view);
/** What a node is called among other words: what somebody wrote is taken for none of them. */
export function calledAmong(view: NodeView): string {
  const own = named(view);
  return own === undefined ? kindName(view) : quoted(own);
}
export const kindName = (view: NodeView): string => KIND[kindOf(view)];

/** What a person did with a control, in a word. */
const did = (act: Did): string => ("pressed" in act ? "pressed this" : "moved" in act ? "moved this" : "switched" in act ? (act.switched ? "switched this on" : "switched this off") : "sent this");

/** Who drew a node and who sees it; of a control, who used it last and when; in a shared thread, the offer to ask one's own Aqua about it. */
function strip(view: NodeView, drawing: Drawing): HTMLElement {
  const { name, shared, audience, store } = drawing;
  const kind = kindOf(view);
  const author = view.by.through === "aqua" ? (name(view.by.person) === "You" ? "your Aqua" : `${name(view.by.person)}’s Aqua`) : name(view.by.person);
  const parts: Child[] = [el("div", { class: "cv-by" }, `Drawn by ${author}`), el("div", { class: "cv-seen" }, kind === "form" ? `Sent as you · seen by ${audience} · not for secrets` : `Seen by ${audience}`)];
  const { acted } = view;
  if ((ACTED as readonly string[]).includes(kind)) {
    // Who used it last, what they did and when, and how many did: everyone of them is one press away.
    const last = acted && drawing.lastAct(view);
    const many = acted?.people === 1 ? "used by 1 person" : `used by ${acted?.people} people`;
    const unread = last === "unread";
    if (acted) parts.push(el("div", { class: "cv-acted" }, last && !unread ? `${name(last.person)} ${did(last.did)} · ${when(last.at)} · ${many}` : `U${many.slice(1)}`), unread && el("div", { class: "cv-unread" }, "Who used it last couldn’t be read."), unread && button("Try again", () => drawing.readLastAct(view.node), { class: "cv-all", "aria-label": `Read again who last used ${called(view)}` }), button("All", () => drawing.showActs(view.node), { class: "cv-all", "aria-label": `Everyone who used ${called(view)}` }));
    if (shared) parts.push(button("Ask my Aqua", () => drawing.askAqua(pointing(store.revision, [view.node])), { class: "cv-ask", title: "Ask your own Aqua about this, outside the thread" }));
  }
  // The way to all of a tile of the thread stands in the strip, which nothing clips, however long the tile is.
  const shows = propsOf(view, "box")?.shows;
  if (shows !== undefined) parts.push(button("Open in full", () => drawing.showTile(shows), { class: "cv-all", "aria-label": `Open the tile ${calledAmong(view)} shows, to read and answer it` }));
  if (kind === "scene") parts.push(button("Inspect", () => drawing.inspect(view.node), { class: "cv-inspect-on", "aria-label": `Look at ${calledAmong(view)} on the whole stage` }));
  if (!view.locked) parts.push(button("Remove", () => drawing.remove(view.node), { class: "cv-remove", "aria-label": `Remove ${called(view)}`, title: "Undo brings it back" }));
  return el("div", { class: `cv-strip${acted || kind === "form" || shows !== undefined ? " cv-told" : ""}` }, ...parts);
}

/** The control a person has in front of them, as an act names it. */
const seenOf = (view: NodeView): Seen => ({ made: view.made, face: view.face });

/** What a control says once it was used: it never looks dead. */
function outcome(view: NodeView, drawing: Drawing, tells: boolean): (came: Outcome) => void {
  return (came) => came === "over" || drawing.said(view.node, view.made, came === "acted" ? (drawing.shared ? "Saved for everyone. No Aqua was told." : tells ? "Told your Aqua." : "Saved.") : came === "changed" ? "This changed while you looked at it. Read it again, then press." : "");
}

/** What a person's Aqua is called beside what it put somewhere. */
export const aquaOf = (drawing: Pick<Drawing, "name">, person: string): string => (drawing.name(person) === "You" ? "Your Aqua" : `${drawing.name(person)}’s Aqua`);

/** A box of the canvas, and the tile of the thread it shows: that one is the thread's, read here and opened whole to be answered. */
function drawBox(box: Kinds["box"], drawing: Drawing): { content: Child[]; named?: () => void; end?: () => void } {
  const { shows } = box;
  const shown = shows === undefined ? undefined : tileView(drawing.tiles, shows, { aqua: (person) => aquaOf(drawing, person), brief: true });
  return {
    content: [box.title !== undefined && el("h3", {}, box.title), box.text !== undefined && el("p", { class: "cv-text" }, box.text), shown?.element],
    ...(shown?.end ? { named: shown.named, end: shown.end } : {}),
  };
}

function drawTable(view: NodeView, table: Kinds["table"], drawing: Drawing): Child[] {
  const columns = table.columns ?? [];
  const sorted = [...(table.rows ?? [])];
  // A row's cells stand in the order of the columns. The column the table is sorted by is one it has.
  const by = columns.findIndex(({ key }) => key === table.sort_by);
  if (by >= 0) {
    const figures = columns[by]?.holds === "figure";
    sorted.sort((one, other) => {
      const [a, b] = [one.cells?.[by] ?? "", other.cells?.[by] ?? ""];
      const [x, y] = [Number(a), Number(b)];
      return (figures && a !== "" && b !== "" && Number.isFinite(x) && Number.isFinite(y) ? x - y : a.localeCompare(b)) * (table.falling ? -1 : 1);
    });
  }
  const rows = sorted.map((row) => {
    const made = el("tr", { tabindex: "0", "data-key": row.key }, ...columns.map((column, nth) => el("td", { class: column.holds === "figure" ? "cv-figure" : undefined }, row.cells?.[nth] ?? "")));
    const pick = () => drawing.select(view.node, row.key);
    made.addEventListener("click", pick);
    made.addEventListener("keydown", (event) => event.key === "Enter" && pick());
    return made;
  });
  return [el("table", {}, el("thead", {}, el("tr", {}, ...columns.map((column) => el("th", { scope: "col", "aria-sort": column.key === table.sort_by ? (table.falling ? "descending" : "ascending") : undefined }, column.label ?? column.key)))), el("tbody", {}, ...rows))];
}

function drawField(view: NodeView, field: FormField, value: Value | undefined, drawing: Drawing): HTMLElement {
  const { store } = drawing;
  // What is typed here is typed into this form as it was drawn, whatever stands under its name by then.
  const among = field.choices ?? [];
  const fill = (to: Value | undefined) => store.fill(view.node, seenOf(view), field.key, to, among);
  const label = `${labelOf(field)}${field.needed ? " (needed)" : ""}`;
  // A question that does not say what it asks for takes no answer.
  if (field.asks === undefined) return el("p", { class: "cv-field quiet" }, label);
  if (field.asks === "one" || field.asks === "many") {
    // A choice is answered by its place among the others, as the form lists them.
    const picked = new Set(value && "picked" in value ? value.picked : []);
    const choices = among.map((choice, at) => {
      const box = el("input", { type: field.asks === "one" ? "radio" : "checkbox", name: `${view.node}.${field.key}`, "data-key": `${field.key}.${at}` });
      box.checked = picked.has(at);
      box.addEventListener("change", () => {
        if (field.asks === "one") picked.clear();
        if (box.checked) picked.add(at);
        else picked.delete(at);
        fill(picked.size > 0 ? { picked: [...picked].sort((one, other) => one - other) } : undefined);
      });
      return el("label", { class: "cv-choice" }, box, choice);
    });
    return el("fieldset", { class: "cv-field" }, el("legend", {}, label), ...choices);
  }
  if (field.asks === "yes_or_no") {
    // Two choices, and neither chosen until its person does: a box that is not ticked would say No and nothing alike.
    const choices = ([["Yes", true], ["No", false]] as const).map(([word, yes]) => {
      const box = el("input", { type: "radio", name: `${view.node}.${field.key}`, "data-key": `${field.key}.${yes ? "yes" : "no"}` });
      box.checked = value !== undefined && "yes" in value && value.yes === yes;
      box.addEventListener("change", () => void (box.checked && fill({ yes })));
      return el("label", { class: "cv-choice" }, box, word);
    });
    return el("fieldset", { class: "cv-field" }, el("legend", {}, label), ...choices);
  }
  const input = el("input", { type: field.asks === "date" ? "date" : "text", inputmode: field.asks === "figure" ? "decimal" : undefined, autocomplete: "off", "data-key": field.key });
  input.value = value !== undefined && "words" in value ? value.words : "";
  input.addEventListener("input", () => fill(input.value === "" ? undefined : { words: input.value }));
  return el("label", { class: "cv-field" }, el("span", {}, label), input);
}

function drawForm(view: NodeView, form: Kinds["form"], drawing: Drawing): Child[] {
  const { store } = drawing;
  const draft = store.draft(view.node);
  const told = outcome(view, drawing, true);
  const send = button(form.send ?? "Send", async () => told(await store.send(view.node, seenOf(view))), { class: "send" });
  send.disabled = draft?.sending === true;
  const earlier = draft?.earlier
    ? el(
        "div",
        { class: "cv-earlier", role: "status" },
        el("p", {}, "This form changed while you were filling it in. Read your answers over, then send."),
        draft.unsent.length > 0 && el("p", {}, "Not sent, because these questions are gone:"),
        draft.unsent.length > 0 && el("ul", {}, ...draft.unsent.map(({ label, says }) => el("li", {}, `${label}: ${says}`))),
        button("Got it", () => store.dismiss(view.node)),
      )
    : false;
  return [form.title !== undefined && el("h3", {}, form.title), earlier, ...(form.fields ?? []).map((field) => drawField(view, field, draft?.values.get(field.key), drawing)), el("p", { class: "trouble", role: "alert" }, draft?.trouble ?? ""), send];
}

/** The model's parameter a control moves, where it moves one. */
const moved = (store: CanvasStore, moves: Kinds["slider"]["moves"]): Param | undefined => (moves ? propsOf(store.view(moves.node), "model")?.params?.find(({ key }) => key === moves.param) : undefined);

/** How a slider's figure is read: with the digits and the unit of the parameter it moves, or its own. */
export function sliderFigure(store: CanvasStore, slider: Kinds["slider"]): (value: number) => string {
  const of = moved(store, slider.moves) ?? slider;
  return (value) => figure(value, of.decimals, unitOf(of.unit));
}

function drawSlider(view: NodeView, slider: Kinds["slider"], drawing: Drawing, held: HTMLElement): Child[] {
  const of = moved(drawing.store, slider.moves) ?? slider;
  const read = sliderFigure(drawing.store, slider);
  const range = el("input", { type: "range", min: String(of.least ?? 0), max: String(of.most ?? 100), step: String(of.step ?? 1), "data-key": "range", "aria-valuetext": read(of.value ?? 0) });
  range.value = String(of.value ?? 0);
  const shown = el("output", {}, read(of.value ?? 0));
  const told = outcome(view, drawing, slider.tells === true);
  range.addEventListener("input", () => {
    shown.textContent = read(Number(range.value));
    range.setAttribute("aria-valuetext", shown.textContent);
    drawing.moving(view.node, Math.round(Number(range.value)));
  });
  range.addEventListener("change", async () => {
    drawing.moving(view.node, undefined);
    told(await drawing.store.act(view.node, seenOf(view), { moved: Math.round(Number(range.value)) }));
  });
  return [el("label", { class: "cv-field" }, el("span", {}, slider.label ?? "", " ", shown, " ", held), range)];
}

function drawToggle(view: NodeView, toggle: Kinds["toggle"], drawing: Drawing): Child[] {
  const of = moved(drawing.store, toggle.moves);
  const on = of ? (of.value ?? 0) !== 0 : toggle.is_on === true;
  const told = outcome(view, drawing, toggle.tells === true);
  return [button(toggle.label ?? "", async () => told(await drawing.store.act(view.node, seenOf(view), { switched: !on })), { role: "switch", "aria-checked": String(on), class: "cv-switch" })];
}

/** The longest side of the surface a chart is drawn on, in its own pixels. */
export const CHART_EDGE = 2048;

function drawChart(chart: Kinds["chart"], [wide, high]: readonly [number, number], { ledger, palette }: Drawing): { content: Child[]; plot?: Plot; end?: () => void } {
  const series = drawnSeries(chart);
  const title = chart.title !== undefined && el("h3", {}, chart.title);
  const why = undrawn(chart);
  const along = chart.along ?? [];
  const surface = el("canvas", { role: "img", "aria-label": `${chart.title ?? "Chart"}: ${series.map(({ label }) => label).join(", ")}` });
  const full = el("p", { class: "cv-placeholder", hidden: "" }, "This chart isn’t drawn: this screen has no memory left for it. Its figures are below.");
  // What the chart shows, for whoever does not see it, and for everyone where there is no room to draw it.
  const figures = el(
    "table",
    {},
    el("thead", {}, el("tr", {}, el("th", {}, ""), ...series.map(({ label }) => el("th", { scope: "col" }, label)))),
    el("tbody", {}, ...Array.from({ length: Math.max(along.length, ...series.map(({ values }) => values.length)) }, (_, nth) => el("tr", {}, el("th", { scope: "row" }, along[nth] ?? String(nth + 1)), ...series.map(({ values }) => el("td", {}, values[nth] === undefined ? "" : figure(values[nth], chart.decimals, chart.unit)))))),
  );
  if (why) return { content: [title, el("p", { class: "cv-placeholder" }, why.says), why.parts.length > 0 && figures] };
  const ground = el("div", { class: "cv-plot" }, surface, el("div", { class: "cv-read" }, full, figures));
  // Where nothing else says how high it is, it has the shape it has on the board, `wide` by `high` within its margins and under its title.
  ground.style.aspectRatio = `${wide} / ${high}`;
  /** What is drawn on the surface now: which part of the chart, and how large. */
  let drawn = "";
  const end = () => {
    drawn = "";
    unsurfaced(ledger, surface);
  };
  const draw = (screen: Placed, ratio: number) => {
    const [at, left] = [onScreen(ground), leftOf(ground)];
    const seen = left && common(left, screen);
    if (!seen) return end();
    const dense = Math.min(ratio, CHART_EDGE / seen.w, CHART_EDGE / seen.h);
    const [width, height] = [Math.max(1, Math.round(seen.w * dense)), Math.max(1, Math.round(seen.h * dense))];
    const isBlank = surface.width !== width || surface.height !== height;
    const hasRoom = surfaced(ledger, surface, width, height);
    ground.classList.toggle("cv-full", !hasRoom);
    full.hidden = hasRoom;
    if (!hasRoom) return end();
    // It is drawn in the units its words are laid in, which the board's zoom makes larger or smaller on the screen.
    const [across, down] = [ground.offsetWidth, ground.offsetHeight];
    const part = { x: (seen.x - at.x) / at.w, y: (seen.y - at.y) / at.h, w: seen.w / at.w, h: seen.h / at.h };
    const now = [across, down, part.x, part.y, part.w, part.h].map((of) => of.toFixed(6)).join(" ");
    if (!isBlank && now === drawn) return;
    drawn = now;
    const share = (of: number) => `${of * 100}%`;
    Object.assign(surface.style, { left: share(part.x), top: share(part.y), width: share(part.w), height: share(part.h) });
    const ink = (surface as Partial<HTMLCanvasElement>).getContext?.("2d");
    if (!ink) return;
    ink.setTransform(1, 0, 0, 1, 0, 0);
    ink.clearRect(0, 0, width, height);
    const [scaleX, scaleY] = [width / (part.w * across), height / (part.h * down)];
    ink.setTransform(scaleX, 0, 0, scaleY, -part.x * across * scaleX, -part.y * down * scaleY);
    chartInk(ink, chart, across, down, palette);
  };
  return { content: [title, drawLegend(chart, palette), ground], plot: { draw }, end };
}

/** The series of a chart as they are drawn: each by its label, or its key, with the figures it has. */
const drawnSeries = (chart: Kinds["chart"]): { label: string; values: readonly number[] }[] => (chart.series ?? []).map(({ key, label, values }) => ({ label: label ?? key, values: values ?? [] }));

/**
 * Why a chart is not drawn, wherever it is looked at, and the parts whose
 * figures are read in its place. A slice is a part of a whole: of a figure
 * below nothing, or of nothing at all, there is none.
 */
export function undrawn(chart: Kinds["chart"]): { says: string; parts: { label: string; says: string }[] } | undefined {
  const series = drawnSeries(chart);
  if (series.every(({ values }) => values.length === 0)) return { says: "This chart has no figures yet.", parts: [] };
  const parts = series.map(({ values }) => values[0] ?? 0);
  if (chart.drawn_as !== "pie" || (parts.every((part) => part >= 0) && parts.some((part) => part > 0))) return undefined;
  return { says: "These figures can’t be drawn as a pie.", parts: series.map(({ label, values }) => ({ label, says: values[0] === undefined ? "" : figure(values[0], chart.decimals, chart.unit) })) };
}

/** The colours of a chart's series, or of a pie's parts, by turn. */
const SERIES = ["blue", "orange", "green", "purple", "teal", "pink", "red", "gray"];
const inkOf = (palette: Palette, nth: number): string => palette.theme(SERIES[nth % SERIES.length] as string);

/** The names of what a chart tells apart by its colours: its series where it has several, or a pie's parts, each with its figure. */
function drawLegend(chart: Kinds["chart"], palette: Palette): HTMLElement | false {
  const series = drawnSeries(chart);
  const isPie = chart.drawn_as === "pie";
  if (!isPie && series.length < 2) return false;
  const names = series.map(({ label, values }, nth) => {
    const mark = el("span", { class: "cv-mark" });
    mark.style.background = inkOf(palette, nth);
    return el("li", {}, mark, isPie && values[0] !== undefined ? `${label}: ${figure(values[0], chart.decimals, chart.unit)}` : label);
  });
  // Whoever does not see it reads the same in the table of its figures.
  return el("ul", { class: "cv-legend", "aria-hidden": "true" }, ...names);
}

/** Round figures that hold `least` and `most` between them, in steps of 1, 2 or 5 of whatever size makes about `many` of them. No step is finer than the figures are. */
function marksOf(least: number, most: number, many: number): { low: number; high: number; step: number } {
  const rough = (most - least) / many;
  const size = 10 ** Math.max(0, Math.floor(Math.log10(rough || 1)));
  const step = [1, 2, 5].map((by) => by * size).find((by) => by >= rough) ?? 10 * size;
  const low = Math.floor(least / step) * step;
  return { low, high: Math.max(low + step, Math.ceil(most / step) * step), step };
}

/** `text` as far as `room` holds it. */
function cutTo(ink: CanvasRenderingContext2D, text: string, room: number): string {
  if (ink.measureText(text).width <= room) return text;
  const letters = [...text];
  while (letters.length > 1 && ink.measureText(`${letters.join("")}…`).width > room) letters.pop();
  return `${letters.join("").trimEnd()}…`;
}

/** The room a chart's names take under it, and what stays free between two of them. */
const FOOT = 22;
const APART = 10;

function chartInk(ink: CanvasRenderingContext2D, chart: Kinds["chart"], width: number, height: number, palette: Palette): void {
  const series = drawnSeries(chart);
  const all = series.flatMap(({ values }) => values);
  if (chart.drawn_as === "pie") {
    const parts = series.map(({ values }) => values[0] ?? 0);
    const sum = parts.reduce((total, part) => total + part, 0);
    let turn = -Math.PI / 2;
    for (const [nth, part] of parts.entries()) {
      ink.beginPath();
      ink.moveTo(width / 2, height / 2);
      ink.arc(width / 2, height / 2, Math.max(0, Math.min(width, height) / 2 - 4), turn, (turn += (part / sum) * Math.PI * 2));
      ink.fillStyle = inkOf(palette, nth);
      ink.fill();
    }
    return;
  }
  const isBar = chart.drawn_as === "bar";
  const count = Math.max(1, ...series.map(({ values }) => values.length));
  const names = (chart.along ?? []).slice(0, count);
  ink.font = `12px ${FONT}`;
  ink.lineWidth = 1;
  const foot = names.length > 0 && height >= 4 * FOOT ? FOOT : 8;
  const { low, high, step } = marksOf(Math.min(0, ...all), Math.max(0, ...all), Math.min(5, Math.max(1, Math.floor((height - foot) / 40))));
  const y = (value: number) => height - foot - ((value - low) / (high - low)) * (height - foot - 8);

  // The figures at the side, with no more digits than they need. They say what they are of where there is room, and are left out of a chart too narrow for them.
  const marks = Array.from({ length: Math.round((high - low) / step) + 1 }, (_, nth) => low + nth * step);
  let [by, digits] = [1, chart.decimals ?? 0];
  while (digits > 0 && marks.every((mark) => (mark / by) % 10 === 0)) [by, digits] = [by * 10, digits - 1];
  const widest = (of: string[]) => Math.max(0, ...of.map((one) => ink.measureText(one).width));
  const said = [chart.unit, undefined].map((unit) => marks.map((mark) => figure(mark / by, digits, unit))).find((of) => widest(of) <= width / 4);
  const left = said ? widest(said) + 8 : 0;
  ink.textBaseline = "middle";
  ink.textAlign = "right";
  ink.fillStyle = palette.theme("quiet");
  for (const [nth, mark] of marks.entries()) {
    ink.strokeStyle = palette.theme(mark === 0 ? "gray" : "line");
    ink.beginPath();
    ink.moveTo(left, y(mark));
    ink.lineTo(width, y(mark));
    ink.stroke();
    if (said) ink.fillText(said[nth] as string, left - 8, y(mark));
  }

  // Bars stand in the middle of a place of their own, and points from the one side to the other.
  const [from, across] = [left + 8, Math.max(1, width - left - 16)];
  const each = isBar ? across / count : across / Math.max(1, count - 1);
  const x = (nth: number) => (isBar ? from + (nth + 0.5) * each : count === 1 ? from + across / 2 : from + nth * each);

  // The names along the foot: all of them where they fit, or every second, third and so on, each cut to its room.
  if (foot === FOOT) {
    const every = Math.ceil((Math.min(widest(names), 48) + APART) / each);
    ink.textAlign = "center";
    for (let nth = 0, past = -APART; nth < names.length; nth += every) {
      const name = cutTo(ink, names[nth] as string, every * each - APART);
      const half = ink.measureText(name).width / 2;
      const middle = Math.min(width - half, Math.max(half, x(nth)));
      if (middle - half < past + APART) continue;
      ink.fillText(name, middle, height - FOOT / 2 + 3);
      past = middle + half;
    }
  }

  for (const [nth, { values }] of series.entries()) {
    const colour = inkOf(palette, nth);
    ink.strokeStyle = colour;
    ink.fillStyle = colour;
    ink.lineWidth = 2;
    if (isBar) {
      // However many there are, a group keeps to its own place, with half a bar free on each side.
      const wide = each / (series.length + 1);
      for (const [at, value] of values.entries()) ink.fillRect(x(at) + (nth - series.length / 2) * wide, Math.min(y(value), y(0)), Math.max(wide - 1, wide / 2), Math.abs(y(value) - y(0)));
    } else if (chart.drawn_as === "scatter") {
      for (const [at, value] of values.entries()) {
        ink.beginPath();
        ink.arc(x(at), y(value), 3, 0, Math.PI * 2);
        ink.fill();
      }
    } else {
      ink.beginPath();
      for (const [at, value] of values.entries()) ink[at === 0 ? "moveTo" : "lineTo"](x(at), y(value));
      ink.stroke();
      if (chart.drawn_as === "area") {
        ink.lineTo(x(values.length - 1), y(0));
        ink.lineTo(x(0), y(0));
        ink.closePath();
        ink.fillStyle = `${colour}33`;
        ink.fill();
      }
    }
  }
}

function drawInspector(inspector: Kinds["inspector"], drawing: Drawing): Child[] {
  const of = inspector.of === undefined ? undefined : drawing.store.view(inspector.of);
  if (!of) return [el("p", { class: "cv-placeholder" }, "The item this inspects isn’t on the canvas.")];
  const props = Object.entries(of.is[kindOf(of) as keyof typeof of.is] as Record<string, unknown>);
  const shown = inspector.shows ? props.filter(([key]) => inspector.shows?.includes(key)) : props.slice(0, 8);
  const read = (value: unknown) => (typeof value === "string" ? value : JSON.stringify(value));
  return [el("h3", {}, called(of)), el("dl", {}, ...shown.flatMap(([key, value]) => [el("dt", {}, key.replaceAll("_", " ")), el("dd", {}, read(value))]))];
}

/** Draws one node as elements. `placeholder` is why it is not drawn as itself, where it is not. */
export function mount(view: NodeView, drawing: Drawing, placeholder?: string): Mounted {
  const kind = kindOf(view);
  const status = el("p", { class: "cv-status", role: "status" }, drawing.saying(view.node, view.made));
  const held = el("span", { class: "cv-moving" });
  const tone = (propsOf(view, "box") ?? propsOf(view, "button") ?? propsOf(view, "annotation"))?.tone;
  let content: Child[];
  let plot: Plot | undefined;
  let named: (() => void) | undefined;
  let end: (() => void) | undefined;
  if (placeholder !== undefined) content = [el("p", { class: "cv-placeholder" }, `${calledAmong(view)} isn’t drawn: ${placeholder}`)];
  else {
    switch (kind) {
      case "box":
        ({ content, named, end } = drawBox(propsOf(view, "box") ?? {}, drawing));
        break;
      case "table":
        content = drawTable(view, propsOf(view, "table") ?? {}, drawing);
        break;
      case "form":
        content = drawForm(view, propsOf(view, "form") ?? {}, drawing);
        break;
      case "chart":
        ({ content, plot, end } = drawChart(propsOf(view, "chart") ?? {}, [Math.max(120, (view.rect?.w ?? 480) - 32), Math.max(80, (view.rect?.h ?? 320) - 96)], drawing));
        break;
      case "inspector":
        content = drawInspector(propsOf(view, "inspector") ?? {}, drawing);
        break;
      case "slider":
        content = drawSlider(view, propsOf(view, "slider") ?? {}, drawing, held);
        break;
      case "toggle":
        content = drawToggle(view, propsOf(view, "toggle") ?? {}, drawing);
        break;
      case "button": {
        const told = outcome(view, drawing, true);
        content = [button(propsOf(view, "button")?.label ?? "", async () => told(await drawing.store.act(view.node, seenOf(view), { pressed: {} })), { class: "cv-press" })];
        break;
      }
      case "markdown":
        content = drawn(propsOf(view, "markdown")?.text ?? "", drawing.asks);
        break;
      case "note":
        content = [el("p", { class: "cv-text" }, propsOf(view, "note")?.text ?? "")];
        break;
      case "annotation": {
        const annotation = propsOf(view, "annotation") ?? {};
        content = [el("p", { class: "cv-text" }, annotation.resolved ? "✓ " : "", annotation.text ?? "")];
        break;
      }
      case "group":
        content = [propsOf(view, "group")?.title !== undefined && el("h3", {}, propsOf(view, "group")?.title ?? "")];
        break;
      case "scene":
        content = [];
        break;
      default:
        content = [el("p", { class: "quiet" }, called(view) === kindName(view) ? `${kindName(view)}, on the canvas.` : `${calledAmong(view)}: ${kindName(view).toLowerCase()}, on the canvas.`)];
    }
  }
  const body = el("div", { class: "cv-content" }, ...content);
  let said = strip(view, drawing);
  const attributed = () => {
    const now = strip(view, drawing);
    said.replaceWith(now);
    said = now;
    named?.();
  };
  const inside = el("div", { class: "cv-inside" });
  // What became of a press is said beside the control, where no rectangle is too small for it.
  const element = el("div", { class: `cv-node cv-${kind}${tone && tone !== "plain" ? ` cv-${tone}` : ""}${view.locked ? " cv-locked" : ""}`, "data-node": view.node, role: "group", "aria-label": `${called(view)}, ${kindName(view)}` }, said, body, inside, status);
  if (kind === "note") {
    const fill = drawing.palette.of(propsOf(view, "note")?.fill, "yellow");
    body.style.background = fill;
    body.style.color = drawing.palette.on(fill);
  }
  let composing = false;
  element.addEventListener("compositionstart", () => (composing = true));
  element.addEventListener("compositionend", () => (composing = false));
  return { element, body, inside, status, attributed, composing: () => composing, ...(plot ? { plot } : {}), ...(end ? { end } : {}), ...(kind === "slider" ? { remote: (says: string) => void (held.textContent = says) } : {}) };
}
