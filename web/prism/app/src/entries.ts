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
import { type Ground, Missing, Page, bytes, facts, isAt, onceFree, part, pill, row, turns, when } from "./parts.ts";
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
/** A part of a name. */
const IS_LABEL = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/;
/** The most characters of an entry's whole name. */
const MOST = 200;
/** Where a person makes a key to publish with at CYFR's own registry. */
const KEYS = "cyfr.run/account/publishing";
/** The guide to writing a reagent, which is in the scroll that comes with CYFR. */
const GUIDE = { entry: "s:local.cyfr", file: "skills/builder/references/reagent-guide.md" };
/** What publishing is refused for, in a publisher's words where a reason is told otherwise to whoever gets an entry, or is in no catalog. */
const UNPUBLISHED: Record<string, string> = {
  destination_mismatch: "The credential chosen for this registry is not sent to publish. Store a publishing key under Credentials, as a registry login that is a publishing key, and choose it in Settings, under Registries.",
  // The same call again, where the first is still at work or its answer was kept nowhere: what became of it is the registry's to say.
  answer_lost: "Whether this was published is not known. Look whether the registry has this version before you publish it again.",
  call_in_progress: "Your CYFR is still publishing this. Look whether the registry has this version in a minute, before you publish it again.",
  done_elsewhere: "Another window sent this, and what became of it is said there. Look whether the registry has this version before you publish it again.",
  signature_missing: "Paste the signature first: this namespace is held to a key here.",
  signature_refused: "This signature is not by the key the namespace is held to, or not of this digest. Sign the digest shown here with that key.",
};
/** Whether publishing was refused for want of a key. */
const isKeyless = (error: unknown) => error instanceof Refused && error.refusal.reason === "registry_credential_missing";
const unpublished = (error: unknown): string => (error instanceof Refused ? (UNPUBLISHED[error.refusal.reason] ?? why(error, "")) : "That could not be published.");
/** The two lines that sign the release of `digest` with a key of its person's own, outside CYFR: an in-toto statement of the digest, and `cosign` over it. */
const signs = (digest: string): string =>
  `printf '%s' '{"_type":"https://in-toto.io/Statement/v1","subject":[{"digest":{"sha256":"${digest.replace(/^sha256:/, "")}"}}],"predicateType":"https://sigstore.dev/cosign/sign/v1","predicate":{}}' > release.json\ncosign attest-blob --key cosign.key --statement release.json --bundle release.sigstore.json --new-bundle-format --use-signing-config=false --tlog-upload=false --yes`;

