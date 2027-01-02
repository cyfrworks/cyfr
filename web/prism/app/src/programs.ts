// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The programs a person has, how each stands and its terminal, and those that
// CYFR knows to add.

import { words } from "./catalog.ts";
import { button, comesBack, el, focuses, sure } from "./dom.ts";
import type { Environment, Keys, Made, Program, ProgramCreateArgs, ProgramInspectAnswer, RefusalReason } from "./gen/program.ts";
import type { Entry, Listed } from "./gen/vault.ts";
import { Refused } from "./kernel.ts";
import { aquasProgram } from "./keyed.ts";
import { addable, isAquas, need, thereOf, titleOf } from "./known.ts";
import { type Field, type Ground, type Listing, Missing, type Page, bytes, facts, fillsIn, inRow, metadata, part, row, turns, unleft, untilCancelled, when } from "./parts.ts";
import { type Column, type NamedWords, type Picks, type Row, has, named, rows } from "./rows.ts";
import type { Size } from "./screen.ts";
import { type Watched, closes, watched } from "./session.ts";
import { setups } from "./setup.ts";
import { Stored, UNREAD, fitting, goesTo, hostOf, listed, misfit } from "./settings/credentials.ts";
import type { Act } from "./standing.ts";
import { away, stand } from "./standing-view.ts";
import { CHANGED, isRefusedFor, standingsOf } from "./standings.ts";
import { sizeIn } from "./terminal.ts";
import { type Choice, apart } from "../../shared/src/names.ts";
import { KNOWN, addedBy, driverOf, knownOf } from "../../shared/src/setups.ts";

const AS_OPENAI = ["/responses", "/chat/completions"];
/** Where each provider is asked, unless its key is one of another address, where in a request it reads a key (`Provider::placed`), and by which paths past that address a model is asked there (`Provider::asks`). */
const PROVIDERS: Record<string, { name: string; url: string; placement: string; models: readonly string[] }> = {
  anthropic: { name: "Anthropic", url: "https://api.anthropic.com", placement: "x-api-key: {}", models: ["/v1/messages"] },
  openai: { name: "OpenAI", url: "https://api.openai.com/v1", placement: "authorization: Bearer {}", models: AS_OPENAI },
  xai: { name: "xAI", url: "https://api.x.ai/v1", placement: "authorization: Bearer {}", models: AS_OPENAI },
};
/** What a provider is called. */
const providerName = (provider: string): string => PROVIDERS[provider]?.name ?? provider;
/** What a program is used as and its command, as far as they are filled in. */
interface Runs {
  way: string;
  command: string;
}
/** The providers a key can be given for: the driver's own, and every one until there is a command. With none, why there is none. */
function askedBy({ way, command }: Runs): { providers: string[]; none?: string } {
  if (way !== "brain") return { providers: [], none: "Only a program your Aqua uses gets a provider’s key." };
  const driver = driverOf(command);
  if (driver === "") return { providers: Object.keys(PROVIDERS) };
  const its = knownOf(command)?.asks;
  if (!its) return { providers: [], none: `A key goes to a program whose command starts with one of these, and ${driver} isn’t one: ${KNOWN.filter(({ asks }) => asks.length > 0).map(({ driver }) => driver).join(", ")}.` };
  return its.length > 0 ? { providers: [...its] } : { providers: [], none: `${driver} takes no key. Sign in to it instead.` };
}

type Inspected = ProgramInspectAnswer["program"];
/** What a program's form is filled in with: as the program is, or as it was sent and handed back. */
type Written = Pick<ProgramCreateArgs, "command" | "environment" | "folder" | "hosts" | "keys"> & { way?: string | undefined };

const HOSTS: NamedWords = { all: "Every public host", only: "Only these hosts", one: "A host", like: "api.example.com" };
/** Said before one is stored from here. */
const LEAVES = " You’ll sign for the new one, and what you filled in here is lost. ";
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
    pick: (_, { entry = "" }, isThere) => picks(stored, isThere, { fits: isShown, stood: () => entry, lacks: () => "Reagents and programs can’t read any of your credentials. Allow that when you add one." }),
    has: ({ kind }) => kind === "entry",
  },
  {
    name: "field",
    label: "Which secret of the bundle",
    like: "a bundle's field",
    of: "entry",
    // What was there already stays what it is.
    has: ({ kind, entry = "" }, was) => kind === "entry" && (stored.kindOf(entry) === "bundle" || (entry === was.entry && !!was.field)),
  },
];

