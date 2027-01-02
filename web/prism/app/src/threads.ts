// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The threads a person is in, in one list: today's, their own, and those
// they share. There is one list and nothing to switch it by: a person has
// one athanor, and whoever sits in a shared thread sits there as any other.

import { aquaMark, button, el, floating, focused, focuses, onceScrolled, sayings } from "./dom.ts";
import { calledAs, crewSays, face, isTheAqua } from "./faces.ts";
import type { Thread, Unread } from "./gen/thread.ts";
import { type SymbolName, symbol } from "./icons.ts";
import { Choices, type Ground, offersPeople, picker, pickers } from "./parts.ts";
import type { Place } from "./places.ts";
import { reading } from "./reading.ts";
import { SOUL } from "./settings/aqua.ts";
import { isShared, why } from "./thread.ts";
import { type Choice, apart, begun, givenAt, sharedThreads, titled, told } from "../../shared/src/names.ts";

export const DAY_MS = 86_400_000;
/** The day it is, as the home counts them. */
export const day = (): number => Math.floor(Date.now() / DAY_MS);
/** The day of a thread that is one of a day: its home made it on that day, and its id says when. */
export const dayIn = (thread: string): number => Math.floor(givenAt(thread) / DAY_MS);
/** What the thread of a day is called, once that is over. */
export const dateOf = (of: number): string => new Date(of * DAY_MS).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" });
/** Whether it is known who answers in the thread that is open: it is, it is being asked, or it could not be found out, and why. */
export type Answers = "known" | "asked" | { unknown: string };
const NONE_OF_THEIRS: Answers = { unknown: "This thread isn’t one of yours." };
/** How a thread stands, as its home last said. What was not said of it is left out. */
export interface Stands {
  /** One of the person's own, as the home lists it. */
  listed?: Thread;
  /** Of the one of a day: which day. */
  day?: number;
  /** What someone titled it, if anyone did. It is never what the other of a pair is called. */
  title?: string;
  /** Of a pair: who the other one is. */
  with?: string;
  kind?: "group" | "pair";
  others?: string[];
  seated?: number;
  /** Of a shared one: the home said that the person sits there no more. */
  over?: true;
  /** Whether the person put it away. */
  archived?: boolean;
  /** Of a shared one: whether what is said there reaches the person's Aqua. */
  aqua_listens?: boolean;
  /** A change of it is on its way, or it is read again after the home was out of reach: nothing is asked of it meanwhile. */
  asks?: true;
  /** Of today's, while there is none: whether that is because the person has said nothing here yet at all, or nothing today. */
  empty?: "first" | "day";
  /** Of the one that is open: whether it is known who answers there. */
  answers?: Answers;
  /** Which asking of the home said this last. */
  asking?: number;
}
/** The list is read in three parts. */
type Part = "own" | "shared" | "unread";
/** How long it is at the least until the home is told again how far a thread was seen: each time is a record there. */
const SEEN_MS = 10_000;
/** How far one was seen here: the place its person had in view last, the one the home took, and when it was told. */
interface Seen {
  place: number;
  told: number;
  at: number;
}
/** How long it is at the least from one reading of the list to the next, however often it changes. */
const AGAIN_MS = 1_000;
/** What a person changes of a thread. */
export type Change = { title?: string; archived?: boolean; aqua_listens?: boolean };

/** A title as a thread has it here, where anything of it can be seen. */
const named = (title: string | undefined): { title?: string } => {
  const seen = titled(title);
  return seen === undefined ? {} : { title: seen };
};
/** How one of the person's own stands, by its row. */
const own = (listed: Thread): Stands => ({ listed, archived: listed.archived, ...(listed.kind === "daily" && listed.day !== undefined && { day: listed.day }), ...named(listed.title) });
/** Where in a UUIDv7 its version stands, which is 7 in each, and its variant, which is one of 8, 9, a and b. */
const [VERSION, VARIANT] = [14, 19];
/** The name right after `thread`'s, whether or not a thread has it: what was made before that begins with this one. */
function after(thread: string): string {
  const digits = [...thread];
  const uuid = thread.indexOf("_") + 1;
  for (let at = digits.length - 1; at >= uuid; at--) {
    if (digits[at] === "-" || at === uuid + VERSION) continue;
    const [first, many] = at === uuid + VARIANT ? [8, 4] : [0, 16];
    const next = parseInt(digits[at] as string, 16) - first + 1;
    digits[at] = (first + (next % many)).toString(16);
    if (next < many) break;
  }
  return digits.join("");
}

/** Every shared thread the person sits in, as the home has it, those they put away among them. The list of them and whoever chooses among them read this. */
async function shared({ kernel }: Ground): Promise<Map<string, Stands>> {
  const sits = new Map<string, Stands>();
  for (let after: string | undefined, more = true; more; ) {
    const { threads: page } = await kernel.call("shared_thread.list", after ? { after } : {});
    for (const { thread, kind, title, others, seated, archived, aqua_listens } of page.threads) {
      const other = kind === "pair" ? others[0] : undefined;
      sits.set(thread, { kind, others, seated, archived, aqua_listens, ...named(title), ...(other !== undefined && { with: other }) });
    }
    after = page.threads.at(-1)?.thread;
    more = page.more && after !== undefined;
  }
  return sits;
}

