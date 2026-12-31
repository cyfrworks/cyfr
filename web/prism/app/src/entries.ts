// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The reagents, tinctures and scrolls a person has: finding one, its versions,
// what it is built from, and making one.

import { Pictures } from "./blobs.ts";
import { words } from "./catalog.ts";
import { type Found, type View, button, copyButton, el, focuses, sure } from "./dom.ts";
import { replaced, whole } from "./entry-files.ts";
import { preview } from "./files.ts";
import type { Origin } from "./gen/entry.ts";
import { Refused } from "./kernel.ts";
import { type Ground, Missing, Page, bytes, facts, part, pill, row, when } from "./parts.ts";
import { got, published, unversioned } from "./published.ts";
import { type Inspected, fileOf, find, source, write } from "./source.ts";
import { MANIFEST, starter } from "./starters.ts";
import { starting } from "./starts.ts";
import { why } from "./thread.ts";

const isTincture = (entry: string) => entry.startsWith("t:");
const isScroll = (entry: string) => entry.startsWith("s:");
/** What is called local never leaves a home: the namespace of that name, which is all before the last dot of an entry's name, and none that only begins so. */
const isLocal = (entry: string) => {
  const name = entry.slice(2).split(":")[0] ?? "";
  return name.slice(0, name.lastIndexOf(".")) === "local";
};
/** Whether a version that came so is its person's to publish. */
const isMine = (origin: Origin) => origin === "built" || origin === "forked";
const LOCAL_STAYS = "What is called local never leaves this CYFR. To publish it, make a copy of your own under your namespace below: yourname.thing in the place of local.thing.";
/** Where a version of an entry came from. */
const CAME: Record<Origin, string> = { seed: "came with CYFR", built: "built here", pulled: "from a registry", forked: "made from another" };
/** What publishing is refused for, in a publisher's words where a reason is told otherwise to whoever gets an entry, or is in no catalog. */
const UNPUBLISHED: Record<string, string> = {
  destination_mismatch: "The credential chosen for this registry is not sent to publish. Store a publishing key under Credentials, as a registry login that is a publishing key, and choose it in Settings, under Registries.",
  registry_credential_missing: "Publishing needs a publishing key. Make one at the registry, store it under Credentials as a registry login that is a publishing key, and choose it in Settings, under Registries.",
  // The same call again, where the first is still at work or its answer was kept nowhere: what became of it is the registry's to say.
  answer_lost: "Whether this was published is not known. Look whether the registry has this version before you publish it again.",
  call_in_progress: "Your CYFR is still publishing this. Look whether the registry has this version in a minute, before you publish it again.",
  done_elsewhere: "Another window sent this, and what became of it is said there. Look whether the registry has this version before you publish it again.",
  signature_missing: "Paste the signature first: this namespace is held to a key here.",
  signature_refused: "This signature is not by the key the namespace is held to, or not of this digest. Sign the digest shown here with that key.",
};
const unpublished = (error: unknown): string => (error instanceof Refused ? (UNPUBLISHED[error.refusal.reason] ?? why(error, "")) : "That could not be published.");
/** The two lines that sign the release of `digest` with a key of its person's own, outside CYFR: an in-toto statement of the digest, and `cosign` over it. */
const signs = (digest: string): string =>
  `printf '%s' '{"_type":"https://in-toto.io/Statement/v1","subject":[{"digest":{"sha256":"${digest.replace(/^sha256:/, "")}"}}],"predicateType":"https://sigstore.dev/cosign/sign/v1","predicate":{}}' > release.json\ncosign attest-blob --key cosign.key --statement release.json --bundle release.sigstore.json --new-bundle-format --use-signing-config=false --tlog-upload=false --yes`;

