// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What runs for a person while they do something else: their runs, what
// starts them and when, what is kept fresh for their pages, and the
// programs they added.

import { type View, button, el } from "./dom.ts";
import type { Value } from "./gen/feed.ts";
import type { Reagent, Starts } from "./gen/schedule.ts";
import { Choices, type Field, type Ground, type Listing, Missing, Page, Rows, metadata, part, row, statePill, when } from "./parts.ts";
import { programs } from "./programs.ts";
import { reading } from "./reading.ts";
import { runs } from "./runs.ts";
import { credentialChoices } from "./settings/credentials.ts";
import { MINUTES, type Starting, often, target, timed, usedReagents } from "./starting.ts";
import { ownChoices } from "./threads.ts";

/** What a feed's result has to be, for whoever writes that down. */
const SHAPES = 'What a result has to be, or it is not kept. {"type": "json", "nullable": true} takes anything. {"type": "object", "fields": {"n": {"type": "integer"}}} takes {"n": 1} and no other field. There are string, number, integer, boolean, time, enum, list, object and json.';

/** What says of `entry` that it is as it was looked at. Fails, and says what to change, where the home would make no webhook that starts `called` of it with `input`: nobody is asked to sign for one. */
async function hears(kernel: Ground["kernel"], { entry, function: called, input }: Reagent): Promise<{ digest?: string }> {
  const answer = await kernel.call("entry.inspect", { entry, webhook: called });
  if (!("webhook" in answer)) return {};
  const { is, digest, fills, others } = answer.webhook;
  const instead = others.length > 0 ? `Choose one that does: ${others.slice(0, 8).join(", ")}.` : `No function of ${entry} takes a webhook's delivery: one that does has a parameter called ${fills}, of the type webhook-request. Choose another reagent, or a note to your Aqua.`;
  if (is === "unused") throw new Missing(`No version of ${entry} is in use. Choose one first.`);
  if (is === "unknown") throw new Missing(`${entry} has no function called ${called} to start. ${instead}`);
  if (is === "takes_none") throw new Missing(`${called} takes no webhook's delivery. ${instead}`);
  if (Object.hasOwn(input, fills)) throw new Missing(`The function is given the delivery itself as ${fills}. Leave that out of what it is started with.`);
  return digest === undefined ? {} : { digest };
}

