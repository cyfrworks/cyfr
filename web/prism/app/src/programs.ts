// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The programs a person added, and the terminal of each.

import { fromBase64, toBase64 } from "./blobs.ts";
import { button, el, sure } from "./dom.ts";
import type { Environment, Keys, Made, ProgramCreateArgs, ProgramInspectAnswer } from "./gen/program.ts";
import type { Listed } from "./gen/vault.ts";
import { type Choice, Choices, type Field, type Ground, type Listing, Missing, type Page, bytes, fills, metadata, part, row, turns, when } from "./parts.ts";
import { reading } from "./reading.ts";
import { type Column, type NamedWords, type Picks, named, rows } from "./rows.ts";
import { fitting, goesTo, hostOf, listed } from "./settings/credentials.ts";

/** Where each provider is asked, unless its key is one of another address, and where in a request it reads a key (`Provider::placed`). */
const PROVIDERS: Record<string, { url: string; placement: string }> = {
  anthropic: { url: "https://api.anthropic.com", placement: "x-api-key: {}" },
  openai: { url: "https://api.openai.com/v1", placement: "authorization: Bearer {}" },
  xai: { url: "https://api.x.ai/v1", placement: "authorization: Bearer {}" },
};
/** The providers that the program of each driver asks with a key it is never shown, by the word its command begins with. */
export const ASKS: Record<string, string[]> = { "cyfr-claude-code": ["anthropic"], "cyfr-codex": ["openai"], "cyfr-antigravity": [], "cyfr-opencode": ["anthropic", "openai", "xai"], "cyfr-grok": ["xai"] };
/** Those a key can be given for with `command`: its driver's own, and every one where it names no driver that has any. */
function askedBy(command: string): string[] {
  const its = ASKS[(command.trim().split(/\s+/)[0] ?? "").replace(/^\/opt\/cyfr\/bin\//, "")] ?? [];
  return its.length > 0 ? its : Object.keys(PROVIDERS);
}

type Inspected = ProgramInspectAnswer["program"];

const HOSTS: NamedWords = { all: "Every public host", only: "Only these hosts", one: "A host", like: "api.example.com" };
/** The credentials of a person, for the rows that each choose one: read once, and once more as another is stored. */
interface Stored {
  picks(fits: (one: Listed) => boolean, lacks: () => string, stood?: string): Picks;
  kindOf(entry: string): string | undefined;
}
/** Has every row that chooses a credential choose from what is stored by now. */
function storedOf(ground: Ground, page: Page): Stored {
  let all: readonly Listed[] = [];
  let reads: Promise<void> | undefined;
  const lists = new Map<Choices, () => Choice[]>();
  const read = () => (reads ??= listed(ground).then((now) => void (all = now)).catch((error: unknown) => {
    // Whoever asks after it could not be read has it read once more.
    reads = undefined;
    throw error;
  }));
  const offers = (choices: Choices, now: () => Choice[]) => void choices.offer(read().then(() => now));
  const again = async () => {
    reads = undefined;
    await read().catch(() => {});
    for (const [choices, now] of lists) if (choices.known) choices.anew(); else offers(choices, now);
  };
  /** What is stored is signed for in the kernel's own dialog, which says nothing here: it is there once its person is back. */
  const adds = async () => {
    await fills(page, () => ground.kernel.form("secret_form"), again);
    const before = all.length;
    const back = async () => {
      await again();
      if (all.length !== before || !page.element.isConnected) globalThis.removeEventListener("focus", back);
    };
    globalThis.addEventListener("focus", back);
  };
  return {
    kindOf: (entry) => all.find((one) => one.entry === entry)?.kind,
    picks(fits, lacks, stood) {
      const choices = new Choices("None fits");
      const now = () => fitting(all, fits, stood);
      lists.set(choices, now);
      offers(choices, now);
      const add = button("Add a credential", adds);
      return { choices, follows: () => choices.anew(), lacks: () => (fitting(all, fits).length === 0 ? [lacks(), " Signing for a new one may close this form, so store it first. ", add] : undefined) };
    },
  };
}

/** What its person may let code read. */
const isShown = ({ kind, disclosable }: Listed) => disclosable && ["api_key", "bundle", "oauth"].includes(kind);
const variables = (stored: Stored): Column[] => [
  { name: "name", label: "Variable", like: "NAME" },
  { name: "kind", label: "What it is", options: [["text", "A text"], ["entry", "A credential"]] },
  { name: "text", label: "Text", like: "a text", long: true, has: ({ kind }) => kind === "text" },
  { name: "entry", label: "Credential", pick: (_, { entry }) => stored.picks(isShown, () => "You have no credential that code may see. Choose that as you store one.", entry), has: ({ kind }) => kind === "entry" },
  { name: "field", label: "Which of a bundle's", like: "a bundle's field", has: ({ kind, entry = "", field }) => kind === "entry" && (!!field || stored.kindOf(entry) === "bundle") },
];
const keys = (stored: Stored, command: () => string): Column[] => [
  { name: "provider", label: "Provider", options: () => askedBy(command()).map((provider) => [provider, provider]) },
  {
    name: "entry",
    label: "Credential",
    pick(row, { entry }) {
      /** Where the key of the row goes, and how it is read there. */
      const asked = () => {
        const { provider = "", url = "" } = row();
        const { url: own, placement } = PROVIDERS[provider] ?? { url: "", placement: "" };
        return { placement, host: hostOf(url.trim() || own) };
      };
      const fits = ({ kind, placement, hosts }: Listed) => {
        const { placement: read, host } = asked();
        return ["api_key", "oauth"].includes(kind) && placement === read && (host === undefined || goesTo(hosts, host));
      };
      const lacks = () => {
        const { placement, host } = asked();
        return `You have no credential that is sent to ${host ?? "that address"} as ${placement}.`;
      };
      return stored.picks(fits, lacks, entry);
    },
  },
  { name: "url", label: "Its address", like: "the provider's own" },
];

const environmentOf = (filled: Record<string, string>[]) =>
  filled.map(({ name = "", kind, text = "", entry, field }) => {
    if (kind === "text") return { name, is: { text } };
    if (!entry) throw new Missing(`Which credential ${name || "a variable"} is has to be chosen.`);
    return { name, is: { credential: { entry, ...(field && { field }) } } };
  });
const environmentIs = (environment: Environment) => environment.map(({ name, is }) => ("text" in is ? { name, kind: "text", text: is.text } : { name, kind: "entry", entry: is.credential.entry, field: is.credential.field ?? "" }));
const keysOf = (filled: Record<string, string>[]) =>
  filled.map(({ provider = "", entry, url = "" }) => {
    if (!entry) throw new Missing(`Which credential is the key for ${provider} has to be chosen.`);
    return { provider, entry, url: url.trim() || (PROVIDERS[provider]?.url ?? "") } as Keys[number];
  });

const DID = { installed: "It is installed", updated: "It is up to date now", unchanged: "It was up to date", unknown: "It was done, and the program does not say which version it is" };
const NOT_DONE = {
  failed: "The installation or update failed. See that it may reach its maker's hosts and that its folder has room, and try again.",
  signed_out: "It wants to be signed in to first. Press “Sign in”, and try again.",
  unsupported: "It cannot be installed or updated from here. Do it at its terminal, by its maker's own instructions.",
};

/** What is said of a folder once it was emptied. */
const GONE = "What was in it is gone.";

/** The programs a person added, and the terminal of each. */
export function programs(ground: Ground, page: Page, ends: (() => void)[]): HTMLElement {
  const { kernel } = ground;
  const terminal = el("div", { class: "terminal" });
  let close = () => {};
  /** Turns at what is shown of one program, below the list. */
  const turn = turns();
  ends.push(() => close());
  const ways: [string, string][] = [["terminal", "At its terminal"], ["mcp", "A server of tools"], ["brain", "What your Aqua thinks with"]];
  /** Ends a session of a program that is at no terminal. */
  const ending = (program: string, session: string, again: () => unknown) => sure(`End ${session}`, async () => {
    if (await page.does(() => kernel.call("program.session", { program, act: { close: { session } } }))) again();
  });
  /** What a server of tools wrote of its errors, as its own words. */
  async function wrote(program: string): Promise<void> {
    const isMine = turn();
    const answer = await page.does(() => kernel.call("program.errors", { program }), undefined, (sentence) => void (isMine() && page.say(sentence)));
    if (!answer || !isMine()) return;
    close();
    const says =
      "said" in answer ? [el("p", { class: "quiet" }, `The end of its errors, ${when(answer.said.at)}:`), el("pre", { class: "log", tabindex: "0" }, answer.said.text)]
      : "withheld" in answer ? [el("p", {}, `It wrote ${bytes(answer.withheld.bytes)} of errors, ${when(answer.withheld.at)}. They are not shown and not kept: it has a folder of its own, and they may be of what you signed in with there.`)]
      : "unshown" in answer ? [el("p", {}, `It wrote errors, ${when(answer.unshown.at)}, that could not be looked through for what your vault gives it. They are shown to nobody.`)]
      : [el("p", {}, "It wrote no errors, or none that are still known. They are known until this CYFR stops.")];
    terminal.replaceChildren(el("h3", {}, program), ...says, el("div", { class: "acts" }, button("Close", () => terminal.replaceChildren())));
  }
  /** The panel of each program's folder, and the turns at reading it: of several readings the last one is what is said of it, whoever asked for it. */
  const folders = new Map<string, { panel: HTMLElement; reads: () => () => boolean }>();
  /** Whose folder was asked for last, to be shown in the place of what is. */
  let asked: { program: string; isMine: () => boolean } | undefined;
  /** The folder a program keeps, in the place of what is shown. */
  function keeps(program: string): void {
    asked = { program, isMine: turn() };
    void holds(program);
  }
  /** Reads the folder of `program`, and has its panel say how full it is, as far as that is known, with the way to empty it, which is of this one alone. Nobody reads it who neither sees it nor waits for it. */
  async function holds(program: string, says = ""): Promise<void> {
    const { panel, reads } = folders.get(program) ?? { panel: el("div", {}), reads: turns() };
    folders.set(program, { panel, reads });
    const isLast = reads();
    const isWanted = () => isLast() && (panel.parentElement === terminal || (asked?.program === program && asked.isMine()));
    if (!isWanted()) return;
    const answer = await page.does(() => kernel.call("program.folder", { program }), undefined, (sentence) => void (isWanted() && page.say(sentence)));
    if (!answer || !isWanted()) return;
    const { megabytes, folder, bytes: count } = answer.folder;
    // In the megabytes the limit is said in.
    const held = count === undefined ? "How much is in it is measured while the program runs, and is not known now." : `It holds ${(count / 2 ** 20).toLocaleString(undefined, { maximumFractionDigits: 1 })} of them.`;
    const closes = button("Close", () => (turn(), terminal.replaceChildren()));
    /** What was read of it until now is of before, and is said no more. */
    const emptied = () => {
      void list.again();
      panel.replaceChildren(el("p", { role: "status" }, GONE), el("div", { class: "acts" }, closes));
      void holds(program, `${GONE} `);
    };
    panel.replaceChildren(el("p", { role: "status" }, `${says}It keeps up to ${megabytes.toLocaleString()} megabytes. ${held}`), el("div", { class: "acts" }, page.act("program.empty", { program, seen: folder }, emptied), closes));
    if (panel.parentElement === terminal) return;
    close();
    terminal.replaceChildren(el("h3", {}, `The folder of ${program}`), panel);
  }
  /** Has a program installed, which takes as long as its maker's installer does. What the program said of it stands apart, as its own. */
  const installs = (program: string, seen: number, again: () => unknown) => {
    const label = "Install or update";
    const made = button(label, async () => {
      made.disabled = true;
      made.textContent = "Installing, which may take minutes…";
      const answer = await page.does(() => kernel.call("program.install", { program, seen }));
      made.disabled = false;
      made.textContent = label;
      if (!answer) return;
      void again();
      if ("done" in answer) page.feedback(`${DID[answer.done.did]}${answer.done.version ? `: ${answer.done.version}` : ""}.`);
      else {
        const { why, says, version } = answer.not_done;
        page.say([NOT_DONE[why], version && `Version ${version} is there now.`, says && `It said: “${says}”`].filter(Boolean).join(" "));
      }
    });
    return made;
  };
  const list: Listing = page.list(
    async () => ({ items: (await kernel.call("program.list", {})).programs.programs }),
    (program, again) => {
      const { program: name, command, way, sessions, ended, folder, revision } = program;
      const [thinks, kept] = [way === "brain", "kept" in folder];
      return row(
        name,
        metadata(way ? ways.find(([of]) => of === way)?.[1] : "Can no longer be used. You can remove it.", el("code", {}, command), `${sessions.length} open`, ended[0] && `Last ended: ${ended[0].reason}`, thinks && !kept && "It keeps no folder, so nothing can be installed in it and no sign-in stays. Change it to keep one."),
        thinks && kept && installs(name, revision, again),
        thinks && kept && button("Sign in", () => open(name, { sign_in: revision })),
        way && way !== "mcp" && button("Open a terminal", () => open(name)),
        ...sessions.map(({ session, way: used }) => (used === "terminal" ? button(`Watch ${session}`, () => watch(name, session)) : ending(name, session, again))),
        way === "mcp" && ended.length > 0 && button("What it wrote as it ended", () => wrote(name)),
        way && kept && button("Its folder", () => keeps(name)),
        way && button("Change", () => change(name)),
        page.act("program.delete", { program: name }, again),
      );
    },
    "You have no programs.",
  );
  const size = { columns: 100, rows: 30 };
  const stored = storedOf(ground, page);
  const fields = (is?: Inspected): Field[] => {
    let command = is?.command ?? "";
    const given = rows(keys(stored, () => command), is?.keys.map((key) => ({ ...key })) ?? [], "Add a key");
    return [
      { name: "command", exact: true, kind: /[\r\n]/.test(command) ? "long" : "text", value: command, typed: (text) => ((command = text), given.follows()) },
      { name: "environment", make: () => rows(variables(stored), environmentIs(is?.environment ?? []), "Add a variable") },
      { name: "keys", label: "Provider keys, which the program never sees", make: () => given },
      { name: "kept", kind: "number", label: "Megabytes of a folder it keeps, or 0", value: is && "kept" in is.folder ? is.folder.kept.megabytes : 0 },
      named("hosts", "May reach", HOSTS, is && (is.hosts ?? "all")),
    ];
  };
  const given = ({ command, environment, keys, kept, hosts }: Record<string, any>) => ({
    command,
    environment: environmentOf(environment),
    keys: keysOf(keys),
    folder: kept > 0 ? { kept: { megabytes: kept } } : { scratch: {} },
    ...(hosts === "all" ? {} : { hosts }),
  });
  /** How a program that was made or changed is spoken of later: with what its home warns of. */
  const made = ({ warnings = [] }: Made) => ["It is done.", ...warnings].join(" ");
  const changing = el("div", {});
  const chosen = turns();
  async function change(program: string): Promise<void> {
    const isMine = chosen();
    const inspected = await page.does(() => kernel.call("program.inspect", { program }), undefined, (sentence) => void (isMine() && page.say(sentence)));
    if (!inspected || !isMine()) return;
    const is = inspected.program;
    const form = page.form("program.update", fields(is), (filled) => ({ ...given(filled), program, seen: is.revision }), () => (changing.replaceChildren(), list.again()), `Change ${program}`, undefined, { of: () => program, ended: ({ updated }) => made(updated) });
    form.setAttribute("open", "");
    changing.replaceChildren(form);
  }
  const add = page.form("program.create", [{ name: "program", like: "claude" }, { name: "way", kind: "choice", options: ways }, ...fields()], (filled) => ({ ...given(filled), program: filled.program, way: filled.way as ProgramCreateArgs["way"] }), ({ created }) => (page.feedback((created.warnings ?? []).join(" ")), list.again()), undefined, undefined, { ended: ({ created }) => made(created) });

  async function open(program: string, as: { sign_in?: number } = {}): Promise<void> {
    const isMine = turn();
    const answer = await page.does(() => kernel.call("program.session", { program, act: { open: { ...size, ...as } } }));
    // Opened late it is there to be watched, in its row.
    if (answer && "opened" in answer && isMine()) watch(program, answer.opened.session);
    void list.again();
  }
  function watch(program: string, session: string): void {
    turn();
    close();
    const shown = el("pre", { class: "log", "aria-label": `What ${program} writes`, tabindex: "0" });
    const typed = el("input", { "aria-label": `Type to ${program}`, autocomplete: "off", placeholder: "Type a line, and press Enter" });
    let reads = new TextDecoder();
    // Said here, beside what was pressed: the head of the page may be out of view.
    const trouble = el("p", { class: "trouble", role: "alert" });
    const act = (act: object) => page.does(() => kernel.call("program.session", { program, act: act as never }), undefined, (sentence) => void (trouble.textContent = sentence));
    typed.addEventListener("keydown", (event) => {
      if (event.key !== "Enter" || event.isComposing) return;
      void act({ write: { session, base64: toBase64(new TextEncoder().encode(`${typed.value}\r`)) } });
      typed.value = "";
    });
    let begun = "";
    const write = (text: string) => {
      // The last of it is what is looked at: a program may write for days.
      const whole = begun + text;
      // What moves the cursor, or ends a line, may come in two pieces: its beginning waits for the rest.
      begun = /(?:\u001b(?:\[[0-?]*[ -/]*|\][^\u0007\u001b]{0,4096})?|\r)$/.exec(whole)?.[0] ?? "";
      shown.textContent = `${shown.textContent}${plain(whole.slice(0, whole.length - begun.length))}`.slice(-200_000);
      shown.scrollTop = shown.scrollHeight;
    };
    let over = false;
    /** Whether the home says its output anew. What is shown goes as the first of that comes: of a session that is over it holds none, and says the end alone. */
    let anew = false;
    const output = reading(kernel, "this terminal", "program.output", { program, session }, {
      item(written) {
        if (anew && !("ended" in written)) {
          shown.textContent = begun = "";
          reads = new TextDecoder();
        }
        anew = false;
        if ("base64" in written) write(reads.decode(fromBase64(written.base64), { stream: true }));
        else if ("missed" in written) write(`\n[${written.missed} bytes were written too fast to show]\n`);
        else {
          write(`\n[It ended${written.ended.reason ? `: ${written.ended.reason}` : ""}]\n`);
          over = typed.disabled = true;
          void list.again();
        }
      },
      reread() {
        anew = true;
      },
      over: () => over,
      live(is) {
        typed.disabled = !is;
      },
    });
    const leaves = () => {
      output.end();
      terminal.replaceChildren();
      close = () => {};
    };
    close = leaves;
    const ends = button("Close this terminal", async () => {
      ends.disabled = true;
      ends.textContent = "Closing…";
      const done = await act({ close: { session } });
      ends.disabled = false;
      ends.textContent = "Close this terminal";
      if (!done) return;
      if (close === leaves) leaves();
      void list.again();
    });
    terminal.replaceChildren(el("h3", {}, program), shown, output.element, typed, trouble, el("div", { class: "acts" }, button("Stop watching", () => close()), ends));
  }
  return part("Programs", list.element, changing, terminal, add);
}

/** What a terminal is told, without what moves its cursor and colours its letters: this shows lines, and is no terminal. */
export const plain = (text: string): string => text.replace(/\u001b(?:\[[0-?]*[ -/]*[@-~]|\][^\u0007\u001b]*(?:\u0007|\u001b\\)?|[@-Z\\-_])/g, "").replace(/\r(?!\n)/g, "\n").replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, "");