/** Who else sits in `thread` to choose among, by what each is called as that is asked. */
export async function seated({ kernel, people }: Ground, thread: string): Promise<() => Choice[]> {
  const found: string[] = [];
  for (let after: string | undefined, more = true; more; ) {
    const { people: page } = await kernel.call("shared_thread.people", { thread, ...(after ? { after } : {}) });
    found.push(...page.people.filter((person) => person !== people.me?.person));
    after = page.people.at(-1);
    more = page.more && after !== undefined;
  }
  // Whoever came in since is told from one who left: each is here, or is no choice. Where who is here cannot be read, nobody is taken for gone.
  if (!found.every((person) => people.has(person))) await people.others();
  return () => found.filter((person) => people.has(person)).map((person) => [person, people.name(person)]);
}

/** What stands for Today among the threads to choose from: no thread has it as its id. */
export const TODAY = "today";

/** The places a note of what goes on can be said in, to choose among: Today, which is the thread of the day it comes, and a person's own threads that are of no day, the newest first, with whom of the crew each is. One of a day is there where it `stood` already, as that day's. */
export async function ownChoices({ kernel }: Ground, stood?: string): Promise<Choice[]> {
  const found: { thread: string; words: string }[] = [];
  for (let before: string | undefined, more = true; more; more = before !== undefined) {
    const { threads: page } = await kernel.call("thread.list", before ? { before } : {});
    for (const { id, kind, title, member, day } of page.threads) {
      const called = kind === "daily" ? dateOf(day ?? 0) : (titled(title) ?? "No title");
      if (kind !== "daily" || id === stood) found.push({ thread: id, words: member ? `${called}, with ${calledAs(member)}` : called });
    }
    before = page.next;
  }
  told(found, ({ thread }) => `, begun ${begun(thread)}`);
  return [[TODAY, "Today, whichever day that is"], ...found.map(({ thread, words }): Choice => [thread, words])];
}

/** Those of a person's crew to begin a thread with, each by what they are called. Whoever is retired answers in none. */
async function crewChoices({ kernel }: Ground): Promise<Choice[]> {
  const found: Choice[] = [];
  for (let after: string | undefined, more = true; more; more = after !== undefined) {
    const { crew } = await kernel.call("crew.list", after ? { after } : {});
    found.push(...crew.members.filter(({ retired }) => !retired).map(({ name, title }): Choice => [name, title]));
    after = crew.next;
  }
  return found;
}

/** The shared threads to choose among, and those put away too where `all` are wanted, by what each is called as that is asked. */
export async function sharedChoices(ground: Ground, all = false): Promise<() => readonly Choice[]> {
  const threads = [...(await shared(ground))].filter(([, { archived }]) => all || !archived).map(([thread, sits]) => ({ thread, ...sits }));
  return () => sharedThreads(threads, (person) => ground.people.name(person));
}

/** An edge of the list. */
type Side = "above" | "below";

