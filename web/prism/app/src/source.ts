// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The source of an entry a person writes, on the entry's page: its files, the
// one they are at, and what it is built into.

import { textOf } from "./blobs.ts";
import { button, el, focuses } from "./dom.ts";
import type { EntryInspectAnswer, Found } from "./gen/entry.ts";
import { Refused } from "./kernel.ts";
import { Choices, type Form, type Ground, Missing, type Page, Rows, type There, bytes, fillsIn, isAt, isBegun, part, row, staysTyped, untilCancelled } from "./parts.ts";
import { BUILT_NOTHING } from "./reasons.ts";
import { type Column, has, rows } from "./rows.ts";
import { type Choice, quoted } from "../../shared/src/names.ts";
import { type Written, raised, starter } from "./starters.ts";
import { there, whole } from "./there.ts";

export type Inspected = Extract<EntryInspectAnswer, { entry: unknown }>["entry"];
type Build = NonNullable<Inspected["build"]>;
type Source = NonNullable<Inspected["source"]>;

/** How often a build that goes on is asked about. */
const ASKED_EVERY = 3000;
const goesOn = ({ state }: Build) => state === "queued" || state === "running";
/** How a build that goes on, or was built, stands for whoever closed the form it was ordered from. */
const ENDED: Partial<Record<Build["state"], string>> = { queued: "The build is waiting for its turn.", running: "The build is running.", built: "It is built." };
const STATES: Record<Build["state"], string> = { queued: "Waiting for the builder", running: "Building", built: "Built", refused: BUILT_NOTHING.other };
const stands = ({ state, reason }: Build) => (state === "refused" && reason ? BUILT_NOTHING[reason] : STATES[state]);

/** What a file is saved for, said to whoever writes it. */
const SAVED = "Nothing runs this until you build it and use that version.";
/** What became of what was typed where a file is another by now. */
const KEPT = "Nothing was saved, and what you wrote is still here.";

/** A file of the source of `entry`, as whatever writes it is told from what writes another. */
export const fileOf = (entry: string, path: string) => `${entry} ${path}`;

/** An entry as it is, or nothing where there is none of the name. */
export async function find({ kernel }: Ground, entry: string): Promise<Inspected | undefined> {
  try {
    const answer = await kernel.call("entry.inspect", { entry });
    return "entry" in answer ? answer.entry : undefined;
  } catch (error) {
    if (error instanceof Refused && error.refusal.class === "not_found") return undefined;
    throw error;
  }
}

/** Writes `files` into the source of `entry`, which is at the revision `seen`. Resolves to whether all of them were written. */
export async function write({ kernel }: Ground, page: Page, entry: string, files: Written[], seen: number): Promise<boolean> {
  for (const [path, text] of files) {
    const answer = await page.does(() => kernel.call("source.write", { entry, at: seen, path, content: { text } }));
    if (!answer) return false;
    if (!("written" in answer)) {
      page.say("Its source changed in the meantime. Check what it has now.");
      return false;
    }
    seen = answer.written.revision;
  }
  return true;
}

/** One reagent that is built in, as a row names it. */
function exactly({ entry, version }: Record<string, string>): string {
  if (!version) throw new Missing(`Choose which version of ${entry} is built in.`);
  return `${entry}:${version}`;
}

