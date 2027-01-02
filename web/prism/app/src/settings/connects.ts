// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person's crew answers by: the programs and the keys there are, each
// with the way to have it. While nobody is in the crew these are the first of
// two steps that lead the page of the Aqua, and the second adds the first
// member, who is the Aqua by that. After that the page is of the crew, each
// with how what they use stands and what is next about it.

import { button, comesBack, el, focuses } from "../dom.ts";
import type { Brain } from "../gen/crew.ts";
import type { Program } from "../gen/program.ts";
import type { Offered } from "../gen/share.ts";
import { type Keyed, astray, goesThere, keyedAs, keysOf, sharedBy, usedBy } from "../keyed.ts";
import { addable, isAquas, need, titleOf } from "../known.ts";
import { type Ground, type Page, fills, inRow, isAt, metadata, onceFree, pill, row, turns } from "../parts.ts";
import { setups } from "../setup.ts";
import { type Act, type AquaStands, aquaStands, isSet as isSetBy, mayAnswer } from "../standing.ts";
import { away, stand } from "../standing-view.ts";
import { standingsOf } from "../standings.ts";
import { quoted } from "../../../shared/src/names.ts";
import { type Service, SERVICES } from "../../../shared/src/services.ts";
import { KNOWN, knownOf } from "../../../shared/src/setups.ts";
import { WENT_ELSEWHERE, madeAqua, uses } from "./aqua.ts";
import type { Offer, Offering } from "./chooser.ts";

/** How a key is used that is shared for an address of its own. */
const ELSEWHERE = "To use it, set its address in the defaults of r:local.openai under Entries.";

/**
 * Has `page` lead its person to an Aqua that answers: `leads` stands at its head, as two steps while nobody of the crew is
 * the Aqua. `crew` is the part for the crew, and `adds` what adds one to it, which is the second step until then. `changed`
 * has the crew read again. With `keys` the way to a key is brought into view. Whoever changes the crew elsewhere on the page
 * has all of it read `again`. It says in `offers` what there is to choose from, and by `standOf` how what one of the crew
 * uses stands, for the rows that were made since the crew was read `fresh`.
 */
