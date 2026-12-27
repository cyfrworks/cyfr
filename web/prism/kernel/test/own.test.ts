// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's own page: what only the kernel may change of who and what
// acts for its person.

import assert from "node:assert/strict";
import { mock, test } from "node:test";

import { GUARD_MS } from "../src/cards.ts";
import { Confirmations } from "../src/confirm.ts";
import { Forms } from "../src/forms.ts";
import { showOwn } from "../src/own.ts";
import { type FakeElement, FakeStore, type Json, fakeDocument, settle, wired } from "./fakes.ts";

const CARD = "card_01a09fee-045b-770b-b745-a62792bb8798";
const HELD: Record<string, Json> = {
  "pairing.waiting": { waiting: { devices: [{ at: 1, device: "k1", name: "<b>Phone" }] } },
  "session.list": { listed: { devices: [{ at: 1, device: "k2", name: "Old laptop", state: "removed" }, { at: 1, device: "k3", name: "Laptop", state: "admitted" }], sessions: [] } },
  "athanor.get": { athanor: { administrator: true } },
  "channel.list": {
    channels: {
      more: false,
      channels: [
        { channel: "std_1", platform: "telegram", state: "active", allow_once: false, chat: "4729" },
        { channel: "std_2", platform: "external", label: "WeChat", state: "suspended", reason: "paused", allow_once: true },
        { channel: "std_3", platform: "telegram", state: "suspended", reason: "restore", allow_once: false },
        { channel: "std_4", platform: "telegram", state: "suspended", reason: "unpaired", allow_once: false },
        { channel: "std_5", platform: "telegram", state: "revoked", allow_once: false },
      ],
    },
  },
  "vault.list": { entries: { more: false, entries: [{ entry: "ent_1", name: "OpenAI", state: "live" }, { entry: "ent_2", name: "Mail", state: "suspended" }] } },
};
/** Standing answers, a page at a time. */
const ANSWERS = [
  { answer: "a1", line: "http", verdict: "allow", caller: "r:local.http", about: "https://wttr.in" },
  { answer: "a2", line: "credential", verdict: "deny", caller: "Your Aqua", about: "OpenAI" },
];

/** The page over a home that answers as `HELD` does, unless `answers` says otherwise. */
async function shown(answers: Record<string, Json> = {}, may = () => true) {
  fakeDocument();
  const { sync, home } = wired();
  sync.start();
  home.greet();
  const calls = new Confirmations(sync, new FakeStore(), "https://accounts.example", () => {});
  const forms = new Forms(calls, () => false);
  const page = forms.dialog as unknown as FakeElement;
  let answered = 1;
  /** Answers what was asked since, and resolves to it. */
  const answer = async () => {
    const asked: Json[] = [];
    for (let more = home.sent.slice(answered); more.length > 0; more = home.sent.slice(answered)) {
      answered = home.sent.length;
      asked.push(...more);
      for (const { id, op, args } of more) {
        const paged = { answers: args.after ? { answers: [ANSWERS[1]], more: false } : { answers: [ANSWERS[0]], more: true } };
        const outcome = answers[op] ?? { ok: op === "system.answers" ? paged : (HELD[op] ?? { done: {} }) };
        home.say({ t: "ret", id, ...outcome });
      }
      await settle();
    }
    return asked.map(({ op, args }) => [op, args]);
  };
  const showing = showOwn(calls, forms, may);
  await answer();
  await showing;
  const rows = () => page.all.filter((made) => made.getAttribute("class") === "row");
  /** Lets the guard of the page run out. */
  const pass = () => {
    const now = performance.now();
    mock.restoreAll();
    mock.method(performance, "now", () => now + GUARD_MS);
  };
  const press = async (row: string, label: string, guarded = false) => {
    if (!guarded) pass();
    rows().find((made) => made.textContent.startsWith(row))?.querySelectorAll("button").find((made) => made.textContent === label)?.click();
    await settle();
    return answer();
  };
  const button = (label: string) => page.querySelectorAll("button").find((made) => made.textContent === label) as FakeElement;
  return { home, forms, page, pass, rows, press, button, answer, status: () => page.all.find((made) => made.getAttribute("role") === "status")?.textContent };
}