/** Where the key of a row goes. */
const urlOf = ({ provider = "", url = "" }: Row) => url.trim() || (PROVIDERS[provider]?.url ?? "");
const keys = (stored: Stored, runs: Runs): Column[] => [
  { name: "provider", label: "Provider", options: () => askedBy(runs).providers.map((provider) => [provider, providerName(provider)]) },
  {
    name: "entry",
    label: "Credential",
    pick(row, was, isThere) {
      const [placement, host] = [() => PROVIDERS[row().provider ?? ""]?.placement, () => hostOf(urlOf(row()))];
      const its = picks(stored, isThere, {
        fits: (one) => ["api_key", "oauth"].includes(one.kind) && one.placement === placement() && (host() === undefined || goesTo(one.hosts, host() ?? "")),
        stood: () => (row().provider === was.provider && urlOf(row()) === urlOf(was) ? (was.entry ?? "") : ""),
        // Nothing is to be stored for a program that is given no key.
        lacks: () => (askedBy(runs).none ? undefined : `You have no credential that may be sent to ${host() ?? "that address"} as ${placement()}.`),
      });
      return { ...its, lacks: () => its.lacks() ?? (stored.isUnread(row().entry ?? "") ? [UNREAD] : undefined) };
    },
  },
  { name: "url", label: "Its address", like: "the provider's own" },
];
const isSameKey = (one: Row, other: Row) => one.provider === other.provider && one.entry === other.entry && urlOf(one) === urlOf(other);
/** A model is asked by what is posted to its provider. */
const posted = (key: Row) => {
  const its = PROVIDERS[key.provider ?? ""];
  return { url: urlOf(key), methods: ["POST"], ...(its && { oneOf: its.models }), as: its?.placement ?? "" };
};
/** Why the driver of a program that `runs` so does not take `key`, or nothing where it does. */
function untaken({ provider = "" }: Row, runs: Runs): string | undefined {
  const { providers, none } = askedBy(runs);
  if (providers.includes(provider)) return undefined;
  return none ? `${none} Remove this key.` : `${driverOf(runs.command)} uses a key for ${providers.map(providerName).join(" or ")}, not ${providerName(provider)}. Choose another provider, or remove this key.`;
}

/** The environment that was filled in, beside the one that `is`. */
const environmentOf = (filled: Row[], stored: Stored, is: Environment = []) =>
  filled.map(({ name = "", kind, text = "", entry, field }) => {
    if (kind === "text") return { name, is: { text } };
    if (!entry) throw new Missing(`Choose the credential for ${name || "the variable"}.`);
    const isThere = is.some((one) => "credential" in one.is && one.is.credential.entry === entry && one.is.credential.field === (field || undefined));
    if (!field && !isThere && stored.kindOf(entry) === "bundle") throw new Missing(`${name || "A variable"} is one secret of a bundle. Choose which.`);
    return { name, is: { credential: { entry, ...(field && { field }) } } };
  });
const environmentIs = (environment: Environment) => environment.map(({ name, is }) => ("text" in is ? { name, kind: "text", text: is.text } : { name, kind: "entry", entry: is.credential.entry, field: is.credential.field ?? "" }));

/** How much of its folder a program fills, in the megabytes its limit is said in: something is never said to be nothing. */
function filled(count: number): string {
  const [megabytes, least] = [count / 2 ** 20, 0.1];
  return count > 0 && megabytes < least ? `less than ${least.toLocaleString()}` : megabytes.toLocaleString(undefined, { maximumFractionDigits: 1 });
}

/** What a program may take of the machine: what it sees there says nothing of it. */
const MEMORY = "Its memory is limited, whatever it asks for.";

/** What is said of a folder once it was emptied. */
const GONE = "What was in it is gone.";

