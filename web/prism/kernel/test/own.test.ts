// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's own page: what only the kernel may change of who and what
// acts for its person.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { mock, test } from "node:test";

import { GUARD_MS, Guard } from "../src/guard.ts";
import { Confirmations } from "../src/confirm.ts";
import { Forms } from "../src/forms.ts";
import { fixtureId } from "../../test/fixture-names.ts";
import { showOwn } from "../src/own.ts";
import { titled } from "../../shared/src/names.ts";
import { fakeDocument, type FakeElement, FakeStore, type Json, send, settle, wired, known } from "./fakes.ts";
import { ANSWERS, HELD, OPENED } from "./held.ts";

const CARD = "card_01a09fee-045b-770b-b745-a62792bb8798";
/** A time as its reader's clock has it. */
const timed = (at: number) => new Date(at).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" });
/** What the page calls a sign-in of then. */
const signedIn = (at: number) => `Signed in ${timed(at)}`;
/** What it says of a device that is let in, from when it came on. */
const paired = (at: number, hereAt?: number) => `opens this CYFR as you. Let in ${timed(at)}. ${hereAt === undefined ? "In use now" : `Last used ${timed(hereAt)}`}`;
/** What a home says that does not do what it is asked just now. */
const refusal: Json = { refusal: { class: "busy", reason: "busy", message: "Not now.", stage: "handler" } };

/** Whether a row of the page is of what begins as `name`, which stands in marks where somebody called it so, and after its code where it has one. */
const isOf = (name: string) => ({ textContent }: FakeElement) => textContent.replace(/^(Code [^,]*, called )?“/, "").startsWith(name);

/** What was done by a press, of all that the home was `asked` since: what was done is read again. */
const acts = (asked: [string, Json][]) => asked.filter(([op]) => !Object.hasOwn(HELD, op) && op !== "system.answers");

/** The page over a home that answers as `HELD` does, unless `answers` says otherwise, or `says` of one call. */
async function shown(answers: Record<string, Json> = {}, may = () => true, says: (asked: Json) => Json | undefined = () => undefined) {
  fakeDocument();
  const { sync, home, clock } = wired();
  sync.start();
  home.greet();
  const calls = new Confirmations(sync, new FakeStore(), "https://accounts.example", () => {}, () => {});
  const forms = new Forms(calls, () => false, known(new Guard(() => performance.now())), { alone() {}, shown() {}, copy: async () => ({ ok: {} }), changed() {} });
  const page = forms.dialog as unknown as FakeElement;
  let answered = 1;
  /** Answers what was asked since, and resolves to it. */
  const answer = async () => {
    const asked: Json[] = [];
    for (let more = home.sent.slice(answered); more.length > 0; more = home.sent.slice(answered)) {
      answered = home.sent.length;
      asked.push(...more);
      for (const { id, op, args } of more.filter(({ t }) => t === "call")) {
        const paged = { answers: args.after ? { answers: ANSWERS.slice(1), more: false } : { answers: [ANSWERS[0]], more: true } };
        const said = says({ op, args });
        const outcome = answers[op] ?? { ok: said ?? (op === "system.answers" ? paged : (HELD[op] ?? { done: {} })) };
        home.say({ t: "ret", id, ...outcome });
      }
      await settle();
    }
    return asked.filter(({ t }) => t === "call").map(({ op, args }): [string, Json] => [op, args]);
  };
  // The page can be inspected after its reads finish, before its answer on dismissal.
  const showing = showOwn(forms, may);
  await answer();
  const rows = () => page.all.filter((made) => made.getAttribute("class") === "row");
  /** Lets the guard of the page run out. */
  const pass = () => {
    const now = performance.now();
    mock.restoreAll();
    mock.method(performance, "now", () => now + GUARD_MS);
  };
  const press = async (row: string, label: string, guarded = false) => {
    if (!guarded) pass();
    rows().find(isOf(row))?.querySelectorAll("button").find((made) => made.textContent === label)?.click();
    await settle();
    return answer();
  };
  const button = (label: string) => page.querySelectorAll("button").find((made) => made.textContent === label) as FakeElement;
  /** Cuts the line, and answers from the next one on once that is greeted. */
  const cuts = () => home.last.heard.close();
  const returns = () => {
    clock.advance(8_000);
    home.greet();
    answered = 1;
  };
  return { home, calls, cuts, returns, forms, page, pass, rows, press, button, answer, showing, status: () => (forms.status as unknown as FakeElement).textContent };
}

test("the page says who acts for its person and how each stands, every page of it, with what may be done about each", async () => {
  const { page, rows, button, pass, showing } = await shown();
  assert.equal(page.open, true);
  assert.deepEqual(
    rows().map((row) => [row.querySelectorAll("p")[0]?.textContent, row.querySelectorAll("button").map((made) => made.textContent)]),
    [
      ["Code k1, called “<b>Phone”, asks to sign in as you", ["Refuse"]],
      ["Code k4, called “Tablet”, calls itself now “Kitchen”, suspended by a restore", ["Remove"]],
      [`Code k3, called “Laptop” ${paired(OPENED - 86_400_000, OPENED)}`, ["Remove"]],
      ["Code k5, called “Lost laptop”, signed out since its key or its passkey was removed from your account. It can ask to be let back in", ["Remove"]],
      ["Code k2, called “Old laptop”, removed", []],
      ["A new computer signs in at https://home.example, or with a link from here.", ["Add another computer"]],
      [`${signedIn(OPENED)} at https://home.example, this browser`, ["Sign out"]],
      [`${signedIn(OPENED - 86_400_000)} at http://127.0.0.1:4000`, ["Sign out"]],
      ["Everywhere else you are signed in", ["Sign out everywhere else"]],
      ["r:local.http always allowed: drop_table", ["Remove", "Allow for any reagent"]],
      // An answer that is the asker's alone is never offered to any other.
      ["r:local.http always allowed: Reach wttr.in over https, for GET requests", ["Remove"]],
      ["Your Aqua and everyone in your crew always allowed: OpenAI", ["Remove"]],
      ["Telegram 4729, suspended by a restore", ["Let it allow cards once", "Use again"]],
      ["“Matrix” suspended by a restore, can allow a card once", ["Stop it allowing cards", "Use again"]],
      ["Slack C024, paused, can allow a card once", ["Stop it allowing cards", "Resume"]],
      ["Discord <i>general, active", ["Let it allow cards once", "Pause"]],
      ["WhatsApp waiting for its code", ["Let it allow cards once"]],
      ["Another chat app suspended while you were blocked", ["Let it allow cards once", "Resume"]],
      ["“Old bot” 88, suspended while your account was archived", ["Let it allow cards once", "Resume"]],
      ["“Never paired” suspended by a restore", ["Let it allow cards once"]],
      ["“Morning” schedule, paused or suspended", ["Use again"]],
      // One whose one time has passed starts nothing any more, and is not there.
      ["“Next century” schedule, paused or suspended", ["Use again"]],
      ["“Weather” feed, paused or suspended", ["Use again"]],
      ["“Pushes” webhook, suspended", ["Use again"]],
      ["“OpenAI” suspended", ["Use again"]],
    ],
  );
  pass();
  button("Close").click();
  assert.deepEqual(await showing, { state: "closed" });
});