/** What switching an entry off comes to, and what choosing a version again does not bring back. */
const SWITCHED_OFF = "It is not used until you choose a version again, unless something names one of its versions exactly, and what starts it by itself is paused. Every approval to activate it is forgotten for good, and so is what you always allowed it. A version you choose again is kept: newer ones are offered, and no release changes it by itself.";
/** What goes with an entry that is removed, and with one of which no version was ever stored. */
const REMOVED = "Removes every stored version of this entry, its source, its builds and every approval you gave for it. What starts it by itself is paused.";
const REMOVED_UNBUILT = "Removes its source, its builds and every approval you gave for it.";
/** Said where a version is another than the one whose files were being read. */
const REMADE = "This version was removed and made again meanwhile. This is what it holds now.";
/** What a copy of an entry is, by the kind of entry. */
const COPIED = "It has a name of your own and stays as it is until you change it.";
const COPIED_REAGENT = "It has a name of your own and does what this one does. A copy brings no source: to change what it does, you write its source.";
const at = (entry: string, version: string) => `${unversioned(entry)}:${version}`;

/** What of `defaults` may be changed, and how that is written. */
function changeable(defaults: Record<string, unknown>): string {
  // What was changed for another version is taken back here too.
  if (Object.keys(defaults).length === 0) return "Write {} to go back to what it ships with. What you changed before is taken away then.";
  const short = (value: unknown) => {
    const text = JSON.stringify(value);
    return text.length > 60 ? `${text.slice(0, 60)}…` : text;
  };
  const each = Object.entries(defaults).map(([name, value]) => `${name} (${short(value)})`);
  return `What it has: ${each.join(", ")}. Write each you want otherwise, by its name, and keep every change that is to stay: one you take out has the value it ships with again.`;
}

export function entries(ground: Ground): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Entries", "Find reagents and scrolls and choose the versions you use.", "Open Details beside an entry to choose the version you use. What is not here you can get from a registry below, or write yourself.");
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
          origin === undefined ? pill("Not built yet", "warn") : el("span", { class: "numeric" }, active ?? "No active version"),
          origin && el("span", {}, CAME[origin]),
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
    async () => {
      const said = await kernel.call("build.toolchains", {});
      return "toolchains" in said ? { items: said.toolchains.toolchains } : { items: [], says: "Known while something of yours is built or run, and shortly after. You can build at any time." };
    },
    ({ name, digest }) => row(name, el("code", { title: digest }, `${digest.slice(0, 19)}…`)),
    "This CYFR has no build toolchains.",
  );
  const pull = page.form("entry.pull", [{ name: "entry", like: "Entry reference and version" }, { name: "registry", optional: true, like: "https://registry.example" }], ({ entry, registry }) => ({ entry, ...(registry ? { registry } : {}) }), (done) => (got(page, done), found.again()), "Get an entry from a registry");
  pull.classList.add("primary");
  const own = ({ kind, name }: Record<string, string>) => {
    if (!/^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/.test(name ?? "")) throw new Missing("A name has lowercase letters, digits and hyphens, as in my-thing.");
    return `${kind}:local.${name}`;
  };
  let begun = "";
  const start = page.form(
    "source.write",
    [
      { name: "kind", label: "What", kind: "choice", names: true, options: [["r", "A reagent, a small program CYFR runs"], ["s", "A scroll, files a program reads"]] },
      { name: "name", label: "Name", like: "my-thing", names: true },
    ],
    (filled) => {
      begun = own(filled);
      const [[path, text]] = starter(begun);
      return { entry: begun, at: 0, path, content: { text } };
    },
    async (done) => {
      const entry = begun;
      if (!("written" in done) || (await write(ground, page, entry, starter(entry).slice(1), done.written.revision))) go({ page: "entries", entry });
    },
    "Write your own",
    "It begins with an example that builds as it is, and you change it from there.",
    {
      of: ({ kind, name }) => fileOf(`${kind}:local.${name}`, MANIFEST),
      over: {
        // One that is there is opened, and nothing of it is begun again.
        looksFirst: true,
        async there(filled) {
          const entry = own(filled);
          if (!(await find(ground, entry))) return { revision: 0 };
          go({ page: "entries", entry });
          return { revision: 0, now: { says: `You have ${entry} already. Nothing of it was changed.`, shown: [button("Open it", () => go({ page: "entries", entry }))] } };
        },
      },
    },
  );
  page.actions(pull, start);
  page.add(
    el(
      "div",
      { class: "page-columns" },
      el("div", {},
        part("Installed entries", el("p", { class: "quiet" }, "A reagent is a small program that CYFR runs for you. A scroll is a set of instructions for a program that your Aqua thinks with."), el("div", { class: "acts filter-bar", role: "group", "aria-label": "Filter entries" }, text, kind), found.element),
        published(page, () => found.again()),
      ),
      part("Toolchains", toolchains.element),
    ),
  );
  return { element: page.element, anew: () => page.anew(), end: () => clearTimeout(waits) };
}

