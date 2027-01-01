// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What runs for a person while they do something else: their runs, what
// starts them and when, what is kept fresh for their pages, and the
// programs they added.

import { type View, button, el } from "./dom.ts";
import type { CameTo, Feed, Value } from "./gen/feed.ts";
import type { Reagent, Starts } from "./gen/schedule.ts";
import type { WebhookCreateArgs } from "./gen/webhook.ts";
import { Choices, type Field, type Ground, type Listing, Missing, Page, Rows, facts, metadata, part, pill, row, security, statePill, when } from "./parts.ts";
import { programs } from "./programs.ts";
import { reading } from "./reading.ts";
import { Results } from "./results.ts";
import { runs } from "./runs.ts";
import { credentialChoices, listed } from "./settings/credentials.ts";
import { MINUTES, type Starting, often, target, timed, usedReagents } from "./starting.ts";
import { TODAY, ownChoices } from "./threads.ts";

/** What a feed's result has to be, for whoever writes that down. */
const SHAPES = 'What a result has to be, or it is not kept. {"type": "json", "nullable": true} takes anything. {"type": "object", "fields": {"n": {"type": "integer"}}} takes {"n": 1} and no other field. There are string, number, integer, boolean, time, enum, list, object and json.';

/** Why the last run of a feed brought nothing new, by what it came to. */
const BROUGHT_NOTHING: Record<Exclude<CameTo, "running" | "kept">, string> = {
  unfit: "what it returned is not what “Holds to” takes",
  failed: "its last run failed",
  stopped: "its last run was stopped",
  lapsed: "its last run asked you something, and what you always allow holds for its next one",
  uncertain: "how its last run ended is not known",
  unstarted: "its last run could not begin",
  gone: "how its last run ended is not kept any more",
};
/** How a feed stands: one that goes on and brings nothing new says since when, and why. */
function brings({ state, last, kept_at }: Feed): [stands: HTMLElement, why?: string] {
  if (state !== "active" || !last || last.came_to === "running" || last.came_to === "kept") return [statePill(state)];
  const why = BROUGHT_NOTHING[last.came_to];
  return [last.came_to === "lapsed" ? pill("Asked you last time", "wait") : pill("Not working", "bad"), kept_at === undefined ? `Nothing from it yet: ${why}.` : `Nothing new since ${when(kept_at)}: ${why}.`];
}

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

  // What a schedule or a feed last started is a run of this list: they are read again together.
  let schedules: Listing | undefined;
  let feeds: Listing | undefined;
  const ran = runs(ground, page, () => {
    void schedules?.again();
    void feeds?.again();
  }, ends);

  const starts = (of: { reagent: string } | { thread: string } | { today: object }) => ("reagent" in of ? of.reagent : "today" in of ? "a note to your Aqua, under Today" : "a note to your Aqua");
  /** The threads a note may be said in, with the one that `stood` there as what it was. */
  const places = (stood?: string) => {
    const choices = new Choices("There is no thread to choose.");
    return { choices, read: choices.offer(() => ownChoices(ground, stood)) };
  };
  const threads = places().choices;
  const secrets = new Choices("You stored no signing secret. Add one under Settings, Credentials.");
  void secrets.offer(() => credentialChoices(ground, "signing"));
  const used = usedReagents(ground);
  /** What a schedule or a webhook starts, as a person fills it in: a reagent's function, or a note in one of the threads there `are`. A webhook's function is given what was sent. */
  const starting = (is?: Reagent, more: Partial<Starting> = {}, are = threads): Field[] => [
    target(ground, { used, optional: true, ...more }, is),
    { name: "thread", label: "Or a note in this thread of yours", optional: true, kind: "pick", choices: are },
    { name: "note", label: "Which says", optional: true, kind: "long" },
  ];
  /** A note as the form has it: one that names no thread is for Today. */
  const noted = ({ thread = TODAY, note }: { thread?: string | undefined; note: string }) => ({ thread, note });
  /** What it is to start, which is one of the two and all of it. */
  const started = ({ reagent, thread, note }: Record<string, any>): Starts => {
    if (reagent && (thread || note)) throw new Missing("It starts a reagent's function, or a note in a thread: clear the other.");
    if (reagent) return { reagent };
    if (thread && note) return { thread: thread === TODAY ? { note } : { thread, note } };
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
        const { shows, says } = changing.chooses(schedule);
        const is = await page.does(() => whole(kernel.call("schedule.inspect", { schedule }).then(({ schedule }) => schedule)), undefined, says);
        if (!is) return;
        const form = page.form("schedule.set", [...filledIn([{ name: "title" }], { title: is.title }), timed(is.when), ...("reagent" in is.starts ? starting(is.starts.reagent) : filledIn(starting(undefined, {}, places(is.starts.thread.thread).choices), noted(is.starts.thread)))], ({ title, when, ...rest }) => ({ schedule, seen: is.revision, seen_paused: is.state === "paused", title, when, starts: started(rest) }), () => (shows(), again()), `Change ${called}`, is.state === "paused" ? "It is paused, and starts nothing until you resume it." : undefined, { of: () => schedule });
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
        page.act("schedule.delete", { schedule }, () => (changing.ended(schedule), again())),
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
  const values = el("div", { class: "feed-values rows", hidden: "" });
  const drawn = new Rows<Value>(values, ({ at, result }, called) => row(called, when(at), el("code", {}, JSON.stringify(result.value))), ({ name, label }) => [name, label]);
  const both = new Results();
  let shown: readonly Value[] = [];
  /** How many feeds the list is to have: read anew, it goes as far as it was shown or asked for. */
  let far = 0;
  /** Which reading of the list is the newest, and whether that is on its way: as it ends it is known whether the list is behind. What an older one brings counts for nothing. */
  let [newest, isGoing] = [0, false];
  const draws = () => {
    const { shown: now, isBehind } = both.now;
    if (now.length !== shown.length || now.some((one, nth) => one !== shown[nth])) {
      shown = now;
      drawn.set(now);
      values.hidden = now.length === 0;
    }
    if (isBehind && !isGoing) void feeds?.again();
  };
  feeds = page.list(
    async (after) => {
      const items: Feed[] = [];
      let next = after;
      both.asks(after === undefined);
      if (after !== undefined) far++;
      const mine = ++newest;
      isGoing = true;
      try {
        do {
          const { feeds } = await kernel.call("feed.list", next ? { after: next } : {});
          items.push(...feeds.feeds);
          next = feeds.next;
        } while (next !== undefined && after === undefined && items.length < far);
      } finally {
        if (mine === newest) isGoing = false;
      }
      return { items, next };
    },
    (is, again, called) => {
      const { name, revision, label, state, entry, function: starts, every_minutes, last } = is;
      const [stands, why] = brings(is);
      const change = async () => {
        const { shows, says } = refreshing.chooses(name);
        const is = await page.does(() => whole(kernel.call("feed.inspect", { name }).then(({ feed }) => feed)), undefined, says);
        if (!is) return;
        const runs = is.state === "paused" ? "It is paused, and runs again once you resume it." : "It then runs at once.";
        const form = page.form("feed.set", filledIn(kept({ entry: is.entry, function: is.function, input: is.input }), { ...is }), (filled) => fed({ ...filled, name, seen: is.revision, seen_paused: is.state === "paused" }), () => (shows(), again()), `Change ${called}`, `Any change clears what it last returned. ${runs}`, { of: () => name });
        form.setAttribute("open", "");
        shows(form);
      };
      return row(
        called,
        metadata(stands, label !== name && name, el("code", {}, `${entry} ${starts}`), `Every ${every_minutes} min`, last && `Last ${when(last.at)}`, why !== undefined && el("div", { class: "metadata-detail" }, why)),
        last?.run !== undefined && button("Last run", () => go({ page: "automation", run: last.run as string })),
        button("Change", change),
        state === "active" ? page.act("feed.pause", { name, seen: revision }, again, "Pause") : page.act("feed.resume", { name, seen: revision }, again, "Resume"),
        page.act("feed.delete", { name, seen: revision }, () => (refreshing.ended(name), again())),
      );
    },
    "There are no feeds.",
    ({ name, label }) => [name, label],
    (items) => {
      far = items.length;
      both.lists(items);
      draws();
    },
  );
  const results = reading(kernel, "your feeds", "feed.values", {}, {
    item(value) {
      both.brings(value);
      draws();
    },
    reread() {
      both.clear();
      draws();
    },
    // A feed that was deleted meanwhile sends nothing more: what it brought goes with the list.
    retried: () => void feeds?.again(),
  });
  ends.push(() => (results.end(), both.clear()));
  const feed = page.form(
    "feed.set",
    [{ name: "name", like: "weather", names: true, about: "What a page reads it by: small letters, digits and hyphens." }, ...kept()],
    fed,
    () => feeds?.again(),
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
      metadata(statePill(state), starts(what), el("code", {}, path), last && `Last ${when(last.at)}`, state === "paused" && `Open ${security(ground)} and press Use again.${"reagent" in what ? ` ${what.reagent} has to be in use.` : ""}`),
      button("Copy its path", () => ground.asks.copy(path)),
      page.act("webhook.delete", { webhook }, again),
    ),
    "There are no webhooks.",
    ({ webhook, title }) => [webhook, title],
  );
  const signed: Field[] = [{ name: "title" }, { name: "signed_with", kind: "pick", choices: secrets }, { name: "header", label: "Header with the signature", value: "x-hub-signature-256" }, { name: "prefix", label: "What stands before it", optional: true, value: "sha256=" }, { name: "delivery", label: "Header that tells deliveries apart", value: "x-github-delivery" }];
  /** The form of a new webhook, begun empty or filled in with what was `sent` before and handed back, for a note in one of the threads there `are`. */
  const receiving = (sent?: WebhookCreateArgs, are = threads) => {
    /** The reagent the form shows, by the digest of what was read of it for that. */
    let shownAs: string | undefined;
    const receives = { receives: true, shown: true, seen: (digest: string | undefined) => void (shownAs = digest) } as const;
    return page.form(
      "webhook.create",
      sent
        ? [...filledIn(signed, { title: sent.title, signed_with: sent.signed_with, ...sent.sent }), ...("reagent" in sent.starts ? starting(sent.starts.reagent, receives) : filledIn(starting(undefined, receives, are), noted(sent.starts.thread)))]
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
  };
  /** The form of a new webhook, as it stands now. */
  let webhook = receiving();
  const receiver = el("div", {}, webhook);
  /**
   * Opens a webhook that was handed back, once its person asks for it. It is filled in as it was sent only where nothing
   * moved: the function it starts is of the digest it was sent with, or its thread is still there, and its signing secret
   * is still the very same. Anywhere else the form opens empty, and what was sent stands above it as text. Resolves to why
   * it was not opened.
   */
  async function reopens(sent: WebhookCreateArgs, isWanted: () => boolean): Promise<string | undefined> {
    const { starts } = sent;
    const own = "thread" in starts ? places(starts.thread.thread) : undefined;
    const [all, looked] = await Promise.all([
      listed(ground),
      // A function the home would start no webhook with any more is another than the one this was sent for.
      "reagent" in starts ? hears(kernel, starts.reagent).catch((error: unknown): Promise<undefined> | undefined => (error instanceof Missing ? undefined : Promise.reject(error))) : ({} as { digest?: string }),
      // A secret and a thread are chosen in the form by what they are called, so the form's own lists are read too.
      secrets.again(),
      own?.read,
    ]);
    if (!isWanted()) return undefined;
    if (secrets.state !== "whole" || (own && own.choices.state !== "whole")) return "What there is to choose from could not be read just now.";
    // What was typed while that was read stays as it is.
    if (webhook.hasAttribute("open")) return "New webhook is open, and what you filled in there is still there. Send or close it, and then open this again.";
    const secret = all.find((one) => one.entry === sent.signed_with)?.name;
    const thread = "thread" in starts ? own?.choices.now.find(([id]) => id === noted(starts.thread).thread)?.[1] : undefined;
    const isAsSent = secret !== undefined && ("thread" in starts ? thread !== undefined : looked !== undefined && looked.digest === sent.digest);
    webhook = isAsSent ? receiving(sent, own?.choices) : receiving();
    receiver.replaceChildren(webhook);
    const was = facts({
      title: sent.title,
      signed_with: secret ?? "a credential that cannot be read any more",
      header: sent.sent.header,
      ...(sent.sent.prefix ? { prefix: sent.sent.prefix } : {}),
      delivery: sent.sent.delivery,
      ...("thread" in starts ? { thread: thread ?? "a thread that cannot be read any more", note: starts.thread.note } : { reagent: starts.reagent.entry, function: starts.reagent.function, given: starts.reagent.input }),
    });
    page.again(webhook, isAsSent ? undefined : { why: secret === undefined ? "Its signing secret is not the same any more." : "thread" in starts ? "Its thread is not there any more." : `${starts.reagent.entry} is another by now than when you sent this.`, was });
    return undefined;
  }
  page.hands("webhook.create", ({ title }) => title, reopens);

  schedule.classList.add("primary");
  page.actions(button("Refresh", () => Promise.all([ran, webhooks, results].map((list) => list.again()))), schedule);
  page.add(
    ran.element,
    el(
      "div",
      { class: "page-columns split-even" },
      part("Schedules", schedules.element, changing.element),
      part("Feeds", feeds.element, refreshing.element, values, results.element, feed),
      part("Webhooks", webhooks.element, receiver),
      programs(ground, page, ends),
    ),
  );
  return {
    element: page.element,
    handed: () => page.handed(),
    anew: () => page.anew(),
    end() {
      for (const end of ends) end();
    },
  };
}
