// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What runs for a person while they do something else: their runs, what
// starts them and when, what is kept fresh for their pages, and the
// programs they added.

import { type View, button, el } from "./dom.ts";
import type { Starts } from "./gen/schedule.ts";
import { Choices, type Field, type Ground, type Listing, Missing, Page, metadata, part, row, statePill, when } from "./parts.ts";
import { programs } from "./programs.ts";
import { reading } from "./reading.ts";
import { runs } from "./runs.ts";
import { credentialChoices } from "./settings/credentials.ts";
import { ownChoices } from "./threads.ts";

const json = { kind: "json", value: "{}" } as const;
/** A cron line says a clock's time, and this is how far this screen's clock is from UTC. */
const zone = () => -new Date().getTimezoneOffset();
/** How far a clock is from UTC, as a person reads it. */
const clock = (zone: number) => `UTC${zone < 0 ? "-" : "+"}${[Math.trunc(Math.abs(zone) / 60), Math.abs(zone) % 60].map((part) => String(part).padStart(2, "0")).join(":")}`;
/** A time as it is typed, by this screen's clock. */
function typed(at: number): string {
  const [day, hour] = new Date(at - new Date(at).getTimezoneOffset() * 60_000).toISOString().split("T") as [string, string];
  return `${day} ${hour.slice(0, 5)}`;
}
/** A time as a person typed it, by this screen's clock. */
function time(typed = ""): number {
  const at = Date.parse(typed);
  if (Number.isNaN(at)) throw new Missing("When it starts is missing, or cannot be read.");
  return at;
}

/** The version of `entry` that was looked at. Fails, and says what to change, where the home would make no webhook that starts `called` of it with `input`: nobody is asked to sign for one. */
async function hears(kernel: Ground["kernel"], { entry, function: called, input }: Record<string, any>): Promise<{ version?: string }> {
  if (!called) throw new Missing("Which function it starts is missing.");
  const answer = await kernel.call("entry.inspect", { entry, webhook: called });
  if (!("webhook" in answer)) return {};
  const { is, version, fills, others } = answer.webhook;
  const instead = others.length > 0 ? `Choose one that does: ${others.join(", ")}.` : `No function of ${entry} takes a webhook's delivery: one that does has a parameter called ${fills}, of the type webhook-request. Choose another reagent, or a note to your Aqua.`;
  if (is === "unused") throw new Missing(`No version of ${entry} is in use. Choose one first.`);
  if (is === "unknown") throw new Missing(`${entry} has no function called ${called} to start. ${instead}`);
  if (is === "takes_none") throw new Missing(`${called} takes no webhook's delivery. ${instead}`);
  if (Object.hasOwn(input ?? {}, fills)) throw new Missing(`The function is given the delivery itself as ${fills}. Leave that out of what it is started with.`);
  return version === undefined ? {} : { version };
}