/** What switching an entry off comes to, and what choosing a version again does not bring back. */
const SWITCHED_OFF = "It is not used until you choose a version again, unless something names one of its versions exactly, and what starts it by itself is paused. Every approval to activate it is forgotten for good. A version you choose again is kept: newer ones are offered, and no release changes it by itself.";
/** What goes with an entry that is removed, and with one of which no version was ever stored. */
const REMOVED = "Removes every stored version of this entry, its source, its builds and every approval you gave for it. What starts it by itself is paused.";
const REMOVED_UNBUILT = "Removes its source, its builds and every approval you gave for it.";
/** Said where a version is another than the one whose files were being read. */
const REMADE = "This version was removed and made again meanwhile. This is what it holds now.";
/** What changing the defaults of an entry comes to beside that, where a release still chooses its version. */
const CHOSEN = "From then on you choose its versions: a new one is offered, and no release changes it by itself.";
/** What becomes of what was always allowed an entry as another version of it is chosen. */
const ALLOWED = "What you always allowed it goes on with another version. What that version asks for beyond it, it asks you.";
/** What is public of a release, by the kind of its entry. */
const PUBLIC: Record<string, string> = {
  r: "Everyone can read its name, its description and the rest of its manifest, its functions and its WIT, and gets the program. Its source stays here.",
  s: "Everyone can read its name, its description and the rest of its manifest, and every file in it.",
  t: "Everyone can read its name, its description and the rest of its manifest, and gets its pages.",
};
/** What a copy of an entry is, by the kind of entry. */
const COPIED = "It has a name of your own and stays as it is until you change it.";
const COPIED_REAGENT = "It has a name of your own and does what this one does. A copy brings no source: to change what it does, you write its source.";
const at = (entry: string, version: string) => `${unversioned(entry)}:${version}`;
const versionOf = (entry: string) => entry.slice(entry.lastIndexOf(":") + 1);
/** What is wrong with `name`, by the rules a home has for an entry's name without a version, or nothing. */
function misnamed(name: string): string | undefined {
  const [kind = "", path = "", ...version] = name.split(":");
  const parts = path.split(".");
  if (!/^[rst]$/.test(kind)) return `Before the colon stands r, s or t, for what it is, and not “${kind}”`;
  if (version.length > 0) return "Leave out the version";
  if (parts.length === 1) return "A namespace stands before the name, and a dot between them";
  if (parts.some((part) => part === "")) return "Something has to stand on both sides of a dot";
  const wrong = parts.find((part) => !IS_LABEL.test(part));
  if (wrong !== undefined) return /^[a-z0-9-]+$/.test(wrong) ? `“${wrong}” begins or ends with a hyphen` : `“${wrong}” has something else in it than lowercase letters, digits and hyphens`;
  const namespace = parts.slice(0, -1);
  if (namespace.length === 1 && namespace[0]?.includes("--")) return `The namespace “${namespace[0]}” has two hyphens side by side`;
  if (namespace.length === 1 && (namespace[0]?.length ?? 0) > 39) return "The namespace has more than 39 characters";
  if (namespace.length === 4 && namespace.every((part) => Number(part) <= 255 && String(Number(part)) === part)) return "A namespace is a name, and no address of a computer";
  return name.length > MOST ? `It has more than ${MOST} characters` : undefined;
}
/** The whole name of what a person calls their copy of `entry`: of its kind, where they wrote none. */
function wholly(entry: string, called: string): string {
  const name = called.includes(":") ? called : `${entry[0]}:${called}`;
  const wrong = misnamed(name);
  if (wrong !== undefined) throw new Missing(`${wrong}. Write it like yourname.thing, or like local.thing for one that stays here.`);
  return name;
}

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
    if (/[.:@]/.test(name ?? "")) throw new Missing("What you write here is called local.my-thing: give the last part alone. To have it under a name of your own, build it first, then use Make your own on its page.");
    if (!IS_LABEL.test(name ?? "")) throw new Missing("A name has lowercase letters, digits and hyphens, as in my-thing.");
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
        part("Installed entries", el("p", { class: "quiet" }, "A reagent is a small program that CYFR runs for you. A scroll is a set of instructions for a program that your Aqua thinks with."), el("p", { class: "quiet" }, button("How to write a reagent", () => go({ page: "entries", ...GUIDE }), { class: "link" })), el("div", { class: "acts filter-bar", role: "group", "aria-label": "Filter entries" }, text, kind), found.element),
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

