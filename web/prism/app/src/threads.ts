// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The threads a person is in, in one list: today's, their own, and those
// they share. There is one list and nothing to switch it by: a person has
// one athanor, and whoever sits in a shared thread sits there as any other.

import { button, el } from "./dom.ts";
import type { Thread } from "./gen/thread.ts";
import type { Ground } from "./parts.ts";
import type { Place } from "./places.ts";
import { why } from "./thread.ts";

const DAY_MS = 86_400_000;
const unnamed = (thread: string) => `Shared thread (…${thread.slice(-4)})`;

export class Threads {
  readonly element = el("nav", { class: "threads", "aria-label": "Threads" });
  readonly #ground: Ground;
  /** Told that today's thread is known, or that the list is another. */
  readonly #changed: () => void;
  #own: Thread[] = [];
  #next: string | undefined;
  #archived = false;
  /** The shared threads the person sits in, by what each is called here, and one that is open from an address. */
  #shared = new Map<string, string>();
  #here: string | undefined;
  #reading = 0;
  readonly #trouble = el("p", { class: "trouble", role: "alert" });

  constructor(ground: Ground, changed: () => void) {
    this.#ground = ground;
    this.#changed = changed;
  }

  /** Today's thread, once something was said in it. */
  get today(): string | undefined {
    const day = Math.floor(Date.now() / DAY_MS);
    return this.#own.find((thread) => thread.kind === "daily" && thread.day === day)?.id;
  }

  listed(thread: string | undefined): Thread | undefined {
    return this.#own.find(({ id }) => id === thread);
  }

  shared(thread: string | undefined): string | undefined {
    return thread === undefined ? undefined : this.#shared.get(thread);
  }

  /** Every shared thread the person sits in: by its title, or one of two people by who the other is. */
  async #sits(archived: boolean): Promise<Map<string, string>> {
    const { kernel, people } = this.#ground;
    const sits = new Map<string, string>();
    for (let after: string | undefined, more = true; more; ) {
      const { threads: page } = await kernel.call("shared_thread.list", after ? { after } : {});
      for (const { thread, title, with: other, ...how } of page.threads) {
        if (other) people.learn(other);
        if (how.archived === archived) sits.set(thread, title ?? (other ? people.name(other.person) : unnamed(thread)));
      }
      after = page.threads.at(-1)?.thread;
      more = page.more && after !== undefined;
    }
    return sits;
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
      const [{ threads }, sits] = await Promise.all([own, on ? this.#shared : this.#sits(this.#archived).catch(kept)]);
      if (reading !== this.#reading) return;
      this.#shared = sits;
      this.#names();
      this.#own = on ? [...this.#own, ...threads.threads] : threads.threads;
      this.#next = threads.next;
    } catch (error) {
      if (reading !== this.#reading) return;
      this.#trouble.textContent = why(error, "Your threads could not be read.");
    }
    this.#draw();
    this.#changed();
  }

  /** Shows which thread is open. */
  show(place: Place): void {
    this.#here = place.page === "thread" || place.page === "canvas" ? (place.thread ?? "today") : undefined;
    this.#names();
    this.#draw();
  }

  /** The thread that is open is in the list, though it was put away or is not read yet. */
  #names(): void {
    if (this.#here?.startsWith("sth_") && !this.#shared.has(this.#here)) this.#shared.set(this.#here, unnamed(this.#here));
  }

  /** A thread was renamed, put away or left. */
  change(thread: string, { title, gone }: { title?: string; gone?: true }): void {
    if (gone) this.#shared.delete(thread);
    else if (title !== undefined && this.#shared.has(thread)) this.#shared.set(thread, title);
    void this.read();
  }

  #draw(): void {
    const { go } = this.#ground;
    const open = (label: string, place: Place & { page: "thread" }) => button(label, () => go(place), { "aria-current": (place.thread ?? "today") === this.#here ? "page" : undefined });
    const today = this.today;
    const days = (thread: Thread) => (thread.day === undefined ? thread.title : new Date(thread.day * DAY_MS).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" }));
    const own = this.#own.filter(({ id }) => id !== today);
    const group = (title: string, buttons: HTMLElement[]) => (buttons.length === 0 ? [] : [el("h2", {}, title), ...buttons]);
    const of = (kind: Thread["kind"]) => own.filter((thread) => thread.kind === kind);
    const put = button(this.#archived ? "Show those in use" : "Show those put away", () => {
      this.#archived = !this.#archived;
      void this.read();
    });
    const more = this.#next === undefined ? [] : [button("Older", () => this.read(true))];
    this.element.replaceChildren(
      open("Today", { page: "thread" }),
      ...group("Yours", of("workspace").map(({ id, title }) => open(title, { page: "thread", thread: id }))),
      ...group("With your crew", of("crew").map(({ id, title, member }) => open(member ? `${title} (${member})` : title, { page: "thread", thread: id }))),
      ...group("Shared", [...this.#shared].map(([id, title]) => open(title, { page: "thread", thread: id }))),
      ...group("Other days", of("daily").map((thread) => open(days(thread), { page: "thread", thread: thread.id }))),
      ...more,
      this.#trouble,
      put,
      this.#begin(),
    );
  }

  /** Begins a thread: one's own, one with a member of the crew, one to share, or one with another person. */
  #begin(): HTMLElement {
    const { kernel, go } = this.#ground;
    const kind = el("select", { "aria-label": "What kind of thread" }, ...[["own", "For some work"], ["crew", "With one of your crew"], ["shared", "To share"], ["pair", "With one person"]].map(([value, label]) => el("option", { value }, label)));
    kind.value = "own";
    const title = el("input", { "aria-label": "Title", placeholder: "Title", maxlength: "120" });
    const who = el("input", { "aria-label": "With whom", placeholder: "Who", hidden: "" });
    kind.addEventListener("change", () => {
      title.hidden = kind.value === "pair";
      who.hidden = kind.value === "own" || kind.value === "shared";
      who.placeholder = kind.value === "pair" ? "Their id here: usr_…" : "Which of your crew";
    });
    const begin = button("New thread", async () => {
      const [called, whom] = [title.value.trim(), who.value.trim()];
      this.#trouble.textContent = "";
      try {
        if (kind.value === "shared") {
          const { created } = await kernel.call("shared_thread.create", { title: called });
          this.#shared.set(created.thread, called);
          return go({ page: "thread", thread: created.thread });
        }
        if (kind.value === "pair") {
          const { paired } = await kernel.call("shared_thread.pair", { person: whom });
          this.#shared.set(paired.thread, this.#ground.people.name(whom));
          return go({ page: "thread", thread: paired.thread });
        }
        const { created } = await kernel.call("thread.create", { title: called, ...(kind.value === "crew" ? { member: whom } : {}) });
        await this.read();
        return go({ page: "thread", thread: created.thread });
      } catch (error) {
        this.#trouble.textContent = why(error, "That thread could not be begun.");
      }
    });
    return el("details", { class: "form" }, el("summary", {}, "Begin a thread"), kind, title, who, begin);
  }
}
