// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// One thread's canvas as this screen holds it. It is read in pages and
// followed as a stream, and one rule merges the two: of each node, only what
// is told at a higher revision than the last is taken. What a hand changes
// shows at once and is withdrawn where the home did not keep it, and what a
// person types into a form stays here until they send it.

import { Refused } from "../kernel.ts";
import { isWithSession, stopped } from "../stopped.ts";
import type { Asset, AssetId, Batch, Blob, By, CanvasPort, Did, Filled, FormField, Material, Newer, NodeId, NodeView, Op, Operations, Placed, Revision, Value } from "./types.ts";
import { readChange } from "./reads.ts";
import { kindOf, propsOf } from "./types.ts";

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
  face: Blob | undefined;
  values: Map<string, Value>;
  labels: Map<string, string>;
  /** The choices each picked answer was picked among, by their words: an answer names a choice by its place among them. */
  choices: Map<string, readonly string[]>;
  /** It was written for an earlier form: the person reads it over before sending. */
  earlier: boolean;
  /** Answers whose questions are gone, as their person gave them. They are not sent. */
  unsent: { label: string; says: string }[];
  sending: boolean;
  /** Counts what its person did to it: an answer to an earlier sending leaves what was typed since. */
  edits: number;
  trouble?: string;
}

/** The control a person had in front of them: which node of that name, and the face it showed. */
export interface Seen {
  made: Revision;
  face: Blob | undefined;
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
export const whyNot = (what: string): string => WHAT[what] ?? `its ${what.replaceAll(/[._]/g, " ")} was changed in the meantime`;

const why = (error: unknown, otherwise: string): string => (error instanceof Refused ? error.message : otherwise);
const AWAY = "This CYFR can’t be reached. Nothing was changed.";
const UNFOLLOWED = "This canvas isn’t connected right now. Nothing was changed.";
const CHANGED = "This canvas changed in the meantime, and your change wasn’t made. Make it again.";
const LEFT = "That wasn’t undone: it was changed or used since.";
const LEFT_PART = "Some of that wasn’t undone: it was changed or used since.";
const UNANSWERED = "This CYFR didn’t say whether your change was made. Check whether it is there.";

/** A day as a form writes one: a year, a month and a day there is. */
function isDay(words: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(words)) return false;
  const day = new Date(`${words}T00:00:00Z`);
  // A month or a day there is none of is no date at all, or one of another day.
  return !Number.isNaN(day.getTime()) && day.toISOString().startsWith(words);
}
/** A figure as a form writes one: digits, with a sign before and a point among them at the most. */
const isFigure = (words: string): boolean => /^-?\d+(?:\.\d+)?$/.test(words);
/** What a field is called: its label, or its key where it has none. */
export const labelOf = (field: FormField): string => field.label ?? field.key;
/** An answer as its person gave it, in words. `among` are the choices a picked one was picked among. */
export const saidOf = (value: Value, among: readonly string[] = []): string => ("words" in value ? value.words : "picked" in value ? value.picked.map((at) => among[at] ?? `Choice ${at + 1}`).join(", ") : value.yes ? "Yes" : "No");
/**
 * Whether a value is one its field takes as it is now: of its kind and in
 * its form, of choices there are, and one alone where one is asked. What a
 * field could not show is never one it takes.
 */
