// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What runs for a person while they do something else: their runs, what
// starts them and when, what is kept fresh for their pages, and the
// programs they added.

import { type Child, type View, button, el } from "./dom.ts";
import { fromBase64, toBase64 } from "./blobs.ts";
import type { Program, ProgramCreateArgs } from "./gen/program.ts";
import { type Ground, type Listing, Missing, Page, facts, part, pill, row, several, when } from "./parts.ts";

const json = { kind: "json", value: "{}" } as const;
const metadata = (...parts: Child[]) => el("span", { class: "metadata numeric" }, ...parts.map((one) => typeof one === "string" ? el("span", {}, one) : one));
const statePill = (state: string) => pill(
  state,
  state === "failed" ? "bad" : ["parked", "lapsed", "uncertain"].includes(state) ? "warn" : state === "running" ? "good" : undefined,
);
/** A cron line says a clock's time, and this is how far this screen's clock is from UTC. */
const zone = () => -new Date().getTimezoneOffset();
/** A time as a person typed it, by this screen's clock. */
function time(typed = ""): number {
  const at = Date.parse(typed);
  if (Number.isNaN(at)) throw new Missing("When it starts is missing, or cannot be read.");
  return at;
}

export function automation(ground: Ground): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Automation", "See what ran and manage what starts it.");
  const ends: (() => void)[] = [];

  const entry = el("input", { type: "search", placeholder: "Filter by reagent", "aria-label": "Filter runs by reagent" });
  const going = el("input", { type: "checkbox" });
  const runs = page.list(
    async (before) => {
      const { runs } = await kernel.call("run.list", { ...(before ? { before } : {}), ...(entry.value.trim() ? { entry: entry.value.trim() } : {}), ...(going.checked ? { open: true } : {}) });
      return { items: runs.runs, next: runs.next };
    },
    ({ run, entry, function: called, state, origin, started_at, reason }) => row(
      el("span", { class: "mono" }, `${entry} ${called}`),
      metadata(statePill(state), origin, when(started_at), reason && el("span", { class: "metadata-detail" }, reason)),
      button("Details", () => go({ page: "automation", run })),
    ),
    "No runs match this view.",
  );
  entry.addEventListener("change", () => void runs.again());
  going.addEventListener("change", () => void runs.again());

  const starts = (of: { reagent: string } | { thread: string }) => ("reagent" in of ? of.reagent : "a note to your Aqua");
  /** What a schedule or a webhook starts, as a person fills it in: a reagent's function, or a note in a thread. */
  const starting = [
    { name: "entry", label: "Reagent", optional: true, like: "r:local.http" },
    { name: "function", label: "Function", optional: true, like: "api#fetch" },
    { name: "input", label: "With", optional: true, ...json },
    { name: "thread", label: "Or a note in this thread of yours", optional: true, like: "thr_…" },
    { name: "note", label: "Which says", optional: true },
  ];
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
    [{ name: "title" }, { name: "signed_with", like: "ent_…" }, { name: "header", label: "Header with the signature", value: "x-hub-signature-256" }, { name: "prefix", label: "What stands before it", optional: true, value: "sha256=" }, { name: "delivery", label: "Header that tells deliveries apart", value: "x-github-delivery" }, ...starting],
    ({ title, signed_with, header, prefix, delivery, ...rest }) => ({ title, signed_with, sent: { header, delivery, ...(prefix ? { prefix } : {}) }, starts: started(rest) }),
    () => webhooks.again(),
    "New webhook",
  );

  schedule.classList.add("primary");
  page.actions(schedule);
  page.add(
    part("Runs", el("div", { class: "acts filter-bar", role: "group", "aria-label": "Filter runs" }, entry, el("label", { class: "inline" }, going, "Active only"), button("Refresh runs", () => runs.again())), runs.element),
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

const OVER = ["completed", "failed", "stopped", "lapsed", "uncertain"];

/** One run: how it stands, what it said as it went, and what it returned. */
export function run(ground: Ground, named: string): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Run", named);
  const about = el("div", { class: "detail-content" }, el("p", { class: "quiet", role: "status" }, "Reading the run…"));
  const output = el("pre", { hidden: "" });
  const emptyOutput = el("p", { class: "quiet", hidden: "" }, "No output has been returned.");
  const said = el("ol", { class: "events" });
  const emptyEvents = el("p", { class: "quiet" }, "No events shown yet.");
  let shown = false;
  let reading = 0;
  const read = async () => {
    const current = ++reading;
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const answer = await page.does(() => kernel.call("run.get", { run: named, ...(start > 0 ? { from: start } : {}) }), "That run could not be read.");
      if (current !== reading) return;
      if (!answer) {
        if (!shown) about.replaceChildren(button("Try again", read));
        return;
      }
      const { run, output: text, next, uncertain } = answer.run;
      if (start === 0) {
        output.replaceChildren();
        const { entry, function: called, state, reason, origin, started_at, ended_at, parent } = run;
        about.replaceChildren(
          facts({ reagent: entry, function: called, state, why: reason, started_by: origin, started: when(started_at), ended: ended_at && when(ended_at) }),
          el("div", { class: "acts" }, !OVER.includes(state) && page.act("run.stop", { run: named }, read), parent !== undefined && button("What started it", () => go({ page: "automation", run: parent }))),
          ...(uncertain.length > 0 ? [part("May or may not have been done", ...uncertain.map(({ op, key }) => row(op, key)))] : []),
        );
        shown = true;
      }
      output.append(text ?? "");
      output.hidden = output.textContent === "";
      emptyOutput.hidden = !output.hidden;
      from = next;
    }
  };
  const end = kernel.follow("run.events", { run: named }, {
    item(event) {
      emptyEvents.hidden = true;
      if ("said" in event) return said.append(el("li", {}, JSON.stringify(event.said)));
      said.append(el("li", {}, event.state.state));
      if (OVER.includes(event.state.state)) void read();
      return undefined;
    },
    reread() {
      said.replaceChildren();
      emptyEvents.hidden = false;
    },
    end() {},
  });
  page.actions(button("All of it", () => go({ page: "automation" }), { class: "back-link" }));
  page.add(about, part("Events", emptyEvents, said), part("Output", emptyOutput, output));
  void read();
  return { element: page.element, end() { reading++; end(); } };
}

