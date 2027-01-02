// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The workspace over the browser transport: its pages, thread panes, and
// what it shows as its home changes.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { checkedCall } from "../../test/checked-calls.ts";
import { type TestContext, test } from "node:test";
import { fixtureId, idAt } from "../../test/fixture-names.ts";

import { isBrowsed, portTransport } from "../src/bridge.ts";
import { GUARD_MS, type Home } from "../../shared/src/port.ts";
import { first } from "../src/first.ts";
import type { Ground } from "../src/parts.ts";
import { People } from "../src/people.ts";
import { forgetsCanvases, threadView } from "../src/thread-view.ts";
import { Threads } from "../src/threads.ts";
import { workspace } from "../src/workspace.ts";
import { asRead, begun } from "../../shared/src/names.ts";
import { ME, OTHER_PERSON, reads } from "../../kernel/test/stub-roster.ts";
import { FakeKernel, given, refusal } from "./home.ts";
import { batch, later, view } from "./canvas.ts";
import { type Page, comesToFront, happens, happensOn, isTaken, page, scrolled, settle, painted } from "./page.ts";

type Json = Record<string, any>;
const THREAD = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const SHARED = THREAD.replace("thr_", "sth_");
const day = Math.floor(Date.now() / 86_400_000);

/** Has as long go by, whenever it is called, as it takes to read what was asked at a first press. */
function reading(t: TestContext): () => void {
  const real = performance.now.bind(performance);
  let ahead = 0;
  t.mock.method(performance, "now", () => real() + ahead);
  return () => void (ahead += GUARD_MS);
}

/** An answer that refuses by the reason called `reason`. */
const REFUSED = Symbol("refused");
const refused = (reason: string, cls = "not_found") => ({ [REFUSED]: { class: cls, reason, message: "No.", stage: "handler" } });

/** Tom Hagen of a person's crew, as a thread says that he answered as their Aqua. */
const TOM = { name: "tom", title: "Tom Hagen", as_aqua: true };
const OPENAI = { model: { reagent: "r:local.openai", model: "gpt-5.2" } };
/**
 * What a home says of a person's crew: Tom Hagen, who is their Aqua and uses `brain`, with the `others` after him, or nobody yet where nothing is used.
 * Whoever is added to it first is their Aqua.
 */
function crewOf(brain?: Json, others: { name: string; title: string }[] = []): Record<string, unknown> {
  const one = (name: string, title: string, brain: Json) => ({ name, title, brain, retired: false, revision: 1, text: "", tools: [] });
  const members: Json[] = brain ? [one(TOM.name, TOM.title, brain), ...others.map(({ name, title }) => one(name, title, OPENAI))] : [];
  return {
    "crew.list": () => ({ crew: { aqua: { text: "You are Aqua.", tools: [], revision: 1, shipped: true, ...(members[0] && { is: members[0].name }) }, members } }),
    "crew.inspect": (args: Json) => {
      const one = members.find(({ name }) => name === args.name);
      return one ? { crew: { crew: { ...one, offered: false, release: { revision: 1 } } } } : refused("crew_member_not_found");
    },
    "crew.set": ({ name, title, brain }: Json) => (members.push(one(name, title, brain)), { set: { revision: 1 } }),
    "crew.make_aqua": ({ name }: Json) => (name === members[0]?.name ? { made: {} } : { changed: { is: members[0]?.name } }),
  };
}

/** The workspace in a window `width` wide, over a kernel that answers as the stub's roster does. */
async function opened(width = 1200, answers: Record<string, unknown> = {}, draft?: string, refused?: Json, first: Json = {}, stands: Home["state"] = "live") {
  const body = page();
  Object.assign(globalThis, { innerWidth: width, ResizeObserver: class { observe() {} unobserve() {} disconnect() {} } });
  const posted: Json[] = [];
  const threads = [{ id: THREAD, kind: "daily", day, title: "", archived: false, at: 1 }, { id: THREAD.replace("8798", "8799"), kind: "workspace", title: "Move the blog", archived: false, at: 1 }, { id: THREAD.replace("8798", "8797"), kind: "crew", member: "Ada", title: "Words", archived: false, at: 1 }];
  let epoch = 1;
  let keptDraft = draft;
  let change = 1;
  const port = {
    onmessage: null as ((event: MessageEvent) => void) | null,
    start() {},
    postMessage({ epoch: sentUnder, msg }: Json) {
      assert.equal(sentUnder, epoch);
      posted.push(msg);
      queueMicrotask(() => void answer(sentUnder, msg));
    },
  };
  const tells = (data: Json) => port.onmessage?.({ data } as MessageEvent);
  /** The screen is drawn with what the home says. */
  const says = (msg: Json) => {
    tells({ epoch, msg });
    painted();
  };
  const home = (state: Home["state"], more: { epoch?: number; draft?: string; activation?: string; refused?: Json } & Json = {}) => {
    epoch = more.epoch ?? epoch;
    tells({ t: "home", home: { origin: "https://home.example", name: more.name ?? "Home", epoch, activation: more.activation ?? "act_1", state }, bar: more.bar === undefined ? true : more.bar, draft: more.draft, page: more.page, thread: more.thread, led: more.led, entry: more.entry, signed: more.signed, program: more.program, ...(more.refused === undefined ? {} : { refused: more.refused }) });
  };
  const defaults: Record<string, unknown> = {
    "thread.list": { threads: { threads } },
    "shared_thread.create": { created: { thread: SHARED } },
    "shared_thread.list": { threads: { threads: [], more: false } },
    "canvas.read": { canvas: { revision: 0, nodes: [], assets: [] } },
    "thread.unread": { unread: { threads: [], more: false } },
    "thread.seen": { seen: {} },
  };
  async function answer(under: number, { t, id, op, args, draft, thread, blob, act, stream }: Json): Promise<void> {
    if (t === "host") return says({ t: "ret", id, ok: act === "pick" && "pick" in answers ? await answers.pick : { state: "closed" } });
    if (t === "draft") keptDraft = draft;
    // A home says of the lists that they changed, and begins with how they stand.
    if (t === "sub" && stream === "thread.changes") {
      if (answers["thread.changes"] === "refused") return tells({ epoch: under, msg: { t: "ret", id, refusal: { class: "conflict", reason: "too_many", message: "Too much is open.", stage: "handler" } } });
      tells({ epoch: under, msg: { t: "ev", id, seq: "1", data: { item: { refresh: true, data: { change: 1 } } } } });
      return tells({ epoch: under, msg: { t: "ev", id, seq: "2", data: { snapshot: { at: 1, revision: 0 } } } });
    }
    if (t === "asset") {
      const why = checkedCall("canvas.asset", { thread, blob });
      const refusal = why
        ? { class: "invalid_argument", reason: "malformed_arguments", message: why, stage: "shaped" }
        : { class: "not_found", reason: "not_found", message: "There is no such asset here.", stage: "handler" };
      return tells({ epoch: under, msg: { t: "ret", id, refusal } });
    }
    if (t !== "op") return;
    const why = checkedCall(op, args);
    if (why) return tells({ epoch: under, msg: { t: "ret", id, refusal: { class: "invalid_argument", reason: "malformed_arguments", message: why, stage: "shaped" } } });
    const given = answers[op];
    const held = op in answers ? await (typeof given === "function" ? given(args) : given) : defaults[op] ?? reads(op, args);
    // What is answered with nothing is refused, for the reason that `refused` named where it did.
    const msg = held?.[REFUSED] ? { t: "ret", id, refusal: held[REFUSED] } : held ? { t: "ret", id, ok: held } : { t: "ret", id, refusal: { class: "not_found", reason: "x", message: `No ${op}.`, stage: "known" } };
    tells({ epoch: under, msg });
  }
  workspace(portTransport(port));
  home(stands, { ...(draft === undefined ? {} : { draft }), ...(refused === undefined ? {} : { refused }), ...first });
  const turns = async () => {
    for (let turn = 0; turn < 8; turn++) await settle();
  };
  await turns();
  const asked = (op: string) => posted.filter((message) => message.op === op).map(({ args }) => given(op, args));
  const reading = () => posted.filter(({ t }) => t === "sub").map(({ id, stream, args }) => ({ id, stream, args }));
  /** The lists may not be as they were. */
  const moves = async () => {
    says({ t: "ev", id: reading().findLast(({ stream }) => stream === "thread.changes")?.id, seq: String(posted.length), data: { item: { refresh: false, data: { change: ++change } } } });
    await turns();
  };
  const heading = () => body.classed("page")[0]?.tagged("h1")[0]?.textContent;
  const press = async (label: string, within: Page = body) => (within.button(label).click(), turns());
  return { body, moves, says, tells, home, posted, asked, reading, heading, press, turns, draft: () => keptDraft };
}

test("whoever comes back from signing for a publication is on the page of the entry, whichever version of it was published", async () => {
  /** The heading of the page the workspace opens on, where the host's first word says so. */
  const opens = async (first: Json) => {
    const on = await opened(1200, {}, undefined, undefined, first);
    return on.heading();
  };
  assert.equal(await opens({ page: "entries", entry: "r:alice.weather:1.0.0" }), "r:alice.weather");
  assert.equal(await opens({ page: "entries" }), "Entries");
  // An entry is of the page of entries alone, and what is no text is none.
  assert.equal(await opens({ page: "files", entry: "r:alice.weather:1.0.0" }), "Files");
  // Whoever was in a thread is in that one, and a thread is of its page alone.
  const thread = THREAD.replace("8798", "8799");
  assert.equal(await opens({ page: "thread", thread }), "Move the blog");
  assert.equal(await opens({ page: "files", thread }), "Files");
  assert.equal(await opens({ page: "thread" }), "Today");
  assert.equal(await opens({ page: "entries", entry: 7 }), "Entries");
});

test("where the host has no bar of its own the name of the CYFR brings up its person's others and the strip has the cards that wait, and where it has one the strip has neither", async () => {
  const ways = ({ body }: { body: Page }) => ["home-way", "host-waits"].flatMap((name) => body.classed(name)).filter((made) => made.tagName === "button" && !made.hidden);
  const head = ({ body }: { body: Page }) => body.classed("brand")[0]?.children.map((part) => (part as Page).textContent);
  const asked = ({ posted }: { posted: Json[] }) => posted.filter(({ t }) => t === "host").map(({ id: _id, ...more }) => more);
  const browser = await opened();
  browser.tells({ t: "sys_state", open: false, waiting: 2 });
  assert.deepEqual([ways(browser), head(browser)], [[], ["HHome", "Connected"]]);

  const app = await opened(1200, {}, undefined, undefined, { bar: null });
  assert.deepEqual(ways(app).map((made) => made.textContent), ["HHome"]);
  assert.deepEqual([head(app), ways(app)[0]?.getAttribute("aria-label")], [["HHome", "Connected"], "Home, your CYFRs"]);
  await app.press("HHome");
  assert.deepEqual(asked(app), [{ t: "host", act: "homes" }]);
  app.tells({ t: "sys_state", open: false, waiting: 1 });
  assert.deepEqual(ways(app).map((made) => made.textContent), ["HHome", "1 card waiting"]);
  app.tells({ t: "sys_state", open: false, waiting: 2 });
  // Its whole sentence is its name, whatever a low strip draws of it: a word that is not drawn names nothing.
  const names = () => ["textContent", "aria-label", "title"].map((name) => (name === "textContent" ? app.body.classed("host-waits")[0]?.textContent : app.body.classed("host-waits")[0]?.getAttribute(name)));
  assert.deepEqual(names(), ["2 cards waiting", "2 cards waiting", "2 cards waiting"]);
  app.tells({ t: "sys_state", open: false, waiting: 1 });
  assert.deepEqual(names(), ["1 card waiting", "1 card waiting", "1 card waiting"]);
  app.tells({ t: "sys_state", open: false, waiting: 2 });
  await app.press("2 cards waiting");
  assert.deepEqual(asked(app).at(-1), { t: "host", act: "cards" });
  app.tells({ t: "sys_state", open: false, waiting: 0 });
  assert.deepEqual(ways(app).map((made) => made.textContent), ["HHome"]);
  // The keyboard goes back to what was pressed, or to the page where that is gone.
  const waits = app.body.classed("host-waits")[0] as Page;
  for (const [left, at] of [[1, () => waits], [0, () => app.body.classed("page")[0]]] as const) {
    app.tells({ t: "sys_state", open: false, waiting: 1 });
    waits.click();
    app.tells({ t: "sys_state", open: true, waiting: 1 });
    Object.assign(document, { activeElement: document.body });
    app.tells({ t: "sys_state", open: false, waiting: left });
    assert.equal(document.activeElement, at(), `${left} left`);
  }
  // What it is told later says nothing of it, and changes nothing.
  app.home("live", { bar: true });
  assert.equal(ways(app).length, 1);
});

test("the way to the homes is pressed whatever became of the session, before the first one too, and what is asked for that waits for it", async () => {
  const at = await opened(1200, {}, undefined, undefined, { bar: null, epoch: 0 }, "signed_out");
  const [homes, rail] = ["home-way", "rail"].map((name) => at.body.classed(name)[0]) as [Page, Page];
  const inert = () => [(at.body.classed("brand")[0] as Page).inert, homes.inert, rail.inert].map((is) => is === true);
  assert.deepEqual(inert(), [false, false, true]);
  const sent = () => at.posted.map(({ t, act, op, stream }) => act ?? op ?? stream ?? t);
  homes.click();
  await at.turns();
  assert.deepEqual(sent(), ["homes"]);
  // Let in from there, the page opens as ever, though its first requests have the lower numbers.
  at.home("live", { epoch: 1 });
  await at.turns();
  assert.deepEqual([at.heading(), inert(), sent()[1]], ["Today", [false, false, false], "athanor.get"]);
  // A session that ends while the list is open leaves that unanswered: nobody is told that it may or may not have been done.
  const opens = async (refusal: Json) => {
    homes.click();
    at.says({ t: "ret", id: at.posted.at(-1)?.id, refusal: { message: "Said by the host.", stage: "surface", ...refusal } });
    await at.turns();
    return at.body.classed("trouble").some((made) => /Said by the host/.test(made.textContent));
  };
  assert.deepEqual([await opens({ class: "uncertain", reason: "uncertain" }), await opens({ class: "conflict", reason: "card_open" })], [false, true]);
});

test("whoever left a section of the settings to sign is back in it, and the host is told each by its name", async () => {
  for (const [section, title] of [["registries", "Registries"], ["shares", "Shares"], ["credentials", "Credentials"]] as const) {
    const on = await opened(1200, {}, undefined, undefined, { page: `settings.${section}` });
    assert.equal(on.heading(), title);
    assert.deepEqual(on.posted.filter(({ t }) => t === "page").map(({ page }) => page), [`settings.${section}`]);
    await on.press("Devices");
    assert.equal(on.posted.findLast(({ t }) => t === "page")?.page, "settings.devices");
  }
  // One there is none of is no page: it opens as it ever does.
  assert.equal((await opened(1200, {}, undefined, undefined, { page: "settings.security" })).heading(), "Today");
});

test("what somebody pressed on a page is answered there, though the page is told meanwhile to read anew", async () => {
  const at = "https://registry.cyfr.run";
  let answers: (value: unknown) => void = () => {};
  const on = await opened(1200, {
    "entry.pull": () => new Promise((resolve) => (answers = resolve)),
    "registry.inspect": { registries: { revision: 1, registries: [], namespaces: [], defaults: { revision: 1, registries: [at], namespaces: [] } } },
    "registry.search": { published: { registry: at, entries: [{ entry: "r:alice.weather:1.0.0", description: "Weather" }] } },
  }, undefined, undefined, { page: "entries" });
  await on.press("Get");
  const looked = on.asked("entry.search").length;
  on.home("live", { signed: true });
  await on.turns();
  assert.equal(on.asked("entry.search").length, looked + 1, "its list is read anew where it stands");
  answers({ pulled: { entry: "r:alice.weather:1.0.0", registry: at, digest: "", signed: false } });
  await on.turns();
  assert.ok(on.body.textContent.includes("You have r:alice.weather 1.0.0 now."));
});

test("whoever signed for a program on the account's page goes on with it where they were: its window is open again, and installs it, once", async () => {
  for (const page of ["settings.programs", "settings.aqua"]) {
    const program = { program: "claude-code", way: "brain", command: "cyfr-claude-code claude", revision: 1, folder: { kept: { megabytes: 5120 } }, environment: [], keys: [], sessions: [], ended: [] };
    const on = await opened(1200, {
      "program.list": { programs: { programs: [program] } },
      "program.status": { status: { program: "claude-code", revision: 1, is: "missing", installs: true, updates: false } },
      "program.install": () => new Promise(() => {}),
    }, undefined, undefined, { page });
    const window = () => on.body.tagged("dialog").map((made) => made.tagged("h2")[0]?.textContent);
    assert.deepEqual(window(), [], page);
    on.home("live", { signed: true, program: "claude-code" });
    for (let turn = 0; turn < 12; turn++) await on.turns();
    assert.deepEqual([window(), on.asked("program.install").length], [["Set up Claude Code"], 1], page);
    // What the home says after that is of something else.
    on.home("live", { signed: true });
    for (let turn = 0; turn < 12; turn++) await on.turns();
    assert.equal(on.asked("program.install").length, 1, page);
  }
});

/** What on the page has the keyboard. */
const focusedIn = () => document.activeElement?.tagName.toLowerCase();

test("a press on a notice of the host's leads to its thread: as the workspace opens, at once where it is open, and as its person is let in again", async () => {
  const other = THREAD.replace("8798", "8799");
  const open = (on: Awaited<ReturnType<typeof opened>>) => on.reading().findLast(({ stream }) => stream === "thread.events")?.args.thread;
  const first = await opened(1200, {}, undefined, undefined, { page: "thread", thread: other });
  assert.deepEqual([first.heading(), open(first)], ["Move the blog", other]);
  assert.notEqual(focusedIn(), "textarea", "they only came back");
  // The host holds which page that is, as of any that its person goes to.
  assert.equal(first.posted.findLast(({ t }) => t === "page")?.page, "thread");

  const on = await opened(1200, {}, undefined, undefined, { page: "settings.usage" });
  on.home("live", { page: "thread", thread: other });
  await on.turns();
  assert.deepEqual([on.heading(), open(on)], ["Move the blog", other]);
  // There already, it stays as it is, with what is written in it.
  const [shown, reads] = [on.body.classed("page")[0]?.children[0], on.reading().length];
  assert.notEqual(focusedIn(), "textarea");
  on.home("live", { page: "thread", thread: other });
  await on.turns();
  assert.deepEqual([on.body.classed("page")[0]?.children[0] === shown, on.reading().length], [true, reads]);
  // Whoever comes by a notice comes to answer: at once, also where they are already, and as the workspace opens.
  on.home("live", { page: "thread", thread: other, led: true });
  await on.turns();
  assert.equal(focusedIn(), "textarea");
  // What is no text leads nowhere.
  on.home("live", { page: "thread", thread: 7 });
  // Nor does a later word of a page alone, or a thread of none.
  on.home("live", { page: "files" });
  on.home("live", { thread: THREAD });
  await on.turns();
  assert.equal(on.heading(), "Move the blog");

  const led = await opened(1200, {}, undefined, undefined, { page: "thread", thread: other, led: true });
  assert.deepEqual([led.heading(), focusedIn()], ["Move the blog", "textarea"]);

  const out = await opened(1200);
  out.home("signed_out");
  out.home("signed_out", { page: "thread", thread: other, led: true });
  out.home("live", { epoch: 2 });
  await out.turns();
  assert.deepEqual([out.heading(), open(out), focusedIn()], ["Move the blog", other, "textarea"]);
});

/** What `on` asked the home for, from its `from`-th message on, each once. */
const asks = (on: Awaited<ReturnType<typeof opened>>, from = 0) => new Set(on.posted.slice(from).flatMap(({ t, op, args }) => (t === "op" && !["athanor.get", "shared_thread.everyone"].includes(op) ? [`${op} ${Object.keys(args).join()}`] : [])));
const LOST = "This page may be out of date. Open it again to see it as it is now.";

test("once the home is back that was out of reach, or began again, every page reads anew all it had read, and where something was typed or pressed it keeps that and reads its lists", async () => {
  const pages = ["entries", "automation", "files", "settings.appearance", "settings.credentials", "settings.shares", "settings.chats", "settings.devices", "settings.aqua", "settings.programs", "settings.servers", "settings.registries", "settings.usage", "settings.people", "settings.home"];
  /** Those that show more of the home than they list, and say so where they are not read anew whole. */
  const shows = ["settings.appearance", "settings.registries", "settings.usage", "settings.home"];
  for (const page of pages) {
    for (const activation of ["act_1", "act_2"]) {
      const on = await opened(1200, {}, undefined, undefined, { page });
      const [heading, first, from] = [on.heading(), asks(on), on.posted.length];
      on.home("lost");
      await on.turns();
      on.home("live", { activation });
      await on.turns();
      const again = asks(on, from);
      // The threads are the strip's to read. What a page keeps for as long as it is open, as the look, is read by whoever keeps it.
      const missing = [...first].filter((one) => !again.has(one) && !/^(thread|shared_thread|canvas)\./.test(one));
      assert.deepEqual([on.heading(), missing], [heading, []], `${page} ${activation}`);
    }
    const used = await opened(1200, {}, undefined, undefined, { page });
    const shown = used.body.classed("page")[0]?.children[0] as Page;
    shown.dispatch("change");
    const from = used.posted.length;
    used.home("lost");
    await used.turns();
    used.home("live");
    await used.turns();
    assert.equal(used.body.classed("page")[0]?.children[0], shown, `${page} stays`);
    assert.equal(used.body.textContent.includes(LOST), shows.includes(page), page);
    if (!shows.includes(page)) assert.ok(asks(used, from).size > 0, page);
  }
});

test("a token that was made and whose answer was lost with the connection is on the page its person is sent to", async () => {
  let channels: Json[] = [];
  const on = await opened(1200, { "channel.list": () => ({ channels: { channels, more: false } }) }, undefined, undefined, { page: "settings.chats" });
  assert.equal(on.body.textContent.includes("my script"), false);
  channels = [{ channel: `chn_${THREAD.slice(4)}`, label: "my script", platform: "external", state: "active", last: 1 }];
  on.home("lost");
  await on.turns();
  on.home("live");
  await on.turns();
  assert.ok(on.body.textContent.includes("my script"));
});

test("what is put in Files from a thread is put there once, however often that page is read anew", async () => {
  const large = { name: "large.jpg", media: "image/jpeg", size: 344_065, bytes: new ArrayBuffer(344_065) };
  const on = await opened(1200, { "file.list": { files: { files: [] } }, "file.write": { written: { revision: 1 } }, pick: { picked: [large] } });
  await on.press("Attach files");
  await on.press("Put it in Files");
  await on.turns();
  const written = () => on.posted.filter(({ op }) => op === "file.write").length;
  assert.deepEqual([on.heading(), written()], ["Files", 2], "in two pieces");
  on.home("lost");
  await on.turns();
  on.home("live");
  await on.turns();
  assert.deepEqual([on.heading(), written()], ["Files", 2]);
});

test("a page that is read anew keeps its person where they had scrolled to, and where the keyboard is it is not made anew", async () => {
  const on = await opened(1200, {}, undefined, undefined, { page: "settings.credentials" });
  const main = on.body.classed("page")[0] as Page;
  const back = async () => {
    on.home("lost");
    await on.turns();
    on.home("live");
    await on.turns();
  };
  const first = main.children[0];
  main.scrollTop = 340;
  await back();
  assert.deepEqual([main.children[0] === first, main.scrollTop], [false, 340]);
  const second = main.children[0];
  main.button("Add a credential").focus();
  await back();
  assert.equal(main.children[0], second);
});

test("the first of a list is there as soon as it was signed for, though the button that it was begun by has the keyboard, which is on the page then", async () => {
  let entries: Json[] = [];
  const on = await opened(1200, { "vault.list": () => ({ entries: { entries, more: false } }) }, undefined, undefined, { page: "settings.credentials" });
  const button = on.body.classed("nothing-yet")[0]?.button("Add a credential") as Page;
  button.focus();
  button.click();
  await on.turns();
  entries = [{ entry: `ent_${THREAD.slice(4)}`, name: "cyfr.run key", kind: "registry", state: "live", hosts: ["registry.example"] }];
  on.home("live", { signed: true });
  await on.turns();
  assert.deepEqual([on.body.classed("nothing-yet").length, on.body.textContent.includes("cyfr.run key")], [0, true]);
  assert.equal((document.activeElement as unknown as Page) === on.body.classed("page")[0], true, "the keyboard is on the page");
});

test("the page a person is on is read anew once what they signed for was answered, and nothing they typed there meanwhile is lost for it", async (t) => {
  const read = reading(t);
  let entries: Json[] = [];
  const on = await opened(1200, { "vault.list": () => ({ entries: { entries, more: false } }) }, undefined, undefined, { page: "settings.credentials" });
  assert.ok(on.body.textContent.includes("No credentials yet"));
  entries = [{ entry: `ent_${THREAD.slice(4)}`, name: "cyfr.run key", kind: "registry", state: "live", hosts: ["registry.example"] }];
  on.home("live", { signed: true });
  await on.turns();
  assert.deepEqual([on.heading(), on.body.textContent.includes("No credentials yet"), on.body.textContent.includes("cyfr.run key")], ["Credentials", false, true]);
  // Where something is typed the page stays, and what it lists is read anew where it stands.
  const types = async (label: string, field: number) => {
    await on.press(label);
    const typed = on.body.classed("page")[0]?.tagged("input")[field] as Page;
    typed.value = "my-draft";
    typed.dispatch("input");
    return typed;
  };
  const signs = async () => {
    on.home("live", { signed: true });
    await on.turns();
  };
  const listed = () => on.asked("webhook.list").length;
  const draft = await types("Automation", 0);
  const before = listed();
  await signs();
  assert.deepEqual([draft.isConnected, draft.value, listed()], [true, "my-draft", before + 1]);
  // A page that is no list and holds what was typed says that it is as before.
  const BEFORE = "This page may be out of date. Open it again to see it as it is now.";
  assert.equal(on.body.textContent.includes(BEFORE), false);
  // Leaving a page on which something is filled in is said at the first press, and done at the second.
  const ASKS = "New schedule is filled in and not sent. Press again to discard it.";
  const asked = () => on.body.classed("trouble").some((line) => line.textContent === ASKS);
  await on.press("Settings");
  assert.deepEqual([on.heading(), draft.isConnected, asked()], ["Automation", true, true]);
  // A double click is one press: the second counts once what was asked could be read.
  await on.press("Settings");
  assert.deepEqual([on.heading(), draft.isConnected, asked()], ["Automation", true, true]);
  // Whoever types on leaves no more: nothing is asked, and the next press is a first one.
  draft.dispatch("input");
  assert.equal(asked(), false);
  read();
  await on.press("Settings");
  assert.deepEqual([on.heading(), asked()], ["Automation", true]);
  // So is one of another way.
  read();
  await on.press("Files");
  assert.deepEqual([on.heading(), asked()], ["Automation", true]);
  read();
  await on.press("Settings");
  assert.deepEqual([on.heading(), asked()], ["Automation", true]);
  read();
  await on.press("Settings");
  assert.deepEqual([draft.isConnected, asked()], [false, false]);
  const kept = await types("Registries", 0);
  await signs();
  assert.deepEqual([kept.isConnected, kept.value, on.body.textContent.includes(BEFORE)], [true, "my-draft", true]);
  await on.press("Threads");
  const thread = on.body.classed("page")[0]?.children[0];
  on.home("live", { signed: true });
  await on.turns();
  assert.equal(on.body.classed("page")[0]?.children[0], thread);
});

test("a call that is handed back takes its person to the page of its form, which says so at its top and fills nothing in by itself, until it is let go, and what is no call is handed to nobody", async () => {
  const server = { op: "toolserver.create", args: { server: "search", at: { url: { url: "https://mcp.example/mcp" } } }, why: "You have a server called that already." };
  const said = (body: Page) => body.classed("page")[0]?.classed("handed").find((made) => !made.hidden)?.textContent;
  const SAID = "Your change to search wasn’t made: You have a server called that already.Open it againDiscard";
  const typed = (body: Page) => body.classed("page")[0]?.tagged("input").map(({ value }) => value) ?? [];
  // With the first word of the home, as an application that was loaded anew is told it: it opens there.
  const first = await opened(1200, {}, undefined, server);
  assert.deepEqual([first.heading(), said(first.body), typed(first.body).some((value) => value === server.args.at.url.url)], ["Tool servers", SAID, false]);
  // Later, while its person is elsewhere: they are taken there.
  const later = await opened();
  assert.equal(later.heading(), "Today");
  later.home("live", { refused: server });
  await later.turns();
  assert.deepEqual([later.heading(), said(later.body), typed(later.body).includes("search")], ["Tool servers", SAID, false]);
  // It is kept while nobody took it up: the page opened again says it still, and the home's next word changes nothing of it.
  later.home("live");
  await later.press("Automation");
  await later.press("Settings");
  await later.press("Tool servers");
  assert.equal(said(later.body), SAID);
  // Let go, it is gone for good.
  await later.press("Discard", later.body.classed("page")[0] as Page);
  await later.press("Automation");
  await later.press("Settings");
  await later.press("Tool servers");
  assert.deepEqual([later.heading(), said(later.body)], ["Tool servers", undefined]);
  // What names no call, or one no form here sends, takes nobody anywhere.
  for (const none of [{ op: "toolserver.create" }, { args: {} }, "toolserver.create", { op: 7, args: {} }, { op: "message.send", args: { body: "Hello" } }]) {
    const stays = await opened(1200, {}, undefined, none as Json);
    assert.equal(stays.heading(), "Today", JSON.stringify(none));
  }
});

test("a call that was handed back and that nobody took up goes with its session: the next one's page opens as it ever does", async () => {
  const server = { op: "toolserver.create", args: { server: "search", at: { url: { url: "https://mcp.example/mcp" } } } };
  // The home does not say who is there, so nothing is shown and nobody takes up what was handed back.
  let isKnown = false;
  const stays = await opened(1200, { "athanor.get": (args: Json) => (isKnown ? reads("athanor.get", args) : undefined) }, undefined, server);
  assert.equal(stays.heading(), undefined);
  // Asked again in the same session, it is still there for its page.
  isKnown = true;
  await stays.press("Try again", stays.body.classed("page")[0] as Page);
  assert.deepEqual([stays.heading(), stays.body.classed("handed").filter((made) => !made.hidden).length], ["Tool servers", 1]);
  // Another session begins before anybody is known: what was handed back in the last is let go of, and so is where it led.
  isKnown = false;
  const next = await opened(1200, { "athanor.get": (args: Json) => (isKnown ? reads("athanor.get", args) : undefined) }, undefined, server);
  isKnown = true;
  next.home("live", { epoch: 2 });
  await next.turns();
  assert.deepEqual([next.heading(), next.body.classed("handed").filter((made) => !made.hidden).length], ["Today", 0]);
});

test("what leads elsewhere while something stands filled in leaves the page open and offers the way: nobody pressed one, so nobody is asked, and nothing leaves by itself", async (t) => {
  const read = reading(t);
  const other = THREAD.replace("8798", "8799");
  const on = await opened(1200, {}, undefined, undefined, { page: "automation" });
  const typed = on.body.classed("page")[0]?.tagged("input")[0] as Page;
  typed.value = "my-draft";
  typed.dispatch("input");
  const lines = (called: string) => on.body.classed(called).map((line) => line.textContent).filter((text) => text !== "");
  // A notice of a thread leads there: the page stays, with the way there and no question.
  on.home("live", { page: "thread", thread: other, led: true });
  await on.turns();
  assert.deepEqual([on.heading(), typed.isConnected, lines("led"), lines("trouble")], ["Automation", true, ["New schedule is filled in and not sent. Open the thread"], []]);
  // The list of threads that comes then leads nowhere either.
  on.home("live", { signed: true });
  await on.turns();
  assert.deepEqual([on.heading(), typed.isConnected], ["Automation", true]);
  // Pressing the way is what asks, and a second press, once that could be read, leaves.
  await on.press("Open the thread");
  assert.deepEqual([on.heading(), lines("trouble")], ["Automation", ["New schedule is filled in and not sent. Press again to discard it."]]);
  await on.press("Open the thread");
  assert.equal(on.heading(), "Automation", "a double click");
  read();
  await on.press("Open the thread");
  assert.deepEqual([on.heading(), typed.isConnected, lines("led"), lines("trouble")], ["Move the blog", false, [], []]);
});

