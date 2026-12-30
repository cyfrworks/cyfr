// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What every page is made of: a heading, lists that are read a piece at a
// time, forms, and buttons that each do one operation. What an operation
// is called, warns of and asks for are the catalog's words.

import type { Appearance } from "./appearance.ts";
import { type Args, type Done, type Operation, words } from "./catalog.ts";
import { type Child, type View, button, el, sure } from "./dom.ts";
import { type Kernel, Refused } from "./kernel.ts";
import type { Posture } from "./layout.ts";
import type { Asks } from "./markdown.ts";
import type { People } from "./people.ts";
import type { Place } from "./places.ts";
import { why } from "./thread.ts";

/** What a page stands on. */
export interface Ground {
  kernel: Kernel;
  people: People;
  /** How this person's Prism looks. */
  appearance: Appearance;
  /** What a link and a copy ask the kernel for. */
  asks: Asks;
  go(place: Place): void;
  /** How the screen is held: a desk's, or one in a hand. */
  posture(): Posture;
}

/** What an operation does that is not undone: it is asked for twice. */
const ENDS = /\.(?:delete|remove|revoke|deny|demote|erase|decline|withdraw|forget|deactivate)$/;

const failure = (error: unknown, otherwise: string): string =>
  error instanceof Refused && error.refusal.class === "confirmation_required"
    ? "Your CYFR asks you to sign for this. It is done once you do."
    : why(error, otherwise);

type Value = unknown;
export interface Field {
  /** The argument it fills in, whose word is the catalog's unless `label` says another. */
  name: string;
  kind?: "text" | "long" | "number" | "check" | "json" | "choice";
  label?: string;
  value?: string | number | boolean;
  options?: [value: string, label: string][];
  optional?: boolean;
  /** What such a thing looks like. */
  like?: string;
}
type Filled = Record<string, any>;

/** What a form says where its thing was changed elsewhere first, and what sending it over that is called. */
export interface Meanwhile {
  says: string;
  send: string;
  /** The thing as it is now. */
  now?: Node[];
}
/** Which revision a thing is at, where an answer says that it is another than was seen and that nothing was done. */
const changed = (answer: object) => ("changed" in answer ? (answer.changed as { revision: number }) : undefined);

/** A list on a page, which can be read again. */
export interface Listing {
  element: HTMLElement;
  again(): Promise<void>;
}

export class Page implements View {
  readonly element: HTMLElement;
  readonly ground: Ground;
  readonly #actions = el("div", { class: "page-actions", hidden: "" });
  readonly #body = el("div", { class: "body" });
  readonly #trouble = el("p", { class: "trouble", role: "alert" });
  readonly #feedback = el("p", { class: "feedback", role: "status" });

  constructor(ground: Ground, title: string, sentence = "") {
    this.ground = ground;
    this.element = el("section", { class: "sheet" },
      el("header", { class: "page-head" },
        el("div", { class: "page-title" }, el("h1", {}, title), sentence !== "" && el("p", { class: "quiet" }, sentence)),
        this.#actions,
      ),
      this.#trouble,
      this.#feedback,
      this.#body,
    );
  }

  add(...parts: Child[]): this {
    this.#body.append(...parts.filter((part) => part !== undefined && part !== false));
    return this;
  }

  actions(...parts: Child[]): this {
    this.#actions.append(...parts.filter((part) => part !== undefined && part !== false));
    this.#actions.hidden = this.#actions.children.length === 0;
    return this;
  }

  say(sentence: string): void {
    this.#feedback.textContent = "";
    this.#trouble.textContent = sentence;
  }

  /** Acknowledges an action in the page's quiet status area. */
  feedback(sentence: string): void {
    this.#trouble.textContent = "";
    this.#feedback.textContent = sentence;
  }

  /** Does something, and says why where it was not done. Resolves to what came of it, or nothing. */
  async does<Made>(run: () => Promise<Made>, otherwise = "That could not be done.", say = (sentence: string) => this.say(sentence)): Promise<Made | undefined> {
    this.#feedback.textContent = "";
    say("");
    try {
      return await run();
    } catch (error) {
      say(failure(error, otherwise));
      return undefined;
    }
  }

  /** A button that does `op`, and then what follows from what it answered. */
  act<Name extends Operation>(op: Name, args: Args<Name>, then: (done: Done<Name>) => unknown = () => {}, label = words(op).title): HTMLButtonElement {
    const run = async () => {
      made.disabled = true;
      const answer = await this.does(() => this.ground.kernel.call(op, args));
      made.disabled = false;
      if (answer === undefined) return;
      if (changed(answer)) this.say("This was changed elsewhere since this page read it, and nothing was done. Open the page again to see it as it is now.");
      else then(answer as Done<Name>);
    };
    const made = ENDS.test(op) ? sure(label, run) : button(label, run);
    return made;
  }

