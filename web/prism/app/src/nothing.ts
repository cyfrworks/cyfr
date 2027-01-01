// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a page is where there is nothing yet.

import { bath } from "../../shared/src/aqua.ts";
import { type Child, el } from "./dom.ts";

/** What a page says that holds nothing yet: what will stand there, and the first thing to do. A page has one at most. */
export function nothingYet(title: string, says: Child, ...ways: Child[]): HTMLElement {
  const acts = ways.filter((way) => way !== undefined && way !== false);
  return el("div", { class: "nothing-yet" },
    el("div", { class: "nothing-said", role: "status" }, el("strong", {}, title), el("p", {}, says)),
    acts.length > 0 && el("div", { class: "acts" }, ...acts),
    bath(),
  );
}
