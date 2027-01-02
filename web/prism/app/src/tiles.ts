// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The tiles of one thread, as the thread and its canvas both draw them.
// Whoever draws a tile reads it of the home, one tile to a call, and reads
// it again whenever the home says that the thread's tiles changed. What a
// person answers or dismisses is an ordinary call too. A tile carries no
// authority: nothing here settles anything of the kernel's.

import { type Child, type View, button, el, sure } from "./dom.ts";
import type { Answering } from "./drafts.ts";
import type { Act, Tile } from "./gen/tile.ts";
import { type Kernel, Refused } from "./kernel.ts";
import { drawn } from "./markdown.ts";
import { pill, when } from "./parts.ts";
import { reading } from "./reading.ts";
import { isShared, why } from "./thread.ts";

/**
 * A tile as this page has it: being read, read, in the thread no more, or
 * not read. One that was read and could not be read again stands as it was
 * read, with why it may be another by now.
 */
export type Held = { state: "reading" } | { state: "read"; tile: Tile; unread?: string } | { state: "gone" } | { state: "failed"; why: string };

/** How many tiles are read at once: each answer waits its turn on the page's one connection. */
const AT_ONCE = 4;

/** What is said where the home did nothing, since the tile, or what it asks, is another by now. */
const CHANGED = "This changed while you looked at it. Read it as it is now.";

export class Tiles {
  readonly thread: string;
  /** Says why the thread's tiles are followed no more, with the way to read them again, and is empty while they are followed. */
  readonly stopped = el("div", { class: "tile-stopped" });
  readonly #kernel: Pick<Kernel, "call" | "follow">;
  readonly #held = new Map<string, Held>();
  readonly #drawn = new Map<string, Set<(held: Held) => void>>();
  /** The tiles to read, in the order they were asked for. */
  readonly #waiting: string[] = [];
  /** The tiles being read, and whether each is to be read once more: what was asked for while it was read may be newer than the answer. */
  readonly #reading = new Map<string, boolean>();
  /** The revision the home took each tile's last act at: nothing read as older than that is the tile as it is. */
  readonly #acted = new Map<string, number>();
  #live: boolean;
  #ended = false;
  /** The hearing of the thread's tiles changing, and whether it goes on. */
  #stream: ReturnType<typeof reading> | undefined;
  #follows = false;
  /** The tiles as the stream said them when it began, until it has said them all. */
  readonly #pictured = new Map<string, Record<string, unknown>>();
  readonly #changed = new Set<() => void>();

  /** What its person began for a question of each tile and did not send, which outlasts the page where the thread's desk holds it (`Desk.answers`). */
  readonly answers: Map<string, Answering>;

  constructor(kernel: Pick<Kernel, "call" | "follow">, thread: string, live = true, answers = new Map<string, Answering>()) {
    this.#kernel = kernel;
    this.thread = thread;
    this.answers = answers;
    this.#live = live;
    this.#follow();
  }

  /**
   * Hears of the home that a tile of the thread changed, whoever changed
   * it. The home says that much and no more, so every tile that is drawn is
   * read again: what the stream first says of the tiles is read by nobody.
   */
  #follow(): void {
    if (!this.#live || this.#follows || this.#ended) return;
    this.#stream = reading(this.#kernel, "the tiles in this thread", "tiles.changes", { thread: this.thread }, {
      item: (item) => {
        if ("resync" in item) return this.#again();
        if ("snapshot" in item) return this.#compare();
        const { data } = item.item;
        if (data.kind === "reset") this.#again();
        else if (data.kind === "tile" && typeof data.id === "string") this.#pictured.set(data.id, data);
      },
      reread: () => this.#again(),
      live: (is) => void (this.#follows = is),
    });
    this.stopped.replaceChildren(this.#stream.element);
  }

