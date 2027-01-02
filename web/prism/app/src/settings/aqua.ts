// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's crew, and what their Aqua remembers and notes.

import { words } from "../catalog.ts";
import { aquaMark, button, el, focuses, sure } from "../dom.ts";
import { crewed, dressed, face, wears } from "../faces.ts";
import { aquaFace } from "../../../shared/src/aqua.ts";
import type { Aqua, Brain, Member, Whole } from "../gen/crew.ts";
import type { Program } from "../gen/program.ts";
import { type Control, type Field, type Ground, type Page, type There, facts, isBegun, part, pill, row, unleft, untilCancelled, when } from "../parts.ts";
import { Refused } from "../kernel.ts";
import { titleOf } from "../known.ts";
import { SERVICES } from "../../../shared/src/services.ts";
import { byWords } from "../../../shared/src/lists.ts";
import { type Chooser, type Offers, chooser, offering, thinksWith } from "./chooser.ts";
import { connects } from "./connects.ts";
import { wardrobe } from "./wardrobe.ts";

/** Where something remembered was learned. */
const REMEMBERED = { person: "you said it", aqua: "your Aqua kept it", turn: "from what your Aqua did", run: "from a run" };

/** What the crew calls the person's Aqua itself, and what every one of them is told. */
export const SOUL = "aqua";
const RULES = "rules";
/** The most letters one of the crew is known by (`crew.yaml`). */
const NAME_MOST = 64;
/** What somebody new of the crew is known by, who is called `title`: its letters and digits, and a number after them where one of `taken` is known so, cut so that both fit. Nobody is shown it. */
export function nameFor(title: string, taken: readonly string[]): string {
  const plain = title.toLowerCase().replaceAll(/[^a-z0-9_]+/g, "-").replaceAll(/^-+|-+$/g, "") || "member";
  for (let nth = 1; ; nth++) {
    const end = nth === 1 ? "" : `-${nth}`;
    const free = `${plain.slice(0, NAME_MOST - end.length)}${end}`;
    if (!taken.includes(free) && free !== SOUL && free !== RULES) return free;
  }
}
/** What stands in the place of what nobody chose. */
const AS_IT_COMES = "CYFR’s default";
/** A program's own word for an effort or an access, as one would say it: the programs name theirs, and CYFR keeps no list of them. */
const plain = (word: string) => (word === "xhigh" ? "extra high" : word.replaceAll(/[-_]/g, " "));
/** The same, with all that was chosen of a program. */
const thinksWhole = (brain: Brain) => {
  if ("model" in brain) return thinksWith(brain);
  const { model, effort, access } = brain.program;
  return [thinksWith(brain), model && `model ${model}`, effort && `effort ${plain(effort)}`, access && `access ${plain(access)}`].filter(Boolean).join(", ");
};
/** What stands under a name, by the words of the form that changes it. */
const told = ({ name, title, text, tools, brain, retired }: Whole): [label: string, value: string][] => {
  const { labels } = words("crew.set");
  const said: [string, string] = [labels.text ?? "", text ?? AS_IT_COMES];
  const uses: [string, string] = [labels.tools ?? "", tools?.join(", ") ?? AS_IT_COMES];
  // The rules are words alone, the role of the Aqua words and what it may use, and one of the crew all that they are.
  if (name === RULES) return [said];
  if (name === SOUL) return [said, uses];
  return [[labels.title ?? "", title ?? name], said, uses, ...(brain ? [[labels.brain ?? "", thinksWhole(brain)] as [string, string]] : []), [labels.retired ?? "", retired ? "Yes" : "No"]];
};

/** What one of the crew uses, as their row says it: the program by its maker's name or the service of a key, and the model as `called`, or by its own name until that is known. */
const usesOf = (brain: Brain, titles: Map<string, string>, called?: string) => {
  if ("program" in brain) return `${titles.get(brain.program.name) ?? brain.program.name} · ${called ?? brain.program.model ?? "its default model"}`;
  const service = SERVICES.find(({ reagent }) => reagent === brain.model.reagent);
  return service ? `${service.title} · ${brain.model.model}` : thinksWith(brain);
};