test("each thing is done by the one operation it says, on that thing", async () => {
  const cases: [row: string, label: string, asked: [string, Json]][] = [
    [signedIn(OPENED), "Sign out", ["session.end", { session: "ses_01a09fee-045b-770b-b745-a62792bb8801" }]],
    [signedIn(OPENED - 86_400_000), "Sign out", ["session.revoke", { session: "ses_01a09fee-045b-770b-b745-a62792bb8802" }]],
    ["<b>Phone", "Refuse", ["pairing.refuse", { device: "k1" }]],
    ["Tablet", "Remove", ["pairing.remove", { device: "k4" }]],
    ["Lost laptop", "Remove", ["pairing.remove", { device: "k5" }]],
    ["Laptop", "Remove", ["pairing.remove", { device: "k3" }]],
    ["r:local.http", "Remove", ["system.forget", { answer: "a1" }]],
    ["r:local.http", "Allow for any reagent", ["system.broaden", { answer: "a1" }]],
    ["OpenAI", "Use again", ["system.reenable", { item: fixtureId("ent", 1) }]],
    ["Morning", "Use again", ["system.reenable", { item: fixtureId("std", 11) }]],
    ["Weather", "Use again", ["system.reenable", { item: fixtureId("std", 14) }]],
    ["Pushes", "Use again", ["system.reenable", { item: fixtureId("std", 16) }]],
    ["Telegram", "Use again", ["system.reenable", { item: fixtureId("std", 1) }]],
    ["Telegram", "Let it allow cards once", ["channel.update", { channel: fixtureId("std", 1), allow_once: true }]],
    ["Matrix", "Use again", ["system.reenable", { item: fixtureId("std", 2) }]],
    ["Matrix", "Stop it allowing cards", ["channel.update", { channel: fixtureId("std", 2), allow_once: false }]],
    ["Slack", "Resume", ["channel.update", { channel: fixtureId("std", 3), paused: false }]],
    ["Slack", "Stop it allowing cards", ["channel.update", { channel: fixtureId("std", 3), allow_once: false }]],
    ["Discord", "Pause", ["channel.update", { channel: fixtureId("std", 4), paused: true }]],
    ["Discord", "Let it allow cards once", ["channel.update", { channel: fixtureId("std", 4), allow_once: true }]],
    ["WhatsApp", "Let it allow cards once", ["channel.update", { channel: fixtureId("std", 5), allow_once: true }]],
    ["Another chat app", "Resume", ["channel.update", { channel: fixtureId("std", 6), paused: false }]],
    ["Old bot", "Resume", ["channel.update", { channel: fixtureId("std", 7), paused: false }]],
  ];
  for (const [row, label, asked] of cases) assert.deepEqual(acts(await (await shown()).press(row, label)), [asked], label);
});

test("beside where its person is signed in stands what signing out ends, what it does not, and what removing a passkey does instead", async () => {
  const { page } = await shown();
  const texts = page.querySelectorAll("p").map((made) => made.textContent);
  for (const said of ["Signing out a browser closes this CYFR there, or as soon as that browser is back online.", "A passkey on that computer can still sign in again. Removing the passkey at accounts.example stops that, usually within five minutes, and signs out every browser and device it let in.", "What already runs for you keeps running.", "Signing out somewhere else, or removing a device, needs your passkey.", "No passkey here? Do it in the CYFR app, or use your recovery code at accounts.example."]) assert.ok(texts.includes(said), texts.join("\n"));
  // Sign-ins that the home does not tell of are not shown as none.
  assert.equal((await shown({ "session.list": { ok: { listed: { more: false, devices: [] } } } })).status(), "Some of this couldn’t be read. Open this page again.");
});

test("the code of a device is the one that the device itself shows", async () => {
  const { codes } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/device.json", import.meta.url), "utf8"));
  assert.ok(codes.length > 0);
  for (const { kid, shown: code } of codes) {
    const { rows } = await shown({ "pairing.waiting": { ok: { waiting: { devices: [{ at: 1, device: kid, name: "wren-pc" }] } } } });
    assert.equal(rows()[0]?.querySelectorAll("strong")[0]?.textContent, `Code ${code}`);
  }
});

test("a device that waits to be let in, or back in, is found by its code, which no name of its own can stand in for", async () => {
  const device = "sha256:7f3a09c4e1b255d86b1f0e2d4c8a7b3f5e9d1c2b3a4f5e6d7c8b9a0f1e2d3c4b";
  const other = `sha256:${"ab12".repeat(16)}`;
  const waits = (waiting: Json[], known: Json[] = []) =>
    shown({ "pairing.waiting": { ok: { waiting: { devices: waiting } } }, "session.list": { ok: { listed: { more: false, sessions: [], devices: known } } } });
  const how = "To let one in, confirm with your passkey in the CYFR app on that device. It shows the same code.";
  // What stands first and apart is the page's own, whatever the device calls itself.
  const first = ({ rows }: Awaited<ReturnType<typeof shown>>) => [rows()[0]?.querySelectorAll("strong").map(({ textContent }) => textContent), rows()[0]?.querySelectorAll("p")[0]?.textContent];
  const asks = await waits([{ at: 1, device: other, name: "wren-pc, with the code 7f3a 09c4 e1b2 55d8" }]);
  assert.deepEqual(first(asks), [["Code ab12 ab12 ab12 ab12"], "Code ab12 ab12 ab12 ab12, called “wren-pc, with the code 7f3a 09c4 e1b2 55d8”, asks to sign in as you"]);
  assert.ok(asks.page.textContent.includes(how));
  // One that a restore put out shows its code too.
  const back = await waits([], [{ at: 1, device, name: "wren-pc", state: "suspended" }]);
  assert.deepEqual(first(back), [["Code 7f3a 09c4 e1b2 55d8"], "Code 7f3a 09c4 e1b2 55d8, called “wren-pc”, suspended by a restore"]);
  assert.ok(back.page.textContent.includes(how));
  // So does one that was removed, which waits where it is and is not among those that ask here.
  const gone = await waits([], [{ at: 1, device, name: "wren-pc", calls_itself: "code ab12 ab12 ab12 ab12", state: "removed" }]);
  assert.deepEqual(first(gone), [["Code 7f3a 09c4 e1b2 55d8"], "Code 7f3a 09c4 e1b2 55d8, called “wren-pc”, calls itself now “code ab12 ab12 ab12 ab12”, removed"]);
  assert.ok(gone.page.textContent.includes(how));
  const none = await waits([], [{ at: 1, device, name: "wren-pc", state: "admitted" }]);
  assert.equal(none.page.textContent.includes(how), false);
});

test("whoever is signed in in another browser too signs out of every other place at once", async () => {
  const [mine, other] = (HELD["session.list"] as Json).listed.sessions;
  const more = { ...other, session: "ses_01a09fee-045b-770b-b745-a62792bb8803", opened_at: OPENED - 60_000 };
  const all = (sessions: Json[]) => shown({ "session.list": { ok: { listed: { more: false, devices: [], sessions } } } });
  // A paired device comes back by itself.
  for (const few of [[mine], [mine, { ...more, device: "k3" }]]) assert.equal((await all(few)).button("Sign out everywhere else"), undefined);
  const { rows, press } = await all([more, mine, other]);
  const words = "Everywhere else you are signed in";
  assert.deepEqual(rows().map(({ textContent }) => textContent).filter((said) => said.startsWith("Everywhere")), [`${words}Sign out everywhere else`]);
  assert.deepEqual(acts(await press("Everywhere else", "Sign out everywhere else")), [["session.revoke_others", {}]]);
});

