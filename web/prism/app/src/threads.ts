// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The threads a person is in, in one list: today's, their own, and those
// they share. There is one list and nothing to switch it by: a person has
// one athanor, and whoever sits in a shared thread sits there as any other.

import { button, el, floating } from "./dom.ts";
import type { Thread } from "./gen/thread.ts";
import { type SymbolName, symbol } from "./icons.ts";
import { Choices, type Ground, offersPeople, picker, pickers } from "./parts.ts";
import type { Place } from "./places.ts";
import { isShared, why } from "./thread.ts";
import { type Choice, begun, sharedThreads, told } from "../../shared/src/names.ts";

const DAY_MS = 86_400_000;
/** The day it is, as the home counts them. */
export const day = (): number => Math.floor(Date.now() / DAY_MS);
/** How a thread stands, as its home last said. What was not said of it is left out. */
export interface Stands {
  /** One of the person's own, as the home lists it. */
  listed?: Thread;
  /** What someone titled it, if anyone did. It is never what the other of a pair is called. */
  title?: string;
  /** Of a pair: who the other one is. */
  with?: string;
  kind?: "group" | "pair";
  others?: string[];
  seated?: number;
  /** Whether the person put it away. */
  archived?: boolean;
  /** Of a shared one: whether what is said there reaches the person's Aqua. */
  aqua_listens?: boolean;
  /** A change of it is on its way. */
  asks?: true;
}
/** What a person changes of a thread. */
export type Change = { title?: string; archived?: boolean; aqua_listens?: boolean };

