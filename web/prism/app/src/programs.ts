// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The programs a person added, and the terminal of each.

import { fromBase64, toBase64 } from "./blobs.ts";
import { button, el, sure } from "./dom.ts";
import type { Environment, Keys, Made, ProgramCreateArgs, ProgramInspectAnswer, RefusalReason } from "./gen/program.ts";
import type { Entry, Listed } from "./gen/vault.ts";
import { Refused } from "./kernel.ts";
import { type Field, type Ground, type Listing, Missing, type Page, bytes, facts, metadata, part, row, turns, untilCancelled, when } from "./parts.ts";
import { reading } from "./reading.ts";
import { type Column, type NamedWords, type Picks, type Row, has, named, rows } from "./rows.ts";
import { type Request, Stored, UNREAD, fitting, goesTo, hostOf, listed, misfit } from "./settings/credentials.ts";
import { written } from "./written.ts";
import { type Choice, apart, quoted } from "../../shared/src/names.ts";

const AS_OPENAI: readonly Request[] = [["POST", "/responses"], ["POST", "/responses/compact"], ["POST", "/chat/completions"], ["GET", "/models"]];
/** Where each provider is asked, unless its key is one of another address, where in a request it reads a key (`Provider::placed`), and what a program asks there, past that address (`Provider::asks`). */
const PROVIDERS: Record<string, { url: string; placement: string; asks: readonly Request[] }> = {
  anthropic: { url: "https://api.anthropic.com", placement: "x-api-key: {}", asks: [["POST", "/v1/messages"], ["POST", "/v1/messages/count_tokens"], ["GET", "/v1/models"]] },
  openai: { url: "https://api.openai.com/v1", placement: "authorization: Bearer {}", asks: AS_OPENAI },
  xai: { url: "https://api.x.ai/v1", placement: "authorization: Bearer {}", asks: AS_OPENAI },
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
/** What a program's form is filled in with: as the program is, or as it was sent and handed back. */
type Written = Pick<ProgramCreateArgs, "command" | "environment" | "folder" | "hosts" | "keys"> & { way?: string | undefined };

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
const posted = (key: Row) => {
  const its = PROVIDERS[key.provider ?? ""];
  return { url: urlOf(key), methods: ["POST"], ...(its && { oneOf: its.asks }), as: its?.placement ?? "" };
};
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

/** How much of its folder a program fills, in the megabytes its limit is said in: something is never said to be nothing. */
function filled(count: number): string {
  const [megabytes, least] = [count / 2 ** 20, 0.1];
  return count > 0 && megabytes < least ? `less than ${least.toLocaleString()}` : megabytes.toLocaleString(undefined, { maximumFractionDigits: 1 });
}

/** What a program may take of the machine: what it sees there says nothing of it. */
const MEMORY = "It is held to a bound of memory, whatever it asks for.";

/** What is said of a folder once it was emptied. */
const GONE = "What was in it is gone.";

/** The programs a person added that are used in the way `way`, by name. */
export async function programChoices({ kernel }: Ground, way: "mcp" | "brain"): Promise<Choice[]> {
  const { programs } = await kernel.call("program.list", {});
  return programs.programs.filter((one) => one.way === way).map(({ program }) => [program, program]);
}

/** Why a program did not reach a host it asked for by name, and what to do about it. */
const REFUSED: Record<RefusalReason, string> = {
  not_named: "It is none of the hosts it may reach.",
  no_ipv4: "It may reach this host, but the host had no IPv4 address when the program started, and a program reaches nothing else. Use another host that has one, or start the program again once this one does.",
};
/** How long after its last answer a terminal that is looked at asks again what its program was refused: a program need not write anything of it. */
const EVERY = 4000;
/** Whether `element` is on the screen of whoever looks at this page. */
const isSeen = (element: HTMLElement): boolean => {
  const { y, height } = element.getBoundingClientRect();
  return element.isConnected && document.visibilityState !== "hidden" && y + height >= 0 && y <= innerHeight;
};

/** The programs a person added, and the terminal of each. */
export function programs(ground: Ground, page: Page, ends: (() => void)[]): HTMLElement {
  const { kernel } = ground;
  const terminal = el("div", { class: "terminal" });
  let close = () => {};
  /** Turns at what is shown of one program, below the list. */
  const turn = turns();
  // What was asked for and opens after that is shown nowhere.
  ends.push(() => (turn(), close()));
  const ways: [string, string][] = [["terminal", "At its terminal"], ["mcp", "A server of tools"], ["brain", "What your Aqua thinks with"]];
  /** Ends a session of a program that is at no terminal, which was opened `at`. */
  const ending = (program: string, session: string, at: string, again: () => unknown) => sure(`End the one opened ${at}`, async () => {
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
  /** The programs that may reach every public host, each at the revision it may: as it is there it is refused none. */
  const everywhere = new Map<string, number>();
  /**
   * Which hosts `program` asked for by name and did not reach, the last first, read as `read` is called, which resolves
   * to whether they were. Those are of the program as it is now: where what is looked at is `of` another revision, there
   * are none to show. `none` is what it says where there are none. Where they could not be read it says
   * what it said, and why only to whoever asks with `says`.
   */
  function refusals(program: string, { of, none }: { of?: number; none?: string }): { element: HTMLElement; read(says?: (sentence: string) => void): Promise<boolean> } {
    const element = el("div", { class: "refused", hidden: "" });
    const reads = turns();
    let shown = "";
    return {
      element,
      async read(says) {
        const isLast = reads();
        const asked = () => kernel.call("program.refusals", { program });
        const answer = await (says ? page.does(asked, undefined, (sentence) => void (isLast() && says(sentence))) : asked().catch(() => undefined));
        if (!answer || !isLast()) return false;
        const { revision } = answer.refusals;
        const refusals = of !== undefined && of !== revision ? [] : answer.refusals.refusals;
        const now = JSON.stringify([revision, refusals]);
        // What is there already stays, with whatever is pointed at in it.
        if (now === shown) return true;
        shown = now;
        element.hidden = refusals.length === 0 && none === undefined;
        element.replaceChildren(
          el("h4", {}, "Hosts it did not reach"),
          ...(refusals.length === 0 ? [el("p", { class: "quiet" }, none)] : [el("div", { class: "rows" }, ...refusals.flatMap(({ host, reason, at }) => {
            /** Why it is in no form, beside it. */
            const why = el("p", { class: "row-trouble", role: "alert" });
            const lets = async () => void (why.textContent = (await change(program, { host, of: revision })) ?? "");
            return [row(el("code", {}, host), `${when(at)} · ${REFUSED[reason]}`, reason === "not_named" && button("Let it reach this", lets, { "aria-label": `Let ${program} reach ${host}` })), why];
          }))]),
        );
        return true;
      },
    };
  }
  /** Whose are on the page, to be read once more after it was changed. */
  let told: { program: string; read(): unknown } | undefined;
  /** The same of a program that is at no terminal, in the place of what is shown. */
  async function missed(program: string): Promise<void> {
    const isMine = turn();
    const { element, read } = refusals(program, { none: "None that is still known. They are known until it is changed, or this CYFR stops." });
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
    const held = count === undefined ? "How much is in it is measured while the program runs, and is not known now." : `It holds ${filled(count)} of them.`;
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
  /** Has a program installed, which takes as long as its maker's installer does. What the program said of it stands between marks, as its own, and all of it. */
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
        page.say([NOT_DONE[why], version && `Version ${version} is there now.`, says && `It said: ${quoted(says, says.length)}`].filter(Boolean).join(" "));
      }
    });
    return made;
  };
  /** Each program that a session is being opened of, with what was pressed for it. */
  const opening = new Map<string, string>();
  const starts = el("p", { class: "quiet", role: "status" });
  /** Opens a session of `program`, a terminal or one to sign in at: one, however often it is pressed until that is there. */
  const opens = (program: string, label: string, as?: { sign_in: number }) => {
    const pressed = opening.get(program);
    const made = button(pressed === label ? "Opening…" : label, async () => {
      if (opening.has(program)) return;
      opening.set(program, label);
      made.disabled = true;
      made.textContent = "Opening…";
      starts.textContent = `Opening a terminal${as ? " to sign in at" : ""}. The first one takes some seconds.`;
      // Its row is made anew, with everything there that opens one.
      void list.again();
      await open(program, as);
    });
    made.disabled = pressed !== undefined;
    return made;
  };
  const list: Listing = page.list(
    async () => ({ items: (await kernel.call("program.list", {})).programs.programs }),
    (program, again) => {
      const { program: name, command, way, sessions, ended, folder, revision, hosts } = program;
      if (hosts) everywhere.delete(name);
      else everywhere.set(name, revision);
      const [thinks, kept] = [way === "brain", "kept" in folder];
      const openedAt = new Map(apart(sessions.map(({ session, opened_at }) => [session, when(opened_at)]), [], (at) => at));
      return row(
        name,
        metadata(way ? ways.find(([of]) => of === way)?.[1] : "Can no longer be used. You can remove it.", el("code", {}, command), `${sessions.length} open`, ended[0] && `Last ended: ${ended[0].reason}`, thinks && !kept && "It keeps no folder, so nothing can be installed in it and no sign-in stays. Change it to keep one."),
        thinks && kept && installs(name, revision, again),
        thinks && kept && opens(name, "Sign in", { sign_in: revision }),
        way && way !== "mcp" && opens(name, "Open a terminal"),
        ...sessions.map(({ session, way: used }) => {
          const at = openedAt.get(session) ?? "";
          return used === "terminal" ? button(`Watch the one opened ${at}`, () => watch(name, session, revision)) : ending(name, session, at, again);
        }),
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
  /** The form of a program, filled in as it `is`, or with what was `filled` in before and handed back, and what is sent of it. */
  const asks = (is?: Inspected, filled: Written | undefined = is) => {
    const runs: Runs = { way: filled?.way ?? ways[0]?.[0] ?? "", command: filled?.command ?? "" };
    // The provider's own address is said by saying none.
    const rowsOf = (keys: Keys = []) => keys.map(({ provider, entry, url }): Row => ({ provider, entry, url: url === PROVIDERS[provider]?.url ? "" : url }));
    // What a key was is what the program has, and not what was filled in: only that is left unasked.
    const before = rowsOf(is?.keys);
    /** Whether a key is as it was: then nothing is asked of where its credential goes. */
    const isLeft = (key: Row) => before.some((was) => isSameKey(key, was));
    /** Why a program that `now` runs so cannot have `key`, whose credential is `held` as far as that is known. */
    const wrong = (key: Row, now: Runs, held?: Entry | "unread") => {
      if (isLeft(key)) return now.command === is?.command ? undefined : untaken(key, now);
      return untaken(key, now) ?? (held && held !== "unread" ? misfit(held, posted(key)) : undefined);
    };
    const given: ReturnType<typeof rows> = rows(keys(stored, runs), rowsOf(filled?.keys), {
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
      { name: "command", exact: true, kind: /[\r\n]/.test(runs.command) ? "long" : "text", value: runs.command, about: MEMORY, typed: tells("command") },
      { name: "environment", make: () => rows(variables(stored), environmentIs(filled?.environment ?? []), { adds: "Add a variable" }) },
      { name: "keys", label: "Provider keys, which the program never sees", make: () => given },
      { name: "kept", kind: "number", label: "Megabytes of a folder it keeps, or 0", value: filled && "kept" in filled.folder ? filled.folder.kept.megabytes : 0 },
      named("hosts", "May reach", HOSTS, filled && (filled.hosts ?? "all"), (names) => (reaches = names)),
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
  let changes: { program: string; revision: number; form: HTMLElement; reaches(host: string): void } | undefined;
  /** Puts `host` in the form that is open. It was asked for from further down. */
  const adds = (host: string) => {
    changes?.reaches(host);
    changes?.form.scrollIntoView({ block: "nearest" });
  };
  /**
   * Opens the form of `program` as it is, and with the host it is `to` reach, which was refused to it at the revision
   * `of`: to the program as it is by now that says nothing. A form that is open stays as it is filled in, whichever
   * revision it is of. Resolves to why the host was put in none, where that is said beside it.
   */
  async function change(program: string, to?: { host: string; of: number }): Promise<string | undefined> {
    const open = changes?.form.isConnected && changes.form.hasAttribute("open") ? changes : undefined;
    if (to && open && open.program !== program) return `Change is open for ${open.program}, and what you filled in there is still there. Send or cancel it, and then add this host.`;
    if (to && open?.revision === to.of) return void adds(to.host);
    if (to && open && open.revision < to.of) return `${program} was changed since you opened Change, and was refused this as it is now. What you filled in is still there. Cancel it and press Change again to add this host.`;
    const isMine = chosen();
    const from = document.activeElement;
    const inspected = await page.does(() => kernel.call("program.inspect", { program }), undefined, (sentence) => void (isMine() && page.say(sentence)));
    if (!inspected || !isMine()) return;
    const is = inspected.program;
    if (to && is.revision !== to.of) {
      page.say(`${program} was changed since it was refused ${to.host}, so that was not added.`);
      void told?.read();
      void list.again();
      return;
    }
    const { fields, sent, reaches } = asks(is);
    const form = page.form("program.update", fields, async (filled) => ({ ...(await sent(filled)), program, seen: is.revision }), () => (changing.replaceChildren(), told?.program === program && told.read(), list.again()), `Change ${program}`, undefined, { of: () => program, ended: ({ updated }) => made(updated) });
    form.setAttribute("open", "");
    changing.replaceChildren(form);
    untilCancelled(form, from, () => changing.replaceChildren());
    changes = { program, revision: is.revision, form, reaches };
    if (to) adds(to.host);
  }
  /** The form that adds a program, begun empty or `filled` in with what was handed back, for a program of that name. */
  const makes = (filled?: Written & { program: string }) => {
    const adding = asks(undefined, filled);
    return page.form("program.create", [{ name: "program", like: "claude", value: filled?.program ?? "" }, { name: "way", kind: "choice", options: ways, value: filled?.way ?? "", typed: adding.tells("way") }, ...adding.fields], async (filled) => ({ ...(await adding.sent(filled)), program: filled.program, way: filled.way as ProgramCreateArgs["way"] }), ({ created }) => (page.feedback((created.warnings ?? []).join(" ")), list.again()), undefined, undefined, { ended: ({ created }) => made(created) });
  };
  /** The form that adds a program, as it stands now. */
  let adding = makes();
  const add = el("div", {}, adding);
  /** What a credential is called, of those `all` there are: one that is not among them cannot be read any more. */
  const calls = (all: readonly Listed[]) => (entry: string) => all.find((one) => one.entry === entry)?.name ?? "a credential that cannot be read any more";
  /** What was sent of a program, as text to take over by hand: every credential by what it is called. */
  const sentOf = ({ way, command, environment = [], keys = [], folder, hosts }: Written, called: (entry: string) => string, program?: string) =>
    facts({
      ...(program === undefined ? {} : { program }),
      ...(way === undefined ? {} : { used: ways.find(([of]) => of === way)?.[1] ?? way }),
      command,
      environment: environment.map(({ name, is }) => `${name} = ${"text" in is ? is.text : `${called(is.credential.entry)}${is.credential.field ? `, ${is.credential.field}` : ""}`}`).join("; ") || "Nothing",
      keys: keys.map(({ provider, entry, url }) => `${provider}: ${called(entry)}, at ${url}`).join("; ") || "None",
      folder: "kept" in folder ? `${folder.kept.megabytes} megabytes kept` : "None kept",
      may_reach: hosts ? hosts.join(", ") || "No host" : "Every public host",
    });
  /** Why nothing is opened over a form that stands open: what its person filled in there is theirs to send or to leave first. */
  const unleft = (): string | undefined => {
    const open = changes?.form.isConnected && changes.form.hasAttribute("open") ? `Change is open for ${changes.program}` : adding.hasAttribute("open") ? "Add this program is open" : undefined;
    return open && `${open}, and what you filled in there is still there. Send or close it, and then open this again.`;
  };
  /**
   * Opens what was handed back, once its person asks for it. It is filled in as it was sent only where nothing moved: the
   * program at the revision it was sent for, and every credential it names still the very same. Anywhere else the form
   * opens on what is there now, and what was sent stands above it as text. Resolves to why it was not opened.
   */
  async function reopens(sent: Written & { program: string; seen?: number }, isWanted: () => boolean): Promise<string | undefined> {
    const { program, seen, ...filled } = sent;
    const names = [...(filled.environment ?? []).flatMap(({ is }) => ("credential" in is ? [is.credential.entry] : [])), ...(filled.keys ?? []).map(({ entry }) => entry)];
    const isMine = chosen();
    const [all, inspected] = await Promise.all([
      listed(ground),
      seen === undefined ? undefined : kernel.call("program.inspect", { program }).catch((error: unknown) => (error instanceof Refused && error.refusal.class === "not_found" ? undefined : Promise.reject(error))),
    ]);
    if (!isWanted()) return undefined;
    // Whatever was opened or typed while that was read stays as it is.
    const open = unleft();
    if (open) return open;
    if (!isMine()) return "Something else was opened meanwhile. Press Open it again.";
    const called = calls(all);
    const isHeld = names.every((entry) => all.some((one) => one.entry === entry));
    const is = inspected && "program" in inspected ? inspected.program : undefined;
    if (seen !== undefined && inspected && !is) return "It could not be read just now.";
    if (is) {
      const isAsSent = is.revision === seen && isHeld;
      const { fields, sent: sends, reaches } = isAsSent ? asks(is, { ...filled, way: is.way }) : asks(is);
      const form = page.form("program.update", fields, async (filled) => ({ ...(await sends(filled)), program, seen: is.revision }), () => (changing.replaceChildren(), told?.program === program && told.read(), list.again()), `Change ${program}`, undefined, { of: () => program, ended: ({ updated }) => made(updated) });
      changing.replaceChildren(form);
      changes = { program, revision: is.revision, form, reaches };
      page.again(form, isAsSent ? undefined : { why: is.revision === seen ? `A credential you gave ${program} is not the same any more.` : `${program} was changed since you sent this, so the form shows it as it is now.`, was: sentOf(filled, called) });
      return undefined;
    }
    const isAsSent = seen === undefined && isHeld;
    adding = isAsSent ? makes({ ...filled, program }) : makes();
    add.replaceChildren(adding);
    page.again(adding, isAsSent ? undefined : { why: seen === undefined ? "A credential you gave it is not the same any more." : `${program} is gone, so this is the form for a new program.`, was: sentOf(filled, called, program) });
    return undefined;
  }
  for (const op of ["program.create", "program.update"] as const) page.hands(op, ({ program }) => program, reopens);

  async function open(program: string, as: { sign_in?: number } = {}): Promise<void> {
    const isMine = turn();
    const answer = await page.does(() => kernel.call("program.session", { program, act: { open: { ...size, ...as } } }));
    opening.delete(program);
    if (opening.size === 0) starts.textContent = "";
    // Opened late it is there to be watched, in its row.
    if (answer && "opened" in answer && isMine()) watch(program, answer.opened.session, answer.opened.revision);
    void list.again();
  }
  /** Shows the terminal `session` of `program`, which runs it as it is at the revision `of`, where that is known. */
  function watch(program: string, session: string, of?: number): void {
    turn();
    close();
    const shown = el("pre", { class: "log", "aria-label": `What ${program} writes`, tabindex: "0" });
    const typed = el("input", { "aria-label": `Type to ${program}`, autocomplete: "off", autocorrect: "off", autocapitalize: "none", spellcheck: "false", placeholder: "Type a line, and press Enter" });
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
    const log = written(shown);
    const write = (text: string) => {
      const whole = begun + text;
      // What moves the cursor, or ends a line, may come in two pieces: its beginning waits for the rest.
      begun = /(?:\u001b(?:\[[0-?]*[ -/]*|\][^\u0007\u001b]{0,4096})?|\r)$/.exec(whole)?.[0] ?? "";
      log.write(plain(whole.slice(0, whole.length - begun.length)));
    };
    const refused = refusals(program, of === undefined ? {} : { of });
    let over = false;
    // One whose revision nobody knows is of a program that is another by now.
    const isRefusedNone = of === undefined || everywhere.get(program) === of;
    let next: ReturnType<typeof setTimeout> | undefined;
    let [isReading, isLeft, owed] = [false, false, 0];
    /**
     * Reads what it was refused where anybody sees it, one reading at a time however long each takes, for as long as the
     * session goes on and until what is owed was read. What it asked for at its end is known once it is over.
     */
    const looks = async (): Promise<void> => {
      clearTimeout(next);
      if (isReading) return;
      const owes = owed;
      isReading = true;
      const isRead = isSeen(shown) && (await refused.read());
      isReading = false;
      if (isLeft || (isRead && over && owes === owed)) return;
      if (owes !== owed) return looks();
      next = setTimeout(looks, EVERY);
    };
    /** One more is owed, which begins after this. */
    const owes = () => {
      if (isRefusedNone) return;
      owed++;
      void looks();
    };
    told = { program, read: owes };
    /** Whether the home says its output anew. What is shown goes as the first of that comes: of a session that is over it holds none, and says the end alone. */
    let anew = false;
    const output = reading(kernel, "this terminal", "program.output", { program, session }, {
      item(said) {
        if (anew && !("ended" in said)) {
          log.clear();
          begun = "";
          reads = new TextDecoder();
        }
        anew = false;
        if ("base64" in said) write(reads.decode(fromBase64(said.base64), { stream: true }));
        else if ("missed" in said) write(`\n[${said.missed} bytes were written too fast to show]\n`);
        else {
          write(`\n[It ended${said.ended.reason ? `: ${said.ended.reason}` : ""}]\n`);
          over = typed.disabled = true;
          owes();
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
      isLeft = true;
      clearTimeout(next);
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
    terminal.replaceChildren(el("h3", {}, program), log.element, output.element, typed, trouble, refused.element, el("div", { class: "acts" }, button("Stop watching", () => close()), ends));
    owes();
  }
  return part("Programs", list.element, starts, changing, terminal, add);
}

/** What a terminal is told, without what moves its cursor and colours its letters: this shows lines, and is no terminal. */
export const plain = (text: string): string => text.replace(/\u001b(?:\[[0-?]*[ -/]*[@-~]|\][^\u0007\u001b]*(?:\u0007|\u001b\\)?|[@-Z\\-_])/g, "").replace(/\r(?!\n)/g, "\n").replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, "");
