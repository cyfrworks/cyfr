// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Every node of a canvas as one flat list, by name and kind, which stays on
// the page whatever the board shows. Whoever uses a keyboard or a screen
// reader reaches a node here that is culled, or only painted, or in a 3D
// scene. Choosing a node, a part of a model or a tagged face here picks it
// out and names no place: nothing was hit.

import { el } from "../dom.ts";
import { called, kindName } from "./controls.ts";
import { chosen } from "./pick.ts";
import type { CanvasStore } from "./store.ts";
import type { Asset, Blob, NodeId, NodeView, Part, Pick, Surface } from "./types.ts";
import { propsOf } from "./types.ts";

/** How high a row is, in pixels. */
export const ROW = 28;
/** Rows kept mounted past each edge of what is seen. */
const SPARE = 8;

export interface Outlining {
  store: CanvasStore;
  /** Picks a node out, and what of it was chosen. */
  choose(node: NodeId, pick?: Pick): void;
  selected(): readonly NodeId[];
  /** The parts of a model's file, a page at a time, read of the home. */
  parts(blob: Blob): Promise<Part[]>;
  /** The tagged faces of a part, where this screen has read the file and its tags are whole. */
  faces(blob: Blob, node_index: number): Surface[];
}

interface Line {
  key: string;
  node: NodeId;
  depth: number;
  says: string;
  /** The file of a model, whose parts can be listed. */
  model?: Asset;
  /** Which node of its name it was when the line was written. */
  made: number;
  pick?: Pick;
  /** A part or a face of its node, not the node itself. */
  within?: true;
  /** The file whose parts could not be read: choosing the line reads them again. */
  again?: Asset;
}

export class Outline {
  readonly element: HTMLElement;
  readonly #list = el("ul", { role: "listbox", "aria-label": "Everything on this canvas", tabindex: "0" });
  readonly #room = el("div", { class: "cv-rows" });
  readonly #to: Outlining;
  #lines: Line[] = [];
  #active = 0;
  /** The models whose parts are listed: which node and file each list is of, and its parts once they are read, or that they could not be. */
  readonly #open = new Map<NodeId, { of: string; parts?: Part[]; failed?: true }>();

