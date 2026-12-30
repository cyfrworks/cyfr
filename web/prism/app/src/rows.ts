// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Several things of one kind, each filled in on a row of its own, and what is
// chosen between every one there is and only those a person names. What stands
// in a row is given back to the letter, a space or a comma of its own too.

import { button, el } from "./dom.ts";
import { type Control, type Field, Missing, holds } from "./parts.ts";
import type { Choice } from "../../shared/src/names.ts";

/** One part of a row: what it is called, and what it looks like or is one of. */
export interface Column {
  name: string;
  label: string;
  like?: string;
  options?: Choice[];
  /** It may be of several lines, which a field of one line would not give back. */
  long?: boolean;
}
type Row = Record<string, string>;

/** Rows of `columns`, as many as a person adds, which begin as they are in `is`. One that was left empty is none. */
export function rows(columns: Column[], is: Row[], adds = "Add another"): Control & { add(): void; readonly size: number } {
  const held = new Set<() => Row>();
  const list = el("div", { class: "filled-rows" });
  const more = button(adds, () => add().focus());
  const add = (written: Row = {}): HTMLElement => {
    const parts = columns.map(({ name, label, like, options, long }) => {
      const part = options ? el("select", { "aria-label": label }, ...options.map(([of, words]) => el("option", { value: of }, words))) : long ? el("textarea", { rows: "1", "aria-label": label, placeholder: like }) : el("input", { type: "text", "aria-label": label, placeholder: like, autocomplete: "off" });
      return { name, part, stands: holds(part, written[name] ?? options?.[0]?.[0] ?? ""), typed: !options };
    });
    const read = () => Object.fromEntries(parts.map(({ name, stands }) => [name, stands()]));
    const row = el("div", { class: "filled-row" }, ...parts.map(({ part }) => part), button("Remove", () => {
      held.delete(reads);
      row.remove();
      more.focus();
    }));
    const reads = () => (parts.some(({ part, typed }) => typed && part.value !== "") ? read() : {});
    held.add(reads);
    list.append(row);
    return parts[0]?.part ?? row;
  };
  const clear = () => {
    held.clear();
    list.replaceChildren();
    is.forEach((written) => add(written));
  };
  clear();
  return {
    element: el("div", { class: "filled" }, list, more),
    read: () => [...held].map((reads) => reads()).filter((row) => Object.keys(row).length > 0),
    clear,
    add: () => void add(),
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
