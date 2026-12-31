// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What starts by itself, and when, as a person chooses it: a reagent of
// theirs and one of its functions, and a time in a clock's words. What there
// is to choose is the home's to say.

import { button, el } from "./dom.ts";
import type { Found } from "./gen/entry.ts";
import type { Reagent, When } from "./gen/schedule.ts";
import { type Arguments, type Described, given, labelled } from "./given.ts";
import { Choices, type Control, type Field, type Ground, Missing, picker, turns } from "./parts.ts";
import type { Choice } from "../../shared/src/names.ts";

/** The first of what an entry says of itself, as long as a line has room for. */
function brief(description: string): string {
  const [line = ""] = description.split("\n");
  return line.length > 60 ? `${line.slice(0, 60).trimEnd()}…` : line;
}

/** The reagents a person has, by name, each as it is `called`: one that is called nothing is left out. */
async function reagents({ kernel }: Ground, called: (found: Found) => string | undefined): Promise<Choice[]> {
  const found: Choice[] = [];
  for (let after: string | undefined, more = true; more; ) {
    const { entries } = await kernel.call("entry.search", { kind: "reagent", ...(after ? { after } : {}) });
    for (const one of entries.entries) {
      const says = called(one);
      if (says) found.push([one.entry, [says, brief(one.description)].filter(Boolean).join(": ")]);
    }
    after = entries.entries.at(-1)?.entry;
    more = entries.more && after !== undefined;
  }
  return found;
}

/** Those that are used, to choose from for every form of a page: one that was switched off starts nothing. */
export function usedReagents(ground: Ground): Choices {
  const used = new Choices("You use no reagent. Choose a version of one under Entries first.");
  void used.offer(() => reagents(ground, ({ entry, active }) => active && entry));
  return used;
}

/** The function that whoever thinks with a model asks it by. */
const CHAT = "model:chat/chat@1.0.0#chat";
/** How many reagents are looked at beside each other: the calls of a page have only so many places. */
const LOOKS = 8;

/** Runs `jobs`, a few beside each other, and those that one of them puts behind the rest. */
async function each(jobs: (() => Promise<void>)[]): Promise<void> {
  let next = 0;
  const works = async () => {
    while (next < jobs.length) await jobs[next++]?.();
  };
  await Promise.all(Array.from({ length: LOOKS }, works));
}

/** Says of an entry, at a version or as it is in use, whether it can be asked for a model. Each is looked at once. One that could not be looked at can, as far as anyone knows. */
function models(kernel: Ground["kernel"]): (entry: string, version?: string) => Promise<boolean> {
  const known = new Map<string, Promise<boolean>>();
  return (entry, version) => {
    const named = version === undefined ? entry : `${entry}:${version}`;
    const asks = known.get(named) ?? functionsOf(kernel, named, false).then(({ functions }) => functions.some(({ name }) => name === CHAT), () => true);
    known.set(named, asks);
    return asks;
  };
}

/** What is said of no version by itself, where the one in use is asked each time. */
const IN_USE = "Whichever is in use";

/** What to choose from for whatever starts a reagent: `used` are the reagents there are, for every form of a page. */
export interface Starting {
  used: Choices;
  /** Only the functions that a webhook may start, which are given what was sent. */
  receives?: true;
  /** It runs one version for good, the one that is in use as it is chosen, and not whichever is. */
  pins?: true;
  /** It may start something else in its place. */
  optional?: true;
  /** What it is filled in as was not read of the home: it is sent only as it stands in the form, and never unseen. */
  shown?: true;
  /** Told what the reagent that is shown is, by the digest of all that was read of it, and that none is. */
  seen?(digest: string | undefined): void;
}

/** Has a few to choose from be `options`, with the one of `value` chosen. */
const says = (control: HTMLSelectElement, options: Choice[], value = "") => {
  control.replaceChildren(...options.map(([of, words]) => el("option", { value: of }, words)));
  control.value = value;
};

/** A reagent of those there are, and one version of it or whichever is in use, as `is` begins them. `none` is what no version is called of the reagent that is chosen. What was chosen of one reagent is chosen of no other. `chose` is told of each choice. */
function versioned(used: Choices, is: string, none: (entry?: string) => string, { optional = false, chose }: { optional?: boolean | undefined; chose(): void }) {
  const [publisher = "", name = "", began = ""] = is.split(":");
  const version = el("select", {});
  const offers = (versions: string[], at = version.value) => says(version, [["", none(entry.read())], ...[...new Set([at, ...versions])].filter(Boolean).map((one): Choice => [one, one])], at);
  const entry = picker("Reagent", used, { value: is && `${publisher}:${name}`, optional, chose: () => {
    offers([], "");
    chose();
  } });
  version.addEventListener("change", chose);
  return {
    entry,
    version,
    /** Has the versions there are to choose from, and the one that is chosen. */
    offers,
    clear() {
      entry.clear();
      offers([], began);
    },
  };
}