  constructor(to: Outlining) {
    this.#to = to;
    this.#room.append(this.#list);
    this.element = el("nav", { class: "cv-outline", "aria-label": "Canvas outline" }, this.#room);
    this.element.addEventListener("scroll", () => this.#draw());
    this.#list.addEventListener("keydown", (event) => this.#key(event));
  }

  /** The document changed, or what is selected did. */
  draw(): void {
    const { store } = this.#to;
    const lines: Line[] = [];
    for (const { view, depth } of store.outline()) {
      const asset = store.asset(propsOf(view, "model")?.asset);
      // A shape chosen here is picked by the geometry its view names, as one a ray met is.
      const shape = propsOf(view, "solid") ?? propsOf(view, "voxels");
      lines.push({ key: view.node, node: view.node, made: view.made, depth, says: `${called(view)}, ${kindName(view)}${view.stale ? ", being made again" : ""}`, ...(asset?.model ? { model: asset } : {}), ...(shape && view.geometry !== undefined ? { pick: chosen({ geometry: view.geometry }) } : {}) });
      const open = this.#open.get(view.node);
      if (!asset?.model || !open) continue;
      // The parts that were read are those of one file shown by one node: of another, they are read anew.
      if (open.of !== listOf(view, asset.blob)) void this.#listParts(view, asset);
      lines.push(...this.#parts(view, depth + 1, asset));
    }
    for (const node of [...this.#open.keys()]) if (!propsOf(store.view(node), "model")) this.#open.delete(node);
    this.#lines = lines;
    this.#active = Math.min(this.#active, Math.max(0, lines.length - 1));
    this.#draw();
  }

  #parts(view: NodeView, depth: number, asset: Asset): Line[] {
    const { blob } = asset;
    const open = this.#open.get(view.node);
    const line = { node: view.node, made: view.made, within: true as const };
    const read = open?.of === listOf(view, blob) ? open : undefined;
    // Being read, not read and read as none are three things, and each is said.
    if (read?.failed) return [{ ...line, key: `${view.node}/!`, depth, says: "Its parts could not be read. Choose this to try again.", again: asset }];
    if (!read?.parts) return [{ ...line, key: `${view.node}/…`, depth, says: "Reading its parts…" }];
    if (read.parts.length === 0) return [{ ...line, key: `${view.node}/0`, depth, says: "It has no parts." }];
    return read.parts.flatMap(({ node_index, part_name }) => [
      { ...line, key: `${view.node}/${node_index}`, depth, says: `${part_name ?? `Part ${node_index}`}, part`, pick: chosen({ asset: blob }, node_index, part_name) },
      ...this.#to.faces(blob, node_index).map((surface) => ({ ...line, key: `${view.node}/${node_index}/${surface.index}`, depth: depth + 1, says: `Face ${surface.index}, ${surface.form}`, pick: chosen({ asset: blob }, node_index, part_name, surface) })),
    ]);
  }

  /** Mounts the rows that are seen, and a few past each edge: the rest are counted, not made. */
  #draw(): void {
    const { scrollTop = 0, clientHeight = 0 } = this.element;
    const high = clientHeight || ROW * 12;
    const first = Math.max(0, Math.min(Math.floor(scrollTop / ROW) - SPARE, this.#lines.length - 1));
    const last = Math.min(this.#lines.length, Math.ceil((scrollTop + high) / ROW) + SPARE);
    const selected = new Set(this.#to.selected());
    this.#room.style.height = `${this.#lines.length * ROW}px`;
    this.#list.style.top = `${first * ROW}px`;
    const active = this.#lines[this.#active];
    if (active) this.#list.setAttribute("aria-activedescendant", `cv-row-${active.key}`);
    else this.#list.removeAttribute("aria-activedescendant");
    this.#list.replaceChildren(
      ...this.#lines.slice(first, last).map((line, nth) => {
        const row = el("li", { id: `cv-row-${line.key}`, role: "option", "aria-selected": String(!line.within && selected.has(line.node)), "aria-posinset": String(first + nth + 1), "aria-setsize": String(this.#lines.length), "aria-level": String(line.depth + 1), class: first + nth === this.#active ? "cv-active" : undefined }, line.says);
        row.style.paddingLeft = `${8 + line.depth * 14}px`;
        row.addEventListener("click", () => {
          this.#active = first + nth;
          this.#choose();
        });
        return row;
      }),
    );
  }

  #key(event: KeyboardEvent): void {
    const line = this.#lines[this.#active];
    const moves: Record<string, number> = { ArrowDown: this.#active + 1, ArrowUp: this.#active - 1, Home: 0, End: this.#lines.length - 1, PageDown: this.#active + 10, PageUp: this.#active - 10 };
    const to = moves[event.key];
    if (to !== undefined) {
      event.preventDefault();
      this.#active = Math.max(0, Math.min(this.#lines.length - 1, to));
      // The row that is read is always a row there is.
      const at = this.#active * ROW;
      const high = this.element.clientHeight || ROW * 12;
      if (at < this.element.scrollTop) this.element.scrollTop = at;
      else if (at + ROW > this.element.scrollTop + high) this.element.scrollTop = at + ROW - high;
      return this.#draw();
    }
    if (!line) return;
    if (event.key === "Enter" || event.key === " ") {
      event.preventDefault();
      this.#choose();
    } else if (event.key === "ArrowRight" && line.model && !this.#open.has(line.node)) {
      event.preventDefault();
      const view = this.#to.store.view(line.node);
      if (view?.made === line.made) void this.#listParts(view, line.model);
      this.draw();
    } else if (event.key === "ArrowLeft" && this.#open.has(line.node)) {
      event.preventDefault();
      this.#open.delete(line.node);
      this.#active = this.#lines.findIndex(({ key }) => key === line.node);
      this.draw();
    }
  }

  #choose(): void {
    const line = this.#lines[this.#active];
    if (!line) return;
    if (line.again) {
      const view = this.#to.store.view(line.node);
      if (view?.made === line.made) void this.#listParts(view, line.again);
      return this.draw();
    }
    this.#to.choose(line.node, line.pick);
    this.#draw();
  }

  /** Reads the parts of the file a node shows. An answer that comes once the node shows another file, or is another node, is dropped. */
  async #listParts(view: NodeView, asset: Asset): Promise<void> {
    const open = { of: listOf(view, asset.blob) };
    this.#open.set(view.node, open);
    const parts = await this.#to.parts(asset.blob).catch(() => undefined);
    if (this.#open.get(view.node) !== open) return;
    // A home that has let go of the file meanwhile lists nothing: only as many parts as the model counts are all of them.
    this.#open.set(view.node, parts && parts.length === asset.model?.parts ? { ...open, parts } : { ...open, failed: true });
    this.draw();
  }
}

/** Which list of parts is which: one node's, of one file. */
const listOf = (view: NodeView, blob: Blob): string => `${view.made}:${blob}`;
