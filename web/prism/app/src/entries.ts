// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The reagents, tinctures and scrolls a person has: finding one, its versions,
// what it is built from, and making one.

import { Pictures, fromBase64, joined, textOf } from "./blobs.ts";
import { type View, button, el } from "./dom.ts";
import { preview } from "./files.ts";
import type { EntryInspectAnswer } from "./gen/entry.ts";
import type { SourceWriteAnswer } from "./gen/source.ts";
import { Refused } from "./kernel.ts";
import { type Ground, Missing, Page, bytes, facts, part, pill, row, several, when } from "./parts.ts";
import { type Written, raised, starter } from "./starters.ts";

type Inspected = Extract<EntryInspectAnswer, { entry: unknown }>["entry"];
type Build = NonNullable<Inspected["build"]>;
const isTincture = (entry: string) => entry.startsWith("t:");
const isScroll = (entry: string) => entry.startsWith("s:");
/** What switching an entry off comes to, and what choosing a version again does not bring back. */
const SWITCHED_OFF = "It is not used until you choose a version again. Every approval to activate it is forgotten for good. A version you choose again is kept: newer ones are offered, and no release changes it by itself.";
/** Said where a version is another than the one whose files were being read. */
const REMADE = "This version was removed and made again meanwhile. This is what it holds now.";
/** What a version that is another by now is refused with. */
const replaced = (error: unknown): "changed" => {
  if (error instanceof Refused && error.refusal.reason === "version_replaced") return "changed";
  throw error;
};
/** What a copy of an entry is, by the kind of entry. */
const COPIED = "It has a name of your own and stays as it is until you change it.";
const COPIED_REAGENT = "It has a name of your own and does what this one does. A copy brings no source: to change what it does, you write its source.";
/** Why a build made no version, where it is not the name of what is wrong with the source. */
const REFUSED: Record<string, string> = {
  failed: "The source does not build. Its log says why.",
  abandoned: "It was given up before it ended. Build it again.",
  capacity: "The builder is busy. Build it again in a while.",
  no_memory: "The builder is short of memory. Build it again in a while.",
  memory: "It needed more memory than a build may use.",
  timeout: "It took longer than a build may.",
  unavailable: "This CYFR has nothing to build it with just now.",
  storage_depleted: "This CYFR is almost out of disk space, and has no room for what it made.",
};
/** How often a build that goes on is asked about. */
const ASKED_EVERY = 3000;
const goesOn = ({ state }: Build) => state === "queued" || state === "running";
const stands = ({ state, reason }: Build) => (reason === undefined ? state.charAt(0).toUpperCase() + state.slice(1) : (REFUSED[reason] ?? `Refused: ${reason.replaceAll("_", " ")}`));

const at = (entry: string, version: string) => `${entry.split(":").slice(0, 2).join(":")}:${version}`;