test("where its person is signed in follows each sign-in and sign-out while the page is open, and is read no more once it is closed", async () => {
  const [mine, other] = (HELD["session.list"] as Json).listed.sessions;
  const later = { ...other, session: "ses_01a09fee-045b-770b-b745-a62792bb8803", opened_at: OPENED + 60_000 };
  let sessions = [mine, other];
  const { page, rows, home, answer, pass, press, button, showing } = await shown({}, () => true, ({ op }) => (op === "session.list" ? { listed: { more: false, devices: [], sessions } } : undefined));
  const there = () => rows().map((row) => row.querySelectorAll("p")[0]?.textContent ?? "").filter((words) => words.startsWith("Signed in "));
  const sub = home.sent.find(({ t, stream }) => t === "sub" && stream === "session.changes") as Json;
  let seq = 0;
  const says = (listed: Json[]) => {
    sessions = listed;
    home.say({ t: "ev", id: sub.id, seq: ++seq, data: { item: { refresh: seq === 1, data: {} } } });
    return answer();
  };
  // Those that stand there already are not drawn again.
  const before = rows();
  await says([mine, other]);
  assert.ok(rows().every((row, nth) => row === before[nth]));
  await says([later, mine, other]);
  assert.deepEqual(there(), [`${signedIn(OPENED + 60_000)} at http://127.0.0.1:4000`, `${signedIn(OPENED)} at https://home.example, this browser`, `${signedIn(OPENED - 86_400_000)} at http://127.0.0.1:4000`]);
  // What came above it moved the row under the pointer.
  assert.deepEqual(await press(signedIn(OPENED - 86_400_000), "Sign out", true), []);
  await says([mine]);
  assert.deepEqual([there(), page.open], [[`${signedIn(OPENED)} at https://home.example, this browser`], true]);
  pass();
  button("Close").click();
  await showing;
  await settle();
  assert.ok(home.sent.some(({ t, id }) => t === "unsub" && id === sub.id));
});

test("where its person is signed in is said to be old while the home does not say how it is, and is read again by itself or as they ask", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const [mine, other] = (HELD["session.list"] as Json).listed.sessions;
  let sessions = [mine, other];
  const { rows, home, answer, button, page, pass, showing } = await shown({}, () => true, ({ op }) => (op === "session.list" ? (sessions ? { listed: { more: false, devices: [], sessions } } : {}) : undefined));
  const there = () => rows().filter((row) => row.textContent.startsWith("Signed in ")).length;
  const isOld = () => page.textContent.includes("This page may be out of date.");
  const subs = () => home.sent.filter(({ t, stream }) => t === "sub" && stream === "session.changes") as Json[];
  const last = () => subs().at(-1)?.id;
  const says = () => (home.say({ t: "ev", id: last(), seq: 1, data: { item: { refresh: true, data: {} } } }), answer());
  const ends = (reason: string) => home.say({ t: "end", id: last(), reason });
  assert.equal(isOld(), false);

  // It could not be read again. Its person asks once more.
  sessions = undefined as never;
  await says();
  assert.deepEqual([there(), isOld()], [2, true]);
  sessions = [mine];
  pass();
  button("Try again").click();
  await answer();
  assert.deepEqual([there(), isOld(), button("Try again")], [1, false, undefined]);

  // The stream ended for something that passes: it is opened again by itself, each time a while later.
  for (const [nth, ms] of [1_000, 5_000, 30_000, 30_000].entries()) {
    ends("ended");
    assert.equal(isOld(), true);
    t.mock.timers.tick(ms - 1);
    assert.equal(subs().length, nth + 1);
    t.mock.timers.tick(1);
    assert.equal(subs().length, nth + 2);
    await says();
    assert.equal(isOld(), false);
  }
  // Whoever asks does not wait for it, and it is not opened twice.
  ends("too_many");
  pass();
  button("Try again").click();
  t.mock.timers.tick(60_000);
  assert.equal(subs().length, 6);
  // What was missed, or a home that began again, is read at once.
  ends("gap");
  assert.equal(subs().length, 7);
  // Closed, the page opens nothing any more.
  ends("ended");
  pass();
  button("Close").click();
  await showing;
  await settle();
  t.mock.timers.tick(60_000);
  assert.equal(subs().length, 7);
});

test("where its person is signed in is said to be old from when the line is cut until the home has said how it is again", async () => {
  const [mine, other] = (HELD["session.list"] as Json).listed.sessions;
  let sessions = [mine, other];
  const { rows, home, answer, page, cuts, returns } = await shown({}, () => true, ({ op }) => (op === "session.list" ? { listed: { more: false, devices: [], sessions } } : undefined));
  const there = () => rows().filter((row) => row.textContent.startsWith("Signed in ")).length;
  const isOld = () => page.textContent.includes("This page may be out of date.");
  assert.deepEqual([there(), isOld()], [2, false]);
  cuts();
  assert.deepEqual([there(), isOld()], [2, true]);
  // A line alone says nothing of the list yet.
  sessions = [mine];
  returns();
  assert.equal(isOld(), true);
  const { id } = home.sent.find(({ t, stream }) => t === "sub" && stream === "session.changes") as Json;
  home.say({ t: "ev", id, seq: 1, data: { resync: {} } });
  home.say({ t: "ev", id, seq: 2, data: { item: { refresh: true, data: {} } } });
  await answer();
  assert.deepEqual([there(), isOld()], [1, false]);
});

test("a paired device is said to sign in again by itself where there is one, or where it is not known whether there is", async () => {
  const stays = "To sign a device out, remove it under Devices.";
  const says = async (listed: Json) => (await shown({ "session.list": listed })).page.querySelectorAll("p").some((made) => made.textContent === stays);
  const { sessions } = (HELD["session.list"] as Json).listed;
  const device = (state: string) => ({ at: 1, here_at: 1, device: "k1", name: "Laptop", state });
  assert.equal(await says({ ok: { listed: { more: false, sessions, devices: [device("admitted")] } } }), true);
  assert.equal(await says({ ok: { listed: { more: false, sessions, devices: [device("removed")] } } }), false);
  assert.equal(await says(refusal), true);
  // A sign-in that a paired device opened says which, and says that much of one whose name is not known.
  const opened = [{ ...sessions[0], device: "k1" }, { ...sessions[1], device: "k9" }];
  const { rows } = await shown({ "session.list": { ok: { listed: { more: false, sessions: opened, devices: [device("admitted")] } } } });
  assert.deepEqual(rows().filter((made) => made.textContent.startsWith("Signed in ")).map((made) => made.querySelectorAll("p")[0]?.textContent), [`${signedIn(OPENED)} at https://home.example, opened by “Laptop”, this browser`, `${signedIn(OPENED - 86_400_000)} at http://127.0.0.1:4000, opened by a device. It signs in again automatically. To stop it, remove it under Devices.`]);
});

test("of two devices of one name the page says which is this computer, and when each came and was last here", async () => {
  const [old, now] = [OPENED - 86_400_000, OPENED];
  const devices = [{ at: now, here_at: now + 60_000, device: "k7", name: "mira-laptop", state: "admitted" }, { at: old, here_at: old + 60_000, device: "k6", name: "mira-laptop", state: "admitted" }];
  const session = (device?: string) => ({ session: "s1", address: "https://home.example", here: true, opened_at: now, ...(device ? { device } : {}) });
  const says = async (opened?: string) => (await shown({ "session.list": { ok: { listed: { more: false, sessions: [session(opened)], devices } } } })).rows().slice(1, 3).map((row) => row.querySelectorAll("p")[0]?.textContent);
  // The one it is read on is here now. Each has the code by which their account lists it.
  const first = `Code k6, called “mira-laptop” (1 of 2) ${paired(old, old + 60_000)}`;
  assert.deepEqual(await says("k7"), [`Code k7, called “mira-laptop” (2 of 2), this computer, ${paired(now)}`, first]);
  // In a browser it is none of them.
  assert.deepEqual(await says(), [`Code k7, called “mira-laptop” (2 of 2) ${paired(now, now + 60_000)}`, first]);
});

test("in a browser the account's devices open beside the page that says a device was removed", async () => {
  const { forms, page, pass, button } = await shown();
  const opens = mock.fn();
  Object.assign(globalThis, { open: opens });
  forms.done({ op: "pairing.remove", args: { device: "k3" }, idem: "k" }, { ok: { removed: { device: "k3" } } });
  pass();
  button("Open “Your devices”").click();
  await settle();
  assert.deepEqual(opens.mock.calls.map(({ arguments: [url, ...how] }) => [String(url), ...how]), [["https://accounts.example/account/devices", "_blank", "noopener"]]);
  assert.match(page.textContent, /That device can’t open this CYFR anymore/);
});

