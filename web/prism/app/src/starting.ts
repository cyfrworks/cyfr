// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What starts by itself, and when, as a person chooses it: a reagent of
// theirs and one of its functions, and a time in a clock's words. What there
// is to choose is the home's to say.

import { el } from "./dom.ts";
import type { When } from "./gen/schedule.ts";
import { type Choice, Choices, type Field, type Ground, Missing } from "./parts.ts";

/** The first of what an entry says of itself, as long as a line has room for. */
function brief(description: string): string {
  const [line = ""] = description.split("\n");
  return line.length > 60 ? `${line.slice(0, 60).trimEnd()}…` : line;
}

/** The reagents a person uses, by name. One that was switched off starts nothing. */
export async function reagentChoices({ kernel }: Ground): Promise<Choice[]> {
  const found: Choice[] = [];
  for (let after: string | undefined, more = true; more; ) {
    const { entries } = await kernel.call("entry.search", { kind: "reagent", ...(after ? { after } : {}) });
    for (const { entry, active, description } of entries.entries) if (active) found.push([entry, [entry, brief(description)].filter(Boolean).join(": ")]);
    after = entries.entries.at(-1)?.entry;
    more = entries.more && after !== undefined;
  }
  return found;
}

/** A function as its reagent's functions document has it. */
interface Described {
  name: string;
  /** Whether what it takes and answers has a form in JSON: nothing else is called from here. */
  json?: boolean;
  params?: { name: string; type: unknown }[];
}
const isLeftOut = (type: unknown) => typeof type === "object" && type !== null && "option" in type;
/** What `called` is given, by the names it has for it. */
const takes = ({ name, params = [] }: Described): string =>
  params.length === 0 ? `${name} takes nothing.` : `${name} takes ${params.map((one) => (isLeftOut(one.type) ? `${one.name} (may be left out)` : one.name)).join(", ")}.`;

/** What to choose from for whatever starts a reagent: `used` are the reagents there are, for every form of a page. */
export interface Starting {
  used: Promise<Choice[]>;
  /** Only the functions that a webhook may start. */
  receives?: true;
}

/** The fields of a reagent and its function, filled in as they are. The function is one of the reagent that is chosen, and what it takes is said. */
export function target({ kernel }: Ground, { used, receives }: Starting, { entry = "", function: called = "" }: { entry?: string; function?: string } = {}, optional = false): Field[] {
  const entries = new Choices("You use no reagent. Choose a version of one under Entries first.");
  const functions = new Choices(receives ? "It has no function that takes a webhook's delivery" : "It has no function to start");
  const given = el("span", { class: "quiet", role: "status" });
  let described: Described[] = [];
  let chosen = called;
  const says = () => {
    const found = described.find(({ name }) => name === chosen);
    given.textContent = found ? takes(found) : "";
  };
  const read = async (of: string): Promise<Choice[]> => {
    if (receives) {
      // Which take a delivery is the home's rule: it says so whatever is asked for.
      const answer = await kernel.call("entry.inspect", { entry: of, webhook: called || "none" });
      return "webhook" in answer ? answer.webhook.others.map((name): Choice => [name, name]) : [];
    }
    const answer = await kernel.call("entry.inspect", { entry: of, functions: true });
    const all = "functions" in answer ? (answer.functions.document as { functions?: Described[] }).functions ?? [] : [];
    described = all.filter(({ json }) => json);
    says();
    return described.map(({ name }) => [name, name]);
  };
  const look = (of: string) => {
    described = [];
    chosen = "";
    says();
    void functions.offer(of === "" ? Promise.resolve([]) : read(of), of === "" ? "Choose a reagent first" : undefined);
  };
  // A version that is named, as a feed runs one, is in no list of what is used, and stays the one it is.
  void entries.offer(used.then((now) => (entry === "" || now.some(([of]) => of === entry) || !entry.includes(":", 2) ? now : [[entry, entry], ...now])));
  look(entry);
  chosen = called;
  return [
    { name: "entry", label: "Reagent", kind: "pick", choices: entries, value: entry, optional, chose: look },
    { name: "function", label: receives ? "Function that takes the delivery" : "Function", kind: "pick", choices: functions, value: called, optional, help: given, chose: (name) => ((chosen = name), says()) },
  ];
}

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
