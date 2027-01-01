// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The one choice of what one of the crew uses to answer: a program that is
// ready, a service that a key goes to, a reagent of their person's own, or
// what CYFR comes with. A person's Aqua has it on its own page, where it
// stays, and every other of the crew in their form. What is in use is always
// among what is offered, whether or not it answers now.

import { el } from "../dom.ts";
import type { Brain } from "../gen/crew.ts";
import type { Program } from "../gen/program.ts";
import { type Service, SERVICES, calledOf } from "../known.ts";
import type { Control, Ground } from "../parts.ts";
import type { Models } from "../standing.ts";
import { reagentAt } from "../starting.ts";

/** What stands in the place of what nobody chose. */
export const AS_IT_COMES = "CYFR’s default";

/** What `brain` is, in words: a model and the reagent that asks it, or a program by what `titles` has its maker call it. */
export const thinksWith = (brain: Brain, titles?: Map<string, string>) => ("model" in brain ? `${brain.model.model}, through ${brain.model.reagent}` : (titles?.get(brain.program.name) ?? `the program ${brain.program.name}`));

/** What one of the crew can be set to now. */
export type Offer = { title: string } & ({ program: Program } | { service: Service });
/** What a page knows of what there is to choose. */
export interface Offers {
  /** What is connected by now: each program that answers, and each service that a key goes to. */
  connected(): readonly Offer[];
  /** Every program there is: one that is in use is called by that, also where it does not answer. */
  programs(): readonly Program[];
  /** The models that `program` lists. */
  models(program: Program): Promise<Models | undefined>;
  /** Tells of each change of what there is. Returns what ends the telling. */
  watch(hears: () => void): () => void;
}

/** What a page has to choose from, for every choice on it. */
export interface Offering extends Offers {
  /** What there is, as whoever reads it has it from here on. Before that there is nothing. */
  has(source: Pick<Offers, "connected" | "programs" | "models">): void;
  /** What there is became another. */
  tells(): void;
}
export function offering(): Offering {
  let source: Pick<Offers, "connected" | "programs" | "models"> | undefined;
  const hearers = new Set<() => void>();
  return {
    connected: () => source?.connected() ?? [],
    programs: () => source?.programs() ?? [],
    models: async (program) => source?.models(program),
    watch(hears) {
      hearers.add(hears);
      return () => void hearers.delete(hears);
    },
    has: (from) => void (source = from),
    tells() {
      for (const hears of [...hearers]) hears();
    },
  };
}

/** What is chosen, by what it is told apart by. */
const [OWN, RELEASE] = ["own", "release"];
const idOf = (one: Offer) => ("program" in one ? `program ${one.program.program}` : `key ${one.service.reagent}`);
const serviceOf = (reagent: string) => SERVICES.find((service) => service.reagent === reagent);
const idOfBrain = (brain: Brain | undefined) => (!brain ? RELEASE : "program" in brain ? `program ${brain.program.name}` : serviceOf(brain.model.reagent) ? `key ${brain.model.reagent}` : OWN);
const sameAs = (one: Brain | undefined, other: Brain | undefined) => JSON.stringify(one ?? null) === JSON.stringify(other ?? null);

export interface Chooser extends Control {
  /** What is chosen, or nothing for what CYFR comes with. It is what `wants` says nothing of. */
  read(): Brain | null;
  /** What is still to be filled in of what is chosen. */
  wants(): string | undefined;
  /** What is chosen is called, in a sentence. */
  title(): string;
  /** Has what is in use be `brain`, or what the `release` has where that is nothing, and says whether it `leads` still. What its person chose meanwhile stays while that is the same as before. */
  of(brain: Brain | undefined, release: Brain | undefined, leads?: boolean): void;
  /** The first thing of it that takes the keyboard. */
  first: HTMLElement;
  end(): void;
}

/**
 * The choice of what one of the crew uses, which is `brain` now, and what their `release` has where that is nothing. It
 * `leads` where nothing answers for them yet: then the first thing that is connected is chosen. `label` is what its first
 * choice is called.
 */
