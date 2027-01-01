// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person meets who has said nothing here yet: where they are, who else
// is there, and what their Aqua needs before it answers.

import { button, el } from "./dom.ts";
import { aquaFace } from "../../shared/src/aqua.ts";
import type { Program } from "./gen/program.ts";
import { Refused } from "./kernel.ts";
import { type Keyed, keyed, sharedFor } from "./keyed.ts";
import type { Service } from "./known.ts";
import { calledOf } from "./known.ts";
import { type Ground, turns } from "./parts.ts";
import { aquaStands, says } from "./standing.ts";
import { uses } from "./settings/aqua.ts";
import { AWAY } from "./standing-view.ts";
import { type Standings, standingsOf } from "./standings.ts";
import { why } from "./thread.ts";
import { lent } from "./unanswered.ts";
import { UNSET, greeting, welcome } from "./welcome.ts";

/** What today's thread is, for whoever asks at its title too. */
export const TODAY = "Today is your thread with your Aqua, a new one each day.";

/** What their Aqua uses, as it was read, with the programs that are there where it uses one. */
interface Read {
  is: Keyed | undefined;
  all: readonly Program[];
  /** The service that a key which is shared with them goes to, while nobody is their Aqua: they use it in one press. */
  shared?: { service: Service; by: string } | undefined;
}
async function read({ kernel }: Ground): Promise<Read> {
  const is = await keyed({ kernel });
  const shared = is && "nobody" in is ? await sharedFor({ kernel }).catch(() => undefined) : undefined;
  return { is, all: is && "program" in is ? (await kernel.call("program.list", {})).programs.programs : [], shared };
}
const programOf = ({ is, all }: Read) => (is && "program" in is ? all.find(({ program }) => program === is.program) : undefined);
/** What is said of their Aqua by that, and whether anything is to be set up first. Of one that has nothing at all nothing is: what is needed then is said by who reads it. */
function saysOf(found: Read, standings: Standings, called: (person: string) => string | undefined): { says: string; lacks: boolean } | undefined {
  const { is, all, shared } = found;
  // Whoever was given a key that goes to a service has one press to do, and nobody to ask.
  if (shared) return { says: `${called(shared.by) ?? "Somebody"} shares a key for ${shared.service.title} with you. Use it, and your Aqua can reply.`, lacks: true };
  const program = programOf(found);
  const stands = program && standings.of(program);
  const aqua = aquaStands(found, program, stands);
  const its = is && "program" in is ? calledOf(is.program, all) : "";
  switch (aqua.is) {
    case "unread":
      return undefined;
    case "unset":
      return undefined;
    case "own":
      return { says: "Write to your Aqua below.", lacks: false };
    case "away":
      return { says: AWAY, lacks: false };
    case "asking":
      return { says: `Your Aqua uses ${its}. Checking it…`, lacks: false };
    case "cannot":
      // A model that no key goes to: whoever has one that goes elsewhere is told that, and not to have one shared.
      if (is && "asked" in is) return { says: is.lent.length > 0 ? `${lent(is.asked, is.lent, called).says} Then write below.` : `Your Aqua can’t reply yet. It has no key for ${is.asked}.`, lacks: true };
      // As its program is asked once more it is said as it was.
      return { says: `Your Aqua can’t reply yet. ${its || "Its program"}: ${stands && program ? says({ ...stands, isAsked: false }, program).word : aqua.word}`.replace(/…?$/, "."), lacks: true };
    case "ready":
    case "unsure":
      // Whether a key that goes there is taken is known once it is asked: the answer says so then.
      return { says: its ? `Your Aqua uses ${its}. Write below.` : "Your Aqua is ready. Write below.", lacks: false };
  }
}

/** Whether what their Aqua uses could not be read because the home has not given them one yet. */
const isUnmade = (error: unknown): boolean => error instanceof Refused && error.refusal.reason === "crew_member_not_found";
/** How long it is waited for, each time longer: some seconds in all. */
const UNMADE_MS = [300, 600, 1_200, 2_400, 4_800];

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