/** What to do first on the page of an entry, by its kind and whether a version of it is in use. */
const HELPS = {
  reagent: { used: "Press Show its functions to see what it does and what each takes, and run one with Run.", unused: "It runs once one of its versions is in use: choose one under Versions." },
  scroll: {
    used: "Press Its files to read a version. The one in use goes to your Aqua where it thinks with a program that takes scrolls.",
    unused: "Press Its files to read a version. None is in use: Use this version gives it to your Aqua where it thinks with a program that takes scrolls.",
  },
};

export function entry(ground: Ground, named: string): View {
  const { kernel, go } = ground;
  const page = new Page(ground, named);
  const about = el("div", { class: "detail-content" }, el("p", { class: "quiet", role: "status" }, "Reading the entry…"));
  page.actions(button("All entries", () => go({ page: "entries" }), { class: "back-link" }));
  page.add(about);

  let shown = false;
  /** Which reading of the entry is the last: one before it draws nothing and says nothing, however late it is answered. */
  let readings = 0;
  /** The defaults of the version in use, which may be another than the one this page describes. A scroll has none. */
  const defaults = async ({ entry, active, described }: Inspected, say: (sentence: string) => void): Promise<Record<string, unknown>> => {
    if (active === undefined || isScroll(entry)) return {};
    let used = described;
    if (used?.version !== active) {
      const answer = await page.does(() => kernel.call("entry.inspect", { entry: at(entry, active) }), "Which defaults it has could not be read. Open the page again to change them.", say);
      used = answer && "entry" in answer ? answer.entry.described : undefined;
    }
    return (used?.manifest as { defaults?: Record<string, unknown> } | undefined)?.defaults ?? {};
  };
  const read = async () => {
    const mine = ++readings;
    const isLast = () => !over && mine === readings;
    const say = (sentence: string) => void (isLast() && page.say(sentence));
    const answer = await page.does(() => kernel.call("entry.inspect", { entry: named }), "This entry could not be read.", say);
    if (!isLast()) return;
    if (answer && "entry" in answer) {
      const offered = await defaults(answer.entry, say);
      if (!isLast()) return;
      about.replaceChildren(...drawn(answer.entry, offered));
      shown = true;
    } else if (!shown) {
      about.replaceChildren(button("Try again", read));
    }
  };
  const written = source(ground, page, named, () => read());
  const input = (fields: object) => fields as Record<string, unknown>;

  /** Where a release that has to be signed says how, and takes its signature. */
  const signing = el("div", { class: "signing" });
  /**
   * A button that publishes a version of its person's own. Its first press sends nothing: the home says where the
   * release would go and what it hashes to. The second asks for that digest to be published, which its person signs
   * for on the kernel's card. A namespace that is held to a key here is signed first, outside CYFR: the first press
   * then shows how, and takes the signature for the next.
   */
  function publishes(named: string, version: string): HTMLElement {
    type Shown = { registry: string; digest: string; signature?: string };
    /** The release that is being signed, by its digest, and where its signature is pasted. */
    let waits: { digest: string; field: HTMLTextAreaElement } | undefined;
    /** Shows how the release of `digest` is signed, with a place for its signature, under what `says` why it is asked for. */
    const asks = (digest: string, says: string) => {
      const lines = signs(digest);
      const field = el("textarea", { rows: "6", class: "source", spellcheck: "false", "aria-label": "Signature", placeholder: "What release.sigstore.json holds" });
      waits = { digest, field };
      signing.replaceChildren(
        el("p", { role: "status" }, says),
        el("p", {}, el("code", {}, "cosign"), " comes from sigstore.dev, and ", el("code", {}, "cosign generate-key-pair"), " makes cosign.key, and cosign.pub for whoever holds this namespace to it."),
        el("p", {}, "The release’s digest, which is what you sign: ", el("code", {}, digest)),
        el("div", { class: "code" }, el("pre", {}, el("code", {}, lines)), copyButton("Copy these lines", () => ground.asks.copy(lines))),
        el("p", {}, "Paste what release.sigstore.json holds, then press Publish this again."),
        field,
      );
      focuses(field);
    };
    const look = async (): Promise<Found<Shown>> => {
      const asked = await kernel.call("entry.inspect", { entry: named, release: {} }).catch((error: unknown) => ({ trouble: unpublished(error) }));
      if ("trouble" in asked) return asked;
      if (!("release" in asked)) return { trouble: "That could not be read. Nothing was published." };
      const { registry, digest, to_sign } = asked.release;
      const signed = waits?.field.isConnected ? waits : undefined;
      const pasted = signed?.field.value.trim() ?? "";
      // What was being signed is no longer what would be public, or is signed no more: the step begins anew, and says what became of what was pasted.
      if (signed && !to_sign) {
        return {
          instead() {
            waits = undefined;
            signing.replaceChildren(el("p", { role: "status" }, `This namespace is held to no key here any more, so version ${version} is published without a signature${pasted === "" ? "" : ", and what you pasted is not sent"}. Press Publish this again if that is what you want.`));
          },
        };
      }
      if (signed && signed.digest !== digest) return { instead: () => asks(digest, `Version ${version} is another release by now${pasted === "" ? "" : ", so what you pasted signs the one before and was taken out"}. Sign this one with the key the namespace is held to, on your own machine:`) };
      if (to_sign && pasted === "") return { instead: () => asks(digest, `Version ${version} is signed before it is published: this namespace is held to a key here. Sign it with that key, on your own machine:`) };
      const comes = `Version ${version} goes to ${registry} as ${digest}${to_sign ? ", with your signature beside it" : ", unsigned"}. That is the release’s digest. ${words("entry.publish").sentence} Your CYFR asks you to sign for it, on a card that says the same.`;
      return { label: "Make it public", seen: { registry, digest, ...(to_sign ? { signature: pasted } : {}) }, comes };
    };
    const run = async ({ registry, digest, signature: signed }: Shown) => {
      page.feedback("");
      try {
        const done = await kernel.call("entry.publish", { entry: named, registry, digest, ...(signed === undefined ? {} : { signature: signed }) });
        if (!("published" in done)) return page.say("That could not be read. Look whether the registry has it before you publish it again.");
        waits = undefined;
        signing.replaceChildren();
        page.feedback(`Version ${version} is public at ${done.published.registry} as ${done.published.digest}${done.published.signed ? ", with its signature beside it." : ". You sent no signature this time."}`);
      } catch (error) {
        // It is signed for on the kernel's card, which says what comes of it once that is done.
        page.say(error instanceof Refused && error.refusal.class === "confirmation_required" ? "Your CYFR asks you to sign for this. It is published once you do." : unpublished(error));
      }
    };
    return sure("Publish this", run, { look, reads: "Reading what would be public…" });
  }

  function drawn(inspected: Inspected, defaults: Record<string, unknown>): HTMLElement[] {
    const { entry, active, offered, follows, origin, described, versions, changes, unused } = inspected;
    const using = active ? at(entry, active) : undefined;
    // One that is not built yet says what to do itself, and of a tincture there is nothing to do first.
    const kind = versions.length === 0 || isTincture(entry) ? undefined : isScroll(entry) ? "scroll" : "reagent";
    page.helps(kind && HELPS[kind][active === undefined ? "unused" : "used"]);
    const stored = versions.map(({ version, digest, origin, stored_at }) => row(
      version,
      el("span", { class: "metadata" },
        version === active && pill("In use"),
        el("span", {}, CAME[origin]),
        el("span", { class: "numeric" }, when(stored_at)),
        el("span", {}, "Stored as ", el("code", { title: digest }, `${digest.slice(0, 19)}…`)),
      ),
      isScroll(entry) && button("Its files", () => reader.replaceChildren(held(at(entry, version)))),
      version !== active && page.act("entry.activate", { entry: at(entry, version) }, read),
      isMine(origin) && !isLocal(entry) && publishes(at(entry, version), version),
    ));
    // It was written, and never built.
    const isUnbuilt = versions.length === 0 && origin === undefined;
    const parts = isUnbuilt ? [part("Not built yet", el("p", { class: "quiet" }, "It is used once you built it and chose the version. “Build this” is under Source."))] : [
      part(
        "Active version",
        facts({ version: active ?? "—", newer: offered, follows, where_from: origin && CAME[origin] }),
        offered !== undefined && page.act("entry.activate", { entry: at(entry, offered) }, read, `Use ${offered}`),
      ),
      part("Versions", el("div", { class: "rows" }, ...stored, stored.length === 0 && el("p", { class: "quiet" }, "No versions are stored.")), isLocal(entry) && versions.some(({ origin }) => isMine(origin)) && el("p", { class: "quiet" }, LOCAL_STAYS), signing),
    ];
    if (isScroll(entry)) {
      opened++;
      reader.replaceChildren(...(described ? [held(at(entry, described.version))] : []));
      parts.push(reader);
    }
    if (described) parts.push(part("What it says of itself", facts(described.manifest)));
    if (changes) {
      const idle = (unused ?? []).map(({ default: name, address, version }) => el("p", { class: "quiet" },
        `Version ${active}, which is in use, ${address ? `does not send to your ${name}: it has an address of its own` : `does not use your ${name}`}. ${version ? `Version ${version} does${address ? " send there" : ""}.` : address ? "No version here can send to what you wrote. Write https:// and the name of a host, with a path if it needs one, and no port." : "No version here does."}`));
      parts.push(part("Changed defaults", facts(changes), ...idle));
    }
    if (using && (Object.keys(defaults).length > 0 || changes)) parts.push(page.form("entry.activate", [{ name: "changes", kind: "json", value: changes ? JSON.stringify(changes, null, 2) : "{}" }], ({ changes }) => ({ entry: using, changes }), read, "Change its defaults", changeable(defaults), { of: () => entry }));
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
    const copied = using ?? (versions[0] && at(entry, versions[0].version));
    if (copied) parts.push(page.form("entry.fork", [{ name: "into", like: `${entry[0]}:local.mine` }], ({ into }) => ({ entry: copied, into }), ({ forked }) => go({ page: "entries", entry: forked.entry }), undefined, isTincture(entry) || isScroll(entry) ? COPIED : COPIED_REAGENT, { of: () => entry }));
    parts.push(...written.draw(inspected));
    parts.push(part("Remove entry", el("p", { class: "quiet" }, isUnbuilt ? REMOVED_UNBUILT : REMOVED), !isUnbuilt && !isScroll(entry) && started(entry), page.act("entry.remove", { entry }, () => go({ page: "entries" }))));
    return parts;
  }

  /** Names what is paused as `entry` is removed, once that is read. */
  function started(entry: string): HTMLElement {
    const said = el("p", { class: "quiet", role: "status" }, "Reading what starts it…");
    const says = (sentence: string) => void (said.textContent = sentence);
    starting(kernel, entry).then(
      (names) => says(names.length === 0 ? "Nothing starts it by itself now." : `What starts it now: ${names.join(", ")}.`),
      () => says("What starts it could not be read. Automation lists it."),
    );
    return said;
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
    const show = async (path: string, called: string, note = "") => {
      const read = ++reading;
      const isWanted = () => !over && mine === opened && read === reading;
      const file = await whole(kernel, page, version, path, isWanted, digest);
      if (!file || !isWanted()) return;
      if (file === "changed") return reader.replaceChildren(held(version, path));
      pictures.end();
      shown.replaceChildren(el("h3", {}, called), el("div", {}, ...preview(file, path, pictures, ground.asks)), el("div", { class: "acts" }, button("Close", close)));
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
        if (again !== undefined) void show(again, again, REMADE);
        again = undefined;
        return { items: files?.files ?? [], next: files?.more ? files.files.at(-1)?.path : undefined };
      },
      (file, _, called) => row(called, bytes(file.bytes), button("Read", () => show(file.path, called))),
      "This version holds no files.",
      ({ path }) => [path, path],
    );
    return part(`Files of ${version.slice(version.lastIndexOf(":") + 1)}`, list.element, shown);
  }

  void read();
  return {
    element: page.element,
    end() {
      over = true;
      written.end();
      pictures.end();
    },
  };
}
