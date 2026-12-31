// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Help, where a page needs any: a mark at its title, and behind it what to
// do there first. The words are the page's own, and stand where its others
// do. The one way out is to the guide of the very release that runs.

import { type View, button, el, floating } from "./dom.ts";
import type { Ground } from "./parts.ts";

/** The release this application was built as, which the build gives it. */
declare const CYFR_RELEASE: string;

export function help({ asks }: Pick<Ground, "asks">, says: string): View["element"] {
  return floating(el("details", { class: "help" },
    el("summary", { title: "Help", "aria-label": "Help" }, "?"),
    el("div", { class: "form-panel", tabindex: "-1" },
      el("p", {}, says),
      el("div", { class: "acts" }, button("The whole guide", () => asks.open(`https://github.com/cyfrworks/cyfr/blob/${CYFR_RELEASE}/README.md`))),
    ),
  ));
}