/** `again` looks anew whether it is set up: something was done since. It is told when it is `shown`: nothing is read or asked for it else. */
export function first(ground: Ground): { element: HTMLElement; again(): void; shown(is: boolean): void } {
  const { people, go } = ground;
  const runs = people.me?.administrator === true;
  // Said by who reads it: whoever runs this CYFR has the key to add, and anybody else may be given one.
  let needed = runs ? UNSET : "Your Aqua needs an API key or a program to reply. An administrator can share a key with you, or you can connect your own.";
  // Nothing is said of their Aqua, and nothing asked for it, before that was read.
  const stands = el("p", {});
  const sets = button("Set up your Aqua", () => go({ page: "settings", section: "aqua" }), { class: "primary", hidden: "" });
  const trouble = el("p", { class: "trouble", role: "alert" });
  /** Has their Aqua use the key that is shared with them, which adds the first of their crew. */
  const takes = button("Use the key shared with you", async () => {
    const shared = found && found !== "failed" ? found.shared : undefined;
    if (!shared) return;
    trouble.textContent = "";
    const { reagent, model, title } = shared.service;
    await uses(ground, { model: { reagent, model } }, title).catch((error) => void (trouble.textContent = why(error, "That couldn’t be done.")));
    again();
  }, { class: "primary", hidden: "" });
  let by: string | undefined;
  const asks = button("", () => {
    trouble.textContent = "";
    return by && ground.writes(by, ASKS).catch((error) => void (trouble.textContent = why(error, NOT_OPENED)));
  }, { class: "primary", hidden: "" });
  const standings = standingsOf(ground.kernel);
  /** What was read last, or that it could not be. */
  let found: Read | "failed" | undefined;
  const draws = () => {
    if (!found) return;
    const is = found === "failed" ? { says: "How your Aqua is set up couldn’t be read.", lacks: false } : saysOf(found, standings, (person) => people.name(person));
    stands.textContent = is?.says ?? needed;
    const lacks = is?.lacks !== false;
    [sets.textContent, sets.hidden] = [lacks ? "Set up your Aqua" : "Open Your Aqua", false];
    // Whoever has one that goes elsewhere is told that, and whoever has none has somebody to ask, and that is the one thing to do first.
    asks.hidden = by === undefined || is !== undefined;
    takes.hidden = found === "failed" || found.shared === undefined;
    sets.classList.toggle("primary", lacks && asks.hidden && takes.hidden);
  };
  const turn = turns();
  /** How often their Aqua was not there yet, and what looks for it once more. */
  let [waited, later]: [number, ReturnType<typeof setTimeout> | undefined] = [0, undefined];
  const again = (isLater = false) => {
    clearTimeout(later);
    if (!unwatched) return;
    if (!isLater) waited = 0;
    const isMine = turn();
    void read(ground).then((now): Read | "failed" | "unmade" => now, (error) => (isUnmade(error) ? "unmade" : "failed")).then((now) => {
      if (!isMine() || !unwatched) return;
      // A home gives a new person their Aqua a moment after it makes their place: until then nothing is said of it, and it is looked for again.
      if (now === "unmade" && waited < UNMADE_MS.length) return void (later = setTimeout(() => again(true), UNMADE_MS[waited++]));
      if (now === "unmade") now = "failed";
      found = now;
      draws();
      const program = now === "failed" ? undefined : programOf(now);
      if (program) standings.asks([program]);
    });
  };
  let unwatched: (() => void) | undefined;
  const shown = (is: boolean) => {
    if (is === (unwatched !== undefined)) return;
    unwatched?.();
    unwatched = is ? standings.watch(draws, () => again()) : undefined;
    again();
  };
  if (runs) return { again: () => again(), shown, element: welcome(people, stands, takes, sets) };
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
    draws();
  }, () => undefined);
  return {
    again: () => again(),
    shown,
    element: el("div", { class: "first" },
      el("header", {}, aquaFace(), greeting(people), where),
      others(ground),
      el("section", { class: "its-aqua" }, el("p", {}, TODAY), stands, el("div", { class: "acts" }, asks, takes, sets), trouble),
    ),
  };
}