const fits = (field: FormField, value: Value): boolean => {
  if ("yes" in value) return field.asks === "yes_or_no";
  if ("picked" in value) return (field.asks === "many" || (field.asks === "one" && value.picked.length <= 1)) && value.picked.every((at, nth) => Number.isInteger(at) && at >= 0 && at < (field.choices?.length ?? 0) && value.picked.indexOf(at) === nth);
  const words = value.words.trim();
  return field.asks === "words" || (field.asks === "figure" && isFigure(words)) || (field.asks === "date" && isDay(words));
};
/** Whether a value is of the kind its field takes, whatever its form: what a person is still typing is. */
const takes = (field: FormField, value: Value): boolean => ("words" in value ? field.asks === "words" || field.asks === "figure" || field.asks === "date" : fits(field, value));
const empty = (value: Value | undefined): boolean => value === undefined || ("words" in value && value.words.trim() === "") || ("picked" in value && value.picked.length === 0);
/** A picked answer among other choices than it was picked among: those of its words the field has now, by their place there, and the words it has no more. */
function carried(picked: readonly number[], from: readonly string[], to: readonly string[]): { still: number[]; lost: string[] } {
  const [still, lost]: [number[], string[]] = [[], []];
  for (const at of picked) {
    const words = from[at];
    // Choices that say the same are told apart by their place among those that do: the second of them is the second of them still.
    const nth = from.slice(0, at).filter((other) => other === words).length;
    const now = to.flatMap((other, place) => (other === words ? [place] : []))[nth] ?? -1;
    if (now >= 0 && !still.includes(now)) still.push(now);
    else lost.push(words ?? `Choice ${at + 1}`);
  }
  return { still, lost };
}
/** The files a node names, as its home counts them: its own, and the picture of each material it has. */
function named(view: NodeView): AssetId[] {
  const [props] = Object.values(view.is) as { asset?: AssetId; material?: Material; blocks?: { material?: Material }[]; parts?: { material?: Material }[] }[];
  const materials = [props?.material, ...(props?.blocks ?? []).map(({ material }) => material), ...(props?.parts ?? []).map(({ material }) => material)];
  return [props?.asset, ...materials.map((material) => material?.texture)].filter((asset) => asset !== undefined);
}

const draft = (view: NodeView): Draft => ({ made: view.made, face: view.face, values: new Map(), labels: new Map(), choices: new Map(), earlier: false, unsent: [], sending: false, edits: 0 });
const quiet = (): Told => ({ nodes: new Set(), moved: new Set(), remade: new Set(), all: false });

interface Held {
  rect: Placed;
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
  /** Each writing that waits to hear how it ended, and the nodes it changes. */
  waiting: { nodes: readonly NodeId[]; ends: (unkept?: string) => void }[];
  /** The revision that brings it, once the home has said it. */
  until: Revision;
}

/** The places that a batch gives to nodes, in their order. */
const placesOf = ({ ops }: Folded) => ops.flatMap((op) => ("place" in op ? [op.place] : []));

/** Tells every writing of a batch how it ended: with nothing where it was written, or why it was not. */
const conclude = (batch: Folded | undefined, unkept?: string): void => batch?.waiting.splice(0).forEach(({ ends }) => ends(unkept));

/** Whether a `set` changes nothing of what its node's kind holds. */
const plain = (op: Extract<Op, { set: unknown }>): boolean => op.set.to === undefined && op.set.without === undefined;
/** The nodes that a node holds on to: it goes with any of them. */
function holdsOn(view: NodeView): NodeId[] {
  const [joined, measured] = [propsOf(view, "connector"), propsOf(view, "measure")];
  const of = [joined?.from?.node, joined?.to?.node, measured?.from?.node, measured?.to?.node, propsOf(view, "annotation")?.about?.node, propsOf(view, "inspector")?.of, propsOf(view, "slider")?.moves?.node, propsOf(view, "toggle")?.moves?.node];
  return of.filter((node) => node !== undefined);
}
const target = (op: Op): NodeId | undefined => ("add" in op ? op.add.node : "set" in op ? op.set.node : "place" in op ? op.place.node : "remove" in op ? op.remove : undefined);