/**
 * What a person chooses of a reagent that asks a model: which, and at which version. Only what can be asked for one is
 * there to choose, each as it is known, and the one it `is` whatever that does. Where none is in use, or the one that is
 * asks no model, it is asked by a version that is named alone. Reads as that name, and as the very one it `is` while
 * nobody changes it.
 */
export const reagentAt = (ground: Ground, is = "") => (): Control => {
  const { kernel } = ground;
  const held = new Choices("You have no reagent that asks a model. Get one under Entries first.");
  const asks = models(kernel);
  /** The one it is, by its name alone. */
  const began = is.split(":").slice(0, 2).join(":");
  /** Those that are asked by a version that is named alone, and why. */
  const named = new Map<string, string>();
  const stands = (entry: string, active: string | undefined, isModel: boolean) => {
    if (active === undefined) named.set(entry, `${entry} is switched off.`);
    else if (!isModel) named.set(entry, `The version of ${entry} that is in use asks no model.`);
    else named.delete(entry);
  };
  let isAnew = false;
  const unread = el("span", { class: "unread", hidden: "" }, el("span", { role: "status" }, "Its versions could not be read."), button("Try again", () => read()));
  const looking = el("small", { role: "status", hidden: "" }, "Looking for others…");
  const inspects = async (entry: string) => {
    const found = await kernel.call("entry.inspect", { entry }).catch(() => undefined);
    return found && "entry" in found ? found.entry : undefined;
  };
  const turn = turns();
  const read = async () => {
    const [isLast, of] = [turn(), entry.read()];
    unread.hidden = true;
    if (of === undefined) return;
    const inspected = await inspects(of);
    // What comes late is of what is chosen no more.
    if (!isLast()) return;
    unread.hidden = inspected !== undefined;
    if (!inspected) return;
    const { active, versions } = inspected;
    const isModel = active !== undefined && (await asks(of));
    if (!isLast()) return;
    stands(of, active, isModel);
    const can = new Set<string>();
    const shows = () => offers(versions.map(({ version }) => version).filter((version) => can.has(version)));
    shows();
    await each(versions.map(({ version }) => async () => {
      if (!(version === active ? isModel : await asks(of, version)) || !isLast()) return;
      can.add(version);
      shows();
    }));
  };
  const { entry, version, offers, clear } = versioned(held, is, (of) => (of !== undefined && named.has(of) ? "Choose one of its versions" : IN_USE), { optional: true, chose() {
    isAnew = true;
    void read();
  } });
  const begins = () => {
    isAnew = false;
    clear();
    void read();
  };
  begins();
  const list = turns();
  void held.offer(async () => {
    const isLast = list();
    const active = new Map<string, string>();
    const found = await reagents(ground, (one) => {
      if (one.active) active.set(one.entry, one.active);
      else if (one.origin !== undefined) named.set(one.entry, `${one.entry} is switched off.`);
      else return undefined;
      return one.active ? one.entry : `${one.entry}, switched off`;
    });
    const can = new Set([began]);
    const now = () => found.filter(([entry]) => can.has(entry));
    // The list is there with the first of them, and grows with each other one.
    return new Promise((resolve) => {
      const keeps = (entry: string) => {
        if (!isLast()) return;
        can.add(entry);
        resolve(now);
        held.anew();
      };
      const jobs: (() => Promise<void>)[] = [];
      /** Any version may be named. They are looked at once each reagent was, as it is in use. */
      const byVersion = (entry: string) => async () => {
        const inspected = await inspects(entry);
        for (const { version } of inspected?.versions ?? []) if (version !== active.get(entry) && (await asks(entry, version))) return keeps(entry);
        if (!inspected) keeps(entry);
      };
      for (const [entry] of found) {
        if (entry === began) continue;
        jobs.push(!active.has(entry) ? byVersion(entry) : async () => {
          if (await asks(entry)) return keeps(entry);
          stands(entry, active.get(entry), false);
          jobs.push(byVersion(entry));
        });
      }
      if (now().length > 0) resolve(now);
      looking.hidden = false;
      void each(jobs).then(() => {
        if (isLast()) looking.hidden = true;
        resolve(now);
      });
    });
  });
  return {
    element: el("div", { class: "target" }, labelled("Reagent", entry.element, looking), labelled("Version", version), unread),
    wants() {
      const of = isAnew && version.value === "" ? entry.read() : undefined;
      const why = of !== undefined && named.get(of);
      return why ? `${why} Choose which of its versions is asked.` : undefined;
    },
    read: () => (isAnew ? [entry.read(), version.value].filter(Boolean).join(":") : is) || undefined,
    clear: begins,
  };
};

