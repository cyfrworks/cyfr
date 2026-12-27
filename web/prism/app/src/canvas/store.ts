// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// One thread's canvas as this screen holds it. It is read in pages and
// followed as a stream, and one rule merges the two: of each node, only what
// is told at a higher revision than the last is taken. What a hand changes
// shows at once and is withdrawn where the home did not keep it, and what a
// person types into a form stays here until they send it.

import { Refused } from "../kernel.ts";
import type { Asset, AssetId, Batch, By, CanvasPort, Did, Digest, Filled, FormField, Newer, NodeId, NodeView, Op, Operations, Rect, Revision, Value } from "./types.ts";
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
  /** Counts what its person did to it: an answer to an earlier sending leaves what was typed since. */
  edits: number;
  trouble?: string;
}

/** The control a person had in front of them: which node of that name, and the face it showed. */
export interface Seen {
  made: Revision;
  face: Digest | undefined;
}

/** How an act ended. `over` is of an act whose reading ended before its answer came: nothing is made of it. */
export type Outcome = "acted" | "changed" | "refused" | "over";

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

/** A day as a form writes one: a year, a month and a day there is. */
function isDay(words: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(words)) return false;
  const day = new Date(`${words}T00:00:00Z`);
  // A month or a day there is none of is no date at all, or one of another day.
  return !Number.isNaN(day.getTime()) && day.toISOString().startsWith(words);
}
/** A figure as a form writes one: digits, with a point among them at most. */
const isFigure = (words: string): boolean => /^-?\d+(?:[.,]\d+)?$/.test(words.trim());
/**
 * Whether a value is one its field takes as it is now: of its kind and in
 * its form, of choices there are, and one alone where one is asked. What a
 * field could not show is never one it takes.
 */
const fits = (field: FormField, value: Value): boolean => {
  if ("yes" in value) return field.is === "yes_or_no";
  if ("picked" in value) return (field.is === "many" || (field.is === "one" && value.picked.length <= 1)) && value.picked.every((picked) => field.choices?.some((choice) => choice.key === picked));
  return field.is === "words" || (field.is === "figure" && isFigure(value.words)) || (field.is === "date" && isDay(value.words));
};
/** Whether a value is of the kind its field takes, whatever its form: what a person is still typing is. */
const takes = (field: FormField, value: Value): boolean => ("words" in value ? field.is === "words" || field.is === "figure" || field.is === "date" : fits(field, value));
const empty = (value: Value | undefined): boolean => value === undefined || ("words" in value && value.words === "") || ("picked" in value && value.picked.length === 0);
const quiet = (): Told => ({ nodes: new Set(), moved: new Set(), remade: new Set(), all: false });

interface Held {
  rect: Rect;
  /** Which holding this is: an answer to an earlier one leaves it. */
  nth: number;
  /** The revision that brings what was written, once the home has said it. */
  until: Revision;
}

/** Edits that go to the home as one batch. */
interface Folded {
  ops: Op[];
  /** The revision that was on the screen when the first of them was made. */
  base: Revision;
  /** Whether each of them changes only the nodes it names. */
  plain: boolean;
  /** Each node they change: which node of that name it was, and which holding showed the edit. */
  nodes: Map<NodeId, { made: Revision | undefined; nth: number }>;
}

