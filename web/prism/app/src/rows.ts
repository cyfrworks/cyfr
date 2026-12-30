// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Several things of one kind, each filled in on a row of its own, and what is
// chosen between every one there is and only those a person names. What stands
// in a row is given back to the letter, a space or a comma of its own too.

import { type Child, button, el } from "./dom.ts";
import { type Choice, type Choices, type Control, type Field, Missing, holds, picker } from "./parts.ts";

/** One part of a row: what it is called, and what it looks like or is one of. */
export interface Column {
  name: string;
  label: string;
  like?: string;
  /** The few it is one of, by what the page knows as a row is filled in. */
  options?: Choice[] | (() => Choice[]);
  /** It may be of several lines, which a field of one line would not give back. */
  long?: boolean;
  /** What it is chosen from, for a row that begins as `written`: `row` says how that stands. */
  pick?(row: () => Row, written: Row): Picks;
  /** Whether a row that stands so has it. One that has it not does not say it either. */
  has?(row: Row): boolean;
}
type Row = Record<string, string>;

/** What one part of a row is chosen from. What fits may hang on the rest of the row. */
export interface Picks {
  choices: Choices;
  /** The rest of the row was changed. */
  follows(): void;
  /** Said under the row where nothing fits: what is missing, and the way to come by it. */
  lacks(): Child[] | undefined;
}

/** One part of a row as it is on the page. */
interface Part {
  name: string;
  element: HTMLElement;
  stands(): string;
  /** It is one of a few, and says nothing of whether the row was filled in. */
  isGiven: boolean;
  follows(): void;
}

function partOf({ name, label, like, options, long, pick }: Column, row: () => Row, written: Row): Part & { picks?: Picks } {
  const was = written[name] ?? "";
  if (pick) {
    const picks = pick(row, written);
    const { choices } = picks;
    const one = picker(label, choices, { value: was });
    return {
      name,
      element: one.element,
      stands: () => one.read() ?? "",
      isGiven: false,
      picks,
      follows() {
        picks.follows();
        // What was chosen for another row than this is by now is chosen for it no more.
        if (choices.known && !choices.now.some(([of]) => of === one.read())) one.clear();
      },
    };
  }
  if (options) {
    const element = el("select", { "aria-label": label });
    const offers = () => {
      const now = typeof options === "function" ? options() : options;
      const chosen = element.value || was;
      // What it was stays there to be chosen, whatever is offered by now.
      const all = was !== "" && !now.some(([of]) => of === was) ? [...now, [was, was] as Choice] : now;
      element.replaceChildren(...all.map(([of, words]) => el("option", { value: of }, words)));
      element.value = all.some(([of]) => of === chosen) ? chosen : (all[0]?.[0] ?? "");
    };
    offers();
    return { name, element, stands: () => element.value, isGiven: true, follows: offers };
  }
  const element = long ? el("textarea", { rows: "1", "aria-label": label, placeholder: like }) : el("input", { type: "text", "aria-label": label, placeholder: like, autocomplete: "off" });
  return { name, element, stands: holds(element, was), isGiven: false, follows: () => {} };
}

/** Rows of `columns`, as many as a person adds, which begin as they are in `is`. One that was left empty is none. */
export function rows(columns: Column[], is: Row[], adds = "Add another"): Control & { add(): void; follows(): void; readonly size: number } {
  const held = new Map<() => Row, () => void>();
  const list = el("div", { class: "filled-rows" });
  const more = button(adds, () => add().focus());
  const add = (written: Row = {}): HTMLElement => {
    const parts: ReturnType<typeof partOf>[] = [];
    const has = columns.map(({ has }) => has ?? (() => true));
    const stands = (): Row => Object.fromEntries(parts.map(({ name, stands }) => [name, stands()]));
    /** Those the row has, as it stands. */
    const its = (whole = stands()) => parts.filter((_, at) => has[at]?.(whole));
    parts.push(...columns.map((column) => partOf(column, stands, written)));
    const lacks = el("p", { class: "quiet", role: "status", hidden: "" });
    const shows = () => {
      const shown = its();
      for (const part of parts) part.element.hidden = !shown.includes(part);
      const says = shown.flatMap(({ picks }) => (picks?.choices.known && picks.lacks()) || []);
      lacks.replaceChildren(...says.filter((one) => one !== undefined && one !== false));
      lacks.hidden = says.length === 0;
    };
    const follows = () => {
      for (const part of parts) part.follows();
      shows();
    };
    for (const { picks } of parts) picks?.choices.watch(shows);
    const row = el("div", { class: "filled-row" }, ...parts.map(({ element }) => element), button("Remove", () => {
      held.delete(reads);
      row.remove();
      more.focus();
    }), lacks);
    row.addEventListener("change", follows);
    const reads = () => {
      const shown = its();
      return shown.some(({ isGiven, stands }) => !isGiven && stands() !== "") ? Object.fromEntries(shown.map(({ name, stands }) => [name, stands()])) : {};
    };
    shows();
    held.set(reads, follows);
    list.append(row);
    return parts[0]?.element ?? row;
  };
  const clear = () => {
    held.clear();
    list.replaceChildren();
    is.forEach((written) => add(written));
  };
  clear();
  return {
    element: el("div", { class: "filled" }, list, more),
    read: () => [...held.keys()].map((reads) => reads()).filter((row) => Object.keys(row).length > 0),
    clear,
    add: () => void add(),
    /** What the page knows of what fits is another by now. */
    follows: () => held.forEach((follows) => follows()),
    get size() {
      return held.size;
    },
  };
}

/** Every one there is, or the names of those there are. */
export type Named = "all" | string[];

/** What a field that asks it is called: its choices, and one of the names. */
export interface NamedWords {
  all: string;
  only: string;
  one: string;
  like: string;
}

/** The field `name`, filled in as it `is`: every one is a choice of its own, and never what an empty field says. Nothing is chosen for something new. */
export const named = (name: string, label: string, { all, only, one, like }: NamedWords, is?: Named): Field => ({
  name,
  label,
  make() {
    const names = rows([{ name: "name", label: one, like }], Array.isArray(is) ? is.map((written) => ({ name: written })) : []);
    const which = el("select", { "aria-label": label }, ...[["", "Choose one"], ["all", all], ["only", only]].map(([of, words]) => el("option", { value: of }, words)));
    const shows = () => {
      names.element.hidden = which.value !== "only";
      if (which.value === "only" && names.size === 0) names.add();
    };
    which.addEventListener("change", shows);
    const begins = () => {
      which.value = is === undefined ? "" : is === "all" ? "all" : "only";
      shows();
    };
    begins();
    return {
      element: el("div", {}, which, names.element),
      read() {
        if (which.value !== "only") return which.value === "all" ? "all" : undefined;
        const written = (names.read() as Row[]).map(({ name }) => name);
        if (written.length === 0) throw new Missing(`${label}: name one at least, or choose “${all}”.`);
        return written;
      },
      clear: () => (names.clear(), begins()),
    };
  },
});
