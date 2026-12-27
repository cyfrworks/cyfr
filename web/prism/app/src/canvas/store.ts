// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// One thread's canvas as this screen holds it. It is read in pages and
// followed as a stream, and one rule merges the two: of each node, only what
// is told at a higher revision than the last is taken. What a hand changes
// shows at once and is withdrawn where the home did not keep it, and what a
// person types into a form stays here until they send it.

import { Refused } from "../kernel.ts";
import type { Asset, AssetId, Batch, By, CanvasPort, Did, Digest, Filled, FormField, Newer, NodeId, NodeView, Op, Rect, Revision, Value } from "./types.ts";
import { propsOf } from "./types.ts";

/** Reading its pages, following, ended, or told something no home says. */
export type Standing = "reading" | "live" | "over" | "fault";

/** What a watcher is told changed. */
export interface Told {
  /** Nodes that are drawn anew, or no more. */
  nodes: ReadonlySet<NodeId>;
  /** Nodes that only stand somewhere else: a hand holds them, or let them go. */
  moved: ReadonlySet<NodeId>;
  /** IDs that name another node now, or none: nothing local carries over. */
  remade: ReadonlySet<NodeId>;
  /** The reading began again: nothing of the document was kept. */
  all: boolean;
}

/** Something a person is told once: an edit that was not kept, and why. */
export interface Notice {
  node?: NodeId;
  by?: By;
  says: string;
}

/** What a person has typed into a form and not sent. */
export interface Draft {
  made: Revision;
  /** The face it was last laid against. */
  face: Digest | undefined;
  values: Record<string, Value>;
  labels: Record<string, string>;
  /** It was written for an earlier form: the person reads it over before sending. */
  earlier: boolean;
  /** Values whose fields are gone. They are not sent. */
  unsent: { label: string; value: Value }[];
  sending: boolean;
  trouble?: string;
}

/** How an act ended. */
export type Outcome = "acted" | "changed" | "refused";

const WHAT: Record<string, string> = {
  gone: "it was removed",
  there: "something of that name is there already",
  place: "it was moved somewhere else",
  kind: "it became something else",
  locked: "it was locked",
};
/** Why an edit was not kept, in the words of what was newer. */
export const whyNot = (what: string): string => WHAT[what] ?? `its ${what.replaceAll(/[._]/g, " ")} was changed meanwhile`;

const why = (error: unknown, otherwise: string): string => (error instanceof Refused ? error.message : otherwise);
const AWAY = "Your CYFR cannot be reached. Nothing was changed.";

const fits = (field: FormField, value: Value): boolean => {
  if ("yes" in value) return field.is === "yes_or_no";
  if ("picked" in value) return field.is === "one" || field.is === "many";
  return field.is === "words" || field.is === "figure" || field.is === "date";
};

interface Held {
  rect: Rect;
  /** Which holding this is: an answer to an earlier one leaves it. */
  nth: number;
  /** The revision that brings what was written, once the home has said it. */
  until: Revision;
}

export class CanvasStore {
  readonly thread: string;
  /** The highest revision this screen was told of. */
  revision: Revision = 0;
  standing: Standing = "reading";
  trouble: string | undefined;
  /** The home cannot be reached: what is here is read, and nothing is written. */
  away = false;

  readonly #port: CanvasPort;
  readonly #watchers = new Set<(told: Told) => void>();
  readonly #noticed: (notice: Notice) => void;
  readonly #nodes = new Map<NodeId, NodeView>();
  readonly #assets = new Map<AssetId, Asset>();
  /** The highest revision each ID was told anything at, a removal's included. */
  readonly #told = new Map<NodeId, Revision>();
  readonly #drafts = new Map<NodeId, Draft>();
  readonly #held = new Map<NodeId, Held>();
  #inside: Map<NodeId | undefined, NodeView[]> | undefined;
  /** Each reading has its own number: what an earlier one asked for is dropped. */
  #reading = 0;
  /** Reads whose answers are still on their way. */
  #reads = 0;
  #stop: (() => void) | undefined;
  #ended = false;
  #nth = 0;
  #next: { ops: Op[]; nodes: Map<NodeId, number> } | undefined;
  #flying = false;

