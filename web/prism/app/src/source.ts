// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The source of an entry a person writes, on the entry's page: its files, the
// one they are at, and what it is built into.

import { textOf } from "./blobs.ts";
import { button, el } from "./dom.ts";
import { whole } from "./entry-files.ts";
import type { EntryInspectAnswer } from "./gen/entry.ts";
import { Refused } from "./kernel.ts";
import { type Ground, type Page, type There, bytes, part, row, several } from "./parts.ts";
import { BUILT_NOTHING } from "./reasons.ts";
import { type Written, raised, starter } from "./starters.ts";
import { there } from "./there.ts";

export type Inspected = Extract<EntryInspectAnswer, { entry: unknown }>["entry"];
type Build = NonNullable<Inspected["build"]>;
type Source = NonNullable<Inspected["source"]>;

/** How often a build that goes on is asked about. */
const ASKED_EVERY = 3000;
const goesOn = ({ state }: Build) => state === "queued" || state === "running";
const STATES: Record<Build["state"], string> = { queued: "Waiting for the builder", running: "Building", built: "Built", refused: BUILT_NOTHING.other };
const stands = ({ state, reason }: Build) => (state === "refused" && reason ? BUILT_NOTHING[reason] : STATES[state]);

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
      page.say("Its source was changed meanwhile. Look at what it holds now.");
      return false;
    }
    seen = answer.written.revision;
  }
  return true;
}

/** What a person has open and may have changed. */
interface Edit {
  path: string;
  area: HTMLTextAreaElement;
  /** As it was opened. */
  text: string;
  /** What it was opened at, or what the source is at since they wrote another file of it. */
  revision: number;
}