export function connects(ground: Ground, page: Page, { crew, adds, offers, changed, to }: { crew: HTMLElement; adds: HTMLElement; offers: Offering; changed(): unknown; to: "keys" | "crew" | undefined }): { leads: HTMLElement; again(): unknown; end(): void; fresh(): void; standOf(brain: Brain): { state: HTMLElement; next: HTMLElement; why: HTMLElement } } {
  const { kernel, people } = ground;
  const standings = standingsOf(kernel);
  /** What was read last of each. Where one could not be read, what was known of it stands, and nothing where that was nothing. */
  let programs: readonly Program[] = [];
  let isListed = false;
  let aqua: { is: Keyed | undefined } | undefined;
  /** The keys that are shared with the person and go to none of the services. */
  let apart: Offered[] = [];
  /** Whether a key of the person's own, or one that is shared with them, goes where each service is asked. */
  let has: { own: Set<Service>; lent: Set<Service> } = { own: new Set(), lent: new Set() };
  /** Who shares the key that goes to each service, where one person alone shares one. */
  let sharers = new Map<Service, string>();
  /** Of each service that a key of the person's own seems to be meant for, and that none goes to: what there is instead. */
  let instead = new Map<Service, string>();

  const used = () => (aqua?.is && "program" in aqua.is ? aqua.is.program : undefined);

  // ── how the Aqua stands ────────────────────────────────────

  const stands = (): AquaStands => {
    const program = programs.find(({ program }) => program === used());
    return aquaStands(used() !== undefined && !isListed ? undefined : aqua, program, program && standings.of(program));
  };
  const state = el("span", { id: "aqua-ready", role: "status" });
  const asks = button("Ask Aqua", () => ground.go({ page: "thread" }), { class: "primary", hidden: "" });
  page.actions(state, asks);

  // ── the first step ─────────────────────────────────────────

  /** Where a key is added: in its row while the page leads, and on the page of the credentials once somebody is in the crew. */
  const toKeys = () => {
    if (isLeading && rowsOf.hidden) opens.click();
    const to = isLeading ? services.querySelector("button") : toCredentials;
    to?.scrollIntoView?.({ block: "nearest" });
    focuses(to);
  };
  /** In its row while the page leads, or in the second step once the first is folded, or at what there is to do by now: asking the Aqua once it may answer, or adding to the crew. */
  const at = (title: string): HTMLElement | undefined => (isLeading ? (rowsOf.hidden ? nameOf() : inRow(rowsOf, title)) : undefined) ?? (asks.hidden || asks.disabled ? (adds.querySelector<HTMLElement>("summary") ?? undefined) : asks);
  const window = setups(ground, page, { changed: () => (changed(), reads()), keys: toKeys, at });
  // What one press added, and its person signed for.
  page.added = async (name) => {
    await reads();
    const program = programs.find(({ program }) => program === name);
    if (program) window.sets({ program, beside: programs }, "install");
  };
  const does = (program: Program, act: Act): unknown => {
    switch (act) {
      case "install":
      case "update":
        return window.sets({ program, beside: programs }, "install");
      case "sign_in":
        return window.sets({ program, beside: programs }, "sign_in");
      case "ask":
        return standings.again([program]);
      case "aqua":
        return ground.go({ page: "thread" });
    }
  };
  /** Asks for a key of `service` in the kernel's form, which knows by its name what to fill in. */
  const addsKey = ({ name, title }: Service) => button("Add key", () => fills(page, () => kernel.keyOf(name), () => reads()), { "aria-label": `Add a key for ${title}` });
  let draws: (() => void)[] = [];
  /** What the rows are of. */
  let drawn = "";
  const there = el("div", { class: "rows" });
  const services = el("div", { class: "rows", id: "aqua-keys" });
  /** A row for each program: those that CYFR knows, in its order, whether or not they are there, and any other that is. */
  function rows(): void {
    // What is there already stays, with whoever is at it.
    const now = JSON.stringify([programs.map(({ program, revision }) => [program, revision]), used(), ...[has.own, has.lent].map((has) => [...has].map(({ title }) => title)), [...instead.values()], apart.map(({ share, name, hosts, owner }) => [share, name, hosts, people.name(owner)])]);
    if (now === drawn) return;
    drawn = now;
    const was = rowsOf.contains(document.activeElement) ? document.activeElement?.closest(".row")?.querySelector("strong")?.textContent : undefined;
    draws = [];
    const missing = new Set(addable(programs));
    const aquas = programs.filter(isAquas);
    const rowOf = (program: Program) => {
      const at = stand(standings, program, () => used() === program.program, (act) => does(program, act));
      draws.push(at.draws);
      const made = row(titleOf(program, programs), metadata(at.state, at.version), at.next);
      made.append(at.why);
      return made;
    };
    // A key that is shared with them and goes to a service is used in one press: that adds the first of their crew.
    const [lent] = SERVICES.filter((service) => has.lent.has(service) && !has.own.has(service));
    const by = lent && sharers.get(lent);
    shared.replaceChildren(...(lent ? [row(`${lent.title} key`, metadata(pill("Shared with you", "good"), by === undefined ? false : `${people.name(by) ?? "Someone"} shares it with you`), button("Use the key shared with you", async () => {
      const given = await page.does(() => uses(ground, { model: { reagent: lent.reagent, model: lent.model } }, lent.title));
      if (given === undefined) return;
      // Where the role went to another meanwhile, that is said, and the crew is read as it is now, which shows who has it.
      if (given === false) page.say(WENT_ELSEWHERE);
      if (given && given.isNew) page.feedback(madeAqua(given.title, given));
      changed();
      await reads();
    }, { class: "primary" }))] : []));
    there.replaceChildren(
      ...KNOWN.flatMap((known) => (missing.has(known) ? [row(known.title, need(known), button("Set up", () => window.sets({ known, beside: programs }), { "aria-label": `Set up ${known.title}` }))] : aquas.filter(({ command }) => knownOf(command) === known).map(rowOf))),
      ...aquas.filter(({ command }) => !knownOf(command)).map(rowOf),
    );
    services.replaceChildren(...SERVICES.map((service) => {
      const { title, host } = service;
      const adds = addsKey(service);
      const isThere = has.own.has(service) || has.lent.has(service);
      const made = row(`${title} key`, metadata(isThere && pill(has.own.has(service) ? "Key added" : "Shared with you", "good"), `An API key for the host ${host}`), !isThere && adds);
      const says = isThere ? undefined : instead.get(service);
      if (says) made.append(el("p", { class: "row-says quiet" }, says));
      return made;
    }), ...apart.map(({ name, hosts, owner }) => {
      // One that is shared for another address is theirs to use too, and is said with how.
      const by = people.name(owner);
      const made = row(quoted(name), metadata(pill("Shared with you", "good"), `An API key for the host ${hosts.join(", ")}`));
      made.append(el("p", { class: "row-says quiet" }, `${by === undefined ? "" : `${by} shares it with you. `}${ELSEWHERE}`));
      return made;
    }));
    if (was) focuses(inRow(rowsOf, was));
  }

  // ── the choice ─────────────────────────────────────────────

  const connected = (): Offer[] => [
    ...programs.filter(isAquas).filter((one) => standings.serves(one)).map((program): Offer => ({ title: titleOf(program, programs), program })),
    ...SERVICES.filter((service) => has.own.has(service) || has.lent.has(service)).map((service): Offer => ({ title: `${service.title} key`, service })),
  ];
  offers.has({ connected, programs: () => programs, models: (program) => standings.models(program) });

  // ── how what each of the crew uses stands ──────────────────

  /** What draws each row's word anew, of the rows there are since the crew was read. */
  let members: (() => void)[] = [];
  /** How whoever uses a model stands with a key, by the reagent that asks it: read once for all who use it, and again as the page reads all else. What was read stands until the next reading has come. */
  let keyedBy = new Map<string, Promise<Keyed | undefined>>();
  const keyedIs = new Map<string, Keyed | undefined>();
  /** How what one of the crew uses stands, with the one thing that is next about it: a program by its own word, a service by whether a key goes to it. */
  function standOf(brain: Brain): { state: HTMLElement; next: HTMLElement; why: HTMLElement } {
    const [state, next, why] = [el("div", { class: "member-stands" }), el("span", {}), el("div", {})];
    let drawn: (() => void) | undefined;
    const draws = () => {
      if (drawn) return drawn();
      if ("program" in brain) {
        const program = programs.find(({ program }) => program === brain.program.name);
        if (!program) return void state.replaceChildren(...(isListed ? [pill("Program removed", "warn")] : []));
        const is = stand(standings, program, () => true, (act) => does(program, act));
        // Its version is the page of the programs' to say.
        state.replaceChildren(is.state);
        next.replaceChildren(is.next);
        why.replaceChildren(is.why);
        return void (drawn = is.draws);
      }
      // By where its model is asked by now, as the head of the page goes: the address its person set for it, or the service's own.
      const { reagent } = brain.model;
      const read = keyedBy;
      if (!read.has(reagent)) {
        const reads = keyedAs(ground, brain).catch(() => undefined);
        read.set(reagent, reads);
        return void reads.then((is) => {
          if (read !== keyedBy) return;
          keyedIs.set(reagent, is);
          draws();
        });
      }
      const is = keyedIs.get(reagent);
      if (!is || !("asked" in is)) return;
      const { asked, fits, mine } = is;
      state.replaceChildren(pill(!fits ? "No key" : mine ? "Key added" : "Shared with you", fits ? "good" : "warn"));
      // The short form is for a service's own address. A key for any other is added among the credentials, with that address.
      const service = SERVICES.find((one) => one.reagent === reagent.split(":").slice(0, 2).join(":") && one.host === asked);
      next.replaceChildren(...(fits ? [] : [service ? addsKey(service) : button("Credentials", () => ground.go({ page: "settings", section: "credentials" }), { "aria-label": `Add a key for ${asked} under Credentials` })]));
    };
    members.push(draws);
    draws();
    return { state, next, why };
  }
  const toCredentials = button("Credentials", () => ground.go({ page: "settings", section: "credentials" }), { class: "link" });
  const ways = el("p", { class: "quiet" }, "Connect another under ", button("Programs", () => ground.go({ page: "settings", section: "programs" }), { class: "link" }), " or ", toCredentials, ".");

  // ── the two of them ────────────────────────────────────────

  const step = (nth: number, title: string, about: string, part?: HTMLElement, opens?: HTMLElement) => {
    const mark = el("span", { class: "step-mark", "aria-hidden": "true" }, String(nth));
    const body = el("div", { class: "step-body" }, el("div", { class: "step-head" }, el("h2", {}, title), el("span", { class: "quiet" }, about), opens ?? false), part ?? false);
    const element = el("li", { class: "step" }, mark, body);
    return { element, body, draws(is: "done" | "now" | "later") {
      element.setAttribute("data-stands", is);
      mark.textContent = is === "done" ? "✓" : String(nth);
    } };
  };
  /** What somebody who was given a key does with it in one press, while nobody is in their crew. */
  const shared = el("div", { class: "rows" });
  const rowsOf = el("div", { class: "connects" }, shared, there, services);
  /** Whether the first step stands open once it is done: its person opened it, or came for a key. */
  let isOpened = to === "keys";
  /** How many are connected, once that is known. */
  let had: number | undefined;
  const opens = button("Show", () => {
    isOpened = !isOpened;
    folds();
  }, { class: "link", hidden: "" });
  /** The first step is its one ticked line once something is connected, so that what is left stands in view, and all of it again by a press. */
  const folds = () => {
    const isDone = had !== undefined && had > 0;
    rowsOf.hidden = isDone && !isOpened;
    opens.hidden = !isDone;
    opens.textContent = rowsOf.hidden ? "Show" : "Hide";
    opens.setAttribute("aria-expanded", String(!rowsOf.hidden));
    opens.setAttribute("aria-label", rowsOf.hidden ? "Show what you can connect" : "Hide what you can connect");
  };
  /** The first field of what adds to the crew. */
  const nameOf = () => adds.querySelector<HTMLElement>("input") ?? undefined;
  const first = step(1, "Connect a program or a key", "One is enough.", rowsOf, opens);
  const second = step(2, "Add your first crew member", "The first one is your Aqua. You can add others later.");
  const steps = el("ol", { class: "steps", hidden: "" }, first.element, second.element);
  const nowhere = away(ground, standings, () => standings.again(ordered()));
  /** What could not be read, for as long as that is so. What is known of it stands as it was. */
  const unread = el("p", { class: "trouble" });
  const unknown = el("div", { class: "handed", role: "status", hidden: "" }, unread, el("div", { class: "acts" }, button("Try again", () => reads())));
  const leads = el("div", { class: "parts" }, unknown, nowhere.element, steps);
  /** Whether the page leads to an Aqua that answers, or stands as it does once that is done. */
  let isLeading: boolean | undefined;
  /** Whether the second step is still to be brought into view, for whoever came to set their Aqua up: it waits until something is known to be connected. */
  let toCrew = to === "crew";
  /** Puts what there is where it belongs now: what adds to the crew is the second step while nobody is in it, and stands under the crew from then on, with the ways to the programs and the credentials. */
  const places = (isSet: boolean) => {
    isLeading = !isSet;
    if (isSet) crew.append(adds, ways);
    else second.body.append(adds);
    [steps.hidden, ways.hidden, crew.hidden] = [isSet, !isSet, !isSet];
    // What speaks of where an Aqua is set up finds it in every state of the page: the first step, or the crew. The second step is there while the page leads.
    for (const part of [crew, first.element, second.element]) part.removeAttribute("id");
    (isSet ? crew : first.element).setAttribute("id", "aqua-connect");
    if (!isSet) second.element.setAttribute("id", "aqua-crew");
  };

  /** Has all of it be as it is by now. */
  function shows(): void {
    nowhere.draws();
    for (const draw of [...draws, ...members]) draw();
    const { is, word, tone } = stands();
    const isSet = isSetBy(is);
    if (state.textContent !== word) state.replaceChildren(...(word ? [pill(word, tone)] : []));
    asks.hidden = !isSet;
    asks.disabled = !mayAnswer(is);
    if (isSet === undefined) return;
    offers.tells();
    const now = connected().length;
    const isAny = now > 0;
    // Something was connected while the page stood, however its person signed for it: the step is folded, whatever they had open of it or came for. Nobody who is at something of it has it go from under them: it stays open for them.
    const isMore = had !== undefined && now > had;
    if (isMore) isOpened = isAt(rowsOf);
    const isFound = had === undefined && isAny;
    had = now;
    folds();
    /** Whether the step is folded by what was connected or found so, with the keyboard nowhere: its person is at what is left then. */
    const isFreed = (isMore || isFound) && rowsOf.hidden && [null, document.body].includes(document.activeElement as HTMLElement | null);
    first.draws(isAny ? "done" : "now");
    second.draws(isAny ? "now" : "later");
    if (isLeading === undefined) places(isSet);
    // The first of the crew was added: that is what its person did, and the page is of the crew at once, with the keyboard at what there is to do.
    else if (isLeading && isSet) {
      const had = isAt(leads) || isAt(adds);
      places(true);
      if (had) focuses(asks.disabled ? (adds.querySelector<HTMLElement>("summary") ?? undefined) : asks);
    }
    // Nobody who is at something of it has it go from under them.
    else if (isLeading === isSet) onceFree(() => isAt(leads) || isAt(adds), () => {
      const isSet = isSetBy(stands().is);
      if (isSet !== undefined && isLeading === isSet) places(isSet);
    });
    // Whoever came to set their Aqua up, and has something connected, is at what is left to do: the second step, with the keyboard in its form. So is whoever has just connected something, or finds it connected, with the keyboard nowhere. Nobody who is at something else by then is taken from it.
    const isCome = toCrew && isAny && !isAt(leads) && !isAt(adds);
    if (isAny) toCrew = false;
    if (isSet === false && (isCome || isFreed)) {
      // Folded, the first step's line stays in sight above it.
      second.element.scrollIntoView?.({ block: isCome ? "center" : "nearest" });
      focuses(nameOf(), { preventScroll: true });
    }
    if (isSet) toCrew = false;
  }
  const ordered = () => programs.filter(isAquas).sort((one, other) => Number(other.program === used()) - Number(one.program === used()));
  const latest = turns();
  let last: Promise<void> | undefined;
  /** Reads how all of it is by now, each part by itself: one that cannot be read keeps nobody from another. Resolves once the last reading there is was heard: what came of an earlier one is told to nobody. */
  const reads = (): Promise<void> => (last = hears());
  async function hears(): Promise<void> {
    const isLast = latest();
    const read = <Made>(run: Promise<Made>) => run.then((is) => ({ is }), () => undefined);
    const [list, is, keys] = await Promise.all([read(kernel.call("program.list", {})), read(usedBy(ground).then(async (uses) => ({ is: uses.nobody ? ({ nobody: true } as const) : await keyedAs(ground, uses.brain) }))), read(keysOf(ground))]);
    if (!isLast()) return last;
    if (is) aqua = is.is;
    if (keys) {
      const goes = (held: Parameters<typeof goesThere>[0]) => new Set(SERVICES.filter(({ host }) => goesThere(held, host)));
      has = { own: goes(keys.is.own), lent: goes(keys.is.offered) };
      apart = keys.is.offered.filter((key) => !SERVICES.some(({ host }) => goesThere([key], host)));
      sharers = new Map(SERVICES.flatMap((service) => {
        const by = sharedBy(keys.is.offered, service)?.by;
        return by === undefined ? [] : [[service, by] as const];
      }));
      const { own } = keys.is;
      instead = new Map(SERVICES.flatMap((service) => {
        const all = astray(service, own).map(({ name, hosts }) => `Your key ${quoted(name)} is for ${hosts.join(" and ")}, not ${service.host}.`);
        return all.length > 0 ? [[service, all.join(" ")] as const] : [];
      }));
    }
    keyedBy = new Map();
    unread.textContent = !list || !is ? "How your Aqua is set up couldn’t be read." : keys ? "" : "Your keys couldn’t be read.";
    unknown.hidden = unread.textContent === "";
    if (list) [programs, isListed] = [list.is.programs.programs, true];
    rows();
    shows();
    if (!list) return;
    standings.lists(programs);
    window.sees(programs);
    standings.asks(ordered());
  }
  const unwatched = standings.watch(shows, () => reads());
  const isLeft = comesBack(() => void reads());
  void reads().then(() => void (to === "keys" && toKeys()));
  return {
    leads,
    standOf,
    fresh: () => void (members = []),
    again: reads,
    end() {
      // What is still read is told to nobody.
      latest();
      last = undefined;
      unwatched();
      isLeft();
      window.ends();
    },
  };
}