/** What the home says of a reagent at one version of it. */
interface Looked {
  version?: string | undefined;
  versions: string[];
  functions: Described[];
  /** What its manifest shows each function being given. */
  examples: Record<string, { args?: Record<string, unknown> }[]>;
  /** The argument the home fills in. */
  fills?: string | undefined;
  /** Of all that was read of it: another one is another reagent, whatever it is called. */
  digest?: string | undefined;
}

/** Every function of `entry` a webhook may start, and the argument the home fills in, as long as it is what `digest` is of. Which take a delivery is the home's rule: it says so whatever is asked for. */
async function receiving(kernel: Ground["kernel"], entry: string, digest: string): Promise<{ names: Set<string>; fills: string } | undefined> {
  const names = new Set<string>();
  for (let from: number | undefined; ; ) {
    const answer = await kernel.call("entry.inspect", { entry, webhook: "none", ...(from ? { from } : {}) });
    if (!("webhook" in answer)) throw new Missing(`${entry} could not be read.`);
    const { is, others, digest: of, fills, next } = answer.webhook;
    // Nothing starts of one that is switched off.
    if (is === "unused") return { names: new Set(), fills };
    if (of !== digest) return undefined;
    for (const name of others) names.add(name);
    if (next === undefined) return { names, fills };
    from = next;
  }
}

/** How often an entry that is changed while it is read is read anew, from the first. */
const READS = 4;

/** The functions there are to start of `entry`, what each takes, and the version they are of: all of one definition of it. */
async function functionsOf(kernel: Ground["kernel"], entry: string, receives: boolean): Promise<Pick<Looked, "functions" | "fills" | "digest"> & { version: string }> {
  for (let read = 0; read < READS; read++) {
    const answer = await kernel.call("entry.inspect", { entry, functions: true });
    if (!("functions" in answer)) throw new Missing(`${entry} could not be read.`);
    const { version, digest, document } = answer.functions;
    const hook = receives ? await receiving(kernel, entry, digest) : undefined;
    if (receives && !hook) continue;
    const { functions = [] } = document as { functions?: Described[] };
    return { version, digest, functions: functions.filter(({ name, json }) => json && (!hook || hook.names.has(name))), fills: hook?.fills };
  }
  throw new Missing(`${entry} is another each time it is read.`);
}

async function look({ kernel }: Ground, entry: string, receives = false): Promise<Looked> {
  const [whole, { version, digest, functions, fills }] = await Promise.all([kernel.call("entry.inspect", { entry }), functionsOf(kernel, entry, receives)]);
  if (!("entry" in whole)) throw new Missing(`${entry} could not be read.`);
  const { versions, described } = whole.entry;
  // What another version shows is no hint for this one.
  const { examples = {} } = (described?.version === version ? described.manifest : {}) as { examples?: Looked["examples"] };
  return { version: entry.split(":")[2] ?? version, versions: versions.map(({ version }) => version), functions, examples, fills, digest };
}