/** Where each provider is asked, unless its key is one of another address. */
const PROVIDERS: Record<string, string> = { anthropic: "https://api.anthropic.com", openai: "https://api.openai.com/v1", xai: "https://api.x.ai/v1" };

/** The keys `text` gives, one to a line. A line that names no key is sent as it is, and turned away. */
const keysOf = (text: string) =>
  text.split("\n").filter((line) => line.trim() !== "").map((line) => {
    const [provider = "", ...rest] = line.split("=");
    const [entry = "", url] = rest.join("=").trim().split(/\s+/);
    return { provider: provider.trim(), entry, url: url ?? PROVIDERS[provider.trim()] ?? "" };
  });

/** The programs a person added, and the terminal of each. */
function programs(ground: Ground, page: Page, ends: (() => void)[]): HTMLElement {
  const { kernel } = ground;
  const terminal = el("div", { class: "terminal" });
  let close = () => {};
  ends.push(() => close());
  const ways: [string, string][] = [["terminal", "At its terminal"], ["mcp", "A server of tools"], ["brain", "What your Aqua thinks with"], ["browser", "The browser your Aqua uses"]];
  const list: Listing = page.list(
    async () => ({ items: (await kernel.call("program.list", {})).programs.programs }),
    (program, again) => {
      const { program: name, command, way, sessions, ended } = program;
      return row(
        name,
        metadata(ways.find(([of]) => of === way)?.[1], el("code", {}, command), `${sessions.length} open`, ended[0] && `Last ended: ${ended[0].reason}`),
        way === "terminal" && button("Open a terminal", () => open(name)),
        ...sessions.map(({ session }) => button(`Watch ${session}`, () => watch(name, session))),
        button("Change", () => changing.replaceChildren(change(program))),
        page.act("program.delete", { program: name }, again),
      );
    },
    "You have no programs.",
  );
  const [columns, rows] = [100, 30];
  const fields = (program?: Program) => [
    { name: "command", ...(program ? { value: program.command } : {}) },
    // What each was given is not said back: a program changed here is given them anew.
    { name: "environment", kind: "long" as const, optional: true, label: program?.environment.length ? `Environment (now ${program.environment.join(", ")}; written anew)` : "Environment", like: "NAME=value, or NAME=ent_… for a credential" },
    { name: "keys", kind: "long" as const, optional: true, label: program?.keys.length ? `Provider keys (now ${program.keys.join(", ")}; written anew)` : "Provider keys", like: "anthropic=ent_…, or openai or xai; the program never sees the key" },
    { name: "kept", kind: "number" as const, label: "Megabytes of a folder it keeps, or 0", value: program && "kept" in program.folder ? program.folder.kept.megabytes : 0 },
    { name: "hosts", optional: true, ...(program ? { value: program.hosts.join(", ") } : {}), like: "Hostnames separated by commas" },
  ];
  const given = ({ command, environment = "", keys = "", kept, hosts = "" }: Record<string, any>) => ({
    command,
    ...(keys.trim() ? { keys: keysOf(keys) as NonNullable<ProgramCreateArgs["keys"]> } : {}),
    folder: kept > 0 ? { kept: { megabytes: kept } } : { scratch: {} },
    hosts: several(hosts),
    environment: (environment as string)
      .split("\n")
      .filter((line) => line.includes("="))
      .map((line) => {
        const [name, value] = [line.slice(0, line.indexOf("=")).trim(), line.slice(line.indexOf("=") + 1).trim()];
        return { name, is: /^ent_[0-9a-f-]{36}$/.test(value) ? { credential: { entry: value } } : { text: value } };
      }),
  });
  const changing = el("div", {});
  const change = (program: Program) => {
    const form = page.form("program.update", fields(program), (filled) => ({ ...given(filled), program: program.program, seen: program.revision }), () => (changing.replaceChildren(), list.again()), `Change ${program.program}`);
    form.setAttribute("open", "");
    return form;
  };
  const add = page.form("program.create", [{ name: "program", like: "claude" }, { name: "way", kind: "choice", options: ways }, ...fields()], (filled) => ({ ...given(filled), program: filled.program, way: filled.way as ProgramCreateArgs["way"] }), ({ created }) => (page.feedback((created.warnings ?? []).join(" ")), list.again()));

  async function open(program: string): Promise<void> {
    const answer = await page.does(() => kernel.call("program.session", { program, act: { open: { columns, rows } } }));
    if (answer && "opened" in answer) watch(program, answer.opened.session);
    void list.again();
  }
  function watch(program: string, session: string): void {
    close();
    const shown = el("pre", { class: "log", "aria-label": `What ${program} writes`, tabindex: "0" });
    const typed = el("input", { "aria-label": `Type to ${program}`, autocomplete: "off", placeholder: "Type a line, and press Enter" });
    const reads = new TextDecoder();
    const act = (act: object) => page.does(() => kernel.call("program.session", { program, act: act as never }));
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
    const stop = kernel.follow("program.output", { program, session }, {
      item(written) {
        if ("base64" in written) write(reads.decode(fromBase64(written.base64), { stream: true }));
        else if ("missed" in written) write(`\n[${written.missed} bytes were written too fast to show]\n`);
        else write(`\n[It ended${written.ended.reason ? `: ${written.ended.reason}` : ""}]\n`);
      },
      reread() {},
      end() {},
    });
    close = () => {
      stop();
      terminal.replaceChildren();
      close = () => {};
    };
    terminal.replaceChildren(el("h3", {}, program), shown, typed, el("div", { class: "acts" }, button("Stop watching", () => close()), button("Close this terminal", async () => (await act({ close: { session } })) && (close(), list.again()))));
  }
  return part("Programs", list.element, changing, terminal, add);
}

/** What a terminal is told, without what moves its cursor and colours its letters: this shows lines, and is no terminal. */
export const plain = (text: string): string => text.replace(/\u001b(?:\[[0-?]*[ -/]*[@-~]|\][^\u0007\u001b]*(?:\u0007|\u001b\\)?|[@-Z\\-_])/g, "").replace(/\r(?!\n)/g, "\n").replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, "");
