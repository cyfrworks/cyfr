// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person's Aqua answers by: the programs and the keys there are, each
// with the way to have it, and the choice of one of them. Until that is done
// these are two steps that lead the page of the Aqua. After that the choice
// stays at its head, with how what is in use stands, what is next about it,
// and the ways to the pages of the programs and the credentials.

import { button, comesBack, el, focuses } from "../dom.ts";
import type { Brain } from "../gen/crew.ts";
import type { Program } from "../gen/program.ts";
import type { Offered } from "../gen/share.ts";
import { type Keyed, astray, goesThere, keyedAs, keysOf, usedBy } from "../keyed.ts";
import { type Service, SERVICES, addable, isAquas, need, titleOf } from "../known.ts";
import { type Ground, type Page, fills, inRow, isAt, metadata, onceFree, part, pill, row, turns } from "../parts.ts";
import { setups } from "../setup.ts";
import { type Act, type AquaStands, aquaStands, isReady, isSet as isSetBy, mayAnswer } from "../standing.ts";
import { away, stand } from "../standing-view.ts";
import { standingsOf } from "../standings.ts";
import { quoted } from "../../../shared/src/names.ts";
import { KNOWN, knownOf } from "../../../shared/src/setups.ts";
import { uses } from "./aqua.ts";
import { type Offer, type Offering, chooser } from "./chooser.ts";

/** How a key is used that is shared for an address of its own. */
const ELSEWHERE = "To use it, set its address in the defaults of r:local.openai under Entries.";

/**
 * Has `page` lead its person to an Aqua that answers, and keep the choice of what that uses: `leads` stands at its head,
 * as two steps until something answers and as the one choice from then on. `crew` is the part for the crew. `changed` has
 * the crew read again, and `stands` is told whether the Aqua is set up, as soon as that is known and as it becomes another.
 * With `keys` the way to a key is brought into view. Whoever changes the Aqua elsewhere on the page has all of it read
 * `again`. It says in `offers` what there is to choose from, for every other of the crew too.
 */
