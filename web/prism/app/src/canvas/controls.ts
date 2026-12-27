// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The board's second layer: each structured kind of the closed catalog as
// real elements, so that selecting, copying, typing and assistive technology
// work as they do anywhere. A control names no function, operation or
// address: using one says what its person did, and nothing else. Who drew a
// node and who sees it stand in a strip outside what the node itself says.

import { type Child, button, el } from "../dom.ts";
import { type Asks, drawn } from "../markdown.ts";
import { when } from "../parts.ts";
import type { Palette } from "./colours.ts";
import { isLight } from "./colours.ts";
import { pointing } from "./pick.ts";
import type { CanvasStore, Outcome, Seen } from "./store.ts";
import type { Acted, Did, FormField, KindName, Kinds, NodeId, NodeView, Param, Pointing, Revision, Value } from "./types.ts";
import { ACTED, kindOf, propsOf } from "./types.ts";

/** What the second layer is drawn with. */
export interface Drawing {
  store: CanvasStore;
  palette: Palette;
  /** What a person is called. */
  name(person: string): string;
  /** Whether this is a shared thread: a press there starts nobody's Aqua. */
  shared: boolean;
  /** Who sees what is here: everyone seated in a shared thread, or the person and their Aqua. */
  audience: string;
  asks: Asks;
  /** Opens the composer on a message to the person's own Aqua, aside the thread, with this pointing. Nothing is sent by it. */
  askAqua(pointing: Pointing): void;
  /** Shows everyone who used a control. */
  showActs(node: NodeId): void;
  /** Picks a node out, and a row of it. */
  select(node: NodeId, row?: string): void;
  /** A slider is held at `value`, or let go. */
  moving(node: NodeId, value: number | undefined): void;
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
  /** Says where someone else holds a slider, before they let go. */
  remote?(says: string): void;
}

/** The kinds that are elements. The others are painted. */
export const ELEMENTS: readonly KindName[] = ["card", "table", "form", "chart", "inspector", "slider", "toggle", "button", "markdown", "note", "annotation", "group", "scene"];

/** A figure as it is read: `value` with `decimals` of its digits behind the point. */
export const figure = (value: number, decimals = 0, unit?: string): string => `${(value / 10 ** decimals).toFixed(decimals)}${unit ? ` ${unit}` : ""}`;