  /**
   * A form for `op`, folded away until it is wanted. `args` makes the call of
   * what was filled in, and `sentence` is said before it is sent. Where the
   * thing was changed elsewhere first the form stays as it was filled in and
   * says what `meanwhile` does, and `args` is given the revision to send it over.
   */
  form<Name extends Operation>(
    op: Name,
    fields: Field[],
    args: (filled: Filled, over?: number) => Args<Name>,
    then: (done: Done<Name>) => unknown = () => {},
    title = words(op).title,
    sentence = words(op).sentence,
    meanwhile: () => Meanwhile | Promise<Meanwhile> = () => ({ says: "This was changed elsewhere since you opened it. Nothing was saved, and what you filled in is still here.", send: "Save it all the same" }),
  ): HTMLElement {
    const { labels } = words(op);
    const made = fields.map((field) => ({ field, ...control(field) }));
    const trouble = el("p", { class: "trouble", role: "alert" });
    const current = el("div", { hidden: "" });
    let over: number | undefined;
    /** What stands in the way of sending it, or nothing any more. */
    const stands = (revision?: number, { says, send: label, now = [] }: Meanwhile = { says: "", send: title }) => {
      over = revision;
      trouble.textContent = says;
      send.textContent = label;
      current.replaceChildren(...now);
      current.hidden = now.length === 0;
    };
    const run = async () => {
      send.disabled = true;
      const filled: Filled = {};
      const answer = await this.does(async () => {
        for (const { field, read } of made) {
          const value = read();
          if (value === undefined && !field.optional) throw new Missing(`${field.label ?? labels[field.name] ?? field.name} is missing, or cannot be read.`);
          if (value !== undefined) filled[field.name] = value;
        }
        const answer = await this.ground.kernel.call(op, args(filled, over));
        const other = changed(answer);
        if (!other) return answer as Done<Name>;
        stands(other.revision, await meanwhile());
        return undefined;
      }, undefined, (sentence) => void (trouble.textContent = sentence));
      send.disabled = false;
      if (answer === undefined) return;
      close();
      for (const { clear } of made) clear();
      then(answer);
    };
    const send = button(title, run, { class: "send" });
    const summary = el("summary", {}, title);
    const close = () => {
      stands();
      folded.open = false;
      summary.focus();
    };
    const folded = el(
      "details",
      { class: "form" },
      summary,
      el("div", { class: "form-panel" },
        sentence !== undefined && el("p", { class: "quiet" }, sentence),
        // No form element: a sandboxed page submits none.
        ...made.map(({ field, element }) => el("label", {}, el("span", {}, field.label ?? labels[field.name] ?? field.name), element)),
        trouble,
        current,
        el("div", { class: "form-actions" }, button("Cancel", close), send),
      ),
    );
    folded.addEventListener("keydown", (event) => {
      if (event.key !== "Escape" || !folded.open) return;
      event.stopPropagation();
      close();
    });
    return folded;
  }

  /** A list whose rows may ask for it to be read again. `load` reads a piece at a time, each from the `next` of the one before. */
  list<Item>(load: (next?: string) => Promise<{ items: Item[]; next?: string | undefined }>, row: (item: Item, again: () => unknown) => HTMLElement, none: string): Listing {
    const empty = (sentence: string, state = "empty") => el("p", { class: state, role: "status" }, sentence);
    const rows = el("div", { class: "rows" }, empty("Loading…", "loading"));
    const more = button("More", () => read(from), { class: "more" });
    const retry = button("Retry", () => read(from), { class: "retry", hidden: "" });
    more.hidden = true;
    let from: string | undefined;
    /** Which reading is the last one that was asked for: an older one's answer is dropped. */
    let reading = 0;
    const read = async (next?: string) => {
      const mine = ++reading;
      message.textContent = "";
      more.disabled = retry.disabled = true;
      rows.setAttribute("aria-busy", "true");
      try {
        const page = await load(next);
        if (mine !== reading) return;
        if (next === undefined) rows.replaceChildren();
        rows.append(...page.items.map((item) => row(item, () => read())));
        if (rows.children.length === 0) rows.append(empty(none));
        from = page.next;
        retry.hidden = true;
        more.hidden = from === undefined;
      } catch (error) {
        if (mine !== reading) return;
        from = next;
        retry.hidden = false;
        message.textContent = failure(error, "This list could not be read.");
        more.hidden = true;
        if (next === undefined) rows.replaceChildren();
      } finally {
        if (mine === reading) {
          rows.setAttribute("aria-busy", "false");
          more.disabled = retry.disabled = false;
        }
      }
    };
    const message = el("span", { role: "status" });
    const actions = el("div", { class: "list-actions" }, el("div", { class: "list-error" }, message, retry), more);
    void read();
    return { element: el("div", { class: "listing" }, rows, actions), again: () => read() };
  }
}

