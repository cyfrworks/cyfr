// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person's Aqua answers by: the programs and the keys there are, each
// with the way to have it, and the choice of one of them. Until that is done
// these are two steps that lead the page of the Aqua, and after that they
// are folded under its crew.

import { button, comesBack, el, focuses } from "../dom.ts";
import type { Brain } from "../gen/crew.ts";
import type { Program } from "../gen/program.ts";
import { type Keyed, goesThere, keyed, keysOf } from "../keyed.ts";
import { KNOWN, type Service, SERVICES, knownOf, need } from "../known.ts";
import { type Ground, type Page, fills, inRow, isAt, metadata, onceFree, pill, row, turns } from "../parts.ts";
import { type Opener, type Sets, setsUp } from "../setup.ts";
import { type Models, type Step, addable, away, isAquas, isReady, says, stand, standingsOf, titleOf } from "../standing.ts";
import { uses } from "./aqua.ts";

/** What an Aqua can be set to now. */
type Connected = { title: string } & ({ program: Program } | { service: Service });
const idOf = (one: Connected) => ("program" in one ? `program ${one.program.program}` : `key ${one.service.reagent}`);

/**
 * Has `page` lead its person to an Aqua that answers: `leads` stands at its head until that is done, and `folded` has the
 * programs and the keys after `crew`, the part for the crew, from then on. `changed` has the crew read again, and `stands` is told whether the Aqua is set up, as soon as that is known and as it becomes another. With `keys`
 * the way to add a key is brought into view.
 */