export function chooser(ground: Ground, offers: Offers, is: { brain?: Brain | undefined; release?: Brain | undefined; leads?: boolean; label?: string }): Chooser {
  let { brain: base, release } = is;
  let leads = is.leads ?? false;
  const which = el("select", {});
  const model = el("select", {});
  const named = el("input", { type: "text", autocomplete: "off", autocapitalize: "none", spellcheck: "false" });
  const reagentOf = el("div", { class: "choice-reagent", hidden: "" });
  const models = el("label", {}, el("span", {}, "Model"), model, named);
  const element = el("div", { class: "choice" }, el("label", {}, el("span", {}, is.label ?? "Model or program"), which), reagentOf, models);
  /** The reagent of their person's own, once that is chosen. */
  let reagent: Control | undefined;
  /** Whether their person chose anything since what is in use was shown. */
  let isTouched = false;
  /** What there is to choose, as it was drawn. */
  let offered = "";
  /** Counts what the models are listed for: a list that comes late is of what is chosen no more. */
  let listing = 0;

  const programOf = (id: string) => offers.programs().find(({ program }) => `program ${program}` === id);
  /** What there is to choose from: what is connected, what is in use, a reagent of one's own, and what CYFR comes with. */
  const choices = (): [id: string, title: string][] => {
    const all = offers.connected();
    const used = idOfBrain(base);
    const isOffered = all.some((one) => idOf(one) === used);
    // The programs in the order the page has them, and the one in use among them where it is there.
    const there = offers.programs().flatMap(({ program }): [string, string][] => {
      const id = `program ${program}`;
      const offer = all.find((one) => idOf(one) === id);
      return offer ? [[id, offer.title]] : id === used ? [[id, calledOf(program, offers.programs())]] : [];
    });
    const gone: [string, string][] = base && "program" in base && !there.some(([id]) => id === used) ? [[used, calledOf(base.program.name, offers.programs())]] : [];
    const keys = SERVICES.flatMap((service): [string, string][] => {
      const id = `key ${service.reagent}`;
      return all.some((one) => idOf(one) === id) || (id === used && !isOffered) ? [[id, `${service.title} key`]] : [];
    });
    return [...there, ...gone, ...keys, [OWN, "A reagent of your own"], [RELEASE, release ? `${AS_IT_COMES}: ${thinksWith(release)}` : AS_IT_COMES]];
  };
  /** Has the fields be those of what is chosen, filled in as what is in use says where that is the same thing. */
  function fills(): void {
    const mine = ++listing;
    const id = which.value;
    const program = programOf(id);
    const isProgram = id.startsWith("program ");
    [model.hidden, named.hidden, models.hidden, reagentOf.hidden] = [!isProgram, isProgram, id === RELEASE, id !== OWN];
    const same = idOfBrain(base) === id ? base : undefined;
    // A reagent of their own begins as the one that asks the model in use, with that model.
    const asked = id === OWN && base && "model" in base ? base.model : same && "model" in same ? same.model : undefined;
    if (id === OWN && !reagent) {
      reagent = reagentAt(ground, asked?.reagent)();
      reagentOf.replaceChildren(reagent.element);
    }
    if (!isProgram) return void (named.value = asked?.model ?? serviceOf(id.slice("key ".length))?.model ?? "");
    const itsOwn = (says = "Its default model") => el("option", { value: "" }, says);
    const chosen = same && "program" in same ? (same.program.model ?? "") : "";
    // The one that is in use is there before the program lists any.
    model.replaceChildren(itsOwn(), ...(chosen ? [el("option", { value: chosen }, chosen)] : []));
    model.value = chosen;
    if (!program) return;
    void offers.models(program).then((lists) => {
      if (mine !== listing || !lists) return;
      const name = lists.models.find(({ model }) => model === lists.default)?.name;
      const now = model.value;
      const isListed = now === "" || lists.models.some(({ model }) => model === now);
      model.replaceChildren(itsOwn(name && `Its default model, ${name}`), ...lists.models.map(({ model, name }) => el("option", { value: model }, name)), ...(isListed ? [] : [el("option", { value: now }, now)]));
      model.value = now;
    }, () => undefined);
  }
  /** Has there be to choose from what there is by now, with what was chosen still chosen. */
  function draws(): void {
    const all = choices();
    const now = JSON.stringify(all);
    if (now === offered) return;
    offered = now;
    const chosen = which.value;
    which.replaceChildren(...all.map(([id, title]) => el("option", { value: id }, title)));
    // Where nothing answers yet, the first thing that is connected is what its person came for.
    const first = leads && !isTouched ? offers.connected()[0] : undefined;
    const wanted = first ? idOf(first) : chosen || idOfBrain(base);
    which.value = all.some(([id]) => id === wanted) ? wanted : idOfBrain(base);
    if (which.value !== chosen) fills();
  }
  which.addEventListener("change", () => {
    isTouched = true;
    fills();
  });
  for (const part of [model, named]) part.addEventListener("input", () => void (isTouched = true));
  const unwatched = offers.watch(draws);
  draws();

  const chosen = (): { brain: Brain | null } | { wants: string } => {
    const id = which.value;
    if (id === RELEASE) return { brain: null };
    const asked = named.value.trim();
    if (id.startsWith("program ")) {
      const name = id.slice("program ".length);
      // How hard a program thinks and what it may do go with that program, and are chosen where it is asked: they stay with it.
      const { effort, access } = base && "program" in base && base.program.name === name ? base.program : { effort: undefined, access: undefined };
      return { brain: { program: { name, ...(model.value && { model: model.value }), ...(effort && { effort }), ...(access && { access }) } } };
    }
    if (id !== OWN) return asked === "" ? { wants: "Enter which model." } : { brain: { model: { reagent: id.slice("key ".length), model: asked } } };
    // What the reagent says of itself comes first: one that cannot be asked so is not sent.
    const [wanted, its] = [reagent?.wants?.(), reagent?.read()];
    if (wanted !== undefined || typeof its !== "string" || its === "") return { wants: wanted ?? "Choose its reagent." };
    return asked === "" ? { wants: "Enter which model." } : { brain: { model: { reagent: its, model: asked } } };
  };
  return {
    element,
    first: which,
    read() {
      const is = chosen();
      return "brain" in is ? is.brain : null;
    },
    wants() {
      const is = chosen();
      return "wants" in is ? is.wants : undefined;
    },
    title() {
      const is = chosen();
      // A reagent of their own is called by what it asks, and what CYFR comes with by that alone.
      if (which.value === RELEASE) return AS_IT_COMES;
      if (which.value === OWN && "brain" in is && is.brain) return thinksWith(is.brain);
      return choices().find(([id]) => id === which.value)?.[1] ?? "";
    },
    of(brain, from, still = false) {
      const isSame = sameAs(brain, base) && sameAs(from, release) && still === leads;
      [base, release, leads] = [brain, from, still];
      if (isSame) return draws();
      [isTouched, offered, reagent] = [false, "", undefined];
      which.value = "";
      draws();
    },
    clear() {
      [isTouched, offered, reagent] = [false, "", undefined];
      which.value = "";
      draws();
    },
    end: unwatched,
  };
}
