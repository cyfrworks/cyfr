// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's crew, and what their Aqua remembers and notes.

import { words } from "../catalog.ts";
import { button, el } from "../dom.ts";
import type { Member } from "../gen/crew.ts";
import { Choices, type Ground, Missing, type Page, type There, facts, part, pill, row, several, when } from "../parts.ts";
import { programChoices } from "../programs.ts";
import { reagentChoices } from "../starting.ts";

/** Where something remembered was learned. */
const REMEMBERED = { person: "you said it", aqua: "your Aqua kept it", turn: "from what your Aqua did", run: "from a run" };

const thinksWith = ({ brain }: Member) => ("model" in brain ? `${brain.model.model}, by ${brain.model.reagent}` : `the program ${brain.program.name}`);
/** What a member is, by the words of the form that changes them. */
const told = (member: Member): [label: string, value: string][] => {
  const { labels } = words("crew.set");
  return [[labels.text ?? "", member.text], [labels.tools ?? "", member.tools.join(", ")], [labels.brain ?? "", thinksWith(member)], [labels.retired ?? "", member.retired ? "Yes" : "No"]];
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
  const changing = el("div", { class: "setting-detail" });
  const crew = page.list(
    async (after) => {
      const { crew } = await kernel.call("crew.list", after ? { after } : {});
      return { items: crew.members, next: crew.next };
    },
    (member, again) => {
      const { name, retired, revision, text, tools } = member;
      /** What was typed of tools, unless it is what they are: a member who has the ones everyone begins with keeps those as they come to be. */
      const changed = (typed: string[]) => (typed.join() === tools.join() ? {} : { tools: typed });
      const change = () => {
        const form = page.form(
          "crew.set",
          [{ name: "text", kind: "long", value: text }, { name: "tools", optional: true, value: tools.join(", ") }, { name: "retired", kind: "check", value: retired }],
          (filled, over = revision) => ({ name, seen: over, text: filled.text, ...changed(several(filled.tools ?? "")), retired: filled.retired }),
          () => (changing.replaceChildren(), again()),
          `Change ${name}`,
          undefined,
          { of: () => name, over: { there: () => there(name, member) } },
        );
        form.setAttribute("open", "");
        changing.replaceChildren(form);
      };
      return row(name, el("span", { class: "setting-meta" }, retired && pill("Retired"), thinksWith(member)), button("Change", change));
    },
    "There is no crew.",
  );
  const models = new Choices("You use no reagent. Choose a version of one under Entries first.");
  const programs = new Choices("You added no program that thinks");
  void models.offer(reagentChoices(ground));
  void programs.offer(programChoices(ground, "brain"));
  const add = page.form("crew.set", [{ name: "name", names: true }, { name: "text", kind: "long" }, { name: "tools", optional: true }, { name: "reagent", label: "Thinks with a model, by", optional: true, kind: "pick", choices: models }, { name: "model", label: "Which model", optional: true, about: "By the name its provider has for it, as the reagent asks for it." }, { name: "program", label: "Or with a program of yours", optional: true, kind: "pick", choices: programs }], ({ name, text, tools, reagent, model, program }, over = 0) => {
    if (!program && !!reagent !== !!model) throw new Missing(reagent ? "Which model it thinks with is missing." : "Which reagent the model is of is missing.");
    return { name, seen: over, text, ...(tools ? { tools: several(tools) } : {}), ...(program ? { brain: { program: { name: program } } } : reagent && model ? { brain: { model: { reagent, model } } } : {}) };
  }, () => crew.again(), "Add one to your crew", undefined, { of: ({ name }) => name ?? "", over: { there: ({ name }) => there(name) } });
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