test("an entry that is there already is offered once, in the form that was sent for it: the line over the page says why the page stays, with no second key", async () => {
  const on = await opened(1200, { "entry.search": { entries: { more: false, entries: [] } }, "entry.inspect": (args: Json) => ({ entry: { entry: args.entry, versions: [], source: { revision: 1, more: false, files: [] } } }) }, undefined, undefined, { page: "entries" });
  const form = on.body.classed("page")[0]?.tagged("details").find((made) => made.tagged("summary")[0]?.textContent === "Write your own") as Page;
  form.open = true;
  const name = form.tagged("input")[0] as Page;
  name.value = "mine";
  name.dispatch("input");
  await on.press("Write your own", form);
  for (let turn = 0; turn < 3; turn++) await on.turns();
  assert.deepEqual([on.heading(), on.body.classed("led").map((line) => [line.textContent, line.tagged("button").length])], ["Entries", [["Write your own is filled in and not sent.", 0]]]);
  assert.deepEqual(form.tagged("button").map(({ textContent }) => textContent).filter((label) => /^Open/.test(label)), ["Open it"]);
});

test("a call that is handed back while its page is open is said there in place: what its person typed in another form of the page stays, and so does whoever typed on another page", async (t) => {
  const read = reading(t);
  const back = { op: "webhook.create", args: { title: "Pushes", signed_with: "ent_1", sent: { header: "x-sig", delivery: "x-id" }, starts: { thread: { thread: THREAD, note: "Look at it" } } }, why: "This CYFR is busy." };
  const line = (body: Page) => body.classed("page")[0]?.classed("handed").find((made) => !made.hidden)?.textContent;
  const SAID = "Your change to Pushes wasn’t made: This CYFR is busy.Open it againDiscard";
  const types = (body: Page): Page => {
    const typed = body.classed("page")[0]?.tagged("details").find((made) => made.tagged("summary")[0]?.textContent === "New feed")?.tagged("input")[0] as Page;
    typed.value = "my-draft";
    typed.dispatch("input");
    return typed;
  };
  const on = await opened();
  await on.press("Automation");
  const typed = types(on.body);
  on.home("live", { refused: back });
  await on.turns();
  assert.deepEqual([line(on.body), typed.isConnected, typed.value], [SAID, true, "my-draft"]);
  // A newer one takes the line of the one before, in place too.
  on.home("live", { refused: { ...back, args: { ...back.args, title: "Builds" } } });
  await on.turns();
  assert.deepEqual([line(on.body), typed.isConnected], [SAID.replace("Pushes", "Builds"), true]);

  // On another page: whoever typed there stays there, and is told where it is kept.
  const server = { op: "toolserver.create", args: { server: "search", at: { url: { url: "https://mcp.example/mcp" } } }, why: "This CYFR is busy." };
  on.home("live", { refused: server });
  await on.turns();
  assert.deepEqual([on.heading(), typed.isConnected, line(on.body)], ["Automation", true, undefined]);
  assert.ok(on.body.textContent.includes("Your change wasn’t made. It is kept at the top of Settings → Tool servers."));
  await on.press("Settings");
  read();
  await on.press("Settings");
  await on.press("Tool servers");
  assert.deepEqual([line(on.body), on.body.textContent.includes("It is kept at the top of")], [SAID.replace("Pushes", "search"), false]);
});

test("a call that was handed back stays over a lost connection and a home that began again in the same session, on its page and off it, and goes with the session wherever it is said", async () => {
  const server = { op: "toolserver.create", args: { server: "search", at: { url: { url: "https://mcp.example/mcp" } } }, why: "This CYFR is busy." };
  const line = (body: Page) => body.classed("page")[0]?.classed("handed").find((made) => !made.hidden)?.textContent;
  const SAID = "Your change to search wasn’t made: This CYFR is busy.Open it againDiscard";
  const on = await opened(1200, {}, undefined, server);
  const again = async (activation: string, epoch = 1) => {
    on.home("lost");
    await on.turns();
    on.home("live", { activation, epoch });
    await on.turns();
  };
  await again("act_1");
  await again("act_2");
  assert.equal(line(on.body), SAID);
  await on.press("Automation");
  await again("act_3");
  await on.press("Settings");
  await on.press("Tool servers");
  assert.equal(line(on.body), SAID);
  // Another session begins: it is gone from the page that says it, and from there on.
  await again("act_3", 2);
  assert.deepEqual([on.heading(), line(on.body)], ["Tool servers", undefined]);
  await on.press("Automation");
  await on.press("Settings");
  await on.press("Tool servers");
  assert.equal(line(on.body), undefined);

  // The same where the home begins again before it said who is there.
  let isKnown = false;
  const early = await opened(1200, { "athanor.get": (args: Json) => (isKnown ? reads("athanor.get", args) : undefined) }, undefined, server);
  isKnown = true;
  early.home("live", { activation: "act_2" });
  await early.turns();
  assert.deepEqual([early.heading(), line(early.body)], ["Tool servers", SAID]);
});

test("it opens on today's thread, which it finds in the list and reads from the start of what is held", async () => {
  const { body, heading, reading, posted, asked } = await opened();
  assert.equal(heading(), "Today");
  // That the lists changed is heard of first. The thread is read, and its canvas with it: who is on it at once, and what changes on it once its first page is in.
  assert.deepEqual(reading().map(({ stream, args }) => [stream, args]), [["thread.changes", {}], ["thread.events", { thread: THREAD }], ["tiles.changes", { thread: THREAD }], ["canvas.presence", { thread: THREAD }], ["canvas.changes", { thread: THREAD }]]);
  assert.deepEqual(asked("canvas.read"), [{ thread: THREAD }]);
  assert.equal(posted.find(({ stream }) => stream === "thread.events")?.cursor, undefined);
  const list = body.classed("threads")[0] as Page;
  assert.deepEqual(list.classed("thread-link").slice(0, 3).map(({ textContent }) => textContent), ["Today", "Move the blog", "Words (Ada)"]);
  // One athanor and no roles: there is nothing to switch and nobody above another.
  assert.ok(list.tagged("h2").some(({ textContent }) => textContent === "Your threads"));
  assert.doesNotMatch(body.textContent, /switch|workspace|role|owner|member/i);
});

test("nothing is drawn as anybody's until the home says who its person is: that it did not is shown, and it is asked again once in reach or when the person asks", async () => {
  const answers: Record<string, unknown> = { "athanor.get": undefined };
  const { body, heading, home, asked, turns, press } = await opened(1200, answers);
  const main = body.classed("page")[0] as Page;
  const inert = () => (body.classed("strip")[0] as Page).children.map((part) => (part as Page).inert);
  assert.equal(heading(), undefined);
  assert.equal(main.classed("trouble")[0]?.textContent, "No athanor.get.");
  // Nothing in the strip is pressed for nobody: no thread is begun, and none read.
  assert.deepEqual(inert(), [false, true, true, true, true]);
  assert.deepEqual([asked("athanor.get").length, asked("thread.list"), asked("shared_thread.list")], [1, [], []]);
  home("lost");
  home("live");
  await turns();
  assert.deepEqual([asked("athanor.get").length, heading()], [2, undefined]);
  delete answers["athanor.get"];
  await press("Try again", main);
  assert.deepEqual([asked("athanor.get").length, heading(), inert().includes(true)], [3, "Today", false]);
  assert.doesNotMatch(main.textContent, /No athanor\.get|didn’t say who you are/);
});

test("the workspace opens once, when it is known who is there: names that come after change no page and lose nothing typed", async () => {
  let comes!: (roster: Json) => void;
  const roster = new Promise<Json>((resolve) => (comes = resolve));
  const { body, press, heading, turns } = await opened(1200, { "shared_thread.everyone": roster });
  assert.equal(heading(), "Today");
  await press("Move the blog");
  const typed = body.tagged("textarea")[0] as Page;
  typed.value = "half a thought";
  comes({ everyone: { people: [{ person: "usr_01a09fee-045b-770b-b745-a62792bb8790", name: "bob" }], more: false } });
  await turns();
  assert.deepEqual([heading(), body.tagged("textarea")[0], typed.value], ["Move the blog", typed, "half a thought"]);
});

test("each page is a press away, and what one read is read no more once another is shown", async () => {
  const { body, heading, press, posted } = await opened();
  for (const [label, title] of [["Entries", "Entries"], ["Automation", "Automation"], ["Files", "Files"], ["Settings", "Credentials"], ["Threads", "Today"], ["Move the blog", "Move the blog"]] as const) {
    await press(label);
    assert.equal(heading(), title);
  }
  // The host hears which page it is, and in which thread: today's has no name of its own.
  const pages = posted.filter(({ t }) => t === "page").map(({ page, thread }) => thread ?? page);
  assert.deepEqual(pages, ["thread", "entries", "automation", "files", "settings.credentials", "thread", THREAD.replace("8798", "8799")]);
  const current = body.tagged("button").filter((made) => made.getAttribute("aria-current") === "page").map(({ textContent }) => textContent);
  // The strip has the threads over the pages.
  assert.deepEqual(current, ["Move the blog", "Threads"]);
  // Only the current thread and its canvas still have open readings, and whether the lists changed.
  const open = new Map(posted.filter(({ t }) => t === "sub").map(({ id, stream, args }) => [id, [stream, args.thread]]));
  for (const { id } of posted.filter(({ t }) => t === "unsub")) open.delete(id);
  const shown = THREAD.replace("8798", "8799");
  assert.deepEqual([...open.values()].sort(), [["canvas.changes", shown], ["canvas.presence", shown], ["thread.changes", undefined], ["thread.events", shown], ["tiles.changes", shown]]);
});

test("whoever has said nothing here yet is welcomed, a guest to which CYFR and by who is there, and told what their Aqua lacks and the first thing to do, whatever else is there", async () => {
  const none = { threads: { threads: [] } };
  const me = (administrator: boolean) => ({ athanor: { ...reads("athanor.get", {})?.athanor, administrator } });
  const github = { entry: fixtureId("ent", 1), name: "GitHub", kind: "api_key", state: "live", hosts: ["api.github.com"], default: true, disclosable: false };
  const openai = { "entry.inspect": { entry: { entry: "r:local.openai", active: "2.1.0", versions: [], described: { version: "2.1.0", digest: "", manifest: { needs: { api_key: { hosts: ["{base_url}"] } }, defaults: { base_url: "https://api.openai.com" } } } } } };
  // One that was lent and goes elsewhere is said, to whoever reads it: they have one, and are not told to get one shared.
  const LENT = "There is no key for api.openai.com, the address of the model. “GitHub”, which @bob shares with you, is for api.github.com. Choose a model at that address under Your Aqua, or get a key for api.openai.com.";
  for (const runs of [true, false]) {
    // Nobody of their crew is their Aqua yet, or one is who uses a model.
    for (const isMade of [false, true]) {
      // A key of their own for something else is none for a model.
      for (const [entries, offered] of [[[], []], [[github], []], [[], [{ share: fixtureId("shr", 1), name: github.name, kind: github.kind, hosts: github.hosts, owner: OTHER_PERSON }]]]) {
        const at = await opened(1200, { "thread.list": none, "athanor.get": me(runs), "vault.list": { entries: { entries, more: false } }, "share.list": { shares: { yours: [], offered, more: false } }, "message.send": { sent: { message: "m1", seq: 1, thread: THREAD } }, ...crewOf(isMade ? OPENAI : undefined), ...openai });
        const isLent = offered !== undefined && offered.length > 0;
        const lent = isMade && isLent;
        const blank = () => at.body.classed("message-empty")[0] as Page;
        const told = blank().classed("first")[0] as Page;
        const its = runs ? told : (told.classed("its-aqua")[0] as Page);
        assert.deepEqual([blank().hidden, told.tagged("h2")[0]?.textContent, its.tagged("p").filter((made) => !made.classList.contains("trouble")).map(({ textContent }) => textContent)], [false, "Welcome, @me.", [
          runs ? "A secure alchemy lab for your circle — human and agent" : "Today is your thread with your Aqua, a new one each day.",
          lent
            ? `${LENT} Then write below.`
            : isMade
              ? "Your Aqua can’t reply yet. It has no key for api.openai.com."
              // While nobody is their Aqua, one that is lent is set up under Your Aqua if it is for a model: nobody is told to get one.
              : isLent
                ? "@bob shares a key with you. If it’s for a model, set it up under Your Aqua."
              // Said by who reads it: whoever runs it adds a key, and anybody else is told who can share one.
              : runs
                ? "Connect a program or an API key so your Aqua can reply. OpenCode is free and needs no account."
                : "Your Aqua needs a program or an API key to reply. You can use OpenCode for free with no account, or an administrator can share a key with you.",
        ]]);
        // Whoever came to it is told first who else is there.
        assert.deepEqual(told.tagged("button").filter(({ hidden }) => !hidden).map(({ textContent }) => textContent), [...(runs ? [] : ["Message"]), "Set up your Aqua"]);
        assert.deepEqual(told.classed("people-here").flatMap((list) => list.children.map((row) => (row as Page).textContent)), runs ? [] : ["@bobMessage"]);
        // The thread says of itself that it shows what its person does first.
        const thread = at.body.classed("thread")[0] as Page;
        assert.equal(thread.hasAttribute("data-first"), true);
        // Once something was said none of it is there: whether a key fits is said by what comes of that.
        composer(at).type("hello");
        await at.press("Send");
        assert.deepEqual([blank().hidden, thread.hasAttribute("data-first")], [true, false]);
        const stream = at.reading().findLast(({ stream }) => stream === "thread.events");
        at.says({ t: "ev", id: stream?.id, seq: "2", data: { turn: { id: "t1", state: "failed", why: "key_missing", ...(isMade && { by: TOM }) } } });
        await settle();
        const turn = at.body.classed("turn")[0] as Page;
        const way = lent ? "Open Your Aqua" : "Set up your Aqua";
        // Nothing failed where no key is there yet: what they wrote is kept, and who gives their Aqua a key is said, and where. Whoever would have answered is called as the home calls them.
        const kept = `Your message is in the thread. ${isMade ? "Tom Hagen" : "Your Aqua"} doesn’t have a key for this model.`;
        assert.equal(turn.textContent.replace(way, ""), lent
          ? `Tom Hagen couldn’t answer. ${LENT} Then ask again.`
          : runs
            ? `${kept} Connect a program or a key, then ask again.`
            : `${kept} Connect a program or a key of your own, or ask someone with a key for this model to share access in Settings → Shares. Then ask again.`);
        assert.ok(turn.button(way));
      }
    }
  }
});

test("whoever has said nothing here yet writes to one who is there by a press, is told of more than are named, and of nobody where nobody is", async () => {
  const person = (nth: number) => ({ person: fixtureId("usr", nth), name: `p${nth}` });
  const everyone = (count: number) => ({ everyone: { people: Array.from({ length: count }, (_, nth) => person(nth + 1)), more: false } });
  const thread = fixtureId("sth", 1);
  const first = async (count: number, more: Record<string, unknown> = {}) => {
    const at = await opened(1200, { "thread.list": { threads: { threads: [] } }, "athanor.get": { athanor: { ...reads("athanor.get", {})?.athanor, administrator: false } }, "shared_thread.everyone": everyone(count), ...more });
    return { at, here: at.body.classed("here")[0] as Page };
  };
  const many = await first(7, { "shared_thread.pair": { paired: { thread } } });
  assert.deepEqual([many.here.classed("people-here")[0]?.children.map((row) => (row as Page).textContent), many.here.classed("quiet")[0]?.textContent], [["@p1Message", "@p2Message", "@p3Message", "@p4Message", "@p5Message"], "And 2 more, under “New thread”."]);
  assert.equal(many.here.button("Message").getAttribute("aria-label"), "Message @p1");
  many.here.button("Message").click();
  await settle();
  assert.deepEqual([many.at.asked("shared_thread.pair"), many.at.heading()], [[{ person: person(1).person }], "@p1"]);
  // One that is not opened says so, and its person is where they were.
  const not = await first(1, { "shared_thread.pair": undefined });
  not.here.button("Message").click();
  await settle();
  assert.deepEqual([not.at.heading(), not.here.classed("trouble")[0]?.textContent], ["Today", "No shared_thread.pair."]);
  assert.equal((await first(0)).here.hidden, true);
});

test("a guest is told who invited them, and asks them for a key with words they send themselves", async () => {
  const [bob, eve] = [fixtureId("usr", 1), fixtureId("usr", 2)];
  const thread = fixtureId("sth", 1);
  const first = async (invited_by: string | undefined, names: [string, string], more: Record<string, unknown> = {}, name?: string) => {
    const at = await opened(1200, {
      "thread.list": { threads: { threads: [] } },
      "athanor.get": { athanor: { ...reads("athanor.get", {})?.athanor, administrator: false, ...(invited_by !== undefined && { invited_by }) } },
      "shared_thread.everyone": { everyone: { people: [bob, eve].map((person, nth) => ({ person, name: names[nth] })), more: false } },
      "shared_thread.pair": { paired: { thread } },
      "shared_thread.list": { threads: { threads: [{ thread, kind: "pair", others: [bob], seated: 2, archived: false, aqua_listens: false }], more: false } },
      "vault.list": { entries: { entries: [], more: false } },
      "share.list": { shares: { yours: [], offered: [], more: false } },
      // Nobody of their crew is their Aqua yet.
      ...crewOf(),
      "entry.inspect": { entry: { entry: "r:local.openai", active: "2.1.0", versions: [], described: { version: "2.1.0", digest: "", manifest: { needs: { api_key: { hosts: ["api.openai.com"] } } } } } },
      ...more,
    }, undefined, undefined, { name });
    const told = at.body.classed("first")[0] as Page;
    return { at, told, welcome: () => told.tagged("header")[0]?.tagged("p").filter(({ hidden }) => !hidden).map(({ textContent }) => textContent), acts: () => told.classed("its-aqua")[0]?.tagged("button").filter(({ hidden }) => !hidden).map(({ textContent }) => textContent) };
  };
  /** What is said of their Aqua. */
  const says = ({ told }: Awaited<ReturnType<typeof first>>) => (told.classed("its-aqua")[0] as Page).tagged("p")[1]?.textContent;
  const by = await first(bob, ["bob", "eve"]);
  assert.deepEqual([by.welcome(), by.acts()], [["This is Home. @bob invited you."], ["Ask @bob for one", "Set up your Aqua"]]);
  assert.match(by.told.textContent, /needs a program or an API key to reply\. Use OpenCode for free with no account, or ask @bob for a key\./);
  await by.at.press("Ask @bob for one");
  await settle();
  assert.deepEqual([by.at.asked("shared_thread.pair"), by.at.heading(), (by.at.body.tagged("textarea")[0] as Page).value, by.at.asked("message.send")], [[{ person: bob }], "@bob", "Could you share an API key for my Aqua with me?", []]);
  // Nobody is named where the home names nobody, and where they are here no more.
  for (const named of [undefined, fixtureId("usr", 3)]) {
    const not = await first(named, ["bob", "eve"]);
    assert.deepEqual([not.welcome(), not.acts()], [["This is Home."], ["Set up your Aqua"]], `${named}`);
    assert.match(not.told.textContent, /You can use OpenCode for free with no account, or an administrator can share a key with you\./);
  }
  // One that is reached by a private link is called by nothing but that it is a CYFR, which says nothing of where one is.
  assert.deepEqual((await first(bob, ["bob", "eve"], {}, "CYFR")).welcome(), ["@bob invited you."]);
  assert.deepEqual((await first(undefined, ["bob", "eve"], {}, "CYFR")).welcome(), []);
  // One whose Aqua has a key is told how that stands, and to ask nobody.
  const studio = { entries: { entries: [{ entry: fixtureId("ent", 1), name: "Studio", kind: "api_key", state: "live", hosts: ["api.openai.com"], default: true, disclosable: false }], more: false } };
  const keyed = await first(bob, ["bob", "eve"], { "vault.list": studio, ...crewOf(OPENAI) });
  assert.deepEqual([keyed.welcome(), keyed.acts(), says(keyed)], [["This is Home. @bob invited you."], ["Open Your Aqua"], "Your Aqua is ready. Write below."]);
  // A key of their own answers nothing while nobody is their Aqua: one press has it used, and nobody is asked for one.
  const unused = await first(bob, ["bob", "eve"], { "vault.list": studio });
  assert.deepEqual([unused.acts(), says(unused)], [["Use your key", "Set up your Aqua"], "You have a key for OpenAI. Use it, and your Aqua can reply."]);
  // Where it cannot be read, that is said, and nobody is sent to ask for a key they may have.
  const not = await first(bob, ["bob", "eve"], { "vault.list": undefined, ...crewOf(OPENAI) });
  assert.deepEqual([not.acts(), says(not)], [["Open Your Aqua"], "How your Aqua is set up couldn’t be read."]);
});

test("whoever was given a key that goes to a service has their Aqua use it in one press, which adds the first of their crew, and is sent to ask nobody", async () => {
  const bob = fixtureId("usr", 1);
  const shared = (hosts: string[]) => ({ shares: { yours: [], offered: [{ share: fixtureId("shr", 1), name: "Studio", kind: "api_key", hosts, owner: bob }], more: false } });
  const first = async (hosts: string[]) => {
    const at = await opened(1200, {
      "thread.list": { threads: { threads: [] } },
      "athanor.get": { athanor: { ...reads("athanor.get", {})?.athanor, administrator: false, invited_by: bob } },
      "shared_thread.everyone": { everyone: { people: [{ person: bob, name: "bob" }], more: false } },
      "vault.list": { entries: { entries: [], more: false } },
      "share.list": shared(hosts),
      ...crewOf(),
      "entry.inspect": { entry: { entry: "r:local.openai", active: "2.1.0", versions: [], described: { version: "2.1.0", digest: "", manifest: { needs: { api_key: { hosts: ["api.openai.com"] } } } } } },
    });
    const its = (at.body.classed("first")[0] as Page).classed("its-aqua")[0] as Page;
    return { at, says: () => its.tagged("p")[1]?.textContent, acts: () => its.tagged("button").filter(({ hidden }) => !hidden).map(({ textContent }) => textContent) };
  };
  const { at, says, acts } = await first(["*.openai.com"]);
  assert.deepEqual([says(), acts()], ["@bob shares a key for OpenAI with you. Use it, and your Aqua can reply.", ["Use the key shared with you", "Set up your Aqua"]]);
  await at.press("Use the key shared with you");
  await at.turns();
  assert.deepEqual(at.asked("crew.set"), [{ name: "openai", title: "OpenAI", seen: 0, text: "", brain: OPENAI }]);
  // They are the first of the crew, and so its Aqua: the home is asked to say so, since another screen may have added somebody first.
  assert.deepEqual([at.asked("crew.make_aqua"), says(), acts()], [[{ name: "openai" }], "Your Aqua is ready. Write below.", ["Open Your Aqua"]]);
  // The line they write into names who answers from that press on, with no page opened or loaded anew.
  assert.equal(at.body.classed("composer")[0]?.tagged("textarea")[0]?.getAttribute("placeholder"), "Say something to OpenAI");
  // A key that goes to no service is none that one press uses: they are told where one for a model is set up, and whoever shares one is asked for none.
  const elsewhere = await first(["models.studio.test"]);
  assert.deepEqual([elsewhere.says(), elsewhere.acts()], ["@bob shares a key with you. If it’s for a model, set it up under Your Aqua.", ["Set up your Aqua"]]);
});

test("with a program ready and nobody as their Aqua, Today says what is left to do, and leads to the second step with the keyboard in its form", async () => {
  const program = { program: "claude-code", command: "cyfr-claude-code claude", way: "brain", revision: 1, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: [], ended: [] };
  for (const runs of [true, false]) {
    const at = await opened(1200, {
      "thread.list": { threads: { threads: [] } },
      "athanor.get": { athanor: { ...reads("athanor.get", {})?.athanor, administrator: runs } },
      "vault.list": { entries: { entries: [], more: false } },
      "share.list": { shares: { yours: [], offered: [], more: false } },
      ...crewOf(),
      "program.list": { programs: { programs: [program] } },
      "program.status": { status: { program: "claude-code", revision: 1, installs: false, updates: true, is: "available", account: { is: "signed_in" } } },
      "program.models": { models: { program: "claude-code", revision: 1, models: [{ model: "opus", name: "Opus" }], default: "opus" } },
    });
    await at.turns();
    const first = at.body.classed("first")[0] as Page;
    const says = first.tagged("p").map(({ textContent }) => textContent).filter(Boolean);
    // Nothing is to be connected any more, and nobody is to be asked for a key: adding the first of the crew is what is left.
    assert.equal(says.at(-1), "Add your first crew member, and your Aqua can reply.", `${runs}`);
    assert.deepEqual(first.tagged("button").filter(({ hidden }) => !hidden).map(({ textContent }) => textContent).filter((key) => key !== "Message"), ["Set up your Aqua"], `${runs}`);
    await at.press("Set up your Aqua");
    await at.turns();
    await at.turns();
    const adds = at.body.tagged("details").find((fold) => fold.tagged("summary")[0]?.textContent === "Add a crew member") as Page;
    assert.deepEqual([at.heading(), adds.getAttribute("open") !== null || (adds as Page & { open?: boolean }).open === true, document.activeElement === (adds.tagged("input")[0] as unknown)], ["Your Aqua", true, true], `${runs}`);
  }
});

test("how an Aqua is set up is read again by itself where a read of it failed, sooner and a few times, and the page says what is so once it reads", async () => {
  page();
  // The home refuses the first reads, as one that is slow to begin may, and answers from then on.
  let refused = 3;
  const kernel = new FakeKernel({
    "athanor.get": reads("athanor.get", {}),
    "crew.list": () => (refused-- > 0 ? refusal("unavailable", "Not now.", "unavailable") : { crew: { aqua: { text: "You are Aqua.", tools: [], revision: 1, shipped: true }, members: [] } }),
    "vault.list": { entries: { entries: [], more: false } },
    "share.list": { shares: { yours: [], offered: [], more: false } },
    "program.list": { programs: { programs: [] } },
  });
  // What is to run in a while, by how long, and how much of it was called off.
  const waits: [ms: number, run: () => void][] = [];
  let calledOff = 0;
  const people = new People(kernel.as, (ms, run) => (waits.push([ms, run]), () => void calledOff++));
  await people.know();
  const made = first({ kernel: kernel.as, people, go() {}, called: "Home", writes: async () => undefined } as unknown as Ground);
  const says = () => (made.element as unknown as Page).tagged("p").map(({ textContent }) => textContent).filter(Boolean).at(-1);
  const turns = async () => {
    for (let turn = 0; turn < 12; turn++) await settle();
  };
  made.shown(true);
  await turns();
  const UNREAD = "How your Aqua is set up couldn’t be read.";
  assert.deepEqual([says(), waits.map(([ms]) => ms)], [UNREAD, [2_000]]);
  // Each pause is longer than the one before, and nothing else reads meanwhile.
  for (const ms of [10_000, 60_000]) {
    waits.at(-1)?.[1]();
    await turns();
    assert.deepEqual([says(), waits.at(-1)?.[0], kernel.asked("crew.list").length], [UNREAD, ms, waits.length]);
  }
  // It reads: the page says what is so, and nothing is to be read again.
  waits.at(-1)?.[1]();
  await turns();
  assert.deepEqual([says(), waits.length], ["Connect a program or an API key so your Aqua can reply. OpenCode is free and needs no account.", 3]);
  // A read that fails later is read again as soon as the first was.
  refused = 1;
  made.again();
  await turns();
  assert.deepEqual([says(), waits.at(-1)?.[0]], [UNREAD, 2_000]);
  // Nothing is read for a page that is shown no more: what was to come is called off.
  const before = [calledOff, kernel.asked("crew.list").length];
  made.shown(false);
  assert.equal(calledOff, (before[0] as number) + 1);
  waits.at(-1)?.[1]();
  await turns();
  assert.equal(kernel.asked("crew.list").length, before[1]);
});

test("a key that the home does not take for their Aqua says why, to whoever runs the CYFR as to a guest, and is there to press again", async () => {
  const key = { entry: fixtureId("ent", 1), name: "OpenAI", kind: "api_key", state: "live", hosts: ["api.openai.com"], default: true, disclosable: false };
  for (const runs of [true, false]) {
    const at = await opened(1200, {
      "thread.list": { threads: { threads: [] } },
      "athanor.get": { athanor: { ...reads("athanor.get", {})?.athanor, administrator: runs } },
      "vault.list": { entries: { entries: [key], more: false } },
      "share.list": { shares: { yours: [], offered: [], more: false } },
      ...crewOf(),
      "crew.set": () => ({ [REFUSED]: { class: "unavailable", reason: "busy", message: "Your crew can’t be changed right now. Try again in a moment.", stage: "handler" } }),
      "entry.inspect": { entry: { entry: "r:local.openai", active: "2.1.0", versions: [], described: { version: "2.1.0", digest: "", manifest: { needs: { api_key: { hosts: ["api.openai.com"] } } } } } },
    });
    const first = at.body.classed("first")[0] as Page;
    const acts = () => first.tagged("button").filter(({ hidden }) => !hidden).map(({ textContent, disabled }) => [textContent, disabled]);
    assert.deepEqual([first.classed("trouble").at(-1)?.textContent, acts().at(-2)], ["", ["Use your key", false]], `${runs}`);
    await at.press("Use your key");
    await at.turns();
    // What the home said stands under the keys, and the press is theirs again.
    assert.deepEqual([first.classed("trouble").at(-1)?.textContent, first.classed("trouble").at(-1)?.getAttribute("role"), acts().at(-2)], ["Your crew can’t be changed right now. Try again in a moment.", "alert", ["Use your key", false]], `${runs}`);
  }
});

test("whoever has said nothing here yet, and has set up what their Aqua uses, is asked for no key", async () => {
  const model = (hosts: string[]) => ({ entry: fixtureId("ent", 1), name: "Studio", kind: "api_key", state: "live", hosts, default: true, disclosable: false });
  const manifest = { needs: { api_key: { hosts: ["{base_url}"] } }, defaults: { base_url: "https://api.openai.com" } };
  const READY = "Your Aqua is ready. Write below.";
  for (const [entries, offered, changes, brain, says] of [
    [[model(["api.openai.com"])], [], undefined, undefined, READY],
    // It is asked elsewhere, and there the key goes.
    [[model(["models.studio.test"])], [], { base_url: "https://models.studio.test" }, undefined, READY],
    // One whose key goes elsewhere, or is in use no more, is told where its model is asked, and is set up still.
    [[model(["api.openai.com"])], [], { base_url: "https://models.studio.test" }, undefined, "Your Aqua can’t reply yet. It has no key for models.studio.test."],
    [[{ ...model(["api.openai.com"]), state: "suspended" }], [], undefined, undefined, "Your Aqua can’t reply yet. It has no key for api.openai.com."],
    [[], [{ share: fixtureId("shr", 1), name: "Studio", kind: "api_key", hosts: ["*.openai.com"], owner: OTHER_PERSON }], undefined, undefined, READY],
    // A program is called what its maker calls it, and one that CYFR does not know what its person does.
    [[], [], undefined, { program: { name: "codex" } }, "Your Aqua uses OpenAI Codex. Write below."],
    [[], [], undefined, { program: { name: "mine" } }, "Your Aqua uses “mine”. Write below."],
  ] as const) {
    const vault = { more: false, entries: [] as readonly Json[] };
    const at = await opened(1200, {
      "thread.list": { threads: { threads: [] } },
      "vault.list": () => ({ entries: vault }),
      "share.list": { shares: { yours: [], offered, more: false } },
      ...crewOf(brain ?? OPENAI),
      "program.list": { programs: { programs: [["codex", "cyfr-codex codex"], ["mine", "cyfr-acp mine"]].map(([program, command]) => ({ program, command, way: "brain", revision: 1, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: [], ended: [] })) } },
      "entry.inspect": { entry: { entry: "r:local.openai", active: "2.1.0", versions: [], described: { version: "2.1.0", digest: "", manifest }, ...(changes ? { changes } : {}) } },
    });
    // A key that is added while the page is open counts from then on.
    vault.entries = entries;
    at.home("live", { signed: true });
    await settle();
    const told = at.body.classed("first")[0] as Page;
    const said = told.tagged("p")[1]?.textContent ?? "";
    assert.equal(said, says);
    assert.ok(told.button(says.startsWith("Your Aqua can’t reply yet.") ? "Set up your Aqua" : "Open Your Aqua"));
  }
});

