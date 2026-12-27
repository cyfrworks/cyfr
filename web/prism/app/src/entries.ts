// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The reagents and tinctures a person has: finding one, its versions, what
// it is built from, and making one.

import type { EntryInspectAnswer } from "./gen/entry.ts";
import { type View, button, el } from "./dom.ts";
import { type Ground, Page, bytes, facts, part, row, several, when } from "./parts.ts";

type Inspected = Extract<EntryInspectAnswer, { entry: unknown }>["entry"];
const isTincture = (entry: string) => entry.startsWith("t:");
const at = (entry: string, version: string) => `${entry.split(":").slice(0, 2).join(":")}:${version}`;

export function entries(ground: Ground): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Entries", "The reagents and tinctures you have.");
  const text = el("input", { type: "search", placeholder: "Find", "aria-label": "Find an entry" });
  const kind = el("select", { "aria-label": "Which kind" }, ...[["", "All"], ["tincture", "Tinctures"], ["reagent", "Reagents"]].map(([value, label]) => el("option", { value }, label)));
  const found = page.list(
    async (after) => {
      const { entries } = await kernel.call("entry.search", {
        ...(after ? { after } : {}),
        ...(text.value.trim() ? { text: text.value.trim() } : {}),
        ...(kind.value ? { kind: kind.value as "tincture" | "reagent" } : {}),
      });
      return { items: entries.entries, next: entries.more ? entries.entries.at(-1)?.entry : undefined };
    },
    ({ entry, description, active, origin }) =>
      row(entry, [active ?? "no version in use", origin, description].filter(Boolean).join(" · "), isTincture(entry) && button("Open", () => ground.open(entry)), button("Details", () => go({ page: "entries", entry }))),
    "Nothing found.",
  );
  let waits: ReturnType<typeof setTimeout> | undefined;
  text.addEventListener("input", () => {
    clearTimeout(waits);
    waits = setTimeout(() => void found.again(), 250);
  });
  kind.addEventListener("change", () => void found.again());
  const toolchains = page.list(
    async () => ({ items: (await kernel.call("build.toolchains", {})).toolchains.toolchains }),
    ({ name, digest }) => row(name, digest),
    "This CYFR builds nothing.",
  );
  page.add(
    el("div", { class: "acts" }, text, kind),
    found.element,
    page.form("entry.pull", [{ name: "entry", like: "t:example.com.name:1.0.0" }, { name: "registry", optional: true, like: "https://registry.example" }], ({ entry, registry }) => ({ entry, ...(registry ? { registry } : {}) }), () => found.again(), "Get an entry from a registry"),
    part("Toolchains", toolchains.element),
  );
  return { element: page.element, end: () => clearTimeout(waits) };
}