const KIND: Record<KindName, string> = {
  card: "Card",
  table: "Table",
  form: "Form",
  chart: "Chart",
  inspector: "Inspector",
  slider: "Slider",
  toggle: "Switch",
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

/** What a node is called where it has no name of its own. */
export function called(view: NodeView): string {
  const kind = kindOf(view);
  const props = view.is[kind as keyof typeof view.is] as { title?: string; label?: string; says?: string; text?: string } | undefined;
  // Plain words a node shows are its name where it has none: the first line of them, cut short.
  const shown = kind === "note" || kind === "shape" || kind === "annotation" ? props?.text?.split("\n")[0]?.slice(0, 40) : undefined;
  return view.name ?? props?.title ?? props?.label ?? props?.says ?? (shown || KIND[kind]);
}
export const kindName = (view: NodeView): string => KIND[kindOf(view)];

const said = (value: Value): string => ("words" in value ? value.words : "picked" in value ? value.picked.join(", ") : value.yes ? "Yes" : "No");

/** What a person did with a control, in words. */
function did(act: Did): string {
  if ("pressed" in act) return "pressed this";
  if ("moved" in act) return "moved this";
  if ("switched" in act) return act.switched ? "switched this on" : "switched this off";
  return "sent this";
}

/** Who drew a node and who sees it; of a control, who used it last; in a shared thread, the offer to ask one's own Aqua about it. */
function strip(view: NodeView, drawing: Drawing): HTMLElement {
  const { name, shared, audience, store } = drawing;
  const kind = kindOf(view);
  const author = view.by.through === "aqua" ? (name(view.by.person) === "You" ? "your Aqua" : `${name(view.by.person)}’s Aqua`) : name(view.by.person);
  const parts: Child[] = [el("span", { class: "cv-by" }, `Drawn by ${author}`), el("span", { class: "cv-seen" }, kind === "form" ? `Sent as you · seen by ${audience} · not for secrets` : `Seen by ${audience}`)];
  const acted: Acted | undefined = view.acted;
  if ((ACTED as readonly string[]).includes(kind)) {
    if (acted) parts.push(el("span", { class: "cv-acted" }, `${name(acted.person)} ${did(acted.did)} · ${when(acted.at)}`), button("All", () => drawing.showActs(view.node), { class: "cv-all", "aria-label": `Everyone who used ${called(view)}` }));
    if (shared) parts.push(button("Ask my Aqua", () => drawing.askAqua(pointing(store.revision, [view.node])), { class: "cv-ask", title: "Write to your own Aqua about this, beside the thread" }));
  }
  if (kind === "scene") parts.push(button("Inspect", () => drawing.inspect(view.node), { class: "cv-inspect-on", "aria-label": `Look at ${called(view)} on the whole stage` }));
  return el("div", { class: `cv-strip${acted || kind === "form" ? " cv-told" : ""}` }, ...parts);
}

/** The control a person has in front of them, as an act names it. */
const seenOf = (view: NodeView): Seen => ({ made: view.made, face: view.face });

/** What a control says once it was used: it never looks dead. */
function outcome(view: NodeView, drawing: Drawing, tells: boolean): (came: Outcome) => void {
  return (came) => came === "over" || drawing.said(view.node, view.made, came === "acted" ? (drawing.shared ? "Noted here for everyone. Nobody’s Aqua was started." : tells ? "Told your Aqua." : "Kept.") : came === "changed" ? "This changed while you looked at it. Read it again, then press." : "");
}

function drawCard(card: Kinds["card"]): Child[] {
  return [
    card.title !== undefined && el("h3", {}, card.title),
    card.text !== undefined && el("p", { class: "cv-text" }, card.text),
    card.shows !== undefined && el("p", { class: "cv-placeholder" }, "A card of this thread is shown here. Answer it in the thread."),
  ];
}

function drawTable(view: NodeView, table: Kinds["table"], drawing: Drawing): Child[] {
  const columns = table.columns ?? [];
  const sorted = [...(table.rows ?? [])];
  const by = table.sort_by;
  if (by !== undefined) {
    sorted.sort((one, other) => {
      const [a, b] = [one.cells?.[by] ?? "", other.cells?.[by] ?? ""];
      return (typeof a === "number" && typeof b === "number" ? a - b : String(a).localeCompare(String(b))) * (table.falling ? -1 : 1);
    });
  }
  const cell = (value: string | number | undefined, column: (typeof columns)[number]) => (value === undefined ? "" : typeof value === "number" && column.is === "figure" ? figure(value, column.decimals) : String(value));
  const rows = sorted.map((row) => {
    const made = el("tr", { tabindex: "0", "data-key": row.key }, ...columns.map((column) => el("td", { class: column.is === "figure" ? "cv-figure" : undefined }, cell(row.cells?.[column.key], column))));
    const pick = () => drawing.select(view.node, row.key);
    made.addEventListener("click", pick);
    made.addEventListener("keydown", (event) => event.key === "Enter" && pick());
    return made;
  });
  return [el("table", {}, el("thead", {}, el("tr", {}, ...columns.map((column) => el("th", { scope: "col", "aria-sort": column.key === by ? (table.falling ? "descending" : "ascending") : undefined }, column.title ?? column.key)))), el("tbody", {}, ...rows))];
}

function drawField(view: NodeView, field: FormField, value: Value | undefined, drawing: Drawing): HTMLElement {
  const { store } = drawing;
  // What is typed here is typed into this form as it was drawn, whatever stands under its name by then.
  const fill = (to: Value | undefined) => store.fill(view.node, seenOf(view), field.key, to);
  const label = `${field.label}${field.needed ? " (needed)" : ""}`;
  if (field.is === "one" || field.is === "many") {
    const picked = new Set(value && "picked" in value ? value.picked : []);
    const choices = (field.choices ?? []).map((choice) => {
      const box = el("input", { type: field.is === "one" ? "radio" : "checkbox", name: `${view.node}.${field.key}`, "data-key": `${field.key}.${choice.key}` });
      box.checked = picked.has(choice.key);
      box.addEventListener("change", () => {
        if (field.is === "one") picked.clear();
        if (box.checked) picked.add(choice.key);
        else picked.delete(choice.key);
        fill(picked.size > 0 ? { picked: [...picked] } : undefined);
      });
      return el("label", { class: "cv-choice" }, box, choice.label);
    });
    return el("fieldset", { class: "cv-field" }, el("legend", {}, label), ...choices);
  }
  if (field.is === "yes_or_no") {
    const box = el("input", { type: "checkbox", "data-key": field.key });
    box.checked = value !== undefined && "yes" in value && value.yes;
    box.addEventListener("change", () => fill({ yes: box.checked }));
    return el("label", { class: "cv-field cv-choice" }, box, label);
  }
  const input = el("input", { type: field.is === "date" ? "date" : "text", inputmode: field.is === "figure" ? "decimal" : undefined, autocomplete: "off", "data-key": field.key });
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
        draft.unsent.length > 0 && el("p", {}, "Not sent, because their questions are gone:"),
        draft.unsent.length > 0 && el("ul", {}, ...draft.unsent.map(({ label, value }) => el("li", {}, `${label}: ${said(value)}`))),
        button("Got it", () => store.dismiss(view.node)),
      )
    : false;
  return [form.title !== undefined && el("h3", {}, form.title), earlier, ...(form.fields ?? []).map((field) => drawField(view, field, draft?.values[field.key], drawing)), el("p", { class: "trouble", role: "alert" }, draft?.trouble ?? ""), send];
}

