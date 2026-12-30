// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The reagents, tinctures and scrolls a person has: finding one, its versions,
// what it is built from, and making one.

import { Pictures, fromBase64, joined, textOf } from "./blobs.ts";
import { type View, button, el } from "./dom.ts";
import { preview } from "./files.ts";
import type { Build } from "./gen/build.ts";
import type { EntryInspectAnswer, Origin } from "./gen/entry.ts";
import { Refused } from "./kernel.ts";
import { type Ground, Page, type There, bytes, facts, part, pill, row, several, when } from "./parts.ts";
import { published } from "./published.ts";
import { there, whole } from "./there.ts";

type Inspected = Extract<EntryInspectAnswer, { entry: unknown }>["entry"];
const isTincture = (entry: string) => entry.startsWith("t:");
const isScroll = (entry: string) => entry.startsWith("s:");
/** Where a version of an entry came from. */
const CAME: Record<Origin, string> = { seed: "came with CYFR", built: "built here", pulled: "from a registry", forked: "made from another" };
/** How a build stands, in a sentence that goes on or ends. */
const BUILDS: Record<Build["state"], string> = { queued: "The build is waiting for its turn", running: "The build is under way", built: "It is built", refused: "It could not be built" };
/** What switching an entry off comes to, and what choosing a version again does not bring back. */
const SWITCHED_OFF = "It is not used until you choose a version again, unless something names one of its versions exactly. Every approval to activate it is forgotten for good. A version you choose again is kept: newer ones are offered, and no release changes it by itself.";
const kindOf = (value: unknown) => (value === null ? "null" : Array.isArray(value) ? "list" : typeof value);
/** Said where a version is another than the one whose files were being read. */
const REMADE = "This version was removed and made again meanwhile. This is what it holds now.";
/** What a version that is another by now is refused with. */
const replaced = (error: unknown): "changed" => {
  if (error instanceof Refused && error.refusal.reason === "version_replaced") return "changed";
  throw error;
};
const at = (entry: string, version: string) => `${entry.split(":").slice(0, 2).join(":")}:${version}`;