export function entry(ground: Ground, named: string): View {
  const { kernel, go } = ground;
  const page = new Page(ground, named);
  const about = el("div", {}, el("p", { class: "quiet" }, "Reading…"));
  page.add(button("All entries", () => go({ page: "entries" })), about);

  const read = async () => {
    const answer = await page.does(() => kernel.call("entry.inspect", { entry: named }), "That could not be read.");
    if (answer && "entry" in answer) about.replaceChildren(...drawn(answer.entry));
  };
  const input = (fields: object) => fields as Record<string, unknown>;

  function drawn({ entry, active, offered, follows, origin, build, described, source, versions, changes }: Inspected): HTMLElement[] {
    const using = active ? at(entry, active) : undefined;
    const parts = [
      facts({ in_use: active ?? "none", newer: offered, follows, origin }),
      el("div", { class: "acts" }, isTincture(entry) && button("Open", () => ground.open(entry)), offered !== undefined && page.act("entry.activate", { entry: at(entry, offered) }, read, `Use ${offered}`), page.act("entry.remove", { entry }, () => go({ page: "entries" }))),
      part("Versions", ...versions.map(({ version, digest, origin, stored_at }) => row(version, `${origin}, ${when(stored_at)}, ${digest.slice(0, 19)}…`, version !== active && page.act("entry.activate", { entry: at(entry, version) }, read), page.act("entry.publish", { entry: at(entry, version) }, () => page.say("Published."))))),
    ];
    if (described) parts.push(part("What it says of itself", facts(described.manifest)));
    if (changes) parts.push(part("Changed defaults", facts(changes)));
    if (using) parts.push(page.form("entry.activate", [{ name: "changes", kind: "json", value: changes ? JSON.stringify(changes, null, 2) : "{}" }], ({ changes }) => ({ entry: using, changes }), read, "Change its defaults"));
    if (using && !isTincture(entry)) {
      parts.push(page.form("run.start", [{ name: "function", like: "api#fetch" }, { name: "input", kind: "json", value: "{}" }], ({ function: called, input: given }) => ({ entry: using, function: called, input: input(given) }), ({ started }) => go({ page: "automation", run: started.run })));
      const functions = el("div", {});
      const show = async () => {
        const answer = await page.does(() => kernel.call("entry.inspect", { entry: using, functions: true }));
        if (answer && "functions" in answer) functions.replaceChildren(el("pre", {}, JSON.stringify(answer.functions.document, null, 2)));
      };
      parts.push(part("Functions", button("Show its functions", show), functions));
    }
    parts.push(page.form("entry.fork", [{ name: "into", like: `${entry[0]}:local.mine` }], ({ into }) => ({ entry: using ?? entry, into }), ({ forked }) => go({ page: "entries", entry: forked.entry })));
    if (build) parts.push(part("Last build", row(build.entry, [build.state, build.reason].filter(Boolean).join(": "), button("Log", () => log(build.build))), logged));
    if (source) parts.push(sources(entry, source));
    return parts;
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

  function sources(entry: string, { files, more, revision }: NonNullable<Inspected["source"]>): HTMLElement {
    const open = el("div", {});
    const list = el("div", { class: "rows" }, ...files.map((file) => row(file.path, bytes(file.bytes), button("Edit", () => edit(file.path)), page.act("source.write", { entry, path: file.path, at: revision, remove: true }, read, "Remove"))));
    const next = button("More", async () => {
      const after = files.at(-1)?.path;
      const answer = await page.does(() => kernel.call("entry.inspect", { entry, ...(after ? { after } : {}) }));
      if (answer && "entry" in answer && answer.entry.source) open.parentElement?.replaceWith(sources(entry, { ...answer.entry.source, files: [...files, ...answer.entry.source.files] }));
    });
    next.hidden = !more;
    async function edit(path: string): Promise<void> {
      let text = "";
      let seen = revision;
      for (let from: number | undefined = 0; from !== undefined; ) {
        const start: number = from;
        const answer = await page.does(() => kernel.call("entry.inspect", { entry, file: path, ...(start > 0 ? { from: start } : {}) }));
        if (!answer || !("file" in answer)) return;
        if (!("text" in answer.file.content)) return page.say("That file is not text.");
        text += answer.file.content.text;
        seen = answer.file.revision;
        from = answer.file.next;
      }
      const area = el("textarea", { rows: "16", class: "source", "aria-label": path, spellcheck: "false" });
      area.value = text;
      const save = button("Save", async () => {
        const answer = await page.does(() => kernel.call("source.write", { entry, path, at: seen, content: { text: area.value } }));
        if (answer && "changed" in answer) return page.say("It was changed elsewhere since you opened it. Open it again: what you wrote is still here to copy.");
        if (answer) await read();
        return undefined;
      });
      open.replaceChildren(el("h3", {}, path), area, el("div", { class: "acts" }, save, button("Close", () => open.replaceChildren())));
    }
    const write = page.form("source.write", [{ name: "path", like: "src/lib.rs" }, { name: "content", kind: "long" }], ({ path, content }) => ({ entry, path, at: revision, content: { text: content } }), read, "New file");
    const check = button("Check this source", async () => {
      const answer = await page.does(() => kernel.call("build.validate", { entry }));
      if (answer) page.say("valid" in answer ? `It can be built, with ${answer.valid.toolchain}.` : answer.invalid.message);
    });
    const compile = page.form("build.compile", [{ name: "version", label: "As version", like: "0.1.0" }, { name: "libraries", optional: true, like: "r:local.http:2.0.4" }], ({ version, libraries }) => ({ entry: at(entry, version), ...(libraries ? { libraries: several(libraries) } : {}) }), read);
    return part("Source", list, next, open, write, el("div", { class: "acts" }, check), compile);
  }

  void read();
  return { element: page.element };
}
