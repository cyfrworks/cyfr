// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What runs for a person while they do something else: their runs, what
// starts them and when, what is kept fresh for their pages, and the
// programs they added.

import { type View, button, el } from "./dom.ts";
import { fromBase64, toBase64 } from "./blobs.ts";
import type { Program, ProgramCreateArgs } from "./gen/program.ts";
import { type Ground, type Listing, Missing, Page, facts, part, row, several, when } from "./parts.ts";

const json = { kind: "json", value: "{}" } as const;
const between = (parts: (string | undefined | false)[]) => parts.filter(Boolean).join(" · ");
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
  const page = new Page(ground, "Automation", "What runs for you, and what starts it.");
  const ends: (() => void)[] = [];

  const entry = el("input", { type: "search", placeholder: "Of one reagent", "aria-label": "Runs of one reagent" });
  const going = el("input", { type: "checkbox" });
  const runs = page.list(
    async (before) => {
      const { runs } = await kernel.call("run.list", { ...(before ? { before } : {}), ...(entry.value.trim() ? { entry: entry.value.trim() } : {}), ...(going.checked ? { open: true } : {}) });
      return { items: runs.runs, next: runs.next };
    },
    ({ run, entry, function: called, state, origin, started_at, reason }) => row(`${entry} ${called}`, between([state, reason, origin, when(started_at)]), button("Details", () => go({ page: "automation", run }))),
    "Nothing has run.",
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
        between([state, starts(what), "at" in at ? "once" : at.cron.expression, next !== undefined && `next ${when(next)}`, last && `last ${when(last.at)}`]),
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
    ({ name, label, state, entry, function: called, every_minutes, last }, again) => row(label, between([name, state, `${entry} ${called}`, `every ${every_minutes} min`, last && `last ${when(last.at)}`]), page.act("feed.delete", { name }, again)),
    "Nothing is kept fresh.",
  );
  const values = el("div", { class: "rows" });
  const held = new Map<string, HTMLElement>();
  ends.push(
    kernel.follow("feed.values", {}, {
      item({ name, label, at, result }) {
        held.set(name, row(label, when(at), el("code", {}, JSON.stringify(result.value ?? result))));
        values.replaceChildren(...held.values());
      },
      reread: () => held.clear(),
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
    ({ webhook, title, state, path, starts: what, last }, again) => row(title, between([state, starts(what), path, last && `last ${when(last.at)}`]), button("Copy its path", () => ground.asks.copy(path)), page.act("webhook.delete", { webhook }, again)),
    "Nothing reaches this CYFR from outside.",
  );
  const webhook = page.form(
    "webhook.create",
    [{ name: "title" }, { name: "signed_with", like: "ent_…" }, { name: "header", label: "Header with the signature", value: "x-hub-signature-256" }, { name: "prefix", label: "What stands before it", optional: true, value: "sha256=" }, { name: "delivery", label: "Header that tells deliveries apart", value: "x-github-delivery" }, ...starting],
    ({ title, signed_with, header, prefix, delivery, ...rest }) => ({ title, signed_with, sent: { header, delivery, ...(prefix ? { prefix } : {}) }, starts: started(rest) }),
    () => webhooks.again(),
    "New webhook",
  );

  page.add(
    part("Runs", el("div", { class: "acts" }, entry, el("label", { class: "inline" }, going, " Still going"), button("Read again", () => runs.again())), runs.element),
    part("Schedules", schedules.element, schedule),
    part("Feeds", feeds.element, values, feed),
    part("Webhooks", webhooks.element, webhook),
    programs(ground, page, ends),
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
  const page = new Page(ground, "Run");
  const about = el("div", {});
  const output = el("pre", { hidden: "" });
  const said = el("ol", { class: "events" });
  const read = async () => {
    output.replaceChildren();
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const answer = await page.does(() => kernel.call("run.get", { run: named, ...(start > 0 ? { from: start } : {}) }), "That run could not be read.");
      if (!answer) return;
      const { run, output: text, next, uncertain } = answer.run;
      if (start === 0) {
        const { entry, function: called, state, reason, origin, started_at, ended_at, parent } = run;
        about.replaceChildren(
          facts({ reagent: entry, function: called, state, why: reason, started_by: origin, started: when(started_at), ended: ended_at && when(ended_at) }),
          el("div", { class: "acts" }, !OVER.includes(state) && page.act("run.stop", { run: named }, read), parent !== undefined && button("What started it", () => go({ page: "automation", run: parent }))),
          ...(uncertain.length > 0 ? [part("May or may not have been done", ...uncertain.map(({ op, key }) => row(op, key)))] : []),
        );
      }
      output.append(text ?? "");
      output.hidden = output.textContent === "";
      from = next;
    }
  };
  const end = kernel.follow("run.events", { run: named }, {
    item(event) {
      if ("said" in event) return said.append(el("li", {}, JSON.stringify(event.said)));
      said.append(el("li", {}, event.state.state));
      if (OVER.includes(event.state.state)) void read();
      return undefined;
    },
    reread: () => said.replaceChildren(),
    end() {},
  });
  page.add(button("All of it", () => go({ page: "automation" })), about, part("What it said", said), part("What it returned", output));
  void read();
  return { element: page.element, end };
}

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
        between([ways.find(([of]) => of === way)?.[1], command, `${sessions.length} open`, ended[0] && `last ended: ${ended[0].reason}`]),
        way === "terminal" && button("Open a terminal", () => open(name)),
        ...sessions.map(({ session }) => button(`Watch ${session}`, () => watch(name, session))),
        button("Change", () => changing.replaceChildren(change(program))),
        page.act("program.delete", { program: name }, again),
      );
    },
    "You added none.",
  );
  const [columns, rows] = [100, 30];
  const fields = (program?: Program) => [
    { name: "command", ...(program ? { value: program.command } : {}) },
    // What each was given is not said back: a program changed here is given them anew.
    { name: "environment", kind: "long" as const, optional: true, label: program?.environment.length ? `Environment (now ${program.environment.join(", ")}; written anew)` : "Environment", like: "NAME=value, or NAME=ent_… for a credential" },
    { name: "kept", kind: "number" as const, label: "Megabytes of a folder it keeps, or 0", value: program && "kept" in program.folder ? program.folder.kept.megabytes : 0 },
    { name: "hosts", optional: true, ...(program ? { value: program.hosts.join(", ") } : {}), like: "api.example.com" },
  ];
  const given = ({ command, environment = "", kept, hosts = "" }: Record<string, any>) => ({
    command,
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
  const add = page.form("program.create", [{ name: "program", like: "claude" }, { name: "way", kind: "choice", options: ways }, ...fields()], (filled) => ({ ...given(filled), program: filled.program, way: filled.way as ProgramCreateArgs["way"] }), ({ created }) => (page.say((created.warnings ?? []).join(" ")), list.again()));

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