export class Threads {
  readonly element = el("nav", { class: "threads", id: "thread-list", "aria-label": "Threads" });
  /** What is said of a way to a thread to whoever does not see its mark. */
  readonly #unseen = sayings();
  readonly #ground: Ground;
  /** Told that today's thread is known, or that the list is another. */
  readonly #changed: () => void;
  /** What the home said last of each thread, whichever reading or change it was said to: the list and the thread that is open read it here, and keep nothing of it. */
  readonly #said = new Map<string, Stands>();
  /** Those with a change on its way. */
  readonly #asks = new Set<string>();
  /** Those of which the home said nothing since it was out of reach. Somebody may have changed them meanwhile, here or elsewhere. */
  #old = new Set<string>();
  /** The person's own that are listed, and the shared ones they sit in. */
  #own: string[] = [];
  /** None before the home said which. */
  #sits: string[] | undefined;
  /** When the list that says so was asked for. */
  #sitsOf = 0;
  /** Those the home ended for the person, until it lists them again or lets them be read. */
  readonly #over = new Set<string>();
  /** Each asking of the home is one later than the one before. What an earlier one says of a thread counts for nothing once a later one has said it. */
  #asking = 0;
  #answers: Answers = "known";
  #looking = 0;
  #next: string | undefined;
  /** All of the person's own that are in use were listed. */
  #isWhole = false;
  /** There were none. */
  #isNew = false;
  /** Whether those that were put away are listed, in place of those that are not. */
  #archived = false;
  readonly #put = button("Show archived", () => {
    this.#turn(!this.#archived);
    void this.read();
  }, { class: "thread-history" });
  #here: string | undefined;
  /** How often its person went to a page. */
  #went = 0;
  /** Empties the form that begins a thread. */
  #empties = () => {};
  /** The day on which that was opened. */
  #since = 0;
  #focused: HTMLButtonElement | undefined;
  /** The buttons of the threads that are shown, by what each opens. */
  #links = new Map<string, HTMLButtonElement>();
  /** The way to those further down, while there are any. */
  #older: HTMLButtonElement | undefined;
  /** What tells that the list may not be as it was. */
  #changes: ReturnType<typeof reading> | undefined;
  /** It was told so, and the list was not begun to be read since. */
  #heard = false;
  /** The list is being read because of that, and when that was begun last. */
  #hearing = false;
  #heardAt = -AGAIN_MS;
  #later: ReturnType<typeof setTimeout> | undefined;
  /** How many of the person's own are to be listed at the least: as many as they read on to. */
  #depth = 0;
  /** The person's own are being read from the newest. */
  #isAnew = false;
  readonly #stopped = el("div", {});
  /** The last reading of each part of the list. */
  readonly #readings = { own: 0, shared: 0, unread: 0 };
  /** The threads in which something is that their person has not seen, as the home last said, with where the last of it stands. */
  #unread = new Map<string, Unread>();
  /** Whether there are any, as the host was told last. */
  #isAny = false;
  /** Where that is said as well, while the list is out of sight. */
  readonly #ways: HTMLElement[] = [];
  readonly #seen = new Map<string, Seen>();
  /** What tells the home of the one that is open once it may be told again. */
  #tells: ReturnType<typeof setTimeout> | undefined;
  /** The parts that could not be read. */
  readonly #missing = new Map<Part, { says: string; again: () => unknown }>();
  readonly #groups = el("div", { class: "thread-groups" });
  /** The two edges of the list. Each shows that the list goes on beyond it, and where a thread out of sight there has something unread, a way to it stands beyond that edge, in room of its own: none is new without a sign of it in sight, and the sign lies over no name. */
  readonly #edges = { above: this.#edge("above", "New ↑", "Unread further up"), below: this.#edge("below", "New ↓", "Unread further down") };
  /** Where the threads stand between the two. */
  readonly #rows = el("div", { class: "thread-rows" });
  readonly #trouble = el("p", { class: "trouble", role: "alert" });
  readonly #again = el("div", { class: "acts" });

  constructor(ground: Ground, changed: () => void) {
    this.#ground = ground;
    this.#changed = changed;
    this.element.append(
      this.#edges.above.way, this.#groups, this.#edges.below.way, this.#trouble, this.#again, this.#stopped, this.#begin(), this.#put, this.#unseen.element,
    );
    ground.people.says(this.element, () => this.#draw());
    crewSays(this.element, () => this.#draw());
    this.#groups.append(this.#edges.above.element, this.#rows, this.#edges.below.element);
    this.#groups.addEventListener("scroll", onceScrolled(() => this.#looks()));
    new ResizeObserver(() => this.#looks()).observe(this.#groups);
  }

  #edge(side: Side, label: string, says: string): { way: HTMLElement; element: HTMLElement } {
    const way = button(label, () => this.#beyond(side)[0]?.scrollIntoView({ block: "center" }), { "aria-label": says, hidden: "" });
    way.classList.add("thread-new");
    return { way, element: el("div", { class: `thread-edge ${side}` }) };
  }

  /** The ways to what is unread that are out of sight beyond the edge of `side`, the nearest first. */
  #beyond(side: Side): HTMLElement[] {
    const { scrollTop: top, clientHeight: high } = this.#groups;
    const middle = ({ offsetTop, offsetHeight }: HTMLElement) => offsetTop + offsetHeight / 2;
    const unread = [...this.#groups.querySelectorAll(".news")].map(({ parentElement }) => parentElement as HTMLElement);
    return side === "above" ? unread.filter((way) => middle(way) < top).reverse() : unread.filter((way) => middle(way) > top + high);
  }

  /** Says at each edge what is beyond it, as the list is drawn, scrolled, or given another height. */
  #looks(): void {
    const { scrollTop: top, clientHeight: high, scrollHeight: all } = this.#groups;
    for (const side of ["above", "below"] as const) {
      const { way, element } = this.#edges[side];
      element.toggleAttribute("data-more", side === "above" ? top > 1 : top + high < all - 1);
      way.hidden = this.#beyond(side).length === 0;
    }
  }

  /** `way` leads to the list: it is marked for as long as anything is unread. */
  marks(way: HTMLElement): void {
    this.#ways.push(way);
  }

  /** Marks `way`, a button to what is unread, or takes the mark away. Whoever does not see it is told in words, with what `besides` the button shows in no words of its own. */
  #marks(way: HTMLElement, is: boolean, besides?: string): void {
    way.querySelector(".news")?.remove();
    if (is) way.append(el("span", { class: "news" }));
    const words = [is && "unread", besides].filter(Boolean).join(", ");
    this.#unseen.of(way, words.charAt(0).toUpperCase() + words.slice(1));
  }

  /** Lists those that were put away, or those that are in use. */
  #turn(archived: boolean): void {
    if (archived !== this.#archived) [this.#own, this.#depth] = [[], 0];
    this.#archived = archived;
  }

  /** Today's thread, once something was said in it. */
  get today(): string | undefined {
    return this.daily(day()) ?? undefined;
  }

  /** The thread of the day `of`: null where there is none, and nothing where that is not known. */
  daily(of: number): string | null | undefined {
    for (const [id, is] of this.#said) if (is.day === of) return id;
    return this.#isWhole ? null : undefined;
  }

  /** Whether the person may still say something in `thread`, for all that is known. */
  sits(thread: string): boolean {
    return !this.#over.has(thread) && (!isShared(thread) || !this.#sits || this.#sits.includes(thread));
  }

  /** What is asked from now on is asked later than this. */
  get asking(): number {
    return this.#asking + 1;
  }

  /** Whether `thread` is the person's, once the home said so: of one that is shared, by a list that was asked for `since` then. */
  has(thread: string, since = 0): boolean | undefined {
    // Somebody may have seated them there since the list was read.
    if (isShared(thread) && this.#sitsOf < since) return undefined;
    if (!this.sits(thread) || (thread === this.#here && this.#answers === NONE_OF_THEIRS)) return false;
    return this.#said.has(thread) || undefined;
  }

  #listed(): Thread[] {
    return this.#own.flatMap((id) => this.#said.get(id)?.listed ?? []);
  }

  /** How `thread` stands. */
  stands(thread: string | undefined): Stands {
    if (thread === undefined) return this.daily(day()) === null ? { empty: this.#isNew ? "first" : "day" } : {};
    return { ...this.#said.get(thread), ...(!this.sits(thread) && { over: true as const }), ...((this.#asks.has(thread) || this.#old.has(thread)) && { asks: true as const }), ...(thread === this.#here && { answers: this.#answers }) };
  }

  /**
   * Finds out who answers in the thread that is open. Whoever it is with may
   * have been retired, or brought back, since the list was read, and one that
   * was opened by its address is in no list yet. In all others it is known.
   */
  async look(): Promise<void> {
    const looking = ++this.#looking;
    const thread = this.#here;
    const { listed: before, day: of } = (thread !== undefined && this.#said.get(thread)) || {};
    const isKnown = thread === undefined || !thread.startsWith("thr_") || of !== undefined || (before !== undefined && before.member === undefined);
    this.#answers = isKnown ? "known" : "asked";
    this.#changed();
    // One that is not listed just now is read by itself all the same where what is known of it is old.
    if (thread === undefined || (isKnown && !(before && this.#old.has(thread)))) return;
    const asked = ++this.#asking;
    try {
      const now = await this.#row(thread, before?.archived);
      if (looking !== this.#looking) return;
      if (!isKnown) this.#answers = now ? "known" : NONE_OF_THEIRS;
      if (now) this.#says(thread, own(now), asked);
    } catch (error) {
      if (looking !== this.#looking || isKnown) return;
      this.#answers = { unknown: why(error, "Your threads couldn’t be read.") };
    }
    this.#changed();
  }

  /** The home is out of reach: what it said is of before. */
  lost(): void {
    // Whatever was still being read is of before too.
    this.#readings.own++;
    this.#readings.shared++;
    this.#readings.unread++;
    this.#old = new Set(this.#said.keys());
    // Whether it took what it was told last is for it to say.
    for (const [thread, seen] of this.#seen) this.#seen.set(thread, { ...seen, told: 0 });
    this.#changed();
  }

  /** It is back: how the threads stand is read again, and who answers in the one that is open. */
  back(): void {
    this.#heardAt = -AGAIN_MS;
    this.#hears();
    void this.look();
  }

  /** The home said how `thread` stands, when it was `asked` so. */
  #says(thread: string, is: Stands, asked: number): void {
    if (asked < (this.#said.get(thread)?.asking ?? 0)) return;
    this.#said.set(thread, { ...is, asking: asked });
    this.#old.delete(thread);
  }

  /** The row of `thread` as it is now, wherever in the list it is. */
  async #row(thread: string, archived = false): Promise<Thread | undefined> {
    for (const away of [archived, !archived]) {
      const { threads } = await this.#ground.kernel.call("thread.list", { ...(away ? { archived: true } : {}), before: after(thread) });
      const now = threads.threads.find(({ id }) => id === thread);
      if (now) return now;
    }
  }

  /**
   * Follows whether the list may be another, whoever changed it. The home says that much and no more, so the list is
   * read again, by what its person may read then. The first word of it has the list read the first time.
   */
  follow(): void {
    this.#changes?.end();
    this.#changes = reading(this.#ground.kernel, "updates to your threads", "thread.changes", {}, {
      item: (item) => void ("item" in item && this.#hears()),
      reread: () => {},
      // Without it the list is read once all the same.
      live: (is) => void (is || this.#hears()),
    });
    this.#stopped.replaceChildren(this.#changes.element);
  }

  /** The list may be another: it is read at once, or once the last reading is over and as long ago as it has to be. However often it is told so by then, it is read once after the last. */
  #hears(): void {
    this.#heard = true;
    this.#hearsOn();
  }

  #hearsOn(): void {
    if (!this.#heard || this.#hearing) return;
    clearTimeout(this.#later);
    const wait = this.#heardAt + AGAIN_MS - Date.now();
    if (wait > 0) {
      this.#later = setTimeout(() => this.#hearsOn(), wait);
      (this.#later as { unref?(): void }).unref?.();
      return;
    }
    [this.#heard, this.#hearing, this.#heardAt] = [false, true, Date.now()];
    void this.read().finally(() => {
      this.#hearing = false;
      this.#hearsOn();
    });
  }

  /** Reads the list, as far as it is shown: the person's own, and those they share. */
  async read(): Promise<void> {
    await Promise.all([this.#readOwn(), this.#readShared(), this.#readUnread()]);
  }

  /** The person's own, from the newest as far as they are listed, or `on` from where the list ended; and with them the rows of the thread that is open, where it is on none of those pages. */
  async #pages(on: boolean): Promise<{ threads: Thread[]; next?: string | undefined; open: Thread[] }> {
    const [archived, most] = [this.#archived, on ? 0 : this.#depth];
    const threads: Thread[] = [];
    let before = on ? this.#next : undefined;
    do {
      const { threads: page } = await this.#ground.kernel.call("thread.list", { ...(archived ? { archived } : {}), ...(before ? { before } : {}) });
      threads.push(...page.threads);
      before = page.next;
    } while (before !== undefined && threads.length < most);
    // Where that cannot be read, the list says what it can, and the next reading looks for it again.
    const open = on ? [] : await this.#open(threads, archived, before === undefined).catch(() => []);
    return { threads, next: before, open };
  }

  /** The rows the page that is open needs, beside `listed`: of its own thread, or, before it is known which that is, of all there are of the days since it was opened. */
  async #open(listed: Thread[], archived: boolean, isWhole: boolean): Promise<Thread[]> {
    const here = this.#here;
    if (here === undefined || isShared(here) || listed.some(({ id }) => id === here)) return [];
    if (here !== "today") {
      const now = await this.#row(here, this.#said.get(here)?.archived);
      return now ? [now] : [];
    }
    const last = listed.at(-1);
    if (this.today !== undefined || (!archived && (isWhole || (last && dayIn(last.id) < this.#since)))) return [];
    const found: Thread[] = [];
    for (let before: string | undefined, more = true; more; ) {
      const { threads: page } = await this.#ground.kernel.call("thread.list", before ? { before } : {});
      found.push(...page.threads.filter(({ kind }) => kind === "daily"));
      before = page.next;
      more = before !== undefined && dayIn(before) >= this.#since;
    }
    return found;
  }

  /** Reads one page more of the person's own. Where they are being read anew that goes on as far instead: what is new would be missed by a page that follows on the old ones. */
  #readOn(): Promise<void> {
    this.#depth = this.#own.length + 1;
    return this.#readOwn(!this.#isAnew);
  }

  #readOwn(on = false): Promise<void> {
    this.#isAnew = !on;
    const asked = ++this.#asking;
    return this.#part("own", this.#pages(on), ({ threads, next, open }) => {
      this.#isAnew = false;
      for (const listed of [...threads, ...open]) this.#says(listed.id, own(listed), asked);
      this.#own = [...(on ? this.#own : []), ...threads.map(({ id }) => id)];
      this.#depth = this.#own.length;
      this.#next = next;
      if (!this.#archived) [this.#isWhole, this.#isNew] = [this.#next === undefined, this.#own.length === 0];
      // The list may say it of the open one, or be the newer: one that is waited for, or could not be read, is looked for from here.
      if (this.#answers !== "known") void this.look();
    }, "Your own threads couldn’t be read.", () => this.#readOwn(on));
  }

  #readShared(): Promise<void> {
    const asked = ++this.#asking;
    return this.#part("shared", shared(this.#ground), (sits) => {
      for (const [id, is] of sits) {
        this.#says(id, is, asked);
        this.#over.delete(id);
      }
      [this.#sits, this.#sitsOf] = [[...sits.keys()], asked];
    }, "The threads you share couldn’t be read.", () => this.#readShared());
  }

  #readUnread(): Promise<void> {
    return this.#part("unread", this.#allUnread(), (unread) => {
      this.#unread = new Map(unread.map((news) => [news.thread, news]));
      for (const thread of this.#unread.keys()) this.#tell(thread);
    }, "What is unread couldn’t be read.", () => this.#readUnread());
  }

  async #allUnread(): Promise<Unread[]> {
    const all: Unread[] = [];
    for (let more = true; more; ) {
      const after = all.at(-1)?.thread;
      const { unread } = await this.#ground.kernel.call("thread.unread", after ? { after } : {});
      all.push(...unread.threads);
      more = unread.more && unread.threads.length > 0;
    }
    return all;
  }

  /** Its person has `thread` before them, up to `place`. */
  sees(thread: string, place: number): void {
    const seen = this.#seen.get(thread) ?? { place: 0, told: 0, at: 0 };
    if (place <= seen.place) return;
    const was = this.#isNews(thread);
    this.#seen.set(thread, { ...seen, place });
    this.#tell(thread);
    if (was !== this.#isNews(thread)) this.#draw();
  }

  /** Whether something is in `thread` that its person has not seen. The home says that; what is before their eyes meanwhile is not marked. */
  #isNews(thread: string): boolean {
    const news = this.#unread.get(thread);
    return news !== undefined && news.seq > (this.#seen.get(thread)?.place ?? 0);
  }

  /**
   * Tells the home that `thread` was seen, where that covers all it said was unread there: once in a while for the one
   * that is open, and at once for one that was left. It tells every other page of this person's.
   */
  #tell(thread: string): void {
    const [seen, news] = [this.#seen.get(thread), this.#unread.get(thread)];
    if (!seen || !news || seen.place < news.seq || seen.told >= news.seq) return;
    const wait = thread === this.#here ? seen.at + SEEN_MS - Date.now() : 0;
    if (wait > 0) {
      clearTimeout(this.#tells);
      this.#tells = setTimeout(() => this.#tell(thread), wait);
      (this.#tells as { unref?(): void }).unref?.();
      return;
    }
    const { place, told } = seen;
    this.#seen.set(thread, { place, told: place, at: Date.now() });
    this.#ground.kernel.call("thread.seen", { thread, seq: place }).catch(() => {
      // It is told again later, for as long as the home says that it is unread.
      const now = this.#seen.get(thread);
      if (now?.told === place) this.#seen.set(thread, { ...now, told });
      setTimeout(() => this.#tell(thread), SEEN_MS);
    });
  }

  /**
   * One part of the list that was asked for. What it says counts whatever
   * becomes of the other, and only a later reading of the same part takes its
   * place. Where it failed that is said, and it can be asked for `again`.
   */
  async #part<Read>(part: Part, asked: Promise<Read>, takes: (read: Read) => void, otherwise: string, again: () => unknown): Promise<void> {
    const reading = ++this.#readings[part];
    this.#lacks(part);
    try {
      const read = await asked;
      if (reading !== this.#readings[part]) return;
      takes(read);
    } catch (error) {
      if (reading !== this.#readings[part]) return;
      this.#lacks(part, { says: [otherwise, why(error, "")].filter(Boolean).join(" "), again });
    }
    this.#draw();
    this.#changed();
  }

  /** Says what is missing of the list, with the way to read just that again. */
  #lacks(part: Part, missing?: { says: string; again: () => unknown }): void {
    if (missing) this.#missing.set(part, missing);
    else this.#missing.delete(part);
    const all = [...this.#missing.values()];
    this.#trouble.textContent = all.map(({ says }) => says).join(" ");
    this.#again.replaceChildren(...(all.length > 0 ? [button("Try again", () => Promise.all(all.map(({ again }) => again())))] : []));
  }

  /** Shows which thread is open. */
  show(place: Place): void {
    const left = this.#here;
    this.#went++;
    this.#here = place.page === "thread" ? (place.thread ?? "today") : undefined;
    this.#since = day();
    if (left !== undefined && left !== this.#here) this.#tell(left);
    void this.look();
    this.#draw();
  }

  /** `thread` is one of a day, whatever can be read of it by now. The word of it may come on the next day. */
  begun(thread: string): void {
    if (!this.#said.has(thread)) this.#said.set(thread, { day: dayIn(thread) });
  }

  /** `thread` is the one that is open: today's too is one of its day, and stays that as the day ends. */
  opens(thread: string): void {
    if (isShared(thread)) return;
    const is = this.#said.get(thread);
    if (this.#here === thread || (!is?.listed && is?.day === undefined)) return;
    this.#here = thread;
    void this.look();
    this.#draw();
  }

  /** Has the home change `thread`, one change at a time. It is refused as the home refuses it. */
  async change(thread: string, change: Change): Promise<void> {
    if (this.#asks.has(thread)) return;
    this.#asks.add(thread);
    this.#changed();
    const { kernel } = this.#ground;
    try {
      if (isShared(thread)) await kernel.call("shared_thread.update", { thread, ...change });
      else await kernel.call("thread.update", { thread, ...change });
      const { listed, title, ...is } = this.#said.get(thread) ?? {};
      const { title: called = title, ...how } = change;
      this.#said.set(thread, { ...is, ...how, asking: ++this.#asking, ...named(called), ...(listed && { listed: { ...listed, ...change } }) });
      // One that is brought back is seen among those in use.
      if (change.archived === false) this.#turn(false);
      // What was being read is of before.
      void this.read();
    } finally {
      this.#asks.delete(thread);
      this.#draw();
      this.#changed();
    }
  }

  /** The home shows the person `thread` no more. It stays on the screen as it is, and the list is read again. */
  over(thread: string): void {
    this.#over.add(thread);
    this.#changed();
    void this.read();
  }

  /** The home lets the person read `thread` again, whatever it said before: they sit there. */
  sitsAgain(thread: string): void {
    this.#over.delete(thread);
    if (!this.#sits?.includes(thread)) this.#sits?.push(thread);
    void this.read();
  }

  /** The person sits in `thread` no more. */
  left(thread: string): void {
    this.#said.delete(thread);
    this.#sits = this.#sits?.filter((id) => id !== thread);
    this.#changed();
    void this.read();
  }

  focuses(): void {
    focuses(this.#focused);
  }

  /** This computer is let in no more: nothing that was typed or chosen for a thread stays in the form. */
  forgets(): void {
    this.#empties();
  }

  #draw(): void {
    const { go, people } = this.#ground;
    // Whoever goes through the list by the keyboard stays at what they are at, whatever changes about it.
    const at = focused();
    const [thread] = [...this.#links].find(([, link]) => link === at) ?? [];
    const isOlder = at !== null && at === this.#older;
    this.#links = new Map();
    this.#focused = undefined;
    const today = this.today;
    const open = (label: string, place: Place & { page: "thread" }, picture: SymbolName | { member: string; retired: boolean }, seat?: string, pair = false, since = "") => {
      // Of what it says, the title alone is cut short: whom a pair is with always stands.
      // A group says who sits there whatever it is titled, a name among it: only a pair nobody titled, which is called by the other one, says them once.
      const beside = seat !== undefined && (!pair || seat !== label) && `With ${seat}`;
      const current = (place.thread ?? "today") === this.#here || (place.thread === undefined && today !== undefined && today === this.#here);
      const made = button(label, () => go(place), { class: pair ? "thread-link pair" : "thread-link", "aria-current": current ? "page" : undefined });
      // The row is called by all that stands in it. Its whole title is at the title, which alone is cut short: at the row it would be said once more, as what the row is described by.
      made.replaceChildren(typeof picture === "string" ? symbol(picture) : face(picture.member, picture), el("span", {}, el("span", { class: "thread-title", title: label }, label), beside && el("small", {}, beside), since !== "" && el("small", { class: "begun" }, since)));
      const thread = place.thread ?? today;
      // Its picture alone shows that two people's is theirs.
      this.#marks(made, thread !== undefined && this.#isNews(thread), pair ? "between the two of you" : undefined);
      if (current || this.#focused === undefined) this.#focused = made;
      this.#links.set(place.thread ?? "today", made);
      return made;
    };
    /** When each of `rows` that reads as another does was begun, by its words: those that were begun in one moment are numbered. */
    const since = (rows: readonly Choice[]): ReadonlyMap<string, string> => {
      const alike = rows.filter(([, words]) => rows.filter(([, other]) => other === words).length > 1);
      return new Map(apart(alike.map(([id]) => [id, `Begun ${begun(id)}`])));
    };
    // Two people's has a picture of its own and always says whom it is with: under its title, or in its place where it has none.
    // A group says who else sits there, so that two of one title are told apart, and when it was begun where another reads the same.
    const shared = (ids: string[]) => {
      const rows = ids.map((id) => {
        const { title, with: other, others = [], seated = 1 } = this.stands(id);
        const seat = other === undefined ? people.among(others, seated - 1) : people.name(other);
        return { id, label: title ?? seat ?? "Shared thread", seat, isPair: other !== undefined };
      });
      const groups = since(rows.filter(({ isPair }) => !isPair).map(({ id, label, seat }) => [id, `${label}, with ${seat}`]));
      return rows.map(({ id, label, seat, isPair }) => open(label, { page: "thread", thread: id }, isPair ? "person" : "shared", seat, isPair, groups.get(id)));
    };
    const mine = (threads: readonly Thread[], called: (thread: Thread) => string) => {
      const alike = since(threads.map((thread) => [thread.id, called(thread)]));
      return threads.map((thread) => open(called(thread), { page: "thread", thread: thread.id }, thread.member === undefined ? "threads" : { member: thread.member, retired: thread.retired === true }, undefined, false, alike.get(thread.id)));
    };
    const daily = open("Today", { page: "thread" }, { member: SOUL, retired: false });
    const own = this.#listed().filter(({ id, archived }) => id !== today && archived === this.#archived);
    // The one that is open is listed though it is not among those that are, or not read yet.
    const sits = (this.#sits ?? []).filter((id) => id === this.#here || this.#said.get(id)?.archived === this.#archived);
    if (isShared(this.#here) && !sits.includes(this.#here as string)) sits.push(this.#here as string);
    const group = (title: string, buttons: HTMLElement[]) => buttons.length > 0 && el("section", { class: "thread-group" }, el("h2", {}, title), ...buttons);
    const of = (kind: Thread["kind"]) => own.filter((thread) => thread.kind === kind);
    const more = (this.#older = this.#next === undefined ? undefined : button("Older", () => this.#readOn(), { class: "thread-history" }));
    // What is unread in a thread that is not shown is said at the way to it: further down, or among the others.
    const hidden = [...this.#unread.values()].filter(({ thread }) => this.#isNews(thread) && thread !== today && !own.some(({ id }) => id === thread) && !sits.includes(thread));
    if (more) this.#marks(more, hidden.some(({ archived }) => archived === this.#archived));
    const shows = this.#archived ? "Show active" : "Show archived";
    this.#put.replaceChildren(symbol("stored"), shows);
    this.#put.setAttribute("title", shows);
    this.#marks(this.#put, hidden.some(({ archived }) => archived !== this.#archived));
    const isAny = [...this.#unread.keys()].some((thread) => this.#isNews(thread));
    if (isAny !== this.#isAny) {
      this.#ground.kernel.unread((this.#isAny = isAny));
      for (const way of this.#ways) this.#marks(way, isAny);
    }
    const called = (id: string) => this.#said.get(id)?.title ?? "No title";
    const groups = [
      group("Your threads", mine(of("workspace"), ({ id }) => called(id))),
      group("With your crew", mine(of("crew"), ({ id, member }) => (member ? `${called(id)} (${calledAs(member)})` : called(id)))),
      group("Shared threads", shared(sits)),
      group("Other days", of("daily").map((thread) => open(dateOf(thread.day ?? 0), { page: "thread", thread: thread.id }, "today"))),
    ];
    this.#rows.replaceChildren(
      daily,
      ...groups.filter((group) => group !== false),
      ...(more ? [more] : []),
    );
    this.#looks();
    // Where that is gone they are at the one that is open. What came by Older stays in sight: nothing is scrolled to that.
    if (isOlder) focuses(this.#older ?? this.#focused, { preventScroll: true });
    else if (thread !== undefined) focuses(this.#links.get(thread) ?? this.#focused);
  }

  /** Made as something is pressed that begins a thread, it opens that once the home has answered: whoever went to a page meanwhile stays there, and has the thread in the list. */
  opening(): (place: Place & { page: "thread" }, done?: string) => void {
    const went = this.#went;
    return (place, done) => void (this.#went === went && this.#ground.go(place, done));
  }

  /** The thread its person has with `whom`, which begins where they have none yet. */
  async pairs(whom: string): Promise<string> {
    const { thread } = (await this.#ground.kernel.call("shared_thread.pair", { person: whom })).paired;
    // One the two have already keeps what they titled it, and whether it is put away: the list says that.
    this.#said.set(thread, { ...this.#said.get(thread), kind: "pair", with: whom, others: [whom], seated: 2 });
    if (!this.#sits?.includes(thread)) this.#sits?.push(thread);
    void this.read();
    return thread;
  }

  /** Begins a thread: one's own, one with a member of the crew, one to share, or one with another person. */
  #begin(): HTMLElement {
    const { kernel, go } = this.#ground;
    const kind = el("select", { "aria-label": "What kind of thread" }, ...[["own", "For some work"], ["crew", "With one of your crew"], ["shared", "To share"], ["pair", "With one person"]].map(([value, label]) => el("option", { value }, label)));
    kind.value = "own";
    const title = el("input", { "aria-label": "Title", maxlength: "120" });
    const members = new Choices("Nobody else is in your crew yet.", { ofPeople: true });
    /** The face of whoever is chosen of them. */
    const facing = el("span", { class: "facing", hidden: "" });
    const crew = picker("Which of your crew", members, { chose: () => faces() });
    const faces = () => {
      const chosen = crew.read();
      facing.hidden = chosen === undefined;
      // Whoever of them is the Aqua has the drop beside their face: a system's own list takes no drawing.
      facing.replaceChildren(...(chosen === undefined ? [] : [face(chosen), ...(isTheAqua(chosen) ? [aquaMark()] : [])]));
    };
    crewSays(facing, faces);
    // While the list is read anew nobody counts as chosen, and whoever was does once it is whole.
    members.watch(faces);
    const others = new Choices("Nobody else is on this CYFR yet.", { ofPeople: true });
    const [one, several] = [picker("With whom", others), pickers("People to add", others)];
    const titleField = el("label", {}, el("span", {}, "Title"), title, el("small", {}, "You can change it later."));
    const adds = button("Add to your crew", () => go({ page: "settings", section: "aqua" }));
    members.watch(() => void (adds.hidden = members.state !== "whole" || members.now.length > 0));
    adds.hidden = true;
    const crewField = el("div", { class: "filling", hidden: "" }, el("label", {}, el("span", {}, "Which of your crew"), el("span", { class: "faced" }, facing, crew.element)), adds);
    const oneField = el("label", { hidden: "" }, el("span", {}, "With whom"), one.element);
    const severalField = el("fieldset", { hidden: "" }, el("legend", {}, "People (optional)"), several.element);
    const shows = () => {
      titleField.hidden = kind.value === "pair";
      crewField.hidden = kind.value !== "crew";
      oneField.hidden = kind.value !== "pair";
      severalField.hidden = kind.value !== "shared";
    };
    kind.addEventListener("change", shows);
    const trouble = el("p", { class: "trouble", role: "alert" });
    /** How often something was typed or chosen here, and how often it was all taken away. */
    let [edits, emptied] = [0, 0];
    const begin = button("New thread", async () => {
      const called = title.value.trim();
      trouble.textContent = "";
      // The form stays theirs while the home answers: what they type for the next one is not this one's.
      const [edited, was, opens] = [edits, emptied, this.opening()];
      const open = (thread: string, fresh?: true) => {
        if (edits !== edited) return;
        empties();
        opens({ page: "thread", thread, begun: true, ...(fresh && { fresh }) }, fresh ? "The thread was made." : undefined);
      };
      const [whom, member] = [one.read(), crew.read()];
      const chosen = kind.value === "pair" ? one : kind.value === "crew" ? crew : undefined;
      const wants = chosen ? (chosen.wants() ?? (chosen.read() === undefined ? "Choose who it is with first." : undefined)) : kind.value === "shared" ? several.wants() : undefined;
      const lacks = wants ?? (kind.value !== "pair" && called === "" ? "Give it a title first." : undefined);
      if (lacks !== undefined) return void (trouble.textContent = lacks);
      begin.disabled = true;
      try {
        if (kind.value === "shared") {
          const people = several.read();
          const { created } = await kernel.call("shared_thread.create", { title: called, ...(people.length > 0 && { people }) });
          this.#said.set(created.thread, { kind: "group", ...named(called), others: people, seated: 1 + people.length, archived: false, aqua_listens: false });
          this.#sits?.push(created.thread);
          open(created.thread, true);
          // What was being read is of before there was this one.
          return void this.read();
        }
        if (whom !== undefined && kind.value === "pair") {
          return open(await this.pairs(whom));
        }
        const { created } = await kernel.call("thread.create", { title: called, ...(kind.value === "crew" && member !== undefined && { member }) });
        await this.read();
        return open(created.thread, true);
      } catch (error) {
        // Of what was taken away since, as this computer was let in no more, nothing is said.
        if (emptied === was) trouble.textContent = why(error, "That thread couldn’t be started.");
      } finally {
        begin.disabled = false;
      }
    });
    begin.classList.add("primary");
    title.addEventListener("keydown", (event) => {
      if (event.key !== "Enter" || event.isComposing || event.keyCode === 229) return;
      event.preventDefault();
      if (!event.repeat) begin.click();
    });
    const folded = floating(el("details", { class: "form new-thread" },
      el("summary", { title: "New thread" }, symbol("plus"), "New thread"),
      el("div", { class: "form-panel", tabindex: "-1" }, el("label", {}, el("span", {}, "Thread type"), kind), titleField, crewField, oneField, severalField, trouble, begin),
    ));
    offersPeople(this.#ground, others, folded);
    folded.addEventListener("toggle", () => void (folded.open && members.again(() => crewChoices(this.#ground))));
    for (const edited of ["input", "change"]) folded.addEventListener(edited, () => void edits++);
    const empties = (this.#empties = () => {
      folded.open = false;
      edits++;
      emptied++;
      title.value = trouble.textContent = "";
      crew.clear();
      faces();
      one.clear();
      several.clear();
    });
    return folded;
  }
}