/** Writes `files` into the source of `entry`, which is at the revision `seen`. Resolves to whether all of them were written. */
async function write({ kernel }: Ground, page: Page, entry: string, files: Written[], seen: number): Promise<boolean> {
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

export function entries(ground: Ground): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Entries", "Find reagents, tinctures and scrolls and choose the versions you use.");
  const text = el("input", { type: "search", placeholder: "Find an entry", "aria-label": "Find an entry" });
  const kind = el("select", { "aria-label": "Entry kind" }, ...[["", "All kinds"], ["tincture", "Tinctures"], ["reagent", "Reagents"], ["scroll", "Scrolls"]].map(([value, label]) => el("option", { value }, label)));
  const found = page.list(
    async (after) => {
      const { entries } = await kernel.call("entry.search", {
        ...(after ? { after } : {}),
        ...(text.value.trim() ? { text: text.value.trim() } : {}),
        ...(kind.value ? { kind: kind.value as "tincture" | "reagent" | "scroll" } : {}),
      });
      return { items: entries.entries, next: entries.more ? entries.entries.at(-1)?.entry : undefined };
    },
    ({ entry, description, active, origin }) =>
      row(
        el("span", { class: "mono" }, entry),
        el("span", { class: "metadata" },
          pill(isScroll(entry) ? "Scroll" : isTincture(entry) ? "Tincture" : "Reagent"),
          el("span", { class: "numeric" }, active ?? "No active version"),
          el("span", {}, origin),
          description && el("span", { class: "metadata-detail" }, description),
        ),
        button("Details", () => go({ page: "entries", entry })),
      ),
    "No entries match this view.",
  );
  let waits: ReturnType<typeof setTimeout> | undefined;
  text.addEventListener("input", () => {
    clearTimeout(waits);
    waits = setTimeout(() => void found.again(), 250);
  });
  kind.addEventListener("change", () => void found.again());
  const toolchains = page.list(
    async () => ({ items: (await kernel.call("build.toolchains", {})).toolchains.toolchains }),
    ({ name, digest }) => row(name, el("code", { title: digest }, `${digest.slice(0, 19)}…`)),
    "This CYFR has no build toolchains.",
  );
  const pull = page.form("entry.pull", [{ name: "entry", like: "Entry reference and version" }, { name: "registry", optional: true, like: "https://registry.example" }], ({ entry, registry }) => ({ entry, ...(registry ? { registry } : {}) }), () => found.again(), "Get an entry from a registry");
  pull.classList.add("primary");
  let mine = "";
  const start = page.form(
    "source.write",
    [
      { name: "kind", label: "What", kind: "choice", options: [["r", "A reagent, a small program CYFR runs"], ["s", "A scroll, files a program reads"]] },
      { name: "name", label: "Name", like: "my-thing" },
    ],
    ({ kind, name }) => {
      if (!/^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/.test(name)) throw new Missing("A name has lowercase letters, digits and hyphens, as in my-thing.");
      mine = `${kind}:local.${name}`;
      const [[path, text]] = starter(mine);
      return { entry: mine, at: 0, path, content: { text } };
    },
    async (answer: SourceWriteAnswer) => {
      const entry = mine;
      if (!("written" in answer)) return page.say(`You write ${entry} already. Find it here, or take another name.`);
      if (await write(ground, page, entry, starter(entry).slice(1), answer.written.revision)) go({ page: "entries", entry });
    },
    "Write your own",
    "It begins with an example that builds as it is, and you change it from there.",
  );
  page.actions(pull, start);
  page.add(
    el(
      "div",
      { class: "page-columns" },
      part("Installed entries", el("div", { class: "acts filter-bar", role: "group", "aria-label": "Filter entries" }, text, kind), found.element),
      part("Toolchains", toolchains.element),
    ),
  );
  return { element: page.element, end: () => clearTimeout(waits) };
}