test("an entry that is not in a new person's place yet is waited for: Today says nothing of their Aqua until it is there, and never that it couldn't be read", async () => {
  const manifest = { needs: { api_key: { hosts: ["{base_url}"] } }, defaults: { base_url: "https://api.openai.com" } };
  let looks = 0;
  const at = await opened(1200, {
    "thread.list": { threads: { threads: [] } },
    "vault.list": { entries: { more: false, entries: [{ entry: fixtureId("ent", 1), name: "Studio", kind: "api_key", state: "live", hosts: ["api.openai.com"], default: true, disclosable: false }] } },
    "share.list": { shares: { yours: [], offered: [], more: false } },
    ...crewOf(OPENAI),
    // What a CYFR comes with is in a place a moment after that is made.
    "entry.inspect": () => (++looks <= 2 ? refused("entry_not_found") : { entry: { entry: "r:local.openai", active: "2.1.0", versions: [], described: { version: "2.1.0", digest: "", manifest } } }),
  });
  const told = () => (at.body.classed("first")[0] as Page).tagged("p").map(({ textContent }) => textContent).filter(Boolean).join(" ");
  for (let turn = 0; turn < 12; turn++) await settle();
  assert.doesNotMatch(told(), /couldn’t be read|Your Aqua/);
  await new Promise((resolve) => setTimeout(resolve, 1_100));
  for (let turn = 0; turn < 12; turn++) await settle();
  assert.match(told(), /Your Aqua is ready\. Write below\.$/);
  assert.equal(looks, 3);
});

test("Today says by how its program stands whether an Aqua can answer, and knows nothing of that any more once the home began again or its person was signed out", async () => {
  let is: Json = { is: "available", account: { is: "signed_in" } };
  const program = { program: "claude-code", command: "cyfr-claude-code claude", way: "brain", revision: 1, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: [], ended: [] };
  const answers: Record<string, unknown> = {
    "thread.list": { threads: { threads: [] } },
    ...crewOf({ program: { name: "claude-code" } }),
    "program.list": { programs: { programs: [program] } },
    "program.status": () => ({ status: { program: "claude-code", revision: 1, installs: false, updates: true, ...is } }),
  };
  const at = await opened(1200, answers);
  const turns = async () => { for (let turn = 0; turn < 12; turn++) await settle(); };
  const told = () => at.body.classed("first")[0] as Page;
  const says = () => [told().tagged("p")[1]?.textContent, told().tagged("button").filter(({ hidden }) => !hidden).at(-1)?.textContent];
  await turns();
  assert.deepEqual([says(), at.asked("program.status").length], [["Your Aqua uses Claude Code. Write below.", "Open Your Aqua"], 1]);
  // It is not asked once more for a page that is opened again, and is once the home began again.
  await at.press("Files");
  await at.press("Today");
  await turns();
  assert.equal(at.asked("program.status").length, 1);
  is = { is: "available", account: { is: "signed_out" } };
  // Elsewhere as that happens, they come back to Today.
  const again = async (state: "live" | "signed_out", home: Json) => {
    at.home(state, home);
    await turns();
  };
  await at.press("Files");
  await again("live", { activation: "act_2", epoch: 2 });
  await at.press("Today");
  await turns();
  assert.deepEqual([says(), at.asked("program.status").length], [["Your Aqua can’t reply yet. Claude Code: Needs sign-in.", "Set up your Aqua"], 2]);
  // Whoever is let in after another was signed out is told how it stands for them.
  is = { is: "missing" };
  await again("signed_out", { activation: "act_2", epoch: 2 });
  await again("live", { activation: "act_2", epoch: 3 });
  await at.press("Files");
  await at.press("Today");
  await turns();
  assert.deepEqual([says()[0], at.asked("program.status").length], ["Your Aqua can’t reply yet. Claude Code: Not installed.", 3]);
});

test("the thread of a day that is over is called by that day, and what its help says of it holds of what is sent there", async () => {
  const before = THREAD.replace("8798", "8795");
  const at = await opened(1200, { "thread.list": { threads: { threads: [{ id: THREAD, kind: "daily", day, title: "", archived: false, at: 2 }, { id: before, kind: "daily", day: day - 1, title: "", archived: false, at: 1 }] } }, "message.send": { sent: { message: "m1", seq: 1, thread: before } } });
  const { type, open } = composer(at);
  const says = () => (at.body.classed("thread-head")[0] as Page).classed("help")[0]?.tagged("p")[0]?.textContent;
  const TODAYS = "Today is your thread with your Aqua, a new one each day. Write to it below.";
  await open("Today");
  assert.deepEqual([at.heading(), says()], ["Today", TODAYS]);
  const that = new Date((day - 1) * 86_400_000).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" });
  await open(that);
  assert.deepEqual([at.heading(), says(), at.body.classed("manage").length], [that, "This is your thread with your Aqua from that day. You can still write here.", 0]);
  type("one more thing");
  await at.press("Send");
  assert.deepEqual(at.asked("message.send"), [{ thread: before, body: "one more thing" }]);
});

test("a day nothing was said on yet begins with nothing to learn again", async () => {
  const before = { "thread.list": { threads: { threads: [{ id: THREAD, kind: "daily", day: day - 1, title: "", archived: false, at: 1 }] } } };
  const { body } = await opened(1200, { ...before, ...crewOf(OPENAI) });
  const blank = body.classed("message-empty")[0] as Page;
  // Whoever is their Aqua is called as their person calls them.
  assert.deepEqual([blank.hidden, blank.classed("first").length, blank.textContent], [false, 0, "No messages yetSend a message to start working with Tom Hagen."]);
  // Nobody is named while nobody is.
  const unset = await opened(1200, { ...before, ...crewOf() });
  assert.equal((unset.body.classed("message-empty")[0] as Page).textContent, "No messages yetSend a message to start working.");
  assert.equal((unset.body.tagged("textarea")[0] as Page).getAttribute("placeholder"), "Say something");
  // What today's thread is stands behind the mark at its title.
  const mark = (body.classed("thread-head")[0] as Page).classed("help")[0] as Page;
  assert.deepEqual([mark.hidden, mark.tagged("p")[0]?.textContent], [false, "Today is your thread with your Aqua, a new one each day. Write to it below."]);
});

test("while CYFR has something open the page is dimmed and takes nothing where the host asks in a window of its own, and that is said once and not seen, with nothing of what it says", async () => {
  for (const [first, isDimmed] of [[{ bar: null }, true], [{}, false]] as const) {
    const { body, tells } = await opened(1200, {}, undefined, undefined, first);
    const asking = body.classed("asking")[0] as Page;
    const dimmed = body.classed("asked")[0] as Page;
    // What of the page can be pressed or typed in: the strip, and the page that is shown. A press that no hand makes, as a screen reader's, is held by no window, and so by the page itself.
    const [strip, main] = [body.classed("strip")[0] as Page, body.tagged("main")[0] as Page];
    const takes = () => [strip, main].map((part) => !part.inert);
    const words = body.tagged("textarea")[0] as Page;
    words.focus();
    // What is said is for whoever does not see the page: no strip stands over it, in the colour of something that waits.
    assert.deepEqual([asking.getAttribute("role"), asking.classList.contains("unseen"), asking.textContent, dimmed.hidden], ["status", true, "", true]);
    // It is said once as it becomes so: a word that is written again is read again.
    const said: string[] = [];
    let says = "";
    Object.defineProperty(asking, "textContent", { get: () => says, set: (now: string) => void said.push((says = now)) });
    assert.deepEqual(takes(), [true, true]);
    tells({ t: "sys_state", open: true, waiting: 0 });
    // A host that has a bar lays its own dialog over the page, and dims it with that.
    assert.deepEqual([dimmed.hidden, said.at(-1), takes()], [!isDimmed, "CYFR has something open. Close it to continue here.", [!isDimmed, !isDimmed]]);
    // What says so is there to be heard: it is no part of what takes nothing.
    assert.deepEqual([asking.inert, asking.parentElement?.inert, strip.contains(asking), main.contains(asking)], [false, false, false, false]);
    tells({ t: "sys_state", open: true, waiting: 0 });
    tells({ t: "sys_state", open: true, waiting: 1, title: "Send your key?" });
    assert.deepEqual([dimmed.hidden, says], [!isDimmed, "A card from this CYFR is open."]);
    // How many wait is counted at the way to the cards, and is no word of this: another that comes says nothing again.
    tells({ t: "sys_state", open: true, waiting: 2, title: "Send your key?" });
    tells({ t: "sys_state", open: true, waiting: 3, title: "Send your key?" });
    assert.deepEqual([dimmed.hidden, says], [!isDimmed, "A card from this CYFR is open."]);
    assert.deepEqual(takes(), [!isDimmed, !isDimmed]);
    tells({ t: "sys_state", open: false, waiting: 0 });
    assert.deepEqual([dimmed.hidden, said.at(-1)], [true, ""]);
    assert.deepEqual(said, ["CYFR has something open. Close it to continue here.", "A card from this CYFR is open.", ""]);
    // It never stays so: the page is its person's again, and what had the keyboard has it, as often as something opens and closes.
    assert.deepEqual([takes(), document.activeElement === (words as unknown)], [[true, true], true]);
    for (const open of [true, false, true, true, false]) tells({ t: "sys_state", open, waiting: open ? 1 : 0 });
    assert.deepEqual([dimmed.hidden, takes(), document.activeElement === (words as unknown)], [true, [true, true], true]);
  }
});

test("the declarative canvas goes read-only when the host says the home is lost and recovers when it is live", async () => {
  const { body, home, says, reading, turns, asked } = await opened();
  const canvas = body.classed("cv")[0] as Page;
  const status = body.classed("home-status")[0] as Page;
  assert.equal(body.classed("home-name")[0]?.textContent, "Home");
  const banner = () => canvas.classed("cv-standing")[0]?.textContent;
  const readonly = () => canvas.classList.contains("cv-readonly");
  assert.deepEqual([status.textContent, readonly(), banner()], ["Connected", false, ""]);
  assert.equal(status.getAttribute("title"), "Connected · Home");
  home("lost");
  // It may be of the very same version: what does not fit is said, and no version.
  home("mismatch");
  assert.equal(status.textContent, "Another version");
  home("lost");
  assert.deepEqual([status.textContent, readonly(), banner()], ["Out of reach", true, "Out of reach. You see what was here last."]);
  home("live");
  assert.deepEqual([readonly(), banner(), asked("canvas.read").length], [false, "", 1]);

  const changes = reading().find(({ stream }) => stream === "canvas.changes");
  says({ t: "end", id: changes?.id, reason: "session" });
  assert.equal(readonly(), true);
  home("locked");
  assert.equal(status.textContent, "Locked");
  home("live");
  await turns();
  assert.deepEqual([readonly(), banner(), asked("canvas.read").length], [false, "", 2]);
});

test("a locked computer is said to be locked, nothing says that anybody is signed out, and all goes on by itself after it", async () => {
  const at = await opened();
  const [heldUp, strip] = [at.body.classed("held-up")[0] as Page, at.body.classed("strip")[0] as Page];
  const subs = () => at.reading().map(({ stream }) => stream).filter((stream) => ["thread.changes", "tiles.changes"].includes(stream));
  assert.deepEqual([heldUp.getAttribute("role"), heldUp.textContent], ["status", ""]);
  const status = at.body.classed("home-status")[0] as Page;
  const said = () => strip.textContent.replace(status.textContent, "");
  const stood = said();
  const states: [Home["state"], string][] = [
    ["locked", "This computer is locked. Unlock it to continue."],
    ["key_locked", "This computer’s keyring is locked. Unlock it to continue."],
    ["signed_out", "This computer is signed out of this CYFR. Press its name at the top, then “Your CYFRs”, to see how it stands."],
  ];
  for (const [nth, [state, says]] of states.entries()) {
    const before = subs().length;
    for (const { id } of at.reading().slice(-5)) at.says({ t: "end", id, reason: "session" });
    at.home(state);
    await at.turns();
    assert.equal(heldUp.textContent, says);
    // Whoever is locked out is signed in all the same.
    if (state !== "signed_out") assert.doesNotMatch(at.body.textContent, /signed? (?:out|in)/i, state);
    assert.equal(said(), stood, state);
    assert.equal(subs().length, before, state);
    at.home("live", { epoch: nth + 2 });
    await at.turns();
    assert.deepEqual([heldUp.textContent, subs().slice(before).sort()], ["", ["thread.changes", "tiles.changes"]], state);
  }
});

test("a home that is out of reach is said to show what was here last only where something of it is", async () => {
  const at = await opened();
  const heldUp = at.body.classed("held-up")[0] as Page;
  const rest = "If this continues, CYFR may be stopped, offline, or at a new address.";
  at.home("lost");
  await at.turns();
  assert.equal(heldUp.textContent, `Can’t reach this CYFR — showing what was last loaded. ${rest}`);
  // Signed out nothing of it is there any more, and it goes out of reach after that.
  at.home("signed_out");
  at.home("lost");
  await at.turns();
  assert.equal(heldUp.textContent, `Can’t reach this CYFR. ${rest}`);
  at.home("live", { epoch: 2 });
  await at.turns();
  assert.equal(heldUp.textContent, "");
  at.home("lost");
  await at.turns();
  assert.match(heldUp.textContent, /showing what was last loaded\./);
});

test("opened while the computer is locked the page says so at once, where it can be read out", async () => {
  const { body, heading, home, turns } = await opened(1200, {}, undefined, undefined, {}, "locked");
  const heldUp = body.classed("held-up")[0] as Page;
  assert.equal(heading(), undefined);
  assert.deepEqual([heldUp.textContent, body.classed("home-status")[0]?.textContent], ["This computer is locked. Unlock it to continue.", "Locked"]);
  // Neither is in anything that is inert, which an assistive program passes over: only what can be pressed is.
  const isRead = (element: Page) => {
    for (let at: Page | undefined = element; at; at = at.parentElement) if (at.inert || at.hidden) return false;
    return true;
  };
  assert.deepEqual([heldUp, body.classed("home-status")[0] as Page, body.classed("threads")[0] as Page, body.classed("rail")[0] as Page].map(isRead), [true, true, false, false]);
  home("live");
  await turns();
  assert.deepEqual([heldUp.textContent, heading()], ["", "Today"]);
});

test("thread.events is subscribed again when a session reconnects", async () => {
  const { body, home, reading, says, turns } = await opened();
  const stream = () => reading().filter(({ stream }) => stream === "thread.events").at(-1)?.id;
  const first = stream();
  const message = (id: number | undefined, body: string) => says({ t: "ev", id, seq: "1", data: { message: { at: 1, author: { aqua: "per_1" }, body, id: "m1" } } });
  message(first, "earlier answer");
  assert.match(body.textContent, /earlier answer/);
  says({ t: "end", id: first, reason: "session" });
  home("lost");
  home("live", { epoch: 2 });
  await turns();
  assert.notEqual(stream(), first);
  message(stream(), "answer after reconnect");
  assert.match(body.textContent, /answer after reconnect/);
  assert.doesNotMatch(body.textContent, /earlier answer/);
});

test("activation changes restart thread.events once when the new home is live", async () => {
  const { home, reading, posted, says, turns } = await opened();
  const first = reading().find(({ stream }) => stream === "thread.events")?.id;
  assert.ok(first);
  const from = posted.length;
  home("lost");
  says({ t: "end", id: first, reason: "activation_changed" });
  await turns();
  assert.equal(reading().filter(({ stream }) => stream === "thread.events").length, 1);

  home("live", { activation: "act_2" });
  await turns();
  const ids = reading().filter(({ stream }) => stream === "thread.events").map(({ id }) => id);
  assert.equal(ids.length, 2);
  assert.deepEqual(posted.slice(from).filter(({ id }) => ids.includes(id)).map(({ t, id }) => [t, id]), [["sub", ids[1]]]);
});

test("the files page and composer both ask the host to pick local files", async () => {
  const { body, posted, press } = await opened();
  await press("Attach files");
  await press("Files");
  await press("Put files here");
  assert.equal(body.tagged("input").some((input) => input.getAttribute("type") === "file"), false);
  assert.deepEqual(posted.filter(({ act }) => act === "pick").map(({ t, arg }) => ({ t, arg })), [
    { t: "host", arg: { accept: [], many: true } },
    { t: "host", arg: { accept: [], many: true } },
  ]);
});

/** What the host holds: today's words, or those of the threads they are written in. */
const held = (...of: [thread: string, text: string, aside?: boolean][]) => JSON.stringify(of.map(([thread, text, aside = false]) => [thread, text, aside]));

test("the composer restores the host draft, writes edits and clears a sent draft", async () => {
  const answers = { "message.send": { sent: { message: "m1", seq: 1, thread: THREAD } } };
  const { body, home, posted, press, asked } = await opened(1200, answers, held([THREAD, "from the host"]));
  const composer = body.classed("composer")[0]?.tagged("textarea")[0] as Page;
  assert.equal(composer.value, "from the host");
  composer.value = "a longer draft";
  composer.dispatch("input");
  const drafts = () => posted.filter(({ t }) => t === "draft").map(({ draft }) => draft);
  assert.deepEqual(drafts(), [held([THREAD, "a longer draft"])]);
  home("live", { draft: held([THREAD, "an old draft"]) });
  assert.equal(composer.value, "a longer draft");
  await press("Send");
  assert.deepEqual([composer.value, drafts().at(-1), asked("message.send")], ["", "", [{ thread: THREAD, body: "a longer draft" }]]);
});

test("on a computer that is let in no more nothing its person wrote or read is shown or kept, and let in again they are where they were", async () => {
  const at = await opened(1200, { "message.send": refusal("slow_down", "Not now.") }, held([THREAD, "kept by the host"]));
  const [main, strip, list] = [at.body.classed("page")[0] as Page, at.body.classed("strip")[0] as Page, at.body.classed("threads")[0] as Page];
  const composer = () => at.body.classed("composer")[0]?.tagged("textarea")[0] as Page;
  const drafts = () => at.posted.filter(({ t }) => t === "draft").map(({ draft }) => draft);
  // One that did not go is in the box again, and is written on.
  await at.press("Send");
  await at.turns();
  assert.equal(composer().value, "kept by the host");
  composer().value = "kept by the host, and half a line";
  composer().dispatch("input");
  assert.equal(drafts().at(-1), held([THREAD, "kept by the host, and half a line"]));
  at.home("signed_out");
  await at.turns();
  assert.deepEqual([main.children, drafts().at(-1), list.inert, (globalThis.document.body as unknown as Page).hasAttribute("data-out")], [[], "", true, true]);
  assert.doesNotMatch(at.body.textContent.replace(strip.textContent, ""), /kept by the host|half a line|Today/);
  // What a host hands over of before is not taken up there, and is let go of at the host too.
  at.home("signed_out", { draft: held([THREAD, "of before"]) });
  assert.deepEqual([main.children, drafts().at(-1)], [[], ""]);
  // Let in again, they are on the page they were on, which is as new.
  at.home("live", { epoch: 2 });
  await at.turns();
  assert.deepEqual([at.heading(), composer().value, list.inert, (globalThis.document.body as unknown as Page).hasAttribute("data-out")], ["Today", "", false, false]);
  assert.doesNotMatch(at.body.textContent, /kept by the host|half a line|of before/);
});

test("an acknowledgement clears the sent draft after the composer was closed", async () => {
  const ack = later<unknown>();
  const openedHere = await opened(1200, { "message.send": ack.promise });
  const draft = openedHere.body.classed("composer")[0]?.tagged("textarea")[0] as Page;
  draft.value = "already sent";
  draft.dispatch("input");
  await openedHere.press("Send");
  await openedHere.press("Files");
  assert.equal(openedHere.heading(), "Files");
  assert.deepEqual([openedHere.draft(), openedHere.asked("message.send")], [JSON.stringify([[THREAD, "already sent", false, true]]), [{ thread: THREAD, body: "already sent" }]]);

  ack.resolve({ sent: { message: "m1", seq: 1, thread: THREAD } });
  await openedHere.turns();
  assert.equal(openedHere.draft(), "");
  const reopened = await opened(1200, {}, openedHere.draft());
  assert.equal(reopened.body.classed("composer")[0]?.tagged("textarea")[0]?.value, "");
});

test("the thread that is opened is read anew wherever in the list it is, and what was loaded stays", async () => {
  const name = (nth: number) => THREAD.replace("8798", nth.toString(16).padStart(4, "0"));
  let retired = false;
  /** Sixty threads, the newest first, and Scout's near the end: past what one answer holds. */
  const all = () => Array.from({ length: 60 }, (_, at) => 0x9fff - at).map((nth) => ({ id: name(nth), kind: nth === 0x9fff - 55 ? "crew" : "workspace", ...(nth === 0x9fff - 55 ? { member: "Scout", ...(retired ? { retired } : {}) } : {}), title: nth === 0x9fff - 55 ? "Finds" : `Work ${nth}`, archived: false, at: 1 }));
  const kernel = new FakeKernel({
    "thread.list": ({ before, archived }: Json) => {
      const found = archived ? [] : all().filter(({ id }) => before === undefined || id < before);
      return { threads: { threads: found.slice(0, 50), ...(found.length > 50 ? { next: found[49]?.id } : {}) } };
    },
    "shared_thread.list": { threads: { threads: [], more: false } },
  });
  page();
  let changes = 0;
  const threads = new Threads({ kernel: kernel.as, people: new People(kernel.as), go() {} } as unknown as Ground, () => void changes++);
  await threads.read();
  (threads.element as unknown as Page).button("Older").click();
  for (let turn = 0; turn < 5; turn++) await settle();
  const finds = name(0x9fff - 55);
  const listed = () => all().filter(({ id }) => threads.stands(id).listed).length;
  assert.deepEqual([listed(), threads.stands(finds).listed?.retired], [60, undefined]);
  const opens = async () => {
    threads.show({ page: "thread", thread: finds });
    for (let turn = 0; turn < 5; turn++) await settle();
    return [threads.stands(finds).listed?.retired, listed()];
  };
  retired = true;
  assert.deepEqual(await opens(), [true, 60]);
  threads.show({ page: "settings", section: "aqua" });
  retired = false;
  assert.deepEqual(await opens(), [undefined, 60]);
  assert.ok(changes >= 4);

  // Opened by its address, before anything of so long ago was loaded.
  const fresh = new Threads({ kernel: kernel.as, people: new People(kernel.as), go() {} } as unknown as Ground, () => {});
  await fresh.read();
  retired = true;
  fresh.show({ page: "thread", thread: finds });
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.deepEqual([fresh.stands(finds).listed?.member, fresh.stands(finds).listed?.retired], ["Scout", true]);
});

/** The thread with Ada as the list has it, and what is said in it, seen through the workspace. Ada is one of a crew whose Aqua is Tom Hagen. */
async function withAda(was: Json, answers: Json = {}) {
  const CREW = THREAD.replace("8798", "8797");
  const row = (more: Json) => ({ id: CREW, kind: "crew", member: "ada", title: "Words", archived: false, at: 1, ...more });
  const rows = (...found: Json[]) => ({ threads: { threads: found } });
  Object.assign(answers, { ...withTom(), "thread.list": rows(row(was)), "message.send": { sent: { message: "m1", seq: 1, thread: CREW } } });
  const at = await opened(1200, answers);
  const { body, asked, turns } = at;
  const composer = () => body.classed("composer")[0] as Page;
  const words = () => composer().tagged("textarea")[0] as Page;
  return {
    ...at, answers, row, rows, words, composer, CREW,
    link: () => (body.classed("threads")[0] as Page).button("Words (Ada)"),
    type(text: string) {
      words().value = text;
      words().dispatch("input");
    },
    /** Both ways to send, and what left by them. */
    async sends() {
      composer().button("Send").click();
      words().dispatch("keydown", { key: "Enter" });
      await turns();
      return asked("message.send").length;
    },
    waits: () => (composer().classed("waits")[0] as Page).textContent,
    /** Whom the box asks for words to. */
    asks: () => words().getAttribute("placeholder"),
    told: () => (body.classed("turn")[0] as Page).textContent,
  };
}
/** A crew whose Aqua is Tom Hagen, with Ada in it. */
const withTom = () => crewOf(OPENAI, [{ name: "ada", title: "Ada" }]);
/** Whom the box names once it is known who answers: the one the thread is with, and whoever is the Aqua once that one is retired. */
const answers = (row: { retired?: boolean }) => `Say something to ${row.retired ? "Tom Hagen" : "Ada"}`;
const INSTEAD = "Ada is retired. Your Aqua answers here instead.";
const FINDING = "Finding out who answers here…";

test("nothing is sent in the thread of one of the crew until it is known who answers, and what was written stays", async () => {
  for (const [was, now, says] of [[{}, { retired: true }, INSTEAD], [{ retired: true }, {}, ""]] as const) {
    const { answers: given, row, rows, link, type, sends, waits, told, asks, words, composer, asked, turns, press, CREW } = await withAda(was);
    await press("Settings");
    const held = later<unknown>();
    given["thread.list"] = held.promise;
    link().click();
    await turns();
    type("What do you think?");
    assert.deepEqual([await sends(), words().value, waits(), told()], [0, "What do you think?", FINDING, ""]);
    assert.equal(asks(), "Say something");
    // It can be written meanwhile, and files put with it.
    assert.deepEqual([composer().button("Send").disabled, words().disabled ?? false, composer().button("Attach files").disabled ?? false], [true, false, false]);
    type("What do you think of it?");
    held.resolve(rows(row(now)));
    await turns();
    // The earlier presses send nothing now that it is known.
    assert.deepEqual([asked("message.send"), words().value, waits(), told()], [[], "What do you think of it?", "", says]);
    assert.equal(asks(), answers(now));
    await press("Send", composer());
    assert.deepEqual([asked("message.send"), words().value], [[{ thread: CREW, body: "What do you think of it?" }], ""]);
  }
});

test("where it could not be found out who answers that is said, and asked again when its person has it asked", async () => {
  for (const [was, now, says] of [[{}, { retired: true }, INSTEAD], [{ retired: true }, {}, ""]] as const) {
    const { answers: given, row, rows, link, type, sends, waits, told, asks, words, composer, press, turns } = await withAda(was);
    await press("Settings");
    given["thread.list"] = undefined;
    link().click();
    await turns();
    type("What do you think?");
    const REFUSED = "Nothing can be sent yet: CYFR couldn’t check who answers here. No thread.list.Try again";
    assert.deepEqual([await sends(), words().value, waits(), told()], [0, "What do you think?", REFUSED, ""]);
    assert.equal(asks(), "Say something");
    // Refused once more it is offered once more.
    await press("Try again", composer());
    assert.deepEqual([await sends(), waits()], [0, REFUSED]);
    // It is among those of nobody here.
    given["thread.list"] = rows();
    await press("Try again", composer());
    assert.deepEqual([await sends(), waits()], [0, REFUSED.replace("No thread.list.", "This thread isn’t one of yours.")]);
    given["thread.list"] = rows(row(now));
    await press("Try again", composer());
    assert.deepEqual([words().value, waits(), told()], ["What do you think?", "", says]);
    assert.equal(asks(), answers(now));
    assert.equal(document.activeElement, words());
    assert.equal(await sends(), 1);
  }
});

test("a key that is held while it is found out who answers sends nothing, and one that is pressed anew does", async () => {
  for (const [was, now, says] of [[{}, { retired: true }, INSTEAD], [{ retired: true }, {}, ""]] as const) {
    for (const from of ["composer", "Try again"]) {
      const { answers, row, rows, link, type, waits, told, words, composer, asked, press, turns } = await withAda(was);
      const enter = async (how: Json = {}) => (words().dispatch("keydown", { key: "Enter", ...how }), turns());
      await press("Settings");
      const held = later<unknown>();
      answers["thread.list"] = from === "composer" ? held.promise : undefined;
      link().click();
      await turns();
      type("What do you think?");
      if (from === "composer") await enter();
      else {
        // Enter on the button presses it, and goes on in the composer, which has the focus then.
        answers["thread.list"] = held.promise;
        await press("Try again", composer());
        assert.equal(document.activeElement, words());
      }
      assert.equal(waits(), FINDING);
      await enter({ repeat: true });
      held.resolve(rows(row(now)));
      await turns();
      await enter({ repeat: true });
      assert.deepEqual([asked("message.send"), words().value, waits(), told()], [[], "What do you think?", "", says], from);
      await enter({ shiftKey: true });
      assert.equal(asked("message.send").length, 0);
      await enter();
      assert.deepEqual([asked("message.send").length, words().value], [1, ""], from);
    }
  }
});

test("one's own thread that could not be read can be written in once it is read, by the list or by asking again", async () => {
  for (const by of ["the list", "Try again"]) {
    const made = { id: THREAD.replace("8798", "879a"), kind: "workspace", title: "Plans", archived: false, at: 1 };
    const { answers, rows, waits, words, type, sends, composer, heading, body, press } = await withAda({}, { "thread.create": { created: { thread: made.id } } });
    const list = body.classed("threads")[0] as Page;
    answers["thread.list"] = rows();
    await press("Show archived");
    answers["thread.list"] = undefined;
    (list.tagged("input")[0] as Page).value = "Plans";
    await press("New thread", list);
    type("The first of them");
    assert.equal(await sends(), 0);
    assert.match(waits(), /^Nothing can be sent yet: CYFR couldn’t check who answers here/);
    answers["thread.list"] = rows(made);
    if (by === "the list") await press("Show active");
    else await press("Try again", composer());
    assert.deepEqual([heading(), waits(), words().value, composer().button("Send").disabled], ["Plans", "", "The first of them", false], by);
    assert.equal(await sends(), 1, by);
  }
});

test("who answers is asked again once a home that was out of reach is back", async () => {
  const { answers, row, rows, link, type, sends, waits, told, home, turns } = await withAda({});
  link().click();
  await turns();
  assert.equal(waits(), "");
  type("Are you there?");
  const held = later<unknown>();
  answers["thread.list"] = held.promise;
  home("lost");
  home("live");
  await turns();
  assert.deepEqual([await sends(), waits()], [0, FINDING]);
  held.resolve(rows(row({ retired: true })));
  await turns();
  assert.deepEqual([waits(), told(), await sends()], ["", INSTEAD, 1]);
});

test("a thread that is in no list yet says whose it is before anything is sent in it", async () => {
  const { answers, row, rows, link, type, sends, waits, body, heading, press, turns } = await withAda({});
  const opens = link();
  answers["thread.list"] = rows();
  await press("Show archived");
  const held = later<unknown>();
  answers["thread.list"] = held.promise;
  opens.click();
  await turns();
  type("Hello");
  assert.deepEqual([await sends(), waits()], [0, FINDING]);
  held.resolve(rows(row({ archived: true })));
  await turns();
  const head = body.classed("thread-head")[0] as Page;
  assert.deepEqual([heading(), head.tagged("p")[0]?.textContent, (head.tagged("input")[0] as Page).value], ["Words", "Ada", "Words"]);
  assert.ok(head.button("Unarchive"));
  assert.equal(await sends(), 1);
});