/** What comes of a change, as it is said before it is made. */
const COMES = {
  aqua: "This applies from your next message. What you leave as CYFR’s default follows each new release.",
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

/** What was `chosen` here, as it is sent over one who uses `now`: another model of the program that they use still is of that program as it is by now, with how hard it thinks and what it may do. */
function asNow(chosen: Brain | undefined, now: Brain | undefined): Brain | undefined {
  if (!chosen || !("program" in chosen) || !now || !("program" in now) || now.program.name !== chosen.program.name) return chosen;
  const { name, effort, access } = now.program;
  return { program: { name, ...(chosen.program.model && { model: chosen.program.model }), ...(effort && { effort }), ...(access && { access }) } };
}

/** What stands in the place of the check that retires one of the crew, for whoever is the Aqua. */
const staying = (label: string): Field => ({ name: "retired", label, optional: true, make: () => ({ element: el("p", { class: "quiet" }, "Make someone else your Aqua first."), read: () => undefined, clear() {} }) });

/** The choice of what one of the crew uses, as their form has it. `made` is told of each that is made. */
const using = (ground: Ground, offers: Offers, brain: Brain | undefined, made: (one: Chooser) => void): Field => ({
  name: "brain",
  label: words("crew.set").labels.brain ?? "",
  make: () => {
    const one = chooser(ground, offers, { brain });
    made(one);
    return one;
  },
});

export function aqua(ground: Ground, page: Page, _viewer?: unknown, to?: "keys" | "crew"): () => void {
  const { kernel } = ground;
  /** What each of the crew is called, by what they are known by, as the list said last. */
  let called = new Map<string, string>();
  /** What one of the crew is called, as a sentence begins and in the midst of one: the role of the Aqua is theirs by no name. */
  const who = (name: string): string => (name === SOUL ? "Your Aqua" : (called.get(name) ?? name));
  const whom = (name: string): string => (name === SOUL ? "your Aqua" : (called.get(name) ?? name));
  const look = async (name: string): Promise<Whole> => (await kernel.call("crew.inspect", { name })).crew.crew;
  /** Whoever is called `name` now, for the form that would write over them, told apart from `was`, as that form was opened on them. */
  const there = async (name: string, was: Whole): Promise<There> => {
    const now = await look(name);
    const before = new Map(told(was));
    const others = told(now).filter(([label, value]) => before.get(label) !== value);
    if (now.release.revision !== was.release.revision) others.push(["CYFR’s default words", now.release.text ?? ""]);
    return {
      revision: now.revision,
      is: now,
      now: {
        says: `${who(name)} was changed elsewhere since you opened this. Nothing was saved, and what you filled in is still here.`,
        shown: [el("p", { class: "quiet" }, others.length > 0 ? `What changed for ${whom(name)}:` : "Nothing that is shown here was changed."), facts(Object.fromEntries(others))],
        send: "Save mine over it",
      },
    };
  };
  /** What there is to choose from for whoever of the crew, as the part that leads the page reads it. */
  const offers = offering();
  const changing = el("div", { class: "setting-detail" });
  /** Which was asked for last: one that is read later than that opens nothing. */
  let opening = 0;
  /** The form that was opened there last. */
  let open: HTMLElement | undefined;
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
      for (const one of choosers) one.end();
      if (editor.isConnected) changing.replaceChildren();
      again();
    };
    /** The choices of what they use that this form made: none is told of anything once it is closed. */
    const choosers: Chooser[] = [];
    const form = page.form(
      "crew.set",
      [
        // One of the crew may have no words of their own: they go by the rules for the whole crew.
        release.text === undefined ? { name: "text", kind: "long", value: text, optional: true } : whose("text", labels.text ?? "", "My own words", { label: labels.text ?? "", long: true, value: text, isOwn: one.text !== undefined }),
        // The role has no name and uses nothing of its own: whoever of the crew has it does.
        ...(isMember && name !== SOUL ? [{ name: "title", value: one.title ?? name }, using(ground, offers, brain, (made) => void choosers.push(made))] : []),
        ...(isMember ? [whose("tools", labels.tools ?? "", "Only these", { label: labels.tools ?? "", value: tools, isOwn: one.tools !== undefined })] : []),
        // Whoever is the Aqua stays until another is: the check is not there, and a word says why.
        ...(isMember && name !== SOUL ? [name === role?.is ? staying(labels.retired ?? "") : { name: "retired", kind: "check" as const, value: one.retired }] : []),
      ],
      // What its person left as they found it is as it is `now`, which they were shown, and what they changed is as they have it.
      (filled, over = revision, now: Whole = one) => {
        const typed = isMember && filled.tools !== null ? byWords.read(filled.tools) : undefined;
        // What a release ships has its own words or the release's. One of the crew has their own alone, which may be none.
        const isShipped = release.text !== undefined;
        const words = isShipped ? (filled.text === (one.text ?? null) ? now.text : (filled.text ?? undefined)) : (filled.text ?? "") === (one.text ?? "") ? (now.text ?? "") : (filled.text ?? "");
        const called = typeof filled.title !== "string" ? undefined : filled.title === (one.title ?? name) ? (now.title ?? filled.title) : filled.title;
        const uses = typed?.join() === one.tools?.join() ? now.tools : typed;
        // What they use is as it is `now` where nobody chose another here, and for the person's Aqua, whose form has no such choice.
        const chose: Brain | undefined = filled.brain ?? undefined;
        const isLeft = !("brain" in filled) || (chose && thinksWhole(chose)) === (brain && thinksWhole(brain));
        const thinks = isLeft ? now.brain : asNow(chose, now.brain);
        const retired = (filled.retired ?? false) === one.retired ? now.retired : filled.retired;
        return {
          name,
          seen: over,
          ...(called === undefined ? {} : { title: called }),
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
    /** What every button beside the form does. The editor holds still until `run` says whether it was done. That closes it, but where something is filled in: that stays, to be saved over what is there now. */
    const does = async (run: () => Promise<boolean>) => {
      editor.inert = true;
      const isDone = await run();
      // What is filled in there is dropped by nobody but its person.
      if (isDone && !(isBegun(form) && editor.isConnected)) return done();
      if (isDone) {
        again();
        // Another may be open in its place by then.
        if ((await shows()) && editor.isConnected) page.feedback(`Done. What you filled in for ${whom(name)} is still here and not saved.`);
      }
      editor.inert = false;
    };
    /** What CYFR has for it, beside what its person chose as `now` has it, with the way back. */
    const ships = ({ revision, release, text, tools, offered, avatar }: Whole): Node[] => {
      if (release.text === undefined || (text === undefined && tools === undefined)) return [];
      /** Has the words that are shown here, and what is `kept` beside them. Where others came since, those are shown in their place and nothing is done. */
      const take = (kept: { tools?: string[] }) =>
        does(async () => {
          const answer = await page.does(() => kernel.call("crew.set", { name, seen: revision, release: release.revision, ...kept, ...(avatar ? { avatar } : {}) }));
          if (answer && !("changed" in answer)) return true;
          if (answer && (await shows())) page.say(`${who(name)} or CYFR’s default words changed in the meantime, so nothing was done.`);
          return false;
        });
      const theirs = [text !== undefined && "what you wrote", tools && "the tools you chose"].filter((one) => !!one).join(" and ");
      return [
        el("section", { class: "ships" },
          ...(text === undefined ? [] : [el("h3", {}, offered ? "A new release has new words" : "CYFR’s default words"), el("pre", {}, release.text)]),
          el("div", { class: "acts" },
            text !== undefined && sure("Use CYFR’s default instructions", () => take(tools ? { tools } : {}), { comes: "You lose what you wrote." }),
            tools !== undefined && sure("Reset all to CYFR’s default", () => take({}), { comes: `You lose ${theirs}.` }),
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
    // What was filled in for another, or for this one, while that was read stays as it is.
    const filled = unleft(open);
    if (filled) return void page.say(filled);
    open = form;
    changing.replaceChildren(editor);
    untilCancelled(form, from, () => {
      for (const one of choosers) one.end();
      changing.replaceChildren();
    });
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
      const { revision, title, release, text, tools, retired, avatar } = one;
      /** What is shown is sent once, and never after it was left. */
      let isOpen = true;
      const does = async () => {
        if (!isOpen) return;
        isOpen = false;
        // The rest is as its person chose it, and what nobody chose is left out.
        const answer = await page.does(() =>
          kernel.call("crew.set", { name, seen: revision, ...(title === undefined ? {} : { title }), ...(text === undefined ? { release: release.revision } : { text }), ...(tools ? { tools } : {}), ...(retired ? { retired } : {}), ...(avatar ? { avatar } : {}), ...goes }),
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
      focuses([...crew.element.querySelectorAll("button")].find((one) => one.getAttribute("title") === `Change ${who(name)}’s avatar`));
    });
    if (!made || !row.isConnected) return;
    row.replaceChildren(made);
    row.classList.add("dressing");
    // Not at what saves a face: at the first of what there is to change, which changes nothing by itself.
    focuses(made.querySelector(".wardrobe-things button"));
  };
  /** The role of the person's Aqua, as the list of the crew said it last: its own words, and who of the crew has it. */
  let role: Aqua | undefined;
  /** The programs there are, as they were read with the crew, and what their makers call them by the names they have here. */
  let programs: readonly Program[] = [];
  let titles = new Map<string, string>();
  /** Gives the role to `name`, in one press. Where somebody else has it by now, that is said and nothing is done. */
  const makes = async (name: string, hasOwn: boolean, again: () => unknown) => {
    const answer = await page.does(() => kernel.call("crew.make_aqua", { name, ...(role?.is !== undefined && { was: role.is }) }));
    if (!answer) return;
    if ("made" in answer) page.feedback(madeAqua(who(name), { hasOwn }));
    else page.say("Your Aqua was changed elsewhere just now, so nothing was done.");
    void connected.again();
    again();
  };
  const crew = page.list(
    async (after) => {
      const [{ crew }, listed] = await Promise.all([kernel.call("crew.list", after ? { after } : {}), kernel.call("program.list", {}).catch(() => undefined)]);
      programs = listed?.programs.programs ?? [];
      titles = new Map(programs.map((one) => [one.program, titleOf(one, programs)]));
      role = crew.aqua;
      crewed(crew.members, crew.aqua.is);
      called = new Map([...(after ? called : []), ...crew.members.map(({ name, title }): [string, string] => [name, title])]);
      connected.fresh();
      return { items: crew.members, next: crew.next };
    },
    (member, again) => {
      const { name, title, brain, retired, avatar, text } = member;
      // The list is what the home says each of them wears.
      wears(name, avatar);
      const isAqua = name === role?.is;
      // What they use in one line: the program or key, the model by its maker's name once the program lists it, and how that stands with the one thing that is next about it.
      const uses = el("div", {}, usesOf(brain, titles));
      const program = "program" in brain ? programs.find(({ program }) => program === brain.program.name) : undefined;
      if (program && "program" in brain) {
        void offers.models(program).then((lists) => {
          const called = lists?.models.find(({ model }) => model === (brain.program.model ?? lists.default))?.name;
          if (called) uses.textContent = usesOf(brain, titles, called);
        }, () => undefined);
      }
      const stands = connected.standOf(brain);
      const anew = () => (void connected.again(), again());
      const made = row(
        title,
        el("div", { class: "setting-meta" }, retired && pill("Retired"), uses, stands.state),
        stands.next,
        !isAqua && !retired && button("Make Aqua", () => makes(name, text !== "", again), { "aria-label": `Make ${title} your Aqua` }),
        button("Change", () => change(name, anew), { "aria-label": `Change ${title}` }),
      );
      // Who has the role has the drop beside their name.
      if (isAqua) made.querySelector("strong")?.append(aquaMark());
      // Their face is pressed for another.
      const wearing = button("", () => dress(name, again, made), { class: "face-key", title: `Change ${title}’s avatar` });
      wearing.append(face(name, { large: true, retired }));
      made.prepend(wearing);
      made.append(stands.why, later(member, anew));
      return made;
    },
    "Nobody is in your crew yet.",
  );
  /** What the Aqua is told and may use, whoever of the crew it is: the role's own, which stays as it goes from one to another. */
  const own = page.list(
    async () => ({ items: [await look(SOUL)] }),
    ({ text, tools, offered }, again) => {
      const made = row("Your Aqua", el("div", { class: "setting-meta" }, offered && pill("New words", "good"), `Instructions: ${text === undefined ? AS_IT_COMES : "your own words"}. May use: ${tools === undefined ? AS_IT_COMES : tools.join(", ") || "nothing"}.`), button("Change", () => change(SOUL, again), { "aria-label": "Change your Aqua" }));
      made.prepend(aquaFace());
      return made;
    },
    "Your Aqua’s instructions couldn’t be read.",
  );
  const rules = page.list(
    async () => ({ items: [await look(RULES)] }),
    ({ text, offered }, again) => row("Rules for the whole crew", el("div", { class: "setting-meta" }, offered && pill("New words", "good"), text === undefined ? AS_IT_COMES : "Your own words"), button("Change the rules", () => change(RULES, again))),
    "There are no rules.",
  );
  /** The choices of what a new one uses, which the form to add one made. */
  const adding: Chooser[] = [];
  const add = page.form("crew.set", [{ name: "title", names: true }, using(ground, offers, undefined, (made) => void adding.push(made)), { name: "text", kind: "long", optional: true, advanced: "folded", about: "If you leave this empty, only the rules for the whole crew apply." }, { name: "tools", optional: true, advanced: "folded", about: "If you leave this empty, they can use CYFR’s default tools." }], async (filled) => ({ name: await freeName(ground, filled.title, [...called.keys()]), title: filled.title, seen: 0, text: filled.text ?? "", ...(filled.brain ? { brain: filled.brain as Brain } : {}), ...(filled.tools ? { tools: byWords.read(filled.tools) } : {}) }), () => (void connected.again(), crew.again()), "Add a crew member", undefined, { of: ({ title }) => title ?? "", named: true });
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
  const adds = el("div", { class: "adds" }, add);
  const members = part("Crew", el("p", { class: "quiet" }, "Each member has a program or a key, and a model. One of them is your Aqua and answers in Today."), crew.element, changing);
  const connected = connects(ground, page, { crew: members, adds, offers, changed: () => crew.again(), to });
  page.also(() => connected.again());
  // While nobody is in the crew, what adds the first one stands open and filled in: called as what is connected first, which it uses.
  const named = add.querySelector("input");
  let isNamed = false;
  named?.addEventListener("input", () => void (isNamed = true));
  const offered = offers.watch(() => {
    const [first] = offers.connected();
    if (!named || isNamed || !first || crew.element.querySelector(".row")) return;
    named.value = "program" in first ? first.title : first.service.title;
    add.setAttribute("open", "");
  });
  page.add(connected.leads, members, part("Aqua", el("p", { class: "quiet" }, "Your Aqua’s instructions and tools stay the same, whichever crew member is your Aqua."), own.element, rules.element), part("Memory", el("div", { class: "acts" }, about), memory.element), part("Notes", notes.element, page.form("note.add", [{ name: "body", kind: "long" }], ({ body }) => ({ body }), () => notes.again())));
  return () => {
    for (const one of adding) one.end();
    offered();
    connected.end();
  };
}

/** Why a member is not looked at: nobody is known by that name. */
const NOBODY = "crew_member_not_found";
/** What somebody new who is called `title` is known by: the first such name that the home has nobody by, beside those `taken`. */
async function freeName({ kernel }: Pick<Ground, "kernel">, title: string, taken: readonly string[]): Promise<string> {
  for (const tried = [...taken]; ; ) {
    const name = nameFor(title, tried);
    const isFree = await kernel.call("crew.inspect", { name }).then(() => false, (error) => error instanceof Refused && error.refusal.reason === NOBODY);
    if (isFree) return name;
    // One that could not be looked at is not known to be free: it is tried as it is, and the home says.
    if (tried.length > taken.length + 8) return name;
    tried.push(name);
  }
}

/** What is said of whoever was given the role: *Make Aqua* says it, and so does every press that finds or adds who uses something. */
export const madeAqua = (title: string, { hasOwn = false, isAdded = false }: { hasOwn?: boolean; isAdded?: boolean } = {}): string =>
  [
    `${title} is your Aqua from your next message.`,
    // Whoever has instructions of their own goes by the role's wherever they answer as the Aqua: in Today, in their person's own threads and in a connected chat. They go by their own in a thread with them alone.
    hasOwn && `When ${title} answers as your Aqua, your Aqua’s instructions apply, not ${title}’s own.`,
    // Whoever a press added was asked for no name, and is called as what they use.
    isAdded && "You can change that name under Settings → Your Aqua.",
  ].filter(Boolean).join(" ");

/** What is said where a press for what somebody uses did not give them the role: it went to another meanwhile, on another screen. */
export const WENT_ELSEWHERE = "Your Aqua was changed elsewhere just now. Check who it is before you write to it.";

/** Whether two of the crew use the same thing: the same program, or a key for the same reagent, whichever model, effort or access each has of their own. */
const usesSame = (one: Brain, other: Brain): boolean => {
  const reagent = (of: string) => of.split(":").slice(0, 2).join(":");
  if ("program" in one) return "program" in other && one.program.name === other.program.name;
  return "model" in other && reagent(one.model.reagent) === reagent(other.model.reagent);
};

/** Who is the Aqua after a press for what they use, by what they are called, and whether that press gave them the role. */
export interface Given {
  title: string;
  isNew: boolean;
  /** Whether they have instructions of their own, which are not the Aqua's. */
  hasOwn: boolean;
  /** Whether the press added them, called as what they use. */
  isAdded: boolean;
}

/**
 * Has whoever of the crew uses the program or the key of `brain` be the person's Aqua, in one press. Where the one who is
 * the Aqua uses it, nothing changes. Else the first of the crew who does is made the Aqua, as they are, with a model of
 * their own if they have one. Only where nobody does is one added, called `called`, and given the role, which the first
 * of a crew has by themselves. Resolves to who it is, or to `false` where the role went elsewhere meanwhile.
 */
export async function uses({ kernel }: Pick<Ground, "kernel">, brain: Brain, called: string): Promise<Given | false> {
  const is = await gives(kernel, brain, called);
  // Every page says who answers by what the crew is now: a thread that stands open names them at once.
  if (is) await dressed(kernel).catch(() => undefined);
  return is;
}
async function gives(kernel: Ground["kernel"], brain: Brain, called: string): Promise<Given | false> {
  const { aqua, ...first } = (await kernel.call("crew.list", {})).crew;
  // Whoever uses it may stand on any page of the crew.
  const members = [...first.members];
  for (let after = first.next; after !== undefined; ) {
    const { crew } = await kernel.call("crew.list", { after });
    members.push(...crew.members);
    after = crew.next;
  }
  const makes = async (name: string) => "made" in (await kernel.call("crew.make_aqua", { name, ...(aqua.is !== undefined && { was: aqua.is }) }));
  const using = members.filter((one) => !one.retired && usesSame(one.brain, brain));
  const there = using.find(({ name }) => name === aqua.is) ?? using[0];
  const found = there && { title: there.title, hasOwn: there.text !== "", isAdded: false };
  if (found) return there.name === aqua.is ? { ...found, isNew: false } : (await makes(there.name)) && { ...found, isNew: true };
  // Where somebody took the name meanwhile, the next is tried, and nobody is told.
  for (const taken = members.map(({ name }) => name); ; ) {
    const name = await freeName({ kernel }, called, taken);
    const answer = await kernel.call("crew.set", { name, title: called, seen: 0, text: "", brain });
    // The first of a crew has the role by being added, and the home says so where it is asked: another screen may have added somebody first, who has it then.
    if ("set" in answer) return (await makes(name)) && { title: called, isNew: true, hasOwn: false, isAdded: true };
    if (taken.length > members.length + 8) return false;
    taken.push(name);
  }
}
