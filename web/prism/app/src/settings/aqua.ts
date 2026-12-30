// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's crew, and what their Aqua remembers and notes.

import { words } from "../catalog.ts";
import { button, el, sure } from "../dom.ts";
import type { Brain, Whole } from "../gen/crew.ts";
import { type Control, type Field, type Ground, Missing, type Page, type There, facts, part, pill, row, several, when } from "../parts.ts";

/** Where something remembered was learned. */
const REMEMBERED = { person: "you said it", aqua: "your Aqua kept it", turn: "from what your Aqua did", run: "from a run" };

/** What the crew calls the person's Aqua itself, and what every one of them is told. */
const SOUL = "aqua";
const RULES = "rules";
/** What stands in the place of what nobody chose. */
const AS_IT_COMES = "As CYFR comes with it";

const thinksWith = (brain: Brain) => ("model" in brain ? `${brain.model.model}, by ${brain.model.reagent}` : `the program ${brain.program.name}`);
/** The same, with all that was chosen of a program. */
const thinksWhole = (brain: Brain) => {
  if ("model" in brain) return thinksWith(brain);
  const { model, effort, access } = brain.program;
  return [thinksWith(brain), model && `model ${model}`, effort && `effort ${effort}`, access && `access ${access}`].filter(Boolean).join(", ");
};
/** What stands under a name, by the words of the form that changes it. */
const told = ({ name, text, tools, brain, retired }: Whole): [label: string, value: string][] => {
  const { labels } = words("crew.set");
  const said: [string, string] = [labels.text ?? "", text ?? AS_IT_COMES];
  return name === RULES ? [said] : [said, [labels.tools ?? "", tools?.join(", ") ?? AS_IT_COMES], [labels.brain ?? "", brain ? thinksWhole(brain) : AS_IT_COMES], [labels.retired ?? "", retired ? "Yes" : "No"]];
};

/** What comes of a change, as it is said before it is made. */
const COMES = {
  aqua: "Your Aqua goes by this from your next message on. What you leave as CYFR comes with it follows each new release. What you choose stays yours. It thinks with the one you choose, a model or a program, and with the other no more. Another program begins with a model, an effort and an access of its own.",
  rules: "All of your crew go by this from your next message on, beside what each is told. Left as CYFR comes with it, it follows each new release.",
  member: "They go by this from your next message on. They think with the one you choose, a model or a program, and with the other no more. Another program begins with a model, an effort and an access of its own. One who is retired answers no more: your Aqua answers what is said in their threads from then on.",
};

/**
 * A part that is as CYFR comes with it, or its person's own: the choice, and what is theirs. Whoever types makes it
 * theirs, as the choice then says. What it says as it is sent is so, whatever was typed before. Reads as what is
 * theirs, and as null where it is left to the release.
 */
function whose(name: string, label: string, own: string, held: { label: string; long?: true; value: string; isOwn: boolean }): Field {
  const make = (): Control => {
    const choice = el("select", {}, el("option", { value: "release" }, AS_IT_COMES), el("option", { value: "own" }, own));
    const typed = held.long ? el("textarea", { rows: "4" }) : el("input", { type: "text", autocomplete: "off" });
    const clear = () => void ([choice.value, typed.value] = [held.isOwn ? "own" : "release", held.value]);
    clear();
    typed.addEventListener("input", () => void (choice.value = "own"));
    return {
      element: el("div", {}, el("label", {}, el("span", {}, "Whose"), choice), el("label", {}, el("span", {}, held.label), typed)),
      read: () => (choice.value === "own" ? typed.value : null),
      clear,
    };
  };
  return { name, label, make };
}