/** What was not filled in, said as a refusal would be. */
export class Missing extends Refused {
  constructor(message: string) {
    super({ class: "invalid_argument", reason: "missing", message, stage: "surface" });
  }
}

/** Has the kernel ask for something in a form of its own, and reads the page again once it is done. */
export const asks = ({ kernel }: Ground, page: Page, label: string, act: "secret_form" | "pair_form" | "share_form", then: Listing) =>
  button(
    label,
    async () => {
      const filled = await page.does(() => kernel.form(act));
      if (filled?.state === "signing") page.say("Your CYFR asks you to sign for this. It is done once you do.");
      if (filled?.state === "done") await then.again();
    },
    { class: "primary" },
  );


/** One thing in a list: what it is, how it stands, and what can be done with it. */
export function row(what: Child, stands: Child, ...acts: Child[]): HTMLElement {
  return el("div", { class: "row" },
    el("div", { class: "what" }, el("strong", {}, what), !!stands && el("span", { class: "quiet row-meta" }, stands)),
    acts.some((act) => act !== undefined && act !== false) && el("div", { class: "acts" }, ...acts),
  );
}

/** A compact label for metadata or a state, in sentence case. */
export const pill = (label: string, tone?: "good" | "warn" | "bad"): HTMLElement =>
  el("span", { class: "pill", "data-tone": tone }, label.charAt(0).toUpperCase() + label.slice(1));

/** How a run, or what starts one, stands. */
export const statePill = (state: string) => pill(
  state,
  state === "failed" ? "bad" : ["parked", "lapsed", "uncertain"].includes(state) ? "warn" : state === "running" ? "good" : undefined,
);

/** Short facts of a row, side by side. */
export const metadata = (...parts: Child[]) => el("span", { class: "metadata numeric" }, ...parts.map((one) => typeof one === "string" ? el("span", {}, one) : one));

/** What a part says where it holds nothing. */
export const empty = (sentence: string) => el("p", { class: "empty" }, sentence);

/** A part of a page under its own heading. */
export const part = (title: string, ...parts: Child[]): HTMLElement => el("section", { class: "part" }, el("h2", {}, title), ...parts);

/** What an object holds, a line for each member. */
export function facts(of: object): HTMLElement {
  const said = (value: unknown) => (typeof value === "string" ? value : JSON.stringify(value));
  return el("dl", {}, ...Object.entries(of).filter(([, value]) => value !== undefined).flatMap(([name, value]) => [el("dt", {}, name.replaceAll("_", " ")), el("dd", {}, said(value))]));
}

export const when = (at: number | undefined): string => (at === undefined ? "" : new Date(at).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" }));

export function bytes(count: number): string {
  const units = ["bytes", "kB", "MB", "GB", "TB"];
  const at = count < 1000 ? 0 : Math.min(units.length - 1, Math.floor(Math.log10(count) / 3));
  if (count === 1) return "1 byte";
  return `${at === 0 ? count : (count / 1000 ** at).toFixed(1)} ${units[at]}`;
}

/** The parts of a list a person typed: by commas, spaces or lines. */
export const several = (typed: string): string[] => typed.split(/[\s,]+/).filter(Boolean);

function control({ kind = "text", value, options = [], like }: Field): { element: HTMLElement; read(): Value; clear(): void } {
  const first = value === undefined ? "" : String(value);
  if (kind === "check") {
    const element = el("input", { type: "checkbox" });
    element.checked = value === true;
    return { element, read: () => element.checked, clear: () => void (element.checked = value === true) };
  }
  const element =
    kind === "choice" ? el("select", {}, ...options.map(([of, label]) => el("option", { value: of }, label))) : kind === "long" || kind === "json" ? el("textarea", { rows: "4", placeholder: like }) : el("input", { type: kind === "number" ? "number" : "text", placeholder: like, autocomplete: "off" });
  element.value = kind === "choice" ? first || (options[0]?.[0] ?? "") : first;
  const read = (): Value => {
    const typed = kind === "long" ? element.value : element.value.trim();
    if (typed === "") return undefined;
    if (kind === "number") return Number.isFinite(Number(typed)) ? Number(typed) : undefined;
    if (kind !== "json") return typed;
    try {
      const said: unknown = JSON.parse(typed);
      return typeof said === "object" && said !== null && !Array.isArray(said) ? said : undefined;
    } catch {
      return undefined;
    }
  };
  return { element, read, clear: () => void (element.value = kind === "choice" ? element.value : first) };
}
