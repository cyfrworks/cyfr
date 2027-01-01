// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person meets who has said nothing here yet: where they are, who else
// is there, and what their Aqua needs before it answers.

import { button, el } from "./dom.ts";
import { aquaFace } from "../../shared/src/aqua.ts";
import { keyed } from "./keyed.ts";
import type { Ground } from "./parts.ts";
import { why } from "./thread.ts";
import { lent } from "./unanswered.ts";
import { welcome } from "./welcome.ts";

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

const NOT_OPENED = "That thread could not be opened.";
/** How many of the others are named: the rest are counted, and found where a thread is begun. */
const NAMED = 5;

/** What a guest is given to send to whoever invited them. */
const ASKS = "Could you share a key for my Aqua with me?";

/** Who invited this page's person, where that one is here still: whom a guest asks. Who runs the CYFR they are not told. */
async function inviter({ people }: Ground): Promise<string | undefined> {
  const name = people.me?.invited_by;
  if (name === undefined) return undefined;
  await people.others();
  return people.holds(name);
}

/** Who else is here, each with the way to write to them, and to whoever runs this CYFR the way to have somebody come. */
function others(ground: Ground, runs: boolean): HTMLElement {
  const { people, go } = ground;
  const trouble = el("p", { class: "trouble", role: "alert" });
  const list = el("ul", { class: "people-here" });
  const more = el("p", { class: "quiet" });
  const invites: HTMLElement = button("Invite someone", () => ground.secures(invites));
  const here = el("section", { class: "here", hidden: "" },
    el("h3", {}, "Who else is here"), list, more, trouble,
    runs && el("div", { class: "acts" }, invites, button("Limits", () => go({ page: "settings", section: "home" }))));
  const row = (person: string): HTMLElement => {
    const writes = button("Message", () => {
      trouble.textContent = "";
      return ground.writes(person).catch((error) => void (trouble.textContent = why(error, NOT_OPENED)));
    });
    people.says(writes, () => writes.setAttribute("aria-label", `Message ${people.name(person)}`));
    return el("li", {}, people.shows(person), writes);
  };
  // Where it cannot be read who is here, nothing is said of it: this is no page of theirs.
  void people.others().then((found) => {
    const all = found();
    list.replaceChildren(...all.slice(0, NAMED).map(([person]) => row(person)));
    list.hidden = all.length === 0;
    more.textContent = all.length === 0 ? "Nobody yet." : all.length > NAMED ? `And ${all.length - NAMED} more. “Begin a thread” has them all.` : "";
    more.hidden = more.textContent === "";
    here.hidden = all.length === 0 && !runs;
  }, () => undefined);
  return here;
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
  const invited = el("p", { hidden: "" });
  const trouble = el("p", { class: "trouble", role: "alert" });
  let by: string | undefined;
  const asks = button("", () => {
    trouble.textContent = "";
    return by && ground.writes(by, ASKS).catch((error) => void (trouble.textContent = why(error, NOT_OPENED)));
  }, { class: "primary", hidden: "" });
  let needed = stands.textContent;
  let looks = 0;
  const again = () => {
    const mine = ++looks;
    void ready(ground).catch(() => undefined).then((is) => {
      if (mine !== looks) return;
      stands.textContent = is?.says ?? needed;
      add.hidden = is?.lacks === false;
      // Whoever has one that goes elsewhere is told that, and whoever has none whom to ask.
      asks.hidden = by === undefined || is !== undefined;
      add.classList.toggle("primary", asks.hidden);
    });
  };
  again();
  if (!runs) void inviter(ground).then((found) => {
    if (found === undefined) return;
    by = found;
    people.says(invited, () => {
      const name = people.name(found);
      [invited.textContent, asks.textContent] = [`${name} invited you.`, `Ask ${name} for one`];
      needed = `It begins on an OpenAI model and needs a key for that. Ask ${name} for one, or add your own.`;
    });
    invited.hidden = false;
    again();
  }, () => undefined);
  const aqua = el("section", { class: "its-aqua" },
    el("p", {}, TODAY),
    stands,
    el("div", { class: "acts" }, asks, add, button("Open Your Aqua", () => go({ page: "settings", section: "aqua" }))),
    trouble,
  );
  // Whoever set it up has their Aqua to make ready first, and whoever came to it wants to know where they are, and who is there.
  const parts = runs
    ? [welcome(), aqua, others(ground, runs)]
    : [el("header", { class: "welcome" }, aquaFace("welcome-face"), el("h2", {}, `Welcome to ${ground.called}`), invited), others(ground, runs), aqua];
  return { again, element: el("div", { class: "first" }, ...parts) };
}