export function entry(ground: Ground, named: string): View {
  const { kernel, go } = ground;
  const page = new Page(ground, named);
  const about = el("div", { class: "detail-content" }, el("p", { class: "quiet", role: "status" }, "Reading the entry…"));
  page.actions(button("All entries", () => go({ page: "entries" }), { class: "back-link" }));
  page.add(about);

  let shown = false;
  const read = async () => {
    const answer = await page.does(() => kernel.call("entry.inspect", { entry: named }), "This entry could not be read.");
    if (answer && "entry" in answer) {
      about.replaceChildren(...drawn(answer.entry));
      shown = true;
    } else if (!shown) {
      about.replaceChildren(button("Try again", read));
    }
  };
  const input = (fields: object) => fields as Record<string, unknown>;

  function drawn({ entry, active, offered, follows, origin, build, described, source, versions, changes }: Inspected): HTMLElement[] {
    const using = active ? at(entry, active) : undefined;
    const stored = versions.map(({ version, digest, origin, stored_at }) => row(
      version,
      el("span", { class: "metadata" },
        version === active && pill("In use"),
        el("span", {}, origin),
        el("span", { class: "numeric" }, when(stored_at)),
        el("code", { title: digest }, `${digest.slice(0, 19)}…`),
      ),
      isScroll(entry) && button("Its files", () => reader.replaceChildren(held(at(entry, version)))),
      version !== active && page.act("entry.activate", { entry: at(entry, version) }, read),
      page.act("entry.publish", { entry: at(entry, version) }, () => page.feedback("Published.")),
    ));
    const parts = [
      part(
        "Active version",
        facts({ version: active ?? "—", newer: offered, follows, origin }),
        offered !== undefined && page.act("entry.activate", { entry: at(entry, offered) }, read, `Use ${offered}`),
      ),
      part("Versions", el("div", { class: "rows" }, ...stored, stored.length === 0 && el("p", { class: "quiet" }, "No versions are stored."))),
    ];
    if (isScroll(entry)) {
      opened++;
      reader.replaceChildren(...(described ? [held(at(entry, described.version))] : []));
      parts.push(reader);
    }
    if (described) parts.push(part("What it says of itself", facts(described.manifest)));
    if (changes) parts.push(part("Changed defaults", facts(changes)));
    // A scroll has no defaults, and nothing runs one.
    if (using && !isScroll(entry)) parts.push(page.form("entry.activate", [{ name: "changes", kind: "json", value: changes ? JSON.stringify(changes, null, 2) : "{}" }], ({ changes }) => ({ entry: using, changes }), read, "Change its defaults"));
    if (using) parts.push(page.form("entry.deactivate", [], () => ({ entry }), read, undefined, SWITCHED_OFF));
    if (using && !isTincture(entry) && !isScroll(entry)) {
      parts.push(page.form("run.start", [{ name: "function", like: "api#fetch" }, { name: "input", kind: "json", value: "{}" }], ({ function: called, input: given }) => ({ entry: using, function: called, input: input(given) }), ({ started }) => go({ page: "automation", run: started.run })));
      const functions = el("div", {});
      const show = async () => {
        const answer = await page.does(() => kernel.call("entry.inspect", { entry: using, functions: true }));
        if (answer && "functions" in answer) functions.replaceChildren(el("pre", {}, JSON.stringify(answer.functions.document, null, 2)));
      };
      parts.push(part("Functions", button("Show its functions", show), functions));
    }
    const copied = using ?? (versions[0] && at(entry, versions[0].version));
    if (copied) parts.push(page.form("entry.fork", [{ name: "into", like: `${entry[0]}:local.mine` }], ({ into }) => ({ entry: copied, into }), ({ forked }) => go({ page: "entries", entry: forked.entry }), undefined, isTincture(entry) || isScroll(entry) ? COPIED : COPIED_REAGENT));
    if (build) parts.push(part("Last build", building(build), logged));
    // What came from elsewhere is changed where it is from.
    if (source || origin === "built" || origin === "forked") parts.push(sources(entry, source ?? { files: [], more: false, revision: 0 }, versions[0]?.version));
    parts.push(part("Remove entry", el("p", { class: "quiet" }, "Removes every stored version of this entry."), page.act("entry.remove", { entry }, () => go({ page: "entries" }))));
    return parts;
  }

  /** The picture that is open, if one is. */
  const pictures = new Pictures();
  /** The files of one version of a scroll. */
  const reader = el("div", {});
  let over = false;
  let waits: ReturnType<typeof setTimeout> | undefined;
  let followed = 0;
  /** Which of the readers that were opened is the last: whatever another one asked for is dropped. */
  let opened = 0;
  /** The files of `version`, and the one at `again` open, where it was being read as the version became another. */
  function held(version: string, again?: string): HTMLElement {
    const mine = ++opened;
    pictures.end();
    /** Which files these are: a version that was removed and made again has others. */
    let digest: string | undefined;
    let reading = 0;
    const shown = el("div", { class: "file file-preview", hidden: "" });
    const close = () => {
      reading++;
      pictures.end();
      shown.replaceChildren();
      shown.hidden = true;
    };
    const show = async (path: string, note = "") => {
      const read = ++reading;
      const isWanted = () => !over && mine === opened && read === reading;
      const file = await whole(version, path, isWanted, digest);
      if (!file || !isWanted()) return;
      if (file === "changed") return reader.replaceChildren(held(version, path));
      pictures.end();
      shown.replaceChildren(el("h3", {}, path), el("div", {}, ...preview(file.bytes, path, pictures, ground.asks)), el("div", { class: "acts" }, button("Close", close)));
      shown.hidden = false;
      shown.scrollIntoView({ block: "nearest" });
      if (note !== "") page.feedback(note);
    };
    const list = page.list(
      async (after) => {
        const answer = await kernel.call("entry.inspect", { entry: version, ...(after ? { after } : {}), ...(digest ? { digest } : {}) }).catch(replaced);
        if (over || mine !== opened) return { items: [] };
        if (answer === "changed") {
          // What is listed already is of files that are there no more.
          reader.replaceChildren(held(version));
          page.feedback(REMADE);
          return { items: [] };
        }
        const files = "entry" in answer ? answer.entry.described?.files : undefined;
        digest = files?.digest;
        if (again !== undefined) void show(again, REMADE);
        again = undefined;
        return { items: files?.files ?? [], next: files?.more ? files.files.at(-1)?.path : undefined };
      },
      (file) => row(file.path, bytes(file.bytes), button("Read", () => show(file.path))),
      "This version holds no files.",
    );
    return part(`Files of ${version.slice(version.lastIndexOf(":") + 1)}`, list.element, shown);
  }

  /**
   * A file of the source of `entry`, or of its version where that is named, whole and as it was at once: every piece is of
   * what the first was of. It is "changed" where that is there no more. `digest` is of the version's files, as they were listed.
   * Why it could not be read is said while it `isWanted`.
   */
  async function whole(entry: string, path: string, isWanted: () => boolean, digest?: string): Promise<{ bytes: Uint8Array<ArrayBuffer>; revision: number } | "changed" | undefined> {
    const parts: Uint8Array<ArrayBuffer>[] = [];
    let revision: number | undefined;
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const of: string | undefined = digest;
      const answer = await page.does(() => kernel.call("entry.inspect", { entry, file: path, ...(start > 0 ? { from: start } : {}), ...(of ? { digest: of } : {}) }).catch(replaced), "That file could not be read.", (sentence) => void (isWanted() && page.say(sentence)));
      if (!isWanted()) return undefined;
      if (!answer || answer === "changed") return answer;
      let piece;
      if ("file" in answer) {
        piece = answer.file;
        if (piece.revision !== (revision ??= piece.revision)) return "changed";
      } else if ("held" in answer) {
        piece = answer.held;
        digest = piece.digest;
      } else return undefined;
      parts.push("text" in piece.content ? new TextEncoder().encode(piece.content.text) : fromBase64(piece.content.base64));
      from = piece.next;
    }
    return { bytes: joined(parts), revision: revision ?? 0 };
  }

  /** How the build stands, asked again until it has ended: what else is on the page stays as it is. */
  function building(build: Build): HTMLElement {
    clearTimeout(waits);
    const mine = ++followed;
    const state = el("span", { role: "status" }, stands(build));
    const look = button("Show the new version", read, { hidden: "" });
    const follow = async () => {
      const answer = await kernel.call("entry.inspect", { entry: named }).catch(() => undefined);
      if (over || mine !== followed) return;
      const now = answer && "entry" in answer ? answer.entry.build : undefined;
      if (now && now.build !== build.build) return;
      if (now) state.textContent = stands(now);
      if (!now || goesOn(now)) waits = setTimeout(follow, ASKED_EVERY);
      else look.hidden = now.state !== "built";
    };
    if (goesOn(build)) waits = setTimeout(follow, ASKED_EVERY);
    return row(build.entry, state, button("Log", () => log(build.build)), look);
  }

  const logged = el("pre", { class: "log", hidden: "" });
  async function log(build: string): Promise<void> {
    logged.replaceChildren();
    logged.hidden = false;
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const answer = await page.does(() => kernel.call("entry.inspect", { entry: named, log: build, ...(start > 0 ? { from: start } : {}) }));
      if (!answer || !("log" in answer)) return;
      logged.append(answer.log.text);
      from = answer.log.next;
    }
  }

  function sources(entry: string, { files, more, revision }: NonNullable<Inspected["source"]>, latest?: string): HTMLElement {
    const open = el("div", { class: "editor" });
    const list = el("div", { class: "rows" }, ...files.map((file) => row(file.path, bytes(file.bytes), button("Edit", () => edit(file.path)), page.act("source.write", { entry, path: file.path, at: revision, remove: true }, read, "Remove"))));
    const next = button("More", async () => {
      const after = files.at(-1)?.path;
      const answer = await page.does(() => kernel.call("entry.inspect", { entry, ...(after ? { after } : {}) }));
      if (answer && "entry" in answer && answer.entry.source?.revision !== revision) return read();
      if (answer && "entry" in answer && answer.entry.source) open.parentElement?.replaceWith(sources(entry, { ...answer.entry.source, files: [...files, ...answer.entry.source.files] }, latest));
    });
    next.hidden = !more;
    /** Which file was opened last: one that comes later takes the place of none. */
    let editing = 0;
    const close = () => {
      editing++;
      open.replaceChildren();
    };
    async function edit(path: string): Promise<void> {
      const mine = ++editing;
      const file = await whole(entry, path, () => !over && mine === editing);
      if (!file) return;
      if (file === "changed") return page.say("It changed while it was read. Open it again.");
      const text = textOf(file.bytes, true);
      if (text === undefined) return page.say("That file is not text.");
      const area = el("textarea", { rows: "16", class: "source", "aria-label": path, spellcheck: "false" });
      area.value = text;
      const save = button("Save", async () => {
        const answer = await page.does(() => kernel.call("source.write", { entry, path, at: file.revision, content: { text: area.value } }));
        if (answer && "changed" in answer) return page.say("It was changed elsewhere since you opened it. Open it again: what you wrote is still here to copy.");
        if (answer) await read();
        return undefined;
      });
      open.replaceChildren(el("h3", {}, path), area, el("div", { class: "acts" }, save, button("Close", close)));
      open.scrollIntoView({ block: "nearest" });
      area.focus({ preventScroll: true });
    }
    const added = page.form("source.write", [{ name: "path", like: "src/lib.rs" }, { name: "content", kind: "long" }], ({ path, content }) => ({ entry, path, at: revision, content: { text: content } }), read, "New file");
    const check = button("Check this source", async () => {
      const answer = await page.does(() => kernel.call("build.validate", { entry }));
      if (!answer) return;
      if ("valid" in answer) page.feedback(`It can be built as ${answer.valid.entry}. The version is what cyfr-manifest.json says.`);
      else page.say(answer.invalid.message);
    });
    if (revision === 0) {
      const begin = button("Begin with an example", async () => {
        if (await write(ground, page, entry, starter(entry, latest && raised(latest)), 0)) await read();
      });
      return part("Source", el("p", { class: "quiet" }, "It has no source here. What you write is built into a new version, and the ones that are stored stay as they are."), !isTincture(entry) && el("div", { class: "acts" }, begin), added);
    }
    const compile = page.form("build.compile", isTincture(entry) || isScroll(entry) ? [] : [{ name: "libraries", optional: true, like: "r:local.http:2.0.4" }], ({ libraries }) => ({ entry, ...(libraries ? { libraries: several(libraries) } : {}) }), read);
    return part("Source", list, next, open, added, el("div", { class: "acts" }, check), compile);
  }

  void read();
  return {
    element: page.element,
    end() {
      over = true;
      clearTimeout(waits);
      pictures.end();
    },
  };
}
