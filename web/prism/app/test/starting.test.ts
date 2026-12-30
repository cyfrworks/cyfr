// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What starts by itself and when, as a person chooses it: no name, no cron
// line and no shape is known by heart.

import assert from "node:assert/strict";
import { test } from "node:test";

import { automation } from "../src/automation.ts";
import type { When } from "../src/gen/schedule.ts";
import { Choices, type Control, type Ground, Missing } from "../src/parts.ts";
import { clock, often, reagentChoices, target, timed, zone } from "../src/starting.ts";
import { reads } from "../../kernel/test/stub-roster.ts";
import { FakeKernel } from "./home.ts";
import { type Page, page, settle } from "./page.ts";

type Json = Record<string, any>;

function setup(answers: Record<string, unknown>) {
  page();
  const kernel = new FakeKernel(new Proxy(answers, { get: (held, op: string) => (op in held ? held[op] : (args: Json) => reads(op, args)) }));
  return { kernel, ground: { kernel: kernel.as, go() {} } as unknown as Ground };
}
const rest = async () => {
  for (let turn = 0; turn < 8; turn++) await settle();
};
const said = (choices: Choices | undefined) => (choices?.says ? choices.says : choices?.now.map(([of]) => of));

/** A time's control, and what sets a part of it. */
function when(is?: When) {
  page();
  const made = (timed(is) as { make(): Control }).make();
  const element = made.element as unknown as Page;
  const part = (label: string) => element.all.find((one) => one.getAttribute("aria-label") === label) as Page;
  const set = (values: Record<string, string>) => {
    for (const [label, value] of Object.entries(values)) {
      part(label).value = value;
      part(label).dispatch("change");
    }
    return made.read() as When | undefined;
  };
  const shown = () => element.tagged("select", "input").filter(({ hidden }) => !hidden).map((one) => one.getAttribute("aria-label"));
  return { made, part, set, shown };
}
const cron = (expression: string, of = zone()): When => ({ cron: { expression, zone: of } });

test("a time is chosen in words, and only what it needs is asked for", () => {
  for (const [values, is, asked] of [
    [{ "How often": "day", At: "07:05" }, cron("5 7 * * *"), ["At"]],
    [{ "How often": "weekdays", At: "18:30" }, cron("30 18 * * 1-5"), ["At"]],
    [{ "How often": "week", On: "0", At: "00:00" }, cron("0 0 * * 0"), ["On", "At"]],
    [{ "How often": "hour", "At minute": "15" }, cron("15 * * * *"), ["At minute"]],
    [{ "How often": "once", "On the day and at the time": "2027-01-31T08:00" }, { at: Date.parse("2027-01-31T08:00") }, ["On the day and at the time"]],
    [{ "How often": "cron", "Minute, hour, day, month and weekday": " */5 * 1 * * " }, cron("*/5 * 1 * *"), ["Minute, hour, day, month and weekday"]],
  ] as [Record<string, string>, When, string[]][]) {
    const { set, shown } = when();
    assert.deepEqual(shown(), ["How often"]);
    assert.deepEqual(set(values), is);
    assert.deepEqual(shown(), ["How often", ...asked]);
    // It is read back as it was chosen.
    const again = when(is);
    assert.equal(again.part("How often").value, values["How often"]);
    assert.equal(again.made.read(), is, "the very same while nobody changes it");
    again.set({ "How often": "cron", "Minute, hour, day, month and weekday": "1 2 3 4 5" });
    again.made.clear();
    assert.equal(again.made.read(), is);
  }
  assert.equal(when().made.read(), undefined);
  for (const [values, why] of [
    [{ "How often": "day", At: "" }, /time it starts at is missing/],
    [{ "How often": "hour", "At minute": "60" }, /one of 0 to 59/],
    [{ "How often": "hour", "At minute": "" }, /one of 0 to 59/],
    [{ "How often": "once" }, /day and the time/],
    [{ "How often": "cron", "Minute, hour, day, month and weekday": " " }, /cron line is missing/],
  ] as [Record<string, string>, RegExp][]) assert.throws(() => when().set(values), (error) => error instanceof Missing && why.test(error.refusal.message));
});

test("another clock than this screen's is said, kept and changed only as its person says", () => {
  const other = zone() === 345 ? 60 : 345;
  const is = cron("0 8 * * *", other);
  const { set, shown } = when(is);
  assert.deepEqual(shown(), ["How often", "At", "By the clock of"]);
  assert.deepEqual(set({ At: "09:00" }), cron("0 9 * * *", other));
  assert.deepEqual(set({ "By the clock of": String(zone()) }), cron("0 9 * * *"));
  assert.equal(often(is), `Every day at 08:00, ${clock(other)}`);
  assert.deepEqual([345, -210, 0].map(clock), ["UTC+05:45", "UTC-03:30", "UTC+00:00"]);
});

