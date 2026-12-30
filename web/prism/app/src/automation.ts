// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What runs for a person while they do something else: their runs, what
// starts them and when, what is kept fresh for their pages, and the
// programs they added.

import { type View, button, el } from "./dom.ts";
import { type Ground, Missing, Page, metadata, part, row, statePill, when } from "./parts.ts";
import { programs } from "./programs.ts";
import { runs } from "./runs.ts";

const json = { kind: "json", value: "{}" } as const;
/** A cron line says a clock's time, and this is how far this screen's clock is from UTC. */
const zone = () => -new Date().getTimezoneOffset();
/** A time as a person typed it, by this screen's clock. */
function time(typed = ""): number {
  const at = Date.parse(typed);
  if (Number.isNaN(at)) throw new Missing("When it starts is missing, or cannot be read.");
  return at;
}

/** One function of a reagent, as far as a webhook asks of it (`wit/host.wit`). */
interface Called {
  name: string;
  params?: { name: string; type?: { record?: { name?: string } } }[];
}
const takesDelivery = ({ params = [] }: Called) => params.some(({ name, type }) => name === "webhook" && type?.record?.name === "webhook-request");
/** Fails, and says what to choose instead, where `called` of `entry` takes no delivery: nobody is asked to sign for a webhook that cannot be made. */
async function hears(kernel: Ground["kernel"], entry: string, called: string): Promise<void> {
  const answer = await kernel.call("entry.inspect", { entry, functions: true });
  const all = "functions" in answer ? (answer.functions.document.functions as Called[]) : [];
  const found = all.find(({ name }) => name === called);
  if (found && takesDelivery(found)) return;
  const others = all.filter(takesDelivery).map(({ name }) => name);
  const wrong = found ? `${called} takes no webhook's delivery.` : called ? `${entry} has no function called ${called}.` : "Which function it starts is missing.";
  const instead = others.length > 0 ? `Choose one that does: ${others.join(", ")}.` : `No function of ${entry} takes a webhook's delivery: one that does has a parameter called webhook, of the type webhook-request. Choose another reagent, or a note to your Aqua.`;
  throw new Missing(`${wrong} ${instead}`);
}

export function automation(ground: Ground): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Automation", "See what ran and manage what starts it.");
  const ends: (() => void)[] = [];

  const ran = runs(ground, page);

  const starts = (of: { reagent: string } | { thread: string }) => ("reagent" in of ? of.reagent : "a note to your Aqua");
  /** What a schedule or a webhook starts, as a person fills it in: a reagent's function, or a note in a thread. */
  const starting = [
    { name: "entry", label: "Reagent", optional: true, like: "r:local.http" },
    { name: "function", label: "Function", optional: true, like: "api#fetch" },
    { name: "input", label: "With", optional: true, ...json },
    { name: "thread", label: "Or a note in this thread of yours", optional: true, like: "thr_…" },
    { name: "note", label: "Which says", optional: true },
  ];
  /** The same of a webhook, whose function is given what was sent. */
  const receiving = starting.map((field) => (field.name === "entry" ? { ...field, like: "r:local.mine" } : field.name === "function" ? { ...field, label: "Function that takes the delivery", like: "api#push" } : field));
  const started = ({ entry, function: called = "", input = {}, thread = "", note = "" }: Record<string, any>) => (entry ? { reagent: { entry, function: called, input } } : { thread: { thread, note } });

  const schedules = page.list(
    async (after) => {
      const { schedules } = await kernel.call("schedule.list", after ? { after } : {});
      return { items: schedules.schedules, next: schedules.next };
    },
    ({ schedule, title, state, starts: what, when: at, next, last }, again) =>
      row(
        title,
        metadata(statePill(state), starts(what), "at" in at ? "Once" : el("code", {}, at.cron.expression), next !== undefined && `Next ${when(next)}`, last && `Last ${when(last.at)}`),
        last?.run !== undefined && button("Last run", () => go({ page: "automation", run: last.run as string })),
        page.act("schedule.delete", { schedule }, again),
      ),
    "Nothing is scheduled.",
  );
  const schedule = page.form(
    "schedule.set",
    [{ name: "title" }, { name: "cron", label: "At (minute hour day month weekday)", optional: true, like: "0 8 * * 1-5" }, { name: "at", label: "Or once, at", optional: true, like: "2027-01-31 08:00" }, ...starting],
    ({ title, cron, at, ...rest }) => ({ title, when: cron ? { cron: { expression: cron, zone: zone() } } : { at: time(at) }, starts: started(rest) }),
    () => schedules.again(),
    "New schedule",
  );

  const feeds = page.list(
    async (after) => {
      const { feeds } = await kernel.call("feed.list", after ? { after } : {});
      return { items: feeds.feeds, next: feeds.next };
    },
    ({ name, label, state, entry, function: called, every_minutes, last }, again) => row(
      label,
      metadata(statePill(state), label !== name && name, el("code", {}, `${entry} ${called}`), `Every ${every_minutes} min`, last && `Last ${when(last.at)}`),
      page.act("feed.delete", { name }, again),
    ),
    "There are no feeds.",
  );
  const values = el("div", { class: "feed-values rows", hidden: "" });
  const held = new Map<string, HTMLElement>();
  ends.push(
    kernel.follow("feed.values", {}, {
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
      end() {},
    }),
  );
  const feed = page.form(
    "feed.set",
    [{ name: "name", like: "weather" }, { name: "label" }, { name: "entry", like: "r:local.http" }, { name: "function", like: "api#fetch" }, { name: "input", ...json }, { name: "shape", ...json }, { name: "every_minutes", kind: "number", value: 60 }],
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
    [{ name: "title" }, { name: "signed_with", like: "ent_…" }, { name: "header", label: "Header with the signature", value: "x-hub-signature-256" }, { name: "prefix", label: "What stands before it", optional: true, value: "sha256=" }, { name: "delivery", label: "Header that tells deliveries apart", value: "x-github-delivery" }, ...receiving],
    async ({ title, signed_with, header, prefix, delivery, ...rest }) => {
      if (rest.entry) await hears(kernel, rest.entry, rest.function ?? "");
      return { title, signed_with, sent: { header, delivery, ...(prefix ? { prefix } : {}) }, starts: started(rest) };
    },
    () => webhooks.again(),
    "New webhook",
  );

  schedule.classList.add("primary");
  page.actions(schedule);
  page.add(
    ran,
    el(
      "div",
      { class: "page-columns split-even" },
      part("Schedules", schedules.element),
      part("Feeds", feeds.element, values, feed),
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
