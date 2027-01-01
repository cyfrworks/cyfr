// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person meets who has said nothing here yet: where they are, who else
// is there, and what their Aqua needs before it answers.

import { button, el } from "./dom.ts";
import { aquaFace } from "../../shared/src/aqua.ts";
import { keyed } from "./keyed.ts";
import type { Ground } from "./parts.ts";
import { why } from "./thread.ts";
import { calledOf } from "./standing.ts";
import { lent } from "./unanswered.ts";
import { KEYLESS, greeting, welcome } from "./welcome.ts";

/** What today's thread is, for whoever asks at its title too. */
export const TODAY = "Today is your thread with your Aqua, a new one each day.";

/** What their Aqua is set up to think with, in words: by a key that goes where its model is asked, with one that is shared with them and goes elsewhere, or nothing where it has none at all. All but the first lead to where one is connected. */
async function ready(ground: Ground): Promise<{ says: string; lacks: boolean } | undefined> {
  const is = await keyed(ground);
  if (!is) return undefined;
  if ("program" in is) return { says: `Your Aqua uses ${await calledOf(ground, is.program)}. Write below.`, lacks: false };
  // Whether one that goes there is taken is known once it is asked: the answer says so then.
  if (is.fits) return { says: "Your Aqua is ready. Write below.", lacks: false };
  return is.lent.length > 0 ? { says: `${lent(is.asked, is.lent, (person) => ground.people.name(person)).says} Then write below.`, lacks: true } : undefined;
}

const NOT_OPENED = "That thread couldn’t be opened.";
/** How many of the others are named: the rest are counted, and found where a thread is begun. */
const NAMED = 5;
/** What a guest is given to send to whoever invited them. */
const ASKS = "Could you share an API key for my Aqua with me?";

/** Who invited this page's person, where that one is here still: whom a guest asks. Who runs the CYFR they are not told. */
export async function inviter({ people }: Pick<Ground, "people">): Promise<string | undefined> {
  const by = people.me?.invited_by;
  if (by === undefined) return undefined;
  await people.others();
  return people.has(by) ? by : undefined;
}

/** Who else is here, each with the way to write to them. Where nobody is, or it cannot be read who, nothing is said of it. */
function others({ people, writes }: Ground): HTMLElement {
  const trouble = el("p", { class: "trouble", role: "alert" });
  const list = el("ul", { class: "people-here" });
  const more = el("p", { class: "quiet" });
  const here = el("section", { class: "here", hidden: "" }, el("h3", {}, "Who else is here"), list, more, trouble);
  const row = (person: string): HTMLElement => {
    const way = button("Message", () => {
      trouble.textContent = "";
      return writes(person).catch((error) => void (trouble.textContent = why(error, NOT_OPENED)));
    });
    people.says(way, () => way.setAttribute("aria-label", `Message ${people.name(person)}`));
    return el("li", {}, people.shows(person), way);
  };
  void people.others().then((found) => {
    const all = found();
    list.replaceChildren(...all.slice(0, NAMED).map(([person]) => row(person)));
    more.textContent = all.length > NAMED ? `And ${all.length - NAMED} more, under “New thread”.` : "";
    more.hidden = all.length <= NAMED;
    here.hidden = all.length === 0;
  }, () => undefined);
  return here;
}

/** `again` looks anew whether it is set up: something was done since. */
export function first(ground: Ground): { element: HTMLElement; again(): void } {
  const { people, go } = ground;
  const runs = people.me?.administrator === true;
  // Said by who reads it: whoever runs this CYFR has the key to add, and anybody else may be given one.
  let needed = runs ? KEYLESS : "Your Aqua needs an API key or a program to reply. An administrator can share a key with you, or you can connect your own.";
  const stands = el("p", {}, needed);
  const sets = button("Set up your Aqua", () => go({ page: "settings", section: "aqua" }), { class: "primary" });
  const trouble = el("p", { class: "trouble", role: "alert" });
  let by: string | undefined;
  const asks = button("", () => {
    trouble.textContent = "";
    return by && ground.writes(by, ASKS).catch((error) => void (trouble.textContent = why(error, NOT_OPENED)));
  }, { class: "primary", hidden: "" });
  let looks = 0;
  const again = () => {
    const mine = ++looks;
    void ready(ground).catch(() => undefined).then((is) => {
      if (mine !== looks) return;
      stands.textContent = is?.says ?? needed;
      const lacks = is?.lacks !== false;
      sets.textContent = lacks ? "Set up your Aqua" : "Open Your Aqua";
      // Whoever has one that goes elsewhere is told that, and whoever has none has somebody to ask, and that is the one thing to do first.
      asks.hidden = by === undefined || is !== undefined;
      sets.classList.toggle("primary", lacks && asks.hidden);
    });
  };
  again();
  if (runs) return { again, element: welcome(people, stands, sets) };
  // One that is reached by a private link has no address to go by, and is a CYFR until its person names it.
  const place = ground.called === "CYFR" ? "" : `This is ${ground.called}.`;
  const where = el("p", {}, place);
  where.hidden = place === "";
  void inviter(ground).then((found) => {
    if (found === undefined) return;
    by = found;
    people.says(where, () => {
      const name = people.name(found);
      [where.textContent, asks.textContent] = [`${place} ${name} invited you.`.trim(), `Ask ${name} for one`];
      where.hidden = false;
      needed = `Your Aqua needs an API key or a program to reply. Ask ${name} for a key, or connect your own.`;
    });
    again();
  }, () => undefined);
  return {
    again,
    element: el("div", { class: "first" },
      el("header", {}, aquaFace(), greeting(people), where),
      others(ground),
      el("section", { class: "its-aqua" }, el("p", {}, TODAY), stands, el("div", { class: "acts" }, asks, sets), trouble),
    ),
  };
}