/** What someone thinks with, field by field. */
const thinking = (release: string, brain?: Brain): Field[] => [
  { name: "thinks", kind: "choice", label: words("crew.set").labels.brain ?? "", options: [["release", release], ["model", "A model"], ["program", "A program of yours"]], value: !brain ? "release" : "model" in brain ? "model" : "program" },
  { name: "reagent", label: "For a model: the reagent that asks it", optional: true, like: "r:local.openai:2.0.3", ...(brain && "model" in brain ? { value: brain.model.reagent } : {}) },
  { name: "model", label: "Which model", optional: true, like: "gpt-5.2", ...(brain ? { value: ("model" in brain ? brain.model.model : brain.program.model) ?? "" } : {}) },
  { name: "program", label: "For a program: its name", optional: true, like: "claude", ...(brain && "program" in brain ? { value: brain.program.name } : {}) },
];
/** What was filled in of a brain. None is what CYFR comes with. What was filled in for another than the one that is chosen is asked about, and never dropped. */
function chosen({ thinks, reagent, model, program }: Record<string, any>, was?: Brain, now = was): { brain?: Brain } {
  const [wasModel, wasProgram] = [was && "model" in was ? was.model : undefined, was && "program" in was ? was.program : undefined];
  if (thinks === "release") {
    if (was === undefined && (reagent || model || program)) throw new Missing("Say whether they think with a model or with a program of yours, or leave out which.");
    return {};
  }
  if (thinks === "model") {
    if (!(reagent && model)) throw new Missing("Say which model it is, and which reagent asks it.");
    if (program && program !== wasProgram?.name) throw new Missing("You named a program, and chose a model. Choose the program, or take its name out.");
    return { brain: { model: { reagent, model } } };
  }
  if (!program) throw new Missing("Say which program of yours it is.");
  if (reagent && reagent !== wasModel?.reagent) throw new Missing("You named a reagent, and chose a program. Choose the model, or take the reagent out.");
  // How hard a program thinks and what it may do go with that program, and no form asks for them: they are as they stand `now`.
  const { effort, access } = (now && "program" in now && now.program.name === program ? now.program : undefined) ?? { effort: undefined, access: undefined };
  // The model that is written there still is that of what was chosen before, and goes with it.
  const its = wasProgram?.name === program || (wasModel ?? wasProgram)?.model !== model ? model : undefined;
  return { brain: { program: { name: program, ...(its ? { model: its } : {}), ...(effort ? { effort } : {}), ...(access ? { access } : {}) } } };
}