test("the page says who acts for its person and how each stands, every page of it, with what may be done about each", async () => {
  const { page, rows } = await shown();
  assert.equal(page.open, true);
  assert.deepEqual(
    rows().map((row) => [row.querySelectorAll("p")[0]?.textContent, row.querySelectorAll("button").map((made) => made.textContent)]),
    [
      ["<b>Phone asks to sign in as you", ["Refuse", "Let in"]],
      ["Old laptop removed", ["Let back in"]],
      ["r:local.http always allowed: https://wttr.in", ["Forget", "Allow for any reagent"]],
      ["Your Aqua always denied: OpenAI", ["Forget"]],
      ["Telegram 4729, active", ["Let it allow once", "Pause"]],
      ["WeChat paused, may allow something once", ["Stop allowing from it", "Go on"]],
      ["Telegram restore", ["Let it allow once", "Use again"]],
      ["Telegram unpaired", ["Let it allow once"]],
      ["Mail suspended", ["Use again"]],
    ],
  );
});

test("each thing is done by the one operation it says, on that thing", async () => {
  const cases: [row: string, label: string, asked: [string, Json]][] = [
    ["<b>Phone", "Let in", ["pairing.settle", { device: "k1", verdict: "admit" }]],
    ["<b>Phone", "Refuse", ["pairing.settle", { device: "k1", verdict: "refuse" }]],
    ["Old laptop", "Let back in", ["pairing.readmit", { device: "k2" }]],
    ["r:local.http", "Forget", ["system.forget", { answer: "a1" }]],
    ["r:local.http", "Allow for any reagent", ["system.broaden", { answer: "a1" }]],
    ["Telegram 4729", "Pause", ["channel.update", { channel: "std_1", paused: true }]],
    ["Telegram 4729", "Let it allow once", ["channel.update", { channel: "std_1", allow_once: true }]],
    ["WeChat", "Go on", ["channel.update", { channel: "std_2", paused: false }]],
    ["WeChat", "Stop allowing from it", ["channel.update", { channel: "std_2", allow_once: false }]],
    ["Telegram restore", "Use again", ["system.reenable", { item: "std_3" }]],
    ["Mail", "Use again", ["system.reenable", { item: "ent_2" }]],
  ];
  for (const [row, label, asked] of cases) assert.deepEqual(await (await shown()).press(row, label), [asked], label);
});

test("what was done is said, what was refused says why, and what waits for a signature is left to its card", async () => {
  const done = await shown();
  await done.press("Mail", "Use again");
  assert.deepEqual(done.rows().at(-1)?.textContent, "Mail: done.");
  const refusal = { class: "conflict", reason: "gone", message: "That is not suspended any more.", stage: "handler" };
  const refused = await shown({ "system.reenable": { refusal } });
  await refused.press("Mail", "Use again");
  assert.deepEqual([refused.status(), refused.rows().at(-1)?.querySelectorAll("button")[0]?.disabled], ["That is not suspended any more.", false]);
  const signs = await shown({ "system.reenable": { refusal: { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card: CARD } } });
  await signs.press("Mail", "Use again");
  assert.deepEqual([signs.status(), signs.page.open], ["", true]);
});

test("what could not be read is said, and is not shown as nothing", async () => {
  const refusal = { class: "unavailable", reason: "busy", message: "Busy.", stage: "handler" };
  assert.equal((await shown()).status(), "");
  for (const op of ["system.answers", "pairing.waiting"]) assert.equal((await shown({ [op]: { refusal } })).status(), "Not all of this could be read. Open this page again.", op);
});

test("the page is not shown over what came while it was read", async () => {
  assert.equal((await shown({}, () => false)).page.open, false);
});

test("a press that was on its way before the page was there, or as a card over it went, gives nobody anything", async () => {
  const early = await shown();
  assert.deepEqual(await early.press("<b>Phone", "Let in", true), []);
  early.button("Invite someone").click();
  assert.equal(early.page.querySelectorAll("h2")[0]?.textContent, "Security");
  early.pass();
  early.forms.armedAt = performance.now() + 1;
  assert.deepEqual(await early.press("<b>Phone", "Let in", true), []);
  assert.deepEqual(await early.press("<b>Phone", "Let in"), [["pairing.settle", { device: "k1", verdict: "admit" }]]);
});

test("an invitation's link is said once, and only an administrator invites", async () => {
  assert.equal((await shown({ "athanor.get": { ok: { athanor: { administrator: false } } } })).button("Invite someone"), undefined);
  const code = Buffer.alloc(32, 7).toString("base64url");
  const { button, page, answer, pass } = await shown({ "invitation.create": { ok: { invited: { invitation: "i", code, expires_at: 1 } } } });
  pass();
  button("Invite someone").click();
  (page.querySelectorAll("input")[0] as FakeElement).value = " Sam ";
  page.querySelectorAll("form")[0]?.dispatch("submit");
  assert.deepEqual(await answer(), [["invitation.create", { label: "Sam" }]]);
  assert.equal(page.querySelectorAll("p")[0]?.textContent, `https://home.example/invite#${code}`);
});
