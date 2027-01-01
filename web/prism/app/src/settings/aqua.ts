// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's crew, and what their Aqua remembers and notes.

import { words } from "../catalog.ts";
import { button, el, focuses, sure } from "../dom.ts";
import { face, wears } from "../faces.ts";
import type { Brain, Member, Whole } from "../gen/crew.ts";
import { Choices, type Control, type Field, type Ground, Missing, type Page, type There, facts, part, pill, row, untilCancelled, when } from "../parts.ts";
import { programChoices } from "../programs.ts";
import { titleOf } from "../known.ts";
import { reagentAt } from "../starting.ts";
import { byWords } from "../../../shared/src/lists.ts";
import { connects } from "./connects.ts";
import { wardrobe } from "./wardrobe.ts";

/** Where something remembered was learned. */
const REMEMBERED = { person: "you said it", aqua: "your Aqua kept it", turn: "from what your Aqua did", run: "from a run" };

/** What the crew calls the person's Aqua itself, and what every one of them is told. */
export const SOUL = "aqua";
const RULES = "rules";
/** What one of the crew is called, as a sentence begins and in the midst of one: the person's Aqua itself is theirs by no name. */
const who = (name: string): string => (name === SOUL ? "Your Aqua" : name);
const whom = (name: string): string => (name === SOUL ? "your Aqua" : name);
/** What stands in the place of what nobody chose. */
const AS_IT_COMES = "CYFR’s default";

const thinksWith = (brain: Brain, titles?: Map<string, string>) => ("model" in brain ? `${brain.model.model}, through ${brain.model.reagent}` : (titles?.get(brain.program.name) ?? `the program ${brain.program.name}`));
/** A program's own word for an effort or an access, as one would say it: the programs name theirs, and CYFR keeps no list of them. */
const plain = (word: string) => (word === "xhigh" ? "extra high" : word.replaceAll(/[-_]/g, " "));
/** The same, with all that was chosen of a program. */
const thinksWhole = (brain: Brain) => {
  if ("model" in brain) return thinksWith(brain);
  const { model, effort, access } = brain.program;
  return [thinksWith(brain), model && `model ${model}`, effort && `effort ${plain(effort)}`, access && `access ${plain(access)}`].filter(Boolean).join(", ");
};
/** What stands under a name, by the words of the form that changes it. */
const told = ({ name, text, tools, brain, retired }: Whole): [label: string, value: string][] => {
  const { labels } = words("crew.set");
  const said: [string, string] = [labels.text ?? "", text ?? AS_IT_COMES];
  return name === RULES ? [said] : [said, [labels.tools ?? "", tools?.join(", ") ?? AS_IT_COMES], [labels.brain ?? "", brain ? thinksWhole(brain) : AS_IT_COMES], [labels.retired ?? "", retired ? "Yes" : "No"]];
};

/** How a service of its person's own is asked, by the one reagent that asks as it does. */
const ELSEWHERE = "To use another service that works like OpenAI, set its address in the defaults of r:local.openai under Entries, and add a key for it under Credentials.";

/** What comes of a change, as it is said before it is made. */
const COMES = {
  aqua: "This applies from your next message. What you leave as CYFR’s default follows each new release. Another program starts with its own model, effort and access.",
  rules: "Your whole crew goes by this from your next message. Left as CYFR’s default, it follows each new release.",
  member: "This applies from your next message. Someone who is retired finishes what they are doing and starts nothing new: your Aqua answers in their threads from then on. Another program starts with its own model, effort and access.",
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
      element: el("div", {}, el("label", {}, el("span", {}, "Use"), choice), el("label", {}, el("span", {}, held.label), typed)),
      read: () => (choice.value === "own" ? typed.value : null),
      clear,
    };
  };
  return { name, label, make };
}

