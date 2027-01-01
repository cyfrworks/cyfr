// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The memory a person used, day by day, and what everyone else did.

import { type Child, el } from "../dom.ts";
import { type Ground, type Page, empty, part } from "../parts.ts";
import { nothingYet } from "../nothing.ts";

const DAY_MS = 86_400_000;

export function usage(ground: Ground, page: Page): void {
  page.shows = true;
  const { kernel, people } = ground;
  const day = (at: number) => new Date(at * DAY_MS).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" });
  const format = new Intl.NumberFormat(undefined, { minimumFractionDigits: 1, maximumFractionDigits: 1 });
  const LEAST = 0.1;
  /** Megabytes held, times the seconds they were: something is never said to be nothing. */
  const held = (amount: number) => {
    const hours = amount / 1000 / 3600;
    return `${amount > 0 && hours < LEAST ? `less than ${format.format(LEAST)}` : format.format(hours)} GB hours`;
  };
  const loading = el("p", { class: "loading", role: "status" }, "Reading usage…");
  const shown = el("div", { class: "setting-panels" }, loading);
  const read = async () => {
    const answer = await page.reads(() => kernel.call("usage.read", { days: 30 }), "Usage could not be read.");
    loading.remove();
    if (!answer) return;
    const { yours, others, people: theirs = [] } = answer.usage;
    if (yours.length + others.length + theirs.length === 0) return shown.replaceChildren(nothingYet("Nothing used in the last 30 days", "What runs for you is listed here, day by day, with the memory it held."));
    const table = (heads: string[], rows: Child[][]) => {
      if (rows.length === 0) return empty("No memory use in this period.");
      const columns = heads.length - 1;
      return el(
        "div",
        { class: "wide" },
        el(
          "table",
          { class: "usage-table" },
          el("thead", {}, el("tr", {}, ...heads.map((head, column) => el("th", { scope: "col", class: column === columns ? "num" : undefined }, head)))),
          el("tbody", {}, ...rows.map((cells) => el("tr", {}, ...cells.map((cell, column) => el("td", { class: column === columns ? "num" : undefined }, cell))))),
        ),
      );
    };
    shown.replaceChildren(
      part("Memory you used, day by day", table(["Day", "Source", "Memory use"], yours.map((used) => [day(used.day), used.program ?? used.kind, held(used.amount)]))),
      part("Everyone else", theirs.length > 0 ? table(["Day", "Person", "Source", "Memory use"], theirs.map((used) => [day(used.day), people.shows(used.person), used.kind, held(used.amount)])) : table(["Day", "Memory use"], others.map((used) => [day(used.day), held(used.amount)]))),
    );
  };
  page.add(shown);
  void read();
}