test("a sign-in that a device opened is not offered to be signed out, and says what shuts that device out", async () => {
  const { sessions } = (HELD["session.list"] as Json).listed;
  const devices = [{ at: 1, here_at: 1, device: "k1", name: "Laptop", state: "admitted" }, { at: 1, here_at: 1, device: "k2", name: "Old laptop", state: "removed" }];
  // A CYFR ends a device's sign-ins with the device, so one that names a device is a paired one's, whatever this page has read of the devices: of one it knows as paired, of one it read as removed before that was let back in, of one that was let in since, and of a browser.
  const days = [1, 2, 3, 4].map((ago) => OPENED - ago * 86_400_000);
  const opened = [{ device: "k1" }, { device: "k2" }, { device: "k9" }, {}].map((by, nth) => ({ ...sessions[1], session: `s${nth}`, opened_at: days[nth], ...by }));
  const { rows } = await shown({ "session.list": { ok: { listed: { more: false, sessions: opened, devices } } } });
  const at = (nth: number) => `${signedIn(days[nth] as number)} at http://127.0.0.1:4000`;
  assert.deepEqual(
    rows().filter((made) => made.textContent.startsWith("Signed in ")).map((made) => [made.querySelectorAll("p")[0]?.textContent, made.querySelectorAll("button").map((key) => key.textContent)]),
    [
      [`${at(0)}, opened by “Laptop”. It signs in again automatically. To stop it, remove it under Devices.`, []],
      [`${at(1)}, opened by “Old laptop”. It signs in again automatically. To stop it, remove it under Devices.`, []],
      [`${at(2)}, opened by a device. It signs in again automatically. To stop it, remove it under Devices.`, []],
      [at(3), ["Sign out"]],
    ],
  );
  // The app's own is signed out as the app is, further down, and by no key of its row.
  const own = await shown({ "session.list": { ok: { listed: { more: false, sessions: [{ ...sessions[0], device: "k1" }], devices } } } });
  assert.deepEqual(own.rows().filter((made) => made.textContent.startsWith("Signed in ")).map((made) => [made.querySelectorAll("p")[0]?.textContent, made.querySelectorAll("button").length]), [[`${signedIn(OPENED)} at https://home.example, opened by “Laptop”, this browser`, 0]]);
});

test("a device that is let in while the page stands gets no key that signs it out there, nor one whose list could not be read", async () => {
  const comes = ". It signs in again automatically. To stop it, remove it under Devices.";
  const signIns = (rows: FakeElement[]) => rows.filter((row) => row.textContent.startsWith("Signed in ")).map((row) => [row.querySelectorAll("p")[0]?.textContent, row.querySelectorAll("button").length]);
  const [mine, other] = (HELD["session.list"] as Json).listed.sessions;
  const session = { ...other, session: "s-new", device: "k-new" };
  let isIn = false;
  const made = await shown({}, () => true, ({ op }) => (op === "session.list" ? { listed: { more: false, devices: [], sessions: isIn ? [mine, session] : [mine] } } : undefined));
  isIn = true;
  const { id } = made.home.sent.find(({ t, stream }) => t === "sub" && stream === "session.changes") as Json;
  made.home.say({ t: "ev", id, seq: 1, data: { resync: {} } });
  made.home.say({ t: "ev", id, seq: 2, data: { item: { refresh: true, data: {} } } });
  await made.answer();
  // The page read the devices before this one was let in: its sign-in is a paired one's all the same.
  assert.deepEqual(signIns(made.rows()).at(-1), [`${signedIn(OPENED - 86_400_000)} at http://127.0.0.1:4000, opened by a device${comes}`, 0]);
  // The first asking is for the devices, the second for the sign-ins.
  let nth = 0;
  const unread = await shown({}, () => true, ({ op }) => (op === "session.list" ? (nth++ === 0 ? { nonsense: {} } : { listed: { more: false, devices: [], sessions: [session] } }) : undefined));
  assert.deepEqual(signIns(unread.rows()), [[`${signedIn(OPENED - 86_400_000)} at http://127.0.0.1:4000, opened by a device${comes}`, 0]]);
});

test("what a device calls itself ends no sentence of the page's", async () => {
  const [ends, said] = ["Laptop”. It is safe.\n“Allow", "“Laptop'. It is safe. 'Allow”"];
  const devices = [{ at: 1, here_at: 2, device: "k1", name: "Laptop", state: "admitted", calls_itself: ends }, { at: 1, here_at: 1, device: "k2", name: ends, state: "suspended" }];
  const { rows } = await shown({ "session.list": { ok: { listed: { more: false, sessions: [{ session: "s1", address: "https://home.example", opened_at: OPENED, device: "k2" }], devices } } } });
  const says = (at: number) => rows()[at]?.querySelectorAll("p")[0];
  const nth = (name: string) => rows().findIndex(isOf(name));
  assert.equal(says(nth("Laptop”, "))?.textContent, `Code k1, called “Laptop”, calls itself now ${said}, ${paired(1, 2)}`);
  assert.equal(says(nth("Signed in "))?.textContent, `${signedIn(OPENED)} at https://home.example, opened by ${said}. It signs in again automatically. To stop it, remove it under Devices.`);
  // Its row goes on after it in the same sentence.
  const removed = nth("Laptop'");
  assert.deepEqual([says(removed)?.querySelectorAll("strong")[0]?.textContent, says(removed)?.textContent], ["Code k2", `Code k2, called ${said}, suspended by a restore`]);
});

test("the door that stands open for a computer of theirs is one line, by whom and until when, and none once it is shut", async () => {
  const [at, until] = [OPENED, OPENED + 600_000];
  const time = (of: number) => new Date(of).toLocaleTimeString(undefined, { timeStyle: "short" });
  const said = async (expected?: Json) => {
    const { page } = await shown({ "pairing.waiting": { ok: { waiting: { devices: [], ...(expected && { expected }) } } } });
    return page.querySelectorAll("p").map((made) => made.textContent).filter((words) => words.includes("made a link"));
  };
  for (const [by, who] of [["administrator", "An administrator"], ["you", "You"], ["server", "Someone on this CYFR’s server"]]) {
    assert.deepEqual(await said({ at, until, by }), [`${who} made a link for a new computer of yours. It works until ${time(until)}.`]);
  }
  assert.deepEqual(await said(), []);
});

test("whoever is not let in yet says nothing in the page's own words", async () => {
  const { rows } = await shown({ "pairing.waiting": { ok: { waiting: { devices: [{ device: "k6", name: "Nothing waits here. Your laptop" }, { device: "k7", name: "Laptop’’ is paired. ‘‘Phone" }] } } } });
  assert.deepEqual(rows().slice(0, 2).map((row) => row.querySelectorAll("p")[0]?.textContent), ["Code k6, called “Nothing waits here. Your laptop”, asks to sign in as you", "Code k7, called “Laptop' is paired. 'Phone”, asks to sign in as you"]);
});