/** What someone thinks with, field by field. The reagent and the program are chosen from what there is. `named` is told that its person wrote which model. */
const thinking = (ground: Ground, release: string, brain?: Brain, named?: () => void): Field[] => {
  const programs = new Choices("You have no program for this yet");
  void programs.offer(() => programChoices(ground, "brain"));
  return [
    { name: "thinks", kind: "choice", label: words("crew.set").labels.brain ?? "", options: [["release", release], ["model", "A model"], ["program", "A program of yours"]], value: !brain ? "release" : "model" in brain ? "model" : "program" },
    { name: "reagent", label: "For a model: its reagent", optional: true, about: ELSEWHERE, make: reagentAt(ground, brain && "model" in brain ? brain.model.reagent : undefined) },
    { name: "model", label: "Which model", optional: true, like: "gpt-5.2", ...(named && { wrote: named }), ...(brain ? { value: ("model" in brain ? brain.model.model : brain.program.model) ?? "" } : {}) },
    { name: "program", label: "For a program: its name", optional: true, kind: "pick", choices: programs, ...(brain && "program" in brain ? { value: brain.program.name } : {}) },
  ];
};
/** What was filled in of a brain, and whether its person wrote which model, or left the one that stood there. None is what CYFR comes with. What was filled in for another than the one that is chosen is asked about, and never dropped. */
function chosen({ thinks, reagent, model, program }: Record<string, any>, isWritten = true, was?: Brain, now = was): { brain?: Brain } {
  const [wasModel, wasProgram] = [was && "model" in was ? was.model : undefined, was && "program" in was ? was.program : undefined];
  if (thinks === "release") {
    if (was === undefined && (reagent || model || program)) throw new Missing("Choose a model or a program of yours, or clear the fields below.");
    return {};
  }
  if (thinks === "model") {
    if (!(reagent && model)) throw new Missing("Enter the model and choose its reagent.");
    if (program && program !== wasProgram?.name) throw new Missing("You named a program but chose a model. Choose the program, or clear its name.");
    return { brain: { model: { reagent, model } } };
  }
  if (!program) throw new Missing("Choose the program.");
  if (reagent && reagent !== wasModel?.reagent) throw new Missing("You named a reagent but chose a program. Choose the model, or clear the reagent.");
  // How hard a program thinks and what it may do go with that program, and no form asks for them: they are as they stand `now`.
  const { effort, access } = (now && "program" in now && now.program.name === program ? now.program : undefined) ?? { effort: undefined, access: undefined };
  // The model that stands there still, and that nobody wrote, is that of what was chosen before, and goes with it.
  const its = wasProgram?.name === program || isWritten ? model : undefined;
  return { brain: { program: { name: program, ...(its ? { model: its } : {}), ...(effort ? { effort } : {}), ...(access ? { access } : {}) } } };
}