/** Whether a batch is a press or a sending alone: it is on record that it was done, and it changed nothing there is to take back. */
const isPress = ({ revision, nodes, gone }: Batch): boolean => gone.length === 0 && nodes.every((view) => ["button", "form"].includes(kindOf(view)) && view.acted?.last === revision);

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
  /** Whether `person` is the one who looks at it here. */
  readonly #isMine: (person: string) => boolean;
  /** What this person and their Aqua did since they opened it and did not take back, the newest last. */
  #mine: Revision[] = [];
  /** What took something of theirs back: it is no doing of its own. */
  readonly #undos = new Set<Revision>();
  /** The last of theirs is to be taken back, once what is on its way is done. */
  #wants = false;
  readonly #nodes = new Map<NodeId, NodeView>();
  /** The facts of the files each node names, as they came with the view of it that was taken: they go when it goes. */
  readonly #facts = new Map<NodeId, readonly Asset[]>();
  /** The assets the nodes name, in the order of their names: worked out once for each change. */
  #assets: Map<AssetId, Asset> | undefined;
  /** The highest revision each ID was told anything at, a removal's included. */
  readonly #told = new Map<NodeId, Revision>();
  /** What is filled in and not sent, by the form's node. Where the thread's desk holds it (`Desk.forms`) it outlasts this store, and is laid against each form as that is read. */
  readonly #drafts: Map<NodeId, Draft>;
  /** How often each draft that was sent had been typed into as it was. */
  readonly #sent = new WeakMap<Draft, number>();
  /** Whether a reading was begun here before: what was typed under it is not the next one's. */
  #isBegun = false;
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
  /** The batch that is on its way, if one is. */
  #flying: Folded | undefined;
  /** What was written here and is not on the screen as the home's yet, in the order it was written: the places it gives are shown at once. */
  #unseen: Folded[] = [];

  constructor(port: CanvasPort, thread: string, noticed: (notice: Notice) => void = () => {}, isMine: (person: string) => boolean = () => false, drafts = new Map<NodeId, Draft>()) {
    this.#drafts = drafts;
    this.#port = port;
    this.thread = thread;
    this.#noticed = noticed;
    this.#isMine = isMine;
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
   * one's. What the thread kept of forms from before this store is the first
   * reading's.
   */
  open(): void {
    if (this.#ended) return;
    const reading = this.#halt();
    this.#nodes.clear();
    this.#facts.clear();
    this.#assets = undefined;
    this.#told.clear();
    // What the thread kept for its person from before this store lies there for its first reading, which holds each to the form it meets.
    if (this.#isBegun) this.#drafts.clear();
    this.#isBegun = true;
    this.#inside = undefined;
    this.revision = 0;
    this.standing = "reading";
    this.trouble = undefined;
    this.#say({ ...quiet(), all: true });
    if (!this.away) void this.#pages(reading);
  }

  /** A disconnected first page cannot establish a cursor, and a new activation always reads from the start. */
  reach(live: boolean, restarted: boolean): void {
    const wasAway = this.away;
    this.away = !live;
    if (restarted || (live && wasAway && (this.standing === "reading" || this.standing === "over"))) this.open();
    else if (!live && !wasAway && this.standing === "reading") this.#halt();
  }

  /** Nobody looks at it any more. */
  end(): void {
    // A form that is on its way was sent, however that ends: it is not kept, to be found filled in and sent a second time. What was typed into it since is.
    for (const [node, held] of this.#drafts) {
      if (held.sending && this.#sent.get(held) === held.edits) this.#drafts.delete(node);
      held.sending = false;
    }
    this.#halt();
    this.#ended = true;
    this.#watchers.clear();
  }

  /** Ends the reading there is: its stream, and every read, edit and holding of it. Answers the number of what comes next. */
  #halt(): number {
    this.#stop?.();
    this.#stop = undefined;
    this.#held.clear();
    for (const batch of [this.#flying, this.#next]) conclude(batch, UNANSWERED);
    this.#next = undefined;
    this.#flying = undefined;
    this.#unseen = [];
    this.#wants = false;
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
    this.#inside ??= this.#ordered(this.#unseen);
    return this.#inside.get(container) ?? [];
  }

  /** What each container holds, in the home's order with the places that `batches` give laid on it one after another, as the home will: one may lie over another of them. What goes into another container is shown there once the home has it there. */
  #ordered(batches: readonly Folded[]): Map<NodeId | undefined, NodeView[]> {
    const ordered = new Map<NodeId | undefined, NodeView[]>();
    for (const view of this.#nodes.values()) {
      const shown = this.view(view.node) as NodeView;
      const among = ordered.get(view.inside);
      if (among) among.push(shown);
      else ordered.set(view.inside, [shown]);
    }
    for (const among of ordered.values()) among.sort((one, other) => one.order - other.order || (one.node < other.node ? -1 : 1));
    for (const { node, at } of batches.flatMap(placesOf)) {
      const among = ordered.get(at.inside) ?? [];
      const from = among.findIndex((of) => of.node === node);
      const [placed] = from < 0 ? [] : among.splice(from, 1);
      if (!placed) continue;
      const on = among.findIndex((of) => of.node === at.after);
      among.splice(on < 0 && at.after !== undefined ? from : on + 1, 0, placed);
    }
    return ordered;
  }

  /** Every node, a container before what it holds. */
  *outline(container?: NodeId, depth = 0): Generator<{ view: NodeView; depth: number }> {
    for (const view of this.inside(container)) {
      yield { view, depth };
      yield* this.outline(view.node, depth + 1);
    }
  }

  /** Where a node is on the board: its rectangle, out of its containers' spaces. */
  place(node: NodeId): Placed | undefined {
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
    return asset === undefined ? undefined : this.#named().get(asset);
  }

  /** Every asset the canvas names now, in the order of their names: what its home counts, and no file that a node named once. */
  assets(): Asset[] {
    return [...this.#named().values()];
  }

  /** What each asset ID stands for. An ID that was let go of may name another file later: the node that changed last says which it is now. */
  #named(): ReadonlyMap<AssetId, Asset> {
    if (this.#assets) return this.#assets;
    const changed = (node: NodeId) => this.#nodes.get(node)?.changed ?? 0;
    const newest = new Map([...this.#facts].sort(([one], [other]) => changed(one) - changed(other)).flatMap(([, assets]) => assets.map((asset) => [asset.asset, asset] as const)));
    return (this.#assets = new Map([...newest].sort(([one], [other]) => (one < other ? -1 : 1))));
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
        if (answer === "none") return this.#fault("This CYFR’s answer couldn’t be read as a canvas.");
        if (answer === "empty") return this.#fault("This CYFR sent a page with nothing in it. Open the canvas again.");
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
      this.#over(why(error, "This canvas couldn’t be read. Open it again."));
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
        item: (item) => {
          if (reading !== this.#reading) return;
          // What is no change to a canvas is not taken, and nothing after it could be laid on what it left out.
          const change = readChange(item);
          if (!change) return this.#fault("A change to this canvas couldn’t be read. Read it again.");
          if ("reread" in change) return this.open();
          const { revision, nodes, gone, assets, by } = change.batch;
          if (this.#isMine(by.person) && !isPress(change.batch)) this.#did(revision);
          this.#merge(revision, nodes, gone, assets);
        },
        end: (reason, message) => {
          if (reading !== this.#reading) return;
          this.#stop = undefined;
          if (reason === "gap" || reason === "activation_changed") return this.open();
          this.#over(isWithSession(reason) ? undefined : stopped(reason, "this canvas", message));
        },
      },
      String(after),
    );
  }

  /** The one rule: a view or a removal is taken only at a higher revision than its ID was last told at. A view that is not taken brings no facts of its files. */
  #merge(revision: Revision, nodes: readonly NodeView[], gone: Batch["gone"], assets: readonly Asset[]): void {
    const changed = new Set<NodeId>();
    const remade = new Set<NodeId>();
    const facts = new Map(assets.map((asset) => [asset.asset, asset]));
    for (const view of nodes) {
      if (view.changed <= (this.#told.get(view.node) ?? -1)) continue;
      const was = this.#nodes.get(view.node);
      if (was && was.made !== view.made) remade.add(view.node);
      this.#told.set(view.node, view.changed);
      this.#nodes.set(view.node, view);
      const files = named(view).flatMap((asset) => facts.get(asset) ?? []);
      if (files.length > 0) this.#facts.set(view.node, files);
      else this.#facts.delete(view.node);
      changed.add(view.node);
      this.#lay(view);
    }
    for (const { node, at } of gone) {
      if (at <= (this.#told.get(node) ?? -1)) continue;
      this.#told.set(node, at);
      if (!this.#nodes.delete(node)) continue;
      this.#facts.delete(node);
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
    for (const batch of this.#unseen) if (batch.until <= this.revision) for (const { node } of placesOf(batch)) moved.add(node);
    this.#unseen = this.#unseen.filter(({ until }) => until > this.revision);
    this.#forget();
    if (changed.size > 0) this.#assets = undefined;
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

  /** The reading is over: nothing that was on its way changes anything, and nothing is read until it is opened again. One that went with its session has nothing to say of it: it is opened once the home is back. */
  #over(says: string | undefined): void {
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
  hold(node: NodeId, rect: Placed | undefined): void {
    if (rect && this.#nodes.has(node)) this.#held.set(node, { rect, nth: ++this.#nth, until: Number.POSITIVE_INFINITY });
    else this.#held.delete(node);
    this.#moved(node);
  }

  /**
   * Writes `ops` against the revision on the screen. `seen` says which node
   * of its name each one was when the hand began; without it, the one there
   * is now. An edit of a node that is another by now, or gone, is not
   * written. One batch is on its way at a time, and what is written
   * meanwhile goes in the next. Resolves to nothing once the home has
   * written all of `ops`, or to why as soon as any of them was not.
   */
  write(ops: Op[], seen: ReadonlyMap<NodeId, Revision> = new Map()): Promise<string | undefined> {
    const nodes = ops.flatMap((op) => target(op) ?? []);
    if (this.away || this.standing !== "live") {
      for (const node of nodes) this.#held.delete(node);
      this.#moved(...nodes);
      const says = this.away ? AWAY : UNFOLLOWED;
      this.#noticed({ says });
      return Promise.resolve(says);
    }
    let unkept: string | undefined;
    for (const op of ops) {
      const node = target(op);
      // A node that this batch adds itself is the batch's own to go on with: the home says what comes of it.
      const added = "add" in op || this.#next?.ops.some((queued) => "add" in queued && queued.add.node === node) === true;
      const made = node === undefined || added ? undefined : this.#nodes.get(node)?.made;
      if (node !== undefined && !added && (made === undefined || made !== (seen.get(node) ?? made))) {
        this.#held.delete(node);
        this.#moved(node);
        unkept = `Your change wasn’t kept: ${whyNot(made === undefined ? "gone" : "kind")}.`;
        this.#noticed({ node, says: unkept });
        continue;
      }
      if (!this.#next) this.#unseen.push((this.#next = { ops: [], base: this.revision, plain: true, nodes: new Map(), waiting: [], until: Number.POSITIVE_INFINITY }));
      if ("remove" in op || "undo" in op || "bring" in op) this.#next.plain = false;
      // Where a node stands, what it is called and whether it is locked or hidden are each said whole: the newest replaces what waits. What a kind holds is laid on by its home, a write after another.
      const last = "set" in op && plain(op) ? this.#next.ops.findLast((queued) => target(queued) === node) : undefined;
      // A rectangle is laid on member by member, as its home lays it: a side one of them leaves out stays as the other said it.
      if (last && "set" in last && plain(last) && "set" in op) Object.assign(last.set, op.set, last.set.rect && op.set.rect ? { rect: { ...last.set.rect, ...op.set.rect } } : {});
      else this.#next.ops.push(op);
      if (node !== undefined) this.#next.nodes.set(node, { made, nth: this.#held.get(node)?.nth ?? 0 });
      if ("place" in op) this.#moved(op.place.node);
    }
    const waiting = this.#next?.waiting;
    const ended = unkept !== undefined || !waiting ? Promise.resolve(unkept) : new Promise<string | undefined>((ends) => waiting.push({ nodes, ends }));
    if (this.#flying === undefined) this.#goes();
    return ended;
  }

  /** All that goes with `node`, itself apart, as its home works it out: what is inside it and what holds on to it, and what goes with any of those. */
  #goesWith(node: NodeId): Set<NodeId> {
    const near = new Map<NodeId, NodeId[]>();
    for (const view of this.#nodes.values()) for (const of of [view.inside, ...holdsOn(view)]) if (of !== undefined) near.set(of, [...(near.get(of) ?? []), view.node]);
    const goes = new Set([node]);
    for (const one of goes) for (const other of near.get(one) ?? []) goes.add(other);
    goes.delete(node);
    return goes;
  }

  /** Removes `nodes`, those that are locked apart. What goes with another of them is not named: a batch that names what is gone by then is done by no home. */
  remove(nodes: readonly NodeId[]): void {
    const free = nodes.filter((node) => this.#nodes.get(node)?.locked !== true);
    if (free.length === 0) return nodes.slice(0, 1).forEach((node) => this.#noticed({ node, says: "It is locked, and wasn’t removed." }));
    const named = new Map<NodeId, Set<NodeId>>();
    for (const node of free) {
      if (!this.#nodes.has(node) || [...named.values()].some((goes) => goes.has(node))) continue;
      const goes = this.#goesWith(node);
      for (const other of [...named.keys()]) if (goes.has(other)) named.delete(other);
      named.set(node, goes);
    }
    if (named.size > 0) void this.write([...named.keys()].map((node) => ({ remove: node })));
  }

  /** Takes what is queued for a node out of the batch that waits. */
  #unqueue(node: NodeId): void {
    if (!this.#next?.nodes.delete(node)) return;
    const says = `Your change wasn’t kept: ${whyNot(this.#nodes.has(node) ? "kind" : "gone")}.`;
    for (const { nodes, ends } of this.#next.waiting) if (nodes.includes(node)) ends(says);
    this.#next.ops = this.#next.ops.filter((op) => target(op) !== node);
    if (this.#next.ops.length === 0) {
      this.#unseen = this.#unseen.filter((batch) => batch !== this.#next);
      this.#next = undefined;
    }
    this.#noticed({ node, says });
  }

  /**
   * Takes back the places that `batch` gave, which the home did not keep.
   * What waits was let go of over them as they were shown. So whatever it
   * moves on from such a place keeps it, and what lies over one that is
   * taken back lies over what was under that. Nothing is put over `newer`:
   * they may be gone, or somewhere else.
   */
  #displace(batch: Folded, newer: ReadonlySet<NodeId>): void {
    const shown = this.#ordered(this.#unseen.filter((of) => of !== this.#next));
    this.#unseen = this.#unseen.filter((of) => of !== batch);
    if (!this.#next) return;
    const goesOn = new Set(this.#next.ops.flatMap((op) => ("set" in op && op.set.rect ? [op.set.node] : [])));
    const fallen = new Set(placesOf(batch).map(({ node }) => node));
    const stays = (node: NodeId): boolean => !newer.has(node) && (!fallen.has(node) || goesOn.has(node));
    /** Over what `node` goes that lay over `over`, or is that itself: the nearest under it that stays. */
    const under = (node: NodeId, over: NodeId, inside: NodeId | undefined): { after?: NodeId; inside?: NodeId } => {
      const among = (shown.get(inside) ?? []).map((of) => of.node);
      const after = among.slice(0, Math.max(0, among.indexOf(over))).findLast((of) => of !== node && stays(of));
      return { ...(inside === undefined ? {} : { inside }), ...(after === undefined ? {} : { after }) };
    };
    const kept = [...shown].flatMap(([inside, among]) => among.flatMap(({ node }): Op[] => (fallen.has(node) && goesOn.has(node) ? [{ place: { node, at: under(node, node, inside) } }] : [])));
    const waits = this.#next.ops.map((op): Op => ("place" in op && op.place.at.after !== undefined && !stays(op.place.at.after) ? { place: { node: op.place.node, at: under(op.place.node, op.place.at.after, op.place.at.inside) } } : op));
    this.#next.ops = [...kept, ...waits];
  }

  /** Sends what waits, one batch at a time. An undo is alone in its batch, and goes after what was done before it. */
  #goes(): void {
    if (this.#next) void this.#fly();
    else if (this.#wants) void this.#takesBack();
  }

  /** This person or their Aqua made `revision`. It is heard of twice, in either order: as the answer, and as a change. */
  #did(revision: Revision): void {
    if (this.#undos.has(revision) || this.#mine.includes(revision)) return;
    this.#mine = [...this.#mine, revision].sort((one, other) => one - other);
  }

  /** Whether there is something of this person's or their Aqua's to take back, and none of it is being taken back now. */
  get undoes(): boolean {
    return this.#mine.length > 0 && !this.#wants && !this.#flying?.ops.some((op) => "undo" in op);
  }

  /** Takes back the last thing that this person or their Aqua did here. What is left of it, because it was changed since, is said. */
  undo(): void {
    if (this.away || this.standing !== "live") return this.#noticed({ says: this.away ? AWAY : UNFOLLOWED });
    if (!this.undoes) return;
    this.#wants = true;
    this.#say(quiet());
    if (this.#flying === undefined) this.#goes();
  }

  async #takesBack(): Promise<void> {
    this.#wants = false;
    const undone = this.#mine.at(-1);
    if (undone === undefined) return;
    const reading = this.#reading;
    const batch: Folded = { ops: [{ undo: undone }], base: this.revision, plain: false, nodes: new Map(), waiting: [], until: Number.POSITIVE_INFINITY };
    this.#flying = batch;
    const over = () => (this.#mine = this.#mine.filter((one) => one !== undone && !this.#undos.has(one)));
    try {
      const answer = await this.#port.call("canvas.apply", { thread: this.thread, base: batch.base, ops: batch.ops });
      if (reading !== this.#reading) return;
      if ("applied" in answer) {
        this.#undos.add(answer.applied.revision);
        if (answer.applied.replaced.length > 0) this.#noticed({ says: LEFT_PART });
      } else this.#noticed({ says: LEFT });
      over();
    } catch (error) {
      if (reading !== this.#reading) return;
      // What is too long ago is so for good. After anything else it can be asked again.
      if (error instanceof Refused && error.refusal.reason === "history_gone") over();
      this.#noticed({ says: why(error, "That couldn’t be undone.") });
    } finally {
      if (this.#flying === batch) {
        this.#flying = undefined;
        this.#say(quiet());
        this.#goes();
      }
    }
  }

  async #fly(): Promise<void> {
    const batch = this.#next;
    if (!batch) return;
    this.#next = undefined;
    const reading = this.#reading;
    /** Takes back what this batch showed, where nothing newer is held there, and says why to whoever wrote it. */
    const withdraw = (unkept: string, newer: readonly Newer[] = []) => {
      this.#displace(batch, new Set(newer.map(({ node }) => node)));
      for (const [node, { nth }] of batch.nodes) if (this.#held.get(node)?.nth === nth) this.#held.delete(node);
      this.#moved(...batch.nodes.keys());
      conclude(batch, unkept);
    };
    // The home may have gone out of reach since the edit was made.
    if (this.away || this.standing !== "live") {
      withdraw(AWAY);
      return this.#noticed({ says: AWAY });
    }
    this.#flying = batch;
    try {
      const answer = await this.#port.call("canvas.apply", { thread: this.thread, base: batch.base, ops: batch.ops });
      if (reading !== this.#reading) return;
      if ("applied" in answer) {
        this.#did(answer.applied.revision);
        batch.until = answer.applied.revision;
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
        conclude(batch);
      } else if ("changed" in answer) {
        const { revision, newer, more } = answer.changed;
        withdraw(CHANGED, newer);
        for (const { node, what, by } of newer) this.#noticed({ node, by, says: `Your change wasn’t kept: ${whyNot(what)}.` });
        if (more > 0) this.#noticed({ says: `${more} more of your changes weren’t kept.` });
        if (more > 0 || this.revision < revision) await this.#again(reading, [...new Set([...batch.nodes.keys(), ...newer.map(({ node }: Newer) => node)])]);
      } else {
        const says = "Your change wasn’t made.";
        withdraw(says);
        this.#noticed({ says });
      }
    } catch (error) {
      if (reading !== this.#reading) return;
      const says = why(error, "Your change couldn’t be made.");
      withdraw(says);
      this.#noticed({ says });
    } finally {
      if (this.#flying === batch) {
        this.#flying = undefined;
        this.#goes();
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
      this.#noticed({ node, says: why(error, "That couldn’t be said.") });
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
   * as it is now takes it, marked as written for an earlier one. `among` are
   * the choices a picked answer was picked among, as its person read them.
   */
  fill(node: NodeId, seen: Seen, key: string, value: Value | undefined, among: readonly string[] = []): void {
    const view = this.#nodes.get(node);
    if (!view || view.made !== seen.made) return;
    const field = propsOf(view, "form")?.fields?.find((one) => one.key === key);
    const earlier = view.face !== seen.face;
    const held = this.#drafts.get(node) ?? draft(view);
    this.#drafts.set(node, held);
    held.edits++;
    delete held.trouble;
    if (earlier) held.earlier = true;
    const label = held.labels.get(key) ?? (field ? labelOf(field) : key);
    let now = value;
    // What was picked among an earlier form's choices is picked among the ones there are now, by its words.
    if (earlier && field && value && "picked" in value) {
      const { still, lost } = carried(value.picked, among, field.choices ?? []);
      if (lost.length > 0) held.unsent.push({ label, says: lost.join(", ") });
      now = still.length > 0 ? { picked: still } : undefined;
    }
    // What is typed into the form as it stands is kept as it is typed. What was typed into an earlier one stays only where the form now takes it whole.
    if (!field || (now !== undefined && !(earlier ? fits : takes)(field, now))) {
      if (!earlier) return;
      // The form has no such question any more, or asks it another way.
      if (now !== undefined && !empty(now)) held.unsent.push({ label, says: saidOf(now, field?.choices ?? among) });
      return this.#touched(node);
    }
    if (now === undefined) held.values.delete(key);
    else held.values.set(key, now);
    held.labels.set(key, labelOf(field));
    held.choices.set(key, field.choices ?? []);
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
    const held = this.#drafts.get(node) ?? draft(view);
    if (held.sending) return "refused";
    this.#drafts.set(node, held);
    if (view.face !== seen.face) {
      held.earlier = true;
      this.#touched(node);
      return "changed";
    }
    // Only what the form as it is now asks, in a way it takes, is sent.
    let unfit = false;
    const misformed: string[] = [];
    for (const [key, value] of [...held.values]) {
      const field = fields.find((one) => one.key === key);
      if (field && (fits(field, value) || empty(value))) continue;
      // What its person typed here, into this question, stays for them to mend. Anything else is no answer to it.
      if (field && takes(field, value)) {
        misformed.push(`${labelOf(field)} isn’t a ${field.asks === "date" ? "date" : "number"}`);
        continue;
      }
      held.unsent.push({ label: held.labels.get(key) ?? key, says: saidOf(value, held.choices.get(key)) });
      held.values.delete(key);
      held.earlier = unfit = true;
    }
    const missing = fields.filter((field) => field.needed && empty(held.values.get(field.key)));
    if (unfit) held.trouble = "Some answers no longer fit this form. Read it over, then send.";
    else if (misformed.length > 0) held.trouble = `${misformed.join(", ")}.`;
    else if (missing.length > 0) held.trouble = `Still needed: ${missing.map(labelOf).join(", ")}.`;
    else delete held.trouble;
    if (held.trouble !== undefined) {
      this.#touched(node);
      return "refused";
    }
    const sent: Filled[] = fields.flatMap(({ key }) => (empty(held.values.get(key)) ? [] : [{ key, value: held.values.get(key) as Value }]));
    const edits = held.edits;
    const reading = this.#reading;
    held.sending = true;
    this.#sent.set(held, edits);
    this.#touched(node);
    const outcome = await this.act(node, seen, { sent });
    held.sending = false;
    // The reading may have ended since the answer came: nothing is made of it, and what was typed stays.
    if (reading !== this.#reading) return "over";
    // What was typed since, or into another node of this name, is not what was sent.
    const still = this.#drafts.get(node) === held;
    if (outcome === "acted" && still && held.edits === edits) this.#drafts.delete(node);
    else if (outcome === "changed") held.earlier = true;
    if (still) this.#touched(node);
    return outcome;
  }

  /** Lays a draft against a form as it is now: what its fields take stays in it, and the rest is listed as not sent. */
  #lay(view: NodeView): void {
    const held = this.#drafts.get(view.node);
    if (!held) return;
    if (held.made !== view.made) return void this.#drafts.delete(view.node);
    if (held.face === view.face) return;
    const fields = propsOf(view, "form")?.fields ?? [];
    for (const [key, value] of [...held.values]) {
      const field = fields.find((one) => one.key === key);
      const label = held.labels.get(key) ?? key;
      const among = held.choices.get(key) ?? [];
      if (field) held.labels.set(key, labelOf(field));
      // A choice is carried by its words: its place among the others may be another now.
      const moved = field && "picked" in value ? carried(value.picked, among, field.choices ?? []) : undefined;
      const now = moved ? { picked: moved.still } : value;
      if (field && fits(field, now) && !moved?.lost.length) {
        held.values.set(key, now);
        held.choices.set(key, field.choices ?? []);
        continue;
      }
      // Of several choices, those the field still has stay where it still takes several.
      const still = field?.asks === "many" && moved ? moved.still : [];
      held.unsent.push({ label, says: moved ? (still.length > 0 ? moved.lost : [...moved.still.map((at) => field?.choices?.[at] as string), ...moved.lost]).join(", ") : saidOf(value, among) });
      if (still.length > 0) {
        held.values.set(key, { picked: still });
        held.choices.set(key, field?.choices ?? []);
      } else held.values.delete(key);
    }
    held.face = view.face;
    held.earlier = true;
    held.edits++;
  }
}
