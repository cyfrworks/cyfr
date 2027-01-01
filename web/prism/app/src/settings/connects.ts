// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person's Aqua answers by: the programs and the keys there are, each
// with the way to have it, and the choice of one of them. Until that is done
// these are two steps that lead the page of the Aqua, and after that they
// are folded under its crew.

import { button, comesBack, el, focuses } from "../dom.ts";
import type { Brain } from "../gen/crew.ts";
import type { Program } from "../gen/program.ts";
import { type Keyed, astray, goesThere, keyed, keysOf } from "../keyed.ts";
import { type Service, SERVICES, addable, isAquas, need, titleOf } from "../known.ts";
import { type Ground, type Page, fills, inRow, isAt, metadata, onceFree, pill, row, turns } from "../parts.ts";
import { setups } from "../setup.ts";
import { type Act, type AquaStands, type Models, aquaStands, isReady } from "../standing.ts";
import { away, stand } from "../standing-view.ts";
import { standingsOf } from "../standings.ts";
import { quoted } from "../../../shared/src/names.ts";
import { KNOWN, knownOf } from "../../../shared/src/setups.ts";
import { uses } from "./aqua.ts";

/** What an Aqua can be set to now. */
type Connected = { title: string } & ({ program: Program } | { service: Service });
const idOf = (one: Connected) => ("program" in one ? `program ${one.program.program}` : `key ${one.service.reagent}`);

/**
 * Has `page` lead its person to an Aqua that answers: `leads` stands at its head until that is done, and `folded` has the
 * programs and the keys after `crew`, the part for the crew, from then on. `changed` has the crew read again, and `stands` is told whether the Aqua is set up, as soon as that is known and as it becomes another. With `keys`
 * the way to add a key is brought into view. Whoever changes the Aqua elsewhere on the page has all of it read `again`.
 */
