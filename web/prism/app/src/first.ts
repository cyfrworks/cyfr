// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person meets who has said nothing here yet: whose CYFR this is, and
// the first thing to do in it.

import { button, el } from "./dom.ts";
import { aquaFace } from "./icons.ts";
import type { Ground } from "./parts.ts";

/** What today's thread is, for whoever asks at its title too. */
export const TODAY = "Today is your thread with your Aqua, a new one each day.";

export function first({ kernel, people, go }: Ground): HTMLElement {
  const runs = people.me?.administrator === true;
  return el("div", { class: "first" },
    aquaFace(),
    el("strong", {}, runs ? "This CYFR is yours to run" : "Welcome"),
    el("p", {}, TODAY),
    // Whether a key fits is known once it is asked: the answer says so then. A key that is there may be for anything.
    el("p", {}, "It begins on an OpenAI model and needs a key for that. Add yours, unless somebody shares one with you, or choose something else. Then write below."),
    el("div", { class: "acts" },
      button("Add a credential", () => kernel.form("secret_form").catch(() => undefined), { class: "primary" }),
      button("Open Your Aqua", () => go({ page: "settings", section: "aqua" })),
    ),
    runs && el("p", { class: "quiet" }, "You let people in, and set what each may take up."),
    runs && el("div", { class: "acts" }, button("People", () => go({ page: "settings", section: "people" })), button("Limits", () => go({ page: "settings", section: "home" }))),
  );
}