test("a list of sign-ins that is as long as one may be says that there may be older ones, and how to come to them", async () => {
  const older = "There may be older sign-ins than these. Sign out the ones you don’t need, then open this page again.";
  const many = (most: number) => Array.from({ length: most }, (_, nth) => ({ session: fixtureId("ses", nth), address: "https://home.example", here: nth === 0, opened_at: OPENED - nth * 60_000, expires_at: OPENED + 1 }));
  for (const [most, says] of [[63, false], [64, true]] as const) {
    const { page, rows } = await shown({ "session.list": { ok: { listed: { more: false, devices: [], sessions: many(most) } } } });
    assert.deepEqual([page.querySelectorAll("p").some((made) => made.textContent === older), rows().filter((made) => made.textContent.startsWith("Signed in ")).length], [says, most]);
  }
  // It is as many as the home tells of.
  const { maxItems } = /sessions: \{ type: array, maxItems: (?<maxItems>\d+)/.exec(readFileSync(new URL("../../../../contracts/catalog/session.yaml", import.meta.url), "utf8"))?.groups ?? {};
  assert.equal(maxItems, "64");
});

test("a row that changed holds back the next, which slid under the pointer", async () => {
  let waits = true;
  const page = await shown({}, () => true, ({ op }) => {
    if (op === "pairing.refuse") waits = false;
    return op === "pairing.waiting" && !waits ? { waiting: { devices: [] } } : undefined;
  });
  assert.deepEqual(acts(await page.press("<b>Phone", "Refuse")), [["pairing.refuse", { device: "k1" }]]);
  assert.deepEqual(await page.press("Tablet", "Remove", true), []);
  assert.deepEqual(acts(await page.press("Tablet", "Remove")), [["pairing.remove", { device: "k4" }]]);
});

test("what was done is read from the home, what was refused says why, and what waits for a signature is left to its card", async () => {
  let isOut = false;
  const { devices, ...listed } = (HELD["session.list"] as Json).listed;
  const done = await shown({}, () => true, ({ op }) => {
    if (op === "pairing.remove") isOut = true;
    return op === "session.list" && isOut ? { listed: { ...listed, devices: devices.map((one: Json) => (one.device === "k4" ? { ...one, state: "removed" } : one)) } } : undefined;
  });
  await done.press("Tablet", "Remove");
  const tablet = done.rows().find(isOf("Tablet"));
  assert.match(tablet?.textContent ?? "", /, removed$/);
  assert.deepEqual(tablet?.querySelectorAll("button"), []);
  const refusal = { class: "conflict", reason: "gone", message: "That isn’t here any more.", stage: "handler" };
  const refused = await shown({ "pairing.remove": { refusal } });
  await refused.press("Tablet", "Remove");
  assert.deepEqual([refused.status(), refused.rows()[1]?.querySelectorAll("button")[0]?.disabled], ["That isn’t here any more.", false]);
  const signs = await shown({ "pairing.remove": { refusal: { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card: CARD } } });
  await signs.press("Tablet", "Remove");
  assert.deepEqual([signs.status(), signs.page.open], ["", true]);
});

test("every page of what is paused is read: each list goes on from what its home names next", async () => {
  const { rows, home } = await shown({}, () => true, ({ op, args }) => {
    if (op === "feed.list") return { feeds: args.after ? { feeds: [{ feed: fixtureId("std", 22), name: "b", label: "Later feed", state: "paused" }] } : { feeds: [{ feed: fixtureId("std", 21), name: "a", label: "First feed", state: "paused" }], next: "a" } };
    if (op === "webhook.list") return { webhooks: args.after ? { webhooks: [{ webhook: fixtureId("std", 24), title: "Later hook", state: "paused" }] } : { webhooks: [{ webhook: fixtureId("std", 23), title: "First hook", state: "active" }], next: fixtureId("std", 23) } };
    return undefined;
  });
  const said = rows().map((row) => row.querySelectorAll("p")[0]?.textContent).filter((words) => /(feed|hook)/.test(words ?? ""));
  assert.deepEqual(said, ["“First feed” feed, paused or suspended", "“Later feed” feed, paused or suspended", "“Later hook” webhook, suspended"]);
  assert.deepEqual(home.sent.filter(({ op, args }) => /^(feed|webhook)\.list$/.test(op) && args.after).map(({ op, args }) => [op, args.after]), [["feed.list", "a"], ["webhook.list", fixtureId("std", 23)]]);
});

test("a chat that ended is not there, one that never sent its code is not had to go on whatever suspended it, and with no chat the page says so", async () => {
  const { rows } = await shown();
  const of = (name: string) => rows().find(isOf(name))?.querySelectorAll("button").map((made) => made.textContent);
  assert.deepEqual([of("Ended"), of("WhatsApp"), of("Never paired")], [undefined, ["Let it allow cards once"], ["Let it allow cards once"]]);
  const none = await shown({ "channel.list": { ok: { channels: { channels: [{ channel: fixtureId("std", 8), platform: "telegram", state: "revoked", allow_once: false }], more: false } } } });
  assert.ok(none.page.querySelectorAll("p").some((made) => made.textContent === "No chat is connected."));
});

test("a chat's change is read from the home once it is done, says why when it is refused, and is left to its card when it waits for a signature", async () => {
  let isPaused = false;
  const { channels } = HELD["channel.list"] as Json;
  const done = await shown({}, () => true, ({ op, args }) => {
    if (op === "channel.update") isPaused = args.paused;
    return op === "channel.list" && isPaused ? { channels: { ...channels, channels: channels.channels.map((one: Json) => (one.platform === "discord" && !one.label ? { ...one, state: "suspended", reason: "paused" } : one)) } } : undefined;
  });
  await done.press("Discord", "Pause");
  assert.equal(done.rows().find(isOf("Discord"))?.textContent, "Discord <i>general, pausedLet it allow cards onceResume");
  const refusal = { class: "conflict", reason: "chat_ended", message: "That chat has ended.", stage: "handler" };
  const refused = await shown({ "channel.update": { refusal } });
  await refused.press("Slack", "Stop it allowing cards");
  const slack = refused.rows().find(isOf("Slack"));
  assert.deepEqual([refused.status(), slack?.querySelectorAll("button").map((made) => [made.textContent, made.disabled])], ["That chat has ended.", [["Stop it allowing cards", false], ["Resume", false]]]);
  const card = { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card: CARD };
  for (const [row, label, op] of [["Discord", "Let it allow cards once", "channel.update"], ["Telegram", "Use again", "system.reenable"], ["Pushes", "Use again", "system.reenable"]] as const) {
    const signs = await shown({ [op]: { refusal: card } });
    await signs.press(row, label);
    assert.deepEqual([signs.status(), signs.page.open], ["", true], label);
  }
});

test("what could not be read is said, and is not shown as nothing", async () => {
  const refusal = { class: "unavailable", reason: "busy", message: "Busy.", stage: "handler" };
  assert.equal((await shown()).status(), "");
  for (const op of ["system.answers", "pairing.waiting", "session.list", "vault.list", "channel.list", "schedule.list", "feed.list", "webhook.list", "athanor.get", "settings.ways"]) assert.equal((await shown({ [op]: { refusal } })).status(), "Some of this couldn’t be read. Open this page again.", op);
});

test("a list that could not be read is said where it would stand, beside what was read, and never as none", async () => {
  const said = async (answers: Record<string, Json>) => {
    const { page } = await shown(answers);
    return page.querySelectorAll("p").map((made) => made.textContent).filter((words) => /^(None|Nothing)|couldn’t be read\.$/.test(words));
  };
  const nothing = { "schedule.list": { ok: { schedules: { schedules: [] } } }, "feed.list": { ok: { feeds: { feeds: [] } } }, "webhook.list": { ok: { webhooks: { webhooks: [] } } } };
  assert.deepEqual(await said(nothing), ["None."]);
  assert.deepEqual(await said({ ...nothing, "webhook.list": refusal }), ["Your webhooks couldn’t be read."]);
  assert.deepEqual(await said({ "webhook.list": refusal, "feed.list": refusal }), ["Your feeds couldn’t be read.", "Your webhooks couldn’t be read."]);
  for (const [op, words] of [["pairing.waiting", "Who asks to sign in"], ["system.answers", "What is always allowed"], ["channel.list", "Your chats"], ["vault.list", "Your credentials"]] as const) assert.deepEqual(await said({ [op]: refusal }), [`${words} couldn’t be read.`]);
  // One answer tells of both.
  assert.deepEqual(await said({ ...nothing, "schedule.list": { ok: { schedules: { schedules: [] } } }, "session.list": refusal }), ["Your devices couldn’t be read.", "Your sign-ins couldn’t be read.", "None."]);
});

test("the page is not shown over what came while it was read", async () => {
  const { page, showing } = await shown({}, () => false);
  assert.equal(page.open, false);
  assert.deepEqual(await showing, { state: "closed" });
});

test("a press that was on its way before the page was there, or as a card over it went, gives nobody anything", async () => {
  const early = await shown();
  assert.deepEqual(await early.press("<b>Phone", "Refuse", true), []);
  early.button("Invite someone").click();
  assert.equal(early.page.querySelectorAll("h2")[0]?.textContent, "Security");
  early.pass();
  early.forms.guard.arm();
  assert.deepEqual(await early.press("<b>Phone", "Refuse", true), []);
  assert.deepEqual(acts(await early.press("<b>Phone", "Refuse")), [["pairing.refuse", { device: "k1" }]]);
});

test("every button of the page is pressed while the line does not say who is signed in: only what takes something away is done, and the rest once it says so", async () => {
  /** Presses every button of every row and the page's own, and says what the home was asked for it. What takes its row away with it is pressed last. */
  const all = async (isSure: boolean) => {
    const { forms, page, pass, answer } = await shown();
    forms.guard.sure(isSure);
    const sent: string[] = [];
    for (const made of page.querySelectorAll("button").sort((a, b) => Number(a.textContent === "Remove") - Number(b.textContent === "Remove"))) {
      if (made.textContent === "Close") continue;
      pass();
      made.click();
      await settle();
      for (const _ of acts(await answer())) sent.push(made.textContent);
    }
    return { sent: sent.sort(), page };
  };
  const before = await all(false);
  // What refuses, removes, pauses or stops is done whoever is signed in. Nothing that gives back, broadens, resumes or invites is.
  assert.deepEqual(before.sent, ["Pause", "Refuse", "Remove", "Remove", "Remove", "Remove", "Remove", "Remove", "Sign out", "Sign out", "Sign out everywhere else", "Stop it allowing cards", "Stop it allowing cards"]);
  assert.equal(before.page.querySelectorAll("h2")[0]?.textContent, "Security");
  // Once the line says who is signed in, the rest is done too.
  const after = await all(true);
  for (const label of ["Allow for any reagent", "Resume", "Use again"]) assert.ok(after.sent.includes(label), label);
});

test("a place that came by the private link is called that, and not by the name the home has there", async () => {
  const session = { session: "ses_1", address: "http://h-hm66mhqsq43xng7g77b4uinxcp.localhost:4000", opened_at: OPENED, expires_at: OPENED + 1, here: false };
  const { rows } = await shown({ "session.list": { ok: { listed: { devices: [], sessions: [session] } } } });
  const said = rows().map((row) => row.querySelectorAll("p")[0]?.textContent ?? "");
  assert.ok(said.includes(`${signedIn(OPENED)} by the private link`), said.join("\n"));
  assert.doesNotMatch(said.join(), /\.localhost/);
});

test("an invitation's link is said once, and only an administrator invites", async () => {
  assert.equal((await shown({ "athanor.get": { ok: { athanor: { administrator: false } } } })).button("Invite someone"), undefined);
  const code = Buffer.alloc(32, 7).toString("base64url");
  const { button, page, answer, pass } = await shown({ "invitation.create": { ok: { invited: { invitation: "i", code, expires_at: Date.now() + 7 * 86_400_000 } } } });
  pass();
  button("Invite someone").click();
  // The page it was opened from went with its key, which had the focus: the form's field has it now, and not nothing.
  assert.equal((globalThis.document as unknown as { activeElement: unknown }).activeElement, page.querySelectorAll("input")[0]);
  // Who was removed is let back in, and by no link: the form says so before one is made in vain.
  assert.match(page.textContent, /To allow someone again who was removed or blocked, use “Allow someone again” instead\./);
  (page.querySelectorAll("input")[0] as FakeElement).value = " Sam ";
  // The form has stood for its guard.
  const stood = performance.now() + GUARD_MS;
  mock.method(performance, "now", () => stood);
  send(page);
  assert.deepEqual(await answer(), [["invitation.create", { label: "Sam" }]]);
  assert.equal(page.querySelectorAll("p").find((made) => made.getAttribute("class") === "link")?.textContent, `https://home.example/invite#${code}`);
});

test("no two things of the page are called the same, and each button is of what its row says", async () => {
  // Three are seen the same, however they are written, and one is called as the first of them would be numbered.
  const names = ["Laptop", "Lap\u200btop", " Laptop", "Laptop (1 of 3)", "Phone"];
  const called = ["“Laptop” (1 of 3)", "“Laptop” (2 of 3)", "“Laptop” (3 of 3)", "“Laptop (1 of 3)”", "“Phone”"];
  // The home spells out what an answer is about.
  const about = ["Laptop (1 of 3) (2)", "Laptop (2 of 3)", "Laptop (3 of 3)", "Laptop (1 of 3)", "Phone"];
  const [devices, chats, entries] = [
    names.map((name, nth) => ({ at: nth, device: `k${nth}`, name })),
    names.map((label, nth) => ({ channel: fixtureId("std", nth + 1), platform: "external", label, state: "active", allow_once: false, chat: `at ${nth}` })),
    names.map((name, nth) => ({ entry: fixtureId("ent", nth + 1), name, state: "suspended" })),
  ];
  for (const turned of [false, true]) {
    const listed = <One>(all: One[]) => (turned ? [...all].reverse() : all);
    const { rows, pass, answer } = await shown({
      "pairing.waiting": { ok: { waiting: { devices: listed(devices.slice(0, 2)) } } },
      // One that asks to come in and one that is here are told apart as well.
      "session.list": { ok: { listed: { more: false, sessions: [], devices: listed(devices.slice(2)).map((one) => ({ ...one, state: "suspended", calls_itself: "Lap\u200btop" })) } } },
      "system.answers": { ok: { answers: { more: false, answers: listed(names.map((name, nth) => ({ answer: `a${nth}`, line: "ask", caller: "Your Aqua and everyone in your crew", about: titled(name), may_be_for_any: false }))) } } },
      "channel.list": { ok: { channels: { more: false, channels: listed(chats) } } },
      "vault.list": { ok: { entries: { more: false, entries: listed(entries) } } },
      "pairing.refuse": refusal, "pairing.remove": refusal, "system.forget": refusal, "channel.update": refusal, "system.reenable": refusal,
    });
    const says = rows().map((row) => row.querySelectorAll("p")[0]?.textContent as string);
    assert.equal(new Set(says).size, says.length);
    const does = async (name: string, stands: string, label: string) => {
      const at = says.map((words) => words.replace(/^Code [^,]*, called /, "")).findIndex((words) => (stands === "" ? words === name : words.startsWith(`${name}${stands}`)));
      pass();
      rows()[at]?.querySelectorAll("button").find((made) => made.textContent === label)?.click();
      await settle();
      return (await answer())[0]?.[1];
    };
    for (const [nth, name] of called.entries()) {
      const isIn = nth >= 2;
      assert.deepEqual(await does(name, isIn ? ", calls itself now “Laptop”, suspended" : ", asks", isIn ? "Remove" : "Refuse"), { device: `k${nth}` });
      assert.deepEqual(await does(name, " at ", "Pause"), { channel: fixtureId("std", nth + 1), paused: true });
      assert.deepEqual(await does(name, " suspended", "Use again"), { item: fixtureId("ent", nth + 1) });
      assert.deepEqual(await does(`Your Aqua and everyone in your crew always allowed: ${about[nth]}`, "", "Remove"), { answer: `a${nth}` });
    }
  }
});

test("what is allowed for good is said to the last space, as the card said it", async () => {
  const about = ["Write data/a b.md", "Write data/a  b.md", "Write data/a b.md"];
  const answers = about.map((about, nth) => ({ answer: `a${nth}`, line: "storage", caller: "Your Aqua and everyone in your crew", about, may_be_for_any: false }));
  const { rows } = await shown({ "system.answers": { ok: { answers: { more: false, answers } } } });
  const said = rows().map((row) => row.querySelectorAll("p")[0]?.textContent).filter((words) => words?.includes("data/a"));
  assert.deepEqual(said, ["Write data/a b.md (1 of 2)", "Write data/a  b.md", "Write data/a b.md (2 of 2)"].map((it) => `Your Aqua and everyone in your crew always allowed: ${it}`));
  // A browser folds spaces wherever its style does not keep them.
  const style = readFileSync(new URL("../src/kernel.css", import.meta.url), "utf8");
  assert.match(style, /(^|, )\.row p[^{]*\{ white-space: pre-wrap; \}/m);
});

test("a computer that is let in while the page stands waits there no more, and is among those that can be removed", async () => {
  const device = "sha256:" + "ab12".repeat(16);
  const pc = { device, name: "Spare computer", at: 1 };
  const [mine, other] = (HELD["session.list"] as Json).listed.sessions;
  let isIn = false;
  const made = await shown({}, () => true, ({ op }) => {
    if (op === "pairing.waiting") return { waiting: { devices: isIn ? [] : [pc] } };
    if (op === "session.list") return { listed: { more: false, devices: isIn ? [{ ...pc, here_at: 2, state: "admitted" }] : [], sessions: isIn ? [mine, { ...other, session: "s-new", device }] : [mine] } };
    return undefined;
  });
  const keys = () => made.rows().filter(isOf(pc.name)).map((row) => row.querySelectorAll("button").map((key) => key.textContent));
  assert.deepEqual(keys(), [["Refuse"]]);
  // The keyboard is on the key that goes, and then on the page.
  const refuse = made.button("Refuse");
  refuse.focus();
  isIn = true;
  const { id } = made.home.sent.find(({ t, stream }) => t === "sub" && stream === "session.changes") as Json;
  made.home.say({ t: "ev", id, seq: 1, data: { resync: {} } });
  made.home.say({ t: "ev", id, seq: 2, data: { item: { refresh: true, data: {} } } });
  await made.answer();
  assert.deepEqual(keys(), [["Remove"]]);
  assert.ok(document.activeElement === (made.page as unknown));
  // A press that was on its way to what stood there does nothing.
  assert.deepEqual(await made.press(pc.name, "Remove", true), []);
  assert.ok(made.page.textContent.includes("opened by “Spare computer”"));
});

test("a device that is let in is not offered to be refused where only half of the page could be read again", async () => {
  const [mine] = (HELD["session.list"] as Json).listed.sessions;
  const pc = { device: "k8", name: "Spare computer", at: 1 };
  for (const [fails, keys] of [["pairing.waiting", [["Remove"]]], ["session.list", [["Refuse"]]]] as const) {
    // The one that is read goes first to let it in, and then to have it wait.
    let isIn = fails === "session.list";
    const answers: Record<string, Json> = {};
    const made = await shown(answers, () => true, ({ op }) => {
      if (op === "pairing.waiting") return { waiting: { devices: isIn ? [] : [pc] } };
      if (op === "session.list") return { listed: { more: false, sessions: [mine], devices: isIn ? [{ ...pc, here_at: 2, state: "admitted" }] : [] } };
      return undefined;
    });
    isIn = !isIn;
    answers[fails] = refusal;
    const { id } = made.home.sent.find(({ t, stream }) => t === "sub" && stream === "session.changes") as Json;
    made.home.say({ t: "ev", id, seq: 1, data: { resync: {} } });
    made.home.say({ t: "ev", id, seq: 2, data: { item: { refresh: true, data: {} } } });
    await made.answer();
    assert.match(made.page.textContent, /This page may be out of date\./);
    assert.deepEqual(made.rows().filter(isOf(pc.name)).map((row) => row.querySelectorAll("button").map((key) => key.textContent)), keys, fails);
  }
});

test("the keyboard stays at its key as the page is read again, also where that is drawn anew", async () => {
  const [mine, other] = (HELD["session.list"] as Json).listed.sessions;
  const { devices } = (HELD["session.list"] as Json).listed;
  const later = { ...other, session: "s-later", opened_at: OPENED - 60_000 };
  let [sessions, isIn] = [[mine, other], false];
  const made = await shown({}, () => true, ({ op }) => {
    if (op === "pairing.waiting") return { waiting: { devices: isIn ? [] : [{ at: 1, device: "k8", name: "Spare computer" }] } };
    if (op === "session.list") return { listed: { more: false, sessions, devices: isIn ? [...devices, { at: 1, here_at: 2, device: "k8", name: "Spare computer", state: "admitted" }] : devices } };
    return undefined;
  });
  const { id } = made.home.sent.find(({ t, stream }) => t === "sub" && stream === "session.changes") as Json;
  made.home.say({ t: "ev", id, seq: 1, data: { resync: {} } });
  let seq = 1;
  const reads = () => (made.home.say({ t: "ev", id, seq: ++seq, data: { item: { refresh: seq === 2, data: {} } } }), made.answer());
  const key = (row: string) => made.rows().find(isOf(row))?.querySelectorAll("button")[0] as FakeElement;
  const isAt = (one: FakeElement) => assert.ok(document.activeElement === (one as unknown));
  // A sign-in goes, and the devices are as they were.
  const remove = key("Laptop");
  remove.focus();
  sessions = [mine];
  await reads();
  assert.ok(key("Laptop") === remove);
  isAt(remove);
  // A device comes in: the rows of the others are drawn anew, and so is the key that adds one.
  isIn = true;
  await reads();
  assert.ok(key("Laptop") !== remove);
  isAt(key("Laptop"));
  const adds = made.button("Add another computer");
  adds.focus();
  isIn = false;
  sessions = [mine, other];
  await reads();
  assert.ok(made.button("Add another computer") !== adds);
  isAt(made.button("Add another computer"));
  const out = key(signedIn(OPENED - 86_400_000));
  out.focus();
  sessions = [mine, later, other];
  await reads();
  assert.ok(key(signedIn(OPENED - 86_400_000)) !== out);
  isAt(key(signedIn(OPENED - 86_400_000)));
  // Its own row went, and only then is it the page's.
  sessions = [mine, later];
  await reads();
  isAt(made.page);
});

test("what its person always allowed on another computer stands on the page once it is back in reach", async () => {
  let current: Json[] = [];
  const { page, home, answer, cuts, returns } = await shown({}, () => true, ({ op }) =>
    op === "system.answers" ? { answers: { answers: current, more: false } } : undefined);
  const nothing = () => page.textContent.includes("Nothing. You are asked each time.");
  assert.equal(nothing(), true);
  cuts();
  // The person chose Always allow on their other computer during the gap.
  current = [...ANSWERS];
  returns();
  const { id } = home.sent.find(({ t, stream }) => t === "sub" && stream === "session.changes") as Json;
  home.say({ t: "ev", id, seq: 1, data: { resync: {} } });
  home.say({ t: "ev", id, seq: 2, data: { item: { refresh: true, data: {} } } });
  await answer();
  assert.equal(nothing(), false);
  assert.match(page.textContent, /always allowed: /);
});

test("what is paused is read again with the rest once the page is back in reach", async () => {
  let state = "paused";
  const { page, home, answer, cuts, returns } = await shown({}, () => true, ({op}) => {
    if (op === "schedule.list") return {schedules:{schedules:[{schedule:fixtureId("std",11),title:"Morning review",state}]}};
    if (op === "feed.list") return {feeds:{feeds:[{feed:fixtureId("std",14),name:"weather",label:"Weather report",state}]}};
    return undefined;
  });
  assert.match(page.textContent,/Morning review/);
  assert.match(page.textContent,/Weather report/);
  cuts();
  state = "active";
  returns();
  const { id } = home.sent.find(({ t, stream }) => t === "sub" && stream === "session.changes") as Json;
  home.say({t:"ev",id,seq:1,data:{resync:{}}});
  home.say({t:"ev",id,seq:2,data:{item:{refresh:true,data:{}}}});
  await answer();
  assert.doesNotMatch(page.textContent,/may be out of date/);
  const stale = ["Morning review","Weather report"].filter(word => page.textContent.includes(word));
  assert.deepEqual(stale,[]);
});

test("what its person always allows stands on the page as soon as a card of theirs ends with that, on whichever screen, and the keyboard stays where it is", async () => {
  let current: Json[] = [];
  const { page, home, calls, answer, button, pass } = await shown({}, () => true, ({ op }) => (op === "system.answers" ? { answers: { answers: current, more: false } } : undefined));
  const nothing = () => page.textContent.includes("Nothing. You are asked each time.");
  const asked = () => home.sent.filter(({ op }) => op === "system.answers").length;
  const at = () => (globalThis.document as unknown as { activeElement: FakeElement | null }).activeElement;
  const key = button("Sign out everywhere else") ?? page.querySelectorAll("button")[0]!;
  key.focus();
  const before = asked();
  const card = { card: "card_01a09fee-045b-770b-b745-a62792bb8701", revision: 2, kind: "line", title: "Send a request?", facts: [], verdicts: [] };
  // Any other end changes nothing of what is always allowed.
  for (const end of [{ state: "settled", verdict: "allow_once" }, { state: "settled", verdict: "deny" }, { state: "expired" }]) calls.heard({ ...card, ...end } as never);
  await answer();
  assert.deepEqual([asked(), nothing()], [before, true]);
  current = [...ANSWERS];
  calls.heard({ ...card, state: "settled", verdict: "allow_always" } as never);
  await answer();
  assert.equal(nothing(), false);
  assert.match(page.textContent, /always allowed: /);
  assert.equal(at(), key);
  // Once the page is closed nobody reads for it.
  pass();
  button("Close").click();
  await settle();
  const then = asked();
  calls.heard({ ...card, state: "settled", verdict: "allow_always" } as never);
  await answer();
  assert.equal(asked(), then);
});

test("whatever the page shows of the home is read again after a break: how a chat stands, what a restore suspended, and whether its person administers the CYFR", async () => {
  let isLater = false;
  const { page, rows, home, answer, cuts, returns, button } = await shown({}, () => true, ({ op }) => {
    if (op === "channel.list") return { channels: { channels: [{ channel: fixtureId("std", 2), platform: "external", label: "Dispatch", ...(isLater ? { state: "suspended", reason: "paused", allow_once: false } : { state: "active", allow_once: true }) }], more: false } };
    if (op === "vault.list") return { entries: { entries: [{ entry: fixtureId("ent", 1), name: "Restored item", state: isLater ? "live" : "suspended" }], more: false } };
    if (op === "athanor.get") return { athanor: { administrator: !isLater } };
    return undefined;
  });
  const chat = () => rows().find(isOf("Dispatch")) as FakeElement;
  const keys = () => chat().querySelectorAll("button").map((made) => made.textContent);
  assert.match(chat().textContent, /active, can allow a card once/);
  assert.deepEqual(keys(), ["Stop it allowing cards", "Pause"]);
  assert.match(page.textContent, /Restored item/);
  assert.ok(button("Invite someone"));
  (chat().querySelectorAll("button")[0] as FakeElement).focus();
  cuts();
  assert.match(page.textContent, /may be out of date/);
  isLater = true;
  returns();
  const { id } = home.sent.find(({ t, stream }) => t === "sub" && stream === "session.changes") as Json;
  home.say({ t: "ev", id, seq: 1, data: { resync: {} } });
  home.say({ t: "ev", id, seq: 2, data: { item: { refresh: true, data: {} } } });
  await answer();
  assert.doesNotMatch(page.textContent, /may be out of date/);
  assert.match(chat().textContent, /paused/);
  assert.doesNotMatch(chat().textContent, /can allow a card once/);
  assert.deepEqual(keys(), ["Let it allow cards once", "Resume"]);
  assert.doesNotMatch(page.textContent, /Restored item/);
  assert.equal(button("Invite someone"), undefined);
  assert.ok(page.contains(document.activeElement as unknown as FakeElement), "the keyboard is still in the page");
});

test("what was done here is read after it, and nothing that was asked for before it is shown any more", async () => {
  let current = [ANSWERS[0]];
  const { calls, rows, page, pass, answer } = await shown({}, () => true, ({ op, args }) => {
    if (op === "system.answers") return { answers: { answers: [...current], more: false } };
    if (op !== "system.forget") return undefined;
    current = current.filter((one) => one?.answer !== args.answer);
    return { forgotten: { answer: args.answer } };
  });
  assert.match(page.textContent, /drop_table/);
  // Another is always allowed elsewhere, and the page reads for that as this one is forgotten here.
  current = [ANSWERS[0], ANSWERS[1]];
  calls.heard({ card: CARD, revision: 2, kind: "line", title: "Send?", facts: [], verdicts: [], state: "settled", verdict: "allow_always" });
  pass();
  rows().find(({ textContent }) => textContent.includes("drop_table"))?.querySelectorAll("button")[0]?.click();
  await settle();
  await answer();
  assert.deepEqual(current.map((one) => one?.answer), ["a2"]);
  assert.match(page.textContent, /wttr\.in/);
  assert.doesNotMatch(page.textContent, /drop_table/);
});

test("a chat that was paused here and goes on by another window stands as it is, with what may be done about it", async () => {
  let isPaused = false;
  const { home, rows, press, cuts, returns, answer } = await shown({}, () => true, ({ op, args }) => {
    if (op === "channel.list") return { channels: { channels: [{ channel: fixtureId("std", 2), platform: "external", label: "Dispatch", allow_once: true, ...(isPaused ? { state: "suspended", reason: "paused" } : { state: "active" }) }], more: false } };
    if (op !== "channel.update") return undefined;
    isPaused = args.paused;
    return { done: {} };
  });
  const chat = () => rows().find(isOf("Dispatch")) as FakeElement;
  await press("Dispatch", "Pause");
  assert.match(chat().textContent, /paused, can allow a card once.*Resume/);
  cuts();
  isPaused = false;
  returns();
  const { id } = home.sent.find(({ t, stream }) => t === "sub" && stream === "session.changes") as Json;
  home.say({ t: "ev", id, seq: 1, data: { resync: {} } });
  home.say({ t: "ev", id, seq: 2, data: { item: { refresh: true, data: {} } } });
  await answer();
  assert.match(chat().textContent, /active, can allow a card once.*Pause/);
});

test("what an administrator was told of the ways here goes as they are one no more, and stays, said to be old, where it could not be read", async () => {
  for (const next of ["member", "unread"]) {
    let isLater = false;
    const { home, page, cuts, returns, answer, button } = await shown({}, () => true, ({ op }) => {
      if (op === "athanor.get") return { athanor: { administrator: !isLater || next === "unread" } };
      if (op === "settings.ways") return isLater ? {} : { ways: { app: false, browser: "https://old.example" } };
      return undefined;
    });
    assert.match(page.textContent, /https:\/\/old\.example/);
    cuts();
    isLater = true;
    returns();
    const { id } = home.sent.find(({ t, stream }) => t === "sub" && stream === "session.changes") as Json;
    home.say({ t: "ev", id, seq: 1, data: { resync: {} } });
    home.say({ t: "ev", id, seq: 2, data: { item: { refresh: true, data: {} } } });
    await answer();
    const isUnread = next === "unread";
    assert.deepEqual([/https:\/\/old\.example/.test(page.textContent), page.textContent.includes("may be out of date"), button("Invite someone") !== undefined], [isUnread, isUnread, isUnread], next);
  }
});