/** Every shared thread the person sits in, as the home has it, those they put away among them. The list of them and whoever chooses among them read this. */
async function shared({ kernel }: Ground): Promise<Map<string, Stands>> {
  const sits = new Map<string, Stands>();
  for (let after: string | undefined, more = true; more; ) {
    const { threads: page } = await kernel.call("shared_thread.list", after ? { after } : {});
    for (const { thread, kind, title, others, seated, archived, aqua_listens } of page.threads) {
      const other = kind === "pair" ? others[0] : undefined;
      sits.set(thread, { kind, others, seated, archived, aqua_listens, ...(title !== undefined && { title }), ...(other !== undefined && { with: other }) });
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
  return () => found.map((person) => [person, people.name(person)]);
}

/** The threads of a person's own to choose among, the newest first, and which of them is with whom of the crew. A Daily one is of its day alone, and what goes on is said in none. */
export async function ownChoices({ kernel }: Ground): Promise<Choice[]> {
  const found: { thread: string; words: string }[] = [];
  for (let before: string | undefined, more = true; more; more = before !== undefined) {
    const { threads: page } = await kernel.call("thread.list", before ? { before } : {});
    for (const { id, kind, title, member } of page.threads) {
      if (kind !== "daily") found.push({ thread: id, words: member ? `${title}, with ${member}` : title });
    }
    before = page.next;
  }
  told(found, ({ thread }) => `, begun ${begun(thread)}`);
  return found.map(({ thread, words }) => [thread, words]);
}

/** The shared threads to choose among, and those put away too where `all` are wanted, by what each is called as that is asked. */
export async function sharedChoices(ground: Ground, all = false): Promise<() => Choice[]> {
  const threads = [...(await shared(ground))].filter(([, { archived }]) => all || !archived).map(([thread, sits]) => ({ thread, ...sits }));
  return () => sharedThreads(threads, (person) => ground.people.name(person));
}

export class Threads {
  readonly element = el("nav", { class: "threads", id: "thread-list", "aria-label": "Threads" });
  readonly #ground: Ground;
  /** Told that today's thread is known, or that the list is another. */
  readonly #changed: () => void;
  /** What the home said last of each thread, whichever reading or change it was said to: the list and the thread that is open read it here, and keep nothing of it. */
  readonly #said = new Map<string, Stands>();
  /** Those with a change on its way. */
  readonly #asks = new Set<string>();
  /** The person's own that are listed, and the shared ones they sit in. */
  #own: string[] = [];
  /** None before the home said which. */
  #sits: string[] | undefined;
  #next: string | undefined;
  /** All of the person's own that are in use were listed. */
  #isWhole = false;
  /** Whether those that were put away are listed, in place of those that are not. */
  #archived = false;
  readonly #put = button("Show those put away", () => {
    this.#turn(!this.#archived);
    void this.read();
  }, { class: "thread-history" });
  #here: string | undefined;
  #focused: HTMLButtonElement | undefined;
  #reading = 0;
  readonly #groups = el("div", { class: "thread-groups" });
  readonly #trouble = el("p", { class: "trouble", role: "alert" });

  constructor(ground: Ground, changed: () => void) {
    this.#ground = ground;
    this.#changed = changed;
    this.element.append(
      this.#groups, this.#trouble, this.#begin(), this.#put,
    );
    ground.people.says(this.element, () => this.#draw());
  }

  /** Lists those that were put away, or those that are in use. */
  #turn(archived: boolean): void {
    this.#archived = archived;
    this.#put.textContent = archived ? "Show those in use" : "Show those put away";
  }

  /** Today's thread, once something was said in it. */
  get today(): string | undefined {
    return this.daily(day()) ?? undefined;
  }

  /** The thread of the day `of`: null where there is none, and nothing where that is not known. */
  daily(of: number): string | null | undefined {
    for (const [id, { listed }] of this.#said) if (listed?.kind === "daily" && listed.day === of) return id;
    return this.#isWhole ? null : undefined;
  }

  /** Whether the person may still say something in `thread`, for all that is known. */
  sits(thread: string): boolean {
    return !isShared(thread) || !this.#sits || this.#sits.includes(thread);
  }

  #listed(): Thread[] {
    return this.#own.flatMap((id) => this.#said.get(id)?.listed ?? []);
  }

  /** How `thread` stands. */
  stands(thread: string | undefined): Stands {
    if (thread === undefined) return {};
    return { ...this.#said.get(thread), ...(this.#asks.has(thread) && { asks: true as const }) };
  }

  /** Reads the list from its start, or `on` from where it ended. */
  async read(on = false): Promise<void> {
    const reading = ++this.#reading;
    this.#trouble.textContent = "";
    try {
      const own = this.#ground.kernel.call("thread.list", { ...(this.#archived ? { archived: true } : {}), ...(on && this.#next ? { before: this.#next } : {}) });
      // A person's own are shown whatever became of the rest.
      const kept = (error: unknown) => {
        if (reading === this.#reading) this.#trouble.textContent = why(error, "The threads you share could not be read.");
      };
      const [{ threads }, sits] = await Promise.all([own, on ? undefined : shared(this.#ground).catch(kept)]);
      if (reading !== this.#reading) return;
      for (const [id, is] of sits ?? []) this.#said.set(id, is);
      if (sits) this.#sits = [...sits.keys()];
      for (const listed of threads.threads) this.#said.set(listed.id, { listed, title: listed.title, archived: listed.archived });
      this.#own = [...(on ? this.#own : []), ...threads.threads.map(({ id }) => id)];
      this.#next = threads.next;
      if (!this.#archived) this.#isWhole = this.#next === undefined;
    } catch (error) {
      if (reading !== this.#reading) return;
      this.#trouble.textContent = why(error, "Your threads could not be read.");
    }
    this.#draw();
    this.#changed();
  }

  /** Shows which thread is open. */
  show(place: Place): void {
    this.#here = place.page === "thread" ? (place.thread ?? "today") : undefined;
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
      const { listed, ...is } = this.#said.get(thread) ?? {};
      this.#said.set(thread, { ...is, ...change, ...(listed && { listed: { ...listed, ...change } }) });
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

  /** The person sits in `thread` no more. */
  left(thread: string): void {
    this.#said.delete(thread);
    this.#sits = this.#sits?.filter((id) => id !== thread);
    this.#changed();
    void this.read();
  }

  focus(): void {
    this.#focused?.focus();
  }

  #draw(): void {
    const { go, people } = this.#ground;
    this.#focused = undefined;
    const open = (label: string, place: Place & { page: "thread" }, picture: SymbolName, seat?: string, pair = false) => {
      const current = (place.thread ?? "today") === this.#here;
      const made = button(label, () => go(place), {
        class: pair ? "thread-link pair" : "thread-link",
        title: seat !== undefined && (!pair || seat !== label) ? `${label} · With ${seat}` : label,
        "aria-description": seat ? (pair ? `With ${seat} alone` : `With ${seat}`) : undefined,
        "aria-current": current ? "page" : undefined,
      });
      // Of what it says, the title alone is cut short: whom a pair is with always stands.
      // A group says who sits there whatever it is titled, a name among it: only a pair nobody titled, which is called by the other one, says them once.
      const beside = seat !== undefined && (!pair || seat !== label);
      made.replaceChildren(symbol(picture), el("span", {}, el("span", { class: "thread-title" }, label), beside && el("small", {}, `With ${seat}`)));
      if (current || this.#focused === undefined) this.#focused = made;
      return made;
    };
    // Two people's has a picture of its own and always says whom it is with: under its title, or in its place where it has none.
    // A group says who else sits there, so that two of one title are told apart.
    const shared = (id: string, { title, with: other, others = [], seated = 1 }: Stands) => {
      const seat = other === undefined ? people.among(others, seated - 1) : people.name(other);
      return open(title ?? seat ?? "Shared thread", { page: "thread", thread: id }, other === undefined ? "shared" : "person", seat, other !== undefined);
    };
    const daily = open("Today", { page: "thread" }, "today");
    const today = this.today;
    const days = (thread: Thread) => (thread.day === undefined ? thread.title : new Date(thread.day * DAY_MS).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" }));
    const own = this.#listed().filter(({ id }) => id !== today);
    // The one that is open is listed though it is not among those that are, or not read yet.
    const sits = (this.#sits ?? []).filter((id) => id === this.#here || this.#said.get(id)?.archived === this.#archived);
    if (isShared(this.#here) && !sits.includes(this.#here as string)) sits.push(this.#here as string);
    const group = (title: string, buttons: HTMLElement[]) => buttons.length > 0 && el("section", { class: "thread-group" }, el("h2", {}, title), ...buttons);
    const of = (kind: Thread["kind"]) => own.filter((thread) => thread.kind === kind);
    const more = this.#next !== undefined && button("Older", () => this.read(true), { class: "thread-history" });
    const groups = [
      group("Your threads", of("workspace").map(({ id, title }) => open(title, { page: "thread", thread: id }, "threads"))),
      group("With your crew", of("crew").map(({ id, title, member }) => open(member ? `${title} (${member})` : title, { page: "thread", thread: id }, "threads"))),
      group("Shared threads", sits.map((id) => shared(id, this.stands(id)))),
      group("Other days", of("daily").map((thread) => open(days(thread), { page: "thread", thread: thread.id }, "today"))),
    ];
    this.#groups.replaceChildren(
      daily,
      ...groups.filter((group) => group !== false),
      ...(more ? [more] : []),
    );
  }

  /** Begins a thread: one's own, one with a member of the crew, one to share, or one with another person. */
  #begin(): HTMLElement {
    const { kernel, go } = this.#ground;
    const kind = el("select", { "aria-label": "What kind of thread" }, ...[["own", "For some work"], ["crew", "With one of your crew"], ["shared", "To share"], ["pair", "With one person"]].map(([value, label]) => el("option", { value }, label)));
    kind.value = "own";
    const title = el("input", { "aria-label": "Title", maxlength: "120" });
    const crew = el("input", { "aria-label": "With whom", placeholder: "Which of your crew" });
    const others = new Choices("Nobody else is here yet.");
    const [one, several] = [picker("With whom", others), pickers("People to seat", others)];
    const titleField = el("label", {}, el("span", {}, "Title"), title);
    const crewField = el("label", { hidden: "" }, el("span", {}, "With whom"), crew);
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
    const begin = button("New thread", async () => {
      const called = title.value.trim();
      trouble.textContent = "";
      const whom = one.read();
      if (kind.value === "pair" && whom === undefined) return void (trouble.textContent = "Choose who it is with first.");
      begin.disabled = true;
      try {
        if (kind.value === "shared") {
          const people = several.read();
          const { created } = await kernel.call("shared_thread.create", { title: called, ...(people.length > 0 && { people }) });
          this.#said.set(created.thread, { kind: "group", title: called, others: people, seated: 1 + people.length, archived: false, aqua_listens: false });
          this.#sits?.push(created.thread);
          open(created.thread, true);
          // What was being read is of before there was this one.
          return void this.read();
        }
        if (whom !== undefined && kind.value === "pair") {
          const { paired } = await kernel.call("shared_thread.pair", { person: whom });
          // One the two have already keeps what they titled it, and whether it is put away: the list says that.
          this.#said.set(paired.thread, { ...this.#said.get(paired.thread), kind: "pair", with: whom, others: [whom], seated: 2 });
          if (!this.#sits?.includes(paired.thread)) this.#sits?.push(paired.thread);
          open(paired.thread);
          return void this.read();
        }
        const { created } = await kernel.call("thread.create", { title: called, ...(kind.value === "crew" ? { member: crew.value.trim() } : {}) });
        await this.read();
        return open(created.thread, true);
      } catch (error) {
        trouble.textContent = why(error, "That thread could not be begun.");
      } finally {
        begin.disabled = false;
      }
    });
    begin.classList.add("primary");
    const folded = floating(el("details", { class: "form new-thread" },
      el("summary", {}, symbol("plus"), "Begin a thread"),
      el("div", { class: "form-panel", tabindex: "-1" }, el("label", {}, el("span", {}, "Thread type"), kind), titleField, crewField, oneField, severalField, trouble, begin),
    ));
    offersPeople(this.#ground, others, folded);
    function open(thread: string, fresh?: true): void {
      folded.open = false;
      title.value = crew.value = "";
      one.clear();
      several.clear();
      go({ page: "thread", thread, ...(fresh && { fresh }) });
    }
    return folded;
  }
}
