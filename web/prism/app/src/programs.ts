// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The programs a person added, and the terminal of each.

import { fromBase64, toBase64 } from "./blobs.ts";
import { button, el, sure } from "./dom.ts";
import type { Environment, Keys, Made, ProgramCreateArgs, ProgramInspectAnswer, RefusalReason } from "./gen/program.ts";
import type { Entry, Listed } from "./gen/vault.ts";
import { type Field, type Ground, type Listing, Missing, type Page, bytes, metadata, part, row, turns, when } from "./parts.ts";
import { reading } from "./reading.ts";
import { type Column, type NamedWords, type Picks, type Row, has, named, rows } from "./rows.ts";
import { Stored, UNREAD, fitting, goesTo, hostOf, misfit } from "./settings/credentials.ts";

/** Where each provider is asked, unless its key is one of another address, and where in a request it reads a key (`Provider::placed`). */
const PROVIDERS: Record<string, { url: string; placement: string }> = {
  anthropic: { url: "https://api.anthropic.com", placement: "x-api-key: {}" },
  openai: { url: "https://api.openai.com/v1", placement: "authorization: Bearer {}" },
  xai: { url: "https://api.x.ai/v1", placement: "authorization: Bearer {}" },
};
/** The providers that the program of each driver asks with a key it is never shown, by the word its command begins with. */
export const ASKS: Record<string, string[]> = { "cyfr-claude-code": ["anthropic"], "cyfr-codex": ["openai"], "cyfr-antigravity": [], "cyfr-opencode": ["anthropic", "openai", "xai"], "cyfr-grok": ["xai"] };
/** What a program is used as and its command, as far as they are filled in. */
interface Runs {
  way: string;
  command: string;
}
/** The driver that `command` begins with (`Driver::of`), or whatever it begins with. */
const driverOf = (command: string) => (command.trim().split(/\s+/)[0] ?? "").replace(/^\/opt\/cyfr\/bin\//, "");
/** The providers a key can be given for: the driver's own, and every one until there is a command. With none, why there is none. */
function askedBy({ way, command }: Runs): { providers: string[]; none?: string } {
  if (way !== "brain") return { providers: [], none: "Only a program your Aqua thinks with is given a provider's key." };
  const driver = driverOf(command);
  if (driver === "") return { providers: Object.keys(PROVIDERS) };
  const its = ASKS[driver];
  if (!its) return { providers: [], none: `A key is given to a program that begins with its driver, and ${driver} is none of ${Object.keys(ASKS).filter((one) => ASKS[one]?.length).join(", ")}.` };
  return its.length > 0 ? { providers: its } : { providers: [], none: `${driver} takes no key. Sign in to it instead.` };
}

type Inspected = ProgramInspectAnswer["program"];

const HOSTS: NamedWords = { all: "Every public host", only: "Only these hosts", one: "A host", like: "api.example.com" };
/** Said before one is stored from here. */
const LEAVES = " You sign for a new one, and what you filled in here is gone afterwards. ";
/** What a row chooses of `stored`: what `fits` it, beside the one that `stood` there for as long as that is asked for the same. */
function picks(stored: Stored, isThere: () => boolean, { fits, stood = () => "", lacks }: { fits: (one: Listed) => boolean; stood?: () => string; lacks: () => string | undefined }): Picks {
  const choices = stored.choices("None fits", (all) => fitting(all, fits, stood()), isThere);
  const add = button("Add a credential", () => stored.adds());
  const missing = () => {
    const says = stored.has(fits) ? undefined : lacks();
    return says === undefined ? undefined : [says, LEAVES, add];
  };
  return { choices, follows: () => choices.anew(), chose: (chosen) => stored.chose(chosen), keeps: (chosen) => chosen === stood() || has(choices, chosen), lacks: missing };
}

/** What its person may let code read. */
const isShown = ({ kind, disclosable }: Listed) => disclosable && ["api_key", "bundle", "oauth"].includes(kind);
const variables = (stored: Stored): Column[] => [
  { name: "name", label: "Variable", like: "NAME" },
  { name: "kind", label: "What it is", options: [["text", "A text"], ["entry", "A credential"]] },
  { name: "text", label: "Text", like: "a text", long: true, has: ({ kind }) => kind === "text" },
  {
    name: "entry",
    label: "Credential",
    pick: (_, { entry = "" }, isThere) => picks(stored, isThere, { fits: isShown, stood: () => entry, lacks: () => "You have no credential that code may see. Allow that as you store one." }),
    has: ({ kind }) => kind === "entry",
  },
  {
    name: "field",
    label: "Which of a bundle's",
    like: "a bundle's field",
    of: "entry",
    // What was there already stays what it is.
    has: ({ kind, entry = "" }, was) => kind === "entry" && (stored.kindOf(entry) === "bundle" || (entry === was.entry && !!was.field)),
  },
];

/** Where the key of a row goes. */
const urlOf = ({ provider = "", url = "" }: Row) => url.trim() || (PROVIDERS[provider]?.url ?? "");
const keys = (stored: Stored, runs: Runs): Column[] => [
  { name: "provider", label: "Provider", options: () => askedBy(runs).providers.map((provider) => [provider, provider]) },
  {
    name: "entry",
    label: "Credential",
    pick(row, was, isThere) {
      const [placement, host] = [() => PROVIDERS[row().provider ?? ""]?.placement, () => hostOf(urlOf(row()))];
      const its = picks(stored, isThere, {
        fits: (one) => ["api_key", "oauth"].includes(one.kind) && one.placement === placement() && (host() === undefined || goesTo(one.hosts, host() ?? "")),
        stood: () => (row().provider === was.provider && urlOf(row()) === urlOf(was) ? (was.entry ?? "") : ""),
        // Nothing is to be stored for a program that is given no key.
        lacks: () => (askedBy(runs).none ? undefined : `You have no credential that is sent to ${host() ?? "that address"} as ${placement()}.`),
      });
      return { ...its, lacks: () => its.lacks() ?? (stored.isUnread(row().entry ?? "") ? [UNREAD] : undefined) };
    },
  },
  { name: "url", label: "Its address", like: "the provider's own" },
];
const isSameKey = (one: Row, other: Row) => one.provider === other.provider && one.entry === other.entry && urlOf(one) === urlOf(other);
/** What is asked of a provider is posted to it. */
const posted = (key: Row) => ({ url: urlOf(key), methods: ["POST"], as: PROVIDERS[key.provider ?? ""]?.placement ?? "" });
/** Why the driver of a program that `runs` so does not take `key`, or nothing where it does. */
function untaken({ provider = "" }: Row, runs: Runs): string | undefined {
  const { providers, none } = askedBy(runs);
  if (providers.includes(provider)) return undefined;
  return none ? `${none} Remove this key.` : `${driverOf(runs.command)} asks ${providers.join(" or ")} with a key, and not ${provider}. Choose another provider, or remove this key.`;
}

/** The environment that was filled in, beside the one that `is`. */
const environmentOf = (filled: Row[], stored: Stored, is: Environment = []) =>
  filled.map(({ name = "", kind, text = "", entry, field }) => {
    if (kind === "text") return { name, is: { text } };
    if (!entry) throw new Missing(`Which credential ${name || "a variable"} is has to be chosen.`);
    const isThere = is.some((one) => "credential" in one.is && one.is.credential.entry === entry && one.is.credential.field === (field || undefined));
    if (!field && !isThere && stored.kindOf(entry) === "bundle") throw new Missing(`${name || "A variable"} is one of the secrets of a bundle. Say which.`);
    return { name, is: { credential: { entry, ...(field && { field }) } } };
  });
const environmentIs = (environment: Environment) => environment.map(({ name, is }) => ("text" in is ? { name, kind: "text", text: is.text } : { name, kind: "entry", entry: is.credential.entry, field: is.credential.field ?? "" }));

const DID = { installed: "It is installed", updated: "It is up to date now", unchanged: "It was up to date", unknown: "It was done, and the program does not say which version it is" };
const NOT_DONE = {
  failed: "The installation or update failed. See that it may reach its maker's hosts and that its folder has room, and try again.",
  signed_out: "It wants to be signed in to first. Press “Sign in”, and try again.",
  unsupported: "It cannot be installed or updated from here. Do it at its terminal, by its maker's own instructions.",
};

/** What is said of a folder once it was emptied. */
const GONE = "What was in it is gone.";

/** Why a program did not reach a host it asked for by name. */
const REFUSED: Record<RefusalReason, string> = {
  not_named: "It is none of the hosts it may reach.",
  no_ipv4: "It may reach this host, but this has no IPv4 address, and a program reaches a host by nothing else.",
};
/** How long after a program wrote something it is asked what it was refused: what it says of a host comes as it is refused, and in a stream. */
const SOON = 1000;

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
  /** The programs that may reach only the hosts they name: no other is refused any. */
  const bounded = new Set<string>();
  /** Which hosts `program` asked for by name and did not reach, the last first, read as `read` is called, which resolves to whether they were. `none` is what it says where there are none, and where they could not be read it says what it said. */
  function refusals(program: string, none?: string): { element: HTMLElement; read(says?: (sentence: string) => void): Promise<boolean> } {
    const element = el("div", { class: "refused", hidden: "" });
    const reads = turns();
    return {
      element,
      async read(says = () => {}) {
        const isLast = reads();
        const answer = await page.does(() => kernel.call("program.refusals", { program }), undefined, (sentence) => void (isLast() && says(sentence)));
        if (!answer || !isLast()) return false;
        const { refusals } = answer.refusals;
        element.hidden = refusals.length === 0 && none === undefined;
        element.replaceChildren(
          el("h4", {}, "Hosts it did not reach"),
          ...(refusals.length === 0 ? [el("p", { class: "quiet" }, none)] : [el("div", { class: "rows" }, ...refusals.map(({ host, reason, at }) => row(el("code", {}, host), `${when(at)} · ${REFUSED[reason]}`, reason === "not_named" && button("Let it reach this", () => change(program, host), { "aria-label": `Let ${program} reach ${host}` }))))]),
        );
        return true;
      },
    };
  }
  /** Whose are on the page, to be read once more after it was changed. */
  let told: { program: string; read(): Promise<boolean> } | undefined;
  /** The same of a program that is at no terminal, in the place of what is shown. */
  async function missed(program: string): Promise<void> {
    const isMine = turn();
    const { element, read } = refusals(program, "None that is still known. They are known until it is changed, or this CYFR stops.");
    if (!(await read((sentence) => void (isMine() && page.say(sentence)))) || !isMine()) return;
    close();
    told = { program, read };
    terminal.replaceChildren(el("h3", {}, program), element, el("div", { class: "acts" }, button("Close", () => (turn(), terminal.replaceChildren()))));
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
      const { program: name, command, way, sessions, ended, folder, revision, hosts } = program;
      if (hosts) bounded.add(name);
      else bounded.delete(name);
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
        way && hosts && button("Hosts it did not reach", () => missed(name)),
        way && button("Change", () => change(name)),
        page.act("program.delete", { program: name }, again),
      );
    },
    "You have no programs.",
  );
  const size = { columns: 100, rows: 30 };
  const stored = new Stored(ground, page);
  ends.push(() => stored.end());
  /** The form of a program, filled in as it `is`, and what is sent of it. */
  const asks = (is?: Inspected) => {
    const runs: Runs = { way: is?.way ?? ways[0]?.[0] ?? "", command: is?.command ?? "" };
    // The provider's own address is said by saying none.
    const before = is?.keys.map(({ provider, entry, url }): Row => ({ provider, entry, url: url === PROVIDERS[provider]?.url ? "" : url })) ?? [];
    /** Whether a key is as it was: then nothing is asked of where its credential goes. */
    const isLeft = (key: Row) => before.some((was) => isSameKey(key, was));
    /** Why a program that `now` runs so cannot have `key`, whose credential is `held` as far as that is known. */
    const wrong = (key: Row, now: Runs, held?: Entry | "unread") => {
      if (isLeft(key)) return now.command === is?.command ? undefined : untaken(key, now);
      return untaken(key, now) ?? (held && held !== "unread" ? misfit(held, posted(key)) : undefined);
    };
    const given: ReturnType<typeof rows> = rows(keys(stored, runs), before, {
      adds: "Add a key",
      none: () => askedBy(runs).none,
      wrong: (key) => wrong(key, runs, key.entry && !isLeft(key) ? stored.known(key.entry, () => given.follows()) : undefined),
    });
    const tells = (what: keyof Runs) => (text: string) => {
      runs[what] = text;
      given.follows();
    };
    let reaches: (host: string) => void = () => {};
    const fields: Field[] = [
      { name: "command", exact: true, kind: /[\r\n]/.test(runs.command) ? "long" : "text", value: runs.command, typed: tells("command") },
      { name: "environment", make: () => rows(variables(stored), environmentIs(is?.environment ?? []), { adds: "Add a variable" }) },
      { name: "keys", label: "Provider keys, which the program never sees", make: () => given },
      { name: "kept", kind: "number", label: "Megabytes of a folder it keeps, or 0", value: is && "kept" in is.folder ? is.folder.kept.megabytes : 0 },
      named("hosts", "May reach", HOSTS, is && (is.hosts ?? "all"), (names) => (reaches = names)),
    ];
    const sent = async ({ command, environment, keys, kept, hosts, way = runs.way }: Record<string, any>) => {
      const asked: Keys[number][] = [];
      for (const key of keys as Row[]) {
        const { provider = "", entry } = key;
        const says = wrong(key, { way, command }, entry && !isLeft(key) ? await stored.whole(entry) : undefined);
        // What is said under it is of now, too.
        given.follows();
        if (says !== undefined) throw new Missing(says);
        if (!entry) throw new Missing(`Which credential is the key for ${provider} has to be chosen, or the key removed.`);
        asked.push({ provider, entry, url: urlOf(key) } as Keys[number]);
      }
      return {
        command,
        environment: environmentOf(environment, stored, is?.environment),
        keys: asked,
        folder: kept > 0 ? { kept: { megabytes: kept } } : { scratch: {} },
        ...(hosts === "all" ? {} : { hosts }),
      };
    };
    return { fields, sent, tells, reaches: (host: string) => reaches(host) };
  };
  /** How a program that was made or changed is spoken of later: with what its home warns of. */
  const made = ({ warnings = [] }: Made) => ["It is done.", ...warnings].join(" ");
  const changing = el("div", {});
  const chosen = turns();
  /** The form that is open, and what has the program reach one more host once it is sent. */
  let changes: { program: string; form: HTMLElement; reaches(host: string): void } | undefined;
  /** Puts `host` in the form that is open. It was asked for from further down. */
  const adds = (host: string) => {
    changes?.reaches(host);
    changes?.form.scrollIntoView({ block: "nearest" });
  };
  /** Opens the form of `program` as it is, and with the host it is `to` reach. What is typed in one that is open stays. */
  async function change(program: string, to?: string): Promise<void> {
    if (to !== undefined && changes?.program === program && changes.form.isConnected && changes.form.hasAttribute("open")) return adds(to);
    const isMine = chosen();
    const inspected = await page.does(() => kernel.call("program.inspect", { program }), undefined, (sentence) => void (isMine() && page.say(sentence)));
    if (!inspected || !isMine()) return;
    const is = inspected.program;
    const { fields, sent, reaches } = asks(is);
    const form = page.form("program.update", fields, async (filled) => ({ ...(await sent(filled)), program, seen: is.revision }), () => (changing.replaceChildren(), told?.program === program && told.read(), list.again()), `Change ${program}`, undefined, { of: () => program, ended: ({ updated }) => made(updated) });
    form.setAttribute("open", "");
    changing.replaceChildren(form);
    changes = { program, form, reaches };
    if (to !== undefined) adds(to);
  }
  const adding = asks();
  const add = page.form("program.create", [{ name: "program", like: "claude" }, { name: "way", kind: "choice", options: ways, typed: adding.tells("way") }, ...adding.fields], async (filled) => ({ ...(await adding.sent(filled)), program: filled.program, way: filled.way as ProgramCreateArgs["way"] }), ({ created }) => (page.feedback((created.warnings ?? []).join(" ")), list.again()), undefined, undefined, { ended: ({ created }) => made(created) });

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
    const refused = refusals(program);
    told = { program, read: refused.read };
    let asks: ReturnType<typeof setTimeout> | undefined;
    const asksSoon = () => {
      if (!bounded.has(program)) return;
      asks ??= setTimeout(() => {
        asks = undefined;
        void refused.read();
      }, SOON);
    };
    if (bounded.has(program)) void refused.read();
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
        asksSoon();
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
      clearTimeout(asks);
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
    terminal.replaceChildren(el("h3", {}, program), shown, output.element, typed, trouble, refused.element, el("div", { class: "acts" }, button("Stop watching", () => close()), ends));
  }
  return part("Programs", list.element, changing, terminal, add);
}

/** What a terminal is told, without what moves its cursor and colours its letters: this shows lines, and is no terminal. */
export const plain = (text: string): string => text.replace(/\u001b(?:\[[0-?]*[ -/]*[@-~]|\][^\u0007\u001b]*(?:\u0007|\u001b\\)?|[@-Z\\-_])/g, "").replace(/\r(?!\n)/g, "\n").replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, "");
