// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person meets who has said nothing here yet: where they are, who else
// is there, and what their Aqua needs before it answers.

import { button, el } from "./dom.ts";
import { aquaFace } from "../../shared/src/aqua.ts";
import type { Program } from "./gen/program.ts";
import { type Has, type Keyed, keyFor, keyed } from "./keyed.ts";
import { calledOf, isAquas } from "./known.ts";
import { type Ground, turns } from "./parts.ts";
import { aquaStands, says } from "./standing.ts";
import { WENT_ELSEWHERE, uses } from "./settings/aqua.ts";
import { AWAY } from "./standing-view.ts";
import { type Standings, standingsOf } from "./standings.ts";
import { why } from "./thread.ts";
import { lent } from "./unanswered.ts";
import { FREE, UNSET, greeting, welcome } from "./welcome.ts";
import { SOON_MS } from "../../shared/src/names.ts";

/** What today's thread is, for whoever asks at its title too. */
export const TODAY = "Today is your thread with your Aqua, a new one each day.";

/** What their Aqua uses, as it was read, with the programs that are there where it uses one. */
interface Read {
  is: Keyed | undefined;
  all: readonly Program[];
  /** Whether all of it was read: the programs of somebody who has no Aqua may not have been, and what is known stands without them. */
  isWhole: boolean;
  /** The service that a key of theirs goes to, or one that is shared with them, while nobody is their Aqua: they use it in one press. Or who shares one with them that goes to no service. */
  key?: Has | undefined;
}
/** What is left to do where a program is ready and nobody is the Aqua yet: the second step of the set-up. */
export const ADD_FIRST = "Add your first crew member, and your Aqua can reply.";
async function read({ kernel }: Ground): Promise<Read> {
  const is = await keyed({ kernel });
  const key = is && "nobody" in is ? await keyFor({ kernel }).catch(() => undefined) : undefined;
  // The programs are read where the Aqua uses one, and while nobody is the Aqua: one of them may be ready for the first of the crew.
  if (!is || !("program" in is || "nobody" in is)) return { is, all: [], isWhole: true, key };
  const listed = kernel.call("program.list", {}).then(({ programs }) => programs.programs);
  // Whoever has no Aqua is told what is known without them, and they are read again.
  const all = "program" in is ? await listed : await listed.catch(() => undefined);
  return { is, all: all ?? [], isWhole: all !== undefined, key };
}
const programOf = ({ is, all }: Read) => (is && "program" in is ? all.find(({ program }) => program === is.program) : undefined);
/** What whoever has a key is told, while nobody is their Aqua: whose it is and that one press uses it, where it goes to a service, and else where the one they are given is set up if it is for a model: of a key nobody knows what it is for. */
export const keySays = (has: Has, called: (person: string) => string | undefined): string => {
  if ("elsewhere" in has) return `${called(has.elsewhere) ?? "Someone"} shares a key with you. If it’s for a model, set it up under Your Aqua.`;
  const { service, shared } = has;
  const whose = !shared ? `You have a key for ${service.title}` : shared.by === undefined ? `A key for ${service.title} is shared with you` : `${called(shared.by) ?? "Someone"} shares a key for ${service.title} with you`;
  return `${whose}. Use it, and your Aqua can reply.`;
};
/** What the one press for it is called. */
const KEY_PRESS = { own: "Use your key", shared: "Use the key shared with you" };