export function connects(ground: Ground, page: Page, { crew, offers, changed, stands: tells, keys }: { crew: HTMLElement; offers: Offering; changed(): unknown; stands(isSet: boolean | undefined): void; keys: boolean }): { leads: HTMLElement; again(): unknown; end(): void } {
  const { kernel, people } = ground;
  const standings = standingsOf(kernel);
  /** What was read last of each. Where one could not be read, what was known of it stands, and nothing where that was nothing. */
  let programs: readonly Program[] = [];
  let isListed = false;
  let aqua: { is: Keyed | undefined; brain?: Brain | undefined; release?: Brain | undefined } | undefined;
  /** The keys that are shared with the person and go to none of the services. */
  let apart: Offered[] = [];
  /** Whether a key of the person's own, or one that is shared with them, goes where each service is asked. */
  let has: { own: Set<Service>; lent: Set<Service> } = { own: new Set(), lent: new Set() };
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

  /** Where a key is added: in its row while the page leads, and on the page of the credentials from then on. */
  const toKeys = () => {
    const to = isLeading ? services.querySelector("button") : toCredentials;
    to?.scrollIntoView?.({ block: "nearest" });
    focuses(to);
  };
  /** In its row, or where there is nothing more to do in that, at what there is to do by now: asking the Aqua once it may answer, or the choice. */
  const at = (title: string): HTMLElement | undefined => inRow(isLeading ? rowsOf : inUse, title) ?? (isLeading || asks.disabled ? choice.first : asks);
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
    there.replaceChildren(
      ...KNOWN.flatMap((known) => (missing.has(known) ? [row(known.title, need(known), button("Set up", () => window.sets({ known, beside: programs }), { "aria-label": `Set up ${known.title}` }))] : aquas.filter(({ command }) => knownOf(command) === known).map(rowOf))),
      ...aquas.filter(({ command }) => !knownOf(command)).map(rowOf),
    );
    services.replaceChildren(...SERVICES.map((service) => {
      const { title, host } = service;
      const adds = button("Add key", () => fills(page, () => kernel.form("secret_form"), () => reads()), { "aria-label": `Add a key for ${title}` });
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
    ...programs.filter(isAquas).filter((one) => {
      const is = standings.of(one);
      // One that cannot say whether it is signed in is there to choose once it lists a model.
      return isReady(is, one) || (is?.state === "unknown" && standings.listsAny(one));
    }).map((program): Offer => ({ title: titleOf(program, programs), program })),
    ...SERVICES.filter((service) => has.own.has(service) || has.lent.has(service)).map((service): Offer => ({ title: `${service.title} key`, service })),
  ];
  offers.has({ connected, programs: () => programs, models: (program) => standings.models(program) });
  const choice = chooser(ground, offers, { leads: true });
  const trouble = el("p", { class: "row-trouble", role: "alert" });
  const saves = button("Save", async () => {
    trouble.textContent = choice.wants() ?? "";
    if (trouble.textContent !== "") return;
    const [brain, title] = [choice.read(), choice.title()];
    saves.disabled = true;
    const isDone = await page.does(() => uses(ground, brain ?? undefined), undefined, (sentence) => void (trouble.textContent = sentence));
    saves.disabled = false;
    if (isDone === false) trouble.textContent = "Your Aqua was changed elsewhere just now. Press Save again.";
    if (!isDone) return;
    changed();
    await reads();
    page.feedback(`Your Aqua uses ${title} from your next message.`);
  }, { class: "primary" });
  choice.element.append(saves);
  const choosing = el("div", { class: "choosing" }, choice.element, trouble);

  // ── how what is in use stands ──────────────────────────────

  const inUse = el("div", { class: "rows" });
  let [usedNow, drawsUse]: [string, () => void] = ["", () => {}];
  /** Has there be a row of what the Aqua uses, with how it stands and the one thing that is next about it. */
  function stood(): void {
    const is = aqua?.is;
    const program = programs.find(({ program }) => program === used());
    const service = is && "asked" in is ? SERVICES.find(({ host }) => host === is.asked) : undefined;
    const now = JSON.stringify([program && [program.program, program.revision], service?.title, service && has.own.has(service)]);
    if (now === usedNow) return drawsUse();
    usedNow = now;
    drawsUse = () => {};
    if (program) {
      const stands = stand(standings, program, () => true, (act) => does(program, act));
      drawsUse = stands.draws;
      const made = row(titleOf(program, programs), metadata(stands.state, stands.version), stands.next);
      made.append(stands.why);
      return inUse.replaceChildren(made);
    }
    inUse.replaceChildren(...(service ? [row(`${service.title} key`, metadata(pill(has.own.has(service) ? "Key added" : "Shared with you", "good"), `An API key for the host ${service.host}`))] : []));
  }
  const toCredentials = button("Open Credentials", () => ground.go({ page: "settings", section: "credentials" }));
  const ways = el("div", { class: "acts" }, button("Open Programs", () => ground.go({ page: "settings", section: "programs" })), toCredentials);
  const set = part("What your Aqua uses");
  set.append(inUse, ways);
  set.hidden = true;

  // ── the two of them ────────────────────────────────────────

  const step = (nth: number, title: string, about: string, ...parts: HTMLElement[]) => {
    const mark = el("span", { class: "step-mark", "aria-hidden": "true" }, String(nth));
    const body = el("div", { class: "step-body" }, el("div", { class: "step-head" }, el("h2", {}, title), el("span", { class: "quiet" }, about)), ...parts);
    const element = el("li", { class: "step" }, mark, body);
    return { element, body, draws(is: "done" | "now" | "later") {
      element.setAttribute("data-stands", is);
      mark.textContent = is === "done" ? "✓" : String(nth);
    } };
  };
  const rowsOf = el("div", { class: "connects" }, there, services);
  const first = step(1, "Connect a program or a key", "One is enough.", rowsOf);
  const second = step(2, "Choose what your Aqua uses", "You can change it at any time.");
  const steps = el("ol", { class: "steps", hidden: "" }, first.element, second.element);
  const nowhere = away(ground, standings, () => standings.again(ordered()));
  /** What could not be read, for as long as that is so. What is known of it stands as it was. */
  const unread = el("p", { class: "trouble" });
  const unknown = el("div", { class: "handed", role: "status", hidden: "" }, unread, el("div", { class: "acts" }, button("Try again", () => reads())));
  const leads = el("div", { class: "parts" }, unknown, nowhere.element, steps, set);
  /** Whether the page leads to an Aqua that answers, or stands as it does once that is done. */
  let isLeading: boolean | undefined;
  /** Puts what there is where it belongs now: the choice in the second step, or at the head of what the Aqua uses. */
  const places = (isSet: boolean) => {
    isLeading = !isSet;
    if (isSet) set.insertBefore(choosing, inUse);
    else second.body.append(choosing);
    [steps.hidden, set.hidden] = [isSet, !isSet];
    // What speaks of either finds it in every state of the page.
    for (const [id, now, before] of [["aqua-connect", set, first.element], ["aqua-crew", crew, second.element]] as const) {
      (isSet ? before : now).removeAttribute("id");
      (isSet ? now : before).setAttribute("id", id);
    }
  };

  /** Has all of it be as it is by now. */
  function shows(): void {
    nowhere.draws();
    for (const draw of draws) draw();
    const { is, word, tone } = stands();
    const isSet = isSetBy(is);
    tells(isSet);
    if (state.textContent !== word) state.replaceChildren(...(word ? [pill(word, tone)] : []));
    asks.hidden = !isSet;
    asks.disabled = !mayAnswer(is);
    if (isSet === undefined) return;
    choice.of(aqua?.brain, aqua?.release, !isSet);
    offers.tells();
    stood();
    const isAny = connected().length > 0;
    first.draws(isAny ? "done" : "now");
    second.draws(isAny ? "now" : "later");
    if (isLeading === undefined) places(isSet);
    // Nobody who is at something of it has it go from under them.
    else if (isLeading === isSet) onceFree(() => isAt(leads), () => {
      const isSet = isSetBy(stands().is);
      if (isSet !== undefined && isLeading === isSet) places(isSet);
    });
  }
  const ordered = () => programs.filter(isAquas).sort((one, other) => Number(other.program === used()) - Number(one.program === used()));
  const latest = turns();
  let last: Promise<void> | undefined;
  /** Reads how all of it is by now, each part by itself: one that cannot be read keeps nobody from another. Resolves once the last reading there is was heard: what came of an earlier one is told to nobody. */
  const reads = (): Promise<void> => (last = hears());
  async function hears(): Promise<void> {
    const isLast = latest();
    const read = <Made>(run: Promise<Made>) => run.then((is) => ({ is }), () => undefined);
    const [list, is, keys] = await Promise.all([read(kernel.call("program.list", {})), read(usedBy(ground).then(async (uses) => ({ ...uses, is: await keyedAs(ground, uses.brain ?? uses.release) }))), read(keysOf(ground))]);
    if (!isLast()) return last;
    if (is) aqua = is.is;
    if (keys) {
      const goes = (held: Parameters<typeof goesThere>[0]) => new Set(SERVICES.filter(({ host }) => goesThere(held, host)));
      has = { own: goes(keys.is.own), lent: goes(keys.is.offered) };
      apart = keys.is.offered.filter((key) => !SERVICES.some(({ host }) => goesThere([key], host)));
      const { own } = keys.is;
      instead = new Map(SERVICES.flatMap((service) => {
        const all = astray(service, own).map(({ name, hosts }) => `Your key ${quoted(name)} is for ${hosts.join(" and ")}, not ${service.host}.`);
        return all.length > 0 ? [[service, all.join(" ")] as const] : [];
      }));
    }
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
  void reads().then(() => void (keys && toKeys()));
  return {
    leads,
    again: reads,
    end() {
      // What is still read is told to nobody.
      latest();
      last = undefined;
      unwatched();
      isLeft();
      choice.end();
      window.ends();
    },
  };
}