test("a thread that was opened before the list has it is called as any other once it is read, and what is typed for its title stays", async () => {
  const BOB = "usr_01a09fee-045b-770b-b745-a62792bb8790";
  const everyone = { everyone: { more: false, people: [{ person: BOB }] as { person: string; name?: string }[] } };
  const row = { thread: SHARED, archived: false, aqua_listens: true, seated: 2, others: [BOB] };
  const own = { id: THREAD.replace("8798", "879a"), kind: "workspace", title: "Plans", archived: false, at: 1 };
  const [none, NAMELESS] = [{ threads: { threads: [], more: false } }, `Someone (…${BOB.slice(-4)})`];
  for (const [kind, was, says] of [
    ["pair", { ...row, kind: "pair" }, [NAMELESS, `With ${NAMELESS}`, ""]],
    ["pair", { ...row, kind: "pair", title: "Plans" }, ["Plans", `With ${NAMELESS}`, "Plans"]],
    ["group", { ...row, kind: "group", title: "@bob" }, ["@bob", `Group with ${NAMELESS}`, "@bob"]],
    ["own", own, ["Plans", undefined, "Plans"]],
  ] as const) {
    for (const typed of ["", "Mine"]) {
      const [op, there] = kind === "own" ? (["thread.list", { threads: { threads: [was] } }] as const) : (["shared_thread.list", { threads: { threads: [was], more: false } }] as const);
      const answers: Json = { "shared_thread.list": none, "shared_thread.everyone": everyone, "thread.list": none, [op]: none };
      // A run was started in it, and leads there: the list has nothing of it.
      const run = { ...reads("run.get", {})?.run.run, thread: was === own ? own.id : SHARED };
      Object.assign(answers, { "run.list": { runs: { runs: [run] } }, "run.get": { run: { run, uncertain: [] } } });
      const { body, press, heading } = await opened(1200, answers);
      await press("Automation");
      await press("Details", body.classed("page")[0]);
      await press("Open the thread");
      const head = () => body.classed("thread-head")[0] as Page;
      const title = () => head().tagged("input")[0] as Page;
      const before = [heading(), head().classed("with").length, title().value];
      assert.deepEqual(before, [kind === "own" ? "Thread" : "Shared thread", 0, ""], kind);
      if (typed) title().value = typed;
      const field = title();
      answers[op] = there;
      await press("Show archived");
      await press("Show active");
      assert.deepEqual([heading(), head().classed("with")[0]?.textContent, title().value], [...says.slice(0, 2), typed || says[2]], kind);
      assert.equal(title(), field);
      assert.equal(head().tagged("h1").length, 1);
    }
  }
});

test("a name that comes late is said in the head of a thread that was opened before the list had it", async () => {
  const BOB = "usr_01a09fee-045b-770b-b745-a62792bb8790";
  const kernel = new FakeKernel({ "shared_thread.everyone": { everyone: { more: false, people: [{ person: BOB }] } }, "shared_thread.people": { people: { people: [BOB], more: false } } });
  const ground = { kernel: kernel.as, people: new People(kernel.as), asks: {}, posture: () => "desk", go() {} } as unknown as Ground;
  await ground.people.refresh();
  const view = threadView(ground, { known() {}, changed() {}, async update() {} }, SHARED);
  page().append(view.element as unknown as Page);
  const head = () => [(view.element as unknown as Page).tagged("h1")[0]?.textContent, (view.element as unknown as Page).classed("with")[0]?.textContent];
  view.stands({ with: BOB, kind: "pair" });
  kernel.answers["shared_thread.everyone"] = { everyone: { more: false, people: [{ person: BOB, name: "bob" }] } };
  await ground.people.refresh();
  assert.deepEqual(head(), ["@bob", "With @bob"]);
  // Titled by somebody, it says with whom still.
  view.stands({ title: "Plans", with: BOB, kind: "pair" });
  assert.deepEqual(head(), ["Plans", "With @bob"]);
  view.end?.();
});

test("in today's thread, one's own and a shared one nobody waits for who answers", async () => {
  const garden = { thread: SHARED, kind: "group", archived: false, aqua_listens: true, title: "Garden" };
  const answers: Json = { "message.send": { sent: { message: "m1", seq: 1, thread: THREAD } }, "shared_thread.list": { threads: { threads: [garden], more: false } } };
  const { body, press, asked } = await opened(1200, answers);
  let sent = 0;
  for (const label of ["Today", "Move the blog", "Garden"]) {
    answers["thread.list"] = later<unknown>().promise;
    await press(label);
    const words = body.classed("composer")[0]?.tagged("textarea")[0] as Page;
    words.value = "hello";
    words.dispatch("input");
    await press("Send");
    assert.equal(asked("message.send").length, ++sent, label);
  }
});

test("a list that was asked for before the open thread was read says nothing over what that found", async () => {
  page();
  const row = { id: THREAD, kind: "crew", member: "Ada", title: "Words", archived: false, at: 1 };
  const answer = (one: Json) => ({ threads: { threads: [one] } });
  const kernel = new FakeKernel({ "thread.list": answer(row), "shared_thread.list": { threads: { threads: [], more: false } } });
  const threads = new Threads({ kernel: kernel.as, people: new People(kernel.as), go() {} } as unknown as Ground, () => {});
  await threads.read();
  const [older, newer] = [later<unknown>(), later<unknown>()];
  kernel.answers["thread.list"] = () => older.promise;
  const reading = threads.read();
  kernel.answers["thread.list"] = answer({ ...row, retired: true });
  threads.show({ page: "thread", thread: THREAD });
  for (let turn = 0; turn < 5; turn++) await settle();
  older.resolve(answer(row));
  await reading;
  assert.deepEqual([threads.stands(THREAD).answers, threads.stands(THREAD).listed?.retired], ["known", true]);
  // One that is asked for meanwhile has the thread read once more, whichever answers first.
  kernel.answers["thread.list"] = () => newer.promise;
  threads.show({ page: "thread", thread: THREAD });
  kernel.answers["thread.list"] = answer(row);
  await threads.read();
  newer.resolve(answer({ ...row, retired: true }));
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.deepEqual([threads.stands(THREAD).answers, threads.stands(THREAD).listed?.retired], ["known", undefined]);
});

test("an earlier acknowledgement preserves the draft written in a newer composer", async () => {
  const ack = later<unknown>();
  const openedHere = await opened(1200, { "message.send": ack.promise });
  const type = (text: string) => {
    const draft = openedHere.body.classed("composer")[0]?.tagged("textarea")[0] as Page;
    draft.value = text;
    draft.dispatch("input");
  };
  type("first message");
  await openedHere.press("Send");
  await openedHere.press("Files");
  await openedHere.press("Threads");
  type("written after sending");
  ack.resolve({ sent: { message: "m1", seq: 1, thread: THREAD } });
  await openedHere.turns();
  assert.equal(openedHere.draft(), held([THREAD, "written after sending"]));
  const reopened = await opened(1200, {}, openedHere.draft());
  assert.equal(reopened.body.classed("composer")[0]?.tagged("textarea")[0]?.value, "written after sending");
});

test("what is typed in a thread and not sent is there when its person comes back to it, and nowhere else, also once the page was loaded again", async () => {
  const garden = { thread: SHARED, kind: "group", title: "Garden", seated: 1, others: [], archived: false, aqua_listens: true };
  const blog = THREAD.replace("8798", "8799");
  const answers = { "shared_thread.list": { threads: { threads: [garden], more: false } }, "shared_thread.people": { people: { people: [ME], more: false } }, "shared_thread.remove": { unseated: { thread: SHARED, person: ME, open: false } }, "message.send": { sent: { message: "m1", seq: 1, thread: THREAD } } };
  const { body, press, draft, asked } = await opened(1200, answers);
  const composer = (of = body) => of.classed("composer")[0] as Page;
  const words = (of = body) => composer(of).tagged("textarea")[0] as Page;
  const alone = (of = body) => composer(of).tagged("input")[0] as Page & { checked: boolean };
  const type = (text: string) => ((words().value = text), words().dispatch("input"));
  type("for today");
  await press("Garden");
  assert.deepEqual([words().value, alone().checked], ["", false]);
  type("what do you make of Bob?");
  alone().checked = true;
  alone().dispatch("change");
  await press("Move the blog");
  assert.equal(words().value, "");
  type("the old posts");
  await press("Files");
  // Whom the words were for comes back with them: nothing that was meant for one's own Aqua is said to everyone.
  await press("Garden");
  assert.deepEqual([words().value, alone().checked, composer().classed("readers")[0]?.textContent], ["what do you make of Bob?", true, "Only you and your Aqua read this"]);
  await press("Move the blog");
  assert.equal(words().value, "the old posts");
  assert.equal(draft(), held([THREAD, "for today"], [SHARED, "what do you make of Bob?", true], [blog, "the old posts"]));

  const again = await opened(1200, answers, draft());
  assert.equal(words(again.body).value, "for today");
  await again.press("Garden");
  assert.deepEqual([words(again.body).value, alone(again.body).checked], ["what do you make of Bob?", true]);
  // Sent, it is over there alone. In a thread that was left nothing is kept.
  await again.press("Send");
  assert.deepEqual([again.asked("message.send"), again.draft()], [[{ thread: SHARED, body: "what do you make of Bob?", aside: true }], held([THREAD, "for today"], [blog, "the old posts"])]);
  words(again.body).value = "bye";
  words(again.body).dispatch("input");
  const manage = again.body.classed("manage")[0] as Page;
  await again.press("Leave", manage);
  await again.press("Leave: press again", manage);
  assert.deepEqual([again.heading(), again.draft()], ["Today", held([THREAD, "for today"], [blog, "the old posts"])]);
  assert.deepEqual(asked("message.send"), []);
});

/** A shared thread two people sit in, and the parts of its composer. */
const garden = { thread: SHARED, kind: "group", title: "Garden", seated: 2, others: [OTHER_PERSON], archived: false, aqua_listens: false };
const inGarden = (): Record<string, unknown> => ({ "shared_thread.list": { threads: { threads: [garden], more: false } }, "shared_thread.people": { people: { people: [ME, OTHER_PERSON], more: false } } });
function composer({ body, turns }: Pick<Awaited<ReturnType<typeof opened>>, "body" | "turns">) {
  const box = () => body.classed("composer")[0] as Page;
  const words = () => box().tagged("textarea")[0] as Page;
  const alone = () => box().tagged("input")[0] as Page & { checked: boolean };
  return {
    words,
    alone,
    type: (text: string) => ((words().value = text), words().dispatch("input")),
    aside: (is: boolean) => ((alone().checked = is), alone().dispatch("change")),
    stands: () => [words().value, alone()?.checked],
    /** Those that did not go, as they are shown. */
    unsent: () => (box().classed("unsent")[0] as Page).children.map((one) => (one as Page).textContent),
    open: async (title: string) => (body.classed("thread-link").find((link) => link.classed("thread-title")[0]?.textContent === title)?.click(), turns()),
  };
}

test("a message to one's own Aqua alone that did not go never lends its words to one for everyone, and what is written after one was sent has a mark of its own", async () => {
  const [first, second] = [later<unknown>(), later<unknown>()];
  const answers = { ...inGarden(), "message.send": first.promise };
  const at = await opened(1200, answers);
  const { type, aside, stands, unsent, open } = composer(at);
  await open("Garden");
  aside(true);
  type("what do you make of Bob?");
  await at.press("Send");
  // The box is clear, and for everyone, as it says.
  assert.deepEqual([stands(), at.body.classed("readers")[0]?.textContent, at.body.button("Send").disabled], [["", false], "Everyone in this thread reads this", true]);
  type("The hedge is cut.");
  first.resolve(undefined);
  await at.turns();
  assert.deepEqual([stands(), unsent()], [["The hedge is cut.", false], ["Not sent. No message.send.For your Aqua alone: what do you make of Bob?Send againDiscard"]]);
  // It lies there still when its person comes back, and goes to whom it was for.
  await open("Move the blog");
  await open("Garden");
  answers["message.send"] = second.promise;
  await at.press("Send again");
  // What is written meanwhile is for the Aqua too, and stays so once the one before it was answered.
  type("and of Eve?");
  aside(true);
  second.resolve({ sent: { message: "m1", seq: 1, thread: THREAD } });
  await at.turns();
  assert.deepEqual([at.asked("message.send"), stands(), unsent()], [Array(2).fill({ thread: SHARED, body: "what do you make of Bob?", aside: true }), ["and of Eve?", true], []]);
});

test("a file that is still being read as its person presses Send waits with its own message, and never comes to the next one for everyone", async () => {
  for (const goes of ["with it", "without it"]) {
    const read = later<unknown>();
    const picked = { picked: [{ name: "private.txt", media: "text/plain", size: 2, bytes: new Uint8Array([104, 105]).buffer }] };
    const at = await opened(1200, { ...inGarden(), pick: read.promise, "message.send": { sent: { message: "m1", seq: 1, thread: THREAD } } });
    const { words, type, aside, stands, open } = composer(at);
    const chosen = () => (at.body.classed("composer")[0] as Page).classed("chosen")[0]?.textContent;
    await open("Garden");
    aside(true);
    type("what do you make of this?");
    await at.press("Attach files");
    await at.press("Send");
    words().dispatch("keydown", { key: "Enter" });
    await at.turns();
    assert.deepEqual([at.asked("message.send"), stands(), chosen()], [[], ["what do you make of this?", true], "Waiting for the files you choose.Don’t attach"]);
    if (goes === "with it") {
      // Also where its person was elsewhere meanwhile.
      await open("Move the blog");
      read.resolve(picked);
      await at.turns();
      assert.equal(chosen(), "");
      await open("Garden");
      assert.equal(chosen(), "private.txt ×");
    } else await at.press("Don’t attach");
    await at.press("Send");
    type("Good morning, everyone.");
    if (goes === "without it") read.resolve(picked);
    await at.turns();
    assert.deepEqual([stands(), chosen()], [["Good morning, everyone.", false], ""], goes);
    await at.press("Send");
    const file = { name: "private.txt", media_type: "text/plain", base64: "aGk=" };
    assert.deepEqual(at.asked("message.send"), [{ thread: SHARED, body: "what do you make of this?", aside: true, ...(goes === "with it" ? { attachments: [file] } : {}) }, { thread: SHARED, body: "Good morning, everyone." }]);
  }
});

test("a message that is on its way for longer than a moment says so, on the page it was sent from and on one opened since, and what became of it", async (t) => {
  for (const goes of [false, true]) {
    t.mock.timers.reset();
    t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: day * 86_400_000 + 40_000_000 });
    const answered = later<unknown>();
    const at = await opened(1200, { ...inGarden(), "message.send": answered.promise });
    const { type, aside, stands, unsent, open } = composer(at);
    await open("Garden");
    aside(true);
    type("can’t send");
    await at.press("Send");
    // A home in reach answers within a moment, and what was sent stands in the thread: until then nothing says that it waits.
    assert.deepEqual([stands(), unsent()], [["", false], []]);
    t.mock.timers.tick(1_000);
    assert.deepEqual(unsent(), ["On its way:For your Aqua alone: can’t send"]);
    await open("Move the blog");
    await open("Garden");
    assert.deepEqual([stands(), unsent()], [["", false], ["On its way:For your Aqua alone: can’t send"]]);
    answered.resolve(goes ? { sent: { message: idAt("msg", Date.now()), seq: 1, thread: THREAD } } : undefined);
    await at.turns();
    assert.deepEqual([stands(), unsent()], [goes ? ["", false] : ["can’t send", true], []]);
    assert.equal(at.body.classed("talk")[0]?.textContent.includes("No message.send."), !goes);
    assert.equal(at.body.classed("turn")[0]?.textContent.startsWith("Asked your Aqua alone."), goes);
  }
});

test("how many files go with a message that is not sent is said apart from its words, however long those are", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: day * 86_400_000 + 40_000_000 });
  const long = "word ".repeat(400).trim();
  const answered = later<unknown>();
  const file = (name: string) => ({ name, media: "text/plain", size: 2, bytes: new Uint8Array([104, 105]).buffer });
  const at = await opened(1200, { ...inGarden(), pick: { picked: [file("a.txt"), file("b.txt")] }, "message.send": answered.promise });
  const { type, open } = composer(at);
  const lines = () => (at.body.classed("unsent")[0] as Page).classed("quiet").map(({ textContent }) => textContent);
  await open("Garden");
  type(long);
  await at.press("Attach files");
  await at.press("Send");
  t.mock.timers.tick(1_000);
  assert.deepEqual(lines(), [`For everyone in this thread: ${long}`, "2 files: a.txt, b.txt"]);
  // Something else is being written as it is refused, so it lies above that.
  type("meanwhile");
  answered.resolve(undefined);
  await at.turns();
  assert.deepEqual(lines(), [`For everyone in this thread: ${long}`, "2 files: a.txt, b.txt"]);
});

/** A thread's page while the home comes and goes: what stands over the box, what the home was asked to say under which key, and the line over every page. */
function reach(at: Awaited<ReturnType<typeof opened>>) {
  const sends = () => at.posted.filter(({ op }) => op === "message.send");
  return {
    ...composer(at),
    sends,
    said: () => sends().map(({ args, idem }) => [args.body, idem]),
    away: () => at.body.classed("held-up").map(({ textContent }) => textContent).filter(Boolean),
    /** The home's host answers the `nth` of them that its answer was lost, as it does of all that waited in a session that is over. */
    lost: (nth: number, under: number) => at.tells({ epoch: under, msg: { t: "ret", id: sends()[nth]?.id, refusal: { class: "uncertain", reason: "uncertain", message: "This CYFR's answer was lost: this may or may not have been done.", stage: "surface" } } }),
  };
}
const sent = (nth: number) => ({ sent: { message: idAt("msg", Date.now() + nth), seq: nth, thread: THREAD } });
const ONE_WAITS = "Waiting to be sent. It sends automatically once this CYFR is back in reach.";
const ALL_WAIT = "Waiting to be sent. They send automatically, in this order, once this CYFR is back in reach.";

test("the connection is cut before the press: what is sent stands over the box at once, the next is sent as well, both wait on any page of the thread, and they go by themselves, once and in order, when the home is back", async () => {
  let nth = 0;
  const at = await opened(1200, { "message.send": () => sent(++nth) });
  const { type, stands, unsent, open, said, away } = reach(at);
  assert.deepEqual(away(), []);
  at.home("lost");
  assert.deepEqual(away(), ["Can’t reach this CYFR — showing what was last loaded. If this continues, CYFR may be stopped, offline, or at a new address."]);
  type("Line one");
  await at.press("Send");
  assert.deepEqual([stands()[0], unsent(), said()], ["", [`${ONE_WAITS}Line oneTake back`], []]);
  // The next is written and sent while that one waits.
  type("Line two");
  assert.equal(at.body.button("Send").disabled, false);
  await at.press("Send");
  assert.deepEqual([stands()[0], unsent(), said()], ["", [`${ALL_WAIT}Line oneTake backLine twoTake back`], []]);
  // The host holds their words too, for the application that is loaded next.
  assert.deepEqual(JSON.parse(at.draft() ?? "[]"), [[THREAD, "Line one", false], [THREAD, "Line two", false]]);
  await open("Move the blog");
  assert.deepEqual(unsent(), []);
  await open("Today");
  assert.deepEqual(unsent(), [`${ALL_WAIT}Line oneTake backLine twoTake back`]);
  at.home("live");
  await at.turns();
  assert.deepEqual([unsent(), said().map(([body]) => body), away()], [[], ["Line one", "Line two"], []]);
  assert.equal(new Set(said().map(([, key]) => key)).size, 2);
  assert.equal(at.draft(), "");
});

test("what waits out of reach is taken back, and is written on: it is not said when the home is back", async () => {
  const at = await opened(1200, { "message.send": sent(1) });
  const { type, stands, unsent, said } = reach(at);
  at.home("lost");
  type("Not after all");
  await at.press("Send");
  await at.press("Take back");
  assert.deepEqual([stands()[0], unsent()], ["Not after all", []]);
  at.home("live");
  await at.turns();
  assert.deepEqual(said(), []);
});

test("the connection is cut after the press: what is on its way says that it goes by itself, is taken back no more, and is answered once the home is back in the same session, without being said twice", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: day * 86_400_000 + 40_000_000 });
  const answered = later<unknown>();
  const at = await opened(1200, { "message.send": answered.promise });
  const { type, unsent, said } = reach(at);
  type("Line one");
  await at.press("Send");
  assert.deepEqual([unsent(), said().length], [[], 1]);
  at.home("lost");
  // It has left: its host says it again by itself, under its key.
  assert.deepEqual(unsent(), [`${ONE_WAITS}Line one`]);
  t.mock.timers.tick(1_000);
  at.home("live");
  await at.turns();
  assert.deepEqual([unsent(), said().length], [["On its way:Line one"], 1]);
  answered.resolve(sent(1));
  await at.turns();
  assert.deepEqual([unsent(), said().length], [[], 1]);
});

test("the connection is cut before the answer, and the home is back in a new session: what its host calls lost is said again under the key it was said under, and is never called unsent", async () => {
  let nth = 0;
  const at = await opened(1200, { "message.send": () => (++nth === 1 ? new Promise(() => {}) : sent(nth)) });
  const { type, unsent, said, lost } = reach(at);
  type("Line one");
  await at.press("Send");
  at.home("lost");
  // A host answers what waited in a session that is over before it tells of the next.
  lost(0, 1);
  await at.turns();
  assert.deepEqual([unsent(), said().length], [[`${ONE_WAITS}Line one`], 1]);
  at.home("live", { epoch: 2 });
  await at.turns();
  const [[, first], [, second]] = said() as [[string, string], [string, string]];
  assert.deepEqual([unsent(), said().length, second], [[], 2, first]);
  assert.equal(at.body.textContent.includes("may or may not"), false);
});

test("a session ends while the home is in reach: what its host took no more never left, whether it said so or dropped it unanswered, and is said in the next session by itself", async () => {
  for (const how of ["refused", "dropped"]) {
    let nth = 0;
    const at = await opened(1200, { "message.send": () => (++nth === 1 ? new Promise(() => {}) : sent(nth)) });
    const { type, unsent, said, sends } = reach(at);
    type("Line one");
    await at.press("Send");
    if (how === "refused") at.tells({ epoch: 1, msg: { t: "ret", id: sends()[0]?.id, refusal: { class: "stale", reason: "epoch_over", message: "The session this was asked in is over.", stage: "surface" } } });
    await at.turns();
    assert.deepEqual([said().length, at.body.classed("trouble").map(({ textContent }) => textContent).join("")], [1, ""], how);
    at.home("live", { epoch: 2 });
    await at.turns();
    const [[, first], [, second]] = said() as [[string, string], [string, string]];
    assert.deepEqual([unsent(), said().length, second], [[], 2, first], how);
  }
});

test("an answer that is lost while the home stayed in reach is said as it is: nobody knows whether that was sent, and it is not sent again by itself", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: day * 86_400_000 + 40_000_000 });
  const at = await opened(1200, { ...inGarden(), "message.send": new Promise(() => {}) });
  const { type, stands, unsent, said, lost, open } = reach(at);
  await open("Garden");
  type("meanwhile");
  type("Line one");
  await at.press("Send");
  type("another");
  lost(0, 1);
  await at.turns();
  // The home's next word is waited for, for a moment: its host may say right after that it is away.
  t.mock.timers.tick(300);
  await at.turns();
  const UNKNOWN = "It isn’t known whether this was sent. This CYFR's answer was lost. Check whether it is in the thread before you send it again.";
  assert.deepEqual([stands()[0], unsent(), said().length], ["another", [`${UNKNOWN}For everyone in this thread: Line oneSend againDiscard`], 1]);
  assert.equal((at.body.classed("unsent")[0] as Page).children.map((one) => (one as Page).getAttribute("aria-label"))[0], "Not known whether it was sent");
});

const REFUSALS: Record<string, Json> = {
  closing: { class: "unavailable", reason: "closing", message: "This CYFR is closing.", stage: "room" },
  at_work: { class: "unavailable", reason: "call_in_progress", message: "This is still being done. Ask again in a moment.", stage: "once" },
};

test("the first message of a day whose answer is lost is said again as it was said, to the letter, though its thread is known since and the clock is of another zone", async () => {
  for (const what of ["its thread is known since", "another zone"]) {
    const threads: Json[] = what === "another zone" ? [{ id: THREAD, kind: "daily", day, title: "", archived: false, at: 1 }] : [];
    const at = await opened(1200, { "message.send": () => new Promise(() => {}), "thread.list": () => ({ threads: { threads } }) });
    const { type, sends, lost, unsent } = reach(at);
    const zone = process.env.TZ;
    type("Good morning");
    await at.press("Send");
    at.home("lost");
    lost(0, 1);
    await at.turns();
    if (what === "another zone") process.env.TZ = "Asia/Tokyo";
    else {
      // The home has it, and with it today's thread: the page reads that as it is back, and is lost again before the answer.
      threads.push({ id: THREAD, kind: "daily", day, title: "", archived: false, at: 1 });
      at.home("live", { epoch: 2 });
      await at.turns();
      at.home("lost");
      lost(1, 2);
      await at.turns();
    }
    at.home("live", { epoch: 3 });
    await at.turns();
    if (zone === undefined) delete process.env.TZ;
    else process.env.TZ = zone;
    const [first, ...again] = sends().map(({ args, idem }) => JSON.stringify([args, idem]));
    assert.deepEqual([again.length, again.every((said) => said === first), unsent()], [what === "another zone" ? 1 : 2, true, []], what);
  }
});

test("a line that is said again and meets trouble of the home's own, or is still being said, stays on its way with what the home said, holds the next behind it, and is asked again under its key", async (t) => {
  for (const why of ["closing", "at_work"]) {
    t.mock.timers.reset();
    t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: day * 86_400_000 + 40_000_000 });
    let nth = 0;
    const at = await opened(1200, { "message.send": () => (++nth < 3 ? new Promise(() => {}) : sent(nth)) });
    const { type, sends, said, lost, unsent, stands } = reach(at);
    type("Did this go?");
    await at.press("Send");
    type("And this is the next");
    await at.press("Send");
    at.home("lost");
    lost(0, 1);
    await at.turns();
    at.home("live", { epoch: 2 });
    await at.turns();
    at.tells({ epoch: 2, msg: { t: "ret", id: sends()[1]?.id, refusal: REFUSALS[why] } });
    await at.turns();
    // Nothing is given back, and nothing calls it unsent: the home said nothing of it.
    assert.deepEqual([stands()[0], unsent(), at.body.classed("trouble").map(({ textContent }) => textContent).join("")], ["", [`On its way:Did this go?${REFUSALS[why]?.message} It is tried again automatically.And this is the nextTake back`], ""], why);
    t.mock.timers.tick(1_000);
    await at.turns();
    const keys = said().map(([, key]) => key);
    assert.deepEqual([said().map(([body]) => body), keys[0] === keys[1], keys[1] === keys[2], keys[2] === keys[3], unsent()], [["Did this go?", "Did this go?", "Did this go?", "And this is the next"], true, true, false, []], why);
  }
});

test("lines that were sent after one the home refused wait for their writer, say so right below it, and go once it is sent again or discarded", async () => {
  const WAITS = "Waiting for the message above. It sends once you send that again or discard it.";
  for (const then of ["Send again", "Discard"]) {
    let nth = 0;
    const answered = later<unknown>();
    const at = await opened(1200, { "message.send": () => (++nth === 1 ? answered.promise : sent(nth)) });
    const { type, said, unsent } = reach(at);
    type("Line one");
    await at.press("Send");
    type("Line two, which means nothing without the first");
    await at.press("Send");
    answered.resolve(undefined);
    await at.turns();
    assert.deepEqual([unsent(), said().length], [["Not sent. No message.send.Line oneSend againDiscard", `${WAITS}Line two, which means nothing without the firstTake back`], 1], then);
    await at.press(then);
    await at.turns();
    assert.deepEqual([unsent(), said().map(([body]) => body)], [[], [...(then === "Send again" ? ["Line one", "Line one"] : ["Line one"]), "Line two, which means nothing without the first"]], then);
  }
});

test("a thread that was read is shown as it was by a page that opens it out of reach, one that was not says so, and both are read from the home once it is back", async () => {
  const at = await opened();
  const { open, away } = reach(at);
  const stream = (thread: string) => at.reading().findLast(({ stream, args }) => stream === "thread.events" && args.thread === thread)?.id;
  const message = (thread: string, body: string, seq = "1") => at.says({ t: "ev", id: stream(thread), seq, data: { message: { at: 1, author: { aqua: "per_1" }, body, id: `m${seq}` } } });
  const talk = () => (at.body.classed("said")[0] as Page).children.map((one) => (one as Page).textContent);
  const shows = (...words: string[]) => words.map((said) => talk().filter((text) => text.includes(said)).length);
  const history = () => at.body.classed("message-empty").filter(({ hidden }) => !hidden).map(({ textContent }) => textContent);
  message(THREAD, "what was said today");
  at.home("lost");
  await open("Move the blog");
  assert.deepEqual([talk(), history(), away().length], [[], ["This CYFR is out of reach. This thread’s messages show once it is back."], 1]);
  await open("Today");
  assert.deepEqual([shows("what was said today"), history()], [[1], []]);
  const before = at.reading().length;
  at.home("live");
  await at.turns();
  // It is read from the home again, and what is said twice stands once.
  assert.equal(at.reading().length > before, true);
  message(THREAD, "what was said today");
  message(THREAD, "and since", "2");
  assert.deepEqual(shows("what was said today", "and since"), [1, 1]);
  // In reach a page reads its thread from the home, and shows nothing of before until it has.
  await open("Move the blog");
  await open("Today");
  assert.deepEqual(talk(), []);
  message(THREAD, "what was said today");
  // A home that began again has other places for what it says: nothing of before is shown for it.
  await open("Move the blog");
  at.home("lost");
  at.home("live", { epoch: 2 });
  at.home("lost");
  await open("Today");
  assert.deepEqual(talk(), []);
  // A computer that is put out shows nothing more of what it read: locked it does, and let in no more it does not.
  at.home("live");
  await at.turns();
  message(THREAD, "for whoever is let in");
  await open("Move the blog");
  at.home("locked");
  await open("Today");
  assert.deepEqual(shows("for whoever is let in"), [1]);
  // Let in no more, there is no page at all, and none is opened. Out of reach after that, what was read before is not shown either.
  at.home("signed_out");
  assert.deepEqual([at.body.classed("said"), (at.body.classed("page")[0] as Page).children], [[], []]);
  at.home("live");
  await at.turns();
  await open("Move the blog");
  at.home("lost");
  await open("Today");
  assert.deepEqual(shows("for whoever is let in"), [0]);
});

