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
import { why } from "./thread.ts";
import { type Choice, begun, sharedThreads, titled, told, untitled } from "../../shared/src/names.ts";

const DAY_MS = 86_400_000;
/** Whether it is known who answers in the thread that is open: it is, it is being asked, or it could not be found out, and why. */
export type Answers = "known" | "asked" | { unknown: string };
/** A shared thread as the list has it: what someone titled it, if anyone did, and of a pair who the other one is. The two are never one field. */
export type Shared = { title?: string; with?: string; kind?: "group" | "pair"; others?: string[]; seated?: number };
/** A title as a thread has it here, where anything of it can be seen. */
const named = (title: string | undefined): { title?: string } => {
  const seen = titled(title);
  return seen === undefined ? {} : { title: seen };
};
/** One of the person's own, by its title as it is shown. */
const shownAs = (thread: Thread): Thread => ({ ...thread, title: titled(thread.title) ?? "" });
/** The name right after `thread`'s, whether or not a thread has it: what was made before that begins with this one. */
function after(thread: string): string {
  const digits = [...thread];
  for (let at = digits.length - 1; at >= 0 && digits[at] !== "_"; at--) {
    if (digits[at] === "-") continue;
    const next = parseInt(digits[at] as string, 16) + 1;
    digits[at] = (next % 16).toString(16);
    if (next < 16) break;
  }
  return digits.join("");
}