/** The model's parameter a control moves, where it moves one. */
const moved = (store: CanvasStore, moves: Kinds["slider"]["moves"]): Param | undefined => (moves ? propsOf(store.view(moves.node) ?? ({ is: {} } as NodeView), "model")?.params?.find(({ key }) => key === moves.param) : undefined);

function drawSlider(view: NodeView, slider: Kinds["slider"], drawing: Drawing, held: HTMLElement): Child[] {
  const of = moved(drawing.store, slider.moves) ?? slider;
  const [decimals, unit] = [of.decimals ?? 0, of.unit];
  const range = el("input", { type: "range", min: String(of.least ?? 0), max: String(of.most ?? 100), step: String(of.step ?? 1), "data-key": "range", "aria-valuetext": figure(of.value ?? 0, decimals, unit) });
  range.value = String(of.value ?? 0);
  const shown = el("output", {}, figure(of.value ?? 0, decimals, unit));
  const told = outcome(view, drawing, slider.tells === true);
  range.addEventListener("input", () => {
    shown.textContent = figure(Number(range.value), decimals, unit);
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
  const on = of ? of.value !== 0 : toggle.is_on === true;
  const told = outcome(view, drawing, toggle.tells === true);
  return [button(toggle.label ?? "", async () => told(await drawing.store.act(view.node, seenOf(view), { switched: !on })), { role: "switch", "aria-checked": String(on), class: "cv-switch" })];
}

function drawChart(view: NodeView, chart: Kinds["chart"], drawing: Drawing): Child[] {
  const series = chart.series ?? [];
  const along = chart.along ?? [];
  const picture = el("canvas", { class: "cv-chart", role: "img", "aria-label": `${chart.title ?? "Chart"}: ${series.map(({ name, key }) => name ?? key).join(", ")}` });
  const [width, height] = [Math.max(120, (view.rect?.w ?? 480) - 32), Math.max(80, (view.rect?.h ?? 320) - 96)];
  picture.width = width * 2;
  picture.height = height * 2;
  const ink = (picture as Partial<HTMLCanvasElement>).getContext?.("2d");
  if (ink) chartInk(ink, chart, width, height, drawing.palette);
  // What the picture shows, for whoever does not see it.
  const read = el(
    "table",
    { class: "cv-read" },
    el("thead", {}, el("tr", {}, el("th", {}, ""), ...series.map(({ name, key }) => el("th", { scope: "col" }, name ?? key)))),
    el("tbody", {}, ...Array.from({ length: Math.max(along.length, ...series.map(({ values }) => values.length)) }, (_, nth) => el("tr", {}, el("th", { scope: "row" }, along[nth] ?? String(nth + 1)), ...series.map(({ values }) => el("td", {}, values[nth] === undefined ? "" : figure(values[nth], chart.decimals, chart.unit)))))),
  );
  return [chart.title !== undefined && el("h3", {}, chart.title), picture, read];
}

function chartInk(ink: CanvasRenderingContext2D, chart: Kinds["chart"], width: number, height: number, palette: Palette): void {
  const series = chart.series ?? [];
  const all = series.flatMap(({ values }) => values);
  const colours = ["blue", "orange", "green", "purple", "teal", "pink", "red", "gray"].map((name) => palette.theme(name));
  ink.scale(2, 2);
  if (all.length === 0) return;
  if (chart.drawn_as === "pie") {
    const parts = series.map(({ values }) => Math.max(0, values[0] ?? 0));
    const sum = parts.reduce((total, part) => total + part, 0) || 1;
    let turn = -Math.PI / 2;
    for (const [nth, part] of parts.entries()) {
      ink.beginPath();
      ink.moveTo(width / 2, height / 2);
      ink.arc(width / 2, height / 2, Math.min(width, height) / 2 - 4, turn, (turn += (part / sum) * Math.PI * 2));
      ink.fillStyle = colours[nth % colours.length] as string;
      ink.fill();
    }
    return;
  }
  const [least, most] = [Math.min(0, ...all), Math.max(0, ...all)];
  const count = Math.max(...series.map(({ values }) => values.length));
  const x = (nth: number) => (count === 1 ? width / 2 : 8 + (nth * (width - 16)) / (count - 1));
  const y = (value: number) => height - 8 - ((value - least) / (most - least || 1)) * (height - 16);
  ink.strokeStyle = palette.theme("line");
  ink.beginPath();
  ink.moveTo(0, y(0));
  ink.lineTo(width, y(0));
  ink.stroke();
  for (const [nth, { values }] of series.entries()) {
    const colour = colours[nth % colours.length] as string;
    ink.strokeStyle = colour;
    ink.fillStyle = colour;
    ink.lineWidth = 2;
    if (chart.drawn_as === "bar") {
      const wide = Math.max(2, (width - 16) / count / (series.length + 1));
      for (const [at, value] of values.entries()) ink.fillRect(8 + (at * (width - 16)) / count + nth * wide, Math.min(y(value), y(0)), wide - 1, Math.abs(y(value) - y(0)));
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
  if (!of) return [el("p", { class: "cv-placeholder" }, "What this looks at is not on the canvas.")];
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
  const tone = (propsOf(view, "card") ?? propsOf(view, "button") ?? propsOf(view, "annotation"))?.tone;
  let content: Child[];
  if (placeholder !== undefined) content = [el("p", { class: "cv-placeholder" }, `${called(view)} is not drawn: ${placeholder}`)];
  else {
    switch (kind) {
      case "card":
        content = drawCard(propsOf(view, "card") ?? {});
        break;
      case "table":
        content = drawTable(view, propsOf(view, "table") ?? {}, drawing);
        break;
      case "form":
        content = drawForm(view, propsOf(view, "form") ?? {}, drawing);
        break;
      case "chart":
        content = drawChart(view, propsOf(view, "chart") ?? {}, drawing);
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
        content = [el("p", { class: "quiet" }, called(view) === kindName(view) ? `${kindName(view)}, on the board.` : `${called(view)}: ${kindName(view).toLowerCase()}, on the board.`)];
    }
  }
  const body = el("div", { class: "cv-content" }, ...content);
  const inside = el("div", { class: "cv-inside" });
  // What became of a press is said beside the control, where no rectangle is too small for it.
  const element = el("div", { class: `cv-node cv-${kind}${tone && tone !== "plain" ? ` cv-${tone}` : ""}`, "data-node": view.node, role: "group", "aria-label": `${called(view)}, ${kindName(view)}` }, strip(view, drawing), body, inside, status);
  if (kind === "note") {
    const fill = drawing.palette.of(propsOf(view, "note")?.fill, "yellow");
    body.style.background = fill;
    body.style.color = isLight(fill) ? "#1c1d20" : "#ecebe6";
  }
  let composing = false;
  element.addEventListener("compositionstart", () => (composing = true));
  element.addEventListener("compositionend", () => (composing = false));
  return { element, body, inside, status, composing: () => composing, ...(kind === "slider" ? { remote: (says: string) => void (held.textContent = says) } : {}) };
}
