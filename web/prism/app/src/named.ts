// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Every one there is, or only those a person names: a choice of its own, and
// never what an empty field says. The names stand one to a row and are given
// back to the letter, a space or a comma of theirs too.

import { button, el } from "./dom.ts";
import { type Field, Missing } from "./parts.ts";

/** `all`, or the names there are. */
export type Named = "all" | string[];

/** What a field that asks it is called: its choices, and one of the names. */
export interface NamedWords {
  all: string;
  only: string;
  one: string;
  like: string;
}

/** The field `name`, filled in as it `is`. Nothing is chosen for something new. */
export const named = (name: string, label: string, { all, only, one, like }: NamedWords, is?: Named): Field => ({
  name,
  label,
  make() {
    const inputs = new Set<HTMLInputElement>();
    const rows = el("div", { class: "named-rows" });
    const adds = button("Add another", () => add().focus());
    const add = (written = "") => {
      const input = el("input", { type: "text", "aria-label": one, placeholder: like, autocomplete: "off" });
      input.value = written;
      const row = el("div", { class: "named-row" }, input, button("Remove", () => {
        inputs.delete(input);
        row.remove();
        adds.focus();
      }));
      inputs.add(input);
      rows.append(row);
      return input;
    };
    const which = el("select", { "aria-label": label }, ...[["", "Choose one"], ["all", all], ["only", only]].map(([of, words]) => el("option", { value: of }, words)));
    const list = el("div", { class: "named" }, rows, adds);
    const shows = () => {
      list.hidden = which.value !== "only";
      if (which.value === "only" && inputs.size === 0) add();
    };
    which.addEventListener("change", shows);
    const clear = () => {
      which.value = is === undefined ? "" : is === "all" ? "all" : "only";
      inputs.clear();
      rows.replaceChildren();
      if (Array.isArray(is)) is.forEach((written) => add(written));
      shows();
    };
    clear();
    const read = (): Named | undefined => {
      if (which.value !== "only") return which.value === "all" ? "all" : undefined;
      const names = [...inputs].map(({ value }) => value).filter((written) => written !== "");
      if (names.length === 0) throw new Missing(`${label}: name one at least, or choose “${all}”.`);
      return names;
    };
    return { element: el("div", {}, which, list), read, clear };
  },
});
