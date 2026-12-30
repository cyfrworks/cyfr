// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's crew, and what their Aqua remembers and notes.

import { button, el } from "../dom.ts";
import type { Brain } from "../gen/crew.ts";
import { type Field, type Ground, type Page, part, pill, row, several, when } from "../parts.ts";

/** Where something remembered was learned. */
const REMEMBERED = { person: "you said it", aqua: "your Aqua kept it", turn: "from what your Aqua did", run: "from a run" };

/** What someone thinks with, field by field. */
const thinking = (brain?: Brain): Field[] => [
  { name: "reagent", label: "Thinks with a model, by", optional: true, like: "r:local.openai:2.0.3", ...(brain && "model" in brain ? { value: brain.model.reagent } : {}) },
  { name: "model", label: "Which model", optional: true, ...(brain && "model" in brain ? { value: brain.model.model } : {}) },
  { name: "program", label: "Or with a program of yours", optional: true, ...(brain && "program" in brain ? { value: brain.program.name } : {}) },
];
/** What was filled in of that, unless it is what is there: nobody chooses it by changing something else. */
function chosen({ reagent, model, program }: Record<string, any>, is?: Brain): { brain?: Brain } {
  if (program) return is && "program" in is && is.program.name === program ? {} : { brain: { program: { name: program } } };
  if (!(reagent && model)) return {};
  return is && "model" in is && is.model.reagent === reagent && is.model.model === model ? {} : { brain: { model: { reagent, model } } };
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