export function connects(ground: Ground, page: Page, { crew, changed, stands: tells, keys }: { crew: HTMLElement; changed(): unknown; stands(isSet: boolean): void; keys: boolean }): { leads: HTMLElement; folded: HTMLElement; end(): void } {
  const { kernel } = ground;
  const standings = standingsOf(kernel);
  let programs: Program[] = [];
  let aqua: Keyed | undefined;
  /** Whether a key of the person's own, or one that is shared with them, goes where each service is asked. */
  let has: { own: Set<Service>; lent: Set<Service> } = { own: new Set(), lent: new Set() };
  /** The programs that cannot say whether they are signed in, and that list a model. */
  const listing = new Set<string>();
  let isRead = false;

  const used = () => (aqua && "program" in aqua ? aqua.program : undefined);
  const usedProgram = () => programs.find(({ program }) => program === used());

  // ── how the Aqua stands ────────────────────────────────────

  /** How the Aqua stands, in a word. It is set up where it names something that is there, whether or not that answers now. */
  const stands = (): { word: string; tone?: Parameters<typeof pill>[1]; isSet: boolean; asks: boolean } => {
    const no = { word: "Not set up", isSet: false, asks: false };
    // What is asked at an address that nobody here knows is its person's own to have set up.
    if (!aqua) return { word: "", isSet: true, asks: true };
    if (!("program" in aqua)) return aqua.fits ? { word: "Ready", tone: "good", isSet: true, asks: true } : no;
    const program = usedProgram();
    if (!program) return no;
    const is = standings.of(program);
    if (!is) return { word: "Not ready", tone: "warn", isSet: true, asks: false };
    const ready = isReady(is, program);
    const { word, tone } = says(is, program);
    return { word: ready ? "Ready" : word, ...(tone && { tone }), isSet: true, asks: ready || is.state === "unknown" };
  };
  const state = el("span", { id: "aqua-ready", role: "status" });
  const asks = button("Ask Aqua", () => ground.go({ page: "thread" }), { class: "primary", hidden: "" });
  page.actions(state, asks);

  // ── the first step ─────────────────────────────────────────

  let window: ReturnType<typeof setsUp> | undefined;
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
  const sets = (of: Sets, begins?: Opener["begins"]) => void (window = setsUp(ground, page, of, { begins, changed: () => (changed(), reads()), keys: toKeys, at }));
  page.added = async (name) => {
    await reads();
    const program = programs.find(({ program }) => program === name);
    if (program) sets({ program, beside: programs }, knownOf(program.command) && "install");
  };
  const does = (program: Program, step: Step): unknown => {
    switch (step) {
      case "install":
      case "update":
        return sets({ program, beside: programs }, "install");
      case "sign_in":
        return sets({ program, beside: programs }, "sign_in");
      case "ask":
        return standings.again(program);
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
    const now = JSON.stringify([programs.map(({ program, revision }) => [program, revision]), used(), ...[has.own, has.lent].map((has) => [...has].map(({ title }) => title))]);
    if (now === drawn) return;
    drawn = now;
    const was = rowsOf.contains(document.activeElement) ? document.activeElement?.closest(".row")?.querySelector("strong")?.textContent : undefined;
    draws = [];
    const missing = new Set(addable(programs));
    const aquas = programs.filter(isAquas);
    const rowOf = (program: Program) => {
      const at = stand(standings, program, () => used() === program.program, (step) => does(program, step));
      draws.push(at.draws);
      const made = row(titleOf(program, programs), metadata(at.state, at.version), at.next);
      made.append(at.why);
      return made;
    };
    there.replaceChildren(
      ...KNOWN.flatMap((known) => (missing.has(known) ? [row(known.title, need(known), button("Set up", () => sets({ known, beside: programs }), { "aria-label": `Set up ${known.title}` }))] : aquas.filter(({ command }) => knownOf(command) === known).map(rowOf))),
      ...aquas.filter(({ command }) => !knownOf(command)).map(rowOf),
    );
    services.replaceChildren(...SERVICES.map((service) => {
      const { title, host } = service;
      const adds = button("Add key", () => fills(page, () => kernel.form("secret_form"), () => reads()), { "aria-label": `Add a key for ${title}` });
      const isThere = has.own.has(service) || has.lent.has(service);
      return row(`${title} key`, metadata(isThere && pill(has.own.has(service) ? "Key added" : "Shared with you", "good"), `An API key for the host ${host}`), !isThere && adds);
    }));
    if (was) focuses(inRow(rowsOf, was));
  }

  // ── the second step ────────────────────────────────────────

  const connected = (): Connected[] => [
    ...programs.filter(isAquas).filter((one) => {
      const is = standings.of(one);
      const state = is?.state === "asking" ? is.was : is?.state;
      return is !== undefined && state !== undefined && (isReady({ state }, one) || (state === "unknown" && listing.has(one.program)));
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
  const nowhere = away(ground, standings, () => standings.asks(ordered(), true));
  const leads = el("div", { class: "parts" }, nowhere.element, steps);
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
    if (!isRead) return;
    const { word, tone, isSet, asks: canAsk } = stands();
    tells(isSet);
    if (state.textContent !== word) state.replaceChildren(...(word ? [pill(word, tone)] : []));
    asks.hidden = !isSet;
    asks.disabled = !canAsk;
    chooses();
    const all = connected();
    const names = all.map(({ title }) => title);
    line.textContent = names.length > 0 ? `${names.join(", ").replace(/, ([^,]*)$/, " and $1")} connected` : "Nothing here is ready right now.";
    first.draws(names.length > 0 ? "done" : "now");
    second.draws(names.length > 0 ? "now" : "later");
    choice.hidden = names.length === 0;
    // One that cannot say whether it is signed in is there to choose once it lists a model.
    for (const program of programs.filter(isAquas)) {
      if (standings.of(program)?.state !== "unknown" || knownOf(program.command)?.isFree || listing.has(program.program)) continue;
      void standings.models(program).then((lists) => {
        if (!lists || listing.has(program.program)) return;
        listing.add(program.program);
        shows();
      });
    }
    if (isLeading === undefined) places(isSet);
    // Nobody who is at something of it has it go from under them.
    else if (isLeading === isSet) onceFree(() => isAt(leads) || isAt(folded), () => {
      const { isSet } = stands();
      if (isLeading === isSet) places(isSet);
    });
  }
  const ordered = () => programs.filter(isAquas).sort((one, other) => Number(other.program === used()) - Number(one.program === used()));
  const latest = turns();
  let last: Promise<void> | undefined;
  /**
   * Reads how all of it is by now, and says where that could not be read. `quietly` leaves what the page says as it is:
   * nobody asked. Resolves once the last reading there is was heard: what came of an earlier one is told to nobody.
   */
  const reads = (quietly = false): Promise<void> => (last = hears(quietly));
  async function hears(quietly: boolean): Promise<void> {
    const isLast = latest();
    // What cannot be read of the keys keeps nobody from a program.
    const all = () => Promise.all([kernel.call("program.list", {}), keyed(ground).catch(() => undefined), keysOf(ground).catch(() => undefined)]);
    const found = await (quietly ? all().catch(() => undefined) : page.reads(all, "How your Aqua is set up couldn’t be read."));
    if (!isLast()) return last;
    // Where it is not known, what was chosen is said as it was.
    if (!found && !isRead) tells(true);
    if (!found) return;
    const [list, is, keys] = found;
    [programs, aqua, isRead] = [list.programs.programs, is, true];
    const goes = (held: Parameters<typeof goesThere>[0]) => new Set(SERVICES.filter(({ host }) => goesThere(held, host)));
    has = { own: goes(keys?.own ?? []), lent: goes(keys?.offered ?? []) };
    window?.sees(programs);
    rows();
    shows();
    standings.asks(ordered());
  }
  const unwatched = standings.watch(shows);
  const isLeft = comesBack(() => void reads(true));
  void reads().then(() => void (keys && toKeys()));
  return {
    leads,
    folded,
    end() {
      unwatched();
      isLeft();
      window?.closes();
    },
  };
}
