// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Several things of one kind, each filled in on a row of its own, and what is
// chosen between every one there is and only those a person names. What stands
// in a row is given back to the letter, a space or a comma of its own too.

import { type Child, button, el, focuses } from "./dom.ts";
import { type Choices, type Control, type Field, Missing, holds, picker } from "./parts.ts";
import { type Choice, quoted } from "../../shared/src/names.ts";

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
  pick?(row: () => Row, written: Row, isThere: () => boolean): Picks;
  /** Whether a row that stands so has it. One that has it not does not say it either. */
  has?(row: Row, written: Row): boolean;
  /** The part it is of: once that is another, what was typed here was of the one before. */
  of?: string;
}
export type Row = Record<string, string>;

/** What one part of a row is chosen from. What fits may hang on the rest of the row. */
export interface Picks {
  choices: Choices;
  /** The rest of the row was changed. */
  follows(): void;
  /** Its person chose `chosen`. */
  chose?(chosen: string): void;
  /** Whether what is `chosen` is for the row as it stands. What is not is chosen no more. */
  keeps(chosen: string): boolean;
  /** Said under the row where nothing fits: what is missing, and the way to come by it. Or what else is to be known of the choice. */
  lacks(): Child[] | undefined;
}

/** What is said of rows as they are filled in. */
export interface Says {
  /** What adds one more. */
  adds?: string;
  /** Said under a row as it stands: why it cannot be sent so. */
  wrong?(row: Row): string | undefined;
  /** Why there can be none by now. */
  none?(): string | undefined;
}

/** One part of a row as it is on the page. */
interface Part {
  name: string;
  element: HTMLElement;
  stands(): string;
  /** It is one of a few, and says nothing of whether the row was filled in. */
  isGiven: boolean;
  follows(isFilled: boolean): void;
  picks?: Picks;
}

function partOf({ name, label, like, options, long, pick, of }: Column, row: () => Row, written: Row, isThere: () => boolean): Part {
  const was = written[name] ?? "";
  if (pick) {
    const picks = pick(row, written, isThere);
    const { choices } = picks;
    const one = picker(label, choices, { value: was, chose: () => picks.chose?.(one.read() ?? "") });
    const fits = () => {
      const chosen = one.read();
      if (chosen !== undefined && choices.state === "whole" && !picks.keeps(chosen)) one.empties();
    };
    choices.watch(fits);
    return { name, element: one.element, stands: () => one.read() ?? "", isGiven: false, picks, follows: () => (picks.follows(), fits()) };
  }
  if (options) {
    const element = el("select", { "aria-label": label });
    const offers = (isFilled: boolean) => {
      const now = typeof options === "function" ? options() : options;
      const chosen = element.value || was;
      // What a row was filled in for stays, whatever is offered by now: its person says what becomes of it.
      const all = chosen !== "" && isFilled && !now.some(([of]) => of === chosen) ? [...now, [chosen, chosen] as Choice] : now;
      element.replaceChildren(...all.map(([of, words]) => el("option", { value: of }, words)));
      element.value = all.some(([of]) => of === chosen) ? chosen : (all[0]?.[0] ?? "");
    };
    offers(was !== "");
    return { name, element, stands: () => element.value, isGiven: true, follows: offers };
  }
  const element = long ? el("textarea", { rows: "1", "aria-label": label, placeholder: like }) : el("input", { type: "text", "aria-label": label, placeholder: like, autocomplete: "off" });
  const stands = holds(element, was);
  let last = of === undefined ? undefined : (written[of] ?? "");
  const follows = () => {
    const now = of === undefined ? undefined : row()[of];
    if (now !== last) element.value = "";
    last = now;
  };
  return { name, element, stands, isGiven: false, follows };
}

/** Whether `choices` has `chosen` by now. */
export const has = (choices: Choices, chosen: string) => choices.now.some(([of]) => of === chosen);