/** What a person chooses of a reagent: which, at which version, which function of it, and what that is given. Filled in as it `is`, and that very thing while nobody changes it. What was chosen of one reagent, or of one version, is chosen of no other. */
export const target = (ground: Ground, { used, receives, pins, optional, shown, seen }: Starting, is?: Reagent): Field => ({
  name: "reagent",
  label: optional ? "A function of a reagent" : "What it runs",
  ...(optional ? { optional } : {}),
  make() {
    const called = el("select", {});
    const args = el("div", { class: "given" });
    /** Whether anything but what it is given was chosen anew. */
    let isAnew = false;
    let looked: Looked | undefined;
    let filled: Arguments | undefined;
    const fill = () => {
      const chosen = looked?.functions.find((one) => one.name === called.value);
      filled = chosen && given(chosen, isAnew ? undefined : (is?.input as Record<string, unknown> | undefined), looked?.examples[chosen.name]?.[0]?.args, looked?.fills);
      args.replaceChildren(...(filled?.elements ?? []));
    };
    let reading = 0;
    // Read once more as it is chosen: choosing the reagent again would take what it is given with it.
    const unread = el("span", { class: "unread", hidden: "" }, button("Try again", () => read()));
    const read = async () => {
      const [mine, at] = [++reading, version.value];
      const of = entry.read();
      [looked, filled] = [undefined, undefined];
      unread.hidden = true;
      seen?.(undefined);
      args.replaceChildren();
      const kept = isAnew ? "" : (is?.function ?? "");
      const keeps: Choice[] = kept ? [[kept, kept]] : [];
      if (of === undefined) return says(called, [["", "Choose a reagent first"]]);
      says(called, [["", "Loading…"], ...keeps], kept);
      const found = await look(ground, at ? `${of}:${at}` : of, receives).catch(() => undefined);
      // What comes late is of what is chosen no more.
      if (mine !== reading) return;
      looked = found;
      seen?.(found?.digest);
      unread.hidden = found !== undefined;
      offers(found?.versions ?? []);
      const isThere = found?.functions.some((one) => one.name === kept);
      const none = !found ? "This could not be read" : found.functions.length > 0 ? "Choose one" : receives ? "It has none that takes a webhook's delivery" : "It has none to start";
      says(called, [["", none], ...(isThere ? [] : keeps.map(([of]): Choice => [of, `${of}, which is not there any more`])), ...(found?.functions ?? []).map((one): Choice => [one.name, one.name])], kept);
      fill();
    };
    const { entry, version, offers, clear: begins } = versioned(used, is?.entry ?? "", () => (pins ? "The one in use now" : IN_USE), { optional, chose() {
      isAnew = true;
      void read();
    } });
    called.addEventListener("change", () => {
      isAnew = true;
      fill();
    });
    const clear = () => {
      isAnew = false;
      begins();
      void read();
    };
    clear();
    const chosen = (): Reagent | undefined => {
      const of = entry.read();
      // What was handed back is no reading of the home's: while what it is given does not stand in the form, it is not sent.
      if (is && !isAnew && !filled && shown) throw new Missing(`What ${is.function} is given could not be read, so it is not shown here and is not sent. Try again in a moment.`);
      if (is && !isAnew && (!filled || filled.isUntouched())) return is;
      if (of === undefined) return undefined;
      if (called.value === "") throw new Missing("Which function of the reagent it starts is missing.");
      if (!filled || !looked) throw new Missing(`What ${called.value} is given is still being read, or could not be. Choose the reagent again.`);
      const input = filled.read();
      const at = version.value || (pins ? looked.version : undefined);
      return { entry: at ? `${of}:${at}` : of, function: called.value, input };
    };
    return { element: el("div", { class: "target" }, labelled("Reagent", entry.element), labelled("Version", version), labelled(receives ? "Function that takes the delivery" : "Function", called), unread, args), read: chosen, clear };
  },
});

/** How far this screen's clock is from UTC. */
export const zone = () => 0 - new Date().getTimezoneOffset();
/** How far a clock is from UTC, as a person reads it. */
export const clock = (zone: number) => `UTC${zone < 0 ? "-" : "+"}${[Math.trunc(Math.abs(zone) / 60), Math.abs(zone) % 60].map((part) => String(part).padStart(2, "0")).join(":")}`;
/** A time as this screen's clock has it, as a control of the browser's takes one. */
function local(at: number): string {
  return new Date(at - new Date(at).getTimezoneOffset() * 60_000).toISOString().slice(0, 16);
}

const DAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
/** How often something starts, by what a person picks. */
type Often = "" | "day" | "weekdays" | "week" | "hour" | "once" | "cron";
const OFTEN: [Often, string][] = [["", "Choose one"], ["day", "Every day"], ["weekdays", "Monday to Friday"], ["week", "Every week"], ["hour", "Every hour"], ["once", "Once"], ["cron", "By a cron line"]];

/** What a person fills in of a time. */
interface Told {
  often: Often;
  /** The hour and the minute, as `08:00`. */
  time: string;
  day: string;
  minute: string;
  once: string;
  line: string;
}

const EMPTY: Told = { often: "", time: "08:00", day: "1", minute: "0", once: "", line: "" };
/** What of it is `when`. A cron line that says none of the rest is one. */
function told(when?: When): Told {
  if (!when) return EMPTY;
  if ("at" in when) return { ...EMPTY, often: "once", once: local(when.at) };
  const line = when.cron.expression;
  const [, minute, hour, day] = /^([0-5]?\d) (1?\d|2[0-3]|\*) \* \* (\*|1-5|[0-6])$/.exec(line) ?? [];
  if (minute === undefined || (hour === "*" && day !== "*")) return { ...EMPTY, often: "cron", line };
  if (hour === "*") return { ...EMPTY, often: "hour", minute };
  const time = `${(hour as string).padStart(2, "0")}:${minute.padStart(2, "0")}`;
  if (day === "*") return { ...EMPTY, often: "day", time };
  return day === "1-5" ? { ...EMPTY, often: "weekdays", time } : { ...EMPTY, often: "week", time, day: day as string };
}