export function connects(ground: Ground, page: Page, { crew, changed, stands: tells, keys }: { crew: HTMLElement; changed(): unknown; stands(isSet: boolean | undefined): void; keys: boolean }): { leads: HTMLElement; folded: HTMLElement; again(): unknown; end(): void } {
  const { kernel } = ground;
  const standings = standingsOf(kernel);
  /** What was read last of each. Where one could not be read, what was known of it stands, and nothing where that was nothing. */
  let programs: readonly Program[] = [];
  let isListed = false;
  let aqua: { is: Keyed | undefined } | undefined;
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

  const toKeys = () => {
    folded.open = true;
    services.scrollIntoView?.({ block: "nearest" });
    focuses(services.querySelector("button"));
  };
  /** In its row, or where there is nothing more to do in that or it is folded away, at what there is to do by now. */
  const at = (title: string): HTMLElement | undefined => {
    if (isLeading || folded.open) return inRow(rowsOf, title) ?? (isLeading ? which : undefined);
    return asks.disabled ? (folded.querySelector("summary") ?? undefined) : asks;
  };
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
    const now = JSON.stringify([programs.map(({ program, revision }) => [program, revision]), used(), ...[has.own, has.lent].map((has) => [...has].map(({ title }) => title)), [...instead.values()]]);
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
    }));
    if (was) focuses(inRow(rowsOf, was));
  }

  // ── the second step ────────────────────────────────────────

  const connected = (): Connected[] => [
    ...programs.filter(isAquas).filter((one) => {
      const is = standings.of(one);
      // One that cannot say whether it is signed in is there to choose once it lists a model.
      return isReady(is, one) || (is?.state === "unknown" && standings.listsAny(one));
    }).map((program): Connected => ({ title: titleOf(program, programs), program })),
    ...SERVICES.filter((service) => has.own.has(service) || has.lent.has(service)).map((service): Connected => ({ title: `${service.title} key`, service })),
  ];
  const which = el("select", {});
  const model = el("select", {});
  const named = el("input", { type: "text", autocomplete: "off", autocapitalize: "none", spellcheck: "false" });
  const trouble = el("p", { class: "row-trouble", role: "alert" });
  const saves = button("Save", async () => {
    const one = connected().find((one) => idOf(one) === which.value);
    if (!one) return;
    const asked = "program" in one ? model.value : named.value.trim();
    if ("service" in one && asked === "") return void (trouble.textContent = "Enter which model.");
    const brain: Brain = "program" in one ? { program: { name: one.program.program, ...(asked && { model: asked }) } } : { model: { reagent: one.service.reagent, model: asked } };
    saves.disabled = true;
    const isDone = await page.does(() => uses(ground, brain), undefined, (sentence) => void (trouble.textContent = sentence));
    saves.disabled = false;
    if (isDone === false) trouble.textContent = "Your Aqua was changed elsewhere just now. Press Save again.";
    if (!isDone) return;
    changed();
    await reads();
    page.feedback(`Your Aqua uses ${one.title} from your next message.`);
  }, { class: "primary" });
  const turn = turns();
  let offered = "";
  /** Has there be to choose from what is connected by now, with what was chosen still chosen. */
  function chooses(): void {
    const all = connected();
    const now = JSON.stringify(all.map((one) => [idOf(one), one.title]));
    if (now === offered) return;
    offered = now;
    const chosen = which.value;
    which.replaceChildren(...all.map((one) => el("option", { value: idOf(one) }, one.title)));
    which.value = all.some((one) => idOf(one) === chosen) ? chosen : all[0] ? idOf(all[0]) : "";
    if (which.value !== chosen) models();
  }
  /** Has the model be one that goes with what is chosen: of a program one that it lists, and its own where nobody chooses. */
  function models(): void {
    const isMine = turn();
    const one = connected().find((one) => idOf(one) === which.value);
    const isProgram = one !== undefined && "program" in one;
    [model.hidden, named.hidden] = [!isProgram, isProgram];
    if (!one) return;
    if (!isProgram) return void (named.value = one.service.model);
    const itsOwn = (says = "Its default model") => el("option", { value: "" }, says);
    model.replaceChildren(itsOwn());
    void standings.models(one.program).then((lists: Models | undefined) => {
      if (!isMine() || !lists) return;
      const name = lists.models.find(({ model }) => model === lists.default)?.name;
      const chosen = model.value;
      model.replaceChildren(itsOwn(name && `Its default model, ${name}`), ...lists.models.map(({ model, name }) => el("option", { value: model }, name)));
      model.value = chosen;
    });
  }
  which.addEventListener("change", models);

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
  const first = step(1, "Connect a program or a key", "One is enough.");
  const choice = el("div", { class: "choice" }, el("label", {}, el("span", {}, "Model or program"), which), el("label", {}, el("span", {}, "Model"), model, named), saves);
  const second = step(2, "Choose what your Aqua uses", "You can change it at any time.", choice, trouble);
  const steps = el("ol", { class: "steps", hidden: "" }, first.element, second.element);
  const line = el("span", { class: "quiet" });
  const folded = el("details", { class: "fold", hidden: "" }, el("summary", {}, el("h2", {}, "Programs and keys"), line));
  const nowhere = away(ground, standings, () => standings.again(ordered()));
  /** What could not be read, for as long as that is so. What is known of it stands as it was. */
  const unread = el("p", { class: "trouble" });
  const unknown = el("div", { class: "handed", role: "status", hidden: "" }, unread, el("div", { class: "acts" }, button("Try again", () => reads())));
  const leads = el("div", { class: "parts" }, unknown, nowhere.element, steps);
  /** Whether the page leads to an Aqua that answers, or stands as it does once that is done. */
  let isLeading: boolean | undefined;
  /** Puts what there is where it belongs now. */
  const places = (isSet: boolean) => {
    isLeading = !isSet;
    (isSet ? folded : first.body).append(rowsOf);
    [steps.hidden, folded.hidden] = [isSet, !isSet];
    // What speaks of either finds it in every state of the page.
    for (const [id, now, before] of [["aqua-connect", folded, first.element], ["aqua-crew", crew, second.element]] as const) {
      (isSet ? before : now).removeAttribute("id");
      (isSet ? now : before).setAttribute("id", id);
    }
  };

  /** Has all of it be as it is by now. */
  function shows(): void {
    nowhere.draws();
    for (const draw of draws) draw();
    const { word, tone, isSet, canAsk } = stands();
    tells(isSet);
    if (state.textContent !== word) state.replaceChildren(...(word ? [pill(word, tone)] : []));
    asks.hidden = !isSet;
    asks.disabled = !canAsk;
    if (isSet === undefined) return;
    chooses();
    const all = connected();
    const names = all.map(({ title }) => title);
    line.textContent = names.length > 0 ? `${names.join(", ").replace(/, ([^,]*)$/, " and $1")} connected` : "Nothing here is ready right now.";
    first.draws(names.length > 0 ? "done" : "now");
    second.draws(names.length > 0 ? "now" : "later");
    choice.hidden = names.length === 0;
    if (isLeading === undefined) places(isSet);
    // Nobody who is at something of it has it go from under them.
    else if (isLeading === isSet) onceFree(() => isAt(leads) || isAt(folded), () => {
      const { isSet } = stands();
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
    const [list, is, keys] = await Promise.all([read(kernel.call("program.list", {})), read(keyed(ground)), read(keysOf(ground))]);
    if (!isLast()) return last;
    if (is) aqua = is;
    if (keys) {
      const goes = (held: Parameters<typeof goesThere>[0]) => new Set(SERVICES.filter(({ host }) => goesThere(held, host)));
      has = { own: goes(keys.is.own), lent: goes(keys.is.offered) };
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
    folded,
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