/** The page of the entry `named`, with its `file` open where it is a scroll. */
export function entry(ground: Ground, named: string, file?: string): View {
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
  /** What a version that may be chosen says of itself, before it is. */
  const considered = el("div", {});
  /** The one its person asked for last: it stays theirs however often the page is drawn. */
  let wanted: string | undefined;
  /** Turns at asking for one: what the page reads by itself takes none. */
  const considering = turns();
  /** Reads what `version` says of itself, for `considered`. */
  const considers = async ({ entry, described: known }: Inspected, version: string | undefined, say: (sentence: string) => void): Promise<HTMLElement | undefined> => {
    const answer = version !== undefined && version !== known?.version && await page.does(() => kernel.call("entry.inspect", { entry: at(entry, version) }), `What ${version} says of itself could not be read.`, say);
    const described = answer ? ("entry" in answer ? answer.entry.described : undefined) : known?.version === version ? known : undefined;
    return described ? part(`What ${version} says of itself`, facts(described.manifest)) : undefined;
  };
  /** Shows what `version` says of itself, as its person asked. */
  const considersIt = async (inspected: Inspected, version: string) => {
    const isMine = considering();
    const says = await considers(inspected, version, (sentence) => void (isMine() && page.say(sentence)));
    if (!says || !isMine()) return;
    wanted = version;
    considered.replaceChildren(says);
    considered.scrollIntoView({ block: "nearest" });
  };
  /** The version that is considered as the page is read: the one that was asked for, else the one it was come to by, else the one that is offered, else the newest where none is in use. */
  const candidate = ({ active, offered, described, versions }: Inspected) => (wanted !== undefined && wanted !== active && versions.some(({ version }) => version === wanted) ? wanted : described && described.version !== active ? described.version : (offered ?? (active === undefined ? versions[0]?.version : undefined)));
  /** Says at the head that the page waits to be drawn. */
  const news = el("div", {});
  /** The versions that were drawn last. */
  let known = new Set<string>();
  /**
   * Whether drawing the page anew would take something from its person: a form that is made anew with it, or what they turned to since the focus was at
   * `from`. What stays as it is however often the page is drawn is nobody's loss, but is taken out and put in again: under who types there only where they asked.
   */
  const takes = (from: Element | null, isAsked: boolean): boolean => {
    const stays = (one: Element) => written.keeps(one) || signing.contains(one);
    const isOpen = [...about.querySelectorAll<HTMLDetailsElement>(".form")].some((form) => form.open && !(isAsked && stays(form)));
    const at = document.activeElement;
    return isOpen || (isAt(about, from) && !(at && stays(at) && (isAsked || at.closest(".form"))));
  };
  /** What was read and is not drawn yet, for its person is at something, and which reading that is. */
  let waiting: { of: number; draw(): void } | undefined;
  /** Reads the entry and draws its page. Why it could not is said in sight where its person `isAsked` for. */
  const read = async (isAsked = true) => {
    const from = isAsked ? document.activeElement : null;
    const mine = ++readings;
    const isLast = () => !over && mine === readings;
    const say = (sentence: string) => void (isLast() && (isAsked ? page.say(sentence) : page.notes(sentence)));
    const answer = await page.does(() => kernel.call("entry.inspect", { entry: named }), "This entry could not be read.", say);
    if (!isLast()) return;
    if (answer && "entry" in answer) {
      // That one of these could be read does not take back that the other could not.
      const adds = (sentence: string) => void (sentence !== "" && say(sentence));
      const offered = await defaults(answer.entry, adds);
      if (!isLast()) return;
      const { entry: inspected } = answer;
      const wantedThen = wanted;
      const says = await considers(inspected, candidate(inspected), adds);
      if (!isLast()) return;
      const draw = () => {
        if (waiting?.of !== mine || !isLast()) return;
        waiting = undefined;
        const at = document.activeElement as HTMLElement | null;
        // What its person asked for since that was read is what they look at.
        if (wanted === wantedThen || wanted === inspected.active) considered.replaceChildren(...(says ? [says] : []));
        about.replaceChildren(...drawn(inspected, offered));
        // What stays was taken out and put in again, and has the focus it had.
        if (at && at !== document.activeElement && about.contains(at)) focuses(at, { preventScroll: true });
        known = new Set(inspected.versions.map(({ version }) => version));
        shown = true;
      };
      waiting = { of: mine, draw };
      const isHeld = () => shown && waiting?.of === mine && isLast() && takes(from, isAsked);
      if (isHeld()) {
        const made = inspected.versions.find(({ version, origin }) => isMine(origin) && !known.has(version));
        unbuilt.hidden = made !== undefined;
        news.replaceChildren(part(made ? "Built" : "Changed",
          el("p", { class: "quiet", role: "status" }, `${made ? `Version ${made.version} is built.` : "This entry is another now."} It is shown here once you are done with what you have open, or now, which closes that.`),
          el("div", { class: "acts" }, button("Show it", shows))));
      }
      onceFree(isHeld, draw);
    } else if (!shown) {
      about.replaceChildren(button("Try again", () => read()));
    }
  };
  const again = () => read();
  /** Draws at once what was read and waits, which closes what is open just then and nothing that is opened after it. Where another reading is under way, that is asked for instead. */
  const shows = () => (waiting?.of === readings ? waiting.draw() : void read());
  const written = source(ground, page, named, read, shows);
  const input = (fields: object) => fields as Record<string, unknown>;

  /** Where the way to a key to publish with stands, and where a release that has to be signed says how, and takes its signature. */
  const [keyless, panel] = [el("div", {}), el("div", {})];
  const signing = el("div", { class: "signing" }, keyless, panel);
  /** The release that is being signed, by its version and its digest, and where its signature is pasted. */
  let waits: { named: string; digest: string; field: HTMLTextAreaElement } | undefined;
  /** What is said first of an entry that has no version. */
  const unbuilt = el("div", {});
  /** Says how one comes to a key to publish with, where there is none. What was pasted for the release stays beside it. */
  const wantsKey = () => {
    keyless.replaceChildren(el("p", { role: "status" },
      "Publishing needs a publishing key. For registry.cyfr.run, make one at ",
      button(KEYS, () => ground.asks.open(`https://${KEYS}`), { class: "link" }),
      "; for another registry, make it there. Store it under Credentials as a registry login that is a publishing key, and choose it in Settings, under Registries."));
    keyless.scrollIntoView({ block: "nearest" });
  };
  /**
   * A button that publishes a version of its person's own. Its first press sends nothing: the home says where the
   * release would go and what it hashes to. The second asks for that digest to be published, which its person signs
   * for on the kernel's card. A namespace that is held to a key here is signed first, outside CYFR: the first press
   * then shows how, and takes the signature for the next.
   */
  function publishes(named: string, version: string): HTMLElement {
    type Shown = { registry: string; digest: string; signature?: string };
    const isIts = () => waits?.named === named;
    /** Shows how the release of `digest` is signed, with a place for its signature, under what `says` why it is asked for. */
    const asks = (digest: string, says: string) => {
      const lines = signs(digest);
      const field = el("textarea", { rows: "6", class: "source", spellcheck: "false", "aria-label": "Signature", placeholder: "What release.sigstore.json holds" });
      waits = { named, digest, field };
      panel.replaceChildren(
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
      const asked = await kernel.call("entry.inspect", { entry: named, release: {} }).catch((error: unknown) => (isKeyless(error) ? { instead: wantsKey } : { trouble: unpublished(error) }));
      if ("trouble" in asked || "instead" in asked) return asked;
      if (!("release" in asked)) return { trouble: "That could not be read. Nothing was published." };
      keyless.replaceChildren();
      const { registry, digest, to_sign } = asked.release;
      const signed = isIts() ? waits : undefined;
      const pasted = signed?.field.value.trim() ?? "";
      // What was being signed is no longer what would be public, or is signed no more: the step begins anew, and says what became of what was pasted.
      if (signed && !to_sign) {
        return {
          instead() {
            waits = undefined;
            panel.replaceChildren(el("p", { role: "status" }, `This namespace is held to no key here any more, so version ${version} is published without a signature${pasted === "" ? "" : ", and what you pasted is not sent"}. Press Publish this again if that is what you want.`));
          },
        };
      }
      if (signed && signed.digest !== digest) return { instead: () => asks(digest, `Version ${version} is another release by now${pasted === "" ? "" : ", so what you pasted signs the one before and was taken out"}. Sign this one with the key the namespace is held to, on your own machine:`) };
      if (to_sign && pasted === "") return { instead: () => asks(digest, `Version ${version} is signed before it is published: this namespace is held to a key here. Sign it with that key, on your own machine:`) };
      const comes = `Version ${version} goes to ${registry} as ${digest}${to_sign ? ", with what you pasted as its signature, which is checked before anything is sent" : ", unsigned"}. That is the release’s digest. ${words("entry.publish").sentence} Your CYFR asks you to sign for it, on a card that says the same. ${PUBLIC[named.charAt(0)]}${to_sign ? "" : " To publish it signed, hold your namespace to your key first, in Settings, under Registries."}`;
      return { label: "Make it public", seen: { registry, digest, ...(to_sign ? { signature: pasted } : {}) }, comes };
    };
    const run = async ({ registry, digest, signature: signed }: Shown) => {
      page.feedback("");
      try {
        const done = await kernel.call("entry.publish", { entry: named, registry, digest, ...(signed === undefined ? {} : { signature: signed }) });
        if (!("published" in done)) return page.say("That could not be read. Look whether the registry has it before you publish it again.");
        if (isIts()) {
          waits = undefined;
          panel.replaceChildren();
        }
        page.feedback(`Version ${version} is public at ${done.published.registry} as ${done.published.digest}${done.published.signed ? ", with its signature beside it." : ". You sent no signature this time."}`);
      } catch (error) {
        if (isKeyless(error)) return wantsKey();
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
    /** Has `version` used from now on. */
    const uses = (version: string, label?: string) => page.act("entry.activate", { entry: at(entry, version) }, again, label);
    const stored = versions.map(({ version, digest, origin, pulled, stored_at }) => row(
      version,
      el("span", { class: "metadata" },
        version === active && pill("In use"),
        el("span", {}, CAME[origin]),
        el("span", { class: "numeric" }, when(stored_at)),
        el("span", {}, "Stored here as ", el("code", { title: digest }, `${digest.slice(0, 19)}…`)),
        // Whole, since it is there to be compared with the one its publisher was shown.
        pulled && el("span", { class: "metadata-detail" }, "The release’s digest: ", el("code", {}, pulled.digest)),
        pulled && el("span", { class: "metadata-detail" }, pulled.signed ? "As it came, it was signed with the key its namespace was held to." : "As it came, its namespace was held to no key, so no signature was looked for."),
      ),
      version !== active && button("What it says of itself", () => considersIt(inspected, version)),
      isScroll(entry) && button("Its files", () => reader.replaceChildren(held(at(entry, version)))),
      version !== active && uses(version),
      isMine(origin) && !isLocal(entry) && publishes(at(entry, version), version),
    ));
    // It was written, and never built.
    const isUnbuilt = versions.length === 0 && origin === undefined;
    news.replaceChildren();
    unbuilt.hidden = false;
    if (isUnbuilt) unbuilt.replaceChildren(part("Not built yet", el("p", { class: "quiet" }, "It is used once you built it and chose the version. “Build this” is under Source.")));
    const parts: HTMLElement[] = [news, ...(isUnbuilt ? [unbuilt] : [
      part(
        "Active version",
        facts({ version: active ?? "—", newer: offered, follows, where_from: origin && CAME[origin] }),
        offered !== undefined && uses(offered, `Use ${offered}`),
      ),
      // A scroll asks for nothing, so nothing was allowed it.
      part("Versions", using && !isScroll(entry) && versions.some(({ version }) => version !== active) && el("p", { class: "quiet" }, ALLOWED), el("div", { class: "rows" }, ...stored, stored.length === 0 && el("p", { class: "quiet" }, "No versions are stored.")), !isLocal(entry) && versions.some(({ origin }) => isMine(origin)) && el("p", { class: "quiet" }, "What you publish has another digest of its own."), isLocal(entry) && versions.some(({ origin }) => isMine(origin)) && el("p", { class: "quiet" }, LOCAL_STAYS), signing),
    ])];
    // A file that is being read stays open.
    if (isScroll(entry) && reading?.isConnected && !reading.hidden) parts.push(reader);
    else if (isScroll(entry)) {
      opened++;
      const version = described?.version ?? (file === undefined ? undefined : versions[0]?.version);
      reader.replaceChildren(...(version === undefined ? [] : [held(at(entry, version), file === undefined ? undefined : { path: file })]));
      file = undefined;
      parts.push(reader);
    }
    parts.push(considered);
    if (described && described.version === active) parts.push(part("What it says of itself", facts(described.manifest)));
    if (changes) {
      const idle = (unused ?? []).map(({ default: name, address, version }) => el("p", { class: "quiet" },
        `Version ${active}, which is in use, ${address ? `does not send to your ${name}: it has an address of its own` : `does not use your ${name}`}. ${version ? `Version ${version} does${address ? " send there" : ""}.` : address ? "No version here can send to what you wrote. Write https:// and the name of a host, with a path if it needs one, and no port." : "No version here does."}`));
      parts.push(part("Changed defaults", facts(changes), ...idle));
    }
    if (using && (Object.keys(defaults).length > 0 || changes)) parts.push(page.form("entry.activate", [{ name: "changes", kind: "json", value: changes ? JSON.stringify(changes, null, 2) : "{}" }], ({ changes }) => ({ entry: using, changes }), again, "Change its defaults", `${changeable(defaults)}${follows === "release" ? ` ${CHOSEN}` : ""}`, { of: () => entry }));
    if (using) parts.push(page.form("entry.deactivate", [], () => ({ entry }), again, undefined, SWITCHED_OFF, { of: () => entry }));
    if (using && !isTincture(entry) && !isScroll(entry)) {
      parts.push(page.form("run.start", [{ name: "function", like: "api#fetch" }, { name: "input", kind: "json", value: "{}" }], ({ function: called, input: given }) => ({ entry: using, function: called, input: input(given) }), ({ started }) => go({ page: "automation", run: started.run }), undefined, undefined, { of: () => entry, ended: () => "The run was started." }));
      if (functionsOf !== using) functions.replaceChildren();
      functionsOf = using;
      const show = async () => {
        const answer = await page.does(() => kernel.call("entry.inspect", { entry: using, functions: true }));
        if (answer && "functions" in answer && functionsOf === using) functions.replaceChildren(el("pre", {}, JSON.stringify(answer.functions.document, null, 2)));
      };
      parts.push(part("Functions", button("Show its functions", show), functions));
    }
    const copied = using ?? (versions[0] && at(entry, versions[0].version));
    if (copied) parts.push(page.form("entry.fork", [{ name: "into", like: "yourname.thing" }], ({ into }) => ({ entry: copied, into: wholly(entry, into) }), ({ forked }) => go({ page: "entries", entry: forked.entry }), undefined, isTincture(entry) || isScroll(entry) ? COPIED : COPIED_REAGENT, { of: () => entry }));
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
  /** The files of one version of a scroll, and where one of them is read. */
  const reader = el("div", {});
  let reading: HTMLElement | undefined;
  /** What the functions are of the version they were last asked for of. */
  const functions = el("div", {});
  let functionsOf: string | undefined;
  let over = false;
  /** Which of the readers that were opened is the last: whatever another one asked for is dropped. */
  let opened = 0;
  /** The files of `version`, and the one that `opens` open, with a `note` where it was being read as the version became another. */
  function held(version: string, opens?: { path: string; note?: string }): HTMLElement {
    const mine = ++opened;
    pictures.end();
    /** Which files these are: a version that was removed and made again has others. */
    let digest: string | undefined;
    let asked = 0;
    const shown = (reading = el("div", { class: "file file-preview", hidden: "" }));
    const close = () => {
      asked++;
      pictures.end();
      shown.replaceChildren();
      shown.hidden = true;
    };
    const show = async (path: string, called: string, note = "") => {
      const read = ++asked;
      const isWanted = () => !over && mine === opened && read === asked;
      const file = await whole(kernel, page, version, path, isWanted, digest);
      if (!file || !isWanted()) return;
      if (file === "changed") return reader.replaceChildren(held(version, { path, note: REMADE }));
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
        if (opens) void show(opens.path, opens.path, opens.note);
        opens = undefined;
        return { items: files?.files ?? [], next: files?.more ? files.files.at(-1)?.path : undefined };
      },
      (file, _, called) => row(called, bytes(file.bytes), button("Read", () => show(file.path, called))),
      "This version holds no files.",
      ({ path }) => [path, path],
    );
    return part(`Files of ${versionOf(version)}`, list.element, shown);
  }

  void read(false);
  return {
    element: page.element,
    end() {
      over = true;
      written.end();
      pictures.end();
    },
  };
}