/** `when` as a person reads it in a list. */
export function often(when: When): string {
  const { often, time, day, minute, line } = told(when);
  if (often === "once") return "Once";
  const by = "cron" in when && when.cron.zone !== zone() ? `, ${clock(when.cron.zone)}` : "";
  const says = { day: `Every day at ${time}`, weekdays: `Monday to Friday at ${time}`, week: `Every ${DAYS[Number(day)]} at ${time}`, hour: `Every hour at minute ${minute}` } as Partial<Record<Often, string>>;
  return `${says[often] ?? line}${by}`;
}

/** When something starts, as the field `when`: again and again by a clock, or once. Filled in as it `is`, and that very time while nobody changes it. */
export const timed = (is?: When): Field => ({
  name: "when",
  label: "When",
  make() {
    const part = (label: string, control: HTMLInputElement | HTMLSelectElement) => {
      control.setAttribute("aria-label", label);
      return control;
    };
    const which = part("How often", el("select", {}, ...OFTEN.map(([of, words]) => el("option", { value: of }, words))));
    const day = part("On", el("select", {}, ...DAYS.map((words, of) => el("option", { value: String(of) }, words))));
    const time = part("At", el("input", { type: "time" }));
    const minute = part("At minute", el("input", { type: "number", min: "0", max: "59" }));
    const once = part("On the day and at the time", el("input", { type: "datetime-local" }));
    const line = part("Minute, hour, day, month and weekday", el("input", { type: "text", placeholder: "0 8 * * 1-5", autocomplete: "off" }));
    const was = is && "cron" in is ? is.cron.zone : zone();
    const clocks = part("By the clock of", el("select", {}, ...[...new Set([was, zone()])].map((of) => el("option", { value: String(of) }, of === zone() ? `${clock(of)}, this screen's` : clock(of)))));
    const parts: [HTMLElement, Often[]][] = [[day, ["week"]], [time, ["day", "weekdays", "week"]], [minute, ["hour"]], [once, ["once"]], [line, ["cron"]]];
    const shows = () => {
      for (const [control, of] of parts) control.hidden = !of.includes(which.value as Often);
      clocks.hidden = which.value === "" || which.value === "once" || was === zone();
    };
    const now = () => [which, day, time, minute, once, line, clocks].map(({ value }) => value).join("\n");
    let began = "";
    const clear = () => {
      const { often, ...rest } = told(is);
      which.value = often;
      Object.assign(day, { value: rest.day });
      Object.assign(time, { value: rest.time });
      Object.assign(minute, { value: rest.minute });
      Object.assign(once, { value: rest.once });
      Object.assign(line, { value: rest.line });
      clocks.value = String(was);
      began = now();
      shows();
    };
    which.addEventListener("change", shows);
    clear();
    const read = (): When | undefined => {
      if (is && now() === began) return is;
      const cron = (expression: string): When => ({ cron: { expression, zone: Number(clocks.value) } });
      const at = (days: string) => {
        const [hour, minute] = time.value.split(":").map(Number);
        if (hour === undefined || minute === undefined || Number.isNaN(hour + minute)) throw new Missing("The time it starts at is missing.");
        return cron(`${minute} ${hour} * * ${days}`);
      };
      switch (which.value as Often) {
        case "day":
          return at("*");
        case "weekdays":
          return at("1-5");
        case "week":
          return at(day.value);
        case "hour": {
          const of = Number(minute.value);
          if (minute.value === "" || !Number.isInteger(of) || of < 0 || of > 59) throw new Missing("The minute it starts at is one of 0 to 59.");
          return cron(`${of} * * * *`);
        }
        case "once": {
          const of = Date.parse(once.value);
          if (Number.isNaN(of)) throw new Missing("The day and the time it starts at are missing.");
          // An hour that the clocks pass over is no time, and is read as another.
          if (local(of) !== once.value.slice(0, 16)) throw new Missing("There is no such time on that day: the clocks are put forward then. Choose another.");
          return { at: of };
        }
        case "cron":
          if (line.value.trim() === "") throw new Missing("The cron line is missing.");
          return cron(line.value.trim());
        default:
          return undefined;
      }
    };
    return { element: el("div", { class: "timed" }, which, day, time, minute, once, line, clocks), read, clear };
  },
});

/** Every how many minutes a feed runs: a whole part of an hour. */
export const MINUTES: Choice[] = [1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, 60].map((of) => [String(of), of === 1 ? "Every minute" : of === 60 ? "Every hour" : `Every ${of} minutes`]);