export function automation(ground: Ground): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Automation", "See what ran and manage what starts it.", "Press New schedule to have a reagent, or your Aqua, start at times you choose. A feed asks a reagent again and again, and a webhook starts something when another service calls.");
  const ends: (() => void)[] = [];

  // What a schedule last started is a run of this list: they are read again together.
  let schedules: Listing | undefined;
  const ran = runs(ground, page, () => void schedules?.again());

  const starts = (of: { reagent: string } | { thread: string }) => ("reagent" in of ? of.reagent : "a note to your Aqua");
  const threads = new Choices("You have no thread of your own but the days'. Begin one first.");
  const secrets = new Choices("You stored no signing secret. Add one under Settings, Credentials.");
  void threads.offer(() => ownChoices(ground));
  void secrets.offer(() => credentialChoices(ground, "signing"));
  const used = usedReagents(ground);
  /** What a schedule or a webhook starts, as a person fills it in: a reagent's function, or a note in a thread. A webhook's function is given what was sent. */
  const starting = (is?: Reagent, more: Partial<Starting> = {}): Field[] => [
    target(ground, { used, optional: true, ...more }, is),
    { name: "thread", label: "Or a note in this thread of yours", optional: true, kind: "pick", choices: threads },
    { name: "note", label: "Which says", optional: true, kind: "long" },
  ];
  /** What it is to start, which is one of the two and all of it. */
  const started = ({ reagent, thread, note }: Record<string, any>): Starts => {
    if (reagent && (thread || note)) throw new Missing("It starts a reagent's function, or a note in a thread: clear the other.");
    if (reagent) return { reagent };
    if (thread && note) return { thread: { thread, note } };
    if (thread || note) throw new Missing(thread ? "What the note says is missing." : "Which thread the note goes to is missing.");
    throw new Missing("What it starts is missing: a reagent and its function, or a thread and what the note says.");
  };
  /** The fields of what is changed, each filled in as it `is`. What nobody touches goes back as it was read. */
  const filledIn = (fields: Field[], is: Record<string, unknown>): Field[] => fields.map((field) => {
    const was = is[field.name];
    if (was === undefined) return { ...field, value: field.kind === "json" ? "{}" : "" };
    return { ...field, was, value: field.kind === "json" ? JSON.stringify(was, null, 2) : (was as string | number) };
  });
  /** What there is to change, read as its person opens it. It is not changed from here where a browser keeps a number of it otherwise than it is. */
  const whole = async <Is extends { exact: boolean }>(reads: Promise<Is>): Promise<Is> => {
    const is = await reads;
    if (!is.exact) throw new Missing("It is given a number that this page cannot keep as it is written, so it is not changed from here. Ask your Aqua, or whoever set it.");
    return is;
  };

  const changing = page.detail();
  schedules = page.list(
    async (after) => {
      const { schedules } = await kernel.call("schedule.list", after ? { after } : {});
      return { items: schedules.schedules, next: schedules.next };
    },
    ({ schedule, revision, state, starts: what, when: at, next, last }, again, called) => {
      const change = async () => {
        const { shows, says } = changing.chooses();
        const is = await page.does(() => whole(kernel.call("schedule.inspect", { schedule }).then(({ schedule }) => schedule)), undefined, says);
        if (!is) return;
        const form = page.form("schedule.set", [...filledIn([{ name: "title" }], { title: is.title }), timed(is.when), ...("reagent" in is.starts ? starting(is.starts.reagent) : filledIn(starting(), { ...is.starts.thread }))], ({ title, when, ...rest }) => ({ schedule, seen: is.revision, seen_paused: is.state === "paused", title, when, starts: started(rest) }), () => (shows(), again()), `Change ${called}`, is.state === "paused" ? "It is paused, and starts nothing until you resume it." : undefined, { of: () => schedule });
        form.setAttribute("open", "");
        shows(form);
      };
      return row(
        called,
        metadata(statePill(state), starts(what), often(at), next !== undefined && `Next ${when(next)}`, last && `Last ${when(last.at)}`),
        last?.run !== undefined && button("Last run", () => go({ page: "automation", run: last.run as string })),
        button("Change", change),
        state === "active" && page.act("schedule.pause", { schedule, seen: revision }, again, "Pause"),
        state === "paused" && page.act("schedule.resume", { schedule, seen: revision }, again, "Resume"),
        page.act("schedule.delete", { schedule }, again),
      );
    },
    "Nothing is scheduled.",
    ({ schedule, title }) => [schedule, title],
  );
  const schedule = page.form(
    "schedule.set",
    [{ name: "title" }, timed(), ...starting()],
    ({ title, when, ...rest }) => ({ title, when, starts: started(rest) }),
    () => schedules?.again(),
    "New schedule",
  );

  const kept = (is?: Reagent): Field[] => [{ name: "label", most: 80 }, target(ground, { used, pins: true }, is), { name: "shape", kind: "json", value: '{"type": "json", "nullable": true}', about: SHAPES }, { name: "every_minutes", label: "How often", kind: "choice", options: MINUTES, value: 60 }];
  /** What was filled in of a feed, as the home takes it: a control's choice is a text. */
  const fed = ({ every_minutes, reagent, ...filled }: Record<string, any>) => ({ ...filled, ...reagent, every_minutes: Number(every_minutes) }) as never;
  const refreshing = page.detail();
  const feeds = page.list(
    async (after) => {
      const { feeds } = await kernel.call("feed.list", after ? { after } : {});
      return { items: feeds.feeds, next: feeds.next };
    },
    ({ name, revision, label, state, entry, function: starts, every_minutes, last }, again, called) => {
      const change = async () => {
        const { shows, says } = refreshing.chooses();
        const is = await page.does(() => whole(kernel.call("feed.inspect", { name }).then(({ feed }) => feed)), undefined, says);
        if (!is) return;
        const runs = is.state === "paused" ? "It is paused, and runs again once you resume it." : "It then runs at once.";
        const form = page.form("feed.set", filledIn(kept({ entry: is.entry, function: is.function, input: is.input }), { ...is }), (filled) => fed({ ...filled, name, seen: is.revision, seen_paused: is.state === "paused" }), () => (shows(), again(), results.again()), `Change ${called}`, `Any change clears what it last returned. ${runs}`, { of: () => name });
        form.setAttribute("open", "");
        shows(form);
      };
      return row(
        called,
        metadata(statePill(state), label !== name && name, el("code", {}, `${entry} ${starts}`), `Every ${every_minutes} min`, last && `Last ${when(last.at)}`),
        button("Change", change),
        state === "active" ? page.act("feed.pause", { name, seen: revision }, again, "Pause") : page.act("feed.resume", { name, seen: revision }, again, "Resume"),
        page.act("feed.delete", { name, seen: revision }, () => (again(), results.again())),
      );
    },
    "There are no feeds.",
    ({ name, label }) => [name, label],
  );
  const values = el("div", { class: "feed-values rows", hidden: "" });
  const held = new Map<string, Value>();
  const drawn = new Rows<Value>(values, ({ at, result }, called) => row(called, when(at), el("code", {}, JSON.stringify(result.value))), ({ name, label }) => [name, label]);
  const results = reading(kernel, "your feeds", "feed.values", {}, {
    item(value) {
      held.set(value.name, value);
      drawn.set([...held.values()]);
      values.hidden = false;
    },
    reread() {
      held.clear();
      drawn.set([]);
      values.hidden = true;
    },
  });
  ends.push(() => results.end());
  const feed = page.form(
    "feed.set",
    [{ name: "name", like: "weather", names: true }, ...kept()],
    fed,
    () => feeds.again(),
    "New feed",
    undefined,
    { of: ({ name = "" }) => name },
  );

  const webhooks = page.list(
    async (after) => {
      const { webhooks } = await kernel.call("webhook.list", after ? { after } : {});
      return { items: webhooks.webhooks, next: webhooks.next };
    },
    ({ webhook, state, path, starts: what, last }, again, called) => row(
      called,
      metadata(statePill(state), starts(what), el("code", {}, path), last && `Last ${when(last.at)}`),
      button("Copy its path", () => ground.asks.copy(path)),
      page.act("webhook.delete", { webhook }, again),
    ),
    "There are no webhooks.",
    ({ webhook, title }) => [webhook, title],
  );
  const signed: Field[] = [{ name: "title" }, { name: "signed_with", kind: "pick", choices: secrets }, { name: "header", label: "Header with the signature", value: "x-hub-signature-256" }, { name: "prefix", label: "What stands before it", optional: true, value: "sha256=" }, { name: "delivery", label: "Header that tells deliveries apart", value: "x-github-delivery" }];
  const unmade = ground.handed("webhook.create");
  /** The reagent the form shows, by the digest of what was read of it for that. */
  let shownAs: string | undefined;
  const receives = { receives: true, shown: true, seen: (digest: string | undefined) => void (shownAs = digest) } as const;
  const webhook = page.form(
    "webhook.create",
    unmade
      ? [...filledIn(signed, { title: unmade.title, signed_with: unmade.signed_with, ...unmade.sent }), ...("reagent" in unmade.starts ? starting(unmade.starts.reagent, receives) : filledIn(starting(undefined, receives), { ...unmade.starts.thread }))]
      : [...signed, ...starting(undefined, receives)],
    async ({ title, signed_with, header, prefix, delivery, ...rest }) => {
      const starts = started(rest);
      const looked = "reagent" in starts ? await hears(kernel, starts.reagent) : {};
      // The digest that goes along is of what the form showed, and of nothing the home made of the reagent since.
      if (looked.digest !== undefined && shownAs !== undefined && looked.digest !== shownAs) throw new Missing(`${"reagent" in starts ? starts.reagent.entry : "It"} is another by now than what is shown here. Choose it again, and look at what its function is given.`);
      return { ...looked, title, signed_with, sent: { header, delivery, ...(prefix ? { prefix } : {}) }, starts };
    },
    () => webhooks.again(),
    "New webhook",
  );
  if (unmade) page.again(webhook);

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