export function aqua(ground: Ground, page: Page, _viewer?: unknown, keys = false): () => void {
  const { kernel } = ground;
  const look = async (name: string): Promise<Whole> => (await kernel.call("crew.inspect", { name })).crew.crew;
  /** Whoever is called `name` now, for the form that would write over them, told apart from `was` where that was opened on them. */
  const there = async (name: string, was?: Whole): Promise<There> => {
    const now = await look(name);
    const before = new Map(was && told(was));
    const others = told(now).filter(([label, value]) => before.get(label) !== value);
    if (was && now.release.revision !== was.release.revision) others.push(["CYFR’s default words", now.release.text ?? ""]);
    return {
      revision: now.revision,
      is: now,
      now: {
        says: was ? `${who(name)} was changed elsewhere since you opened this. Nothing was saved, and what you filled in is still here.` : `There is already someone called ${name} in your crew. Nothing was saved, and what you filled in is still here.`,
        shown: [el("p", { class: "quiet" }, others.length > 0 ? `${who(name)} as it is now${was ? ", what differs" : ""}:` : `${who(name)} is as it was when you opened this.`), facts(Object.fromEntries(others))],
        send: "Save mine over it",
      },
    };
  };
  const changing = el("div", { class: "setting-detail" });
  /** Which was asked for last: one that is read later than that opens nothing. */
  let opening = 0;
  /** Everything there is to do with `name`, opened on what it is now. `again` reads what shows it. */
  const change = async (name: string, again: () => unknown) => {
    const mine = ++opening;
    const from = document.activeElement;
    const one = await page.does(() => look(name), "That couldn’t be read.");
    if (!one || mine !== opening) return;
    const { revision, release, brain } = one;
    const { labels } = words("crew.set");
    const isMember = name !== RULES;
    const text = one.text ?? release.text ?? "";
    const tools = (one.tools ?? release.tools ?? []).join(", ");
    /** What was asked for here is through. Another may be open in its place by now, with what was typed in it. */
    const done = () => {
      if (editor.isConnected) changing.replaceChildren();
      again();
    };
    /** Its person wrote which model, if only the same one again. */
    let isModelWritten = false;
    const form = page.form(
      "crew.set",
      [
        release.text === undefined ? { name: "text", kind: "long", value: text } : whose("text", labels.text ?? "", "My own words", { label: labels.text ?? "", long: true, value: text, isOwn: one.text !== undefined }),
        ...(isMember ? [...thinking(ground, `${AS_IT_COMES}: ${release.brain ? thinksWith(release.brain) : ""}`, brain, () => void (isModelWritten = true)), whose("tools", "What it may use", "Only these", { label: labels.tools ?? "", value: tools, isOwn: one.tools !== undefined })] : []),
        // The person's Aqua itself stays.
        ...(isMember && name !== SOUL ? [{ name: "retired", kind: "check" as const, value: one.retired }] : []),
      ],
      // What its person left as they found it is as it is `now`, which they were shown, and what they changed is as they have it.
      (filled, over = revision, now: Whole = one) => {
        const typed = isMember && filled.tools !== null ? byWords.read(filled.tools) : undefined;
        const words = filled.text === (one.text ?? null) ? now.text : (filled.text ?? undefined);
        const uses = typed?.join() === one.tools?.join() ? now.tools : typed;
        const chose = isMember ? chosen(filled, isModelWritten, brain).brain : undefined;
        const isLeft = (chose && thinksWhole(chose)) === (brain && thinksWhole(brain));
        const thinks = isLeft ? now.brain : chosen(filled, isModelWritten, brain, now.brain).brain;
        const retired = (filled.retired ?? false) === one.retired ? now.retired : filled.retired;
        return {
          name,
          seen: over,
          ...(words === undefined ? { release: now.release.revision } : { text: words }),
          ...(thinks ? { brain: thinks } : {}),
          ...(uses ? { tools: uses } : {}),
          ...(retired ? { retired } : {}),
          // Its face is chosen elsewhere on this page, and stays.
          ...(now.avatar ? { avatar: now.avatar } : {}),
        };
      },
      done,
      `Change ${whom(name)}`,
      name === SOUL || name === RULES ? COMES[name] : COMES.member,
      { of: () => name, over: { there: () => there(name, one) } },
    );
    form.setAttribute("open", "");
    const beside = el("div", {});
    const editor = el("div", {}, form, beside);
    /** Whether anything was filled in since it was opened: nobody but its person drops that. */
    let isDraft = false;
    for (const typed of ["input", "change"]) form.addEventListener(typed, () => void (isDraft = true));
    /** What every button beside the form does. The editor holds still until `run` says whether it was done. That closes it, but where something is filled in: that stays, to be saved over what is there now. */
    const does = async (run: () => Promise<boolean>) => {
      editor.inert = true;
      const isDone = await run();
      if (isDone && !(isDraft && editor.isConnected)) return done();
      if (isDone) {
        again();
        // Another may be open in its place by then.
        if ((await shows()) && editor.isConnected) page.feedback(`Done. What you filled in for ${whom(name)} is still here and not saved.`);
      }
      editor.inert = false;
    };
    /** What CYFR has for it, beside what its person chose as `now` has it, with the way back. */
    const ships = ({ revision, release, text, tools, brain, offered, avatar }: Whole): Node[] => {
      if (release.text === undefined || (text === undefined && tools === undefined && brain === undefined)) return [];
      /** Has the words that are shown here, and what is `kept` beside them. Where others came since, those are shown in their place and nothing is done. */
      const take = (kept: { tools?: string[]; brain?: Brain }) =>
        does(async () => {
          const answer = await page.does(() => kernel.call("crew.set", { name, seen: revision, release: release.revision, ...kept, ...(avatar ? { avatar } : {}) }));
          if (answer && !("changed" in answer)) return true;
          if (answer && (await shows())) page.say(`${who(name)} or CYFR’s default words changed in the meantime, so nothing was done.`);
          return false;
        });
      const theirs = [text !== undefined && "what you wrote", tools && "the tools you chose", brain && "your choice of model or program"].filter((one) => !!one).join(", ").replace(/, ([^,]*)$/, " and $1");
      return [
        el("section", { class: "ships" },
          ...(text === undefined ? [] : [el("h3", {}, offered ? "A new release has new words" : "CYFR’s default words"), el("pre", {}, release.text)]),
          el("div", { class: "acts" },
            text !== undefined && sure("Use CYFR’s default instructions", () => take({ ...(tools ? { tools } : {}), ...(brain ? { brain } : {}) }), { comes: "You lose what you wrote." }),
            (tools !== undefined || brain !== undefined) && sure("Reset all to CYFR’s default", () => take({}), { comes: `You lose ${theirs}.` }),
          ),
        ),
      ];
    };
    /** Shows that as it is by now, and says whether it could be read. */
    const shows = async (): Promise<boolean> => {
      const now = await page.does(() => look(name), "What it is now couldn’t be read.");
      if (now) beside.replaceChildren(...ships(now));
      return now !== undefined;
    };
    beside.replaceChildren(...ships(one));
    changing.replaceChildren(editor);
    untilCancelled(form, from, () => changing.replaceChildren());
  };
  /** What `brain` names one version of a reagent by, where a later one is here: the latest, and as what it `goes` by the one in use, where that is a later one too. */
  const newer = async (brain: Brain | undefined) => {
    const [kind, named, version] = brain && "model" in brain ? brain.model.reagent.split(":") : [];
    if (!brain || !("model" in brain) || version === undefined) return undefined;
    const reagent = `${kind}:${named}`;
    const answer = await kernel.call("entry.inspect", { entry: reagent });
    if (!("entry" in answer)) return undefined;
    // The latest is first. One that is here no more is told of when it is asked.
    const { active, versions } = answer.entry;
    const at = (which: string) => versions.findIndex((it) => it.version === which);
    const [own, used] = [at(version), versions.find((it) => it.version === active)];
    if (own < 1) return undefined;
    return { reagent, version, latest: versions[0]?.version, active, goes: used && at(used.version) < own ? { brain: { model: { ...brain.model, reagent } }, in_use: used.digest } : undefined };
  };
  /** Says of a member who names one version of a reagent that a later one is here, and has them go by the one in use, whichever that comes to be, once their person was shown what changes. */
  const later = ({ name, brain }: Member, again: () => unknown): Node => {
    const at = el("div", { class: "row-below", hidden: "" });
    /** Whether they are as their row says. If not, all of it is read again. */
    const isSame = (one: Whole) => one.brain !== undefined && thinksWhole(one.brain) === thinksWhole(brain);
    const draws = async () => {
      const of = await newer(brain);
      at.hidden = of === undefined;
      if (!of) return void at.replaceChildren();
      const use: HTMLButtonElement | undefined = of.goes && button("Use the version in use", () => use && shows(use));
      at.replaceChildren(
        el("p", { class: "quiet" }, `${who(name)} is set to version ${of.version} of ${of.reagent}. Version ${of.latest} is here.${use ? "" : " Choose it under Entries first."}`),
        ...(use ? [el("div", { class: "acts" }, use)] : []),
      );
      return use;
    };
    /** Which look is the last: an older one shows nothing. */
    let looks = 0;
    /** Shows what would change of them, as they and the reagent are now. */
    const shows = async (pressed: HTMLButtonElement) => {
      const mine = ++looks;
      // Some browsers give a button that is pressed no focus, and so could not tell that its person went elsewhere.
      focuses(pressed);
      const found = await page.does(async () => {
        const one = await look(name);
        return { one, of: isSame(one) ? await newer(one.brain) : undefined };
      }, "What would change couldn’t be read, so nothing was done.");
      if (!found || mine !== looks) return;
      const { one, of } = found;
      if (!of?.goes) {
        page.say(`${who(name)} was changed in the meantime, so nothing was done.`);
        return again();
      }
      const isThere = document.activeElement === pressed;
      const { goes, active } = of;
      const { revision, release, text, tools, retired, avatar } = one;
      /** What is shown is sent once, and never after it was left. */
      let isOpen = true;
      const does = async () => {
        if (!isOpen) return;
        isOpen = false;
        // The rest is as its person chose it, and what nobody chose is left out.
        const answer = await page.does(() =>
          kernel.call("crew.set", { name, seen: revision, ...(text === undefined ? { release: release.revision } : { text }), ...(tools ? { tools } : {}), ...(retired ? { retired } : {}), ...(avatar ? { avatar } : {}), ...goes }),
        );
        if (!answer) return void (isOpen = true);
        if ("changed" in answer) page.say(`${who(name)} or the version in use changed in the meantime, so nothing was done.`);
        else page.feedback(`${who(name)} follows the version in use from your next message.`);
        again();
      };
      const leaves = async () => {
        if (!isOpen) return;
        isOpen = false;
        at.replaceChildren(el("p", { class: "quiet", role: "status" }, "Nothing was changed."));
        const now = await page.does(() => look(name), "The model or program they use now couldn’t be read.");
        if (!now) return;
        if (!isSame(now)) return again();
        const use = await draws().catch(() => undefined);
        // What was pressed is gone. Whoever went elsewhere since stays there.
        if (document.activeElement === document.body) focuses(use);
      };
      const [now, then] = [thinksWith(brain), `${thinksWith(goes.brain)}, at the version in use: ${active} now, and whichever you choose later`];
      // The one that changes nothing is first at hand: a key that is held presses again.
      const leave = button("Leave it", leaves);
      at.replaceChildren(
        el("div", { role: "group", "aria-label": `What changes for ${whom(name)}. Now: ${now}. Then: ${then}.` },
          facts({ "Now": now, "Then": then }),
          el("p", { class: "quiet" }, "Everything else stays as it is."),
          el("div", { class: "acts" }, button("Use it", does), leave),
        ),
      );
      if (isThere) focuses(leave);
    };
    void draws().catch(() => {});
    return at;
  };
  /** Opens the wardrobe of `name` in their own `row`, which is drawn anew once its person is done: the faces elsewhere on the page change as they choose. */
  const dress = async (name: string, again: () => unknown, row: HTMLElement) => {
    const made = await wardrobe(ground, page, name, async () => {
      await again();
      // The keyboard is back where the wardrobe was opened from, in the row as it is drawn anew.
      focuses([...crew.element.querySelectorAll("button")].find((one) => one.getAttribute("aria-label") === `Change the avatar of ${name}`));
    });
    if (!made || !row.isConnected) return;
    row.replaceChildren(made);
    row.classList.add("dressing");
    // Not at what saves a face: at the first of what there is to change, which changes nothing by itself.
    focuses(made.querySelector(".wardrobe-things button"));
  };
  /** Whether the person's Aqua has anything to answer by, once that is known: until it has, what CYFR would ask by itself stands for nothing. */
  let isSet: boolean | undefined;
  let shows = () => {};
  /** What their makers call the programs there are, by the names they have here. */
  let titles = new Map<string, string>();
  const crew = page.list(
    async (after) => {
      const [{ crew }, programs] = await Promise.all([kernel.call("crew.list", after ? { after } : {}), kernel.call("program.list", {}).catch(() => undefined)]);
      titles = new Map(programs?.programs.programs.map((one, _, all) => [one.program, titleOf(one, all)]));
      return { items: crew.members, next: crew.next };
    },
    (member, again) => {
      const { name, brain, retired, offered, avatar } = member;
      // The list is what the home says each of them wears.
      if (name !== SOUL) wears(name, avatar);
      const says = el("div", {}, thinksWith(brain, titles));
      if (name === SOUL) {
        shows = () => void says.replaceChildren(...(isSet === undefined ? [] : isSet ? [thinksWith(brain, titles)] : [pill("Not set up")]));
        shows();
      }
      // What the Aqua uses is shown elsewhere on the page too.
      const anew = name === SOUL ? () => (void connected.again(), again()) : again;
      const made = row(who(name), el("div", { class: "setting-meta" }, retired && pill("Retired"), offered && pill("New words", "good"), says), name !== SOUL && button("Change avatar", () => dress(name, again, made), { "aria-label": `Change the avatar of ${name}` }), button("Change", () => change(name, anew)));
      made.prepend(face(name, { large: true, retired }));
      made.append(later(member, anew));
      return made;
    },
    "There is no crew.",
  );
  const rules = page.list(
    async () => ({ items: [await look(RULES)] }),
    ({ text, offered }, again) => row("Rules for the whole crew", el("div", { class: "setting-meta" }, offered && pill("New words", "good"), text === undefined ? AS_IT_COMES : "Your own words"), button("Change the rules", () => change(RULES, again))),
    "There are no rules.",
  );
  const add = page.form("crew.set", [{ name: "name", names: true }, { name: "text", kind: "long" }, ...thinking(ground, AS_IT_COMES), { name: "tools", optional: true }], (filled, over = 0) => ({ name: filled.name, seen: over, text: filled.text, ...chosen(filled), ...(filled.tools ? { tools: byWords.read(filled.tools) } : {}) }), () => crew.again(), "Add a crew member", undefined, { of: ({ name }) => name ?? "", over: { there: ({ name }) => there(name) } });
  const notes = page.list(
    async (before) => {
      const { notes } = await kernel.call("note.list", before ? { before } : {});
      return { items: notes.notes, next: notes.next };
    },
    ({ note, by, at }, again, called) => row(called, `${by === "aqua" ? "your Aqua" : "you"}, ${when(at)}`, page.act("note.remove", { note }, again)),
    "No notes yet.",
    ({ note, body }) => [note, body],
  );
  const about = el("input", { type: "search", placeholder: "Search memories", "aria-label": "Search memories" });
  /** What is looked for in what the list shows. */
  let asked = "";
  const memory = page.list(
    async (before) => {
      asked = about.value.trim();
      if (asked !== "") return { items: (await kernel.call("memory.recall", { about: asked })).recalled.memories };
      const { memories, next } = (await kernel.call("memory.list", before ? { before: Number(before) } : {})).remembered;
      return { items: memories, next: next === undefined ? undefined : String(next) };
    },
    ({ memory: named, kind, at, thread }, again, called) =>
      row(called, [REMEMBERED[kind], when(at), thread && "from a shared thread"].filter(Boolean).join(", "), page.act("memory.forget", { memory: named, ...(thread ? { thread } : {}) }, again, "Delete")),
    () => (asked === "" ? "Your Aqua hasn’t kept any memories here." : "No memories match that."),
    ({ memory, text }) => [memory, text],
  );
  about.addEventListener("change", () => void memory.again());
  const members = part("Crew", crew.element, rules.element, changing, add);
  const connected = connects(ground, page, { crew: members, changed: () => crew.again(), stands: (now) => void (now !== isSet && ((isSet = now), shows())), keys });
  page.also(() => connected.again());
  page.add(connected.leads, members, connected.folded, part("Memory", el("div", { class: "acts" }, about), memory.element), part("Notes", notes.element, page.form("note.add", [{ name: "body", kind: "long" }], ({ body }) => ({ body }), () => notes.again())));
  return connected.end;
}

/** Has the person's Aqua use `brain`, with all else of it as it is. Resolves to whether it does: it may have been changed by somebody else just then. */
export async function uses({ kernel }: Pick<Ground, "kernel">, brain: Brain): Promise<boolean> {
  const { revision, release, text, tools, avatar } = (await kernel.call("crew.inspect", { name: SOUL })).crew.crew;
  const answer = await kernel.call("crew.set", { name: SOUL, seen: revision, ...(text === undefined ? { release: release.revision } : { text }), ...(tools ? { tools } : {}), ...(avatar ? { avatar } : {}), brain });
  return "set" in answer;
}
