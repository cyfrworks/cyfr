// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's crew, and what their Aqua remembers and notes.

import { button, el } from "../dom.ts";
import type { Brain } from "../gen/crew.ts";
import { type Field, type Ground, Missing, type Page, part, pill, row, several, when } from "../parts.ts";

/** Where something remembered was learned. */
const REMEMBERED = { person: "you said it", aqua: "your Aqua kept it", turn: "from what your Aqua did", run: "from a run" };

/** What stands in the place of what nobody chose for one who is added. */
const NOBODYS = "As CYFR comes with it";
/** What becomes of the rest once someone is made to think with something else. */
const LETS_GO = "They think with the one you choose here, and with the other no more. Another program begins with a model, an effort and an access of its own.";

/** What someone thinks with, field by field: a model or a program, and never both. */
const thinking = (brain?: Brain): Field[] => [
  { name: "thinks", kind: "choice", label: "Thinks with", options: [...(brain ? [] : [["", NOBODYS] as [string, string]]), ["model", "A model"], ["program", "A program of yours"]], value: brain ? ("model" in brain ? "model" : "program") : "", optional: true },
  { name: "reagent", label: "For a model: the reagent that asks it", optional: true, like: "r:local.openai:2.0.3", ...(brain && "model" in brain ? { value: brain.model.reagent } : {}) },
  { name: "model", label: "Which model", optional: true, ...(brain ? { value: ("model" in brain ? brain.model.model : brain.program.model) ?? "" } : {}) },
  { name: "program", label: "For a program: its name", optional: true, like: "claude", ...(brain && "program" in brain ? { value: brain.program.name } : {}) },
];
/** What was filled in of that, unless it is what is there: nobody chooses it by changing something else. What was filled in for the one that is not chosen is asked about, and never dropped. */
function chosen({ thinks, reagent, model, program }: Record<string, any>, is?: Brain): { brain?: Brain } {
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
  // How hard a program thinks and what it may do go with that program, and no form asks for them.
  const same = wasProgram?.name === program ? wasProgram : undefined;
  const { effort, access } = same ?? { effort: undefined, access: undefined };
  // The model that is written there still is that of what was chosen before, and goes with it.
  const its = same || (wasModel ?? wasProgram)?.model !== model ? model : undefined;
  return same && same.model === its ? {} : { brain: { program: { name: program, ...(its ? { model: its } : {}), ...(effort ? { effort } : {}), ...(access ? { access } : {}) } } };
}

export function aqua(ground: Ground, page: Page): void {
  const { kernel } = ground;
  const changing = el("div", { class: "setting-detail" });
  const crew = page.list(
    async (after) => {
      const { crew } = await kernel.call("crew.list", after ? { after } : {});
      return { items: crew.members, next: crew.next };
    },
    (member, again) => {
      const { name, brain, retired, revision, text, tools } = member;
      const thinks = "model" in brain ? `${brain.model.model}, by ${brain.model.reagent}` : `the program ${brain.program.name}`;
      /** What was typed of tools, unless it is what they are: a member who has the ones everyone begins with keeps those as they come to be. */
      const changed = (typed: string[]) => (typed.join() === tools.join() ? {} : { tools: typed });
      const change = () => {
        const form = page.form(
          "crew.set",
          [{ name: "text", kind: "long", value: text }, { name: "tools", optional: true, value: tools.join(", ") }, ...thinking(brain), { name: "retired", kind: "check", value: retired }],
          (filled) => ({ name, seen: revision, text: filled.text, ...changed(several(filled.tools ?? "")), ...chosen(filled, brain), retired: filled.retired }),
          (answer) => (page.say("changed" in answer ? "It was changed elsewhere since. Look again." : ""), changing.replaceChildren(), again()),
          `Change ${name}`,
          LETS_GO,
        );
        form.setAttribute("open", "");
        changing.replaceChildren(form);
      };
      return row(name, el("span", { class: "setting-meta" }, retired && pill("Retired"), thinks), button("Change", change));
    },
    "There is no crew.",
  );
  const add = page.form("crew.set", [{ name: "name" }, { name: "text", kind: "long" }, { name: "tools", optional: true }, ...thinking()], (filled) => ({ name: filled.name, text: filled.text, ...(filled.tools ? { tools: several(filled.tools) } : {}), ...chosen(filled) }), () => crew.again(), "Add one to your crew");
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