/** The programs a person added that are used in the way `way`, by name. */
export async function programChoices({ kernel }: Ground, way: "mcp" | "brain"): Promise<Choice[]> {
  const { programs } = await kernel.call("program.list", {});
  return programs.programs.filter((one) => one.way === way).map(({ program }) => [program, program]);
}

/** Why a program did not reach a host it asked for by name, and what to do about it. */
const REFUSED: Record<RefusalReason, string> = {
  not_named: "It isn’t one of the hosts it can connect to.",
  no_ipv4: "It can connect to this host, but the host had no IPv4 address when the program started. Use a host that has one, or restart the program once this one does.",
};
/** How long after its last answer a terminal that is looked at asks again what its program was refused: a program need not write anything of it. */
const EVERY = 4000;
/** Whether `element` is on the screen of whoever looks at this page. */
const isSeen = (element: HTMLElement): boolean => {
  const { y, height } = element.getBoundingClientRect();
  return element.isConnected && document.visibilityState !== "hidden" && y + height >= 0 && y <= innerHeight;
};

/** What a program is used as, in words. */
const WAYS: [NonNullable<Program["way"]>, string][] = [["terminal", "A terminal you open"], ["mcp", "A tool server"], ["brain", "The program your Aqua uses"]];
/** The keys of a program's row that show something of it in the place below. */
const [LAST_ERRORS, FOLDER, UNREACHED, OPENS] = ["Its last errors", "Its folder", "Hosts it couldn’t reach", "Open terminal"];
/** The programs of this page's person: how each stands and what is next about it, its terminal, and those to add. */
export function programs(ground: Ground, page: Page): () => void {
  const { kernel } = ground;
  const ends: (() => void)[] = [];
  const terminal = el("div", { class: "terminal" });
  let close = () => {};
  /** Turns at what is shown of one program, below the list. */
  const turn = turns();
  // What was asked for and opens after that is shown nowhere.
  ends.push(() => (turn(), close()));
  /** The row of each program, as it was drawn last. */
  const drawn = new Map<string, HTMLElement>();
  const keysOf = (program: string) => [...(drawn.get(program)?.querySelectorAll("button") ?? [])];
  /** Ends a session of a program, which was opened `at`: one at a terminal too, without anybody watching it. Its key goes with it, and whoever pressed that is at the next one of its row. */
  const ending = (program: string, session: string, at: string, again: () => unknown) => {
    const made = sure(`End the one opened ${at}`, async () => {
      if (!(await closes(ground, (run) => page.does(run), program, session))) return;
      const keys = keysOf(program);
      const after = keys.slice(keys.indexOf(made) + 1).map(({ textContent }) => textContent);
      await again();
      backTo(program, after);
    });
    return made;
  };
  /** Has whoever pressed a key that is gone by now be in the row of `program`, at the first there is of those that are called so, or else at what unfolds the rest of it. */
  const backTo = (program: string, names: readonly (string | null | undefined)[]) => {
    // They may have turned to something else since.
    const at = document.activeElement;
    if (at?.isConnected && at !== document.body) return;
    const now = keysOf(program).filter((key) => !key.disabled && !key.closest<HTMLElement>(".row-below")?.hidden);
    focuses([...names, "Settings"].map((name) => now.find(({ textContent }) => textContent === name)).find(Boolean));
  };
  /** Closes what was shown of `program` by the key `name` of its row. */
  const shuts = (program: string, name: string) => button("Close", () => {
    turn();
    terminal.replaceChildren();
    backTo(program, [name]);
  });
  /** By which key each terminal is watched. */
  const watching = new Map<string, string>();
  /** What a server of tools wrote of its errors, as its own words. */
  async function wrote(program: string): Promise<void> {
    const isMine = turn();
    const answer = await page.does(() => kernel.call("program.errors", { program }), undefined, (sentence) => void (isMine() && page.say(sentence)));
    if (!answer || !isMine()) return;
    close();
    const says =
      "said" in answer ? [el("p", { class: "quiet" }, `Its last errors, ${when(answer.said.at)}:`), el("pre", { class: "log", tabindex: "0" }, answer.said.text)]
      : "withheld" in answer ? [el("p", {}, `It wrote ${bytes(answer.withheld.bytes)} of errors, ${when(answer.withheld.at)}. They aren’t shown or kept, because they may hold what you signed in with in its folder.`)]
      : "unshown" in answer ? [el("p", {}, `It wrote errors, ${when(answer.unshown.at)}, that couldn’t be checked for your credentials, so they aren’t shown.`)]
      : [el("p", {}, "No errors, or none still kept. They’re kept until this CYFR stops.")];
    terminal.replaceChildren(el("h3", {}, called(program)), ...says, el("div", { class: "acts" }, shuts(program, LAST_ERRORS)));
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
          el("h4", {}, "Hosts it couldn’t reach"),
          ...(refusals.length === 0 ? [el("p", { class: "quiet" }, none)] : [el("div", { class: "rows" }, ...refusals.flatMap(({ host, reason, at }) => {
            /** Why it is in no form, beside it. */
            const why = el("p", { class: "row-trouble", role: "alert" });
            const lets = async () => void (why.textContent = (await change(program, { host, of: revision })) ?? "");
            return [row(el("code", {}, host), `${when(at)} · ${REFUSED[reason]}`, reason === "not_named" && button("Allow this host", lets, { "aria-label": `Let ${program} reach ${host}` })), why];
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
    const { element, read } = refusals(program, { none: "None still kept. They’re kept until the program is changed or this CYFR stops." });
    if (!(await read((sentence) => void (isMine() && page.say(sentence)))) || !isMine()) return;
    close();
    told = { program, read };
    terminal.replaceChildren(el("h3", {}, called(program)), element, el("div", { class: "acts" }, shuts(program, UNREACHED)));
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
    const held = count === undefined ? "Its size is measured only while the program runs." : `It holds ${filled(count)} of them.`;
    const closes = shuts(program, FOLDER);
    /** What was read of it until now is of before, and is said no more. */
    const emptied = () => {
      void list.again();
      // What it was installed as and signed in to went with that.
      void standings.again(all.filter((one) => one.program === program && isAquas(one)), true);
      panel.replaceChildren(el("p", { role: "status" }, GONE), el("div", { class: "acts" }, closes));
      void holds(program, `${GONE} `);
    };
    panel.replaceChildren(el("p", { role: "status" }, `${says}It keeps up to ${megabytes.toLocaleString()} megabytes. ${held}`), el("div", { class: "acts" }, page.act("program.empty", { program, seen: folder }, emptied), closes));
    if (panel.parentElement === terminal) return;
    close();
    terminal.replaceChildren(el("h3", {}, `The folder of ${called(program)}`), panel);
  }
  /** Each program that a session is being opened of. */
  const opening = new Set<string>();
  const starts = el("p", { class: "quiet", role: "status" });
  /** Opens a session of `program`, a terminal or one to sign in at: one, however often it is pressed until that is there. */
  const opens = (program: string, label: string) => {
    const isOpening = opening.has(program);
    const made = button(isOpening ? "Opening…" : label, () => {
      [made.disabled, made.textContent] = [true, "Opening…"];
      return open(program);
    });
    made.disabled = isOpening;
    return made;
  };
  const standings = standingsOf(kernel);
  /** What draws how each row's program stands. */
  const draws = new Map<string, () => void>();
  const nowhere = away(ground, standings);
  ends.push(standings.watch(() => {
    nowhere.draws();
    for (const draw of draws.values()) draw();
  }, () => list.again()));
  /** Whose rows show all there is to do with them. */
  const unfolded = new Set<string>();
  /** The program that the person's Aqua uses. */
  let used: string | undefined;
  const window = setups(ground, page, { changed: () => list.again(), keys: () => ground.go({ page: "settings", section: "aqua", keys: true }), at: (title) => inRow(page.element, title) });
  ends.push(() => window.ends());
  // What one press added, and its person signed for.
  page.added = async (name) => {
    await list.again();
    const program = all.find(({ program }) => program === name);
    if (program) window.sets({ program, beside: all }, "install");
  };
  /** What the one button of a row does. */
  const does = (program: Program, act: Act): unknown => {
    switch (act) {
      case "install":
      case "update":
        return window.sets({ program, beside: all }, "install");
      case "sign_in":
        return window.sets({ program, beside: all }, "sign_in");
      case "ask":
        return standings.again([program]);
      case "aqua":
        return ground.go({ page: "thread" });
    }
  };
  /** Removes `program` as it is at `revision`, which its row shows. One that is another by now stays: its row is read again, and whoever pressed is in it. */
  const removing = (program: string, revision: number, again: () => unknown) => {
    const { title, sentence } = words("program.delete");
    const made = sure(title, async () => {
      made.disabled = true;
      let isAnother = false;
      const gone = await page.does(() => kernel.call("program.delete", { program, seen: revision }).catch((error: unknown) => {
        isAnother = isRefusedFor(error, CHANGED);
        throw error;
      }));
      made.disabled = false;
      if (gone || isAnother) await again();
      if (isAnother) backTo(program, []);
    }, { comes: sentence });
    return made;
  };
  /** Everything else there is to do with a program, in its row. */
  const settles = (program: Program, again: () => unknown, updates: HTMLElement | false, signs: HTMLElement | false): HTMLElement => {
    const { program: name, command, way, sessions, ended, folder, revision, hosts } = program;
    const kept = "kept" in folder;
    const openedAt = new Map(apart(sessions.map(({ session, opened_at }) => [session, when(opened_at)]), [], (at) => at));
    return el("div", { class: "row-below" },
      facts({ ...(name !== titleOf(program, all) && { Name: name }), Command: command, ...(ended[0] && { "Last session": ended[0].reason }) }),
      el("div", { class: "acts" },
        ...sessions.flatMap(({ session, way: used }) => {
          const at = openedAt.get(session) ?? "";
          watching.set(session, `Watch the one opened ${at}`);
          return [used === "terminal" && button(`Watch the one opened ${at}`, () => watch(name, session, revision)), ending(name, session, at, again)];
        }),
        updates,
        signs,
        way === "mcp" && ended.length > 0 && button(LAST_ERRORS, () => wrote(name)),
        way && kept && button(FOLDER, () => keeps(name)),
        way && hosts && button(UNREACHED, () => missed(name)),
        way && button("Change", () => change(name)),
        removing(name, revision, again),
      ),
    );
  };
  /** All there are, as they were read last. */
  let all: Program[] = [];
  /** What the program of this name is called on the page. */
  const called = (name: string): string => {
    const program = all.find(({ program }) => program === name);
    return program ? titleOf(program, all) : name;
  };
  /** Has each that an Aqua may use asked how it stands, the one that this person's uses first. */
  const aquas = () => all.filter(isAquas).sort((one, other) => Number(other.program === used) - Number(one.program === used));
  const list: Listing = page.list(
    async () => {
      // Where it cannot be read which one the Aqua uses, it is the one that it was.
      const [{ programs }, uses] = await Promise.all([kernel.call("program.list", {}), aquasProgram(ground).catch(() => used)]);
      all = programs.programs;
      used = uses;
      return { items: all, shown() {
        standings.lists(all);
        window.sees(all);
        yours.hidden = all.length === 0;
        offers();
        standings.asks(aquas());
      } };
    },
    (program, again) => {
      const { program: name, command, way, sessions, revision, hosts } = program;
      if (hosts) everywhere.delete(name);
      else everywhere.set(name, revision);
      const title = titleOf(program, all);
      const at = isAquas(program) ? stand(standings, program, () => used === name, (step) => does(program, step)) : undefined;
      const terminal = way && way !== "mcp" && opens(name, OPENS);
      const updates = isAquas(program) && "kept" in program.folder && button("Update", () => standings.install(program));
      const signs = isAquas(program) && "kept" in program.folder && button("Sign in", () => window.sets({ program, beside: all }, "sign_in"));
      if (at) {
        const redraws = () => {
          at.draws();
          const is = standings.of(program);
          const isInstalling = is?.state === "installing";
          // Nothing of it is opened while its folder is written, nor before it is known to be there: a terminal of one that is not installed only says so and ends. Nothing is brought up to date that cannot be from here.
          if (terminal) terminal.disabled = opening.has(name) || !is || is.state === "missing" || isInstalling;
          if (updates) updates.disabled = isInstalling || is?.isInstallable === false;
          // One that needs no sign-in answers whether or not anybody is signed in to it.
          const isSignedIn = is?.state === "signed_in" || (is?.state === "answered" && !knownOf(command)?.isFree);
          if (signs) signs.textContent = isSignedIn ? "Sign in again" : "Sign in";
        };
        draws.set(name, redraws);
        redraws();
      } else draws.delete(name);
      const below = settles(program, again, updates, signs);
      const folds = button("Settings", () => {
        if (!unfolded.delete(name)) unfolded.add(name);
        shows();
      }, { "aria-label": `Settings for ${title}` });
      const shows = () => {
        below.hidden = !unfolded.has(name);
        folds.setAttribute("aria-expanded", String(!below.hidden));
      };
      shows();
      const made = row(
        title,
        metadata(at ? at.state : way ? WAYS.find(([of]) => of === way)?.[1] : "Can no longer be used. You can remove it.", at?.version, name === used && "Your Aqua uses it", sessions.length > 0 && `${sessions.length} ${sessions.length === 1 ? "session" : "sessions"} open`),
        at?.next,
        terminal,
        folds,
      );
      if (at) made.append(at.why);
      made.append(below);
      drawn.set(name, made);
      return made;
    },
    "No programs yet.",
  );
  /** Where there is none the page begins with those to add. */
  const yours = part("Your programs", list.element);
  /** Each that CYFR knows and that is not there yet, with the one button that adds it. */
  const offered = el("div", { class: "rows" });
  let offering = "";
  const offers = () => {
    const now = addable(all);
    // What is there already stays, with whoever is at it. Who was at one that is added by now is at its row.
    if (now.map(({ name }) => name).join() === offering) return;
    offering = now.map(({ name }) => name).join();
    const was = offered.contains(document.activeElement) ? document.activeElement?.closest(".row")?.querySelector("strong")?.textContent : undefined;
    offered.replaceChildren(...now.map((known) => row(known.title, need(known), button("Set up", () => window.sets({ known, beside: all }), { "aria-label": `Set up ${known.title}` }))));
    if (was) focuses(inRow(page.element, was));
  };
  ends.push(comesBack(() => void list.again()));
  const stored = new Stored(ground, page);
  ends.push(() => stored.end());
  /** The form of a program, filled in as it `is`, or with what was `filled` in before and handed back, and what is sent of it. */
  const asks = (is?: Inspected, filled: Written | undefined = is) => {
    const runs: Runs = { way: filled?.way ?? WAYS[0]?.[0] ?? "", command: filled?.command ?? "" };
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
      { name: "environment", advanced: (filled?.environment ?? []).length > 0 ? "open" : "folded", make: () => rows(variables(stored), environmentIs(filled?.environment ?? []), { adds: "Add a variable" }) },
      { name: "keys", advanced: (filled?.keys ?? []).length > 0 ? "open" : "folded", label: "Provider keys, which the program never sees", make: () => given },
      { name: "kept", kind: "number", label: "Folder size in megabytes, or 0 for none", value: filled && "kept" in filled.folder ? filled.folder.kept.megabytes : 0 },
      named("hosts", "Can connect to", HOSTS, filled && (filled.hosts ?? "all"), (names) => (reaches = names)),
    ];
    const sent = async ({ command, environment, keys, kept, hosts, way = runs.way }: Record<string, any>) => {
      const asked: Keys[number][] = [];
      for (const key of keys as Row[]) {
        const { provider = "", entry } = key;
        const says = wrong(key, { way, command }, entry && !isLeft(key) ? await stored.whole(entry) : undefined);
        // What is said under it is of now, too.
        given.follows();
        if (says !== undefined) throw new Missing(says);
        if (!entry) throw new Missing(`Choose the credential for ${providerName(provider)}, or remove the key.`);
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
  const made = ({ warnings = [] }: Made) => ["Done.", ...warnings].join(" ");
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
    if (to && open && open.program !== program) return `Change is open for ${open.program} with what you filled in. Send or cancel it, then add this host.`;
    if (to && open?.revision === to.of) return void adds(to.host);
    if (to && open && open.revision < to.of) return `${program} changed since you opened Change. What you filled in is still there. Cancel it and press Change again to add this host.`;
    const isMine = chosen();
    const from = document.activeElement;
    const inspected = await page.does(() => kernel.call("program.inspect", { program }), undefined, (sentence) => void (isMine() && page.say(sentence)));
    if (!inspected || !isMine()) return;
    const is = inspected.program;
    if (to && is.revision !== to.of) {
      page.say(`${program} changed since it couldn’t reach ${to.host}, so the host wasn’t added.`);
      void told?.read();
      void list.again();
      return;
    }
    // What was filled in for another, or for this one, while that was read stays as it is.
    const inTheWay = unleft(changes?.form);
    if (inTheWay) return void page.say(inTheWay);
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
    return page.form("program.create", [{ name: "program", like: "my-program", value: filled?.program ?? "" }, { name: "way", kind: "choice", options: WAYS, value: filled?.way ?? "", typed: adding.tells("way") }, ...adding.fields], async (filled) => ({ ...(await adding.sent(filled)), program: filled.program, way: filled.way as ProgramCreateArgs["way"] }), ({ created }) => (page.feedback((created.warnings ?? []).join(" ")), list.again()), "Run your own command", undefined, { send: words("program.create").title, ended: ({ created }) => made(created) });
  };
  /** The form that adds a program, as it stands now. */
  let adding = makes();
  const add = el("div", {}, adding);
  /** What a credential is called, of those `all` there are: one that is not among them cannot be read any more. */
  const calls = (all: readonly Listed[]) => (entry: string) => all.find((one) => one.entry === entry)?.name ?? "a credential that is no longer there";
  /** What was sent of a program, as text to take over by hand: every credential by what it is called. */
  const sentOf = ({ way, command, environment = [], keys = [], folder, hosts }: Written, called: (entry: string) => string, program?: string) =>
    facts({
      ...(program === undefined ? {} : { program }),
      ...(way === undefined ? {} : { used: WAYS.find(([of]) => of === way)?.[1] ?? way }),
      command,
      environment: environment.map(({ name, is }) => `${name} = ${"text" in is ? is.text : `${called(is.credential.entry)}${is.credential.field ? `, ${is.credential.field}` : ""}`}`).join("; ") || "Nothing",
      keys: keys.map(({ provider, entry, url }) => `${providerName(provider)}: ${called(entry)}, at ${url}`).join("; ") || "None",
      folder: "kept" in folder ? `${folder.kept.megabytes} megabyte${folder.kept.megabytes === 1 ? "" : "s"} kept` : "None kept",
      may_reach: hosts ? hosts.join(", ") || "No host" : "Every public host",
    });
  /** Why nothing is opened over a form that stands open: what its person filled in there is theirs to send or to leave first. */
  const stands = (): string | undefined => unleft(changes?.form) ?? unleft(adding);
  /**
   * Opens what was handed back, once its person asks for it. It is filled in as it was sent only where nothing moved: the
   * program at the revision it was sent for, and every credential it names still the very same. Anywhere else the form
   * opens on what is there now, and what was sent stands above it as text. Resolves to why it was not opened.
   */
  async function reopens(sent: Written & { program: string; seen?: number }, isWanted: () => boolean): Promise<string | undefined> {
    const { program, seen, ...filled } = sent;
    // What one press adds goes back to the window that adds it. What its person filled in themselves does to their form, with all of it.
    const known = addedBy({ ...sent });
    const there = known && thereOf(known, all);
    if (known) return window.sets(there ? { program: there, beside: all } : { known, beside: all }), undefined;
    const names = [...(filled.environment ?? []).flatMap(({ is }) => ("credential" in is ? [is.credential.entry] : [])), ...(filled.keys ?? []).map(({ entry }) => entry)];
    const isMine = chosen();
    const [held, inspected] = await Promise.all([
      listed(ground),
      seen === undefined ? undefined : kernel.call("program.inspect", { program }).catch((error: unknown) => (error instanceof Refused && error.refusal.class === "not_found" ? undefined : Promise.reject(error))),
    ]);
    if (!isWanted()) return undefined;
    // Whatever was opened or typed while that was read stays as it is.
    const inTheWay = stands();
    if (inTheWay) return inTheWay;
    if (!isMine()) return "Something else was opened in the meantime. Press Open it again.";
    const called = calls(held);
    const isHeld = names.every((entry) => held.some((one) => one.entry === entry));
    const is = inspected && "program" in inspected ? inspected.program : undefined;
    if (seen !== undefined && inspected && !is) return "It couldn’t be read just now.";
    if (is) {
      const isAsSent = is.revision === seen && isHeld;
      const { fields, sent: sends, reaches } = isAsSent ? asks(is, { ...filled, way: is.way }) : asks(is);
      const form = page.form("program.update", fields, async (filled) => ({ ...(await sends(filled)), program, seen: is.revision }), () => (changing.replaceChildren(), told?.program === program && told.read(), list.again()), `Change ${program}`, undefined, { of: () => program, ended: ({ updated }) => made(updated) });
      changing.replaceChildren(form);
      changes = { program, revision: is.revision, form, reaches };
      if (isAsSent) fillsIn(form);
      page.again(form, isAsSent ? undefined : { why: is.revision === seen ? `A credential you gave ${program} has changed.` : `${program} changed since you sent this, so the form shows it as it is now.`, was: sentOf(filled, called) });
      return undefined;
    }
    const isAsSent = seen === undefined && isHeld;
    adding = isAsSent ? makes({ ...filled, program }) : makes();
    if (isAsSent) fillsIn(adding);
    add.replaceChildren(adding);
    page.again(adding, isAsSent ? undefined : { why: seen === undefined ? "A credential you gave it has changed." : `${program} is gone, so this is the form for a new program.`, was: sentOf(filled, called, program) });
    return undefined;
  }
  for (const op of ["program.create", "program.update"] as const) page.hands(op, ({ program }) => program, reopens);

  async function open(program: string): Promise<void> {
    if (opening.has(program)) return;
    opening.add(program);
    starts.textContent = "Opening a terminal. The first one takes a few seconds.";
    // Its row is made anew, with everything there that opens one.
    void list.again();
    const isMine = turn();
    const size = sizeIn(terminal);
    const answer = await page.does(() => kernel.call("program.session", { program, act: { open: size } }));
    opening.delete(program);
    if (opening.size === 0) starts.textContent = "";
    // Opened late it is there to be watched, in its row.
    if (answer && "opened" in answer && isMine()) watch(program, answer.opened.session, answer.opened.revision, size);
    void list.again();
  }
  /** Shows the terminal `session` of `program`, which runs it as it is at the revision `of`, where that is known. */
  function watch(program: string, session: string, of?: number, size?: Size): void {
    turn();
    close();
    const refused = refusals(program, of === undefined ? {} : { of });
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
      const isRead = isSeen(at.terminal.log) && (await refused.read());
      isReading = false;
      if (isLeft || (isRead && at.terminal.isOver && owes === owed)) return;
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
    const at: Watched = watched(ground, page, { program, called: called(program), session, opened: size, over() {
      owes();
      void list.again();
    } });
    const leaves = () => {
      at.terminal.end();
      isLeft = true;
      clearTimeout(next);
      terminal.replaceChildren();
      close = () => {};
    };
    close = leaves;
    const ends = button("Close this terminal", async () => {
      ends.disabled = true;
      ends.textContent = "Closing…";
      const done = await at.ends();
      ends.disabled = false;
      ends.textContent = "Close this terminal";
      if (!done) return;
      if (close === leaves) leaves();
      await list.again();
      backTo(program, [OPENS]);
    });
    terminal.replaceChildren(el("h3", {}, called(program)), at.element, refused.element, el("div", { class: "acts" }, button("Stop watching", () => (close(), backTo(program, [watching.get(session), OPENS]))), ends));
    at.terminal.comes();
    owes();
  }
  page.actions(button("Refresh", () => (void standings.again(aquas()), list.again())));
  page.add(nowhere.element, el("div", { id: "programs-list", class: "parts" }, yours, starts, changing, terminal, part("Add a program", offered, add)));
  return () => {
    for (const end of ends) end();
  };
}