test("a shared thread says how it goes with what was asked there of one's Aqua alone, and is the way to where that is answered, until its person goes there or sends another thing", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: day * 86_400_000 + 40_000_000 });
  const asked = Date.now();
  const today = idAt("thr", asked - 1000);
  let goes = true;
  const at = await opened(1200, { ...inGarden(), "thread.list": { threads: { threads: [{ id: today, kind: "daily", day, title: "", archived: false, at: 1 }, { id: THREAD, kind: "workspace", title: "Move the blog", archived: false, at: 1 }] } }, "message.send": ({ aside }: Json) => (goes ? { sent: { message: idAt("msg", asked), seq: 7, thread: aside ? today : SHARED } } : undefined) });
  const { type, aside, open } = composer(at);
  const line = () => (at.body.classed("turn")[0] as Page | undefined)?.textContent;
  const own = () => at.reading().findLast(({ stream, args }) => stream === "thread.events" && args.thread === today)?.id;
  const turns = (seq: number, state: string, begun = asked) => at.says({ t: "ev", id: own(), seq: String(seq), data: { turn: { id: idAt("turn", begun), state } } });
  const asks = async () => {
    aside(true);
    type("what do you make of this?");
    await at.press("Send");
  };
  const under = "Asked your Aqua alone. It answers in Today, where only you see it.Open it";
  await open("Garden");
  await asks();
  assert.deepEqual([at.heading(), line()], ["Garden", under]);
  // What its Aqua did there before is no answer to this.
  turns(6, "answered", asked - 1);
  assert.equal(line(), under);
  const way = at.body.button("Open it");
  for (const [seq, state, words] of [
    [8, "working", "Asked your Aqua alone. It answers in Today, where only you see it."],
    [9, "waiting", "Your Aqua is waiting for you in Today."],
    [10, "failed", "Your Aqua couldn’t answer you. See why in Today."],
    [11, "stopped", "Your Aqua was stopped before answering you in Today."],
    [12, "answered", "Your Aqua has answered you in Today."],
  ] as const) {
    turns(seq, state);
    assert.equal(line(), `${words}Open it`);
  }
  // An older one that waited at a card goes on after it, and is no news of this.
  turns(13, "working", asked - 1);
  assert.equal(line(), "Your Aqua has answered you in Today.Open it");
  // It is the same button all along, and keeps the keyboard. Nothing of it is among what everyone reads, or can be stopped here.
  assert.deepEqual([at.body.button("Open it") === way, at.body.button("Stop").hidden, (at.body.classed("said")[0] as Page).children.length], [true, true, 0]);
  // It stands there still as its person comes back, and says the day once that is over.
  await open("Move the blog");
  assert.equal(line(), "");
  await open("Garden");
  t.mock.timers.setTime(asked + 86_400_000);
  turns(12, "answered");
  assert.equal(line(), `Your Aqua has answered you in your thread of ${new Date(asked).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" })}.Open it`);
  t.mock.timers.setTime(asked);
  // One that did not go leaves it there, and one that went takes it away.
  goes = false;
  type("Good morning");
  await at.press("Send");
  assert.equal(line(), "Your Aqua has answered you in Today.Open it");
  goes = true;
  await at.press("Send");
  assert.equal(line(), "");
  await asks();
  assert.equal(line(), under);
  await at.press("Open it");
  assert.equal(at.heading(), "Today");
  await open("Garden");
  assert.equal(line(), "");
});

test("what was asked of one's Aqua alone and waits for its person is said to wait, though something else that they asked in Today is answered since", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: day * 86_400_000 + 40_000_000 });
  const asked = Date.now();
  const today = idAt("thr", asked - 1000);
  const at = await opened(1200, { ...inGarden(), "thread.list": { threads: { threads: [{ id: today, kind: "daily", day, title: "", archived: false, at: 1 }] } }, "message.send": ({ aside }: Json) => ({ sent: { message: idAt("msg", aside ? asked : asked + 5000), seq: aside ? 7 : 9, thread: today } }) });
  const { type, aside, open } = composer(at);
  const line = () => (at.body.classed("turn")[0] as Page | undefined)?.textContent;
  const own = () => at.reading().findLast(({ stream, args }) => stream === "thread.events" && args.thread === today)?.id;
  const turns = (seq: number, state: string, begun: number) => at.says({ t: "ev", id: own(), seq: String(seq), data: { turn: { id: idAt("turn", begun), state } } });
  await open("Garden");
  aside(true);
  type("write the light is due into light.txt");
  await at.press("Send");
  turns(8, "waiting", asked + 1);
  assert.equal(line(), "Your Aqua is waiting for you in Today.Open it");
  // They set that aside, go to Today and ask something else, which is answered.
  await open("Today");
  type("when does it open?");
  await at.press("Send");
  await open("Garden");
  for (const [seq, state, begun] of [[8, "waiting", asked + 1], [11, "answered", asked + 5001]] as const) turns(seq, state, begun);
  assert.deepEqual([at.heading(), line()], ["Garden", "Your Aqua is waiting for you in Today.Open it"]);
  // Once they have answered it, that is what is said.
  turns(13, "answered", asked + 1);
  assert.equal(line(), "Your Aqua has answered you in Today.Open it");
});

test("whoever asks their Aqua alone before there is a thread of the day has that be today's at once, also where the list cannot be read again", async () => {
  const begun = idAt("thr", Date.now());
  for (const reads of [true, false]) {
    const answers: Record<string, unknown> = { ...inGarden(), "message.send": { sent: { message: idAt("msg", Date.now()), seq: 1, thread: begun } } };
    answers["thread.list"] = { threads: { threads: [] } };
    const at = await opened(1200, answers);
    const { type, aside, open } = composer(at);
    const before = at.asked("thread.list").length;
    await open("Garden");
    aside(true);
    type("what do you make of this?");
    answers["thread.list"] = reads ? { threads: { threads: [{ id: begun, kind: "daily", day, title: "", archived: false, at: 1 }] } } : undefined;
    await at.press("Send");
    assert.equal(at.asked("thread.list").length > before, true);
    await open("Today");
    assert.deepEqual([at.heading(), at.reading().some(({ stream, args }) => stream === "thread.events" && args.thread === begun)], ["Today", true]);
    type("and this");
    await at.press("Send");
    assert.equal((at.asked("message.send").at(-1) as Json).thread, begun);
  }
});

test("what is asked of one's Aqua alone and is answered after midnight is in the thread of the day before, and what is written in Today by then stays there", async (t) => {
  const midnight = (day + 1) * 86_400_000;
  const that = new Date(day * 86_400_000).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" });
  const [begun, next] = [idAt("thr", midnight - 80), idAt("thr", midnight + 5000)];
  const row = (id: string, of: number) => ({ id, kind: "daily", day: of, title: "", archived: false, at: 1 });
  for (const reads of ["at once", "late", "never"]) {
    t.mock.timers.reset();
    t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: midnight - 100 });
    const [answered, list] = [later<unknown>(), later<unknown>()];
    const answers: Record<string, unknown> = { ...inGarden(), "thread.list": { threads: { threads: [] } }, "message.send": answered.promise };
    const at = await opened(1200, answers);
    const { type, aside, stands, open } = composer(at);
    await open("Garden");
    aside(true);
    type("what do you make of this?");
    await at.press("Send");
    const rows = { threads: { threads: [row(begun, day)] } };
    answers["thread.list"] = reads === "at once" ? rows : reads === "late" ? list.promise : undefined;
    t.mock.timers.tick(210);
    await open("Today");
    type("good morning");
    answered.resolve({ sent: { message: idAt("msg", midnight - 80), seq: 1, thread: begun } });
    await at.turns();
    list.resolve(rows);
    await at.turns();
    assert.deepEqual([at.heading(), stands()[0]], ["Today", "good morning"], reads);
    await open("Garden");
    assert.equal(at.body.classed("turn")[0]?.textContent, `Asked your Aqua alone. It answers in your thread of ${that}, where only you see it.Open it`);
    await open("Today");
    answers["message.send"] = { sent: { message: idAt("msg", midnight + 5000), seq: 1, thread: next } };
    await at.press("Send");
    assert.deepEqual([at.asked("message.send").at(-1), at.heading()], [{ body: "good morning" }, "Today"], reads);
    await open("Garden");
    await at.press("Open it");
    assert.equal(at.heading(), that, reads);
  }
});

test("what was written in the thread of one day is that day's, and today's begins with nothing", async (t) => {
  const answers: Record<string, unknown> = {};
  const at = await opened(1200, answers);
  const { type, stands, open } = composer(at);
  type("for that day");
  await open("Move the blog");
  const held = at.draft();
  const next = THREAD.replace("8798", "8796");
  t.mock.method(Date, "now", () => (day + 1) * 86_400_000 + 1000);
  answers["thread.list"] = { threads: { threads: [{ id: next, kind: "daily", day: day + 1, title: "", archived: false, at: 1 }, { id: THREAD, kind: "daily", day, title: "", archived: false, at: 1 }] } };
  await at.press("Show archived");
  await at.press("Show active");
  await open("Today");
  assert.equal(stands()[0], "");
  // Another application that is given what the host held has it with that day too.
  assert.equal(composer(await opened(1200, answers, held)).stands()[0], "");
});

test("a page that is left open overnight says the day of the thread it writes to, in its title, its help and the list, and Today is another once it is chosen", async (t) => {
  const next = THREAD.replace("8798", "8796");
  const row = (id: string, of: number) => ({ id, kind: "daily", day: of, title: "", archived: false, at: 1 });
  const rows = (...threads: Json[]) => ({ threads: { threads } });
  const that = new Date(day * 86_400_000).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" });
  for (const how of ["the same session", "a new one", "nothing lost"]) {
    for (const [there, hasNext] of [[true, true], [true, false], [false, true], [false, false]] as const) {
      t.mock.timers.reset();
      t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: day * 86_400_000 + 80_000_000 });
      const [was, is] = [there ? [row(THREAD, day)] : [], hasNext ? [row(next, day + 1)] : []];
      const answers: Record<string, unknown> = { "thread.list": rows(...was), "message.send": { sent: { message: "m1", seq: 1, thread: there ? THREAD : next } } };
      const at = await opened(1200, answers);
      const { type, stands, open } = composer(at);
      const says = () => (at.body.classed("thread-head")[0] as Page).classed("help")[0]?.tagged("p")[0]?.textContent.startsWith("Today is your thread");
      const current = () => at.body.classed("thread-link").filter((link) => link.getAttribute("aria-current") === "page").map(({ textContent }) => textContent);
      const name = `${how}, ${there ? "a thread" : "none"} that day, ${hasNext ? "one" : "none"} the next`;
      type("a late thought");
      assert.deepEqual([at.heading(), says(), current()], ["Today", true, ["Today"]], name);
      answers["thread.list"] = rows(...is, ...was);
      if (how !== "nothing lost") at.home("lost");
      const night = (day + 1) * 86_400_000 + 1500 - Date.now();
      // Asleep nothing goes on, and awake the page itself sees the day end.
      if (how === "nothing lost") t.mock.timers.tick(night);
      else t.mock.timers.setTime(Date.now() + night);
      if (how !== "nothing lost") at.home("live", how === "a new one" ? { epoch: 2 } : {});
      await at.turns();
      // What was written stays with its day, and the page with it. Where no thread came of that day both go on as today.
      assert.deepEqual([at.heading(), says(), current(), stands()[0]], [there ? that : "Today", !there, [there ? that : "Today"], "a late thought"], name);
      // The first words of a day make its thread, and the list has it from then on.
      if (!there) answers["thread.list"] = rows(row(next, day + 1));
      await at.press("Send");
      assert.deepEqual(at.asked("message.send"), [{ body: "a late thought", ...(there ? { thread: THREAD } : hasNext ? { thread: next } : {}) }], name);
      await open("Today");
      assert.deepEqual([at.heading(), says(), current(), stands()[0]], ["Today", true, ["Today"], ""], name);
      type("good morning");
      await at.press("Send");
      // A day with no thread yet is one from its first words on.
      assert.deepEqual(at.asked("message.send")[1], { body: "good morning", ...(hasNext || !there ? { thread: next } : {}) }, name);
    }
  }
});

test("which day's thread is open is known whatever the list shows: one that was begun while those put away are listed is of its day the next morning", async (t) => {
  const begun = idAt("thr", day * 86_400_000 + 80_000_000);
  const row = { id: begun, kind: "daily", day, title: "", archived: false, at: 1 };
  const that = new Date(day * 86_400_000).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" });
  for (const how of ["back again", "nothing lost", "back again, and it can’t be read by itself"]) {
    const isRefused = how.endsWith("itself");
    t.mock.timers.reset();
    t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: day * 86_400_000 + 80_000_000 });
    const answers: Record<string, unknown> = { "thread.list": { threads: { threads: [] } }, "message.send": { sent: { message: "m1", seq: 1, thread: begun } } };
    const at = await opened(1200, answers);
    const { type, stands } = composer(at);
    const list = at.body.classed("threads")[0] as Page;
    await at.press("Show archived", list);
    // As the home has it: among those in use, and in no list of those put away.
    let isBegun = false;
    answers["thread.list"] = ({ archived, before }: Json) => (isRefused && before !== undefined ? undefined : { threads: { threads: isBegun && !archived ? [row] : [] } });
    type("good evening");
    isBegun = true;
    await at.press("Send");
    type("a late thought");
    const night = (day + 1) * 86_400_000 + 1500 - Date.now();
    if (how !== "nothing lost") at.home("lost");
    if (how !== "nothing lost") t.mock.timers.setTime(Date.now() + night);
    else t.mock.timers.tick(night);
    if (how !== "nothing lost") at.home("live", { epoch: 2 });
    await at.turns();
    const current = () => list.classed("thread-link").filter((link) => link.getAttribute("aria-current") === "page").map(({ textContent }) => textContent);
    assert.deepEqual([at.heading(), stands()[0], current()], [that, "a late thought", []], how);
    await at.press("Send");
    assert.deepEqual(at.asked("message.send").at(-1), { thread: begun, body: "a late thought" });
  }
});

test("a first message that is answered after midnight is in the thread of the day its home had it, and Today is another", async (t) => {
  const midnight = (day + 1) * 86_400_000;
  const that = new Date(day * 86_400_000).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" });
  const [begun, next] = [idAt("thr", midnight - 80), idAt("thr", midnight + 5000)];
  for (const reads of [true, false]) {
    t.mock.timers.reset();
    t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: midnight - 100 });
    const answered = later<unknown>();
    const answers: Record<string, unknown> = { "thread.list": { threads: { threads: [] } }, "message.send": answered.promise };
    const at = await opened(1200, answers);
    const { type, stands, open } = composer(at);
    const list = at.body.classed("threads")[0] as Page;
    await at.press("Show archived", list);
    // The list that is shown is read, and it by itself is not.
    answers["thread.list"] = ({ archived, before }: Json) => (before !== undefined && !reads ? undefined : { threads: { threads: archived ? [] : [{ id: begun, kind: "daily", day, title: "", archived: false, at: 1 }] } });
    type("good evening");
    await at.press("Send");
    t.mock.timers.tick(210);
    answered.resolve({ sent: { message: idAt("msg", midnight - 80), seq: 1, thread: begun } });
    await at.turns();
    assert.equal(at.heading(), that);
    // Also once the page itself has seen the day end.
    t.mock.timers.tick(2000);
    await at.turns();
    assert.equal(at.heading(), that);
    type("still of yesterday");
    // Today is one that is not begun yet, with nothing in its box, and what is said there goes to no other.
    await open("Today");
    assert.deepEqual([at.heading(), stands()[0]], ["Today", ""]);
    answers["message.send"] = { sent: { message: idAt("msg", midnight + 5000), seq: 1, thread: next } };
    type("good morning");
    await at.press("Send");
    assert.deepEqual([at.asked("message.send"), at.heading()], [[{ body: "good evening" }, { body: "good morning" }], "Today"]);
    assert.equal(at.draft(), held([begun, "still of yesterday"]));
  }
});

test("what was written before the first word of a day, in no thread yet, is there the next day where none came of it", async (t) => {
  const answers: Record<string, unknown> = { "thread.list": { threads: { threads: [] } } };
  const at = await opened(1200, answers);
  composer(at).type("half a thought");
  await at.press("Files");
  t.mock.method(Date, "now", () => (day + 1) * 86_400_000 + 1000);
  await at.press("Show archived");
  await at.press("Show active");
  await at.press("Threads");
  assert.equal(composer(at).stands()[0], "half a thought");
});

test("whoever leaves a thread has nothing they wrote there from then on, though no list ever said who sits where, and what they wrote elsewhere stays", async () => {
  const answers: Record<string, unknown> = { "shared_thread.list": undefined, "shared_thread.people": { people: { people: [ME], more: false } }, "shared_thread.remove": { unseated: { thread: SHARED, person: ME, open: false } }, pick: { picked: [{ name: "private.txt", media: "text/plain", size: 2, bytes: new Uint8Array([104, 105]).buffer }] } };
  const at = await opened(1200, answers);
  const { type, aside, stands, open } = composer(at);
  const list = at.body.classed("threads")[0] as Page;
  const begins = async (title: string) => {
    (list.tagged("select")[0] as Page).value = "shared";
    (list.tagged("input")[0] as Page).value = title;
    await at.press("New thread", list);
  };
  const other = SHARED.replace("8798", "8790");
  answers["shared_thread.create"] = { created: { thread: other } };
  await begins("Orchard");
  type("stays here");
  answers["shared_thread.create"] = { created: { thread: SHARED } };
  await begins("Garden");
  type("while seated");
  aside(true);
  await at.press("Attach files");
  const manage = at.body.classed("manage")[0] as Page;
  await at.press("Leave", manage);
  await at.press("Leave: press again", manage);
  assert.deepEqual([at.heading(), at.draft()], ["Today", held([other, "stays here"])]);
  // Let in again, as the first list there is says.
  answers["shared_thread.list"] = { threads: { threads: [garden, { ...garden, thread: other, title: "Orchard" }], more: false } };
  await at.press("Try again", list);
  await open("Garden");
  assert.deepEqual([stands(), (at.body.classed("composer")[0] as Page).classed("chosen")[0]?.textContent], [["", false], ""]);
  await open("Orchard");
  assert.equal(stands()[0], "stays here");
});

test("whoever goes elsewhere before their leaving a thread is answered stays there", async () => {
  const answered = later<unknown>();
  const answers: Record<string, unknown> = { ...inGarden(), "shared_thread.remove": answered.promise };
  const at = await opened(1200, answers);
  const { open } = composer(at);
  await open("Garden");
  const manage = at.body.classed("manage")[0] as Page;
  await at.press("Leave", manage);
  await at.press("Leave: press again", manage);
  await open("Move the blog");
  answers["shared_thread.list"] = { threads: { threads: [], more: false } };
  answered.resolve({ unseated: { thread: SHARED, person: ME, open: true } });
  await at.turns();
  assert.equal(at.heading(), "Move the blog");
  assert.ok(at.body.classed("thread-link").every((link) => !link.textContent.startsWith("Garden")));
});

test("whoever sits in a thread no more, wherever they left it, has nothing they wrote there, also once they are let in again", async () => {
  const answers = inGarden();
  const at = await opened(1200, answers);
  const { words, type, aside, stands, open } = composer(at);
  await open("Garden");
  aside(true);
  type("while seated");
  assert.notEqual(at.draft(), "");
  answers["shared_thread.list"] = { threads: { threads: [], more: false } };
  // Their own threads cannot be read just then: who sits where is another matter.
  answers["thread.list"] = undefined;
  at.says({ t: "end", id: at.reading().findLast(({ stream, args }) => stream === "thread.events" && args.thread === SHARED)?.id, reason: "revoked" });
  await at.turns();
  assert.deepEqual([stands(), words().disabled, at.draft()], [["", false], true, ""]);
  await open("Today");
  Object.assign(answers, inGarden());
  await at.press("Show archived");
  await at.press("Show active");
  await open("Garden");
  assert.deepEqual([stands(), words().disabled], [["", false], false]);
});

/** How the thread that is open stands to its person: whether what says who reads it and what changes it is out of sight, and what the field for writing is described by. */
const audience = (body: Page) => {
  const main = body.classed("page")[0] as Page;
  const hidden = new Set(["seated", "with", "readers", "manage"].map((name) => main.classed(name)[0]?.hidden));
  return [...hidden, (main.classed("composer")[0] as Page).tagged("textarea")[0]?.getAttribute("aria-describedby")];
};
const [SHOWN, OUT] = [[false, "message-readers"], [true, null]];
/** Ends the stream of `thread` that was asked for last. */
const ends = (at: Awaited<ReturnType<typeof opened>>, thread: string, reason: string) => {
  at.says({ t: "end", id: at.reading().findLast(({ stream, args }) => stream === "thread.events" && args.thread === thread)?.id, reason });
  return at.turns();
};
const GONE = "This thread is gone, or you are no longer in it. Someone who is can add you.";

test("a thread that its person was removed from says no more who reads it and offers no change of it, and Threads leads back to it no more, also where the list cannot be read", async () => {
  const answers = inGarden();
  const at = await opened(1200, answers);
  const { open } = composer(at);
  const [list, rail] = ["threads", "rail"].map((name) => at.body.classed(name)[0]) as [Page, Page];
  await open("Garden");
  assert.deepEqual(audience(at.body), SHOWN);
  answers["shared_thread.list"] = undefined;
  await ends(at, SHARED, "revoked");
  assert.deepEqual([at.heading(), audience(at.body)], ["Garden", OUT]);
  at.home("lost");
  at.home("live");
  await at.turns();
  assert.deepEqual(audience(at.body), OUT);
  await at.press("Files", rail);
  await at.press("Threads", rail);
  assert.equal(at.heading(), "Today");
  // Opened again from a list that is of before, it does not open.
  await open("Garden");
  await ends(at, SHARED, "refused");
  assert.deepEqual([audience(at.body), at.body.classed("trouble").some(({ textContent }) => textContent === GONE)], [OUT, true]);
  // The home lets them read it again, before any list says so: it is as any other from then on.
  await open("Today");
  await open("Garden");
  at.says({ t: "ev", id: at.reading().findLast(({ stream, args }) => stream === "thread.events" && args.thread === SHARED)?.id, seq: "1", data: { message: { id: "m1", at: 1, author: { person: ME }, body: "Back again." } } });
  await at.turns();
  assert.deepEqual([at.heading(), audience(at.body), composer(at).words().disabled], ["Garden", SHOWN, false]);
  composer(at).type("half a thought");
  await at.press("Files", rail);
  await at.press("Threads", rail);
  assert.deepEqual([at.heading(), composer(at).words().value], ["Garden", "half a thought"]);
  assert.ok(list.isConnected);
});

test("whoever is added again while the thread they were removed from is still open has it opened anew", async () => {
  const answers = inGarden();
  const at = await opened(1200, answers);
  const list = at.body.classed("threads")[0] as Page;
  await composer(at).open("Garden");
  answers["shared_thread.list"] = { threads: { threads: [], more: false } };
  await ends(at, SHARED, "revoked");
  assert.deepEqual(audience(at.body), OUT);
  Object.assign(answers, inGarden());
  await at.press("Show archived", list);
  await at.press("Show active", list);
  assert.deepEqual([at.heading(), audience(at.body), composer(at).words().disabled], ["Garden", SHOWN, false]);
});

test("whoever is let in again while the thread they were removed from is still open has it opened anew by what comes in it, also where the list cannot be read", async () => {
  const answers = inGarden();
  const at = await opened(1200, answers);
  const { open, words } = composer(at);
  const reading = () => at.reading().findLast(({ stream, args }) => stream === "thread.events" && args.thread === SHARED)?.id;
  await open("Garden");
  answers["shared_thread.list"] = undefined;
  for (const reason of ["revoked", "refused"]) {
    await ends(at, SHARED, "revoked");
    const before = reading();
    // The connection comes back, and the thread is asked for once more.
    at.home("lost");
    at.home("live");
    await at.turns();
    assert.notEqual(reading(), before);
    if (reason === "refused") {
      await ends(at, SHARED, "refused");
      at.home("lost");
      at.home("live");
      await at.turns();
    }
    assert.deepEqual([audience(at.body), words().disabled], [OUT, true]);
    const says = () => at.says({ t: "ev", id: reading(), seq: "1", data: { message: { id: "m1", at: 1, author: { person: ME }, body: "Back again." } } });
    says();
    await at.turns();
    // The page that was opened anew reads it from its start.
    says();
    await at.turns();
    assert.deepEqual([at.heading(), audience(at.body), words().disabled], ["Garden", SHOWN, false], reason);
    assert.match(at.body.classed("said")[0]?.textContent ?? "", /Back again\./);
    assert.ok(!at.body.classed("trouble").some(({ textContent }) => textContent.startsWith("You may read this thread no more")));
  }
});

test("a thread that does not open for a moment keeps what was written there, and Threads leads back to it", async () => {
  for (const [called, thread] of [["Garden", SHARED], ["Move the blog", THREAD.replace("8798", "8799")]] as const) {
    const at = await opened(1200, inGarden());
    const { open, type, words } = composer(at);
    const rail = at.body.classed("rail")[0] as Page;
    await open(called);
    type("half a thought");
    await ends(at, thread, "refused");
    assert.ok(at.body.classed("trouble").some(({ textContent }) => textContent === "This thread can’t be read just now. Open it again in a moment."));
    if (thread === SHARED) assert.deepEqual(audience(at.body), SHOWN);
    await at.press("Files", rail);
    await at.press("Threads", rail);
    assert.deepEqual([at.heading(), words().value, words().disabled], [called, "half a thought", false]);
  }
});

test("one of the crew to begin a thread with is chosen of those there are, whoever is the Aqua among them, without whoever is retired", async () => {
  const member = (name: string, title: string, retired = false) => ({ name, title, retired, revision: 1, text: "You count.", tools: [], brain: OPENAI });
  const role = { text: "You are Aqua.", tools: [], revision: 1, shipped: true };
  const aqua = { ...role, is: "tom" };
  const made = work(7, { kind: "crew", member: "scout", title: "Finds" });
  let crew: (args: Json) => unknown = ({ after }) => ({ crew: after ? { aqua, members: [member("scout", "Scout"), member("tom", "Tom Hagen")] } : { aqua, members: [member("ada", "Ada", true)], next: "ada" } });
  const { body, press, turns, heading, asked } = await opened(1200, { "crew.list": (args: Json) => crew(args), "thread.create": { created: { thread: made.id } } });
  const folded = (body.classed("threads")[0] as Page).classed("new-thread")[0] as Page & { open: boolean };
  const [kind, whom] = [folded.tagged("select")[0], folded.tagged("select").find((made) => made.getAttribute("aria-label") === "Which of your crew")] as [Page, Page];
  const opens = async () => {
    folded.open = true;
    folded.dispatch("toggle");
    await turns();
    return whom.tagged("option").map(({ textContent }) => textContent);
  };
  kind.value = "crew";
  kind.dispatch("change");
  // Each is called as their person calls them.
  assert.deepEqual(await opens(), ["Choose one", "Scout", "Tom Hagen"]);
  await press("New thread", folded);
  assert.deepEqual([asked("thread.create"), folded.classed("trouble")[0]?.textContent], [[], "Choose who it is with first."]);
  const [facing] = folded.classed("facing") as [Page];
  assert.equal(facing.hidden, true);
  whom.value = "scout";
  whom.dispatch("change");
  assert.deepEqual([facing.hidden, facing.classed("face").length], [false, 1]);
  // Whoever of them is the Aqua has the drop beside their face, and it says so to whoever hears the page or points at it.
  assert.equal(facing.classed("aqua-mark").length, 0);
  whom.value = "tom";
  whom.dispatch("change");
  assert.deepEqual(facing.classed("aqua-mark").map((mark) => [mark.getAttribute("role"), mark.getAttribute("aria-label"), mark.getAttribute("title")]), [["img", "Aqua", "Aqua"]]);
  whom.value = "scout";
  whom.dispatch("change");
  // While the list is read anew nobody is chosen of it: their face is there again once they are.
  const read = crew;
  let whole = () => {};
  crew = (args) => new Promise((answers) => (whole = () => answers(read(args))));
  await opens();
  assert.equal(facing.hidden, true);
  crew = read;
  whole();
  await turns();
  assert.deepEqual([facing.hidden, whom.value], [false, "scout"]);
  await press("New thread", folded);
  assert.deepEqual([asked("thread.create"), folded.classed("trouble")[0]?.textContent], [[], "Give it a title first."]);
  (folded.tagged("input")[0] as Page).value = "Finds";
  await press("New thread", folded);
  assert.deepEqual(asked("thread.create"), [{ title: "Finds", member: "scout" }]);
  assert.notEqual(heading(), "Today");
  // Where nobody is left, the way to where one is added stands there.
  const adds = folded.button("Add to your crew");
  assert.equal(adds.hidden, true);
  crew = () => ({ crew: { aqua: role, members: [member("ada", "Ada", true)] } });
  assert.deepEqual([await opens(), adds.hidden], [["Nobody else is in your crew yet."], false]);
  adds.click();
  assert.equal(heading(), "Your Aqua");
});

test("Threads leads back to the thread that was open last, for as long as its person sits there, and else to today's", async () => {
  const answers = inGarden();
  const at = await opened(1200, answers);
  const [list, rail] = ["threads", "rail"].map((name) => at.body.classed(name)[0]) as [Page, Page];
  const back = async () => (await at.press("Files", rail), await at.press("Threads", rail), at.heading());
  assert.equal(await back(), "Today");
  await at.press("Move the blog", list);
  assert.equal(await back(), "Move the blog");
  await at.press("Today", list);
  assert.equal(await back(), "Today");
  await composer(at).open("Garden");
  assert.equal(await back(), "Garden");
  await at.press("Files", rail);
  answers["shared_thread.list"] = { threads: { threads: [], more: false } };
  await at.press("Show archived", list);
  await at.press("Show active", list);
  await at.press("Threads", rail);
  assert.equal(at.heading(), "Today");
});

test("whoever is brought back to a thread is in it, and at today's where they sit there no more or it is none of theirs", async () => {
  const [garden, own] = [{ page: "thread", thread: SHARED }, { page: "thread", thread: THREAD.replace("8798", "8799") }];
  const back = async (to: Json, answers: Json) => await opened(1200, answers, undefined, undefined, to);
  const sits = await back(garden, inGarden());
  assert.equal(sits.heading(), "Garden");
  // Removed from it while they are there, they are told so where they are.
  sits.says({ t: "end", id: sits.reading().findLast(({ stream, args }) => stream === "thread.events" && args.thread === SHARED)?.id, reason: "revoked" });
  await sits.turns();
  assert.equal(sits.heading(), "Garden");
  assert.equal((await back(garden, {})).heading(), "Today");
  assert.equal((await back(own, {})).heading(), "Move the blog");
  const gone = await back({ page: "thread", thread: THREAD.replace("8798", "8796") }, {});
  assert.deepEqual([gone.heading(), gone.body.classed("trouble").map(({ textContent }) => textContent).filter(Boolean)], ["Today", []]);
});

test("a file that its person has open in a thread, or asked to see and waits for, is there also where the home has the thread read anew meanwhile, and one that is put away stays so", async () => {
  const comes = [later<unknown>(), later<unknown>()];
  const at = await opened(1200, { "message.attachment": ({ index }: Json) => comes[index]?.promise });
  const files = [{ name: "a.csv", media_type: "text/csv", size: 5 }, { name: "b.txt", media_type: "text/plain", size: 5 }];
  /** The home says the thread from its start, in the stream it was asked for last. */
  const says = () => {
    at.says({ t: "ev", id: at.reading().findLast(({ stream }) => stream === "thread.events")?.id, seq: "1", data: { message: { id: fixtureId("msg", 1), at: 1, author: { person: ME }, body: "Both.", attachments: files } } });
    return at.turns();
  };
  /** The page fell behind: what it read is dropped, and read anew. */
  const anew = async () => {
    await ends(at, THREAD, "gap");
    assert.deepEqual(at.body.tagged("figure"), []);
    await says();
  };
  const shows = () => at.body.tagged("figure").map((made) => [made.tagged("pre")[0]?.textContent, ...made.tagged("button").map(({ textContent }) => textContent)]);
  await says();
  const [first, second] = at.body.tagged("figure") as [Page, Page];
  await at.press("Show", first);
  await at.press("Show", second);
  await anew();
  for (const [index, words] of ["a,b\n1", "hello"].entries()) comes[index]?.resolve({ piece: { ...files[index], base64: Buffer.from(words).toString("base64") } });
  await at.turns();
  assert.deepEqual(shows(), [["a,b\n1", "Save", "Hide"], ["hello", "Save", "Hide"]]);
  await at.press("Hide", at.body.tagged("figure")[1]);
  await anew();
  assert.deepEqual(shows(), [["a,b\n1", "Save", "Hide"], [undefined, "Save", "Show"]]);
  assert.equal(at.asked("message.attachment").length, 2, "and none is read twice");
});