const target = (op: Op): NodeId | undefined => ("add" in op ? op.add.node : "set" in op ? op.set.node : "place" in op ? op.place.node : "remove" in op ? op.remove : undefined);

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
  /** Reads of this reading whose answers are not merged yet. */
  #reads = 0;
  #stop: (() => void) | undefined;
  #ended = false;
  #nth = 0;
  #next: Folded | undefined;
  /** The reading whose batch is on its way, if one is. */
  #flying: number | undefined;

  constructor(port: CanvasPort, thread: string, noticed: (notice: Notice) => void = () => {}) {
    this.#port = port;
    this.thread = thread;
    this.#noticed = noticed;
  }

  /** Which reading this is: what was begun under another number is of a reading that is over. */
  get reading(): number {
    return this.#reading;
  }

  /** Hears of every change from now on. Returns what ends the hearing. */
  watch(watcher: (told: Told) => void): () => void {
    this.#watchers.add(watcher);
    return () => void this.#watchers.delete(watcher);
  }

  /**
   * Begins a reading: from the first page, with nothing kept. What an
   * earlier reading read, held, typed, queued or sent on its way is not this
   * one's.
   */
  open(): void {
    if (this.#ended) return;
    const reading = this.#halt();
    this.#nodes.clear();
    this.#assets.clear();
    this.#told.clear();
    this.#drafts.clear();
    this.#inside = undefined;
    this.revision = 0;
    this.standing = "reading";
    this.trouble = undefined;
    this.#say({ ...quiet(), all: true });
    void this.#pages(reading);
  }

  /** Nobody looks at it any more. */
  end(): void {
    this.#halt();
    this.#ended = true;
    this.#watchers.clear();
  }

  /** Ends the reading there is: its stream, and every read, edit and holding of it. Answers the number of what comes next. */
  #halt(): number {
    this.#stop?.();
    this.#stop = undefined;
    this.#held.clear();
    this.#next = undefined;
    this.#flying = undefined;
    this.#reads = 0;
    this.#inside = undefined;
    return ++this.#reading;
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

  /** Every asset of the canvas, in the order of their names. */
  assets(): Asset[] {
    return [...this.#assets.values()].sort((one, other) => (one.asset < other.asset ? -1 : 1));
  }

  // ── reading and following ────────────────────────────────────

  async #pages(reading: number): Promise<void> {
    try {
      for (let after: string | undefined, first = true; ; first = false) {
        const answer = await this.#read(reading, after === undefined ? { thread: this.thread } : { thread: this.thread, after }, (said) => {
          if (!("canvas" in said)) return "none" as const;
          const { revision, nodes, assets, next } = said.canvas;
          if (next !== undefined && (nodes.length === 0 || next === after)) return "empty" as const;
          this.#merge(revision, nodes, [], assets);
          if (first) this.#follow(reading, revision);
          return { next };
        });
        // The reading may have ended in the moment its page was merged: no further page of it is asked for.
        if (answer === undefined || reading !== this.#reading) return;
        if (answer === "none") return this.#fault("Your CYFR answered with something that is no canvas.");
        if (answer === "empty") return this.#fault("Your CYFR sent a page with nothing in it. Open the canvas again.");
        if (answer.next === undefined) break;
        after = answer.next;
      }
      // The reading may have ended while its last page was on its way back.
      if (reading !== this.#reading) return;
      this.standing = "live";
      this.#forget();
      this.#say(quiet());
    } catch (error) {
      if (reading !== this.#reading) return;
      this.#over(why(error, "This canvas could not be read. Open it again."));
    }
  }

  /**
   * One read of this reading's, and what is made of its answer. A removal's
   * revision is kept until the answer is merged, so no read on its way can
   * bring a node back. Resolves to nothing when the reading is over.
   */
  async #read<Is>(reading: number, args: Operations["canvas.read"]["args"], take: (answer: Operations["canvas.read"]["answer"]) => Is): Promise<Is | undefined> {
    this.#reads++;
    try {
      const answer = await this.#port.call("canvas.read", args);
      return reading === this.#reading ? take(answer) : undefined;
    } finally {
      if (reading === this.#reading) {
        this.#reads--;
        this.#forget();
      }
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
      if (was && was.made !== view.made) remade.add(view.node);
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
      this.#drafts.delete(node);
    }
    // Nothing a hand held or queued for a node carries over to another of its name.
    for (const node of remade) {
      this.#held.delete(node);
      this.#unqueue(node);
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
    this.#halt();
    this.standing = "fault";
    this.trouble = says;
    this.#say(quiet());
  }

  /** The reading is over: nothing that was on its way changes anything, and nothing is read until it is opened again. */
  #over(says: string): void {
    this.#halt();
    this.standing = "over";
    this.trouble = says;
    this.#say(quiet());
  }

  #say(told: Told): void {
    if (this.#ended) return;
    for (const watcher of [...this.#watchers]) watcher(told);
  }

  #touched(...nodes: NodeId[]): void {
    this.#say({ ...quiet(), nodes: new Set(nodes) });
  }

  #moved(...nodes: NodeId[]): void {
    this.#inside = undefined;
    this.#say({ ...quiet(), moved: new Set(nodes) });
  }

  // ── a hand's edits ───────────────────────────────────────────

  /** Shows a node where a hand holds it, before it is let go. Without a rectangle, it is back where the home has it. */
  hold(node: NodeId, rect: Rect | undefined): void {
    if (rect && this.#nodes.has(node)) this.#held.set(node, { rect, nth: ++this.#nth, until: Number.POSITIVE_INFINITY });
    else this.#held.delete(node);
    this.#moved(node);
  }

  /**
   * Writes `ops` against the revision on the screen. `seen` says which node
   * of its name each one was when the hand began; without it, the one there
   * is now. An edit of a node that is another by now, or gone, is not
   * written. One batch is on its way at a time, and what is written
   * meanwhile goes in the next.
   */
  write(ops: Op[], seen: ReadonlyMap<NodeId, Revision> = new Map()): void {
    const nodes = ops.flatMap((op) => target(op) ?? []);
    if (this.away || this.standing !== "live") {
      for (const node of nodes) this.#held.delete(node);
      this.#moved(...nodes);
      return this.#noticed({ says: this.away ? AWAY : "This canvas is not being followed. Nothing was changed." });
    }
    for (const op of ops) {
      const node = target(op);
      const made = node === undefined || "add" in op ? undefined : this.#nodes.get(node)?.made;
      if (node !== undefined && !("add" in op) && (made === undefined || made !== (seen.get(node) ?? made))) {
        this.#held.delete(node);
        this.#moved(node);
        this.#noticed({ node, says: `Your change was not kept: ${whyNot(made === undefined ? "gone" : "kind")}.` });
        continue;
      }
      this.#next ??= { ops: [], base: this.revision, plain: true, nodes: new Map() };
      if ("remove" in op || "undo" in op || "bring" in op) this.#next.plain = false;
      const earlier = "set" in op ? this.#next.ops.find((folded) => "set" in folded && folded.set.node === op.set.node) : undefined;
      if (earlier && "set" in earlier && "set" in op) Object.assign(earlier.set, op.set);
      else this.#next.ops.push(op);
      if (node !== undefined) this.#next.nodes.set(node, { made, nth: this.#held.get(node)?.nth ?? 0 });
    }
    if (this.#flying === undefined) void this.#fly();
  }

  /** Takes what is queued for a node out of the batch that waits. */
  #unqueue(node: NodeId): void {
    if (!this.#next?.nodes.delete(node)) return;
    this.#next.ops = this.#next.ops.filter((op) => target(op) !== node);
    if (this.#next.ops.length === 0) this.#next = undefined;
    this.#noticed({ node, says: `Your change was not kept: ${whyNot(this.#nodes.has(node) ? "kind" : "gone")}.` });
  }

  async #fly(): Promise<void> {
    const batch = this.#next;
    if (!batch) return;
    this.#next = undefined;
    const reading = this.#reading;
    /** Takes back what this batch showed, where nothing newer is held there. */
    const withdraw = () => {
      for (const [node, { nth }] of batch.nodes) if (this.#held.get(node)?.nth === nth) this.#held.delete(node);
      this.#moved(...batch.nodes.keys());
    };
    // The home may have gone out of reach since the edit was made.
    if (this.away || this.standing !== "live") {
      withdraw();
      return this.#noticed({ says: AWAY });
    }
    this.#flying = reading;
    try {
      const answer = await this.#port.call("canvas.apply", { thread: this.thread, base: batch.base, ops: batch.ops });
      if (reading !== this.#reading) return;
      if ("applied" in answer) {
        for (const [node, { nth }] of batch.nodes) {
          const held = this.#held.get(node);
          if (held?.nth === nth) held.until = answer.applied.revision;
        }
        // What waits was made over this edit. It goes out against this edit's revision only where that is the very
        // next one after the revision both were made at, and this edit changed nothing but the nodes it names: then
        // nothing happened between that this screen did not make. Otherwise something unseen may lie between, and
        // what waits keeps the revision it was made at, for the home to say what was newer.
        const waits = this.#next as Folded | undefined;
        if (waits && batch.plain && waits.base === batch.base && answer.applied.revision === batch.base + 1) waits.base = answer.applied.revision;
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
      if (this.#flying === reading && reading === this.#reading) {
        this.#flying = undefined;
        if (this.#next) void this.#fly();
      }
    }
  }

  /** Reads `nodes` again, as the home has them now. */
  async #again(reading: number, nodes: NodeId[]): Promise<void> {
    try {
      for (let after: string | undefined; ; ) {
        const next = await this.#read(reading, { thread: this.thread, of: { nodes }, ...(after === undefined ? {} : { after }) }, (said) => {
          if (!("canvas" in said)) return undefined;
          this.#merge(said.canvas.revision, said.canvas.nodes, [], said.canvas.assets);
          return said.canvas.next === after || said.canvas.nodes.length === 0 ? undefined : said.canvas.next;
        });
        if (next === undefined) return;
        after = next;
      }
    } catch {
      // The stream brings them.
    }
  }

  // ── controls ─────────────────────────────────────────────────

  /**
   * Says what a person did with a control. `seen` is the control they had in
   * front of them: where the node is another by now, or has another face,
   * nothing is said.
   */
  async act(node: NodeId, seen: Seen, did: Did): Promise<Outcome> {
    const view = this.#nodes.get(node);
    if (!view || view.made !== seen.made || seen.face === undefined || view.face !== seen.face) return "changed";
    if (this.away || this.standing !== "live") {
      this.#noticed({ node, says: AWAY });
      return "refused";
    }
    const reading = this.#reading;
    try {
      const answer = await this.#port.call("canvas.act", { thread: this.thread, node, seen: seen.face, did });
      // An answer for a reading that is over says nothing of the one there is now.
      if (reading !== this.#reading) return "over";
      if ("acted" in answer) return "acted";
      if (this.revision < answer.changed.revision) await this.#again(reading, [node]);
      if (reading !== this.#reading) return "over";
      this.#touched(node);
      return "changed";
    } catch (error) {
      if (reading !== this.#reading) return "over";
      this.#noticed({ node, says: why(error, "That could not be said.") });
      return "refused";
    }
  }

  draft(node: NodeId): Draft | undefined {
    return this.#drafts.get(node);
  }

  /**
   * Keeps what a person typed or chose, here and nowhere else. Without a
   * value, the field is empty again. `seen` is the form they typed into:
   * what was typed into a node that is another by now is nobody's, and what
   * was typed into a form that has changed since is kept only where the form
   * as it is now takes it, marked as written for an earlier one.
   */
  fill(node: NodeId, seen: Seen, key: string, value: Value | undefined): void {
    const view = this.#nodes.get(node);
    if (!view || view.made !== seen.made) return;
    const field = propsOf(view, "form")?.fields?.find((one) => one.key === key);
    const earlier = view.face !== seen.face;
    let draft = this.#drafts.get(node);
    if (!draft) this.#drafts.set(node, (draft = { made: view.made, face: view.face, values: {}, labels: {}, earlier: false, unsent: [], sending: false, edits: 0 }));
    draft.edits++;
    delete draft.trouble;
    if (earlier) draft.earlier = true;
    // What is typed into the form as it stands is kept as it is typed. What was typed into an earlier one stays only where the form now takes it whole.
    if (!field || (value !== undefined && !(earlier ? fits : takes)(field, value))) {
      if (!earlier) return;
      // The form has no such question any more, or asks it another way.
      if (value !== undefined && !empty(value)) draft.unsent.push({ label: draft.labels[key] ?? field?.label ?? key, value });
      return this.#touched(node);
    }
    if (value === undefined) delete draft.values[key];
    else draft.values[key] = value;
    draft.labels[key] = field.label;
    if (earlier) this.#touched(node);
  }

  /** Forgets what was listed as not sent. */
  dismiss(node: NodeId): void {
    const draft = this.#drafts.get(node);
    if (!draft) return;
    draft.unsent = [];
    draft.earlier = false;
    draft.edits++;
    this.#touched(node);
  }

  /** Sends a form: every field at once, as one act. A form that changed since it was drawn is not sent by that press. */
  async send(node: NodeId, seen: Seen): Promise<Outcome> {
    const view = this.#nodes.get(node);
    if (!view || view.made !== seen.made) return "changed";
    const fields = propsOf(view, "form")?.fields ?? [];
    const draft = this.#drafts.get(node) ?? { made: view.made, face: view.face, values: {}, labels: {}, earlier: false, unsent: [], sending: false, edits: 0 };
    if (draft.sending) return "refused";
    this.#drafts.set(node, draft);
    if (view.face !== seen.face) {
      draft.earlier = true;
      this.#touched(node);
      return "changed";
    }
    // Only what the form as it is now asks, in a way it takes, is sent.
    let unfit = false;
    const misformed: string[] = [];
    for (const [key, value] of Object.entries(draft.values)) {
      const field = fields.find((one) => one.key === key);
      if (field && (fits(field, value) || empty(value))) continue;
      // What its person typed here, into this question, stays for them to mend. Anything else is no answer to it.
      if (field && takes(field, value)) {
        misformed.push(`${field.label} is not a ${field.is === "date" ? "day" : "figure"}`);
        continue;
      }
      draft.unsent.push({ label: draft.labels[key] ?? key, value });
      delete draft.values[key];
      draft.earlier = unfit = true;
    }
    const missing = fields.filter((field) => field.needed && empty(draft.values[field.key]));
    if (unfit) draft.trouble = "Some answers no longer fit this form. Read it over, then send.";
    else if (misformed.length > 0) draft.trouble = `${misformed.join(", ")}.`;
    else if (missing.length > 0) draft.trouble = `Still needed: ${missing.map(({ label }) => label).join(", ")}.`;
    else delete draft.trouble;
    if (draft.trouble !== undefined) {
      this.#touched(node);
      return "refused";
    }
    const sent: Filled[] = fields.flatMap(({ key }) => (empty(draft.values[key]) ? [] : [{ key, value: draft.values[key] as Value }]));
    const edits = draft.edits;
    const reading = this.#reading;
    draft.sending = true;
    this.#touched(node);
    const outcome = await this.act(node, seen, { sent });
    draft.sending = false;
    // The reading may have ended since the answer came: nothing is made of it, and what was typed stays.
    if (reading !== this.#reading) return "over";
    // What was typed since, or into another node of this name, is not what was sent.
    const still = this.#drafts.get(node) === draft;
    if (outcome === "acted" && still && draft.edits === edits) this.#drafts.delete(node);
    else if (outcome === "changed") draft.earlier = true;
    if (still) this.#touched(node);
    return outcome;
  }

  /** Lays a draft against a form as it is now: what its fields take stays in it, and the rest is listed as not sent. */
  #lay(view: NodeView): void {
    const draft = this.#drafts.get(view.node);
    if (!draft) return;
    if (draft.made !== view.made) return void this.#drafts.delete(view.node);
    if (draft.face === view.face) return;
    const fields = propsOf(view, "form")?.fields ?? [];
    for (const [key, value] of Object.entries(draft.values)) {
      const field = fields.find((one) => one.key === key);
      const label = draft.labels[key] ?? key;
      if (field) draft.labels[key] = field.label;
      if (field && fits(field, value)) continue;
      // Of several choices, those the field still has stay where it still takes several.
      const still = field?.is === "many" && "picked" in value ? value.picked.filter((picked) => field.choices?.some((choice) => choice.key === picked)) : [];
      const lost = "picked" in value ? { picked: value.picked.filter((picked) => !still.includes(picked)) } : value;
      draft.unsent.push({ label, value: lost });
      if (still.length > 0) draft.values[key] = { picked: still };
      else delete draft.values[key];
    }
    draft.face = view.face;
    draft.earlier = true;
    draft.edits++;
  }
}
