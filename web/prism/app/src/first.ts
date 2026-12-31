// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person meets who has said nothing here yet: whose CYFR this is, and
// the first thing to do in it.

import { button, el } from "./dom.ts";
import { aquaFace } from "../../shared/src/aqua.ts";
import { keyed } from "./keyed.ts";
import type { Ground } from "./parts.ts";
import { lent } from "./unanswered.ts";

/** What today's thread is, for whoever asks at its title too. */
export const TODAY = "Today is your thread with your Aqua, a new one each day.";

/** What their Aqua is set up to think with, in words: by a key that goes where its model is asked, with one that is shared with them and goes elsewhere, or nothing where it has none at all. Only the first hides the way to add one. */
async function ready(ground: Ground): Promise<{ says: string; lacks: boolean } | undefined> {
  const is = await keyed(ground);
  if (!is) return undefined;
  if ("program" in is) return { says: `It thinks with your program ${is.program}. Write below.`, lacks: false };
  // Whether one that goes there is taken is known once it is asked: the answer says so then.
  if (is.fits) return { says: "It is set up, with a key for its model. Write below.", lacks: false };
  return is.lent.length > 0 ? { says: `${lent(is.asked, is.lent, (person) => ground.people.name(person)).says} Then write below.`, lacks: true } : undefined;
}

/** `again` looks anew whether it is set up: something was done since. */
export function first(ground: Ground): { element: HTMLElement; again(): void } {
  const { kernel, people, go } = ground;
  const runs = people.me?.administrator === true;
  // Said by who reads it: whoever runs this CYFR has the key to add, and anybody else may be given one.
  const stands = el("p", {}, runs
    ? "It begins on an OpenAI model and needs a key for that. Add yours, or choose something else. Then write below."
    : "It begins on an OpenAI model and needs a key for that. Whoever runs this CYFR can share one with you, or you can add your own.");
  const add = button("Add a credential", () => kernel.form("secret_form").catch(() => undefined), { class: "primary" });
  const needed = stands.textContent;
  let looks = 0;
  const again = () => {
    const mine = ++looks;
    void ready(ground).catch(() => undefined).then((is) => {
      if (mine !== looks) return;
      stands.textContent = is?.says ?? needed;
      add.hidden = is?.lacks === false;
    });
  };
  again();
  return {
    again,
    element: el("div", { class: "first" },
      aquaFace(),
      el("strong", {}, runs ? "This CYFR is yours to run" : "Welcome"),
      el("p", {}, TODAY),
      stands,
      el("div", { class: "acts" }, add, button("Open Your Aqua", () => go({ page: "settings", section: "aqua" }))),
      runs && el("p", { class: "quiet" }, "You let people in, and set what each may take up."),
      runs && el("div", { class: "acts" }, button("People", () => go({ page: "settings", section: "people" })), button("Limits", () => go({ page: "settings", section: "home" }))),
    ),
  };
}
