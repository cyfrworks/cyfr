// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's crew, and what their Aqua remembers and notes.

import { words } from "../catalog.ts";
import { button, el } from "../dom.ts";
import type { Brain, Member } from "../gen/crew.ts";
import { Choices, type Field, type Ground, Missing, type Page, type There, facts, part, pill, row, when } from "../parts.ts";
import { programChoices } from "../programs.ts";
import { reagentChoices } from "../starting.ts";
import { byWords } from "../../../shared/src/lists.ts";

/** Where something remembered was learned. */
const REMEMBERED = { person: "you said it", aqua: "your Aqua kept it", turn: "from what your Aqua did", run: "from a run" };

/** What stands in the place of what nobody chose for one who is added. */
const NOBODYS = "As CYFR comes with it";
/** What becomes of the rest once someone is made to think with something else. */
const LETS_GO = "They think with the one you choose here, and with the other no more. Another program begins with a model, an effort and an access of its own.";

/** What someone thinks with, field by field: a model or a program, and never both. Either is chosen `from` what there is, or typed where one version of a reagent may be named. */
const thinking = (brain?: Brain, from?: { reagents: Choices; programs: Choices }): Field[] => [
  { name: "thinks", kind: "choice", label: "Thinks with", options: [...(brain ? [] : [["", NOBODYS] as [string, string]]), ["model", "A model"], ["program", "A program of yours"]], value: brain ? ("model" in brain ? "model" : "program") : "", optional: true },
  { name: "reagent", label: "For a model: the reagent that asks it", optional: true, ...(from ? { kind: "pick", choices: from.reagents } : { like: "r:local.openai" }), ...(brain && "model" in brain ? { value: brain.model.reagent } : {}) },
  { name: "model", label: "Which model", optional: true, ...(brain ? { value: ("model" in brain ? brain.model.model : brain.program.model) ?? "" } : {}) },
  { name: "program", label: "For a program: its name", optional: true, ...(from ? { kind: "pick", choices: from.programs } : { like: "claude" }), ...(brain && "program" in brain ? { value: brain.program.name } : {}) },
];
/** What was filled in of that, unless it is what is there: nobody chooses it by changing something else. What was filled in for the one that is not chosen is asked about, and never dropped. */
function chosen({ thinks, reagent, model, program }: Record<string, any>, is?: Brain, now = is): { brain?: Brain } {
  if (!thinks) {
    if (reagent || model || program) throw new Missing("Say whether they think with a model or with a program of yours.");
    return {};
  }
  const [wasModel, wasProgram] = [is && "model" in is ? is.model : undefined, is && "program" in is ? is.program : undefined];
  if (thinks === "model") {
    if (!(reagent && model)) throw new Missing("Say which model it is, and which reagent asks it.");
    if (program && program !== wasProgram?.name) throw new Missing("You named a program, and chose a model. Choose the program, or take its name out.");
    return wasModel?.reagent === reagent && wasModel?.model === model ? {} : { brain: { model: { reagent, model } } };
  }
  if (!program) throw new Missing("Say which program of yours it is.");
  if (reagent && reagent !== wasModel?.reagent) throw new Missing("You named a reagent, and chose a program. Choose the model, or take the reagent out.");
  // How hard a program thinks and what it may do go with that program, and no form asks for them: they are as they stand `now`.
  const same = wasProgram?.name === program ? wasProgram : undefined;
  const { effort, access } = (now && "program" in now && now.program.name === program ? now.program : undefined) ?? { effort: undefined, access: undefined };
  // The model that is written there still is that of what was chosen before, and goes with it.
  const its = same || (wasModel ?? wasProgram)?.model !== model ? model : undefined;
  return same && same.model === its ? {} : { brain: { program: { name: program, ...(its ? { model: its } : {}), ...(effort ? { effort } : {}), ...(access ? { access } : {}) } } };
}
const thinksWith = (brain: Brain) => ("model" in brain ? `${brain.model.model}, by ${brain.model.reagent}` : `the program ${brain.program.name}`);
/** The same, with all that was chosen of a program. */
const thinksWhole = (brain: Brain) => {
  if ("model" in brain) return thinksWith(brain);
  const { model, effort, access } = brain.program;
  return [thinksWith(brain), model && `model ${model}`, effort && `effort ${effort}`, access && `access ${access}`].filter(Boolean).join(", ");
};
/** What a member is, by the words of the form that changes them. */
const told = (member: Member): [label: string, value: string][] => {
  const { labels } = words("crew.set");
  return [[labels.text ?? "", member.text], [labels.tools ?? "", member.tools.join(", ")], [labels.brain ?? "", thinksWhole(member.brain)], [labels.retired ?? "", member.retired ? "Yes" : "No"]];
};