/** The parts of the page of the entry `named` that are about its source. `again` reads the entry again and draws its page. */
export function source(ground: Ground, page: Page, named: string, again: () => Promise<void>) {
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
  const isUnsaved = () => edited !== undefined && edited.area.value !== edited.text;
  const close = () => {
    editing++;
    edited = undefined;
    open.replaceChildren();
  };
  /** Another file was written by this page at `at`: what is open is still what it was opened as. */
  const moves = (at: number, answer: object) => {
    if (edited?.revision === at && "written" in answer) edited.revision = (answer.written as { revision: number }).revision;
  };

  async function edit(path: string): Promise<void> {
    if (edited && isUnsaved()) {
      page.say(`What you typed in ${edited.path} is not saved. Save it or close it first.`);
      return edited.area.focus();
    }
    const mine = ++editing;
    const file = await whole(kernel, page, own, path, () => !over && mine === editing);
    if (!file) return;
    if (file === "changed") return page.say("It changed while it was read. Open it again.");
    const text = textOf(file.bytes, true);
    if (text === undefined) return page.say("That file is not text.");
    const area = el("textarea", { rows: "16", class: "source", "aria-label": path, spellcheck: "false" });
    area.value = text;
    // What a field makes of its lines is no change of its person's.
    edited = { path, area, text: area.value, revision: file.revision };
    const save = button("Save", async () => {
      if (await saves(save)) await again();
    });
    open.replaceChildren(el("h3", {}, path), area, el("div", { class: "acts" }, save, button("Close", close)));
    open.scrollIntoView({ block: "nearest" });
    area.focus({ preventScroll: true });
  }

  /** Saves what is open and closes it, or has `say` tell why not. Resolves to whether it did. */
  async function saves(pressed: HTMLButtonElement, say = (sentence: string) => page.say(sentence)): Promise<boolean> {
    const at = edited;
    if (!at) return true;
    const isOpen = () => edited === at;
    pressed.disabled = at.area.inert = true;
    const answer = await page.does(() => kernel.call("source.write", { entry: own, path: at.path, at: at.revision, content: { text: at.area.value } }), undefined, (sentence) => void (isOpen() && say(sentence)));
    pressed.disabled = at.area.inert = false;
    // Closed, or another file opened in its place: what came of it is nothing to what is on the screen.
    if (!answer || !isOpen()) return false;
    if ("changed" in answer) {
      say("It was changed elsewhere since you opened it. Open it again: what you wrote is still here to copy.");
      return false;
    }
    close();
    return true;
  }

  /** What is at `path` in the source, and else the revision that has nothing there. */
  async function stoodAt(path: string): Promise<There> {
    // The source is read before the path is: whatever comes there after that is of a later revision, and is not written over.
    const held = await find(ground, own);
    const now = await there({
      async piece(from) {
        const answer = await kernel.call("entry.inspect", { entry: own, file: path, ...(from > 0 ? { from } : {}) });
        if (!("file" in answer)) throw new Error("no file was read");
        return answer.file;
      },
      says: (size) => `There is a ${path} in this source already, ${bytes(size)}. Nothing was written, and what you filled in is still here.`,
      send: "Write it all the same",
      unshown: (why) => ({ shown: [el("p", {}, `${why}, so it is not written over from here. Give yours another name, or remove that one first.`)] }),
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
    undefined,
    { there: ({ path }) => stoodAt(path), looksFirst: true },
  );

  const isReagent = named.startsWith("r:");
  const compile = page.form(
    "build.compile",
    isReagent ? [{ name: "libraries", optional: true, like: "r:local.http:2.0.4" }] : [],
    ({ libraries }) => ({ entry: own, ...(libraries ? { libraries: several(libraries) } : {}) }),
    again,
    undefined,
    undefined,
    {
      // What is typed and not saved is in no build, and is not left out of one unsaid.
      looksFirst: true,
      async there(_, sends) {
        const at = edited;
        if (!at || !isUnsaved()) return { revision: 0 };
        const unsaved = el("p", { class: "trouble", role: "alert" });
        const both = button("Save and build", async () => {
          if (!(await saves(both, (sentence) => void (unsaved.textContent = sentence)))) return;
          // Its files are listed as they are now, whatever comes of the build.
          await again();
          await sends(`${at.path} is saved.`);
          compile.scrollIntoView({ block: "nearest" });
        }, { class: "send" });
        return { revision: 0, now: { says: `What you typed in ${at.path} is not saved, and a build is of what is saved.`, shown: [unsaved, both] } };
      },
      refused: (reason) => (reason === "version_exists" && latest !== undefined ? `This version is stored already. Give cyfr-manifest.json one that is not, such as ${raised(latest)}, and build again.` : undefined),
    },
  );

  const check = button("Check this source", async () => {
    const answer = await page.does(() => kernel.call("build.validate", { entry: own }));
    if (!answer) return;
    if ("invalid" in answer) return page.say(answer.invalid.message);
    const unsaved = edited && isUnsaved() ? ` What you typed in ${edited.path} is not saved, and is not in it.` : "";
    page.feedback(`It can be built as ${answer.valid.entry}. The version is what cyfr-manifest.json says.${unsaved}`);
  });

  /** Its files, and what can be done with them. */
  function files(entry: string, source: Source): HTMLElement {
    const list = el("div", { class: "rows" });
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
    function lists({ files, more, revision }: Source): void {
      list.append(...files.map(({ path, bytes: size }) => row(
        path,
        bytes(size),
        button("Edit", () => edit(path)),
        page.act("source.write", { entry, path, at: revision, remove: true }, (done) => (moves(revision, done), again()), "Remove"),
      )));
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
        page.feedback("It has a source already: this is it.");
      } else if (now && (await write(ground, page, entry, starter(entry, latest && raised(latest)), 0))) await again();
      begin.disabled = false;
    });
    return part("Source", el("p", { class: "quiet" }, "It has no source here. What you write is built into a new version, and the ones that are stored stay as they are."), !entry.startsWith("t:") && el("div", { class: "acts" }, begin), add);
  }

  const logged = el("pre", { class: "log", hidden: "" });
  /** The build whose log is there, or is to be. */
  let logOf: string | undefined;
  /** Shows what `build` said, from its start. */
  async function log(build: string): Promise<void> {
    logOf = build;
    const said: string[] = [];
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const answer = await page.does(() => kernel.call("entry.inspect", { entry: named, log: build, ...(start > 0 ? { from: start } : {}) }));
      if (over || logOf !== build || !answer || !("log" in answer)) return;
      said.push(answer.log.text);
      from = answer.log.next;
    }
    logged.textContent = said.join("") || "It said nothing.";
    logged.hidden = false;
  }

  let waits: ReturnType<typeof setTimeout> | undefined;
  /** Which build is followed: the one before it is not any more. */
  let followed = 0;
  /** How the last build stands, asked again until it has ended: what else is on the page stays as it is. */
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
    const look = button("Show the new version", again, { hidden: "" });
    const follow = async () => {
      const now = (await find(ground, named).catch(() => undefined))?.build;
      if (over || mine !== followed) return;
      if (now && now.build !== build.build) return;
      if (now) state.textContent = stands(now);
      if (!now || goesOn(now)) return void (waits = setTimeout(follow, ASKED_EVERY));
      look.hidden = now.state !== "built";
      if (now.reason === "failed") await log(build.build);
    };
    if (goesOn(build)) waits = setTimeout(follow, ASKED_EVERY);
    return part("Last build", row(build.entry, state, button("Log", () => log(build.build)), look), logged);
  }

  return {
    draw({ entry, build, source, origin, versions }: Inspected): HTMLElement[] {
      own = entry;
      latest = versions[0]?.version;
      const parts = build ? [building(build)] : [];
      if (source) parts.push(files(entry, source));
      // What came from elsewhere is changed where it is from.
      else if (origin === "built" || origin === "forked") parts.push(none(entry));
      return parts;
    },
    end() {
      over = true;
      clearTimeout(waits);
    },
  };
}