/** Rows of `columns`, as many as a person adds, which begin as they are in `is`. One that was left empty is none. */
export function rows(columns: Column[], is: Row[], { adds = "Add another", wrong, none }: Says = {}): Control & { add(written?: Row): void; follows(): void; readonly size: number } {
  const held = new Map<() => Row, () => void>();
  const list = el("div", { class: "filled-rows" });
  const more = button(adds, () => focuses(add()));
  const why = el("p", { class: "quiet", role: "status", hidden: "" });
  const add = (written: Row = {}): HTMLElement => {
    const parts: Part[] = [];
    const stands = (): Row => Object.fromEntries(parts.map(({ name, stands }) => [name, stands()]));
    /** Those the row has, as it stands. */
    const its = (whole = stands()) => parts.filter((_, at) => columns[at]?.has?.(whole, written) ?? true);
    /** The parts something was chosen in: the row asks for another where that goes, and is no empty one. */
    const chosen = new Set(columns.filter(({ name, pick }) => pick && written[name]).map(({ name }) => name));
    const isFilled = () => its().some(({ name }) => chosen.has(name)) || its().some(({ isGiven, stands }) => !isGiven && stands() !== "");
    const lacks = el("p", { class: "quiet", role: "status", hidden: "" });
    const wrongly = el("p", { class: "row-trouble", role: "alert" });
    const row = el("div", { class: "filled-row" });
    parts.push(...columns.map((column) => partOf(column, stands, written, () => held.has(reads) && list.isConnected)));
    const reads = () => (isFilled() ? Object.fromEntries(its().map(({ name, stands }) => [name, stands()])) : {});
    const shows = () => {
      const shown = its();
      for (const part of parts) part.element.hidden = !shown.includes(part);
      const why = (isFilled() && wrong?.(stands())) || "";
      wrongly.textContent = why;
      // Nothing is to be stored for a row that cannot be sent so.
      const says = why !== "" ? [] : shown.flatMap(({ picks }) => (picks?.choices.state === "whole" && picks.lacks()) || []);
      lacks.replaceChildren(...says.filter((one) => one !== undefined && one !== false));
      lacks.hidden = says.length === 0;
    };
    const follows = () => {
      for (const { name, picks, stands } of parts) if (picks && stands() !== "") chosen.add(name);
      const filled = isFilled();
      for (const part of parts) part.follows(filled);
      shows();
    };
    for (const { picks } of parts) picks?.choices.watch(shows);
    row.append(...parts.map(({ element }) => element), button("Remove", () => {
      held.delete(reads);
      row.remove();
      focuses(more);
    }), lacks, wrongly);
    row.addEventListener("change", follows);
    shows();
    held.set(reads, follows);
    list.append(row);
    return parts[0]?.element ?? row;
  };
  const follows = () => {
    const says = none?.();
    why.textContent = says ?? "";
    why.hidden = says === undefined;
    more.disabled = says !== undefined;
    for (const follows of held.values()) follows();
  };
  const clear = () => {
    held.clear();
    list.replaceChildren();
    is.forEach((written) => add(written));
    follows();
  };
  clear();
  return {
    element: el("div", { class: "filled" }, list, why, more),
    read: () => [...held.keys()].map((reads) => reads()).filter((row) => Object.keys(row).length > 0),
    clear,
    add: (written) => void add(written),
    /** What the page knows of what fits is another by now. */
    follows,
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

/** The field `name`, filled in as it `is`: every one is a choice of its own, and never what an empty field says. Nothing is chosen for something new. `made` is given what names one more, unless it is named already. */
export const named = (name: string, label: string, { all, only, one, like }: NamedWords, is?: Named, made: (names: (one: string) => void) => void = () => {}): Field => ({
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
    made((name) => {
      which.value = "only";
      if (!(names.read() as Row[]).some((row) => row.name === name)) names.add({ name });
      shows();
    });
    return {
      element: el("div", {}, which, names.element),
      read() {
        if (which.value !== "only") return which.value === "all" ? "all" : undefined;
        const written = (names.read() as Row[]).map(({ name }) => name);
        if (written.length === 0) throw new Missing(`${label}: name one at least, or choose ${quoted(all)}.`);
        return written;
      },
      clear: () => (names.clear(), begins()),
    };
  },
});