test("whoever takes a file off what they write has the keyboard at the one that is left, and at their message once none is", async () => {
  const file = (name: string) => ({ name, media: "text/plain", size: 2, bytes: new Uint8Array([104, 105]).buffer });
  for (const [first, other] of [["a.txt", "b.txt"], ["b.txt", "a.txt"]] as const) {
    const at = await opened(1200, { pick: { picked: [file("a.txt"), file("b.txt")] } });
    await at.press("Attach files");
    const takes = async (name: string) => {
      at.body.button(`Take ${name} off`).focus();
      await at.press(`Take ${name} off`);
      return (document.activeElement as unknown as Page).getAttribute("aria-label");
    };
    assert.deepEqual([await takes(first), await takes(other)], [`Take ${other} off`, "Message"]);
  }
});

test("a file is shown and put away again by one button, which keeps the keyboard, also while the file is read", async () => {
  const file = { name: "a.txt", media_type: "text/plain", size: 5 };
  const piece = later<unknown>();
  const at = await opened(1200, { "message.attachment": piece.promise });
  at.says({ t: "ev", id: at.reading().findLast(({ stream }) => stream === "thread.events")?.id, seq: "1", data: { message: { id: fixtureId("msg", 1), at: 1, author: { person: ME }, body: "Read.", attachments: [file] } } });
  await at.turns();
  const figure = at.body.tagged("figure")[0] as Page;
  const show = figure.button("Show");
  const stands = () => [show.textContent, show.disabled, show.getAttribute("aria-disabled"), figure.tagged("button").includes(show), figure.tagged("pre")[0]?.textContent];
  await at.press("Show", figure);
  assert.deepEqual(stands(), ["Show", false, "true", true, undefined]);
  await at.press("Show", figure);
  assert.equal(at.asked("message.attachment").length, 1, "and it is read once, however often it is pressed meanwhile");
  piece.resolve({ piece: { ...file, base64: Buffer.from("hello").toString("base64") } });
  await at.turns();
  assert.deepEqual(stands(), ["Hide", false, null, true, "hello"]);
  await at.press("Hide", figure);
  assert.deepEqual(stands(), ["Show", false, null, true, undefined]);
  // A key that is held would press it again and again.
  const pressed: string[] = [];
  for (const repeat of [false, true]) show.dispatch("keydown", { key: "Enter", repeat, preventDefault: () => pressed.push(`held: ${repeat}`) });
  assert.deepEqual(pressed, ["held: true"]);
});

test("why a file could not be read stands until it is asked for again, whatever comes into the thread", async () => {
  const file = { name: "a.txt", media_type: "text/plain", size: 5 };
  const answers: Record<string, unknown> = { "message.attachment": refusal("slow_down", "Not now.") };
  const at = await opened(1200, answers);
  const says = (nth: number, more: Json) => {
    at.says({ t: "ev", id: at.reading().findLast(({ stream }) => stream === "thread.events")?.id, seq: String(nth), data: { message: { id: fixtureId("msg", nth), at: nth, ...more } } });
    return at.turns();
  };
  await says(1, { author: { person: ME }, body: "Read.", attachments: [file] });
  const figure = at.body.tagged("figure")[0] as Page;
  const trouble = () => (at.body.classed("talk")[0] as Page).classed("trouble").map(({ textContent }) => textContent).filter(Boolean);
  await at.press("Show", figure);
  assert.deepEqual(trouble(), ["That file couldn’t be read."]);
  await says(2, { author: { aqua: ME }, body: "Another thought." });
  assert.deepEqual(trouble(), ["That file couldn’t be read."]);
  answers["message.attachment"] = { piece: { ...file, base64: Buffer.from("hello").toString("base64") } };
  await at.press("Show", figure);
  assert.deepEqual([trouble(), figure.tagged("pre")[0]?.textContent], [[], "hello"]);
});

/** The thread's Aqua asks when, and its person has begun to answer. `asks` has the home ask something else, or nothing any more. */
async function begunToAnswer() {
  forgetsCanvases();
  const tile = { tile: fixtureId("til", 1), by: ME, key: "T1", revision: 1, holds: "0".repeat(16), tile_kind: "question", title: "When?", text: "", mark: "open", stands: "open", waits: true, asks: "one", choices: ["May", "June"], question: "3f9a0c1d2e4b5a69", after: [], made_at: 1 };
  const now: Json = { ...tile };
  const at = await opened(1200, { "tile.list": () => ({ tiles: { tiles: [{ ...now }] } }) });
  /** The home says the thread from its start, in the stream it was asked for last. */
  const says = () => {
    at.says({ t: "ev", id: at.reading().findLast(({ stream }) => stream === "thread.events")?.id, seq: "1", data: { tile: { id: tile.tile, title: tile.title, tile_kind: tile.tile_kind, at: 1, author: { aqua: ME } } } });
    return at.turns();
  };
  await says();
  const log = at.body.classed("said")[0] as Page;
  const answer = () => ({ words: log.tagged("textarea")[0]?.value, picked: log.tagged("input").map(({ checked }) => checked), line: log.tagged("li")[0]?.getAttribute("aria-label") });
  (log.tagged("input")[1] as Page).checked = true;
  const field = log.tagged("textarea")[0] as Page;
  field.value = "The first Monday";
  field.dispatch("input");
  return {
    at,
    says,
    answer,
    field,
    /** The page fell behind: what it read is dropped, and read anew. */
    async anew(meanwhile = () => {}) {
      await ends(at, THREAD, "gap");
      assert.deepEqual(log.tagged("li"), []);
      meanwhile();
      await says();
    },
    /** Its Aqua asks something else, or nothing any more, and the home says that the thread's tiles changed. */
    async asks(other: Json) {
      Object.assign(now, other);
      at.says({ t: "ev", id: at.reading().findLast(({ stream }) => stream === "tiles.changes")?.id, seq: String(now.revision), data: { item: { refresh: false, data: { id: THREAD, kind: "reset", revision: now.revision, at: "" } } } });
      await at.turns();
    },
  };
}

test("an answer that its person has begun is there also where the home has the thread read anew, for as long as it is asked the same", async () => {
  const { answer, anew, asks } = await begunToAnswer();
  const begun = { words: "The first Monday", picked: [false, true], line: "Question: When?" };
  assert.deepEqual(answer(), begun);
  await anew();
  assert.deepEqual(answer(), begun);
  await asks({ revision: 2, question: "4f9a0c1d2e4b5a69", title: "Where?", choices: ["Here", "There"] });
  await anew();
  assert.deepEqual(answer(), { words: "", picked: [false, false], line: "Question: Where?" });
  await asks({ revision: 3, waits: false, stands: "done" });
  await anew();
  assert.deepEqual(answer(), { words: undefined, picked: [], line: "Question: Where?" });
});

test("the field of an answer has the keyboard again once its thread is read anew, unless its person went on to something else", async () => {
  const { at, field, anew, says } = await begunToAnswer();
  /** A browser gives the keyboard to the page as what had it goes. */
  const lets = () => void Object.assign(document, { activeElement: document.body });
  field.focus();
  field.scrollTop = 40;
  await anew(() => (lets(), (field.scrollTop = 0)));
  assert.equal(document.activeElement as unknown, field);
  assert.equal(field.scrollTop, 40, "and a long one is as far down as they were");
  const { words } = composer(at);
  await anew(() => words().focus());
  assert.equal(document.activeElement as unknown, words());
  await says();
  lets();
  await anew();
  assert.equal(document.activeElement as unknown, document.body, "and it is brought back to nothing that they left");
});

test("whoever has the keyboard at a file that goes with their words, or at one that did not go, keeps it there as somebody says something", async () => {
  const pick = { picked: [{ name: "note.txt", media: "text/plain", size: 2, bytes: new Uint8Array([104, 105]).buffer }] };
  const answer = later<unknown>();
  const at = await opened(1200, { pick, "message.send": answer.promise });
  let said = 0;
  const says = () => {
    said++;
    at.says({ t: "ev", id: at.reading().findLast(({ stream }) => stream === "thread.events")?.id, seq: String(said), data: { message: { id: fixtureId("msg", said), at: said, author: { aqua: ME }, body: `Thought ${said}.` } } });
    return at.turns();
  };
  const { type, unsent } = composer(at);
  await at.press("Attach files");
  const off = at.body.button("Take note.txt off");
  await says();
  assert.ok(at.body.textContent.includes("Thought 1."));
  assert.equal(at.body.button("Take note.txt off"), off);
  // It is gone as it is taken off, and another is drawn with the next.
  await at.press("Take note.txt off");
  assert.ok(!at.body.textContent.includes("note.txt"));
  await at.press("Attach files");
  assert.ok(at.body.textContent.includes("note.txt"));

  type("The hedge is cut.");
  await at.press("Send");
  type("and the gate?");
  answer.resolve(undefined);
  await at.turns();
  const again = at.body.button("Send again");
  await says();
  assert.ok(at.body.textContent.includes("Thought 2."));
  assert.equal(at.body.button("Send again"), again);
  await at.press("Discard");
  assert.deepEqual(unsent(), []);
});

test("a shared thread that is begun here stands in the one list, beside a person's own", async () => {
  const { body, press, heading, asked } = await opened();
  const list = body.classed("threads")[0] as Page;
  const [kind] = list.tagged("select") as [Page];
  kind.value = "shared";
  (list.tagged("input")[0] as Page).value = "Plans";
  await press("New thread", list);
  assert.deepEqual([asked("shared_thread.create"), heading()], [[{ title: "Plans" }], "Plans"]);
  assert.ok(list.button("Plans").getAttribute("aria-current"));
  assert.ok(list.button("Move the blog"));
});

test("Enter in the title begins the thread, as New thread does, and what is typed next is its first message", async () => {
  const turns = async () => {
    for (let turn = 0; turn < 8; turn++) await settle();
  };
  for (const key of ["Enter", "New thread"]) {
    const { body, press, heading, asked } = await opened();
    const list = body.classed("threads")[0] as Page;
    const [[kind], [title]] = [list.tagged("select"), list.tagged("input")] as [[Page], [Page]];
    kind.value = "shared";
    title.value = "Plans";
    if (key === "Enter") {
      // Enter that takes a word of a way of writing is that way's own, and one that is held was pressed before.
      for (const other of [{ isComposing: true }, { keyCode: 229 }, { repeat: true }]) title.dispatch("keydown", { key, ...other });
      await turns();
      assert.deepEqual(asked("shared_thread.create"), []);
      title.dispatch("keydown", { key });
      await turns();
    } else await press(key, list);
    assert.deepEqual([asked("shared_thread.create"), heading()], [[{ title: "Plans" }], "Plans"]);
    assert.equal((document.activeElement as unknown as Page).getAttribute("aria-label"), "Message", key);
  }
});

test("a thread is begun with whoever is chosen by name: several who are seated as it is made, or one alone", async () => {
  const [bob, eve] = ["usr_01a09fee-045b-770b-b745-a62792bb8790", "usr_01a09fee-045b-770b-b745-a62792bb8791"];
  const paired = SHARED.replace(/.$/, "9");
  // Eve came in after the page read who is here, and is there the first time the list is opened.
  const everyone = { people: [{ person: ME, name: "me" }, { person: bob, name: "bob" }], more: false };
  const answers: Record<string, unknown> = {
    "shared_thread.everyone": { everyone },
    "shared_thread.pair": { paired: { thread: paired } },
  };
  const { body, press, heading, asked, turns } = await opened(1200, answers);
  const list = body.classed("threads")[0] as Page;
  const folded = list.classed("new-thread")[0] as Page & { open: boolean };
  everyone.people.push({ person: eve, name: "eve" });
  folded.open = true;
  folded.dispatch("toggle");
  await turns();
  const kind = folded.tagged("select")[0] as Page;
  const chooses = (label: string) => folded.tagged("select").find((made) => made.getAttribute("aria-label") === label) as Page;
  const picks = (from: Page, value: string) => ((from.value = value), from.dispatch("change"));
  picks(kind, "shared");
  (folded.tagged("input")[0] as Page).value = "Plans";
  const seats = chooses("People to add");
  assert.deepEqual(seats.tagged("option").map((option) => option.textContent), ["Choose one", "@bob", "@eve"]);
  for (const person of [bob, eve, eve]) picks(seats, person);
  const taken = () => (folded.classed("chosen")[0] as Page).tagged("button").map((made) => made.textContent);
  assert.deepEqual([taken(), seats.value], [["@bob ×", "@eve ×"], ""]);
  folded.button("@bob ×").click();
  assert.deepEqual(taken(), ["@eve ×"]);
  picks(seats, bob);
  await press("New thread", folded);
  assert.deepEqual([asked("shared_thread.create"), heading(), taken()], [[{ title: "Plans", people: [eve, bob] }], "Plans", []]);
  assert.ok(list.button("PlansWith @eve, @bob"));

  // A group begins with whoever was chosen for it, or not at all: one who left meanwhile is taken off first.
  picks(kind, "shared");
  (folded.tagged("input")[0] as Page).value = "Garden";
  for (const person of [bob, eve]) picks(seats, person);
  everyone.people = everyone.people.filter(({ person }) => person !== eve);
  folded.open = true;
  folded.dispatch("toggle");
  await turns();
  await press("New thread", folded);
  assert.deepEqual([asked("shared_thread.create").length, taken(), folded.classed("trouble")[0]?.textContent], [1, ["@bob ×", "No longer in this list ×"], "Remove anyone marked “No longer in this list”, or choose again."]);
  folded.button("No longer in this list ×").click();
  await press("New thread", folded);
  assert.deepEqual(asked("shared_thread.create").at(-1), { title: "Garden", people: [bob] });

  // With one person: nobody is asked for until someone is chosen.
  picks(kind, "pair");
  await press("New thread", folded);
  assert.deepEqual([asked("shared_thread.pair"), folded.classed("trouble")[0]?.textContent], [[], "Choose who it is with first."]);
  picks(chooses("With whom"), bob);
  answers["shared_thread.list"] = { threads: { threads: [{ thread: paired, kind: "pair", others: [bob], seated: 2, archived: true, aqua_listens: true }], more: false } };
  await press("New thread", folded);
  assert.deepEqual([asked("shared_thread.pair"), heading()], [[{ person: bob }], "@bob"]);
  // The two had one already, and it is shown as its person keeps it.
  assert.ok((body.classed("manage")[0] as Page).button("Unarchive"));
  assert.doesNotMatch(list.textContent, /usr_/);
});

test("a list of people that was opened while the home was away is read once it is back, and what was chosen stays", async () => {
  const bob = "usr_01a09fee-045b-770b-b745-a62792bb8790";
  const answers: Record<string, unknown> = { "shared_thread.everyone": { everyone: { people: [{ person: ME, name: "me" }, { person: bob, name: "bob" }], more: false } } };
  const { body, home, turns, press, asked } = await opened(1200, answers);
  const folded = (body.classed("threads")[0] as Page).classed("new-thread")[0] as Page & { open: boolean };
  const opens = async () => {
    folded.open = true;
    folded.dispatch("toggle");
    await turns();
  };
  await opens();
  const [kind, who] = [folded.tagged("select")[0] as Page, folded.tagged("select").find((made) => made.getAttribute("aria-label") === "With whom") as Page];
  kind.value = "pair";
  kind.dispatch("change");
  who.value = bob;
  who.dispatch("change");
  home("lost");
  const held = answers["shared_thread.everyone"];
  answers["shared_thread.everyone"] = undefined;
  await opens();
  assert.equal(who.tagged("option")[0]?.textContent, "This list couldn’t be read.");
  await press("New thread", folded);
  assert.deepEqual([asked("shared_thread.pair"), folded.classed("trouble")[0]?.textContent], [[], "The list of people couldn’t be read. Press Try again first."]);
  answers["shared_thread.everyone"] = held;
  home("live");
  await turns();
  await turns();
  assert.deepEqual([who.tagged("option").map((option) => option.textContent), who.value], [["Choose one", "@bob"], bob]);
});

test("a thread someone else shared is found in the list, by its title or by who else is in it, and one that is put away among those", async () => {
  const sits = (nth: number, more: Json) => ({ thread: SHARED.replace(/.$/, String(nth)), kind: "group", seated: 1, others: [], archived: false, aqua_listens: true, ...more });
  const bob = "usr_01a09fee-045b-770b-b745-a62792bb8790";
  const threads = [sits(1, { title: "Garden" }), sits(2, { kind: "pair", seated: 2, others: [bob] }), sits(3, { title: "Attic", archived: true }), sits(4, { title: "@bob" }), sits(5, { kind: "pair", title: "Plans", seated: 2, others: [bob] }), sits(6, { title: "Week", seated: 4, others: [bob] }), sits(7, { title: "@bob", seated: 2, others: [bob] })];
  const { body, press, heading, asked } = await opened(1200, { "shared_thread.list": { threads: { threads, more: false } }, "shared_thread.everyone": { everyone: { people: [{ person: bob, name: "bob" }], more: false } } });
  const list = body.classed("threads")[0] as Page;
  const labels = () => list.tagged("button").map(({ textContent }) => textContent);
  // Whoever a pair is with is called by their name, and never by their account.
  assert.deepEqual(["Garden", "@bob", "Attic"].map((label) => labels().includes(label)), [true, true, false]);
  assert.doesNotMatch(list.textContent, /per_|usr_/);
  // A title somebody wrote is never taken for a person: a group that is titled as the pair is called is drawn as a group, and a pair with a title still says whom it is with.
  const drawn = (label: string) => list.tagged("button").filter(({ textContent }) => textContent === label).map((made) => made.getAttribute("class")).sort();
  assert.deepEqual([drawn("@bob"), drawn("PlansWith @bob")], [["thread-link", "thread-link pair"], ["thread-link pair"]]);
  // A group says who else sits there, and how many more it leaves out: two of one title are told apart.
  assert.deepEqual(drawn("WeekWith @bob and 2 more"), ["thread-link"]);
  // Also where its title is somebody's name: who sits there is said beside it all the same.
  assert.deepEqual(drawn("@bobWith @bob"), ["thread-link"]);
  assert.ok(asked("shared_thread.list").every((args) => Object.keys(args).length === 0));
  await press("Garden", list);
  assert.equal(heading(), "Garden");
  await press("Show archived", list);
  assert.deepEqual(["@bob", "Attic"].map((label) => labels().includes(label)), [false, true]);
});

test("two of a person's own threads that are titled alike say when each was begun", async () => {
  const at = (minute: number) => idAt("thr", Date.UTC(2026, 11, 3, 10, minute));
  const own = (id: string, more: Json) => ({ id, kind: "workspace", title: "Plans", archived: false, at: 1, ...more });
  const threads = [own(at(1), {}), own(at(2), {}), own(at(3), { title: "Week" }), own(at(4), { kind: "crew", member: "Ada" }), own(at(5), { kind: "crew", member: "Ada" }), own(at(6), { kind: "crew", member: "Bo" })];
  const { body } = await opened(1200, { "thread.list": ({ archived }: Json) => ({ threads: { threads: archived ? [] : threads } }) });
  const groups = (body.classed("threads")[0] as Page).classed("thread-group");
  const said = ["Your threads", "With your crew"].map((title) => groups.find((group) => group.tagged("h2")[0]?.textContent === title)?.classed("thread-link").map((row) => row.classed("begun")[0]?.textContent));
  assert.deepEqual(said.map((rows) => rows?.map((words) => words && asRead(words))), [[asRead(`Begun ${begun(at(1))}`), asRead(`Begun ${begun(at(2))}`), undefined], [asRead(`Begun ${begun(at(4))}`), asRead(`Begun ${begun(at(5))}`), undefined]]);
});

test("groups that read alike in the list say when each was begun, and no other thread does", async () => {
  const at = (minute: number) => idAt("sth", Date.UTC(2026, 11, 3, 10, minute));
  const sits = (thread: string, more: Json) => ({ thread, kind: "group", seated: 1, others: [], archived: false, aqua_listens: true, ...more });
  const plans = { title: "Plans", seated: 5, others: [OTHER_PERSON] };
  const threads = [sits(at(1), plans), sits(at(2), plans), sits(at(3), { ...plans, seated: 4 }), sits(at(4), { title: "Alone" }), sits(at(5), { title: "Alone" }), sits(at(6), { kind: "pair", title: "Plans", seated: 2, others: [OTHER_PERSON] })];
  // Two that were begun in one second, and in one millisecond.
  const [same, twin] = [at(7), at(7).replace(/.{4}$/, "0000")] as [string, string];
  threads.push(sits(same, { title: "Same" }), sits(twin, { title: "Same" }));
  const { body, heading, reading } = await opened(1200, { "shared_thread.list": { threads: { threads, more: false } }, "shared_thread.everyone": { everyone: { people: [{ person: OTHER_PERSON, name: "bob" }], more: false } } });
  const list = body.classed("threads")[0] as Page;
  const rows = () => (list.classed("thread-group").find((group) => group.tagged("h2")[0]?.textContent === "Shared threads") as Page).classed("thread-link");
  const beside = () => rows().map((row) => row.tagged("small").map(({ textContent }) => textContent).join(" · "));
  assert.deepEqual(beside(), [`With @bob and 3 more · Begun ${begun(at(1))}`, `With @bob and 3 more · Begun ${begun(at(2))}`, "With @bob and 2 more", `Begun ${begun(at(4))}`, `Begun ${begun(at(5))}`, "With @bob", `Begun ${begun(at(7))} (2 of 2)`, `Begun ${begun(at(7))} (1 of 2)`].map(asRead));
  assert.equal(new Set(rows().map((row) => row.textContent)).size, 8);
  // A row is called by all that stands in it, so nothing says that once more: it has no title of its own, which would describe it, and is described by what it shows in no words alone. Its whole title is at the title, which is cut short.
  assert.deepEqual(rows().map((row) => [row.getAttribute("title"), row.classed("thread-title")[0]?.getAttribute("title"), row.described]), [["Plans", null], ["Plans", null], ["Plans", null], ["Alone", null], ["Alone", null], ["Plans", "Between the two of you"], ["Same", null], ["Same", null]].map(([title, described]) => [null, title, described]));
  // And it is the thread that its press opens.
  rows()[1]?.click();
  await settle();
  assert.deepEqual([heading(), reading().filter(({ stream }) => stream === "thread.events").at(-1)?.args], ["Plans", { thread: at(2) }]);
});

test("a thread is read by the name right after its own, which is a name of a thread whatever its own ends in", async () => {
  const [head, next] = ["thr_01a09fee-045b-770b", "thr_01a09fee-045b-770c"];
  for (const [thread, before] of [[`${head}-b745-a62792bb87ff`, `${head}-b745-a62792bb8800`], [`${head}-9fff-ffffffffffff`, `${head}-a000-000000000000`], [`${head}-bfff-ffffffffffff`, `${next}-8000-000000000000`], ["thr_01a09fee-045b-7fff-bfff-ffffffffffff", "thr_01a09fee-045c-7000-8000-000000000000"]] as [string, string][]) {
    const kernel = new FakeKernel({ "thread.list": { threads: { threads: [] } } });
    const threads = new Threads({ kernel: kernel.as, people: new People(kernel.as) } as unknown as Ground, () => {});
    threads.show({ page: "thread", thread });
    await settle();
    assert.equal(kernel.asked("thread.list")[0]?.before, before);
  }
});

test("a thread that was put away is called by its title, brought back where it is open, and then stands among those in use", async () => {
  const own = THREAD.replace("8798", "8799");
  const attic: Json = { thread: SHARED, kind: "group", title: "Attic", seated: 1, others: [], archived: true, aqua_listens: true };
  const cellar: Json = { id: own, kind: "workspace", title: "Cellar", archived: true, at: 1 };
  const answers: Record<string, unknown> = {
    "shared_thread.list": { threads: { threads: [attic], more: false } },
    "shared_thread.update": { updated: { thread: SHARED } },
    "thread.list": { threads: { threads: [cellar] } },
    "thread.update": { updated: { thread: { ...cellar, archived: false } } },
  };
  const { body, press, heading, asked } = await opened(1200, answers);
  const list = body.classed("threads")[0] as Page;
  const labels = () => list.classed("thread-link").map(({ textContent }) => textContent);
  const manage = () => body.classed("manage")[0] as Page;
  for (const [title, op, thread] of [["Attic", "shared_thread.update", SHARED], ["Cellar", "thread.update", own]] as const) {
    await press("Show archived", list);
    await press(title, list);
    // Whichever of the two is listed, it is there as long as it is open, and nobody is offered a title nobody gave it.
    if (title === "Attic") await press("Show active", list);
    assert.ok(labels().includes(title));
    assert.ok(labels().every((label) => !label.startsWith("Shared thread")));
    await press(title, list);
    assert.deepEqual([heading(), manage().tagged("input")[0]?.value], [title, title]);
    assert.throws(() => manage().button("Archive"));
    attic.archived = cellar.archived = false;
    await press("Unarchive", manage());
    assert.deepEqual([asked(op), heading()], [[{ thread, archived: false }], title]);
    assert.ok(list.button("Show archived"));
    await press("Today", list);
    assert.ok(labels().includes(title));
    // Put away again, it is in the list no more, and today's thread is open.
    await press(title, list);
    attic.archived = cellar.archived = true;
    answers["thread.list"] = { threads: { threads: [] } };
    await press("Archive", manage());
    assert.deepEqual([asked(op).at(-1), heading(), labels()], [{ thread, archived: true }, "Today", ["Today"]]);
    answers["thread.list"] = { threads: { threads: [cellar] } };
  }
});

test("a second press while a thread is being brought back asks for nothing, and leaves its person in it", async () => {
  const answered = later<unknown>();
  const attic = { thread: SHARED, kind: "group", title: "Attic", seated: 1, others: [], archived: true, aqua_listens: false };
  const { body, press, heading, asked, turns } = await opened(1200, { "shared_thread.list": { threads: { threads: [attic], more: false } }, "shared_thread.update": answered.promise });
  const list = body.classed("threads")[0] as Page;
  await press("Show archived", list);
  await press("Attic", list);
  const manage = body.classed("manage")[0] as Page;
  const back = manage.button("Unarchive");
  back.click();
  back.click();
  await turns();
  assert.deepEqual([back.disabled, back.textContent], [true, "Unarchive"]);
  attic.archived = false;
  answered.resolve({ updated: { thread: SHARED } });
  await turns();
  assert.deepEqual([asked("shared_thread.update"), heading(), back.textContent, back.disabled], [[{ thread: SHARED, archived: false }], "Attic", "Archive", false]);
});

test("a change is told to whichever page of the thread is open once it is answered, and takes nobody away from where they went meanwhile", async () => {
  const answered = later<unknown>();
  const attic = { thread: SHARED, kind: "group", title: "Attic", seated: 1, others: [], archived: true, aqua_listens: false };
  const answers: Record<string, unknown> = { "shared_thread.list": { threads: { threads: [attic], more: false } }, "shared_thread.update": answered.promise };
  const { body, press, heading, asked, turns } = await opened(1200, answers);
  const list = body.classed("threads")[0] as Page;
  const manage = () => body.classed("manage")[0] as Page;
  const away = () => manage().tagged("button").find(({ textContent }) => textContent === "Archive" || textContent === "Unarchive") as Page;
  await press("Show archived", list);
  await press("Attic", list);
  await press("Unarchive", manage());
  await press("Today", list);
  await press("Attic", list);
  // Its page is another one, and says that the same change is on its way.
  assert.deepEqual([away().textContent, away().disabled], ["Unarchive", true]);
  attic.archived = false;
  answered.resolve({ updated: { thread: SHARED } });
  await turns();
  assert.deepEqual([heading(), away().textContent, away().disabled, asked("shared_thread.update").length], ["Attic", "Archive", false, 1]);

  const slow = later<unknown>();
  answers["shared_thread.update"] = slow.promise;
  await press("Archive", manage());
  await press("Files");
  attic.archived = true;
  slow.resolve({ updated: { thread: SHARED } });
  await turns();
  assert.equal(heading(), "Files");
});

test("whether one's Aqua listens in a shared thread is one box that shows how it stands at the home, whichever page of the thread asked, and a change that was refused is not shown as made", async () => {
  const [on, off] = [later<unknown>(), later<unknown>()];
  const answers: Record<string, unknown> = { ...inGarden(), "shared_thread.update": on.promise };
  const at = await opened(1200, answers);
  const { open } = composer(at);
  const box = () => (at.body.classed("manage")[0] as Page).tagged("input").find((made) => made.getAttribute("type") === "checkbox") as Page & { checked: boolean };
  const press = async () => {
    box().checked = !box().checked;
    box().dispatch("change");
    await at.turns();
  };
  const stands = () => [box().checked, box().disabled];
  await open("Garden");
  assert.deepEqual(stands(), [false, false]);
  await press();
  assert.deepEqual(stands(), [false, true]);
  // Its person leaves and comes back before the home answers: the box of that page is told.
  await open("Today");
  await open("Garden");
  assert.deepEqual(stands(), [false, true]);
  answers["shared_thread.list"] = { threads: { threads: [{ ...garden, aqua_listens: true }], more: false } };
  on.resolve({ updated: { thread: SHARED } });
  await at.turns();
  assert.deepEqual([stands(), at.asked("shared_thread.update")], [[true, false], [{ thread: SHARED, aqua_listens: true }]]);
  answers["shared_thread.update"] = off.promise;
  await press();
  off.resolve(undefined);
  await at.turns();
  assert.deepEqual([stands(), (at.body.classed("manage")[0] as Page).classed("trouble")[0]?.textContent], [[true, false], "No shared_thread.update."]);
});

test("how the thread that is open stands is read again once a home that was out of reach is back, and nothing is asked of what was said before", async () => {
  const mine = { id: THREAD.replace("8798", "8799"), kind: "workspace", title: "Move the blog", archived: false, at: 1 };
  const answers: Record<string, unknown> = { ...inGarden(), "thread.list": { threads: { threads: [mine] } } };
  const at = await opened(1200, answers);
  const { open } = composer(at);
  const manage = () => at.body.classed("manage")[0] as Page;
  const box = () => manage().tagged("input").find((made) => made.getAttribute("type") === "checkbox") as Page & { checked: boolean };
  const away = () => manage().tagged("button").find(({ textContent }) => textContent === "Archive" || textContent === "Unarchive") as Page;
  for (const [title, op, now, says] of [
    ["Garden", "shared_thread.list", { threads: { threads: [{ ...garden, title: "Orchard", archived: true, aqua_listens: true }], more: false } }, "Orchard"],
    ["Move the blog", "thread.list", { threads: { threads: [{ ...mine, title: "Move the shop", archived: true }] } }, "Move the shop"],
  ] as const) {
    await open(title);
    assert.deepEqual([at.heading(), away().textContent, away().disabled], [title, "Archive", false]);
    at.home("lost");
    assert.equal(away().disabled, true);
    // Somebody changes it from another device, and this one is back before the home has answered.
    const held = later<unknown>();
    answers[op] = held.promise;
    at.home("live");
    await at.turns();
    assert.deepEqual([at.heading(), away().disabled, op === "shared_thread.list" ? box().disabled : true], [title, true, true]);
    held.resolve(now);
    await at.turns();
    assert.deepEqual([at.heading(), away().textContent, away().disabled], [says, "Unarchive", false]);
    if (op === "shared_thread.list") assert.deepEqual([box().checked, box().disabled], [true, false]);
  }
  // Where it could not be read it stays as it was, and is not asked anything of before it was.
  at.home("lost");
  answers["thread.list"] = undefined;
  at.home("live");
  await at.turns();
  assert.deepEqual([at.heading(), away().disabled], ["Move the shop", true]);
  answers["thread.list"] = { threads: { threads: [mine] } };
  await at.press("Try again", at.body.classed("threads")[0] as Page);
  assert.deepEqual([at.heading(), away().textContent, away().disabled], ["Move the blog", "Archive", false]);
});