export function aqua(ground: Ground, page: Page): void {
  const { kernel } = ground;
  const look = async (name: string): Promise<Whole> => (await kernel.call("crew.inspect", { name })).crew.crew;
  /** Whoever is called `name` now, for the form that would write over them, told apart from `was` where that was opened on them. */
  const there = async (name: string, was?: Whole, looked: (now: Whole) => void = () => {}): Promise<There> => {
    const now = await look(name);
    looked(now);
    const before = new Map(was && told(was));
    const others = told(now).filter(([label, value]) => before.get(label) !== value);
    if (was && now.release.revision !== was.release.revision) others.push(["The words CYFR comes with", now.release.text ?? ""]);
    return {
      revision: now.revision,
      now: {
        says: was ? `${name} was changed elsewhere since you opened this. Nothing was saved, and what you filled in is still here.` : `There is already someone called ${name} in your crew. Nothing was saved, and what you filled in is still here.`,
        shown: [el("p", { class: "quiet" }, others.length > 0 ? `${name} as it is now${was ? ", where that is another" : ""}:` : `${name} reads as it did when you opened this.`), facts(Object.fromEntries(others))],
        send: "Save mine over it",
      },
    };
  };
  const changing = el("div", { class: "setting-detail" });
  /** Everything there is to do with `name`, opened on what it is now. `again` reads what shows it. */
  const change = async (name: string, again: () => unknown) => {
    const one = await page.does(() => look(name), "That could not be read.");
    if (!one) return;
    const { revision, release, brain } = one;
    const isMember = name !== RULES;
    const text = one.text ?? release.text ?? "";
    const tools = (one.tools ?? release.tools ?? []).join(", ");
    const done = () => (changing.replaceChildren(), again());
    /** What it was found to be since, where a form was shown that. */
    let since: Whole | undefined;
    const labels = words("crew.set").labels;
    const form = page.form(
      "crew.set",
      [
        release.text === undefined ? { name: "text", kind: "long", value: text } : whose("text", "What it is told", "My own words", { label: labels.text ?? "", long: true, value: text, isOwn: one.text !== undefined }),
        ...(isMember ? [...thinking(`${AS_IT_COMES}: ${release.brain ? thinksWith(release.brain) : ""}`, brain), whose("tools", "What it may use", "Only these", { label: labels.tools ?? "", value: tools, isOwn: one.tools !== undefined })] : []),
        // The person's Aqua itself stays.
        ...(isMember && name !== SOUL ? [{ name: "retired", kind: "check" as const, value: one.retired }] : []),
      ],
      (filled, over) => {
        const now = over === undefined ? one : (since ?? one);
        return {
          name,
          seen: over ?? revision,
          ...(filled.text === null ? { release: now.release.revision } : { text: filled.text }),
          ...(isMember ? chosen(filled, brain, now.brain) : {}),
          ...(isMember && filled.tools !== null ? { tools: several(filled.tools) } : {}),
          ...(filled.retired ? { retired: true } : {}),
        };
      },
      done,
      `Change ${name}`,
      name === SOUL || name === RULES ? COMES[name] : COMES.member,
      { of: () => name, over: { there: () => there(name, one, (now) => void (since = now)) } },
    );
    form.setAttribute("open", "");
    // What CYFR has for it stands beside what its person chose, with the way back.
    const isChosen = one.text !== undefined || one.tools !== undefined || brain !== undefined;
    /** Has the words that are shown here, and what is `kept` beside them. Where others came since, those are shown and nothing is done. */
    const take = async (kept: { tools?: string[]; brain?: Brain }) => {
      const answer = await page.does(() => kernel.call("crew.set", { name, seen: revision, release: release.revision, ...kept }));
      if (answer && "changed" in answer) {
        await change(name, again);
        page.say(`${name} or the words CYFR comes with changed since you opened this, and nothing was done. This is how both are now.`);
      } else if (answer) done();
    };
    const comes = release.text !== undefined && isChosen && el("section", { class: "ships" },
      ...(one.text === undefined ? [] : [el("h3", {}, one.offered ? "A release has brought new words" : "The words CYFR comes with"), el("pre", {}, release.text)]),
      el("div", { class: "acts" },
        one.text !== undefined && button("Take these words", () => take({ ...(one.tools ? { tools: one.tools } : {}), ...(brain ? { brain } : {}) })),
        (one.tools !== undefined || brain !== undefined) && sure("Put all of it back as CYFR comes with it", () => take({})),
      ),
    );
    changing.replaceChildren(form, ...(comes ? [comes] : []));
  };
  const crew = page.list(
    async (after) => {
      const { crew } = await kernel.call("crew.list", after ? { after } : {});
      return { items: crew.members, next: crew.next };
    },
    ({ name, brain, retired, offered }, again) => row(name, el("span", { class: "setting-meta" }, retired && pill("Retired"), offered && pill("New words", "good"), thinksWith(brain)), button("Change", () => change(name, again))),
    "There is no crew.",
  );
  const rules = page.list(
    async () => ({ items: [await look(RULES)] }),
    ({ offered }, again) => row("What they are all told", offered && pill("New words", "good"), button("Change the rules", () => change(RULES, again))),
    "There are no rules.",
  );
  const add = page.form("crew.set", [{ name: "name", names: true }, { name: "text", kind: "long" }, ...thinking(AS_IT_COMES), { name: "tools", optional: true }], (filled, over = 0) => ({ name: filled.name, seen: over, text: filled.text, ...chosen(filled), ...(filled.tools ? { tools: several(filled.tools) } : {}) }), () => crew.again(), "Add one to your crew", undefined, { of: ({ name }) => name ?? "", over: { there: ({ name }) => there(name) } });
  const notes = page.list(
    async (before) => {
      const { notes } = await kernel.call("note.list", before ? { before } : {});
      return { items: notes.notes, next: notes.next };
    },
    ({ note, body, by, at }, again) => row(body, `${by === "aqua" ? "your Aqua" : "you"}, ${when(at)}`, page.act("note.remove", { note }, again)),
    "No notes have been kept.",
  );
  const about = el("input", { type: "search", placeholder: "Find by what it is about", "aria-label": "Find what is remembered" });
  const memory = page.list(
    async (before) => {
      const asked = about.value.trim();
      if (asked !== "") return { items: (await kernel.call("memory.recall", { about: asked })).recalled.memories };
      const { memories, next } = (await kernel.call("memory.list", before ? { before: Number(before) } : {})).remembered;
      return { items: memories, next: next === undefined ? undefined : String(next) };
    },
    ({ memory: named, text, kind, at, thread }, again) =>
      row(text, [REMEMBERED[kind], when(at), thread && "of a shared thread"].filter(Boolean).join(", "), page.act("memory.forget", { memory: named, ...(thread ? { thread } : {}) }, again)),
    "Your Aqua hasn’t kept any memories here.",
  );
  about.addEventListener("change", () => void memory.again());
  page.add(part("Crew", crew.element, rules.element, changing, add), part("Memory", el("div", { class: "acts" }, about), memory.element), part("Notes", notes.element, page.form("note.add", [{ name: "body", kind: "long" }], ({ body }) => ({ body }), () => notes.again())));
}