/** What a build may have built into it: the reagents there are, an earlier version of the same one too, and the versions of the one that is chosen. */
function libraries({ kernel }: Ground): Column[] {
  /** The reagents that have a version, by name. */
  const reagents = async (): Promise<Choice[]> => {
    const found: Found[] = [];
    for (let after: string | undefined, more = true; more; more = after !== undefined) {
      const { entries } = await kernel.call("entry.search", { kind: "reagent", ...(after ? { after } : {}) });
      found.push(...entries.entries);
      after = entries.more ? entries.entries.at(-1)?.entry : undefined;
    }
    return found.filter(({ origin }) => origin !== undefined).map(({ entry }): Choice => [entry, entry]);
  };
  let there: ReturnType<typeof reagents> | undefined;
  return [
    {
      name: "entry",
      label: "Reagent",
      pick() {
        const choices = new Choices("You have no reagent with a version");
        void choices.offer(() => {
          there ??= reagents();
          // Whoever asks after it could not be read has it read once more.
          there.catch(() => void (there = undefined));
          return there;
        });
        return { choices, follows() {}, keeps: (chosen) => has(choices, chosen), lacks: () => undefined };
      },
    },
    {
      name: "version",
      label: "Version",
      pick(row) {
        const choices = new Choices("Choose a reagent first");
        let of = "";
        const versions = async (entry: string): Promise<Choice[]> => {
          const answer = await kernel.call("entry.inspect", { entry });
          if (!("entry" in answer)) return [];
          const { active, versions } = answer.entry;
          return versions.map(({ version }): Choice => [version, version === active ? `${version}, in use` : version]);
        };
        const follows = () => {
          const { entry = "" } = row();
          if (entry === of) return;
          of = entry;
          void choices.offer(async () => (entry === "" ? [] : versions(entry)));
        };
        void choices.offer(async () => []);
        return { choices, follows, keeps: (chosen) => has(choices, chosen), lacks: () => undefined };
      },
    },
  ];
}

/** A file as it was opened to be changed. */
interface Opened {
  path: string;
  /** What it is called among those of its source. */
  called: string;
  text: string;
  /** What it was opened at, or what the source is at since its person wrote another file of it. */
  revision: number;
}
/** What a person has open and may have changed. */
interface Edit extends Opened {
  form: Form;
  area: HTMLTextAreaElement;
  /** What the field made of the text. */
  begun: string;
}
/** What was typed of a source and not saved as its page was left: of the file that was open, and of a new one. */
interface Unsaved {
  edit?: { file: Opened; typed: string };
  added?: [path: string, content: string];
}
/** That of each entry, for as long as the application is open. */
const unsaved = new WeakMap<Ground["kernel"], Map<string, Unsaved>>();
/** Lets go of all of it: its person is let in no more where they typed it. */
export const forgetsSource = (kernel: Ground["kernel"]): void => void unsaved.delete(kernel);