export function aqua(ground: Ground, page: Page): void {
  const { kernel } = ground;
  /** Whoever is called `name` now, for the form that would write over them, told apart from `was` where that was opened on them. */
  const there = async (name: string, was?: Member): Promise<There> => {
    for (let after: string | undefined, more = true; more; more = after !== undefined) {
      const { crew } = await kernel.call("crew.list", after ? { after } : {});
      const now = crew.members.find((member) => member.name === name);
      if (now) {
        const before = new Map(was && told(was));
        const others = told(now).filter(([label, value]) => before.get(label) !== value);
        return {
          revision: now.revision,
          is: now,
          now: {
            says: was ? `${name} was changed elsewhere since you opened this. Nothing was saved, and what you filled in is still here.` : `There is already someone called ${name} in your crew. Nothing was saved, and what you filled in is still here.`,
            shown: [el("p", { class: "quiet" }, others.length > 0 ? `${name} as they are now${was ? ", where that is another" : ""}:` : `${name} reads as they did when you opened this.`), facts(Object.fromEntries(others))],
            send: "Save mine over it",
          },
        };
      }
      after = crew.next;
    }
    throw new Error("not in the crew");
  };
  /** Says of a member who names one version of a reagent that a later one is here, and what to change to go by the one in use, whichever that comes to be. Their choice stays until its person changes it. */
  const later = ({ name, brain }: Member): Node => {
    const at = el("p", { class: "quiet", hidden: "" });
    const [kind, named, version] = "model" in brain ? brain.model.reagent.split(":") : [];
    if (version === undefined) return at;
    const reagent = `${kind}:${named}`;
    void kernel.call("entry.inspect", { entry: reagent }).then((answer) => {
      if (!("entry" in answer)) return;
      const { active, versions } = answer.entry;
      // The latest is first, and one that is here no more is told of when it is asked.
      if (versions.findIndex((it) => it.version === version) < 1) return;
      const goes = active === undefined ? "" : ` To have them go by the version in use (${active}), press Change and take the version out of the reagent: ${reagent}.`;
      at.textContent = `${name} thinks by version ${version} of ${reagent}, and by no other. Version ${versions[0]?.version} is here.${goes}`;
      at.hidden = false;
    }, () => {});
    return at;
  };
  const changing = el("div", { class: "setting-detail" });
  const crew = page.list(
    async (after) => {
      const { crew } = await kernel.call("crew.list", after ? { after } : {});
      return { items: crew.members, next: crew.next };
    },
    (member, again) => {
      const { name, brain, retired, revision, text, tools } = member;
      /** What was typed of tools, unless it is what they are: a member who has the ones everyone begins with keeps those as they come to be. */
      const changed = (typed: string[]) => (typed.join() === tools.join() ? {} : { tools: typed });
      const change = () => {
        const form = page.form(
          "crew.set",
          [{ name: "text", kind: "long", value: text }, { name: "tools", optional: true, value: tools.join(", ") }, ...thinking(brain), { name: "retired", kind: "check", value: retired }],
          (filled, over = revision, now: Member = member) => ({ name, seen: over, text: filled.text, ...changed(byWords.read(filled.tools ?? "")), ...chosen(filled, brain, now.brain), retired: filled.retired }),
          () => (changing.replaceChildren(), again()),
          `Change ${name}`,
          LETS_GO,
          { of: () => name, over: { there: () => there(name, member) } },
        );
        form.setAttribute("open", "");
        changing.replaceChildren(form);
      };
      return row(name, el("span", { class: "setting-meta" }, retired && pill("Retired"), thinksWith(brain)), button("Change", change), later(member));
    },
    "There is no crew.",
  );
  const reagents = new Choices("You use no reagent. Choose a version of one under Entries first.");
  const programs = new Choices("You added no program that thinks");
  void reagents.offer(reagentChoices(ground));
  void programs.offer(programChoices(ground, "brain"));
  const add = page.form("crew.set", [{ name: "name", names: true }, { name: "text", kind: "long" }, { name: "tools", optional: true }, ...thinking(undefined, { reagents, programs })], (filled, over = 0) => ({ name: filled.name, seen: over, text: filled.text, ...(filled.tools ? { tools: byWords.read(filled.tools) } : {}), ...chosen(filled) }), () => crew.again(), "Add one to your crew", undefined, { of: ({ name }) => name ?? "", over: { there: ({ name }) => there(name) } });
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
  page.add(part("Crew", crew.element, changing, add), part("Memory", el("div", { class: "acts" }, about), memory.element), part("Notes", notes.element, page.form("note.add", [{ name: "body", kind: "long" }], ({ body }) => ({ body }), () => notes.again())));
}