test("a cron line that says no more than a person can choose reads in words, and any other as it is", () => {
  const read: Record<string, string> = {
    "0 8 * * *": "Every day at 08:00",
    "5 17 * * 1-5": "Monday to Friday at 17:05",
    "0 9 * * 3": "Every Wednesday at 09:00",
    "30 * * * *": "Every hour at minute 30",
    "30 * * * 1": "30 * * * 1",
    "*/5 * * * *": "*/5 * * * *",
    "0 8 1 * *": "0 8 1 * *",
    "0 8 * * 7": "0 8 * * 7",
    "0 24 * * *": "0 24 * * *",
    "0\n8 * * *": "0\n8 * * *",
  };
  for (const [line, words] of Object.entries(read)) assert.equal(often(cron(line)), words);
  assert.equal(often({ at: 1 }), "Once");
});

test("a reagent and its function are chosen among those there are, and what the function takes is said", async () => {
  const found = (entry: string, more: Json = {}): Json => ({ entry, active: "1.0.0", description: "", origin: "seed", ...more });
  const document = {
    functions: [
      { name: "api#fetch", json: true, params: [{ name: "url", type: "string" }, { name: "headers", type: { option: "string" } }] },
      { name: "api#ping", json: true, params: [] },
      { name: "api#raw", json: false, params: [] },
    ],
  };
  const { kernel, ground } = setup({
    "entry.search": ({ after }: Json) => ({ entries: after ? { more: false, entries: [found("r:local.http", { description: "Fetches a page.\nAnd more." })] } : { more: true, entries: [found("r:local.files"), found("r:local.off", { active: undefined })] } }),
    "entry.inspect": ({ entry, webhook }: Json) => (webhook ? { webhook: { is: "unknown", fills: "webhook", others: entry === "r:local.files" ? ["api#push"] : [] } } : { functions: { version: "1.0.0", document: entry === "r:local.http" ? document : { functions: [] } } }),
  });
  const used = reagentChoices(ground);
  assert.deepEqual(await used, [["r:local.files", "r:local.files"], ["r:local.http", "r:local.http: Fetches a page."]]);
  assert.deepEqual(kernel.asked("entry.search"), [{ kind: "reagent" }, { kind: "reagent", after: "r:local.off" }]);

  const [entry, called] = target(ground, { used });
  await rest();
  assert.deepEqual([said(entry?.choices), said(called?.choices)], [["r:local.files", "r:local.http"], "Choose a reagent first"]);
  entry?.chose?.("r:local.http");
  await rest();
  assert.deepEqual(said(called?.choices), ["api#fetch", "api#ping"]);
  const help = called?.help as unknown as Page;
  called?.chose?.("api#fetch");
  assert.equal(help.textContent, "api#fetch takes url, headers (may be left out).");
  called?.chose?.("api#ping");
  assert.equal(help.textContent, "api#ping takes nothing.");
  entry?.chose?.("r:local.files");
  await rest();
  assert.deepEqual([said(called?.choices), help.textContent], ["It has no function to start", ""]);

  // One of a version stays what it is, beside those there are.
  const [is, does] = target(ground, { used }, { entry: "r:local.http:2.0.4", function: "api#fetch" });
  await rest();
  assert.deepEqual([is?.value, said(is?.choices), does?.value], ["r:local.http:2.0.4", ["r:local.http:2.0.4", "r:local.files", "r:local.http"], "api#fetch"]);

  // A webhook's are those the home says take a delivery.
  const [hook, receives] = target(ground, { used, receives: true });
  hook?.chose?.("r:local.files");
  await rest();
  assert.deepEqual(said(receives?.choices), ["api#push"]);
  hook?.chose?.("r:local.http");
  await rest();
  assert.equal(said(receives?.choices), "It has no function that takes a webhook's delivery");
});

test("a new feed takes anything its function returns, unless its person says what it has to be", async () => {
  const { kernel, ground } = setup({ "feed.set": { set: { feed: "std", name: "w", revision: 1 } } });
  const made = automation(ground).element as unknown as Page;
  await rest();
  const form = made.tagged("details").find((one) => one.tagged("summary")[0]?.textContent === "New feed") as Page;
  const field = (label: string) => form.tagged("label").find((one) => one.tagged("span")[0]?.textContent === label) as Page;
  for (const [label, value] of [["Called", "w"], ["Shown as", "Weather"], ["Reagent", "r:local.http"], ["Function", "api#fetch"]] as const) {
    const control = field(label).tagged("input", "select")[0] as Page;
    control.value = value;
    control.dispatch("change");
  }
  assert.match(field("Holds to").textContent, /takes anything.*There are string, number,/);
  form.open = true;
  form.button("New feed").click();
  await rest();
  assert.deepEqual(kernel.asked("feed.set"), [{ name: "w", label: "Weather", entry: "r:local.http", function: "api#fetch", input: {}, shape: { type: "json" }, every_minutes: 60 }]);
});