test("reading on in the list while a home that is back says how the threads stand ends nothing of that", async () => {
  const mine = (nth: number) => ({ id: THREAD.replace("8798", `879${nth}`), kind: "workspace", title: `Work ${nth}`, archived: false, at: 1 });
  const slow = later<unknown>();
  const answers: Record<string, unknown> = { ...inGarden(), "thread.list": { threads: { threads: [mine(2)], next: mine(2).id } } };
  const at = await opened(1200, answers);
  await composer(at).open("Garden");
  const box = () => (at.body.classed("manage")[0] as Page).tagged("input").find((made) => made.getAttribute("type") === "checkbox") as Page & { checked: boolean };
  answers["shared_thread.list"] = slow.promise;
  at.home("lost");
  at.home("live");
  await at.turns();
  answers["thread.list"] = { threads: { threads: [mine(1)] } };
  await at.press("Older");
  assert.deepEqual([at.body.button("Work 1") !== undefined, box().checked, box().disabled], [true, false, true]);
  slow.resolve({ threads: { threads: [{ ...garden, title: "Orchard", aqua_listens: true }], more: false } });
  await at.turns();
  assert.deepEqual([at.heading(), box().checked, box().disabled], ["Orchard", true, false]);
});

test("whether one's Aqua listens is not said where it is not known", async () => {
  const listed = later<unknown>();
  const at = await opened(1200, { ...inGarden(), "shared_thread.list": listed.promise, "shared_thread.create": { created: { thread: SHARED } }, "shared_thread.pair": { paired: { thread: SHARED } }, "shared_thread.everyone": { everyone: { people: [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }], more: false } } });
  const folded = at.body.classed("new-thread")[0] as Page & { open: boolean };
  folded.open = true;
  folded.dispatch("toggle");
  await at.turns();
  const [kind, whom] = [folded.tagged("select")[0], folded.tagged("select").find((made) => made.getAttribute("aria-label") === "With whom")] as [Page, Page];
  kind.value = "pair";
  kind.dispatch("change");
  whom.value = OTHER_PERSON;
  whom.dispatch("change");
  await at.press("New thread", folded);
  const label = () => (at.body.classed("manage")[0] as Page).tagged("label").find(({ textContent }) => textContent.startsWith("Your Aqua listens here"));
  assert.equal(label()?.hidden, true);
  listed.resolve({ threads: { threads: [{ ...garden, kind: "pair", aqua_listens: true }], more: false } });
  await at.turns();
  assert.deepEqual([label()?.hidden, (label()?.tagged("input")[0] as Page & { checked: boolean }).checked], [false, true]);
});

test("a thread that was opened before the list was read says its title and how it stands once it is, and keeps what somebody types as its title", async () => {
  const bob = "usr_01a09fee-045b-770b-b745-a62792bb8790";
  const attic = { thread: SHARED, kind: "pair", title: "Attic", seated: 2, others: [bob], archived: true, aqua_listens: false };
  const answers: Record<string, unknown> = {
    "shared_thread.pair": { paired: { thread: SHARED } },
    "shared_thread.everyone": { everyone: { people: [{ person: ME, name: "me" }, { person: bob, name: "bob" }], more: false } },
    "shared_thread.update": { updated: { thread: SHARED } },
  };
  for (const typed of [undefined, "Loft"]) {
    const listed = later<unknown>();
    const { body, press, heading, turns, asked } = await opened(1200, { ...answers, "shared_thread.list": listed.promise });
    const folded = body.classed("new-thread")[0] as Page & { open: boolean };
    folded.open = true;
    folded.dispatch("toggle");
    await turns();
    const [kind, whom] = [folded.tagged("select")[0], folded.tagged("select").find((made) => made.getAttribute("aria-label") === "With whom")] as [Page, Page];
    kind.value = "pair";
    kind.dispatch("change");
    whom.value = bob;
    whom.dispatch("change");
    await press("New thread", folded);
    const manage = body.classed("manage")[0] as Page;
    const title = manage.tagged("input")[0] as Page;
    const button = () => manage.tagged("button")[1] as Page;
    // Whether it is put away is not known: nothing can be asked of that yet, and neither is said.
    assert.deepEqual([heading(), title.value, button().textContent, button().disabled], ["@bob", "", "Archive or unarchive", true]);
    if (typed !== undefined) title.value = typed;
    // The list is turned meanwhile, and read anew for that: what the first reading would have said is not lost with it.
    if (typed !== undefined) await press("Show archived", body.classed("threads")[0] as Page);
    listed.resolve({ threads: { threads: [attic], more: false } });
    await turns();
    assert.deepEqual([heading(), title.value, button().textContent, button().disabled], ["Attic", typed ?? "Attic", "Unarchive", false]);
    assert.deepEqual(asked("shared_thread.update"), []);
  }
});

test("a shared thread that is open and not read yet is in the list with no part of its id, and is called by its title once it was read", async () => {
  page();
  const sits = { thread: SHARED, kind: "group", title: "Attic", seated: 1, others: [], archived: true, aqua_listens: true };
  const kernel = new FakeKernel({ "thread.list": { threads: { threads: [] } }, "shared_thread.list": { threads: { threads: [sits], more: false } } });
  const threads = new Threads({ kernel: kernel.as, people: new People(kernel.as), go() {} } as unknown as Ground, () => {});
  const links = () => (threads.element as unknown as Page).classed("thread-link").map(({ textContent }) => textContent);
  threads.show({ page: "thread", thread: SHARED });
  assert.deepEqual(links(), ["Today", "Shared thread"]);
  await threads.read();
  assert.deepEqual(links(), ["Today", "Attic"]);
  // It was put away: with another open it is not among those in use.
  threads.show({ page: "thread" });
  assert.deepEqual(links(), ["Today"]);
});

test("what one of the two readings of the list says counts whatever became of the other, in the list and in a thread that is open, and the one that failed is read again", async () => {
  const bob = "usr_01a09fee-045b-770b-b745-a62792bb8790";
  const attic = { thread: SHARED, kind: "pair", title: "Attic", seated: 2, others: [bob], archived: true, aqua_listens: false };
  const listed = later<unknown>();
  const answers: Record<string, unknown> = {
    "thread.list": undefined,
    "shared_thread.list": listed.promise,
    "shared_thread.pair": { paired: { thread: SHARED } },
    "shared_thread.everyone": { everyone: { people: [{ person: ME, name: "me" }, { person: bob, name: "bob" }], more: false } },
  };
  const { body, press, heading, turns } = await opened(1200, answers);
  const list = body.classed("threads")[0] as Page;
  const folded = list.classed("new-thread")[0] as Page & { open: boolean };
  folded.open = true;
  folded.dispatch("toggle");
  await turns();
  const [kind, whom] = [folded.tagged("select")[0], folded.tagged("select").find((made) => made.getAttribute("aria-label") === "With whom")] as [Page, Page];
  kind.value = "pair";
  kind.dispatch("change");
  whom.value = bob;
  whom.dispatch("change");
  await press("New thread", folded);
  listed.resolve({ threads: { threads: [attic], more: false } });
  await turns();
  const manage = body.classed("manage")[0] as Page;
  const missing = () => list.children.filter((part): part is Page => typeof part !== "string" && part.getAttribute("class") === "trouble").map(({ textContent }) => textContent).join();
  assert.deepEqual([heading(), manage.tagged("input")[0]?.value, manage.button("Unarchive").disabled, missing()], ["Attic", "Attic", false, "Your own threads couldn’t be read. No thread.list."]);
  answers["thread.list"] = { threads: { threads: [{ id: THREAD.replace("8798", "8799"), kind: "workspace", title: "Move the blog", archived: false, at: 1 }] } };
  await press("Try again", list);
  assert.ok(list.button("Move the blog"));
  assert.deepEqual([missing(), list.children.filter((part) => typeof part !== "string" && part.getAttribute("class") === "acts").map(({ textContent }: any) => textContent)], ["", [""]]);
});

test("reading on in one's own threads ends no reading of the shared ones, and each part that failed is read again by itself", async () => {
  const name = (nth: number) => THREAD.replace("8798", nth.toString(16).padStart(4, "0"));
  const work = (nth: number) => ({ id: name(nth), kind: "workspace", title: `Work ${nth}`, archived: false, at: 1 });
  const garden = { thread: SHARED, kind: "group", title: "Garden", seated: 1, others: [], archived: false, aqua_listens: false };
  const held = later<unknown>();
  const older = { threads: { threads: [work(1)], next: name(1) } };
  const kernel = new FakeKernel({ "thread.unread": { unread: { threads: [], more: false } }, "thread.list": ({ before }: Json) => (before === name(1) ? { threads: { threads: [] } } : before ? older : { threads: { threads: [work(2)], next: name(2) } }), "shared_thread.list": held.promise });
  page();
  const threads = new Threads({ kernel: kernel.as, people: new People(kernel.as), go() {} } as unknown as Ground, () => {});
  const list = threads.element as unknown as Page;
  const turns = async () => {
    for (let turn = 0; turn < 5; turn++) await settle();
  };
  const links = () => list.classed("thread-link").map(({ textContent }) => textContent);
  const reading = threads.read();
  await turns();
  list.button("Older").click();
  await turns();
  assert.deepEqual(links(), ["Today", "Work 2", "Work 1"]);
  // The shared ones were asked for before that, and are listed as they come.
  held.resolve({ threads: { threads: [garden], more: false } });
  await reading;
  assert.deepEqual(links(), ["Today", "Work 2", "Work 1", "Garden"]);

  kernel.answers["shared_thread.list"] = undefined;
  await threads.read();
  assert.match(list.textContent, /The threads you share couldn’t be read\. There is no shared_thread\.list here\./);
  const asked = kernel.asked("thread.list").length;
  kernel.answers["shared_thread.list"] = { threads: { threads: [{ ...garden, title: "Orchard" }], more: false } };
  // Reading on meanwhile does not take the way back to the part that is missing.
  list.button("Older").click();
  await turns();
  list.button("Try again").click();
  await turns();
  assert.deepEqual([links(), kernel.asked("thread.list").length], [["Today", "Work 2", "Work 1", "Orchard"], asked + 1]);
  assert.doesNotMatch(list.textContent, /couldn’t be read/);
});

/** The home of a test whose clock stands still, and the lists that were not as they were a second ago. */
async function ticking(t: TestContext, answers: Record<string, unknown>) {
  t.mock.timers.enable({ apis: ["Date", "setTimeout"], now: day * 86_400_000 + 40_000_000 });
  const at = await opened(1200, answers);
  const tick = async (ms = 1_000) => (t.mock.timers.tick(ms), at.turns());
  await tick();
  return { ...at, tick, moves: async () => (await at.moves(), tick()) };
}
const OWN_NAME = (nth: number) => THREAD.replace("8798", nth.toString(16).padStart(4, "0"));
const work = (nth: number, more: Json = {}) => ({ id: OWN_NAME(nth), kind: "workspace", title: `Work ${nth}`, archived: false, at: 1, ...more });
/** A person's own threads as a home lists them, the newest first and so many at once. */
const listing = (most: number, all: () => Json[]) => ({ before, archived = false }: Json) => {
  const from = all().filter((thread) => thread.archived === archived && (before === undefined || thread.id < before)).sort((one, other) => (one.id < other.id ? 1 : -1));
  return { threads: { threads: from.slice(0, most), ...(from.length > most && { next: from[most - 1]?.id }) } };
};
const titles = (list: Page) => list.classed("thread-title").map(({ textContent }) => textContent);

test("what others make, title and change of who sits where is in the strip and at the open thread by itself, once a second however much it is", async (t) => {
  const answers = inGarden();
  const at = await ticking(t, answers);
  const { type, open, stands } = composer(at);
  const list = at.body.classed("threads")[0] as Page;
  const reads = () => at.asked("shared_thread.list").length;
  await open("Garden");
  type("half a thought");
  const [before, seats] = [reads(), at.asked("shared_thread.people").length];
  // Somebody else titles it, gives a third a seat, and begins another with this person.
  const orchard = { ...garden, title: "Orchard", seated: 3, others: [OTHER_PERSON, fixtureId("usr", 3)] };
  answers["shared_thread.list"] = { threads: { threads: [orchard, { ...garden, thread: SHARED.replace("8798", "8790"), title: "Plans for spring" }], more: false } };
  await at.moves();
  assert.deepEqual([at.heading(), titles(list).filter((title) => /Orchard|Garden|Plans/.test(title))], ["Orchard", ["Orchard", "Plans for spring"]]);
  // Who sits in the open one is read anew, and what is written there stays.
  assert.deepEqual([reads(), at.asked("shared_thread.people").length, stands()[0]], [before + 1, seats + 1, "half a thought"]);
  // A hundred changes at once are read once, or twice where the first was heard by itself.
  for (let change = 0; change < 100; change++) await at.says({ t: "ev", id: at.reading().find(({ stream }) => stream === "thread.changes")?.id, seq: "9", data: { item: { refresh: false, data: { change: 9 } } } });
  await at.tick();
  await at.tick(10_000);
  assert.ok(reads() <= before + 3, String(reads() - before));
  // Back in reach, and in a new session, it is read and told of anew.
  at.home("lost");
  at.home("live", { epoch: 2 });
  await at.tick();
  answers["shared_thread.list"] = { threads: { threads: [{ ...orchard, title: "Meadow" }], more: false } };
  await at.moves();
  assert.equal(at.heading(), "Meadow");
});

test("a title that is given and taken back while the list is being read is the one that stands", async (t) => {
  const answers = inGarden();
  const at = await ticking(t, answers);
  await composer(at).open("Garden");
  const farm = later<unknown>();
  answers["shared_thread.list"] = farm.promise;
  await at.moves();
  // Two more changes, the last of them back to what it was, before that reading is answered with the one between.
  answers["shared_thread.list"] = { threads: { threads: [garden], more: false } };
  await at.moves();
  await at.moves();
  farm.resolve({ threads: { threads: [{ ...garden, title: "Farm" }], more: false } });
  await at.turns();
  await at.tick();
  assert.deepEqual([at.heading(), titles(at.body.classed("threads")[0] as Page).includes("Garden")], ["Garden", true]);
});

test("a thread that is open is as the home has it, also once its row is in none of the pages that are shown", async (t) => {
  let all = [work(9, { kind: "crew", member: "ada", title: "Maps" }), work(8), work(7)];
  const at = await ticking(t, { "thread.list": listing(2, () => all), ...withTom() });
  const { open, words, type } = composer(at);
  const list = at.body.classed("threads")[0] as Page;
  const says = () => [at.heading(), (at.body.classed("manage")[0] as Page).tagged("button").map(({ textContent }) => textContent).filter((label) => /^(Archive|Unarchive)$/.test(label))[0], words().getAttribute("placeholder")];
  await open("Maps (Ada)");
  type("half a thought");
  assert.deepEqual(says(), ["Maps", "Archive", "Say something to Ada"]);
  // Put away, titled anew and without the one it was with, all on another device: whoever is the Aqua answers there.
  all = [work(9, { kind: "crew", member: "ada", title: "New maps", archived: true, retired: true }), work(8), work(7)];
  await at.moves();
  assert.deepEqual([says(), titles(list).includes("New maps"), words().value], [["New maps", "Unarchive", "Say something to Tom Hagen"], false, "half a thought"]);
  // Pushed off the page by newer ones.
  await open("Work 7");
  all = [work(12), work(11), work(8), work(7, { title: "Taxes" })];
  await at.moves();
  assert.deepEqual([at.heading(), titles(list)], ["Taxes", ["Today", "Work 12", "Work 11"]]);
});

test("the list is as long after a change as its person read it, with what is new in it whichever is answered first, and the keyboard stays where it is", async (t) => {
  for (const first of ["what is new", "Older"]) {
    t.mock.timers.reset();
    let all = [work(3), work(2), work(1)];
    const held = [later<unknown>(), later<unknown>()];
    const answers: Record<string, unknown> = {};
    const lists = listing(1, () => all);
    answers["thread.list"] = lists;
    const at = await ticking(t, answers);
    const list = at.body.classed("threads")[0] as Page;
    await at.press("Older", list);
    assert.deepEqual(titles(list), ["Today", "Work 3", "Work 2"]);
    (list.button("Work 2") as Page).focus();
    // One more is begun elsewhere, and Older is pressed while the list is read for that, or just before.
    const answer = (nth: number) => async (args: Json) => (await held[nth]?.promise, lists(args));
    answers["thread.list"] = answer(0);
    if (first === "Older") void at.press("Older", list);
    all = [work(4), ...all];
    await at.moves();
    answers["thread.list"] = answer(1);
    if (first !== "Older") await at.press("Older", list);
    held[1]?.resolve(undefined);
    await at.turns();
    held[0]?.resolve(undefined);
    await at.turns();
    await at.tick();
    assert.deepEqual([titles(list).slice(0, 4), (document.activeElement as unknown) === list.button("Work 2")], [["Today", "Work 4", "Work 3", "Work 2"], true], first);
  }
});

test("what had the keyboard as a card came has it again once that is gone, and nothing has it that its person had left by then", async () => {
  const at = await opened();
  const { words } = composer(at);
  const send = at.body.button("Send");
  const has = () => document.activeElement as unknown;
  for (const after of [false, true]) {
    words().focus();
    // One card, and another behind it.
    for (let nth = 0; nth < 2; nth++) {
      isTaken(after);
      await at.turns();
      assert.equal(has(), document.body, "nothing is taken from the card");
      comesToFront(true);
      assert.equal(has(), words());
    }

    // They pressed beside the box, or left it by Escape, and then the card came.
    for (const ends of ["mouseup", "keyup"]) {
      words().focus();
      Object.assign(document, { activeElement: document.body });
      words().dispatch("focusout");
      happensOn(ends);
      comesToFront(false);
      comesToFront(true);
      assert.equal(has(), document.body, ends);
    }

    // They left the page by Tab, and come in again at its other end. A Tab that led to something on the page is another.
    for (const [{ key, ...held }, isKept] of [[{ key: "Tab" }, false], [{ key: "Tab", ctrlKey: true }, true], [{ key: "a" }, true]] as [{ key: string; ctrlKey?: true }, boolean][]) {
      send.focus();
      happensOn("keydown", { key, ...held });
      isTaken(after);
      comesToFront(true);
      assert.equal(has(), isKept ? send : document.body, key);
    }
    happensOn("keydown", { key: "Tab" });
    words().focus();
    isTaken(after);
    comesToFront(true);
    assert.equal(has(), words());

    // They pressed beside the box, and let go of it off the page, where nothing tells of that.
    words().focus();
    happensOn("mousedown");
    Object.assign(document, { activeElement: document.body });
    words().dispatch("focusout");
    isTaken(after);
    comesToFront(true);
    assert.equal(has(), document.body);
    // In the box itself a press takes nothing from it, as of whoever marks a word and goes off the page with that.
    words().focus();
    for (const does of ["mousedown", "pointermove"]) happensOn(does);
    isTaken(after);
    comesToFront(true);
    assert.equal(has(), words());

    // They come back by a press: what they press has the keyboard, and no more than that.
    isTaken(after);
    happensOn("pointerdown");
    comesToFront(true);
    assert.equal(has(), document.body);
  }

  // Another window has the keyboard, and a browser keeps what has it here, until a card comes meanwhile: of that nothing is told.
  for (const comes of [false, true]) {
    words().focus();
    words().dispatch("focusout");
    comesToFront(false);
    if (comes) Object.assign(document, { activeElement: document.body });
    comesToFront(true);
    assert.equal(has(), words());
  }
  // What got it here meanwhile keeps it.
  words().dispatch("focusout");
  comesToFront(false);
  send.focus();
  comesToFront(true);
  assert.equal(has(), send);
});

test("while the page has not the focus, neither one that opens nor a list that is drawn anew takes it, and what was at hand has it once the page does", async (t) => {
  let all = [work(2), work(1)];
  const at = await ticking(t, { "thread.list": listing(9, () => all) });
  const [list, main, rail] = ["threads", "page", "rail"].map((name) => at.body.classed(name)[0]) as [Page, Page, Page];
  (list.button("Work 1") as Page).focus();
  comesToFront(false);
  // Twice, so that what is at hand is another each time.
  for (const nth of [3, 4]) {
    all = [work(nth), ...all];
    await at.moves();
    // The row it was at is another by now, and that one does not take it.
    assert.deepEqual([titles(list)[1], document.activeElement === document.body], [`Work ${nth}`, true]);
  }
  comesToFront(true);
  assert.equal(document.activeElement, list.button("Work 1"));
  comesToFront(false);
  await at.press("Files", rail);
  assert.deepEqual([at.heading(), document.activeElement === (main as unknown)], ["Files", false]);
  comesToFront(true);
  assert.equal(document.activeElement, main);
});

test("who sits in a large group is read whole as somebody may have come or gone, though its row says the same: in the hint at the head, and in the list of them", async (t) => {
  const people = Array.from({ length: 10 }, (_, nth) => fixtureId("usr", nth + 10));
  const group = { ...garden, seated: 10, others: people.slice(0, 8) };
  const answers: Record<string, unknown> = { "shared_thread.list": { threads: { threads: [group], more: false } }, "shared_thread.people": { people: { people: [ME, ...people.slice(0, 9)], more: false } } };
  const at = await ticking(t, answers);
  await composer(at).open("Garden");
  const hint = () => at.body.classed("seated")[0]?.getAttribute("title") ?? "";
  const tail = (nth: number) => (people[nth] as string).slice(-4);
  assert.deepEqual([hint().includes(tail(8)), hint().includes(tail(9))], [true, false]);
  // The ninth of the others left, and another came in their place.
  answers["shared_thread.people"] = { people: { people: [ME, ...people.slice(0, 8), people[9]], more: false } };
  await at.moves();
  assert.deepEqual([hint().includes(tail(8)), hint().includes(tail(9))], [false, true]);
  const manage = at.body.classed("manage")[0] as Page & { open: boolean };
  manage.open = true;
  manage.dispatch("toggle");
  await at.turns();
  // A press that waits for its second is not taken back by a change that nobody came or went by, and whom one may add stays there.
  await at.press("Leave", manage);
  await at.moves();
  assert.ok(manage.button("Leave: press again"));
  answers["shared_thread.people"] = { people: { people: [ME, ...people.slice(0, 9)], more: false } };
  await at.moves();
  assert.deepEqual([hint().includes(tail(8)), manage.textContent.includes(tail(8)), manage.textContent.includes(tail(9))], [true, true, false]);
  // One whose row names all who sit there is not read again where that is as it was.
  answers["shared_thread.list"] = { threads: { threads: [{ ...garden, seated: 2 }], more: false } };
  await at.moves();
  manage.open = false;
  const before = at.asked("shared_thread.people").length;
  await at.moves();
  assert.equal(at.asked("shared_thread.people").length, before);
});

test("the row of the thread that is open is part of each reading: one that is answered late is read once more, though nothing else happens", async (t) => {
  let all = [work(9, { kind: "crew", member: "ada", title: "Maps" }), work(8)];
  const lists = listing(50, () => all);
  const answers: Record<string, unknown> = { "thread.list": lists, ...withTom() };
  const at = await ticking(t, answers);
  const { open, words, type } = composer(at);
  await open("Maps (Ada)");
  type("half a thought");
  // It is put away elsewhere, and the row of that is on its way as it is titled once more and its member retired.
  all = [work(9, { kind: "crew", member: "ada", title: "First save", archived: true }), work(8)];
  const held = later<unknown>();
  answers["thread.list"] = async (args: Json) => {
    const said = lists(args);
    if (args.archived) await held.promise;
    return said;
  };
  await at.moves();
  answers["thread.list"] = lists;
  all = [work(9, { kind: "crew", member: "ada", title: "Final save", archived: true, retired: true }), work(8)];
  await at.moves();
  held.resolve(undefined);
  await at.turns();
  await at.tick();
  assert.deepEqual([at.heading(), words().getAttribute("placeholder"), words().value], ["Final save", "Say something to Tom Hagen", "half a thought"]);
});

test("the thread of the day that somebody begins on another device is found while the strip shows those put away", async (t) => {
  for (const many of [0, 120]) {
    t.mock.timers.reset();
    const now = day * 86_400_000 + 40_000_000;
    const newer = Array.from({ length: many }, (_, nth) => ({ id: idAt("thr", now + 1000 + nth), kind: "workspace", title: `New ${nth}`, archived: false, at: 1 }));
    let all: Json[] = [...newer, work(3, { archived: true })];
    const at = await ticking(t, { "thread.list": listing(50, () => all) });
    const { type, stands } = composer(at);
    type("a draft");
    await at.press("Show archived", at.body.classed("threads")[0] as Page);
    const begun = idAt("thr", now);
    all = [{ id: begun, kind: "daily", day, title: "", archived: false, at: 1 }, ...all];
    await at.moves();
    assert.deepEqual([at.heading(), stands()[0], at.reading().filter(({ stream, args }) => stream === "thread.events" && args.thread === begun).length], ["Today", "a draft", 1], String(many));
    const asked = at.asked("thread.list").length;
    await at.moves();
    assert.ok(at.asked("thread.list").length - asked <= 2);
  }
});

test("a list that nobody tells of is read all the same", async () => {
  const untold = await opened(1200, { ...inGarden(), "thread.changes": "refused" });
  const list = untold.body.classed("threads")[0] as Page;
  assert.ok(titles(list).includes("Garden"));
  assert.match(list.textContent, /Too much is open\./);
});

/** The home of a test in which others write to this page's person, and that keeps how far they have seen it. */
async function written(t: TestContext, more: Record<string, unknown> = {}, width = 1200) {
  const [last, seen] = [new Map<string, number>(), new Map<string, number>()];
  const away = new Set<string>();
  const answers: Record<string, unknown> = {
    ...inGarden(),
    "thread.unread": () => ({ unread: { threads: [...last].filter(([thread, seq]) => seq > (seen.get(thread) ?? 0)).map(([thread, seq]) => ({ thread, seq, archived: away.has(thread) })), more: false } }),
    "thread.seen": ({ thread, seq }: Json) => (seen.set(thread, Math.max(seen.get(thread) ?? 0, seq)), { seen: {} }),
    ...more,
  };
  t.mock.timers.enable({ apis: ["Date", "setTimeout"], now: day * 86_400_000 + 40_000_000 });
  const at = await opened(width, answers);
  const tick = async (ms = 1_000) => (t.mock.timers.tick(ms), at.turns());
  await tick();
  const list = at.body.classed("threads")[0] as Page;
  const of = (thread: string) => at.reading().findLast(({ stream, args }) => stream === "thread.events" && args.thread === thread)?.id;
  return {
    ...at, answers, tick, away, seen, list,
    /** Has the home tell that the lists may be others, and the page read them. */
    moves: async () => (await at.moves(), tick()),
    /** Somebody else said it, and whoever reads the thread is sent it. */
    says(seq: number, thread = SHARED) {
      last.set(thread, seq);
      at.says({ t: "ev", id: of(thread), seq: String(seq), data: { message: { id: fixtureId("msg", seq), body: `Word ${seq}`, at: Date.now(), author: { person: OTHER_PERSON } } } });
    },
    /** Somebody else said it, and it is on its way still. */
    wrote: (seq: number, thread = SHARED) => void last.set(thread, seq),
    marked: () => [...list.classed("thread-link"), ...list.classed("thread-history")].filter((link) => link.classed("news").length === 1 && link.described?.startsWith("Unread")).map((link) => link.classed("thread-title")[0]?.textContent ?? link.textContent),
    tab: () => at.posted.filter((message) => message.t === "unread").map((message) => message.unread),
    told: () => at.asked("thread.seen"),
  };
}

test("what others said is marked in the strip and at the tab until it is in view in the window its person is at, and the home is told so once in ten seconds, and as they leave", async (t) => {
  const at = await written(t);
  const { open } = composer(at);
  assert.deepEqual([at.marked(), at.tab()], [[], []]);
  at.wrote(1);
  await at.moves();
  assert.deepEqual([at.marked(), at.tab()], [["Garden"], [true]]);
  // Opened behind another window it is not seen yet, and is once its person is back at this one.
  comesToFront(false);
  await open("Garden");
  at.says(1);
  assert.deepEqual([at.marked(), at.told()], [["Garden"], []]);
  comesToFront(true);
  await at.turns();
  assert.deepEqual([at.marked(), at.told(), at.tab()], [[], [{ thread: SHARED, seq: 1 }], [true, false]]);
  await at.moves();

  // What comes while they look at it is never marked. The home is told of the last of it, and not of each.
  for (const seq of [2, 3, 4]) {
    at.says(seq);
    await at.moves();
    assert.deepEqual([at.marked(), at.told().length], [[], 1]);
  }
  await at.tick(10_000);
  assert.deepEqual(at.told().slice(1), [{ thread: SHARED, seq: 4 }]);
  // As they leave it is told what was not told yet, and what comes after that is unread.
  await at.moves();
  at.says(5);
  await at.moves();
  await open("Move the blog");
  assert.deepEqual([at.told().slice(2), at.marked()], [[{ thread: SHARED, seq: 5 }], []]);
  at.wrote(6);
  await at.moves();
  assert.deepEqual([at.told().length, at.marked(), at.tab()], [3, ["Garden"], [true, false, true]]);
  // Nothing is told of a thread in which nothing was unread.
  at.seen.set(SHARED, 6);
  await at.moves();
  await open("Garden");
  at.says(6);
  await at.tick(20_000);
  assert.equal(at.told().length, 3);
});

test("what is behind the canvas, under the list of threads, or below what their person reads is not seen", async (t) => {
  const at = await written(t);
  const { open } = composer(at);
  at.wrote(1);
  await at.moves();
  await open("Garden");
  await at.press("Hide messages");
  at.says(1);
  await at.turns();
  assert.deepEqual(at.told(), []);
  const said = at.body.classed("said")[0] as Page;
  Object.assign(said, { scrollHeight: 900, scrollTop: 0, clientHeight: 300 });
  await at.press("Show messages");
  assert.deepEqual(at.told(), []);
  Object.assign(said, { scrollTop: 600 });
  scrolled(said);
  await at.turns();
  assert.deepEqual(at.told(), [{ thread: SHARED, seq: 1 }]);
});

test("a thread with something unread that is out of sight in the list has a sign at the edge it lies beyond, which leads to it", async (t) => {
  const at = await written(t);
  at.wrote(1);
  await at.moves();
  assert.deepEqual(at.marked(), ["Garden"]);
  const [groups, garden] = [at.list.classed("thread-groups")[0] as Page, at.list.classed("thread-link").find((link) => link.classed("thread-title")[0]?.textContent === "Garden") as Page];
  const edge = (side: string) => at.list.classed("thread-edge").find((made) => made.classList.contains(side)) as Page;
  const way = (side: string) => at.list.classed("thread-new")[side === "above" ? 0 : 1] as Page;
  const says = () => ["above", "below"].map((side) => [edge(side).hasAttribute("data-more"), way(side).hidden]);
  let shown: unknown;
  Object.defineProperty(garden, "offsetHeight", { value: 40 });
  Object.assign(garden, { offsetTop: 400, scrollIntoView: (how: unknown) => void (shown = how) });
  const scrolls = (to: number) => (Object.assign(groups, { scrollHeight: 600, clientHeight: 200, scrollTop: to }), scrolled(groups));
  // At the top the list goes on below, where the unread one is.
  scrolls(0);
  assert.deepEqual(says(), [[false, true], [true, false]]);
  assert.deepEqual([way("below").textContent, way("below").getAttribute("aria-label")], ["New ↓", "Unread further down"]);
  // It stands beyond the list's own room, over no row of it.
  assert.deepEqual([way("above").parentElement === at.list, way("below").parentElement === at.list], [true, true]);
  way("below").click();
  assert.deepEqual(shown, { block: "center" });
  // With it in sight both edges say only that the list goes on.
  scrolls(300);
  assert.deepEqual(says(), [[true, true], [true, true]]);
  // Past it, the sign is above. At the end nothing is below.
  Object.assign(garden, { offsetTop: 100 });
  scrolls(400);
  assert.deepEqual(says(), [[true, false], [false, true]]);
  // A list that fits says nothing at either edge.
  Object.assign(groups, { scrollHeight: 200, clientHeight: 200, scrollTop: 0 });
  scrolled(groups);
  assert.deepEqual(says(), [[false, true], [false, true]]);
});

