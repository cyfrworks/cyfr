// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Help, where a page needs any: a mark at its title, and behind it what to
// do there first. The words are the page's own, and stand where its others
// do. From there its person is shown around again, and the one way out is to
// the guide of the very release that runs.

import { type View, button, el, floating } from "./dom.ts";
import type { Ground } from "./parts.ts";

/** The release this application was built as, which the build gives it. */
declare const CYFR_RELEASE: string;

/** What shows a person around is called, on its button here and on the cards it leads to. */
export const AROUND = "Show me around";
/** What that begins: the walkthrough says so as it is mounted. */
let begins: (() => void) | undefined;
/** Has the help of every page lead to what shows its person around. */
export const showsAroundBy = (run: () => void): void => void (begins = run);

export function help({ asks }: Pick<Ground, "asks">, says: string): View["element"] {
  return floating(el("details", { class: "help" },
    el("summary", { title: "Help", "aria-label": "Help" }, "?"),
    el("div", { class: "form-panel", tabindex: "-1" },
      el("p", {}, says),
      el("div", { class: "acts" }, button(AROUND, () => begins?.()), button("The whole guide", () => asks.open(`https://github.com/cyfrworks/cyfr/blob/${CYFR_RELEASE}/README.md`))),
    ),
  ));
}