export function entries(ground: Ground): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Entries", "Find reagents and scrolls and choose the versions you use.");
  const text = el("input", { type: "search", placeholder: "Find an entry", "aria-label": "Find an entry" });
  const kind = el("select", { "aria-label": "Entry kind" }, ...[["", "All kinds"], ["reagent", "Reagents"], ["scroll", "Scrolls"]].map(([value, label]) => el("option", { value }, label)));
  const found = page.list(
    async (after) => {
      const { entries } = await kernel.call("entry.search", {
        ...(after ? { after } : {}),
        ...(text.value.trim() ? { text: text.value.trim() } : {}),
        ...(kind.value ? { kind: kind.value as "reagent" | "scroll" } : {}),
      });
      return { items: entries.entries, next: entries.more ? entries.entries.at(-1)?.entry : undefined };
    },
    ({ entry, description, active, origin }) =>
      row(
        el("span", { class: "mono" }, entry),
        el("span", { class: "metadata" },
          pill(isScroll(entry) ? "Scroll" : isTincture(entry) ? "Tincture" : "Reagent"),
          el("span", { class: "numeric" }, active ?? "No active version"),
          el("span", {}, CAME[origin]),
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
  page.actions(pull);
  page.add(
    el(
      "div",
      { class: "page-columns" },
      el("div", {},
        part("Installed entries", el("p", { class: "quiet" }, "A reagent is a small program that CYFR runs for you. A scroll is a set of instructions that your Aqua and your programs read."), el("div", { class: "acts filter-bar", role: "group", "aria-label": "Filter entries" }, text, kind), found.element),
        published(page, () => found.again()),
      ),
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
  /** The entry itself, whatever it was asked for by. */
  let own = named;
  const read = async () => {
    const answer = await page.does(() => kernel.call("entry.inspect", { entry: named }), "This entry could not be read.");
    if (answer && "entry" in answer) {
      own = answer.entry.entry;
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
        el("span", {}, CAME[origin]),
        el("span", { class: "numeric" }, when(stored_at)),
        el("code", { title: digest }, `${digest.slice(0, 19)}…`),
      ),
      isScroll(entry) && button("Its files", () => reader.replaceChildren(held(at(entry, version)))),
      version !== active && page.act("entry.activate", { entry: at(entry, version) }, read),
    ));
    const parts = [
      part(
        "Active version",
        facts({ version: active ?? "—", newer: offered, follows, where_from: origin && CAME[origin] }),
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
    if (changes) {
      // What another version has and this one has not, or as another kind of value, does nothing here.
      const own = (described?.manifest.defaults ?? {}) as Record<string, unknown>;
      const idle = Object.keys(changes).filter((name) => !Object.hasOwn(own, name) || kindOf(own[name]) !== kindOf(changes[name]));
      parts.push(part("Changed defaults", facts(changes), described !== undefined && idle.length > 0 && el("p", { class: "quiet" }, `Not used by version ${described.version}: ${idle.join(", ")}.`)));
    }
    // A scroll has no defaults, and nothing runs one.
    if (using && !isScroll(entry)) parts.push(page.form("entry.activate", [{ name: "changes", kind: "json", value: changes ? JSON.stringify(changes, null, 2) : "{}" }], ({ changes }) => ({ entry: using, changes }), read, "Change its defaults", undefined, { of: () => entry }));
    if (using) parts.push(page.form("entry.deactivate", [], () => ({ entry }), read, undefined, SWITCHED_OFF, { of: () => entry }));
    if (using && !isTincture(entry) && !isScroll(entry)) {
      parts.push(page.form("run.start", [{ name: "function", like: "api#fetch" }, { name: "input", kind: "json", value: "{}" }], ({ function: called, input: given }) => ({ entry: using, function: called, input: input(given) }), ({ started }) => go({ page: "automation", run: started.run }), undefined, undefined, { of: () => entry, ended: () => "The run was started." }));
      const functions = el("div", {});
      const show = async () => {
        const answer = await page.does(() => kernel.call("entry.inspect", { entry: using, functions: true }));
        if (answer && "functions" in answer) functions.replaceChildren(el("pre", {}, JSON.stringify(answer.functions.document, null, 2)));
      };
      parts.push(part("Functions", button("Show its functions", show), functions));
    }
    parts.push(page.form("entry.fork", [{ name: "into", like: `${entry[0]}:local.mine` }], ({ into }) => ({ entry: using ?? entry, into }), ({ forked }) => go({ page: "entries", entry: forked.entry }), undefined, undefined, { of: () => entry }));
    if (build) parts.push(part("Last build", row(build.entry, [build.state, build.reason].filter(Boolean).join(": "), button("Log", () => log(build.build))), logged));
    if (source) parts.push(sources(entry, source));
    parts.push(part("Remove entry", el("p", { class: "quiet" }, "Removes every stored version of this entry."), page.act("entry.remove", { entry }, () => go({ page: "entries" }))));
    return parts;
  }

  /** The picture that is open, if one is. */
  const pictures = new Pictures();
  /** The files of one version of a scroll. */
  const reader = el("div", {});
  let over = false;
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
      const file = await wholeHeld(version, path, isWanted, digest);
      if (!file || !isWanted()) return;
      if (file === "changed") return reader.replaceChildren(held(version, path));
      pictures.end();
      shown.replaceChildren(el("h3", {}, path), el("div", {}, ...preview(file, path, pictures, ground.asks)), el("div", { class: "acts" }, button("Close", close)));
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
   * A file of `version`, whole: every piece is of what the first was of. It is "changed" where that is there no more. `digest` is
   * of the version's files, as they were listed. Why it could not be read is said while it `isWanted`.
   */
  async function wholeHeld(version: string, path: string, isWanted: () => boolean, digest?: string): Promise<Uint8Array<ArrayBuffer> | "changed" | undefined> {
    const parts: Uint8Array<ArrayBuffer>[] = [];
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const of: string | undefined = digest;
      const answer = await page.does(() => kernel.call("entry.inspect", { entry: version, file: path, ...(start > 0 ? { from: start } : {}), ...(of ? { digest: of } : {}) }).catch(replaced), "That file could not be read.", (sentence) => void (isWanted() && page.say(sentence)));
      if (!isWanted()) return undefined;
      if (!answer || answer === "changed") return answer;
      if (!("held" in answer)) return undefined;
      const { content, next } = answer.held;
      digest = answer.held.digest;
      parts.push("text" in content ? new TextEncoder().encode(content.text) : fromBase64(content.base64));
      from = next;
    }
    return joined(parts);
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

  const pieceOf = (path: string) => async (from: number) => {
    const answer = await kernel.call("entry.inspect", { entry: own, file: path, ...(from > 0 ? { from } : {}) });
    if (!("file" in answer)) throw new Error("no file was read");
    return answer.file;
  };
  /** What is at `path` in the source, and else the revision that has nothing there. */
  async function stoodAt(path: string, says: (size: number) => string): Promise<There> {
    // The source is read before the path is: whatever comes there after that is of a later revision, and is not written over.
    const source = await kernel.call("entry.inspect", { entry: own });
    const now = await there({
      piece: pieceOf(path),
      says,
      send: "Write it all the same",
      unshown: (why) => ({ shown: [el("p", {}, `${why}, so it is not written over from here. Give yours another name, or remove that one first.`)] }),
    });
    return now ?? { revision: ("entry" in source && source.entry.source?.revision) || 0 };
  }
  /** A file of the source, as its home names both, by whichever way this page was come to. */
  const fileOf = (path: string) => `${own} ${path}`;
  // What a person is at in the source stays as they left it, however often what is around it is read again.
  const open = el("div", {});
  /** Which file is the last that was asked for to be edited. */
  let opening = 0;
  const write = page.form("source.write", [{ name: "path", like: "src/lib.rs", names: true }, { name: "content", kind: "long" }], ({ path, content }, over = 0) => ({ entry: own, path, at: over, content: { text: content } }), read, "New file", undefined, {
    of: ({ path }) => fileOf(path ?? ""),
    over: { there: ({ path }) => stoodAt(path, (size) => `There is a ${path} in this source already, ${bytes(size)}. Nothing was written, and what you filled in is still here.`), looksFirst: true },
  });
  const compile = page.form("build.compile", [{ name: "version", label: "As version", like: "0.1.0" }, { name: "libraries", optional: true, like: "r:local.http:2.0.4" }], ({ version, libraries }) => ({ entry: at(own, version), ...(libraries ? { libraries: several(libraries) } : {}) }), read, undefined, undefined, { of: () => own, ended: ({ build }) => BUILDS[build.state] + (build.reason ? `: ${build.reason}` : ".") });

  function sources(entry: string, source: NonNullable<Inspected["source"]>): HTMLElement {
    const list = el("div", { class: "rows" });
    let last: string | undefined;
    const next = button("More", async () => {
      next.disabled = true;
      const answer = await page.does(() => kernel.call("entry.inspect", { entry, ...(last ? { after: last } : {}) }));
      next.disabled = false;
      if (!answer || !("entry" in answer)) return;
      // The source is another by now: it is listed from its beginning.
      if (answer.entry.source?.revision !== source.revision) return read();
      add(answer.entry.source);
    });
    function add({ files, more, revision }: typeof source): void {
      list.append(...files.map(({ path, bytes: size }) => row(path, bytes(size), button("Edit", () => edit(path)), page.act("source.write", { entry, path, at: revision, remove: true }, read, "Remove"))));
      last = files.at(-1)?.path;
      next.hidden = !more;
    }
    add(source);
    async function edit(path: string): Promise<void> {
      const mine = ++opening;
      // Until another file is asked for, or the page is left: then it is read no further, and nothing is said of it.
      const isWanted = () => !over && mine === opening;
      const file = await page.does(() => whole(pieceOf(path), isWanted), "It changed while it was read. Open it again.", (sentence) => void (isWanted() && page.say(sentence)));
      if (!file || !isWanted()) return;
      const text = file.bytes && textOf(file.bytes, true);
      if (text === undefined) return page.say(file.bytes ? "That file is not text." : "That file is too long to edit here.");
      const editor = page.form("source.write", [{ name: "content", kind: "source", exact: true, label: path, value: text, optional: true }], ({ content = "" }, over = file.revision) => ({ entry, path, at: over, content: { text: content } }), () => (open.replaceChildren(), read()), `Edit ${path}`, undefined, {
        of: () => fileOf(path),
        send: "Save",
        over: { there: () => stoodAt(path, () => `${path} was changed elsewhere since you opened it. Nothing was written, and what you wrote is still here.`) },
      });
      editor.setAttribute("open", "");
      open.replaceChildren(editor);
    }
    const check = button("Check this source", async () => {
      const answer = await page.does(() => kernel.call("build.validate", { entry }));
      if (!answer) return;
      if ("valid" in answer) page.feedback(`It can be built, with ${answer.valid.toolchain}.`);
      else page.say(answer.invalid.message);
    });
    return part("Source", list, next, open, write, el("div", { class: "acts" }, check), compile);
  }

  void read();
  return {
    element: page.element,
    end() {
      over = true;
      pictures.end();
    },
  };
}