export function automation(ground: Ground): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Automation", "See what ran and manage what starts it.");
  const ends: (() => void)[] = [];

  // What a schedule last started is a run of this list: they are read again together.
  let schedules: Listing | undefined;
  const ran = runs(ground, page, () => void schedules?.again());

  const starts = (of: { reagent: string } | { thread: string }) => ("reagent" in of ? of.reagent : "a note to your Aqua");
  const threads = new Choices("You have no thread of your own but the days'. Begin one first.");
  const secrets = new Choices("You stored no signing secret. Add one under Settings, Credentials.");
  void threads.offer(ownChoices(ground));
  void secrets.offer(credentialChoices(ground, "signing"));
  /** What a schedule or a webhook starts, as a person fills it in: a reagent's function, or a note in a thread. */
  const starting: Field[] = [
    { name: "entry", label: "Reagent", optional: true, like: "r:local.http" },
    { name: "function", label: "Function", optional: true, like: "api#fetch" },
    { name: "input", label: "With", optional: true, ...json },
    { name: "thread", label: "Or a note in this thread of yours", optional: true, kind: "pick", choices: threads },
    { name: "note", label: "Which says", optional: true, kind: "long" },
  ];
  /** The same of a webhook, whose function is given what was sent. */
  const receiving = starting.map((field): Field => (field.name === "entry" ? { ...field, like: "r:local.mine" } : field.name === "function" ? { ...field, label: "Function that takes the delivery", like: "api#push" } : field));
  /** What it is to start, which is one of the two and all of it. */
  const started = ({ entry, function: called, input = {}, thread, note }: Record<string, any>): Starts => {
    if ((entry || called) && (thread || note)) throw new Missing("It starts a reagent's function, or a note in a thread: clear the other.");
    if (entry && called) return { reagent: { entry, function: called, input } };
    if (thread && note) return { thread: { thread, note } };
    if (entry || called) throw new Missing(entry ? "Which function of the reagent it starts is missing." : "Which reagent the function is of is missing.");
    if (thread || note) throw new Missing(thread ? "What the note says is missing." : "Which thread the note goes to is missing.");
    throw new Missing("What it starts is missing: a reagent and its function, or a thread and what the note says.");
  };
  /** The fields of what is changed, each filled in as it `is`. */
  const filledIn = (fields: Field[], is: Record<string, unknown>): Field[] => fields.map((field) => ({ ...field, exact: field.kind === undefined, value: field.name in is ? (field.kind === "json" ? JSON.stringify(is[field.name], null, 2) : (is[field.name] as string | number)) : field.kind === "json" ? "{}" : "" }));
  /** Has what a row shows be paused, or go on: `sets` is the whole of it as it is, at the revision the row shows. */
  const turns = (paused: boolean, sets: () => Promise<unknown>, again: () => unknown) => {
    const made = button(paused ? "Pause" : "Resume", async () => {
      made.disabled = true;
      const done = await page.does(sets);
      made.disabled = false;
      if (done !== undefined) again();
    });
    return made;
  };

  const timed: Field[] = [{ name: "title" }, { name: "cron", label: "At (minute hour day month weekday)", optional: true, like: "0 8 * * 1-5" }, { name: "at", label: "Or once, at", optional: true, like: "2027-01-31 08:00" }];
  const changing = page.detail();
  schedules = page.list(
    async (after) => {
      const { schedules } = await kernel.call("schedule.list", after ? { after } : {});
      return { items: schedules.schedules, next: schedules.next };
    },
    ({ schedule, revision, title, state, starts: what, when: at, next, last }, again) => {
      const whole = async () => (await kernel.call("schedule.inspect", { schedule })).schedule;
      const change = async () => {
        const { shows, says } = changing.chooses();
        const is = await page.does(whole, undefined, says);
        if (!is) return;
        const [cron, once] = "cron" in is.when ? [is.when.cron, undefined] : [undefined, is.when.at];
        const day = once === undefined ? undefined : typed(once);
        const filled = { title: is.title, ...(cron ? { cron: cron.expression } : { at: day }), ...("reagent" in is.starts ? is.starts.reagent : is.starts.thread) };
        const zones = [...new Set([cron?.zone ?? zone(), zone()])];
        const clocks: Field = { name: "zone", label: "By the clock of", kind: "choice", options: zones.map((of) => [String(of), of === zone() ? `${clock(of)}, this screen's` : clock(of)]) };
        const form = page.form("schedule.set", [...filledIn(timed, filled), ...(cron ? [clocks] : []), ...filledIn(starting, filled)], ({ title, cron: line, at, zone: of, ...rest }) => {
          if (line && at) throw new Missing("It starts again and again, or once: clear the other.");
          // What was not touched is what it was, to the millisecond.
          const when = line ? { cron: { expression: line, zone: Number(of ?? zone()) } } : { at: once !== undefined && at === day ? once : time(at) };
          return { schedule, seen: is.revision, title, when, starts: started(rest), paused: is.state === "paused" };
        }, () => (shows(), again()), `Change ${is.title}`);
        form.setAttribute("open", "");
        shows(form);
      };
      const pauses = async (paused: boolean) => {
        const { title, when, starts } = await whole();
        return kernel.call("schedule.set", { schedule, seen: revision, title, when, starts, paused });
      };
      return row(
        title,
        metadata(statePill(state), starts(what), "at" in at ? "Once" : el("code", {}, at.cron.expression), next !== undefined && `Next ${when(next)}`, last && `Last ${when(last.at)}`),
        last?.run !== undefined && button("Last run", () => go({ page: "automation", run: last.run as string })),
        button("Change", change),
        state !== "over" && turns(state === "active", () => pauses(state === "active"), again),
        page.act("schedule.delete", { schedule }, again),
      );
    },
    "Nothing is scheduled.",
  );
  const schedule = page.form(
    "schedule.set",
    [...timed, ...starting],
    ({ title, cron, at, ...rest }) => ({ title, when: cron ? { cron: { expression: cron, zone: zone() } } : { at: time(at) }, starts: started(rest) }),
    () => schedules?.again(),
    "New schedule",
  );

  const kept: Field[] = [{ name: "label" }, { name: "entry", like: "r:local.http" }, { name: "function", like: "api#fetch" }, { name: "input", ...json }, { name: "shape", ...json }, { name: "every_minutes", kind: "number", value: 60 }];
  const refreshing = page.detail();
  const feeds = page.list(
    async (after) => {
      const { feeds } = await kernel.call("feed.list", after ? { after } : {});
      return { items: feeds.feeds, next: feeds.next };
    },
    ({ name, revision, label, state, entry, function: called, every_minutes, last }, again) => {
      const whole = async () => (await kernel.call("feed.inspect", { name })).feed;
      const change = async () => {
        const { shows, says } = refreshing.chooses();
        const is = await page.does(whole, undefined, says);
        if (!is) return;
        const form = page.form("feed.set", filledIn(kept, { ...is }), (filled) => ({ ...filled, name, seen: is.revision, paused: is.state === "paused" }) as never, () => (shows(), again()), `Change ${is.label}`);
        form.setAttribute("open", "");
        shows(form);
      };
      const pauses = async (paused: boolean) => {
        const { label, entry, function: called, input, shape, every_minutes } = await whole();
        return kernel.call("feed.set", { name, seen: revision, label, entry, function: called, input, shape, every_minutes, paused });
      };
      return row(
        label,
        metadata(statePill(state), label !== name && name, el("code", {}, `${entry} ${called}`), `Every ${every_minutes} min`, last && `Last ${when(last.at)}`),
        button("Change", change),
        turns(state === "active", () => pauses(state === "active"), again),
        page.act("feed.delete", { name, seen: revision }, again),
      );
    },
    "There are no feeds.",
  );
  const values = el("div", { class: "feed-values rows", hidden: "" });
  const held = new Map<string, HTMLElement>();
  const results = reading(kernel, "your feeds", "feed.values", {}, {
    item({ name, label, at, result }) {
      held.set(name, row(label, when(at), el("code", {}, JSON.stringify(result.value ?? result))));
      values.replaceChildren(...held.values());
      values.hidden = false;
    },
    reread() {
      held.clear();
      values.replaceChildren();
      values.hidden = true;
    },
  });
  ends.push(() => results.end());
  const feed = page.form(
    "feed.set",
    [{ name: "name", like: "weather" }, ...kept],
    (filled) => filled as never,
    () => feeds.again(),
    "New feed",
  );

  const webhooks = page.list(
    async (after) => {
      const { webhooks } = await kernel.call("webhook.list", after ? { after } : {});
      return { items: webhooks.webhooks, next: webhooks.next };
    },
    ({ webhook, title, state, path, starts: what, last }, again) => row(
      title,
      metadata(statePill(state), starts(what), el("code", {}, path), last && `Last ${when(last.at)}`),
      button("Copy its path", () => ground.asks.copy(path)),
      page.act("webhook.delete", { webhook }, again),
    ),
    "There are no webhooks.",
  );
  const webhook = page.form(
    "webhook.create",
    [{ name: "title" }, { name: "signed_with", kind: "pick", choices: secrets }, { name: "header", label: "Header with the signature", value: "x-hub-signature-256" }, { name: "prefix", label: "What stands before it", optional: true, value: "sha256=" }, { name: "delivery", label: "Header that tells deliveries apart", value: "x-github-delivery" }, ...receiving],
    async ({ title, signed_with, header, prefix, delivery, ...rest }) => {
      const looked = rest.entry ? await hears(kernel, rest) : {};
      return { ...looked, title, signed_with, sent: { header, delivery, ...(prefix ? { prefix } : {}) }, starts: started(rest) };
    },
    () => webhooks.again(),
    "New webhook",
  );

  schedule.classList.add("primary");
  page.actions(button("Refresh", () => Promise.all([ran, feeds, webhooks].map((list) => list.again()))), schedule);
  page.add(
    ran.element,
    el(
      "div",
      { class: "page-columns split-even" },
      part("Schedules", schedules.element, changing.element),
      part("Feeds", feeds.element, refreshing.element, values, results.element, feed),
      part("Webhooks", webhooks.element, webhook),
      programs(ground, page, ends),
    ),
  );
  return {
    element: page.element,
    end() {
      for (const end of ends) end();
    },
  };
}
