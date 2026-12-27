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
import type { Blob, NodeId, NodeView, Part, Pick, Surface } from "./types.ts";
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
  /** A model whose parts can be listed. */
  blob?: Blob;
  pick?: Pick;
}

export class Outline {
  readonly element: HTMLElement;
  readonly #list = el("ul", { role: "listbox", "aria-label": "Everything on this canvas", tabindex: "0" });
  readonly #room = el("div", { class: "cv-rows" });
  readonly #to: Outlining;
  #lines: Line[] = [];
  #active = 0;
  /** The models whose parts are listed, and the parts of each once they are read. */
  readonly #open = new Map<NodeId, Part[] | undefined>();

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
      lines.push({ key: view.node, node: view.node, depth, says: `${called(view)}, ${kindName(view)}${view.stale ? ", being made anew" : ""}`, ...(asset?.model ? { blob: asset.blob } : {}) });
      if (asset?.model && this.#open.has(view.node)) lines.push(...this.#parts(view, depth + 1, asset.blob));
    }
    for (const node of [...this.#open.keys()]) if (!store.view(node)) this.#open.delete(node);
    this.#lines = lines;
    this.#active = Math.min(this.#active, Math.max(0, lines.length - 1));
    this.#draw();
  }

  #parts(view: NodeView, depth: number, blob: Blob): Line[] {
    const parts = this.#open.get(view.node);
    if (!parts) return [{ key: `${view.node}/…`, node: view.node, depth, says: "Reading its parts…" }];
    return parts.flatMap(({ node_index, part_name }) => [
      { key: `${view.node}/${node_index}`, node: view.node, depth, says: `${part_name ?? `Part ${node_index}`}, part`, pick: chosen({ asset: blob }, node_index, part_name) },
      ...this.#to.faces(blob, node_index).map((surface) => ({ key: `${view.node}/${node_index}/${surface.index}`, node: view.node, depth: depth + 1, says: `Face ${surface.index}, ${surface.form}`, pick: chosen({ asset: blob }, node_index, part_name, surface) })),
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
        const row = el("li", { id: `cv-row-${line.key}`, role: "option", "aria-selected": String(line.pick === undefined && selected.has(line.node)), "aria-posinset": String(first + nth + 1), "aria-setsize": String(this.#lines.length), "aria-level": String(line.depth + 1), class: first + nth === this.#active ? "cv-active" : undefined }, line.says);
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
    } else if (event.key === "ArrowRight" && line.blob !== undefined && !this.#open.has(line.node)) {
      event.preventDefault();
      void this.#listParts(line.node, line.blob);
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
    this.#to.choose(line.node, line.pick);
    this.#draw();
  }

  async #listParts(node: NodeId, blob: Blob): Promise<void> {
    this.#open.set(node, undefined);
    this.draw();
    const parts = await this.#to.parts(blob).catch(() => []);
    if (!this.#open.has(node)) return;
    this.#open.set(node, parts);
    this.draw();
  }
}
