// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What starts by itself and when, as a person chooses it: no name, no cron
// line and no shape is known by heart.

import assert from "node:assert/strict";
import { test } from "node:test";

import { automation } from "../src/automation.ts";
import type { Reagent, When } from "../src/gen/schedule.ts";
import { type Control, type Ground, Missing } from "../src/parts.ts";
import { type Starting, clock, often, target, timed, usedReagents, zone } from "../src/starting.ts";
import { reads } from "../../kernel/test/stub-roster.ts";
import { fixtureId } from "../../test/fixture-names.ts";
import { FakeKernel } from "./home.ts";
import { type Page, page, settle } from "./page.ts";

type Json = Record<string, any>;

function setup(answers: Record<string, unknown>) {
  page();
  const kernel = new FakeKernel(new Proxy(answers, { get: (held, op: string) => (op in held ? held[op] : (args: Json) => reads(op, args)) }));
  return { kernel, ground: { kernel: kernel.as, go() {}, handed: () => undefined } as unknown as Ground };
}
const rest = async () => {
  for (let turn = 0; turn < 8; turn++) await settle();
};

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

test("a time that the clocks pass over is none, and one of before is kept to the millisecond", () => {
  const was = process.env["TZ"];
  process.env["TZ"] = "America/New_York";
  try {
    for (const [at, is] of [["2027-03-14T01:59", 1_805_007_540_000], ["2027-03-14T03:00", 1_805_007_600_000]] as const) assert.deepEqual(when().set({ "How often": "once", "On the day and at the time": at }), { at: is });
    assert.throws(() => when().set({ "How often": "once", "On the day and at the time": "2027-03-14T02:30" }), (error) => error instanceof Missing && /clocks are put forward/.test(error.refusal.message));
    const kept: When = { at: 1_805_007_540_123 };
    assert.equal(when(kept).made.read(), kept);
  } finally {
    if (was === undefined) delete process.env["TZ"];
    else process.env["TZ"] = was;
  }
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

const found = (entry: string, more: Json = {}): Json => ({ entry, active: "2.0.0", description: "", origin: "seed", ...more });
const FETCH = { name: "api#fetch", json: true, params: [{ name: "url", type: "string" }, { name: "headers", type: { option: { list: "string" } } }] };
const READ = { name: "api#read", json: true, params: [{ name: "path", type: "string" }] };
/** Two reagents with a function of one name, one of them at three versions, of which the first takes something else. */
const HELD: Record<string, Json> = {
  "r:local.http": { versions: ["2.0.0", "1.5.0", "1.0.0"], functions: [FETCH, READ, { name: "api#raw", json: false, params: [] }] },
  "r:local.http:2.0.0": { versions: ["2.0.0", "1.5.0", "1.0.0"], functions: [FETCH, READ] },
  "r:local.http:1.5.0": { versions: ["2.0.0", "1.5.0", "1.0.0"], functions: [FETCH] },
  "r:local.http:1.0.0": { versions: ["2.0.0", "1.5.0", "1.0.0"], functions: [{ name: "api#fetch", json: true, params: [{ name: "address", type: "string" }] }] },
  "r:local.files": { versions: ["2.0.0"], functions: [{ name: "api#read", json: true, params: [{ name: "file", type: "string" }] }, { name: "api#push", json: true, params: [{ name: "webhook", type: { record: { name: "webhook-request", fields: [] } } }, { name: "branch", type: "string" }] }] },
};
const inspects = ({ entry, functions, webhook }: Json): Json => {
  const { versions, functions: all } = HELD[entry] as Json;
  if (webhook) return { webhook: { is: "unknown", fills: "webhook", digest: entry, others: entry.startsWith("r:local.files") ? ["api#push"] : [] } };
  if (functions) return { functions: { digest: entry, version: entry.split(":")[2] ?? "2.0.0", document: { functions: all } } };
  return { entry: { entry, active: "2.0.0", versions: versions.map((version: string) => ({ version })), described: { version: "2.0.0", digest: "", manifest: {} } } };
};

/** What a person chooses of a reagent, over a home whose word on one comes `once`. */
function chosen(more: Partial<Starting>, is?: Reagent, once: (entry: string) => Promise<void> = async () => {}) {
  const { ground } = setup({
    "entry.search": ({ after }: Json) => ({ entries: after ? { more: false, entries: [found("r:local.http", { description: "Fetches a page.\nAnd more." })] } : { more: true, entries: [found("r:local.files"), found("r:local.off", { active: undefined })] } }),
    "entry.inspect": async (args: Json) => {
      await once(args.entry);
      return inspects(args);
    },
  });
  const made = (target(ground, { used: usedReagents(ground), ...more }, is) as { make(): Control }).make();
  const element = made.element as unknown as Page;
  const labels = () => element.tagged("label").map((one) => one.tagged("span")[0]?.textContent);
  const field = (label: string) => element.tagged("label").find((one) => one.tagged("span")[0]?.textContent === label)?.tagged("select", "input", "textarea")[0] as Page;
  const set = async (label: string, value: string) => {
    field(label).value = value;
    field(label).dispatch("change");
    await rest();
  };
  const offers = (label: string) => field(label).tagged("option").map(({ textContent }) => textContent);
  return { made, labels, field, set, offers, read: () => made.read() as Reagent | undefined };
}
const refused = (why: RegExp) => (error: unknown) => error instanceof Missing && why.test(error.refusal.message);

test("a reagent, its version and its function are chosen among those there are, and what that has to be given is asked for by name", async () => {
  const { labels, field, set, offers, read } = chosen({ optional: true });
  await rest();
  assert.deepEqual(offers("Reagent"), ["None", "r:local.files", "r:local.http: Fetches a page."]);
  assert.deepEqual(offers("Function"), ["Choose a reagent first"]);
  assert.equal(read(), undefined);
  await set("Reagent", "r:local.http");
  assert.deepEqual(offers("Version"), ["Whichever is in use", "2.0.0", "1.5.0", "1.0.0"]);
  assert.deepEqual(offers("Function"), ["Choose one", "api#fetch", "api#read"]);
  assert.throws(read, refused(/Which function/));
  await set("Function", "api#fetch");
  assert.deepEqual(labels(), ["Reagent", "Version", "Function", "url", "More input"]);
  assert.throws(read, refused(/^url is missing/));
  await set("url", " https://a.example/ ");
  assert.deepEqual(read(), { entry: "r:local.http", function: "api#fetch", input: { url: " https://a.example/ " } });
  await set("More input", '{"headers": ["a", 1]}');
  assert.throws(read, refused(/^headers, number 2, has to be text/));
  await set("More input", '{"header": []}');
  assert.throws(read, refused(/^header is not something it takes/));
  await set("More input", '{"headers": ["a"]}');
  assert.deepEqual(read()?.input, { headers: ["a"], url: " https://a.example/ " });
  // Another version may take something else of the same function. What it does not take is there to be taken out.
  await set("Version", "1.0.0");
  assert.deepEqual([field("Function").value, labels()], ["api#fetch", ["Reagent", "Version", "Function", "address", "More input"]]);
  await set("address", "a.example");
  assert.deepEqual(JSON.parse(field("More input").value), { headers: ["a"], url: " https://a.example/ " });
  assert.throws(read, refused(/^headers is not something it takes/));
  await set("More input", "{}");
  assert.deepEqual(read(), { entry: "r:local.http:1.0.0", function: "api#fetch", input: { address: "a.example" } });
});

test("another version keeps the function and what was typed, and one that has neither keeps them for the next", async () => {
  const is: Reagent = { entry: "r:local.http:2.0.0", function: "api#fetch", input: { url: "https://a.example/", headers: ["a"] } };
  const { field, set, offers, read } = chosen({ pins: true }, is);
  await rest();
  assert.deepEqual(offers("Version"), ["2.0.0, in use now", "1.5.0", "1.0.0"]);
  await set("url", "https://b.example/");
  await set("Version", "1.5.0");
  assert.deepEqual([field("Function").value, field("url").value], ["api#fetch", "https://b.example/"]);
  assert.deepEqual(read(), { entry: "r:local.http:1.5.0", function: "api#fetch", input: { url: "https://b.example/", headers: ["a"] } });
  // The oldest has the function, and calls what it takes by another name: what it has no place for is said, and not left out.
  await set("Version", "1.0.0");
  assert.equal(field("Function").value, "api#fetch");
  assert.throws(read, refused(/^address is missing/));
  await set("address", "a.example");
  assert.throws(read, refused(/^headers is not something it takes/));
  await set("address", "");
  await set("Version", "2.0.0");
  assert.deepEqual(read(), { ...is, input: { url: "https://b.example/", headers: ["a"] } });
  // One without the function says so, and it is there again with one that has it.
  await set("Function", "api#read");
  await set("path", "a.txt");
  await set("Version", "1.0.0");
  assert.equal(offers("Function")[1], "api#read, which this version does not have");
  assert.throws(read, refused(/^This version has no api#read\./));
  await set("Version", "2.0.0");
  assert.deepEqual(read(), { entry: "r:local.http:2.0.0", function: "api#read", input: { path: "a.txt" } });
  // Another reagent is given none of it.
  await set("Reagent", "r:local.files");
  assert.equal(field("Function").value, "");
  await set("Function", "api#read");
  assert.equal(field("file").value, "");
});

test("a function of one reagent is chosen of no other, while that is read and after", async () => {
  const is: Reagent = { entry: "r:local.http:2.0.0", function: "api#read", input: { path: "a.txt" } };
  const waits: Record<string, () => void> = {};
  const { made, labels, field, set, read } = chosen({ pins: true }, is, (entry) => (entry in waits ? new Promise((come) => (waits[entry] = come)) : Promise.resolve()));
  // The very same while nobody changes it, also before it was read.
  assert.equal(read(), is);
  await rest();
  assert.equal(read(), is);
  assert.deepEqual([field("Function").value, field("path").value], ["api#read", "a.txt"]);
  // Both have a function of that name, and nobody chose the other's.
  waits["r:local.files"] = () => {};
  await set("Reagent", "r:local.files");
  assert.equal(field("Function").value, "");
  assert.throws(read, refused(/Which function/));
  const files = waits["r:local.files"];
  // What comes late says nothing of what is chosen by then.
  delete waits["r:local.files"];
  await set("Reagent", "r:local.http");
  await set("Function", "api#fetch");
  files?.();
  await rest();
  assert.deepEqual([field("Function").value, labels().slice(3)], ["api#fetch", ["url", "More input"]]);
  await set("Reagent", "r:local.files");
  assert.throws(read, refused(/Which function/));
  await set("Function", "api#read");
  await set("file", "b.txt");
  // A feed keeps the version that was looked at.
  assert.deepEqual(read(), { entry: "r:local.files:2.0.0", function: "api#read", input: { file: "b.txt" } });
  made.clear();
  await rest();
  assert.equal(read(), is);
});

test("a webhook starts one of those the home says take a delivery, and nobody is asked for that", async () => {
  const { labels, set, offers, read } = chosen({ optional: true, receives: true });
  await set("Reagent", "r:local.http");
  assert.deepEqual(offers("Function that takes the delivery"), ["It has none that takes a webhook's delivery"]);
  await set("Reagent", "r:local.files");
  assert.deepEqual(offers("Function that takes the delivery"), ["Choose one", "api#push"]);
  await set("Function that takes the delivery", "api#push");
  assert.deepEqual(labels().slice(3), ["branch"]);
  await set("branch", "main");
  assert.deepEqual(read(), { entry: "r:local.files", function: "api#push", input: { branch: "main" } });
});

/** A home whose `r:local.many` has as many functions a webhook may start as there are `names` of, 64 to an answer. Told of each answer before it gives one, `reads` may make it another. */
function receiver(reads: (what: "functions" | number, is: { digest: string; names: string[]; param: string }) => void = () => {}) {
  const is = { digest: "one", names: Array.from({ length: 130 }, (_, n) => `api#push-${n}`), param: "branch" };
  const asked: unknown[] = [];
  const { ground } = setup({
    "entry.search": { entries: { more: false, entries: [found("r:local.many"), found("r:local.few")] } },
    "entry.inspect": ({ entry, functions, webhook, from = 0 }: Json): Json => {
      const isFew = entry === "r:local.few";
      if (!functions && !webhook) return { entry: { entry, active: "2.0.0", versions: [{ version: "2.0.0" }], described: { version: "2.0.0", digest: "", manifest: {} } } };
      if (!isFew) reads(functions ? "functions" : from, is);
      asked.push(functions ? "functions" : from);
      const names = isFew ? ["api#push-0"] : is.names;
      const digest = isFew ? "few" : is.digest;
      if (functions) return { functions: { version: "2.0.0", digest, document: { functions: names.map((name) => ({ name, json: true, params: [{ name: is.param, type: "string" }] })) } } };
      return { webhook: { is: "unknown", fills: "webhook", digest, others: names.slice(from, from + 64), ...(from + 64 < names.length ? { next: from + 64 } : {}) } };
    },
  });
  const made = (target(ground, { used: usedReagents(ground), optional: true, receives: true }) as { make(): Control }).make();
  const element = made.element as unknown as Page;
  const field = (label: string) => element.tagged("label").find((one) => one.tagged("span")[0]?.textContent === label)?.tagged("select", "input", "textarea")[0] as Page;
  const set = async (label: string, value: string) => {
    field(label).value = value;
    field(label).dispatch("change");
    for (let turn = 0; turn < 4; turn++) await rest();
  };
  return { asked, made, set, offers: () => field(TAKES).tagged("option").map(({ textContent }) => textContent) };
}
const TAKES = "Function that takes the delivery";

test("a webhook's function is chosen of every one there is, however many answers they take", async () => {
  const { asked, made, set, offers } = receiver();
  const chooses = async (last: string) => {
    await set(TAKES, last);
    await set("branch", "main");
    assert.deepEqual(made.read(), { entry: "r:local.many", function: last, input: { branch: "main" } });
  };
  await rest();
  await set("Reagent", "r:local.many");
  assert.deepEqual(asked, ["functions", 0, 64, 128]);
  assert.equal(offers().length, 1 + 130);
  await chooses("api#push-129");
  // It is there to be chosen again once another was.
  await set("Reagent", "r:local.few");
  assert.equal(offers().length, 2);
  await set("Reagent", "r:local.many");
  await chooses("api#push-64");
});

test("the functions a webhook may start and what they take are of one version, though another comes to be in use between two answers", async () => {
  // Before the first of those that are told, and between two of them.
  for (const at of [0, 64]) {
    let isOther = false;
    const { asked, made, set, offers } = receiver((what, is) => {
      if (what !== at || isOther) return;
      isOther = true;
      Object.assign(is, { digest: "two", names: ["api#push-0", "api#new"], param: "ref" });
    });
    await rest();
    await set("Reagent", "r:local.many");
    assert.deepEqual(asked, ["functions", 0, ...(at === 64 ? [64] : []), "functions", 0]);
    assert.deepEqual(offers(), ["Choose one", "api#push-0", "api#new"]);
    await set(TAKES, "api#push-0");
    await set("ref", "main");
    assert.deepEqual(made.read(), { entry: "r:local.many", function: "api#push-0", input: { ref: "main" } });
  }
  // One that is another each time is not read for ever.
  let reads = 0;
  const { asked, set, offers } = receiver((what, is) => void (what === 0 && (is.digest = String(++reads))));
  await rest();
  await set("Reagent", "r:local.many");
  assert.equal(asked.length, 8);
  assert.deepEqual(offers(), ["This could not be read"]);
});

test("what is there already and cannot be read, or is given what it does not take, stays as it is until it is changed", async () => {
  const gone: Reagent = { entry: "r:local.http", function: "api#gone", input: { any: 1 } };
  const lost = chosen({ optional: true }, gone);
  await rest();
  assert.deepEqual(lost.offers("Function").slice(0, 2), ["Choose one", "api#gone, which is not there any more"]);
  assert.equal(lost.read(), gone);
  const odd: Reagent = { entry: "r:local.http", function: "api#fetch", input: { url: 7, more: true } };
  const { labels, set, field, read } = chosen({ optional: true }, odd);
  await rest();
  assert.deepEqual([labels().slice(3), JSON.parse(field("Input").value)], [["Input"], odd.input]);
  assert.equal(read(), odd);
  await set("Input", '{"url": 8}');
  assert.throws(read, refused(/^url has to be text/));
});

test("a new feed takes anything its function returns, and nothing too, unless its person says what it has to be", async () => {
  const { kernel, ground } = setup({ "feed.set": { set: { feed: fixtureId("std", 1), name: "w", revision: 1 } } });
  const made = automation(ground).element as unknown as Page;
  await rest();
  const form = made.tagged("details").find((one) => one.tagged("summary")[0]?.textContent === "New feed") as Page;
  const field = (label: string) => form.tagged("label").find((one) => one.tagged("span")[0]?.textContent === label) as Page;
  for (const [label, value] of [["Called", "w"], ["Shown as", "Weather"], ["Reagent", "r:local.http"], ["Function", "api#fetch"]] as const) {
    const control = field(label).tagged("input", "select")[0] as Page;
    control.value = value;
    control.dispatch("change");
    await rest();
  }
  assert.equal((field("Shown as").tagged("input")[0] as Page).getAttribute("maxlength"), "80");
  assert.match(field("Holds to").textContent, /takes anything.*There are string, number,/);
  form.open = true;
  const send = async () => {
    form.button("New feed").click();
    await rest();
    return kernel.asked("feed.set");
  };
  assert.deepEqual(await send(), []);
  assert.match(form.classed("trouble")[0]?.textContent ?? "", /^url is missing/);
  (field("url").tagged("textarea")[0] as Page).value = "https://a.example/";
  assert.deepEqual(await send(), [{ name: "w", label: "Weather", entry: "r:local.http:2.0.4", function: "api#fetch", input: { url: "https://a.example/" }, shape: { type: "json", nullable: true }, every_minutes: 60 }]);
});