test("in a hand what comes while the list of threads lies over them is unread, until the list is put away", async (t) => {
  for (const goes of ["puts it away", "goes elsewhere"]) {
    t.mock.timers.reset();
    const at = await written(t, {}, 400);
    const { open } = composer(at);
    await open("Garden");
    at.says(1);
    await at.moves();
    assert.equal(at.told().length, 1);
    await at.press("All threads");
    at.says(2);
    await at.moves();
    await at.tick(20_000);
    assert.deepEqual([at.told().length, at.marked()], [1, ["Garden"]], goes);
    if (goes === "puts it away") happens("keydown", { key: "Escape" });
    else await open("Move the blog");
    await at.turns();
    assert.equal(at.told().length, 1);
    await at.tick(500);
    assert.deepEqual([at.told().length, at.marked()], goes === "puts it away" ? [2, []] : [1, ["Garden"]], goes);
  }
});

test("what comes while People and settings lies over the messages is unread, until that is closed and they are before their person's eyes for a moment", async (t) => {
  for (const goes of ["closes it", "goes elsewhere from it", "beside it"]) {
    t.mock.timers.reset();
    const at = await written(t);
    const { open } = composer(at);
    await open("Garden");
    const manage = at.body.classed("manage")[0] as Page & { open: boolean };
    const [said, panel] = [at.body.classed("said")[0] as Page, manage.classed("form-panel")[0] as Page];
    said.rect = { x: 0, y: 100, width: 300, height: 400 };
    panel.rect = { x: goes === "beside it" ? 400 : 20, y: 90, width: 200, height: 300 };
    const turns = (is: boolean) => ((manage.open = is), manage.dispatch("toggle"));
    turns(true);
    at.says(1);
    await at.moves();
    await at.tick(20_000);
    if (goes === "beside it") {
      assert.deepEqual([at.told().length, at.marked()], [1, []]);
      continue;
    }
    assert.deepEqual([at.told(), at.marked()], [[], ["Garden"]], goes);
    // It closes under a press that goes elsewhere, before the page is left.
    turns(false);
    if (goes === "closes it") {
      await at.tick(500);
      assert.deepEqual([at.told(), at.marked()], [[{ thread: SHARED, seq: 1 }], []]);
      continue;
    }
    await at.tick(150);
    await open("Move the blog");
    await at.tick(20_000);
    assert.deepEqual([at.told(), at.marked()], [[], ["Garden"]]);
  }
});

test("the home says what is unread: a place seen before, a write that failed and a home that was away take no mark from what came since", async (t) => {
  const at = await written(t);
  const { open } = composer(at);
  // It was read up to 2 on another device, and this page has had it open.
  at.wrote(2);
  at.seen.set(SHARED, 2);
  await open("Garden");
  at.says(1);
  at.says(2);
  await open("Move the blog");
  at.wrote(3);
  await at.moves();
  assert.deepEqual([at.told(), at.marked()], [[], ["Garden"]]);
  // Of a thread that is said from its start nothing is told before all that is unread was in view.
  await open("Garden");
  at.says(1);
  at.wrote(3);
  await at.tick(20_000);
  assert.deepEqual([at.told(), at.marked()], [[], ["Garden"]]);
  // The home does not take it: it is told again, for as long as it says that it is unread.
  const takes = at.answers["thread.seen"];
  at.answers["thread.seen"] = undefined;
  at.says(2);
  at.says(3);
  await at.turns();
  assert.deepEqual(at.told(), [{ thread: SHARED, seq: 3 }]);
  at.answers["thread.seen"] = takes;
  await at.tick(10_000);
  assert.deepEqual([at.told().length, at.seen.get(SHARED)], [2, 3]);
  // What it took is of before once it was away: it may have been put back to an earlier day.
  at.seen.set(SHARED, 0);
  at.home("lost");
  at.home("live");
  await at.tick(10_000);
  assert.deepEqual([at.told().length, at.seen.get(SHARED), at.marked()], [3, 3, []]);
});

test("what a send answers says nothing of what others said before it and is on its way still", async (t) => {
  const at = await written(t, { "message.send": { sent: { message: fixtureId("msg", 3), seq: 3, thread: SHARED } } });
  const { open, type } = composer(at);
  await open("Garden");
  at.says(1);
  await at.moves();
  at.wrote(2);
  type("mine");
  await at.press("Send");
  await at.moves();
  await open("Move the blog");
  assert.deepEqual([at.told(), at.marked()], [[{ thread: SHARED, seq: 1 }], ["Garden"]]);
});

test("the mark is at the way that leads to the thread: at the one that is shown, further down, or among the others", async (t) => {
  let all = [work(9), work(8), work(7), work(3, { archived: true }), work(2, { archived: true }), work(1, { archived: true })];
  const at = await written(t, { "thread.list": listing(1, () => all) });
  const marks = async (nth: number) => {
    const thread = OWN_NAME(nth);
    for (const old of all) at.seen.set(old.id, 99);
    if (all.find(({ id }) => id === thread)?.archived) at.away.add(thread);
    at.seen.delete(thread);
    at.wrote(1, thread);
    await at.moves();
    return at.marked();
  };
  assert.deepEqual([await marks(9), await marks(7), await marks(1)], [["Work 9"], ["Older"], ["Show archived"]]);
  await at.press("Show archived", at.list);
  assert.deepEqual([at.marked(), await marks(3), await marks(7)], [["Older"], ["Work 3"], ["Show active"]]);
});

test("none is left out, however many threads there are with something unread", async (t) => {
  const many = Array.from({ length: 600 }, (_, nth) => OWN_NAME(nth + 0x100)).sort();
  // Its id is after those of all the others.
  const blog = THREAD.replace("8798", "8799");
  const news = [...many, blog].map((thread) => ({ thread, seq: 1, archived: false }));
  const at = await written(t, { "thread.unread": ({ after = "" }: Json) => {
    const from = news.filter(({ thread }) => thread > after);
    return { unread: { threads: from.slice(0, 500), more: from.length > 500 } };
  } });
  assert.ok(at.marked().includes("Move the blog"));
  await composer(at).open("Move the blog");
  at.says(1, blog);
  await at.turns();
  assert.deepEqual(at.told(), [{ thread: blog, seq: 1 }]);
});

test("a person's own threads are listed though those they share cannot be read", async () => {
  const { body } = await opened(1200, { "shared_thread.list": undefined });
  const list = body.classed("threads")[0] as Page;
  assert.ok(list.button("Move the blog"));
  assert.equal(list.classed("trouble")[0]?.textContent, "The threads you share couldn’t be read. No shared_thread.list.");
});

test("the drawer and canvas pane are local and send no frame or layout messages", async () => {
  const { body, press, posted, heading } = await opened(400);
  const list = body.classed("threads")[0] as Page;
  const main = body.classed("page")[0];
  assert.ok(main);
  const rail = body.classed("rail")[0] as Page;
  const drawer = body.button("All threads");
  await press("All threads");
  assert.equal(list.classList.contains("open"), true);
  assert.equal(drawer.getAttribute("aria-expanded"), "true");
  assert.equal(main.inert, true);
  assert.equal(rail.inert, false);
  assert.equal(document.activeElement, list.button("Today"));
  happens("keydown", { key: "Escape" });
  assert.equal(list.classList.contains("open"), false);
  assert.equal(drawer.getAttribute("aria-expanded"), "false");
  assert.equal(main.inert, false);
  assert.equal(document.activeElement, drawer);
  await press("All threads");
  (body.classed("drawer-shade")[0] as Page).click();
  assert.equal(document.activeElement, drawer);
  await press("All threads");
  await press("Entries", rail);
  assert.equal(heading(), "Entries");
  assert.equal(list.classList.contains("open"), false);
  assert.equal(document.activeElement, main);
  await press("Threads", rail);
  const panes = body.classed("panes")[0] as Page;
  await press("On the canvas");
  assert.equal(panes.getAttribute("data-shows"), "board");
  await press("Messages");
  assert.equal(panes.getAttribute("data-shows"), "talk");
  await press("Move the blog");
  assert.ok(body.classed("cv").length);
  assert.deepEqual(posted.filter(({ t, op, stream }) => /(?:^|_)frame(?:_|$)/.test(t) || /^(frame|layout)\./.test(op ?? stream ?? "")), []);
  // No page of the strip is a canvas, and nothing opens a frame. A thread's own canvas has its way in the thread's head.
  assert.equal(rail.tagged("button").some(({ textContent }) => textContent === "Canvas"), false);
  assert.equal(body.tagged("button").some(({ textContent }) => textContent === "Open Weather Lookup"), false);
});

test("a thread has the whole width until something lies on its canvas, and the canvas comes where nothing its person reads or types moves", async () => {
  /** What stands of a thread's canvas: whether it has its place, and whether its way in and the word that it waits are shown. */
  const stands = (body: Page) => {
    const thread = body.classed("thread")[0] as Page;
    return { open: thread.classList.contains("drawn") && !(thread.classed("board")[0] as Page).hidden, way: !(thread.classed("canvas-way")[0] as Page).hidden, waits: !(thread.classed("canvas-comes")[0] as Page).hidden };
  };
  const composer = (body: Page) => body.classed("composer")[0]?.tagged("textarea")[0] as Page;
  let revision = 0;
  const puts = (at: Awaited<ReturnType<typeof opened>>, nodes = [view(`note${revision + 1}`, { scene: {} })], gone: { node: string; at: number }[] = []) => {
    at.says({ t: "ev", id: at.reading().findLast(({ stream }) => stream === "canvas.changes")?.id, seq: String(++revision), data: batch(revision, nodes, gone) });
    return at.turns();
  };

  // Nothing lies there: the messages have the thread, and its head has the way to an empty canvas, which opens and closes it.
  const at = await opened(1200);
  assert.deepEqual(stands(at.body), { open: false, way: true, waits: false });
  const way = at.body.classed("canvas-way")[0] as Page;
  await at.press("Canvas");
  assert.deepEqual([stands(at.body), way.getAttribute("aria-pressed"), (document.activeElement as unknown as Page)?.textContent], [{ open: true, way: true, waits: false }, "true", "Add a note"]);
  await at.press("Canvas");
  assert.deepEqual([stands(at.body), way.getAttribute("aria-pressed"), document.activeElement === (way as unknown)], [{ open: false, way: true, waits: false }, "false", true]);

  // Something is put there while its person has words typed: nothing moves, a line says so, and the canvas comes at their press.
  composer(at.body).value = "half a line";
  composer(at.body).dispatch("input");
  await puts(at);
  assert.deepEqual(stands(at.body), { open: false, way: true, waits: true });
  await at.press("Show canvas");
  assert.deepEqual([stands(at.body), composer(at.body).value], [{ open: true, way: false, waits: false }, "half a line"]);
  // It does not go again as the last thing goes, and can be put away by hand while it is empty.
  await puts(at, [], [{ node: "note1", at: revision + 1 }]);
  assert.deepEqual(stands(at.body), { open: true, way: true, waits: false });

  // With nothing typed it comes at once, and takes the keyboard from nowhere.
  forgetsCanvases();
  revision = 0;
  const idle = await opened(1200);
  const had = document.activeElement;
  await puts(idle);
  assert.deepEqual([stands(idle.body), document.activeElement === had], [{ open: true, way: false, waits: false }, true]);

  // What waits for words that are typed comes as they are sent.
  forgetsCanvases();
  revision = 0;
  const sends = await opened(1200);
  composer(sends.body).value = "a whole line";
  composer(sends.body).dispatch("input");
  await puts(sends);
  assert.deepEqual(stands(sends.body), { open: false, way: true, waits: true });
  await sends.press("Send");
  assert.deepEqual(stands(sends.body), { open: true, way: false, waits: false });

  // A thread that is opened with something on its canvas has it as its home says so. Where words stand in the box by then, it waits as at any other time.
  forgetsCanvases();
  const lying = { "canvas.read": { canvas: { revision: 3, nodes: [view("note", { scene: {} })], assets: [] } } };
  const drafted = await opened(1200, lying, held([THREAD, "of before"]));
  assert.deepEqual([stands(drafted.body), composer(drafted.body).value], [{ open: false, way: true, waits: true }, "of before"]);
  forgetsCanvases();
  const full = await opened(1200, lying);
  assert.deepEqual(stands(full.body), { open: true, way: false, waits: false });

  // What its person opened before the home has answered stays theirs, though the home then says that nothing lies there.
  forgetsCanvases();
  const answer = later<unknown>();
  const early = await opened(1200, { "canvas.read": () => answer.promise });
  await early.press("Canvas");
  answer.resolve({ canvas: { revision: 0, nodes: [], assets: [] } });
  await early.turns();
  assert.deepEqual([stands(early.body), early.body.classed("canvas-way")[0]?.getAttribute("aria-pressed")], [{ open: true, way: true, waits: false }, "true"]);

  // An answer half written in a question's own field counts as typed, also as they go on from it to what sends it.
  revision = 0;
  const { at: answering, answer: begun } = await begunToAnswer();
  answering.body.button("Answer").focus();
  await puts(answering);
  assert.deepEqual([stands(answering.body), begun().words], [{ open: false, way: true, waits: true }, "The first Monday"]);
  // With nothing written there it comes, as with an empty box.
  revision = 0;
  const { at: blank, field } = await begunToAnswer();
  field.value = "";
  await puts(blank);
  assert.deepEqual(stands(blank.body), { open: true, way: false, waits: false });

  // Opened again on this page it stands as it last stood, before its home has said, and is put away where the home says that nothing lies there now.
  const emptied = await opened(1200);
  assert.deepEqual(stands(emptied.body), { open: false, way: true, waits: false });
  const slow = later<unknown>();
  const unread = await opened(1200, { "canvas.read": () => slow.promise });
  assert.deepEqual(stands(unread.body), { open: false, way: true, waits: false });
  slow.resolve({ canvas: { revision: 3, nodes: [view("note", { scene: {} })], assets: [] } });
  await unread.turns();
  const known = await opened(1200, { "canvas.read": () => later<unknown>().promise });
  assert.deepEqual(stands(known.body), { open: true, way: true, waits: false });

  // While a pointer is held down in the messages neither the canvas nor the word of it comes: both take room. It is let go where no release is heard, and the next move without a button says so.
  forgetsCanvases();
  revision = 0;
  const holding = await opened(1200);
  (holding.body.classed("said")[0] as Page).dispatch("pointerdown");
  await puts(holding);
  assert.deepEqual(stands(holding.body), { open: false, way: true, waits: false });
  happens("pointermove", { buttons: 1 });
  assert.deepEqual(stands(holding.body), { open: false, way: true, waits: false });
  happens("pointermove", { buttons: 0 });
  assert.deepEqual(stands(holding.body), { open: true, way: false, waits: false });
  // With words typed by then, it is the word that comes as the pointer is let go.
  forgetsCanvases();
  revision = 0;
  const both = await opened(1200);
  composer(both.body).value = "half a line";
  composer(both.body).dispatch("input");
  (both.body.classed("said")[0] as Page).dispatch("pointerdown");
  await puts(both);
  assert.deepEqual(stands(both.body), { open: false, way: true, waits: false });
  happens("pointerup");
  assert.deepEqual(stands(both.body), { open: false, way: true, waits: true });

  // In a hand the messages have the window and no row to choose from, until something lies there; the window stays on the messages.
  forgetsCanvases();
  revision = 0;
  const hand = await opened(400);
  const tabs = () => (hand.body.classed("tabs")[0] as Page).hidden;
  assert.deepEqual([stands(hand.body), tabs()], [{ open: false, way: true, waits: false }, true]);
  await puts(hand);
  assert.deepEqual([stands(hand.body), tabs(), (hand.body.classed("panes")[0] as Page).getAttribute("data-shows")], [{ open: true, way: false, waits: false }, false, "talk"]);
  // The way to it is marked as a thread with something new is, until they have looked there.
  const onCanvas = hand.body.button("On the canvas");
  assert.deepEqual([onCanvas.getAttribute("data-news"), onCanvas.described], ["new", "New on the canvas"]);
  await hand.press("On the canvas");
  assert.deepEqual([onCanvas.getAttribute("data-news"), onCanvas.described], [null, null]);
  await hand.press("Messages");

  // A computer that is let in no more forgets how each thread stood.
  hand.home("signed_out");
  const after = await opened(1200, { "canvas.read": () => later<unknown>().promise });
  assert.deepEqual(stands(after.body), { open: false, way: true, waits: false });
});

test("the shared threads of a list that was read again since say nothing over the later one, nor does its own refusal", async () => {
  for (const late of ["shared_thread.list", "thread.list"]) {
    const waits: ((refusal: Error) => void)[] = [];
    page();
    const kernel = new FakeKernel({ "thread.unread": { unread: { threads: [], more: false } }, "thread.list": { threads: { threads: [] } }, "shared_thread.list": { threads: { threads: [], more: false } } });
    const settled = kernel.answers[late];
    kernel.answers[late] = () => new Promise((_, no) => void waits.push(no));
    const threads = new Threads({ kernel: kernel.as, people: new People(kernel.as) } as unknown as Ground, () => {});
    const first = threads.read();
    kernel.answers[late] = settled;
    await threads.read();
    waits[0]?.(refusal("busy", "Busy."));
    await first;
    assert.equal((threads.element as unknown as Page).classed("trouble")[0]?.textContent, "", late);
  }
});

test("a home that lists no threads leaves today's to be said in, and says what it could not read", async () => {
  const { body, asked, heading, reading, press } = await opened(1200, { "thread.list": undefined, "message.send": { sent: { message: "m", seq: 1, thread: THREAD } } });
  assert.deepEqual([heading(), (body.classed("threads")[0] as Page).classed("trouble")[0]?.textContent, reading().map(({ stream }) => stream)], ["Today", "Your own threads couldn’t be read. No thread.list.", ["thread.changes"]]);
  const composer = body.tagged("textarea")[0] as Page;
  composer.value = "hello";
  composer.dispatch("input");
  await press("Send");
  assert.deepEqual([asked("message.send"), reading().find(({ stream }) => stream === "thread.events")?.args], [[{ body: "hello" }], { thread: THREAD }]);
});

test("an unread thread makes no claim about history, and a newly created thread is known empty while live", async () => {
  const listRead = later<unknown>();
  const { body, home, turns, press, reading, says } = await opened(400, { "thread.list": listRead.promise });
  const empty = () => body.classed("message-empty").find((status) => status.textContent.startsWith("No messages yet"));
  assert.equal(empty()?.hidden, true);
  assert.match(body.classed("message-empty").at(-1)?.textContent ?? "", /Messages appear here/);
  home("lost");
  assert.equal(empty()?.hidden, true);
  assert.match(body.classed("message-empty").at(-1)?.textContent ?? "", /out of reach/);
  home("live");
  listRead.resolve({ threads: { threads: [{ id: THREAD, kind: "daily", day, title: "", archived: false, at: 1 }] } });
  await turns();
  assert.equal(empty()?.hidden, true);

  const list = body.classed("threads")[0] as Page;
  const [kind] = list.tagged("select") as [Page];
  kind.value = "shared";
  (list.tagged("input")[0] as Page).value = "Plans";
  await press("New thread", list);
  assert.equal(empty()?.hidden, false);
  home("lost");
  assert.equal(empty()?.hidden, true);
  home("live");
  assert.equal(empty()?.hidden, false);
  const stream = reading().findLast(({ stream }) => stream === "thread.events");
  says({ t: "ev", id: stream?.id, seq: "1", data: { message: { id: "m1", body: "Hello", author: { person: "peer" } } } });
  await turns();
  assert.equal(empty()?.hidden, true);
  assert.match(body.classed("said")[0]?.textContent ?? "", /Hello/);
});

test("a browser is offered for every home but one that only its private link leads to", () => {
  const { names } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/link.json", import.meta.url), "utf8")) as { names: { address: string }[] };
  assert.ok(names.length > 0);
  for (const { address } of names) assert.equal(isBrowsed(address), false, address);
  for (const origin of ["https://alice.example", "http://localhost:4000", "http://127.0.0.1:4000", "https://h-hm66mhqsq43xng7g77b4uinxcp.example", "http://h-short.localhost:4000"]) assert.equal(isBrowsed(origin), true, origin);
  assert.equal(isBrowsed(""), false, "before the host has said it");
});

test("a thread that is begun with somebody from This CYFR is written in at once, before the list of threads has it", async (t) => {
  const answers: Record<string, unknown> = {
    "shared_thread.everyone": { everyone: { people: [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }], more: false } },
    "shared_thread.pair": () => {
      answers["shared_thread.list"] = { threads: { threads: [{ ...garden, kind: "pair", title: "Plans", others: [OTHER_PERSON] }], more: false } };
      return { paired: { thread: SHARED } };
    },
  };
  const on = await ticking(t, answers);
  await on.press("Settings");
  await on.press("This CYFR");
  await on.press("New thread", on.body.classed("page")[0]);
  assert.deepEqual(on.asked("shared_thread.pair"), [{ person: OTHER_PERSON }]);
  assert.equal(on.reading().findLast(({ stream }) => stream === "thread.events")?.args.thread, SHARED);
  await on.moves();
  assert.equal(on.heading(), "Plans");
  assert.equal(composer(on).words().disabled, false);
});

test("what was typed to begin a thread is gone from a computer that is let in no more, and stays while the home is only out of reach", async () => {
  const on = await opened();
  const fold = on.body.classed("new-thread")[0] as Page;
  const title = fold.tagged("input")[0] as Page;
  fold.open = true;
  title.value = "Between the two of us";
  title.dispatch("input");
  on.home("lost");
  on.home("live");
  await on.turns();
  assert.equal(title.value, "Between the two of us");
  on.home("signed_out");
  await on.turns();
  on.home("live", { epoch: 2 });
  await on.turns();
  assert.deepEqual([title.value, fold.open], ["", false]);
});

/** The form that begins a thread, sent with the title "First" for one to share, whose answer is still to come. */
async function beginning() {
  const pending = later<unknown>();
  const answers: Record<string, unknown> = { "shared_thread.create": pending.promise };
  const on = await opened(1200, answers);
  const fold = on.body.classed("new-thread")[0] as Page;
  fold.open = true;
  const kind = fold.tagged("select")[0] as Page;
  kind.value = "shared";
  kind.dispatch("change");
  const title = fold.tagged("input")[0] as Page;
  title.value = "First";
  title.dispatch("input");
  await on.press("New thread", fold);
  assert.equal(on.asked("shared_thread.create").length, 1);
  const answered = async () => {
    answers["shared_thread.list"] = { threads: { threads: [{ ...garden, title: "First" }], more: false } };
    pending.resolve({ created: { thread: SHARED } });
    await on.turns();
  };
  const refused = async () => {
    pending.resolve(undefined);
    await on.turns();
  };
  return { on, fold, title, answered, refused };
}

test("a title that is typed while the home begins another thread stays, and its person stays at it", async () => {
  const { on, fold, title, answered } = await beginning();
  title.value = "My second thread";
  title.dispatch("input");
  await answered();
  assert.deepEqual([title.value, fold.open, on.heading()], ["My second thread", true, "Today"]);
  assert.ok(titles(on.body.classed("threads")[0] as Page).includes("First"), "the first is in the list");
});

test("a thread that the home begins late takes nobody from the one they opened meanwhile", async () => {
  const { on, fold, title, answered } = await beginning();
  on.home("live", { page: "thread", thread: THREAD.replace("8798", "8799") });
  await on.turns();
  assert.equal(on.heading(), "Move the blog");
  await answered();
  assert.deepEqual([on.heading(), title.value, fold.open], ["Move the blog", "", false]);
});

test("a notice that leads to a thread its person sits in no more brings them to today's, and one that is newer than the list to its thread", async (t) => {
  const answers = inGarden();
  const on = await ticking(t, answers);
  const list = on.body.classed("threads")[0] as Page;
  const inList = answers["shared_thread.list"];
  const leads = async () => {
    on.home("live", { page: "thread", thread: SHARED, led: true });
    await on.turns();
  };
  answers["shared_thread.list"] = { threads: { threads: [], more: false } };
  await on.moves();
  assert.ok(!titles(list).includes("Garden"));
  await leads();
  assert.equal(on.heading(), "Today");
  assert.equal((document.activeElement as unknown) === on.body.classed("page")[0], true, "the keyboard came along");
  // They were seated again, and the notice of it is there before the list is.
  answers["shared_thread.list"] = inList;
  await leads();
  assert.deepEqual([on.heading(), composer(on).words().disabled], ["Garden", false]);
  assert.equal((document.activeElement as unknown) === composer(on).words(), true, "they came to answer");
});

test("a notice of the thread that is open uncovers it where the list lies over it, and leaves it as it is", async () => {
  const on = await opened(400);
  const main = on.body.classed("page")[0] as Page;
  const [shown] = main.children;
  const leads = async () => {
    on.home("live", { page: "thread", thread: THREAD });
    await on.turns();
  };
  await on.press("All threads");
  assert.equal(main.inert, true);
  await leads();
  assert.deepEqual([main.children[0] === shown, main.inert, (document.activeElement as unknown) === main], [true, false, true]);
  // With nothing over it the keyboard stays where it is.
  composer(on).words().focus();
  await leads();
  assert.equal((document.activeElement as unknown) === composer(on).words(), true);
});

test("what is said of a change that waits on another page goes with the session it was made in", async () => {
  const on = await opened();
  composer(on).type("half a thought");
  const says = () => on.body.classed("trouble").filter(({ textContent }) => textContent.includes("It is kept at the top of Settings → Tool servers.")).length;
  on.home("live", { refused: { op: "toolserver.create", args: { server: "search", at: { url: { url: "https://mcp.example/mcp" } } }, why: "This CYFR is busy." } });
  await on.turns();
  assert.equal(says(), 1);
  on.home("lost");
  on.home("live");
  await on.turns();
  assert.equal(says(), 1, "it is the same session");
  on.home("live", { epoch: 2 });
  await on.turns();
  assert.equal(says(), 0);
});

test("the keyboard stays in the list of threads as that is drawn anew: at Older, and at the open one where its row is gone", async (t) => {
  const answers: Record<string, unknown> = { ...inGarden(), "thread.list": listing(1, () => [work(3), work(2), work(1)]) };
  const on = await ticking(t, answers);
  const list = on.body.classed("threads")[0] as Page;
  const isAt = (made: Page | undefined) => made !== undefined && (document.activeElement as unknown) === made;
  const rows = () => list.classed("thread-link");
  const row = (title: string) => rows().find((link) => link.classed("thread-title")[0]?.textContent === title);
  const older = list.button("Older");
  older.focus();
  await on.moves();
  assert.equal(list.button("Older") === older, false, "it was drawn anew");
  assert.equal(isAt(list.button("Older")), true);
  row("Garden")?.focus();
  answers["shared_thread.list"] = { threads: { threads: [], more: false } };
  await on.moves();
  assert.equal(row("Garden") === undefined, true);
  assert.equal(isAt(rows().find((link) => link.getAttribute("aria-current") === "page")), true);
});

test("whoever puts the open thread away by the keyboard has it on the page that comes, and keeps it where they went meanwhile", async () => {
  for (const isElsewhere of [false, true]) {
    const on = await opened(1200, { ...inGarden(), "shared_thread.update": { updated: { thread: SHARED } } });
    const main = on.body.classed("page")[0] as Page;
    await composer(on).open("Garden");
    const menu = on.body.classed("manage")[0] as Page;
    menu.open = true;
    const away = menu.button("Archive");
    const title = on.body.classed("new-thread")[0]?.tagged("input")[0] as Page;
    away.focus();
    away.click();
    if (isElsewhere) title.focus();
    await on.turns();
    assert.equal(on.heading(), "Today");
    assert.equal((document.activeElement as unknown) === (isElsewhere ? title : main), true, `${isElsewhere}`);
  }
});

test("a thread that is begun late with somebody takes nobody from where they went meanwhile, whichever page began it", async () => {
  const guest = { athanor: { ...reads("athanor.get", {})?.athanor, administrator: false, invited_by: OTHER_PERSON } };
  for (const way of ["New thread", "Message", "Ask @bob for one"]) {
    const pending = later<unknown>();
    const answers: Record<string, unknown> = {
      "athanor.get": guest,
      "thread.list": { threads: { threads: [] } },
      "shared_thread.everyone": { everyone: { people: [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }], more: false } },
      "shared_thread.pair": pending.promise,
    };
    const on = await opened(1200, answers);
    if (way === "New thread") {
      await on.press("Settings");
      await on.press("This CYFR");
    }
    await on.press(way, on.body.classed("page")[0]);
    assert.equal(on.asked("shared_thread.pair").length, 1, way);
    await on.press("Automation");
    answers["shared_thread.list"] = { threads: { threads: [{ ...garden, kind: "pair", title: "Plans" }], more: false } };
    pending.resolve({ paired: { thread: SHARED } });
    await on.turns();
    assert.equal(on.heading(), "Automation", way);
    assert.ok(titles(on.body.classed("threads")[0] as Page).includes("Plans"), way);
  }
});

test("the form that begins a thread says why there was none beside the next title, and nothing once it was emptied for good", async () => {
  const says = (fold: Page) => fold.classed("trouble")[0]?.textContent;
  const typed = await beginning();
  typed.title.value = "My second thread";
  typed.title.dispatch("input");
  await typed.refused();
  assert.deepEqual([typed.title.value, says(typed.fold)], ["My second thread", "No shared_thread.create."]);
  const { on, fold, title, refused } = await beginning();
  on.home("signed_out");
  await on.turns();
  await refused();
  on.home("live", { epoch: 2 });
  await on.turns();
  assert.deepEqual([title.value, fold.open, says(fold)], ["", false, ""]);
});

test("whoever presses a notice of a thread that the list has not yet has the keyboard there once the window comes, and on today's where they sit there no more", async (t) => {
  const answers = inGarden();
  const on = await ticking(t, answers);
  const inList = answers["shared_thread.list"];
  const none = { threads: { threads: [], more: false } };
  const main = on.body.classed("page")[0] as Page;
  for (const isSeated of [true, false]) {
    answers["shared_thread.list"] = none;
    await on.moves();
    await composer(on).open("Today");
    // They were writing there as they went to another window.
    composer(on).words().focus();
    const held = later<unknown>();
    answers["shared_thread.list"] = held.promise;
    comesToFront(false);
    on.home("live", { page: "thread", thread: SHARED, led: true });
    await on.turns();
    held.resolve(isSeated ? inList : none);
    await on.moves();
    comesToFront(true);
    assert.equal(on.heading(), isSeated ? "Garden" : "Today");
    assert.equal((document.activeElement as unknown) === (isSeated ? composer(on).words() : main), true, `${isSeated}`);
  }
});

test("whoever is added again to the thread that a notice led to, before the window comes, has the keyboard on its page", async () => {
  const answers = inGarden();
  const on = await opened(1200, answers);
  const inList = answers["shared_thread.list"];
  const listed = async () => {
    for (const shows of ["Show archived", "Show active"]) await on.press(shows, on.body.classed("threads")[0]);
  };
  composer(on).words().focus();
  comesToFront(false);
  on.home("live", { page: "thread", thread: SHARED, led: true });
  await on.turns();
  await listed();
  answers["shared_thread.list"] = { threads: { threads: [], more: false } };
  await ends(on, SHARED, "revoked");
  assert.equal(audience(on.body)[0], true);
  answers["shared_thread.list"] = inList;
  await listed();
  assert.deepEqual([on.heading(), composer(on).words().disabled], ["Garden", false]);
  comesToFront(true);
  assert.equal((document.activeElement as unknown) === on.body.classed("page")[0], true);
});