/** The parts of the page of the entry `named` that are about its source. `again` reads the entry again and draws its page, as its person `isAsked` for or by itself, and `shows` draws what was read and waits. */
export function source(ground: Ground, page: Page, named: string, again: (isAsked?: boolean) => Promise<void>, shows: () => unknown) {
  const { kernel } = ground;
  let over = false;
  /** The entry itself, whatever it was asked for by. */
  let own = named;
  /** The last version of it that is stored. */
  let latest: string | undefined;

  // What a person is at stays as they left it, however often what is around it is read again.
  const open = el("div", { class: "editor" });
  let edited: Edit | undefined;
  /** Which file was opened last: one that comes later takes the place of none. */
  let editing = 0;
  /** What is typed is not saved, in an editor that is folded too: one that was cancelled is there no more. */
  const isUnsaved = () => edited !== undefined && edited.area.value !== edited.begun;
  /** Takes the editor away, and nothing from a file that was asked for since. */
  const empties = () => {
    edited = undefined;
    open.replaceChildren();
  };
  const close = () => {
    editing++;
    empties();
  };
  /** Another file was written by this page at `at`: what is open is still what it was opened as. */
  const moves = (at: number, answer: object) => {
    if (edited?.revision === at && "written" in answer) edited.revision = (answer.written as { revision: number }).revision;
  };
  /** What is saved is built next: the page is read again by whoever builds it. */
  let isBuiltNext = false;

  const pieceOf = (path: string) => async (from: number) => {
    const answer = await kernel.call("entry.inspect", { entry: own, file: path, ...(from > 0 ? { from } : {}) });
    if (!("file" in answer)) throw new Error("no file was read");
    return answer.file;
  };

  /** Whether what is open has to be saved or given up first, which is said there. */
  function isInTheWay(): boolean {
    if (!edited || !isUnsaved()) return false;
    page.say(`What you typed in ${quoted(edited.called)} isn’t saved. Save it or cancel it first.`);
    edited.form.setAttribute("open", "");
    focuses(edited.area);
    return true;
  }

  async function edit(path: string, called: string): Promise<void> {
    if (isInTheWay()) return;
    const from = document.activeElement;
    const mine = ++editing;
    // Until another file is asked for, or the page is left: then it is read no further, and nothing is said of it.
    const isWanted = () => !over && mine === editing;
    const file = await page.does(() => whole(pieceOf(path), isWanted), "It changed while it was read. Open it again.", (sentence) => void (isWanted() && page.say(sentence)));
    if (!file || !isWanted()) return;
    const text = file.bytes && textOf(file.bytes, true);
    if (text === undefined) return page.say(file.bytes ? "That file isn’t text." : "That file is too long to edit here.");
    // It may have been typed in while this one was read.
    if (isInTheWay()) return;
    const { area } = opens({ path, called, text, revision: file.revision }, from);
    // Whoever turned to something else meanwhile stays there.
    if (isAt(page.element, from)) return;
    open.scrollIntoView({ block: "nearest" });
    focuses(area, { preventScroll: true });
  }

  /** Has the form stand open that changes a file, as it was `opened`. */
  function opens(opened: Opened, from: Element | null = null): Edit {
    const { path, called, text } = opened;
    const form = page.form(
      "source.write",
      [{ name: "content", kind: "source", exact: true, label: called, value: text, optional: true }],
      ({ content = "" }, over = at.revision) => ({ entry: own, path, at: over, content: { text: content } }),
      () => {
        close();
        return isBuiltNext ? undefined : again();
      },
      `Edit ${called}`,
      SAVED,
      {
        of: () => fileOf(own, path),
        send: "Save",
        over: {
          async there() {
            const now = await stoodAt(path, () => `${quoted(called)} was changed elsewhere since you opened it. ${KEPT}`);
            // A source is at no revision where there is none: what is written then begins it anew.
            const gone = now.revision === 0 ? `The whole source of ${own}` : quoted(called);
            return now.now ? now : { ...now, now: { says: `${gone} was removed elsewhere since you opened it. ${KEPT}`, shown: [], send: "Write it again" } };
          },
        },
      },
    );
    const area = form.querySelector("textarea") as HTMLTextAreaElement;
    // What a field makes of its lines is no change of its person's.
    const at: Edit = { ...opened, form, area, begun: area.value };
    edited = at;
    staysTyped(form);
    form.setAttribute("open", "");
    open.replaceChildren(form);
    untilCancelled(form, from, empties);
    return at;
  }

  /** What is at `path` in the source, and else the revision that has nothing there. */
  async function stoodAt(path: string, says: (size: number) => string): Promise<There> {
    // The source is read before the path is: whatever comes there after that is of a later revision, and is not written over.
    const held = await find(ground, own);
    const now = await there({
      piece: pieceOf(path),
      says,
      send: "Write it anyway",
      unshown: (why) => ({ shown: [el("p", {}, `${why}, so it can’t be overwritten from here. Give yours another name, or remove that one first.`)] }),
    });
    return now ?? { revision: held?.source?.revision ?? 0 };
  }
  let added = 0;
  const add = page.form(
    "source.write",
    [{ name: "path", like: "src/lib.rs", names: true }, { name: "content", kind: "long" }],
    ({ path, content }, over = 0) => ({ entry: own, path, at: (added = over), content: { text: content } }),
    (done) => (moves(added, done), again()),
    "New file",
    SAVED,
    {
      of: ({ path }) => fileOf(own, path ?? ""),
      over: { there: ({ path }) => stoodAt(path, (size) => `This source already has ${path}, ${bytes(size)}. Nothing was saved, and what you filled in is still here.`), looksFirst: true },
    },
  );

  staysTyped(add);
  const [addedAt, addedText] = [add.querySelector("input") as HTMLInputElement, add.querySelector("textarea") as HTMLTextAreaElement];

  /** Keeps what is typed and not saved, as the page is left. */
  function keeps(): void {
    const was: Unsaved = {};
    if (edited && isUnsaved()) {
      const { path, called, text, revision, area } = edited;
      was.edit = { file: { path, called, text, revision }, typed: area.value };
    }
    if (isBegun(add) && (addedAt.value !== "" || addedText.value !== "")) was.added = [addedAt.value, addedText.value];
    if (!was.edit && !was.added) return;
    const all = unsaved.get(kernel) ?? new Map<string, Unsaved>();
    unsaved.set(kernel, all.set(own, was));
  }

  /** Has what was typed before and not saved stand where it was, and say so until its form is closed. */
  function resumes(): void {
    const was = unsaved.get(kernel)?.get(own);
    if (!was) return;
    unsaved.get(kernel)?.delete(own);
    const says = (form: Form) => {
      const note = el("p", { class: "quiet", role: "status" }, "You typed this before. It isn’t saved.");
      form.querySelector(".form-panel")?.prepend(note);
      form.addEventListener("toggle", () => void (form.hasAttribute("open") || note.remove()));
      form.setAttribute("open", "");
      fillsIn(form);
    };
    if (was.edit) {
      const { form, area } = opens(was.edit.file);
      area.value = was.edit.typed;
      says(form);
    }
    if (was.added) {
      [addedAt.value, addedText.value] = was.added;
      says(add);
    }
  }

  const isReagent = named.startsWith("r:");
  const compile = page.form(
    "build.compile",
    isReagent ? [{ name: "libraries", optional: true, about: "Two reagents at most, each at one version.", make: () => rows(libraries(ground), [], { adds: "Add a reagent" }) }] : [],
    ({ libraries = [] }) => ({ entry: own, ...(libraries.length > 0 ? { libraries: libraries.map(exactly) } : {}) }),
    () => again(),
    undefined,
    undefined,
    {
      of: () => own,
      ended: ({ build }) => ENDED[build.state] ?? stands(build),
      over: {
        // What is typed and not saved is in no build, and is not left out of one unsaid.
        looksFirst: true,
        async there() {
          const at = edited;
          if (!at || !isUnsaved()) return { revision: 0 };
          const unsaved = el("p", { class: "trouble", role: "alert" });
          const both = button("Save and build", async () => {
            unsaved.textContent = "";
            both.disabled = isBuiltNext = true;
            await at.form.send();
            both.disabled = isBuiltNext = false;
            if (edited === at) {
              // Its own form says why, and shows what is there where that is the reason.
              unsaved.textContent = `${quoted(at.called)} couldn’t be saved. The reason is shown where you edit it.`;
              return at.form.scrollIntoView({ block: "nearest" });
            }
            // Its files are listed as they are now, whatever comes of the build.
            await again();
            // It is gone from this form where that was closed meanwhile.
            if (!both.isConnected) return;
            await compile.send(`${quoted(at.called)} is saved.`);
            compile.scrollIntoView({ block: "nearest" });
          }, { class: "send" });
          return { revision: 0, now: { says: `What you typed in ${quoted(at.called)} isn’t saved, and a build uses only what is saved.`, shown: [unsaved, both] } };
        },
        refused: (reason) => (reason === "version_exists" && latest !== undefined ? `This version already exists. Give cyfr-manifest.json a new one, such as ${raised(latest)}, and build again.` : undefined),
      },
    },
  );

  const check = button("Check this source", async () => {
    const answer = await page.does(() => kernel.call("build.validate", { entry: own }));
    if (!answer) return;
    if ("invalid" in answer) return page.say(answer.invalid.message);
    const unsaved = edited && isUnsaved() ? ` What you typed in ${quoted(edited.called)} isn’t saved, and wasn’t checked.` : "";
    page.feedback(`cyfr-manifest.json and the names in it are in order, for ${answer.valid.entry}. Only a build shows whether the code works.${unsaved}`);
  });

  /** Its files, and what can be done with them. */
  function files(entry: string, source: Source): HTMLElement {
    const list = el("div", { class: "rows" });
    /** Each at the revision its piece was read at, which is the same of them all. */
    const rows = new Rows<Source["files"][number]>(list, ({ path, bytes: size }, called) => row(
      called,
      bytes(size),
      button("Edit", () => edit(path, called)),
      page.act("source.write", { entry, path, at: source.revision, remove: true }, (done) => (moves(source.revision, done), again()), "Remove"),
    ), ({ path }) => [path, path]);
    let last: string | undefined;
    const next = button("More", async () => {
      next.disabled = true;
      const answer = await page.does(() => kernel.call("entry.inspect", { entry, ...(last ? { after: last } : {}) }));
      next.disabled = false;
      if (!answer || !("entry" in answer) || !answer.entry.source) return;
      // What is listed already is of a source that was another then.
      if (answer.entry.source.revision !== source.revision) return void again();
      lists(answer.entry.source);
    });
    function lists({ files, more }: Source): void {
      rows.add(files);
      last = files.at(-1)?.path;
      next.hidden = !more;
    }
    lists(source);
    return part("Source", list, next, open, add, el("div", { class: "acts" }, check), compile);
  }

  /** Where there is no source yet, and one can be begun after the last version that is stored. */
  function none(entry: string): HTMLElement {
    const begin = button("Begin with an example", async () => {
      begin.disabled = true;
      // It may have been begun elsewhere since this page was read.
      const now = await page.does(() => find(ground, entry));
      if (now?.source) {
        await again();
        page.feedback("It already has a source: this is it.");
      } else if (now && (await write(ground, page, entry, starter(entry, latest && raised(latest)), 0))) await again();
      begin.disabled = false;
    });
    return part("Source", el("p", { class: "quiet" }, "It has no source here. What you write builds a new version, and the versions you have stay as they are."), !entry.startsWith("t:") && el("div", { class: "acts" }, begin), open, add);
  }

  const logged = el("pre", { class: "log", hidden: "" });
  /** The build whose log is there, or is to be. */
  let logOf: string | undefined;
  /** Shows what `build` said, from its start, and `says` why it could not be read. */
  async function log(build: string, says = (sentence: string) => page.say(sentence)): Promise<void> {
    logOf = build;
    const said: string[] = [];
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const answer = await page.does(() => kernel.call("entry.inspect", { entry: named, log: build, ...(start > 0 ? { from: start } : {}) }), undefined, says);
      if (over || logOf !== build || !answer || !("log" in answer)) return;
      said.push(answer.log.text);
      from = answer.log.next;
    }
    logged.textContent = said.join("") || "The log is empty.";
    logged.hidden = false;
  }

  let waits: ReturnType<typeof setTimeout> | undefined;
  /** Which build is followed: the one before it is not any more. */
  let followed = 0;
  /** How the last build stands, asked again until it has ended. Then the page is read again, with what it made. */
  function building(build: Build): HTMLElement {
    clearTimeout(waits);
    const mine = ++followed;
    if (logOf !== build.build) {
      // Another build's log says nothing of this one.
      logOf = undefined;
      logged.hidden = true;
      logged.replaceChildren();
    }
    const state = el("span", { role: "status" }, stands(build));
    const look = button("Show the new version", shows, { hidden: "" });
    const follow = async () => {
      const now = (await find(ground, named).catch(() => undefined))?.build;
      if (over || mine !== followed) return;
      if (now && now.build !== build.build) return;
      if (now) state.textContent = stands(now);
      if (!now || goesOn(now)) return void (waits = setTimeout(follow, ASKED_EVERY));
      look.hidden = now.state !== "built";
      if (now.reason === "failed") await log(build.build, (sentence) => page.notes(sentence));
      if (now.state === "built") await again(false);
    };
    if (goesOn(build)) waits = setTimeout(follow, ASKED_EVERY);
    return part("Last build", row(build.entry, state, button("Log", () => log(build.build)), look), logged);
  }

  return {
    /** Whether `one` is in what stays as it is, however often the page is drawn. */
    keeps: (one: Element) => [open, add, compile].some((kept) => kept.contains(one)),
    draw({ entry, build, source, origin, versions }: Inspected): HTMLElement[] {
      own = entry;
      latest = versions[0]?.version;
      resumes();
      const parts = build ? [building(build)] : [];
      if (source) parts.push(files(entry, source));
      // What came from elsewhere is changed where it is from.
      else if (origin === "built" || origin === "forked") parts.push(none(entry));
      return parts;
    },
    end() {
      over = true;
      keeps();
      clearTimeout(waits);
    },
  };
}