  constructor(port: CanvasPort, thread: string, noticed: (notice: Notice) => void = () => {}) {
    this.#port = port;
    this.thread = thread;
    this.#noticed = noticed;
  }

  /** Hears of every change from now on. Returns what ends the hearing. */
  watch(watcher: (told: Told) => void): () => void {
    this.#watchers.add(watcher);
    return () => void this.#watchers.delete(watcher);
  }

  /** Begins a reading: from the first page, with nothing kept. */
  open(): void {
    if (this.#ended) return;
    const reading = ++this.#reading;
    this.#stop?.();
    this.#stop = undefined;
    this.#nodes.clear();
    this.#assets.clear();
    this.#told.clear();
    this.#held.clear();
    this.#next = undefined;
    this.#inside = undefined;
    this.revision = 0;
    this.standing = "reading";
    this.trouble = undefined;
    this.#say({ nodes: new Set(), moved: new Set(), remade: new Set(), all: true });
    void this.#pages(reading);
  }

  /** Nobody looks at it any more. */
  end(): void {
    this.#ended = true;
    this.#reading++;
    this.#stop?.();
    this.#stop = undefined;
    this.#watchers.clear();
  }

  // ── the document ─────────────────────────────────────────────

  /** A node as it is shown: where a hand holds it, there. */
  view(node: NodeId): NodeView | undefined {
    const view = this.#nodes.get(node);
    const held = this.#held.get(node);
    return view && held ? { ...view, rect: held.rect } : view;
  }

  get size(): number {
    return this.#nodes.size;
  }

  /** What `container` holds, or the board itself, in their order. */
  inside(container?: NodeId): readonly NodeView[] {
    if (!this.#inside) {
      this.#inside = new Map();
      for (const view of this.#nodes.values()) {
        const shown = this.view(view.node) as NodeView;
        const among = this.#inside.get(view.inside);
        if (among) among.push(shown);
        else this.#inside.set(view.inside, [shown]);
      }
      for (const among of this.#inside.values()) among.sort((one, other) => one.order - other.order || (one.node < other.node ? -1 : 1));
    }
    return this.#inside.get(container) ?? [];
  }

  /** Every node, a container before what it holds. */
  *outline(container?: NodeId, depth = 0): Generator<{ view: NodeView; depth: number }> {
    for (const view of this.inside(container)) {
      yield { view, depth };
      yield* this.outline(view.node, depth + 1);
    }
  }

  /** Where a node is on the board: its rectangle, out of its containers' spaces. */
  place(node: NodeId): Rect | undefined {
    const view = this.view(node);
    if (!view?.rect) return undefined;
    let { x, y } = view.rect;
    for (let above = view.inside, depth = 0; above !== undefined && depth < 16; depth++) {
      const holder = this.view(above);
      if (!holder?.rect) return undefined;
      x += holder.rect.x;
      y += holder.rect.y;
      above = holder.inside;
    }
    return { x, y, w: view.rect.w, h: view.rect.h };
  }

  asset(asset: AssetId | undefined): Asset | undefined {
    return asset === undefined ? undefined : this.#assets.get(asset);
  }

  // ── reading and following ────────────────────────────────────

  async #pages(reading: number): Promise<void> {
    try {
      for (let after: string | undefined, first = true; ; first = false) {
        const answer = await this.#read(reading, after === undefined ? { thread: this.thread } : { thread: this.thread, after });
        if (answer === undefined) return;
        if (!("canvas" in answer)) return this.#fault("Your CYFR answered with something that is no canvas.");
        const { revision, nodes, assets, next } = answer.canvas;
        if (next !== undefined && (nodes.length === 0 || next === after)) return this.#fault("Your CYFR sent a page with nothing in it. Open the canvas again.");
        this.#merge(revision, nodes, [], assets);
        if (first) this.#follow(reading, revision);
        if (next === undefined) break;
        after = next;
      }
      this.standing = "live";
      for (const node of [...this.#drafts.keys()]) if (!this.#nodes.has(node)) this.#drafts.delete(node);
      this.#forget();
      this.#say({ nodes: new Set(), moved: new Set(), remade: new Set(), all: false });
    } catch (error) {
      if (reading !== this.#reading) return;
      this.#over(why(error, "This canvas could not be read. Open it again."));
    }
  }

  /** One read of this reading's. Resolves to nothing when another reading began meanwhile. */
  async #read(reading: number, args: Parameters<CanvasPort["call"]>[1] & { thread: string }) {
    this.#reads++;
    try {
      const answer = await this.#port.call("canvas.read", args);
      return reading === this.#reading ? answer : undefined;
    } finally {
      this.#reads--;
      if (reading === this.#reading) this.#forget();
    }
  }

  #follow(reading: number, after: Revision): void {
    this.#stop = this.#port.sub(
      "canvas.changes",
      { thread: this.thread },
      {
        item: (change) => {
          if (reading !== this.#reading) return;
          if ("reread" in change) return this.open();
          const { revision, nodes, gone, assets } = change.batch;
          this.#merge(revision, nodes, gone, assets);
        },
        end: (reason) => {
          if (reading !== this.#reading) return;
          this.#stop = undefined;
          if (reason === "gap" || reason === "activation_changed") return this.open();
          this.#over(reason === "revoked" ? "You are in this thread no more." : "This canvas cannot be followed any further. Open it again.");
        },
      },
      String(after),
    );
  }

  /** The one rule: a view or a removal is taken only at a higher revision than its ID was last told at. */
  #merge(revision: Revision, nodes: readonly NodeView[], gone: Batch["gone"], assets: readonly Asset[]): void {
    const changed = new Set<NodeId>();
    const remade = new Set<NodeId>();
    for (const asset of assets) this.#assets.set(asset.asset, asset);
    for (const view of nodes) {
      if (view.changed <= (this.#told.get(view.node) ?? -1)) continue;
      const was = this.#nodes.get(view.node);
      if (was && was.made !== view.made) {
        remade.add(view.node);
        this.#held.delete(view.node);
      }
      this.#told.set(view.node, view.changed);
      this.#nodes.set(view.node, view);
      changed.add(view.node);
      this.#lay(view);
    }
    for (const { node, at } of gone) {
      if (at <= (this.#told.get(node) ?? -1)) continue;
      this.#told.set(node, at);
      if (!this.#nodes.delete(node)) continue;
      changed.add(node);
      remade.add(node);
      this.#held.delete(node);
      this.#drafts.delete(node);
    }
    if (revision > this.revision) this.revision = revision;
    const moved = new Set<NodeId>();
    for (const [node, held] of this.#held) {
      if (held.until > this.revision) continue;
      this.#held.delete(node);
      moved.add(node);
    }
    this.#forget();
    if (changed.size > 0 || moved.size > 0) this.#inside = undefined;
    this.#say({ nodes: changed, moved, remade, all: false });
  }

  /** A removal's revision is kept only while a page or a read could still bring the node back. */
  #forget(): void {
    if (this.standing !== "live" || this.#reads > 0) return;
    for (const node of this.#told.keys()) if (!this.#nodes.has(node)) this.#told.delete(node);
  }

  #fault(says: string): void {
    this.#stop?.();
    this.#stop = undefined;
    this.#reading++;
    this.standing = "fault";
    this.trouble = says;
    this.#say({ nodes: new Set(), moved: new Set(), remade: new Set(), all: false });
  }

  #over(says: string): void {
    this.standing = "over";
    this.trouble = says;
    this.#say({ nodes: new Set(), moved: new Set(), remade: new Set(), all: false });
  }

  #say(told: Told): void {
    if (this.#ended) return;
    for (const watcher of [...this.#watchers]) watcher(told);
  }

  #touched(...nodes: NodeId[]): void {
    this.#say({ nodes: new Set(nodes), moved: new Set(), remade: new Set(), all: false });
  }

  #moved(...nodes: NodeId[]): void {
    this.#inside = undefined;
    this.#say({ nodes: new Set(), moved: new Set(nodes), remade: new Set(), all: false });
  }

  // ── a hand's edits ───────────────────────────────────────────

  /** Shows a node where a hand holds it, before it is let go. Without a rectangle, it is back where the home has it. */
  hold(node: NodeId, rect: Rect | undefined): void {
    if (rect) this.#held.set(node, { rect, nth: ++this.#nth, until: Number.POSITIVE_INFINITY });
    else this.#held.delete(node);
    this.#moved(node);
  }

  /**
   * Writes `ops` against the revision on the screen. One batch is on its way
   * at a time, and what is written meanwhile goes in the next.
   */
  write(ops: Op[]): void {
    const nodes = ops.flatMap((op) => ("add" in op ? [op.add.node] : "set" in op ? [op.set.node] : "place" in op ? [op.place.node] : "remove" in op ? [op.remove] : []));
    if (this.away || this.standing !== "live") {
      for (const node of nodes) this.#held.delete(node);
      this.#moved(...nodes);
      return this.#noticed({ says: this.away ? AWAY : "This canvas is not being followed. Nothing was changed." });
    }
    this.#next ??= { ops: [], nodes: new Map() };
    for (const op of ops) {
      const earlier = "set" in op ? this.#next.ops.find((folded) => "set" in folded && folded.set.node === op.set.node) : undefined;
      if (earlier && "set" in earlier && "set" in op) Object.assign(earlier.set, op.set);
      else this.#next.ops.push(op);
    }
    for (const node of nodes) this.#next.nodes.set(node, this.#held.get(node)?.nth ?? 0);
    if (!this.#flying) void this.#fly();
  }

  async #fly(): Promise<void> {
    const batch = this.#next;
    if (!batch) return;
    this.#next = undefined;
    this.#flying = true;
    const reading = this.#reading;
    /** Takes back what this batch showed, where nothing newer is held there. */
    const withdraw = () => {
      for (const [node, nth] of batch.nodes) if (this.#held.get(node)?.nth === nth) this.#held.delete(node);
      this.#moved(...batch.nodes.keys());
    };
    try {
      const answer = await this.#port.call("canvas.apply", { thread: this.thread, base: this.revision, ops: batch.ops });
      if (reading !== this.#reading) return;
      if ("applied" in answer) {
        for (const [node, nth] of batch.nodes) {
          const held = this.#held.get(node);
          if (held?.nth === nth) held.until = answer.applied.revision;
        }
        this.#merge(this.revision, [], [], []);
      } else if ("changed" in answer) {
        withdraw();
        const { revision, newer, more } = answer.changed;
        for (const { node, what, by } of newer) this.#noticed({ node, by, says: `Your change was not kept: ${whyNot(what)}.` });
        if (more > 0) this.#noticed({ says: `${more} more of your changes were not kept.` });
        if (more > 0 || this.revision < revision) await this.#again(reading, [...new Set([...batch.nodes.keys(), ...newer.map(({ node }: Newer) => node)])]);
      } else {
        withdraw();
        this.#noticed({ says: "Your change was not made." });
      }
    } catch (error) {
      if (reading !== this.#reading) return;
      withdraw();
      this.#noticed({ says: why(error, "Your change could not be made.") });
    } finally {
      this.#flying = false;
      if (reading === this.#reading && this.#next) void this.#fly();
    }
  }

  /** Reads `nodes` again, as the home has them now. */
  async #again(reading: number, nodes: NodeId[]): Promise<void> {
    try {
      for (let after: string | undefined; ; ) {
        const answer = await this.#read(reading, { thread: this.thread, of: { nodes }, ...(after === undefined ? {} : { after }) });
        if (answer === undefined || !("canvas" in answer)) return;
        this.#merge(answer.canvas.revision, answer.canvas.nodes, [], answer.canvas.assets);
        if (answer.canvas.next === undefined || answer.canvas.next === after || answer.canvas.nodes.length === 0) return;
        after = answer.canvas.next;
      }
    } catch {
      // The stream brings them.
    }
  }

  // ── controls ─────────────────────────────────────────────────

  /**
   * Says what a person did with a control. `seen` is the face of the view
   * they had in front of them: where the control has another now, nothing is
   * said.
   */
  async act(node: NodeId, seen: Digest | undefined, did: Did): Promise<Outcome> {
    const view = this.#nodes.get(node);
    if (!view || seen === undefined || view.face !== seen) return "changed";
    if (this.away || this.standing !== "live") {
      this.#noticed({ node, says: AWAY });
      return "refused";
    }
    const reading = this.#reading;
    try {
      const answer = await this.#port.call("canvas.act", { thread: this.thread, node, seen, did });
      if ("acted" in answer) return "acted";
      if (reading === this.#reading && this.revision < answer.changed.revision) await this.#again(reading, [node]);
      this.#touched(node);
      return "changed";
    } catch (error) {
      this.#noticed({ node, says: why(error, "That could not be said.") });
      return "refused";
    }
  }

  draft(node: NodeId): Draft | undefined {
    return this.#drafts.get(node);
  }

  /** Keeps what a person typed or chose, here and nowhere else. Without a value, the field is empty again. */
  fill(node: NodeId, key: string, value: Value | undefined): void {
    const view = this.#nodes.get(node);
    const field = view && propsOf(view, "form")?.fields?.find((one) => one.key === key);
    if (!view || !field) return;
    let draft = this.#drafts.get(node);
    if (!draft) this.#drafts.set(node, (draft = { made: view.made, face: view.face, values: {}, labels: {}, earlier: false, unsent: [], sending: false }));
    if (value === undefined) delete draft.values[key];
    else draft.values[key] = value;
    draft.labels[key] = field.label;
    delete draft.trouble;
  }

  /** Forgets what was listed as not sent. */
  dismiss(node: NodeId): void {
    const draft = this.#drafts.get(node);
    if (!draft) return;
    draft.unsent = [];
    draft.earlier = false;
    this.#touched(node);
  }

  /** Sends a form: every field at once, as one act. A form that changed since it was drawn is not sent by that press. */
  async send(node: NodeId, seen: Digest | undefined): Promise<Outcome> {
    const view = this.#nodes.get(node);
    const fields = (view && propsOf(view, "form")?.fields) ?? [];
    const draft = this.#drafts.get(node) ?? { made: view?.made ?? 0, face: view?.face, values: {}, labels: {}, earlier: false, unsent: [], sending: false };
    if (!view || draft.sending) return "refused";
    if (view.face !== seen) {
      draft.earlier = true;
      this.#touched(node);
      return "changed";
    }
    const empty = (value: Value | undefined) => value === undefined || ("words" in value && value.words === "") || ("picked" in value && value.picked.length === 0);
    const missing = fields.filter((field) => field.needed && empty(draft.values[field.key]));
    if (missing.length > 0) {
      draft.trouble = `Still needed: ${missing.map(({ label }) => label).join(", ")}.`;
      this.#drafts.set(node, draft);
      this.#touched(node);
      return "refused";
    }
    const sent: Filled[] = fields.flatMap(({ key }) => (empty(draft.values[key]) ? [] : [{ key, value: draft.values[key] as Value }]));
    draft.sending = true;
    delete draft.trouble;
    this.#drafts.set(node, draft);
    this.#touched(node);
    const outcome = await this.act(node, seen, { sent });
    draft.sending = false;
    if (outcome === "acted") this.#drafts.delete(node);
    else if (outcome === "changed") draft.earlier = true;
    this.#touched(node);
    return outcome;
  }

  /** Lays a draft against a form as it is now: what has a field stays in it, and what has none is listed as not sent. */
  #lay(view: NodeView): void {
    const draft = this.#drafts.get(view.node);
    if (!draft) return;
    if (draft.made !== view.made) return void this.#drafts.delete(view.node);
    if (draft.face === view.face) return;
    const fields = propsOf(view, "form")?.fields ?? [];
    for (const [key, value] of Object.entries(draft.values)) {
      const field = fields.find((one) => one.key === key);
      const label = draft.labels[key] ?? key;
      if (!field || !fits(field, value)) {
        draft.unsent.push({ label, value });
        delete draft.values[key];
      } else if ("picked" in value) {
        const still = value.picked.filter((picked) => field.choices?.some((choice) => choice.key === picked));
        const lost = value.picked.filter((picked) => !still.includes(picked));
        if (lost.length > 0) draft.unsent.push({ label, value: { picked: lost } });
        if (still.length > 0) draft.values[key] = { picked: still };
        else delete draft.values[key];
      }
      if (field) draft.labels[key] = field.label;
    }
    draft.face = view.face;
    draft.earlier = true;
  }
}