/** What is said of their Aqua by that, and whether anything is to be set up first. Of one that has nothing at all nothing is: what is needed then is said by who reads it. */
function saysOf(found: Read, standings: Standings, called: (person: string) => string | undefined): { says: string; lacks: boolean } | undefined {
  const { is, all, key } = found;
  // Whoever has a key that goes to a service has nobody to ask: one press uses it.
  if (key && "service" in key) return { says: keySays(key, called), lacks: true };
  // Nor has whoever has a program that is ready: adding the first of the crew is all that is left.
  if (is && "nobody" in is && all.filter(isAquas).some((program) => standings.serves(program))) return { says: ADD_FIRST, lacks: true };
  // A key that is shared and goes to no service may be for a model: the set-up says how one that is gets used.
  if (key) return { says: keySays(key, called), lacks: true };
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
  let needed = runs ? UNSET : `Your Aqua needs a program or an API key to reply. You can use ${FREE} for free with no account, or an administrator can share a key with you.`;
  // Nothing is said of their Aqua, and nothing asked for it, before that was read.
  const stands = el("p", {});
  const sets = button("Set up your Aqua", () => go({ page: "settings", section: "aqua", sets: true }), { class: "primary", hidden: "" });
  const trouble = el("p", { class: "trouble", role: "alert" });
  /** Has their Aqua use the key that they have, or that is shared with them, which adds the first of their crew. */
  const takes = button(KEY_PRESS.shared, async () => {
    const shared = found && found !== "failed" ? found.key : undefined;
    if (!shared || !("service" in shared)) return;
    trouble.textContent = "";
    // It is pressed once: what comes of it is read, which may take a moment in a place that is new.
    takes.disabled = true;
    const { reagent, model, title } = shared.service;
    const given = await uses(ground, { model: { reagent, model } }, title).catch((error) => void ([trouble.textContent, takes.disabled] = [why(error, "That couldn’t be done."), false]));
    // The role went to another meanwhile, on another screen: that is said, and the page shows who has it.
    if (given === false) trouble.textContent = WENT_ELSEWHERE;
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
    const key = found !== "failed" && found.key && "service" in found.key ? found.key : undefined;
    [takes.hidden, takes.disabled, takes.textContent] = [key === undefined, false, KEY_PRESS[key?.shared ? "shared" : "own"]];
    sets.classList.toggle("primary", lacks && asks.hidden && takes.hidden);
  };
  const turn = turns();
  /** How often it was read again by itself since it last read whole, and what calls the next such reading off. */
  let [tries, calledOff]: [number, (() => void) | undefined] = [0, undefined];
  const again = () => {
    calledOff?.();
    calledOff = undefined;
    if (!unwatched) return;
    const isMine = turn();
    void read(ground).then((now): Read | "failed" => now, () => "failed" as const).then((now) => {
      if (!isMine() || !unwatched) return;
      found = now;
      draws();
      // What could not be read is read again by itself for as long as the page is shown: sooner, a few times, and then at the longest of those pauses. Once it reads, the page says what is so.
      if (now === "failed" || !now.isWhole) calledOff = people.later(SOON_MS[Math.min(tries++, SOON_MS.length - 1)] as number, again);
      else tries = 0;
      const program = now === "failed" ? undefined : programOf(now);
      if (program) standings.asks([program]);
      // While nobody is the Aqua, how each program stands says whether one is ready for the first of the crew.
      else if (now !== "failed" && now.is && "nobody" in now.is) standings.asks(now.all.filter(isAquas));
    });
  };
  let unwatched: (() => void) | undefined;
  const shown = (is: boolean) => {
    if (is === (unwatched !== undefined)) return;
    unwatched?.();
    unwatched = is ? standings.watch(draws, again) : undefined;
    if (!is) tries = 0;
    again();
  };
  if (runs) return { again, shown, element: welcome(people, stands, trouble, takes, sets) };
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
      needed = `Your Aqua needs a program or an API key to reply. Use ${FREE} for free with no account, or ask ${name} for a key.`;
    });
    draws();
  }, () => undefined);
  return {
    again,
    shown,
    element: el("div", { class: "first" },
      el("header", {}, aquaFace(), greeting(people), where),
      others(ground),
      el("section", { class: "its-aqua" }, el("p", {}, TODAY), stands, el("div", { class: "acts" }, asks, takes, sets), trouble),
    ),
  };
}