  /** The thread's tiles changed: every tile that is drawn is read again, and whoever waits on a second press is told. */
  #again(): void {
    for (const hears of [...this.#changed]) hears();
    for (const tile of this.#drawn.keys()) this.read(tile);
  }

  /**
   * The stream has said all the tiles as they stood when it began. A tile
   * that was read before that, and is not the same there, was changed
   * between the reading and the stream's beginning, which no later word of
   * the stream says: it is read again. So is one the stream does not draw,
   * which cannot be told to be the same.
   */
  #compare(): void {
    for (const tile of this.#drawn.keys()) {
      const [held, said] = [this.#held.get(tile), this.#pictured.get(tile)];
      const same = held?.state === "read" && said !== undefined && said.revision === held.tile.revision && said.stands === held.tile.stands && said.waits === held.tile.waits;
      if (!same) this.read(tile);
    }
    this.#pictured.clear();
  }

  /** Tells `hears` whenever the home says that the thread's tiles changed. Returns what ends the telling. */
  changed(hears: () => void): () => void {
    this.#changed.add(hears);
    return () => void this.#changed.delete(hears);
  }

  /** Tells `hears` how a tile stands, now and whenever that is another, and reads the tile where nobody has. Returns what ends the telling. */
  draw(tile: string, hears: (held: Held) => void): () => void {
    const drawn = this.#drawn.get(tile) ?? new Set();
    this.#drawn.set(tile, drawn);
    drawn.add(hears);
    const held = this.#held.get(tile);
    if (held) hears(held);
    else this.read(tile);
    return () => {
      drawn.delete(hears);
      if (drawn.size > 0 || this.#drawn.get(tile) !== drawn) return;
      this.#drawn.delete(tile);
      this.#held.delete(tile);
      this.#acted.delete(tile);
    };
  }

  /** Reads a tile anew. What is held of it stands until the home has answered. */
  read(tile: string): void {
    if (this.#ended || !this.#drawn.has(tile)) return;
    const held = this.#held.get(tile);
    if (held?.state !== "read") this.#set(tile, this.#live ? { state: "reading" } : { state: "failed", why: "This CYFR is out of reach." });
    if (!this.#live) return;
    if (this.#reading.has(tile)) this.#reading.set(tile, true);
    else if (!this.#waiting.includes(tile)) this.#waiting.push(tile);
    this.#next();
  }

  /** The home is reached or lost, or was started again: what is drawn is read anew of the home that is there, and followed there. */
  reach(live: boolean, restarted: boolean): void {
    if (!restarted && live === this.#live) return;
    this.#live = live;
    if (restarted) {
      this.#stream?.end();
      this.#follows = false;
      this.stopped.replaceChildren();
      this.#pictured.clear();
    }
    this.#follow();
    if (live) this.#again();
  }

  /** Answers what a tile asks. Resolves to why that was not done, or to nothing where it was. */
  answer(of: Tile, picked: number[], words: string): Promise<string | undefined> {
    const { tile, question } = of;
    if (question === undefined) return Promise.resolve("This tile has no question.");
    return this.#act(of, { answer: { tile, question, ...(picked.length > 0 ? { picked } : {}), ...(words === "" ? {} : { words }) } }, {});
  }

  /**
   * All that a dismissal of a tile drops with it, or why that could not be
   * read. It may be read as newer than the tile was: the home then refuses
   * the dismissal of the tile as it was shown.
   */
  async within({ tile }: Tile): Promise<{ tiles: Tile[] } | { trouble: string }> {
    const within: Tile[] = [];
    try {
      for (let after: string | undefined; ; ) {
        const { tiles } = await this.#kernel.call("tile.list", { thread: this.thread, inside: tile, ...(after === undefined ? {} : { after }) });
        within.push(...tiles.tiles);
        after = tiles.next;
        if (after === undefined) return { tiles: within };
      }
    } catch (error) {
      return { trouble: why(error, "What is inside it couldn’t be read.") };
    }
  }

  /** Dismisses a tile as it was shown, and what is inside it. Resolves to why that was not done, or to nothing where it was. */
  dismiss(of: Tile): Promise<string | undefined> {
    return this.#act(of, { dismiss: { tile: of.tile, seen: of.revision, holds: of.holds } }, { stands: "dropped" });
  }

  /** Nobody looks at the thread any more. */
  end(): void {
    this.#ended = true;
    this.#stream?.end();
    this.#changed.clear();
    this.#drawn.clear();
    this.#waiting.length = 0;
  }

  /**
   * Does `act` on a tile. What the home took is final here at once: the
   * tile asks nothing more and stands as `settled` says, wherever it is
   * drawn, whatever becomes of the reading that follows.
   */
  async #act(of: Tile, act: Act, settled: Partial<Tile>): Promise<string | undefined> {
    const { tile } = of;
    let trouble: string | undefined;
    try {
      const answer = await this.#kernel.call("tile.act", { thread: this.thread, acts: [act] });
      if ("refused" in answer) trouble = CHANGED;
      else if (this.#drawn.has(tile)) {
        const revision = answer.acted.tiles[0]?.revision ?? of.revision;
        this.#acted.set(tile, Math.max(revision, this.#acted.get(tile) ?? 0));
        // It counts only where it is newer than what is shown: a tile read as a later one meanwhile stands as it was read.
        const held = this.#held.get(tile);
        if (!(held?.state === "read" && held.tile.revision >= revision)) this.#set(tile, { state: "read", tile: { ...of, ...settled, waits: false, revision } });
      }
    } catch (error) {
      trouble = why(error, "That couldn’t be done.");
    }
    // Done or not, the tile is shown as the home has it now.
    this.read(tile);
    return trouble;
  }

  #next(): void {
    while (this.#reading.size < AT_ONCE && this.#waiting.length > 0) {
      const tile = this.#waiting.shift() as string;
      if (!this.#drawn.has(tile)) continue;
      this.#reading.set(tile, false);
      void this.#fetch(tile).then((held) => {
        const again = this.#reading.get(tile);
        this.#reading.delete(tile);
        if (this.#ended) return;
        if (again && this.#live && this.#drawn.has(tile)) this.#waiting.push(tile);
        else if (this.#drawn.has(tile) && !(held.state === "read" && held.tile.revision < (this.#acted.get(tile) ?? 0))) this.#set(tile, held);
        this.#next();
      });
    }
  }

  async #fetch(tile: string): Promise<Held> {
    try {
      const { tiles } = await this.#kernel.call("tile.list", { thread: this.thread, tile });
      const [read] = tiles.tiles;
      return read?.tile === tile ? { state: "read", tile: read } : { state: "gone" };
    } catch (error) {
      if (error instanceof Refused && error.refusal.reason === "tile_not_found") return { state: "gone" };
      const trouble = why(error, "This couldn’t be read.");
      const held = this.#held.get(tile);
      return held?.state === "read" ? { ...held, unread: trouble } : { state: "failed", why: trouble };
    }
  }

  #set(tile: string, held: Held): void {
    this.#held.set(tile, held);
    for (const hears of [...(this.#drawn.get(tile) ?? [])]) hears(held);
  }
}

/** How a tile is drawn. */
export interface Shown {
  /** What the Aqua of a person is called. */
  aqua(person: string): string;
  /** Hears what the tile is called as it is drawn now: by what it is, and its title. */
  called?(name: string): void;
  /** Hears whether it asks its person something that they may answer where it is drawn. */
  waits?(is: boolean): void;
  /** What the thread says of the tile where it was put, before the tile is read. */
  placed?: { title: string; tile_kind: string; by(): string };
  /**
   * It is drawn in a place that may cut it off: it is read there and no
   * more. Its person answers or dismisses it once it is opened whole, by
   * what stands beside that place.
   */
  brief?: true;
}

/** What a tile is called on the screen: by what it is, as its Aqua wrote it. */
export const kindName = (kind: string): string => kind.charAt(0).toUpperCase() + kind.slice(1);

/** A tile as it is drawn. */
export interface TileView extends View {
  /** Says anew who put it there: somebody is called something else by now. */
  named(): void;
  /** Whether its person has written something in answer that they have not sent, wherever the keyboard is. */
  isBegun(): boolean;
  /** An element that is taken out of the page is at its first line again: where its person was in what they write is kept, and taken once it is back. */
  keepsPlace(): void;
  takesPlace(): void;
}

/** Puts `parts` in place of what `into` holds. */
const shows = (into: HTMLElement, ...parts: Child[]): void => into.replaceChildren(...parts.filter((part) => part !== undefined && part !== false));

/** Each drawing of a question has choices of its own to press. */
let drawings = 0;

/**
 * One tile of a thread, drawn: who put it there, what it says, how it
 * stands, what was answered, and what its person may answer or dismiss. It
 * is drawn anew whenever it is read as another, and what a person has picked
 * or written stays while the question is the one they are answering. Once it
 * is another, or none, what they wrote and did not send is said under the tile.
 */
export function tileView(tiles: Tiles, id: string, { aqua, called, waits: asks, placed, brief }: Shown): TileView {
  const shared = isShared(tiles.thread);
  const head = el("div", { class: "tile-head" });
  const by = el("div", { class: "by" });
  /** Everybody who reads a shared one may have written what it says by now: there it is said who made it. */
  const named = () => {
    const who = shown ? aqua(shown.by) : placed?.by();
    by.textContent = who && shared ? `Created by ${who.replace(/^Your /, "your ")}` : (who ?? "");
  };
  const form = el("div", { class: "tile-form", hidden: "" });
  const said = el("p", { class: "tile-said quiet", role: "status" });
  const trouble = el("p", { class: "trouble", role: "alert" });
  const acts = el("div", { class: "acts", hidden: "" });
  const element = el("div", { class: "tile-view", "data-tile": id }, head, form, said, trouble, acts);
  /** What is drawn, as it was written: what is read as the same is not drawn anew. */
  let was = "";
  /** The question the form is of, and the field it has for words. */
  let asked: string | undefined;
  let field: HTMLTextAreaElement | undefined;
  let down = 0;
  /** The tile as it is drawn. */
  let shown: Tile | undefined;
  /** What is said under the tile, and the question it is said of. What is said of the tile itself is of none. */
  let word: { at: HTMLElement; of: string | undefined } | undefined;
  // The second press sends the tile that the first was of, and no newer.
  const dismiss: HTMLButtonElement = sure<Tile>("Dismiss", (of) => does(() => tiles.dismiss(of), shared ? "Dismissed here for everyone." : "Dismissed. Your Aqua was told.", dismiss), {
    reads: "Reading what is inside it…",
    async look() {
      const of = shown;
      if (of === undefined) return undefined;
      const within = await tiles.within(of);
      if ("trouble" in within) return within;
      const goes = within.tiles.length > 0 && el("div", { class: "tile-goes" }, "Dismissed with it:", el("ul", {}, ...within.tiles.map(({ key, title }) => el("li", {}, `${key} · ${title}`))));
      // Whom it goes for is said before it does, where that is more than its person.
      return { label: "Dismiss", seen: of, comes: shared ? el("div", {}, "For everyone in this thread.", goes) : goes };
    },
  });
  dismiss.setAttribute("title", "Dismisses this tile and the tiles inside it");
  /** Takes a first press back: whatever became another since is not what was pressed for. The button asks anew, as when its person turns away from it. */
  const unpress = () => void dismiss.dispatchEvent(new Event("blur"));
  if (!brief) acts.append(dismiss);

  function hush(): void {
    word = undefined;
    said.textContent = trouble.textContent = "";
  }

  /** What is said of a question stands beside that question alone, and that it was answered beside none that waits. */
  const isPast = (at: HTMLElement, of?: string) => of !== undefined && (shown?.question !== of || (at === said && shown.waits));

  function keep(): void {
    if (word && isPast(word.at, word.of)) hush();
  }

  /** Says something under the tile, in place of what was said there, unless it is of a question that is past. */
  function tell(at: HTMLElement, words: string, of?: string): void {
    if (isPast(at, of)) return;
    hush();
    word = { at, of };
    at.textContent = words;
  }

  /** Does something with the tile, or with the question `of` that it asks, and says beside it what came of that. */
  async function does(run: () => Promise<string | undefined>, done: string, busy: HTMLButtonElement, of?: string): Promise<boolean> {
    hush();
    busy.disabled = true;
    const refused = await run();
    busy.disabled = false;
    if (refused === undefined) tell(said, done, of);
    // That the tile is another now is said beside what it is now.
    else tell(trouble, refused, refused === CHANGED ? undefined : of);
    return refused === undefined;
  }

  /** Says under the tile that `words` were written for a question that is open no more, and sent to nobody. */
  function unsent(words: string): void {
    hush();
    word = { at: trouble, of: undefined };
    trouble.textContent = `This question is no longer open. Your answer wasn’t sent: ${words}`;
  }
  /** Whether an answer of this page's own is on its way: the question goes by that, and nothing of it is unsent. */
  let isAnswering = false;

  /** The form of what a tile asks: its choices, and words beside or in place of them. */
  function question(tile: Tile): void {
    const name = `tile-${++drawings}`;
    const choices = (tile.choices ?? []).map((choice) => {
      const input = el("input", { type: tile.asks === "one" ? "radio" : "checkbox", name });
      return { input, label: el("label", { class: "tile-choice" }, input, el("span", {}, choice)) };
    });
    const picks = choices.length > 0;
    const words = (field = el("textarea", { rows: "2", maxlength: "4096", "aria-label": picks ? "Words with your answer" : "Your answer", placeholder: picks ? "Add a few words, if you like" : "Write your answer" }));
    // What was begun for this very question before, on this page or as the thread was last open, stands in it again. Begun for another, it is nothing to this one.
    const begun = tiles.answers.get(id);
    if (begun && begun.question === tile.question) {
      for (const at of begun.picked) if (choices[at]) choices[at].input.checked = true;
      words.value = begun.words;
    } else tiles.answers.delete(id);
    const keeps = () => {
      const picked = choices.flatMap(({ input }, at) => (input.checked ? [at] : []));
      if (picked.length === 0 && words.value === "") tiles.answers.delete(id);
      else tiles.answers.set(id, { question: tile.question as string, picked, words: words.value });
    };
    words.addEventListener("input", keeps);
    for (const { input } of choices) input.addEventListener("change", keeps);
    const send: HTMLButtonElement = button("Answer", async () => {
      const picked = choices.flatMap(({ input }, at) => (input.checked ? [at] : []));
      const written = words.value.trim();
      if (picked.length === 0 && written === "") return tell(trouble, picks ? "Pick an answer, or write one." : "Write an answer first.", tile.question);
      isAnswering = true;
      const isTold = await does(() => tiles.answer(tile, picked, written), "Told your Aqua.", send, tile.question);
      isAnswering = false;
      const isOver = isTold || shown?.question !== tile.question;
      if (isOver && tiles.answers.get(id)?.question === tile.question) tiles.answers.delete(id);
      // It was refused, and the question is another by now or none: what was written for it is in no field any more.
      if (!isTold && written !== "" && isOver) unsent(written);
    }, { class: "send" });
    shows(
      form,
      picks && el("div", { class: "tile-choices", role: tile.asks === "one" ? "radiogroup" : "group", "aria-label": tile.asks === "one" ? "Pick one" : "Pick any" }, ...choices.map(({ label }) => label)),
      words,
      el("div", { class: "form-actions" }, dismiss, send),
    );
  }

  function draw(held: Held): void {
    const now = JSON.stringify(held);
    if (now === was) return;
    was = now;
    const tile = held.state === "read" ? held.tile : undefined;
    const waits = tile?.waits === true && tile.question !== undefined;
    // Where it may be cut off, it is opened before anything is done with it.
    const asking = !brief && waits ? tile : undefined;
    asks?.(asking !== undefined);
    // What was begun for a question that the tile, as it is read, asks no more was sent to nobody: on this page, or kept with the thread while its person was on another. It is said so, with the words, which are in no field any more. While an answer of one's own is on its way the question goes by that, and how it ended is said then.
    const kept = tile && !isAnswering ? tiles.answers.get(id) : undefined;
    const isKeptOver = kept !== undefined && !(waits && kept.question === tile?.question);
    if (isKeptOver) tiles.answers.delete(id);
    const written = isAnswering ? "" : asked === undefined ? (isKeptOver ? kept.words.trim() : "") : asking?.question !== asked ? (field?.value.trim() ?? "") : "";
    if (asking?.question !== asked) {
      asked = asking?.question;
      form.hidden = asking === undefined;
      if (asking) question(asking);
      else {
        field = undefined;
        form.replaceChildren();
        if (!brief) acts.append(dismiss);
      }
    }
    if (written !== "") unsent(written);
    // The tile is another than the one a first press was of, and may ask another question than what is said under it is of.
    unpress();
    shown = tile;
    named();
    keep();
    acts.hidden = brief === true || asking !== undefined || tile?.stands !== "open";
    const is = tile ?? placed;
    if (is) called?.(`${kindName(is.tile_kind)}: ${is.title}`);
    if (tile === undefined) {
      const title = placed && el("h3", {}, placed.title);
      const kind = placed && el("p", { class: "tile-kind quiet" }, kindName(placed.tile_kind));
      if (held.state === "failed") return shows(head, placed && by, kind, title, el("p", { class: "trouble", role: "alert" }, held.why), button("Try again", () => tiles.read(id)));
      return shows(head, placed && by, kind, title, el("p", { class: "quiet", role: "status" }, held.state === "gone" ? "This tile is no longer in the thread." : "Reading it…"));
    }
    const { answer } = tile;
    const stands = tile.stands === "done" ? pill("Done", "good") : tile.stands === "dropped" ? pill("Dismissed") : waits ? pill("Waiting for you", "wait") : undefined;
    shows(
      head,
      by,
      el("p", { class: "tile-kind quiet" }, `${kindName(tile.tile_kind)} · ${tile.key}`, stands),
      el("h3", {}, tile.title),
      tile.text !== "" && el("div", { class: "tile-text" }, ...drawn(tile.text)),
      answer && el("p", { class: "tile-answer" }, el("strong", {}, "Answered"), ` ${[...answer.picked, ...(answer.words === "" ? [] : [answer.words])].join(" · ")}`, el("span", { class: "quiet" }, ` · ${when(answer.at)}`)),
      ...(held.state === "read" && held.unread !== undefined ? [el("p", { class: "trouble", role: "alert" }, `${held.unread} It may have changed by now.`), button("Read again", () => tiles.read(id))] : []),
    );
  }

  // A tile that comes into this one changes nothing this one says, and is dropped with it: the home's word that the tiles changed takes a first press back too.
  const unheard = tiles.changed(unpress);
  const undrawn = tiles.draw(id, draw);
  return {
    element,
    named,
    isBegun: () => (field?.value ?? "") !== "",
    keepsPlace: () => void (element.isConnected && (down = field?.scrollTop ?? 0)),
    takesPlace() {
      if (field && element.isConnected && down > 0) [field.scrollTop, down] = [down, 0];
    },
    end() {
      unpress();
      unheard();
      undrawn();
    },
  };
}