/** Every shared thread the person sits in, as the home has it: those put away, those that are not, or all where neither is said. The list of them and whoever chooses among them read this. */
async function shared({ kernel }: Ground, archived?: boolean): Promise<Map<string, Shared>> {
  const sits = new Map<string, Shared>();
  for (let after: string | undefined, more = true; more; ) {
    const { threads: page } = await kernel.call("shared_thread.list", after ? { after } : {});
    for (const { thread, title, others, seated, ...how } of page.threads) {
      const other = how.kind === "pair" ? others[0] : undefined;
      if (archived === undefined || how.archived === archived) sits.set(thread, { kind: how.kind, others, seated, ...named(title), ...(other !== undefined && { with: other }) });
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

/** The threads of a person's own to choose among, the newest first, and which of them is with whom of the crew. A Daily one is of its day alone, and what goes on is said in none. */
export async function ownChoices({ kernel }: Ground): Promise<Choice[]> {
  const found: { thread: string; words: string }[] = [];
  for (let before: string | undefined, more = true; more; more = before !== undefined) {
    const { threads: page } = await kernel.call("thread.list", before ? { before } : {});
    for (const { id, kind, title, member } of page.threads) {
      const called = titled(title) ?? "No title";
      if (kind !== "daily") found.push({ thread: id, words: member ? `${called}, with ${member}` : called });
    }
    before = page.next;
  }
  told(found, ({ thread }) => `, begun ${begun(thread)}`);
  return found.map(({ thread, words }) => [thread, words]);
}

/** The shared threads to choose among, and those put away too where `all` are wanted, by what each is called as that is asked. */
export async function sharedChoices(ground: Ground, all = false): Promise<() => Choice[]> {
  const threads = [...(await shared(ground, all ? undefined : false))].map(([thread, sits]) => ({ thread, ...sits }));
  return () => sharedThreads(threads, (person) => ground.people.name(person));
}

export class Threads {
  readonly element = el("nav", { class: "threads", id: "thread-list", "aria-label": "Threads" });
  readonly #ground: Ground;
  /** Told that today's thread is known, or that the list is another. */
  readonly #changed: () => void;
  #own: Thread[] = [];
  /** The one that is open, as it was read by itself: it need not be among those that are listed. */
  #opened: Thread | undefined;
  /** The last reading of the list that had begun when `#opened` was asked for: what that one says of it is older. */
  #openedAt = 0;
  #answers: Answers = "known";
  #looking = 0;
  #next: string | undefined;
  #archived = false;
  /** The shared threads the person sits in, by what each is called here, and one that is open from an address. */
  #shared = new Map<string, Shared>();
  #here: string | undefined;
  #focused: HTMLButtonElement | undefined;
  #reading = 0;
  readonly #groups = el("div", { class: "thread-groups" });
  readonly #trouble = el("p", { class: "trouble", role: "alert" });

  constructor(ground: Ground, changed: () => void) {
    this.#ground = ground;
    this.#changed = changed;
    const put = button("Show those put away", () => {
      this.#archived = !this.#archived;
      put.textContent = this.#archived ? "Show those in use" : "Show those put away";
      void this.read();
    }, { class: "thread-history" });
    this.element.append(
      this.#groups, this.#trouble, this.#begin(), put,
    );
    ground.people.says(this.element, () => this.#draw());
  }

  /** Today's thread, once something was said in it. */
  get today(): string | undefined {
    const day = Math.floor(Date.now() / DAY_MS);
    return this.#own.find((thread) => thread.kind === "daily" && thread.day === day)?.id;
  }

  listed(thread: string | undefined): Thread | undefined {
    return this.#own.find(({ id }) => id === thread) ?? (this.#opened?.id === thread ? this.#opened : undefined);
  }

  get answers(): Answers {
    return this.#answers;
  }

  /**
   * Finds out who answers in the thread that is open. Whoever it is with may
   * have been retired, or brought back, since the list was read, and one that
   * was opened by its address is in no list yet. In all others it is known.
   */
  async look(): Promise<void> {
    const looking = ++this.#looking;
    const thread = this.#here;
    const before = this.listed(thread);
    const reading = this.#reading;
    const isKnown = thread === undefined || !thread.startsWith("thr_") || (before !== undefined && before.member === undefined);
    this.#answers = isKnown ? "known" : "asked";
    this.#changed();
    if (isKnown) return;
    try {
      const now = await this.#row(thread, before?.archived);
      if (looking !== this.#looking) return;
      this.#answers = now ? "known" : { unknown: "This thread is not among yours." };
      if (now) {
        [this.#opened, this.#openedAt] = [now, reading];
        this.#keepOpened();
      }
    } catch (error) {
      if (looking !== this.#looking) return;
      this.#answers = { unknown: why(error, "Your threads could not be read.") };
    }
    this.#changed();
  }

  /** The row of `thread` as it is now, wherever in the list it is. */
  async #row(thread: string, archived = false): Promise<Thread | undefined> {
    for (const away of [archived, !archived]) {
      const { threads } = await this.#ground.kernel.call("thread.list", { ...(away ? { archived: true } : {}), before: after(thread) });
      const now = threads.threads.find(({ id }) => id === thread);
      if (now) return shownAs(now);
    }
  }

  /** What was read of the open one by itself stands in the list too. */
  #keepOpened(): void {
    const opened = this.#opened;
    if (opened) this.#own = this.#own.map((one) => (one.id === opened.id ? opened : one));
  }

  shared(thread: string | undefined): Shared | undefined {
    return thread === undefined ? undefined : this.#shared.get(thread);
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
        return this.#shared;
      };
      const [{ threads }, sits] = await Promise.all([own, on ? this.#shared : shared(this.#ground, this.#archived).catch(kept)]);
      if (reading !== this.#reading) return;
      this.#shared = sits;
      this.#names();
      const read = threads.threads.map(shownAs);
      this.#own = on ? [...this.#own, ...read] : read;
      this.#next = threads.next;
      if (reading <= this.#openedAt) this.#keepOpened();
      // The list may say it of the open one, or be the newer: one that is waited for, or could not be read, is looked for from here.
      if (this.#answers !== "known") void this.look();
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
    this.#opened = this.listed(this.#here);
    void this.look();
    this.#names();
    this.#draw();
  }

  /** The thread that is open is in the list, though it was put away or is not read yet. */
  #names(): void {
    if (this.#here?.startsWith("sth_") && !this.#shared.has(this.#here)) this.#shared.set(this.#here, {});
  }

  /** A thread was renamed, put away or left. */
  change(thread: string, { title, gone }: { title?: string; gone?: true }): void {
    if (gone) this.#shared.delete(thread);
    const shared = this.#shared.get(thread);
    if (shared && title !== undefined) {
      const { title: _, ...sits } = shared;
      this.#shared.set(thread, { ...sits, ...named(title) });
    }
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
    const shared = (id: string, { title, with: other, others = [], seated = 1 }: Shared) => {
      const seat = other === undefined ? people.among(others, seated - 1) : people.name(other);
      return open(title ?? seat ?? untitled(id), { page: "thread", thread: id }, other === undefined ? "shared" : "person", seat, other !== undefined);
    };
    const daily = open("Today", { page: "thread" }, "today");
    const today = this.today;
    const days = (thread: Thread) => (thread.day === undefined ? thread.title : new Date(thread.day * DAY_MS).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" }));
    const own = this.#own.filter(({ id }) => id !== today);
    const group = (title: string, buttons: HTMLElement[]) => buttons.length > 0 && el("section", { class: "thread-group" }, el("h2", {}, title), ...buttons);
    const of = (kind: Thread["kind"]) => own.filter((thread) => thread.kind === kind);
    const more = this.#next !== undefined && button("Older", () => this.read(true), { class: "thread-history" });
    const groups = [
      group("Your threads", of("workspace").map(({ id, title }) => open(title || "No title", { page: "thread", thread: id }, "threads"))),
      group("With your crew", of("crew").map(({ id, title, member }) => open(member ? `${title || "No title"} (${member})` : title || "No title", { page: "thread", thread: id }, "threads"))),
      group("Shared threads", [...this.#shared].map(([id, sits]) => shared(id, sits))),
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
    const others = new Choices("Nobody else is here yet.", { ofPeople: true });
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
      const wants = kind.value === "pair" ? (one.wants() ?? (whom === undefined ? "Choose who it is with first." : undefined)) : kind.value === "shared" ? several.wants() : undefined;
      if (wants !== undefined) return void (trouble.textContent = wants);
      begin.disabled = true;
      try {
        if (kind.value === "shared") {
          const people = several.read();
          const { created } = await kernel.call("shared_thread.create", { title: called, ...(people.length > 0 && { people }) });
          this.#shared.set(created.thread, { kind: "group", ...named(called), others: people, seated: 1 + people.length });
          return open(created.thread, true);
        }
        if (whom !== undefined && kind.value === "pair") {
          const { paired } = await kernel.call("shared_thread.pair", { person: whom });
          // One the two have already keeps what they titled it.
          this.#shared.set(paired.thread, { ...this.#shared.get(paired.thread), kind: "pair", with: whom, others: [whom], seated: 2 });
          return open(paired.thread);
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
