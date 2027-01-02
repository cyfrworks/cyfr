// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { afterEach, test } from "node:test";

import { LONGEST } from "../src/card.ts";
import { OTHER_PERSON } from "./stub-roster.ts";
import { VAULT_PUT } from "../../test/fixture-calls.ts";
import { fixtureId } from "../../test/fixture-names.ts";
import { toBase64Url } from "../src/bytes.ts";
import { elsewhere } from "../src/confirm.ts";
import { GUARD_MS, Guard } from "../src/guard.ts";
import { boot } from "../src/shell.ts";
import { BUILT, FakeClock, type FakeDocument, type FakeElement, FakeHome, FakeStore, type Json, OTHER, SESSION, fakeDocument, opensShare, send, settle, until, SAM, SAM_ACCOUNT, WHOSE } from "./fakes.ts";
import { curve } from "./teller.ts";
import "./gathered.ts";

const THREAD = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const CARD = "card_01a09fee-045b-770b-b745-a62792bb8798";
/** The one that is asked in the place of that. */
const OTHER_CARD = CARD.replace("8798", "8799");
const line = { card: CARD, revision: 1, kind: "line", state: "open", title: "Send your key?", facts: [], verdicts: ["deny", "allow_once"] };

// Close any ports still held by a test fixture after its assertions finish.
const ends = new Set<() => void>();
afterEach(() => {
  for (const end of ends) end();
  ends.clear();
});

/** The kernel document opened at `page` over a fake home: its body, and what it left for. */
async function document_(with_: { store?: FakeStore; page?: string; fragment?: string; query?: string; refuses?: boolean | Json; unreached?: boolean; pages?: string; clock?: FakeClock; busy?: number; often?: number } = {}) {
  const document = fakeDocument();
  const home = new FakeHome();
  // The home says who is signed in whenever it is asked, as a real one does.
  home.who = SAM;
  const clock = with_.clock ?? new FakeClock();
  /** How many more posts the home is too busy to read. */
  let busy = with_.busy ?? 0;
  const store = with_.store ?? new FakeStore();
  const left: string[] = [];
  const copied: string[] = [];
  /** Every post to a door of the home's, as it was sent. */
  const posts: [path: string, body: string, headers: Record<string, string>][] = [];
  const doors = () => posts.filter(([path]) => path === "/auth/sign-in").map(([, body]) => JSON.parse(body));
  let arrivals = 0;
  const { page = "/" } = with_;
  /** What the address bar shows, and what it showed at each post, with what the tab kept by then. */
  let address = `${page}${with_.query ? `?${with_.query}` : ""}${with_.fragment ? `#${with_.fragment}` : ""}`;
  const shown: [address: string, kept: string[]][] = [];
  await boot({
    dial: home.dial,
    clock,
    store,
    pages: with_.pages ?? "https://accounts.example",
    leave: (url) => void left.push(url),
    fragment: () => {
      const read = address.split("#")[1] ?? "";
      if (read) address = page;
      return read;
    },
    query: () => {
      const read = new URL(address, "https://home.example").searchParams;
      address = "/";
      return read;
    },
    page,
    post: async (path, body, { headers = {} } = {}) => {
      posts.push([path, body, headers]);
      shown.push([address, [...store.held.values()]]);
      const wrong = home.checkPost(path, body);
      if (wrong) return wrong;
      if (with_.unreached) return undefined;
      const unread = busy-- > 0;
      const status = unread || with_.often ? 429 : with_.refuses ? 403 : 200;
      const said = status === 200 ? { request: "cmVxdWVzdA" } : typeof with_.refuses === "object" ? with_.refuses : { class: "rate_limited", reason: unread ? "too_many_at_once" : "rate_limited" };
      return { ok: status === 200, status, headers: { get: (name: string) => (name === "retry-after" && !unread && with_.often ? `${with_.often}` : null) }, json: async () => said };
    },
    room: 1_000_000,
    arrived: () => void arrivals++,
    guard: new Guard(() => clock.now),
    copy: async (text) => void copied.push(text),
    save() {},
  });
  const [header, stage, form, system] = document.body.elements as [FakeElement, FakeElement, FakeElement, FakeElement];
  const [, status, own] = header.elements as [FakeElement, FakeElement, FakeElement];
  /** The one way on, which stands in the middle of the page while nobody is signed in: it is not there where nothing stands there. */
  const way = () => stage.all.find((made) => made.tagName === "button" && made.getAttribute("class") === "approve");
  const signIn = {
    get hidden() {
      return way() === undefined;
    },
    get textContent() {
      return way()?.textContent ?? "";
    },
    get disabled() {
      return way()?.disabled ?? false;
    },
    click: () => way()?.click(),
  };
  const frames = () => stage.elements.filter(({ tagName }) => tagName === "iframe").map((frame) => [frame.tagName, frame.getAttribute("src")]);
  /** The socket's number for the stream `stream` on the newest socket. */
  const reading = (stream: string) => home.sent.findLast((frame) => frame.t === "sub" && frame.stream === stream)?.id as number;
  /** Ends the session, and with it every port the kernel holds. */
  const end = () => {
    if (ends.delete(end) && home.sockets.length > 0) home.say({ t: "revoke", reason: "done" });
  };
  ends.add(end);
  /** The page of every frame the kernel ever made, mounted or not: what it would have fetched. */
  const fetched = () => document.made.filter(({ tagName }) => tagName === "iframe").map((frame) => frame.getAttribute("src"));
  return { home, clock, store, left, copied, header, doors, posts, shown, address: () => address, arrivals: () => arrivals, stage, form, system, status, signIn, own, frames, fetched, reading, end };
}

/** What the kernel asks of who is signed in, as every session begins: their name, and once their account. */
const WHO = new Set(["athanor.get", "session.whose"]);
/** What the kernel called at `home`, beside asking who is signed in. */
const calledBy = (home: FakeHome): Json[] => home.sent.filter(({ t, op }) => t === "call" && !WHO.has(op));

/** Loads the application and takes the one port the kernel transfers to it. */
function application(kernel: Awaited<ReturnType<typeof document_>>) {
  const frame = kernel.stage.elements[0] as FakeElement;
  frame.dispatch("load");
  const port = frame.posted[0]?.ports[0] as MessagePort;
  const messages: Json[] = [];
  port.onmessage = ({ data }) => void messages.push(data);
  const close = () => {
    port.close();
    ends.delete(close);
  };
  ends.add(close);
  return {
    messages,
    replies: () => messages.flatMap(({ msg }) => msg?.t === "ret" ? [msg] : []),
    send: (msg: Json, epoch = 1) => port.postMessage({ epoch, msg }),
    close,
  };
}

test("every card and form says above it which CYFR asks and who is signed in, and nothing is approved before it does", async () => {
  const kernel = await document_();
  // This home answers who is signed in only as the test says.
  kernel.home.who = undefined;
  const whose = () => [kernel.system, kernel.form].map((dialog) => [dialog.elements[0]?.getAttribute("id"), dialog.elements[0]?.textContent]);
  const says = (said: string) => [["card-whose", said], ["form-whose", said]];
  const asks = () => kernel.home.sent.filter(({ op }) => op === "athanor.get");
  const answers = (athanor: Json | undefined, nth = -1) => kernel.home.say({ t: "ret", id: asks().at(nth)?.id, ...(athanor ? { ok: { athanor: { ...SAM, ...athanor } } } : { refusal: { class: "unavailable", reason: "busy", message: "Not now.", stage: "handler" } }) });
  const press = (label: string) => kernel.system.querySelectorAll("button").find((made) => made.textContent === label)?.click();
  const settled = () => kernel.home.sent.filter(({ op }) => op === "system.settle").map(({ args }) => args.verdict);
  kernel.home.greet("app1");
  application(kernel).send({ t: "host", id: 1, act: "homes" });
  await until(() => hasSaid(kernel));
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  // The line stands first in the card and in the form, and is part of what each dialog is said to be.
  assert.deepEqual([kernel.system.getAttribute("aria-describedby"), kernel.form.getAttribute("aria-describedby")], ["card-whose card-sentence", "form-whose"]);
  // Until the home has said who is signed in, the line says so, with the whole origin, and nothing is approved however long the card stands.
  assert.deepEqual(whose(), says("https://home.example Reading who is signed in…"));
  kernel.clock.advance(GUARD_MS * 10);
  press("Allow once");
  assert.deepEqual(settled(), []);

  // It was asked as the session began, and again as the form and as the card were shown. Only the newest asking counts.
  assert.equal(asks().length, 3);
  answers({ name: "sam" });
  await settle();
  answers({ name: "before" }, 0);
  await settle();
  assert.deepEqual(whose(), says(WHOSE));
  // The guard began as the account came to stand there: a press at once is not taken, and one after it is.
  press("Allow once");
  kernel.clock.advance(GUARD_MS - 1);
  press("Allow once");
  assert.deepEqual(settled(), []);
  kernel.clock.advance(1);
  press("Allow once");
  assert.deepEqual(settled(), ["allow_once"]);
  kernel.home.say({ t: "ret", id: kernel.home.sent.at(-1)?.id, ok: {} });
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 2, data: { ...line, state: "settled", verdict: "allow_once" } });
  await settle();

  // The next card is read for anew. The account stands while it is, and as what is said of it changes all waits anew.
  const next = { ...line, card: CARD.replace(/.$/, "1") };
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 3, data: next });
  kernel.clock.advance(GUARD_MS);
  assert.deepEqual([asks().length, whose()[0]?.[1]], [4, WHOSE]);
  // An account that holds no name, or whose name the home has not read, is said by the end of its id alone.
  answers({ name: undefined });
  await settle();
  assert.equal(whose()[0]?.[1], "https://home.example (…5a3d00f3)");
  press("Allow once");
  assert.deepEqual(settled(), ["allow_once"]);
  // Of somebody who has only just come in the home has not read the name yet. That is said, and not that they have none; it is asked again in a while, sooner at first; and the end of the account is enough for a yes.
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 31, data: { ...next, revision: 5 } });
  answers({ name: undefined, name_read: false });
  await settle();
  assert.deepEqual([whose()[0]?.[1], asks().length], ["https://home.example (…5a3d00f3), name not known yet", 5]);
  kernel.clock.advance(1_999);
  assert.equal(asks().length, 5);
  kernel.clock.advance(1);
  assert.equal(asks().length, 6);
  // Asked again, the home knows it: it stands, and is asked for no more until something is shown.
  answers({ name: "sam" });
  await settle();
  kernel.clock.advance(9_000);
  assert.deepEqual([whose()[0]?.[1], asks().length], [WHOSE, 6]);

  // Where the home does not say their name any more, the account its session told stands, and is enough for a yes.
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 4, data: { ...next, revision: 2 } });
  answers(undefined);
  await settle();
  const [named] = kernel.system.elements as [FakeElement];
  assert.deepEqual([named.textContent, named.querySelectorAll("button")], ["https://home.example (…5a3d00f3), name not known yet", []]);
  kernel.clock.advance(GUARD_MS);
  press("Allow once");
  assert.deepEqual(settled(), ["allow_once", "allow_once"]);

  // Another session of the same home: the last one's account is said no more, and nothing is approved until this one's is.
  kernel.home.last.heard.close();
  kernel.clock.advance(250);
  kernel.home.account = undefined;
  kernel.home.greet("app1", "act_1", OTHER);
  assert.equal(kernel.system.textContent, "");
  // Where the home does not say whose session it is, the line says that, with a way to ask again, whatever name it says. Nothing is approved; no is said as ever.
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: { ...next, revision: 3 } });
  assert.equal(kernel.system.elements[0]?.textContent, "https://home.example Reading who is signed in…");
  answers({ name: "sam" });
  await settle();
  const [unsaid] = kernel.system.elements as [FakeElement];
  assert.deepEqual([unsaid.textContent, unsaid.querySelectorAll("button").map((made) => made.textContent)], ["https://home.example This CYFR didn’t say who is signed in. Try again", ["Try again"]]);
  kernel.clock.advance(GUARD_MS);
  press("Allow once");
  assert.deepEqual(settled(), []);
  // Asked again by the keys, the focus that was on its button stays in the dialog as the button goes.
  const page = globalThis.document as unknown as FakeDocument;
  kernel.home.account = SAM_ACCOUNT;
  const before = asks().length;
  page.activeElement = unsaid.querySelectorAll("button")[0];
  unsaid.querySelectorAll("button")[0]?.click();
  assert.deepEqual([asks().length - before, page.activeElement === kernel.system], [1, true]);
  answers({ name: "sam" });
  await settle();
  assert.equal(whose()[0]?.[1], WHOSE);
  kernel.clock.advance(GUARD_MS);
  press("Deny");
  assert.deepEqual(settled(), ["deny"]);
  kernel.end();
});

test("a link's page says in the middle of it what the link does and where its person signs in, with the way on there too", async () => {
  // Neither page says whether its link is still good: that is checked once its person is signed in. A setup link's page says so, and whoever is invited sees it as they sign in.
  const does = { "/setup": "Anyone who signs in with this link becomes an administrator of this CYFR. Whether it still works is checked once you are signed in.", "/invite": "This link lets one person in: the first to sign in with it." };
  for (const { page, door, word, says } of links) {
    const kernel = await document_({ page, fragment: word });
    const [outside] = kernel.stage.elements as [FakeElement];
    // Aqua's face, a title that says what the link is and never what the key under it says, what the link does, and the key.
    assert.deepEqual(outside.elements.map((made) => [made.tagName, made.textContent]), [["div", ""], ["h2", { "/setup": "This is a setup link", "/invite": "You’re invited" }[page]], ["p", does[page as keyof typeof does]], ...(page === "/invite" ? [["p", "Anyone who runs the computer this CYFR is on could read what you keep here."]] : []), ["p", "You sign in with your account at accounts.example and come back here."], ...(page === "/invite" ? [["label", "This isn’t my computer"]] : []), ["button", says]], page);
    // Its key is the one way on: it asks the link's door, and leaves for the account's pages.
    (outside.elements.at(-1) as FakeElement).click();
    await settle();
    assert.deepEqual([kernel.posts, kernel.left.length], [[[door, "{}", {}]], 1], page);
    kernel.end();
  }
  // Where the door says to wait, both ways on wait together, and neither asks it again meanwhile.
  for (const { page, door, word } of links) {
    const kernel = await document_({ page, fragment: word, often: 37 });
    const [outside] = kernel.stage.elements as [FakeElement];
    const on = outside.elements.at(-1) as FakeElement;
    on.click();
    await settle();
    assert.deepEqual([kernel.status.textContent, on.disabled, kernel.signIn.disabled, kernel.posts.length], ["Too many tries. Try again in 37 seconds.", true, true, 1], page);
    on.click();
    kernel.signIn.click();
    await settle();
    assert.equal(kernel.posts.length, 1, page);
    kernel.clock.advance(37_000);
    assert.deepEqual([on.disabled, kernel.signIn.disabled, kernel.status.textContent, kernel.posts[0]?.[0]], [false, false, "", door], page);
    kernel.end();
  }
  // A page no link opened says who this CYFR opens for, and what somebody does who has no place in it. Its button signs in.
  const plain = await document_();
  const [outside] = plain.stage.elements as [FakeElement];
  nobody(plain);
  assert.deepEqual(outside.elements.map((made) => [made.tagName, made.textContent]), [
    // The look of the app's first page: Aqua by herself, a title that greets, one line, the tick, and the key once.
    ["div", ""],
    ["h2", "Welcome to this CYFR"],
    ["p", "You sign in with your account at accounts.example and come back here."],
    ["label", "This isn’t my computer"],
    ["button", "Sign in"],
    // What only some need stands behind one quiet question under the key: why a sign-in ends by itself, who lets people in, and what whoever installed it does. It is read by whoever was never let in and by whoever was taken out, whom an invitation does not bring back: what it says is true for both. Nor does it say whether anybody is in this CYFR yet, which is nobody's to know who is not signed in.
    ["details", "Signed out, not a member, or just installed it?A sign-in ends after 14 days, after four hours on a computer that isn’t yours or a few minutes after CYFR is closed there, when its passkey is removed from your account, or when you sign this browser out on another device.Its administrators invite people. Ask one of them to invite you.Just installed it? Open the setup link that cyfr up printed, or make a new one with cyfr setup-link."],
  ]);
  // No key stands in the bar: the way on is there once.
  assert.deepEqual(plain.header.all.filter((made) => made.tagName === "button" && !made.hidden && made.checkVisibility()).map((made) => made.textContent).filter((label) => /sign in/i.test(label)), []);
  (outside.elements.find((made) => made.tagName === "button") as FakeElement).click();
  await settle();
  assert.deepEqual([plain.posts.map(([path]) => path), plain.left.length], [["/auth/sign-in"], 1]);
  plain.end();
  // Whoever signs in and is not let in reads that, with the same way on beneath it. Nothing is there once somebody is signed in, or where this CYFR names no accounts.
  const stranger = await document_({ store: (() => { const store = new FakeStore(); store.setItem("cyfr.handoff", JSON.stringify({ kind: "sign_in" })); return store; })(), page: "/login", fragment: "c2lnbmVk", refuses: { class: "forbidden", reason: "not_admitted", message: "This CYFR doesn’t let this account in.", stage: "handler" } });
  nobody(stranger);
  assert.deepEqual([stranger.status.textContent, (stranger.stage.elements[0] as FakeElement).elements[1]?.textContent], ["This CYFR doesn’t let this account in.", "Welcome to this CYFR"]);
  stranger.end();
  // A CYFR that nobody is in yet tells that to whoever signed in, with what whoever installed it opens, in this page's own words, which then stand once.
  const [, refusal = ""] = readFileSync(new URL("../../../../crates/sanctum/src/people.rs", import.meta.url), "utf8").match(/const NOT_SET_UP: Refusal = [^;]*?\n\s*"([^"]*)"/) ?? [];
  const message = refusal.replace(/\\\n\s*/g, "");
  assert.match(message, /^This CYFR isn't set up yet\. /);
  const empty = await document_({ store: (() => { const store = new FakeStore(); store.setItem("cyfr.handoff", JSON.stringify({ kind: "sign_in" })); return store; })(), page: "/login", fragment: "c2lnbmVk", refuses: { class: "setup_required", reason: "not_set_up", message, stage: "handler" } });
  nobody(empty);
  const installed = outside.all.find(({ tagName, textContent }) => tagName === "p" && textContent.startsWith("Just installed it?"))?.textContent as string;
  assert.ok(message.endsWith(` ${installed}`), message);
  assert.deepEqual([empty.status.textContent, (empty.stage.elements[0] as FakeElement).all.some(({ textContent }) => textContent === installed)], [message, false]);
  empty.end();
  const inside = await document_();
  inside.home.greet();
  assert.deepEqual((inside.stage.elements.find(({ tagName }) => tagName === "section") as FakeElement).elements, []);
  inside.end();
  const none = await document_({ pages: "" });
  nobody(none);
  assert.deepEqual((none.stage.elements[0] as FakeElement).elements, []);
  none.end();
});

test("a session's kernel reads its cards and mounts the application the home names", async () => {
  const kernel = await document_();
  assert.deepEqual(kernel.frames(), []);
  kernel.home.greet("app1");
  // It reads its cards, and asks who is signed in, to say so above what it asks them.
  assert.deepEqual(kernel.home.sent.slice(1).map(({ t, stream, op }) => [t, stream ?? op]), [["call", "athanor.get"], ["call", "session.whose"], ["sub", "system.cards"]]);
  assert.deepEqual(kernel.frames(), [["iframe", "/_app/app1/index.html"]]);
  assert.equal(kernel.signIn.hidden, true);
  const app = application(kernel);
  await until(() => app.messages.length === 2);
  assert.deepEqual(app.messages, [
    { t: "home", home: { origin: "https://home.example", name: "home.example", epoch: 1, activation: "act_1", state: "live" }, bar: true },
    { t: "sys_state", open: false, waiting: 0 },
  ]);
  // A bundle named as no bundle is not loaded.
  kernel.home.say({ t: "ready", activation: "act_1", ...BUILT, session_id: SESSION, session_expires: 1, app: "../../login" });
  assert.deepEqual(kernel.frames(), [["iframe", "/_app/app1/index.html"]]);
  kernel.end();
});

/** What a home of another catalog says first. */
const another = { t: "ready", activation: "act_1", ...BUILT, catalog: `sha256:${"0".repeat(64)}`, session_id: SESSION, session_expires: 1790000000000, app: "app1" };

test("a home of another catalog is opened anew once, and asked for nothing", async () => {
  const kernel = await document_();
  kernel.home.last.heard.open();
  kernel.home.say(another);
  assert.deepEqual([kernel.left, kernel.home.last.closed], [["/"], true]);
  assert.deepEqual([kernel.frames(), kernel.home.sent.map(({ t }) => t)], [[], ["hello"]]);
  kernel.end();
});

test("a page that opening anew did not change says which is the older of it and its home, and neither where that cannot be told", async () => {
  const kernel = await document_();
  kernel.home.last.heard.open();
  kernel.home.say(another);
  kernel.end();
  const [homes, pages, neither] = ["This CYFR is older than this page. Update it.", "This page is older than this CYFR. Reload it.", "This page doesn’t match this CYFR. Reload it."];
  const says = async (page: string, release: unknown, said: string | undefined) => {
    (globalThis as { CYFR_RELEASE?: string }).CYFR_RELEASE = page;
    // In the same tab, which was left for this page once already.
    const again = await document_({ store: kernel.store });
    again.home.last.heard.open();
    again.home.say({ ...another, release });
    assert.deepEqual([again.left, again.home.last.closed], [[], true]);
    assert.equal(again.status.textContent, said, `${page} hears ${JSON.stringify(release)?.slice(0, 200)}`);
    again.end();
  };
  try {
    for (const before of ["1.9.9", "2.0.0-0", "2.0.0-alpha.12", "2.0.0-zz", "2.0.0-zzz", "2.0.0-zz.1"]) await says("2.0.0", before, homes);
    for (const after of ["2.0.1", "2.0.1-zz", "2.10.0", "10.0.0"]) await says("2.0.0", after, pages);
    // What a release is and how two order is the release's own rule, which has one list for all who hold it.
    const versions = (
      JSON.parse(readFileSync(new URL("../../../../contracts/vectors/release_manifest.json", import.meta.url), "utf8")) as {
        versions: { ascending: string[]; refused: string[] };
      }
    ).versions;
    for (const [at, release] of versions.ascending.entries()) {
      await says(release, release, neither);
      const next = versions.ascending[at + 1];
      if (next) await says(next, release, homes), await says(release, next, pages);
    }
    // A longer number is a greater one, whatever it begins with and however long both are.
    const [nines, more] = ["9".repeat(99), `1${"0".repeat(99)}`];
    for (const number of [(digits: string) => `${digits}.0.0`, (digits: string) => `2.0.${digits}`, (digits: string) => `2.0.0-${digits}`, (digits: string) => `2.0.0-rc.${digits}`]) {
      for (const [less, greater] of [["9", "10"], ["999999999", "1000000000"], [nines, more]] as const) await says(number(greater), number(less), homes), await says(number(less), number(greater), pages);
    }
    // One that names no release, or none that can be read, is not said to be the older, and neither is the page: what only turns into a version is none, and neither is one that has no end.
    const long = ["9".repeat(65_535), "1".repeat(65_536)].map((digits) => `2.0.0-${digits}`);
    const turns: unknown[] = [["1.0.0"], [["3.0.0"]], { toString: null }, { toString: "1.0.0" }, { length: 5 }];
    for (const unread of [undefined, null, 2, true, {}, ...turns, ...long, `1.0.0-a${".a".repeat(4_000_000)}`, "2.0.0-01", "02.0.0", ...versions.refused]) await says("2.0.0", unread, neither), await says("dev", unread, neither);
    await says("dev", "2.0.0", neither);
  } finally {
    (globalThis as { CYFR_RELEASE?: string }).CYFR_RELEASE = BUILT.release;
  }
});

test("a page whose tab's storage cannot be read opens all the same", async () => {
  const store = new FakeStore();
  store.getItem = () => {
    throw new DOMException("The operation is insecure.", "SecurityError");
  };
  const kernel = await document_({ store });
  kernel.home.greet("app1");
  assert.deepEqual([kernel.signIn.hidden, kernel.frames()], [true, [["iframe", "/_app/app1/index.html"]]]);
  kernel.end();
});

test("a home that runs anew is read from its start, and while it is away nobody is signed out of it", async () => {
  const kernel = await document_();
  kernel.home.greet("app1", "act_1");
  const [, signOut] = kernel.own.elements as [FakeElement, FakeElement & { disabled: boolean }];
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 9, data: line });
  assert.equal(kernel.system.open, true);
  kernel.home.last.heard.close();
  assert.equal(signOut.disabled, true);
  kernel.clock.advance(250);
  kernel.home.last.heard.open();
  assert.equal(signOut.disabled, true);
  kernel.home.greet("app1", "act_2");
  assert.equal(signOut.disabled, false);
  // No cursor of the last run, and no card of it either: the home says what waits now.
  const reads = kernel.home.sent.filter(({ t }) => t === "sub");
  assert.deepEqual(reads.map(({ stream, cursor }) => [stream, cursor]), [["system.cards", undefined]]);
  assert.equal(kernel.system.open, false);
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  assert.equal(kernel.system.open, true);
  kernel.end();
});

test("a revoke leaves no frame mounted: sign-in stands alone", async () => {
  const kernel = await document_();
  kernel.home.greet("app1");
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  assert.equal(kernel.system.open, true);
  assert.equal(kernel.frames().length, 1);

  kernel.home.say({ t: "revoke", reason: "signed_out" });
  // The card closing tells the layer nothing is open, and that loads no application again.
  assert.deepEqual(kernel.frames(), []);
  assert.deepEqual([kernel.system.open, kernel.form.open, kernel.signIn.hidden], [false, false, false]);
  assert.equal(kernel.status.textContent, "Sign in to open this CYFR.");
  kernel.clock.advance(60_000);
  await settle();
  assert.deepEqual(kernel.frames(), []);
  assert.equal(kernel.home.sockets.length, 1);

  // With no session at all, the same.
  const fresh = await document_();
  fresh.home.last.heard.open();
  fresh.home.say({ t: "revoke", reason: "no_session" });
  assert.deepEqual([fresh.frames(), fresh.signIn.hidden], [[], false]);
  fresh.signIn.click();
  await settle();
  assert.deepEqual([fresh.posts, fresh.left], [[["/auth/sign-in", "{}", {}]], ["https://accounts.example/account/sign#cmVxdWVzdA"]]);
});

test("the application stays across reconnects, and its streams end when the activation changes", async () => {
  const kernel = await document_();
  kernel.home.greet("app1");
  const app = application(kernel);
  app.send({ t: "sub", id: 1, stream: "thread.events", args: { thread: THREAD }, credit: 2 });
  app.send({ t: "op", id: 2, op: "message.send", args: { thread: THREAD, body: "Hello" }, idem: "k1" });
  await until(() => kernel.home.sent.at(-1)?.op === "message.send");
  const call = kernel.home.sent.at(-1);
  kernel.home.say({ t: "ev", id: kernel.reading("thread.events"), seq: "1", data: { event: "one" } });
  await until(() => app.messages.some(({ msg }) => msg?.t === "ev"));

  // The stream resumes under the same activation, and the call is retried under the same key.
  kernel.home.last.heard.close();
  assert.equal(kernel.status.textContent, "Reconnecting…");
  kernel.clock.advance(250);
  kernel.home.greet("app1", "act_1");
  assert.deepEqual(kernel.home.sent.find(({ stream }) => stream === "thread.events")?.cursor, "1");
  assert.deepEqual(kernel.home.sent.find(({ op }) => op === "message.send"), call);
  kernel.home.say({ t: "ret", id: call?.id, ok: { sent: {} } });
  await until(() => app.replies().length === 1);
  assert.deepEqual(app.replies(), [{ t: "ret", id: 2, ok: { sent: {} } }]);

  // A new activation ends the old stream before the application hears of the home again.
  kernel.home.last.heard.close();
  kernel.clock.advance(500);
  kernel.home.greet("app1", "act_2");
  await until(() => app.messages.some(({ home }) => home?.activation === "act_2"));
  assert.deepEqual(kernel.fetched(), ["/_app/app1/index.html"]);
  assert.equal(kernel.home.sent.some(({ stream }) => stream === "thread.events"), false);
  const end = app.messages.findIndex(({ msg }) => msg?.t === "end");
  assert.deepEqual(app.messages[end], { epoch: 1, msg: { t: "end", id: 1, reason: "activation_changed" } });
  assert.ok(end < app.messages.findIndex(({ home }) => home?.activation === "act_2"));
  kernel.end();
});

test("a call answered with another card once its person signed waits for that one, which says that something changed, and is done once", async () => {
  const NEXT = CARD.replace(/.$/, (last) => (last === "0" ? "1" : "0"));
  const refusal = { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card: NEXT };
  const shown = { card: NEXT, revision: 1, kind: "fresh_confirmation", state: "open", title: "Store this credential", facts: [], verdicts: ["cancel", "sign"], signing: "eyJhIjoxfQ" };
  const entry = fixtureId("ent", 1);
  const of = { entry, revision: 2, name: "OpenAI", provider: "example", placement: "authorization: Bearer {}" };
  // What is said once it is done: nothing of a credential that was stored, which the page it was asked from shows.
  const done: [string, Json, Json, string | undefined][] = [
    ["vault.put", { ...of, kind: "api_key", disclosable: false, sealed: { kid: "k1", enc: "e".repeat(87), ciphertext: "c".repeat(22) } }, { stored: { entry, revision: 2 } }, undefined],
    ["vault.authorize", { ...of, destination: { scheme: "https", hosts: ["id.example"], port: 443, methods: ["GET"], paths: [] }, returns: "browser" }, { sign_in: { url: "https://id.example/authorize", expires_at: 1 } }, "Sign in at example"],
  ];
  for (const [op, args, ok, title] of done) for (const isShownFirst of [true, false]) {
    const kept = { op, args, idem: "k1", session_id: SESSION };
    const store = new FakeStore();
    store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: kept }));
    /** The page that comes back from signing `card`, with its call on its way again. */
    const back = async (card: string, revision: number) => {
      store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card, revision }));
      const page = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
      page.home.greet();
      await settle();
      const settles = calledBy(page.home).at(-1) as Json;
      assert.deepEqual([settles.op, settles.args.card], ["system.settle", card]);
      page.home.say({ t: "ret", id: settles.id, ok: {} });
      await settle();
      const again = calledBy(page.home).at(-1) as Json;
      assert.deepEqual([again.op, again.args, again.idem, again.confirmation], [op, kept.args, "k1", card]);
      const cards = page.home.sent.find(({ t, stream }) => t === "sub" && stream === "system.cards") as Json;
      const says = async (outcome: Json) => (page.home.say({ t: "ret", id: again.id, ...outcome }), await settle());
      return { page, says, shows: () => page.home.say({ t: "ev", id: cards.id, seq: "1", data: shown }) };
    };

    const first = await back(CARD, 2);
    if (isShownFirst) first.shows();
    await first.says({ refusal });
    if (!isShownFirst) first.shows();
    // The card speaks, and no form says that nothing came of it.
    assert.deepEqual([first.page.form.open, first.page.system.open], [false, true]);
    assert.match(first.page.system.textContent, /Nothing was done: this request changed after you signed, or timed out\. This is how it stands now\./);
    // What the card says it is called is kept with the call, whichever of the two is heard first.
    assert.deepEqual(JSON.parse(store.getItem("cyfr.waiting") ?? ""), { [NEXT]: { ...kept, again: true, title: shown.title } });

    const second = await back(NEXT, 1);
    await second.says({ ok });
    assert.equal(second.page.form.querySelectorAll("h2")[0]?.textContent, title);
    assert.equal(store.getItem("cyfr.waiting"), "{}");
    assert.equal(second.page.home.sent.filter((sent) => sent.op === op).length, 1);
    second.page.end();
  }
});

test("back from the account's pages, only the tab that asked settles the card and makes the call", async () => {
  // The originating tab: it holds the call, and left to sign its card.
  const store = new FakeStore();
  store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { op: "vault.put", args: VAULT_PUT, idem: "k1", session_id: SESSION } }));
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
  const origin = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
  origin.home.greet();
  await settle();
  const settled = calledBy(origin.home).at(-1) as Json;
  assert.deepEqual([settled.op, settled.args], ["system.settle", { card: CARD, revision: 2, verdict: "sign", signed: "c2lnbmVk" }]);
  origin.home.say({ t: "ret", id: settled.id, ok: {} });
  await settle();
  const again = origin.home.sent.at(-1) as Json;
  assert.deepEqual([again.op, again.idem, again.confirmation], ["vault.put", "k1", CARD]);
  origin.home.say({ t: "ret", id: again.id, ok: { stored: { entry: "e", revision: 1 } } });
  await settle();
  // It is done, and has no page of its own: the page it was asked from shows it.
  assert.equal(origin.form.querySelectorAll("h2")[0]?.textContent, undefined);

  // A tab handed the same return without the call: nothing is settled, and it says why.
  const other = new FakeStore();
  other.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
  const stranger = await document_({ store: other, page: "/login", fragment: "c2lnbmVk" });
  stranger.home.greet();
  await settle();
  assert.deepEqual(calledBy(stranger.home), []);
  assert.deepEqual(stranger.form.querySelectorAll("p").map((said) => said.textContent)[0], elsewhere().message);

  // A fragment that no hand-off of this tab waits for is not read as a signature.
  const plain = await document_({ fragment: "c2lnbmVk" });
  plain.home.greet();
  await settle();
  assert.deepEqual([plain.posts, calledBy(plain.home)], [[], []]);
  for (const kernel of [origin, stranger, plain]) kernel.end();
});

test("whoever comes back from signing for a publication hears how it ended: where it is public, whether this call put its signature beside it, did not or is not known, and that a version was taken down", async () => {
  const args = { entry: "r:alice.weather:1.0.0", registry: "https://registry.example", digest: `sha256:${"a".repeat(64)}`, signature: "{}" };
  const { signature: _, ...made } = args;
  const where = `${args.entry} at ${args.registry}, as ${args.digest}`;
  const look = `Check whether ${args.registry} has ${args.entry} before you publish it again.`;
  const no = (reason: string, message: string, class_ = "conflict") => ({ refusal: { class: class_, reason, message, stage: "handler" } });
  const NOT_YET = "This version is public, but its signature isn’t beside it yet. Publish it again to finish.";
  const UNKNOWN = "The registry took this version, and it is public. No answer came about its signature, so whether that is beside it isn’t known. Publish it again to make sure.";
  const DOWN = "The registry took this version down. It isn’t public there, and takes nothing more.";
  const cases: [outcome: Json, title: string, says: string][] = [
    [{ ok: { published: { ...made, signed: true } } }, "Published, signed", `${where}. Its signature is public too.`],
    // What this call did: a signature that stands beside the version from a call before is not said to be missing.
    [{ ok: { published: { ...made, signed: false } } }, "The version is public", `You sent no signature this time. It is ${where}.`],
    [no("signature_not_published", NOT_YET, "unavailable"), "Published, without its signature", `${NOT_YET} It is ${where}.`],
    [no("signatures_full", "This one wasn’t added."), "Published, without this signature", `This one wasn’t added. It is ${where}.`],
    [no("signature_unknown", UNKNOWN, "uncertain"), "Published, signature unknown", `${UNKNOWN} It is ${where}.`],
    [no("release_not_taken", DOWN), "The registry took this version down", `${DOWN} It is ${where}.`],
    [no("release_not_there", "It has none such."), "The registry no longer has this version", `It has none such. It is ${where}.`],
    // The same call again, of which the home cannot say what the first came to: never that it was done.
    [no("call_in_progress", "This is still being done. Ask again in a moment.", "unavailable"), "This may have been published", `This CYFR is still publishing it. ${look}`],
    [no("answer_lost", "What was asked may or may not have happened.", "uncertain"), "This may have been published", look],
    [no("confirmation_used", "This confirmation was already used."), "This may have been published", `Another window sent it, and shows what happened. ${look}`],
    // Once the release was handed over, anything but that it was taken or a plain no is not known.
    [no("release_unknown", "No clear answer.", "uncertain"), "This may have been published", `The registry gave no clear answer. ${look}`],
    [no("send_uncertain", "The request may or may not have been sent.", "uncertain"), "This may have been published", `No answer came from the registry. ${look}`],
    // Nothing is public of what the registry refused, or could not answer before the release was handed over.
    [no("registry_unavailable", "The registry gave no answer just now. Try again later.", "unavailable"), "That wasn’t done", "The registry gave no answer just now. Try again later."],
    [no("publishing_refused", "The registry didn’t take this.", "forbidden"), "That wasn’t done", "The registry didn’t take this."],
  ];
  for (const [outcome, title, says] of cases) {
    const store = new FakeStore();
    store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { op: "entry.publish", args, idem: "k1", session_id: SESSION } }));
    store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
    const back = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
    back.home.greet();
    await settle();
    back.home.say({ t: "ret", id: (calledBy(back.home).at(-1) as Json).id, ok: {} });
    await settle();
    const again = calledBy(back.home).at(-1) as Json;
    assert.deepEqual([again.op, again.args, again.idem, again.confirmation], ["entry.publish", args, "k1", CARD]);
    back.home.say({ t: "ret", id: again.id, ...outcome });
    await settle();
    const said = back.form.querySelectorAll("h2, p").map((made) => made.textContent).filter(Boolean);
    assert.deepEqual([back.form.open, said.slice(0, 2)], [true, [title, says]], title);
    back.end();
  }
});

/** Whether a form of the kernel's is there that says or asks something, and not only that something is at work. */
const hasSaid = ({ form }: { form: FakeElement }) => form.open && form.getAttribute("aria-busy") === null;

/** A tab that comes back from the account's pages with a signature for the call `kept`, into the session `session`. */
async function comesBack(kept: Json, session = SESSION) {
  const store = new FakeStore();
  store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { op: "pairing.remove", args: { device: "key-1" }, idem: "k1", session_id: SESSION, title: "Remove this device", ...kept } }));
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
  const kernel = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
  kernel.home.greet("app1", "act_1", session);
  await settle();
  const said = () => kernel.form.querySelectorAll("h2, p").map((made) => made.textContent).slice(0, 2);
  return { ...kernel, said, calls: () => calledBy(kernel.home) };
}

test("the application is told once that what its person signed for is done, and of no other ending: another card, one that is not known, and one that is still at work", async () => {
  const cases: [from: string | undefined, outcome: Json, isDone: boolean, isHanded: boolean, says: string[]][] = [
    ["app1", { ok: { removed: {} } }, true, false, ["That device can’t open this CYFR anymore", "Is it lost or stolen? Then remove it everywhere:"]],
    // What the kernel asked for itself, as a credential that is stored, is on the application's pages too.
    [undefined, { ok: { removed: {} } }, true, false, ["That device can’t open this CYFR anymore", "Is it lost or stolen? Then remove it everywhere:"]],
    ["app1", { refusal: { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card: OTHER_CARD } }, false, false, []],
    ["app1", { refusal: { class: "uncertain", reason: "answer_lost", message: "What was asked may or may not have happened.", stage: "once" } }, false, false, ["That may have been done", "What was asked may or may not have happened."]],
    ["app1", { refusal: { class: "conflict", reason: "confirmation_used", message: "Used.", stage: "handler" } }, false, false, ["This was done in another window."]],
    // One that is made again while the first is at work was not refused: it is not handed back to be sent once more.
    ["app1", { refusal: { class: "unavailable", reason: "call_in_progress", message: "This is still being done. Ask again in a moment.", stage: "once" } }, false, false, ["This CYFR is still doing this", "Open the page again in a moment, and check whether it is there before you do it again."]],
    ["app1", { refusal: { class: "conflict", reason: "changed", message: "It was changed.", stage: "handler" } }, false, true, ["That wasn’t done", "It was changed."]],
  ];
  for (const [from, outcome, isDone, isHanded, says] of cases) {
    const back = await comesBack(from === undefined ? {} : { from });
    const app = application(back);
    const told = (what: string) => app.messages.filter((message) => message.t === "home" && message[what]).length;
    back.home.say({ t: "ret", id: back.calls()[0]?.id, ok: {} });
    await settle();
    // The call is held: the application has read its page by now, and nothing is said yet.
    assert.deepEqual([told("signed"), hasSaid(back), back.status.textContent], [0, false, "Working…"]);
    back.home.say({ t: "ret", id: back.calls()[1]?.id, ...outcome });
    for (let turn = 0; turn < 6; turn++) await settle();
    const what = JSON.stringify([from, outcome]);
    assert.deepEqual([told("signed"), back.said().filter(Boolean), back.status.textContent], [isDone ? 1 : 0, says, ""], what);
    back.clock.advance(GUARD_MS);
    back.form.querySelectorAll("button").find((made) => made.textContent === "Close")?.click();
    await settle();
    assert.equal(told("refused"), isHanded ? 1 : 0, what);
    back.end();
  }
});

test("a program that was added for a person's Aqua is told to the application that asked, which goes on with it: nothing of the kernel's lies over that", async () => {
  const added = (args: Json) => ({ op: "program.create", args: { program: "claude-code", command: "cyfr-claude-code claude", folder: { kept: { megabytes: 5120 } }, ...args }, title: "Add this program" });
  const ok = { ok: { created: { program: "claude-code", revision: 1 } } };
  const notice = ["Add this program", "It was added."];
  for (const [from, args, outcome, told, says] of [
    ["app1", { way: "brain" }, ok, "claude-code", []],
    // One that its person filled in is theirs, if only by what they left empty. One of another use is done with that, and another application knows nothing of a window.
    ["app1", { way: "brain", environment: [], keys: [] }, ok, undefined, notice],
    ["app1", { way: "brain", environment: [], keys: [], hosts: ["api.anthropic.com"] }, ok, undefined, notice],
    ["app1", { way: "brain", folder: { scratch: {} } }, ok, undefined, notice],
    ["app1", { way: "terminal" }, ok, undefined, notice],
    ["app2", { way: "brain" }, ok, undefined, notice],
    ["app1", { way: "brain" }, { refusal: { class: "conflict", reason: "program_exists", message: "You have one of that name.", stage: "handler" } }, undefined, ["That wasn’t done", "You have one of that name."]],
  ] as [string, Json, Json, string | undefined, string[]][]) {
    const back = await comesBack({ ...added(args), from });
    const app = application(back);
    back.home.say({ t: "ret", id: back.calls()[0]?.id, ok: {} });
    await settle();
    back.home.say({ t: "ret", id: back.calls()[1]?.id, ...outcome });
    for (let turn = 0; turn < 6; turn++) await settle();
    const said = app.messages.filter(({ t }) => t === "home").map(({ program }) => program).filter(Boolean);
    assert.deepEqual([said, back.said().filter(Boolean), back.status.textContent], [told ? [told] : [], says, ""], JSON.stringify([from, args]));
    back.end();
  }
});

test("while what was signed for is at work its word stands over the page and in the bar until it has ended: nothing closes it, nothing is begun meanwhile, and how it ended takes its place", async () => {
  const WORKS = ["This CYFR is working on it…", "The result shows here."];
  const begins = async () => {
    const back = await comesBack({ from: "app1" });
    const app = application(back);
    const stands = () => [back.form.open, back.said(), back.form.getAttribute("aria-busy"), back.status.textContent];
    assert.deepEqual(stands(), [true, WORKS, "true", "Working…"]);
    back.home.say({ t: "ret", id: back.calls()[0]?.id, ok: {} });
    await settle();
    return { ...back, app, stands, ends: async (outcome: Json) => (back.home.say({ t: "ret", id: back.calls()[1]?.id, ...outcome }), await settle(), await settle()) };
  };
  const done = await begins();
  // It has no key at all. Escape is held back, and a second one, which closes a dialog whatever its page says, brings it back.
  assert.deepEqual(done.form.querySelectorAll("button, input, a"), []);
  const escape = done.form.dispatch("cancel");
  assert.deepEqual([escape.defaultPrevented, ...done.stands()], [true, true, WORKS, "true", "Working…"]);
  done.form.close();
  await settle();
  assert.deepEqual(done.stands(), [true, WORKS, "true", "Working…"]);
  // Neither of the application's forms nor the kernel's own page is opened over it, and however long it takes it stays.
  for (const [id, act] of ["secret_form", "pair_form", "share_form"].entries()) done.app.send({ t: "host", id: id + 1, act });
  done.header.querySelectorAll("button").find((made) => made.textContent === "Security")?.click();
  await settle();
  assert.deepEqual(done.app.replies().map(({ refusal }) => refusal?.reason), ["form_open", "form_open", "form_open"]);
  for (let beat = 0; beat < 60; beat++) {
    done.clock.advance(5_000);
    done.home.say({ t: "ping" });
  }
  assert.deepEqual(done.stands(), [true, WORKS, "true", "Working…"]);
  await done.ends({ ok: { removed: {} } });
  const ENDED = [true, ["That device can’t open this CYFR anymore", "Is it lost or stolen? Then remove it everywhere:"], null, ""];
  assert.deepEqual(done.stands(), ENDED);
  // Escape that was on its way to the word of something at work, which nothing closes, does not close how it ended: not the first, and not a second, which closes a dialog whatever its page says.
  assert.deepEqual([done.form.dispatch("cancel").defaultPrevented, ...done.stands()], [true, ...ENDED]);
  done.form.close();
  await settle();
  assert.deepEqual(done.stands(), ENDED);
  // Nor does Enter or Space, which presses the `Close` that has the focus: that waits for the guard's time as well.
  const close = () => done.form.querySelectorAll("button").find((made) => made.textContent === "Close")?.click();
  close();
  assert.deepEqual(done.stands(), ENDED);
  // Escape in the last instant of the guard's time, which the browser tells of as a dialog that closed only after it: the word it came to is kept, whatever the time is by then.
  done.clock.advance(GUARD_MS - 1);
  close();
  assert.deepEqual(done.stands(), ENDED);
  done.form.dispatch("cancel");
  done.clock.advance(1);
  done.form.close();
  await settle();
  assert.deepEqual(done.stands(), ENDED);
  // That is so once. Now that it has stood, Escape closes it as ever, held back or not.
  assert.equal(done.form.dispatch("cancel").defaultPrevented, false);
  await settle();
  assert.deepEqual([done.form.open, done.form.textContent.includes("That device can’t open this CYFR anymore")], [false, false]);
  done.end();
  // A word that Escape came to and that went with its session is not what a late closing brings back.
  const next = await begins();
  await next.ends({ ok: { removed: {} } });
  next.form.dispatch("cancel");
  next.home.last.heard.close();
  next.clock.advance(250);
  next.home.greet("app1", "act_1", OTHER);
  await settle();
  next.form.dispatch("close");
  await settle();
  assert.deepEqual([next.form.open, next.form.textContent.includes("That device can’t open this CYFR anymore")], [false, false]);
  next.end();
  // A lost connection has its own word in the bar. The call goes on once it is back, and so does its word.
  const lost = await begins();
  lost.home.last.heard.close();
  await settle();
  const LOST = [true, ["Reconnecting…", WORKS[1]], "true", "Reconnecting…"];
  assert.deepEqual(lost.stands(), LOST);
  // However long it is, and whatever its person presses: it does not say that anything is at work.
  for (let beat = 0; beat < 40; beat++) lost.clock.advance(15_000);
  lost.form.close();
  await settle();
  assert.deepEqual(lost.stands(), LOST);
  // Sooner or later a socket is asked for again, which the home answers.
  lost.clock.advance(8_000);
  lost.home.greet("app1", "act_1", SESSION);
  await settle();
  assert.deepEqual(lost.stands(), [true, WORKS, "true", "Working…"]);
  lost.end();
  // Where another card is asked for it, that is what is said: nothing stands there as if it were at work.
  const anew = await begins();
  await anew.ends({ refusal: { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card: OTHER_CARD } });
  assert.deepEqual([anew.form.open, anew.status.textContent], [false, ""]);
  anew.end();
  // It goes with its session.
  const over = await begins();
  over.home.last.heard.close();
  over.clock.advance(250);
  over.home.greet("app1", "act_1", OTHER);
  await settle();
  assert.deepEqual([over.form.open, over.form.getAttribute("aria-busy"), over.status.textContent === "Working…"], [false, null, false]);
  over.end();
});

test("a publication that is at work says that it can take minutes and where its person can go on, but not while the connection is lost, and nothing else that is signed for does", async () => {
  const args = { entry: "r:alice.weather:1.0.0", registry: "https://registry.example", digest: `sha256:${"a".repeat(64)}` };
  const LONG = "Publishing can take a few minutes. Keep this tab open: you can continue in another.";
  const back = await comesBack({ op: "entry.publish", args, title: "Publish this", from: "app1" });
  application(back);
  const says = () => back.form.querySelectorAll("h2, p").map((made) => made.textContent).filter(Boolean);
  assert.deepEqual(says(), ["This CYFR is working on it…", "The result shows here.", LONG]);
  back.home.last.heard.close();
  await settle();
  // Another tab does not reach the home either.
  assert.deepEqual(says(), ["Reconnecting…", "The result shows here."]);
  back.clock.advance(250);
  back.home.greet("app1", "act_1", SESSION);
  await settle();
  assert.deepEqual(says(), ["This CYFR is working on it…", "The result shows here.", LONG]);
  back.end();
  const other = await comesBack({ from: "app1" });
  application(other);
  assert.equal(other.form.querySelectorAll("p").some((made) => made.textContent === LONG), false);
  other.end();
});

test("a card that somebody else raises while what was signed for is at work stands over its word, and is answered as ever", async () => {
  const back = await comesBack({ from: "app1" });
  application(back);
  back.home.say({ t: "ret", id: back.calls()[0]?.id, ok: {} });
  await settle();
  back.home.say({ t: "ev", id: back.reading("system.cards"), seq: 1, data: { ...line, card: OTHER_CARD } });
  assert.deepEqual([back.system.open, back.form.open], [true, true]);
  back.home.say({ t: "ret", id: back.calls()[1]?.id, ok: { removed: {} } });
  await settle();
  assert.deepEqual([back.system.open, back.said()], [true, ["That device can’t open this CYFR anymore", "Is it lost or stolen? Then remove it everywhere:"]]);
  back.clock.advance(GUARD_MS);
  back.system.querySelectorAll("button").find((made) => made.textContent === "Deny")?.click();
  await settle();
  back.home.say({ t: "ret", id: back.home.sent.at(-1)?.id, ok: {} });
  await settle();
  assert.deepEqual([back.system.open, back.form.open, back.said()], [false, true, ["That device can’t open this CYFR anymore", "Is it lost or stolen? Then remove it everywhere:"]]);
  back.end();
});

test("whoever comes back from signing for a publication is on the page of that entry: the application that asked for it is told it once, and no other", async () => {
  const ENTRY = "r:alice.weather:1.0.0";
  const kept = { op: "entry.publish", args: { entry: ENTRY, registry: "https://registry.example", digest: `sha256:${"a".repeat(64)}` }, title: "Publish this", from: "app1" };
  /** Comes back for the call `kept`, having left from `page`, into the application `app1`: the kernel, and what each first word to an application said of a page and an entry. */
  const back = async (kept: Json, page: string) => {
    const store = new FakeStore();
    store.setItem("cyfr.page", JSON.stringify({ page }));
    store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { idem: "k1", session_id: SESSION, ...kept } }));
    store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
    const kernel = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
    kernel.home.greet("app1");
    const app = application(kernel);
    await until(() => app.messages.some(({ t }) => t === "home"));
    const [first] = app.messages.filter(({ t }) => t === "home");
    return { kernel, app, told: [first?.page, first?.entry] };
  };
  const mine = await back(kept, "entries");
  assert.deepEqual(mine.told, ["entries", ENTRY]);
  assert.equal([...mine.kernel.store.held].some(([key, value]) => key === "cyfr.page" && value !== '{"page":"entries"}'), false, "the tab keeps the page alone");
  mine.kernel.end();
  // Asked for by another application, from another page, or a call that publishes nothing: the page is said, and no entry.
  for (const [other, page] of [[{ ...kept, from: "app2" }, "entries"], [{ ...kept, from: undefined }, "entries"], [kept, "settings.registries"], [{ ...kept, op: "entry.remove", args: { entry: "r:alice.weather" } }, "entries"]] as const) {
    const said = await back(other, page);
    assert.deepEqual(said.told, [page, undefined], JSON.stringify(other));
    said.kernel.end();
  }
});

test("a call of the application's that is refused once it was signed for is handed back to that application, once, and to nobody else", async () => {
  const no = { class: "invalid_argument", reason: "not_a_text", message: "Only NODE_ENV, LOG_LEVEL and TZ are given as a text.", stage: "handler" };
  const kept = { op: "pairing.remove", args: { device: "key-1" } };
  /** Comes back with the signature for a call that `from` asked for, into the application `app`, and has the home answer the call made again with `outcome`. What each `home` message the application heard said of a refused call. */
  const returns = async (from: string | undefined, app: string, outcome: Json, session = SESSION) => {
    const store = new FakeStore();
    store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { ...kept, idem: "k1", session_id: SESSION, title: "Remove this device", ...(from === undefined ? {} : { from }) } }));
    store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
    const kernel = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
    kernel.home.greet(app, "act_1", session);
    const heard = application(kernel);
    await settle();
    const [settled] = calledBy(kernel.home);
    kernel.home.say({ t: "ret", id: settled?.id, ok: {} });
    await settle();
    kernel.home.say({ t: "ret", id: calledBy(kernel.home)[1]?.id, ...outcome });
    await until(() => hasSaid(kernel));
    await settle();
    const said = kernel.form.querySelectorAll("h2, p").map((made) => made.textContent).slice(0, 2);
    const told = () => heard.messages.filter(({ t }) => t === "home").map(({ refused }) => refused);
    // Nothing is handed over while the kernel's own word stands over the application.
    assert.deepEqual(told().filter(Boolean), []);
    kernel.clock.advance(GUARD_MS);
    kernel.form.querySelectorAll("button").find((made) => made.textContent === "Close")?.click();
    await settle();
    return { kernel, heard, told, said };
  };
  // The application that asked hears its home first, and then once more with its own call, as it was sent. The kernel says why it was refused.
  const mine = await returns("app1", "app1", { refusal: no });
  assert.deepEqual([mine.told(), mine.said], [[undefined, { ...kept, why: no.message }], ["That wasn’t done", no.message]]);
  // An application that takes the focus under the kernel's word of it is taken down, as any is. The call is kept for it all the same: the one that is loaded anew, once that word is closed, hears of it.
  const taken = await (async () => {
    const store = new FakeStore();
    store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { ...kept, idem: "k1", session_id: SESSION, title: "Remove this device", from: "app1" } }));
    store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
    const kernel = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
    kernel.home.greet("app1");
    const first = application(kernel);
    await settle();
    kernel.home.say({ t: "ret", id: calledBy(kernel.home)[0]?.id, ok: {} });
    await settle();
    kernel.home.say({ t: "ret", id: calledBy(kernel.home)[1]?.id, refusal: no });
    await until(() => hasSaid(kernel));
    const page = globalThis.document as unknown as FakeDocument;
    page.activeElement = page.body;
    page.tell("blur");
    assert.deepEqual([kernel.frames(), first.messages.some(({ refused }) => refused)], [[], false]);
    kernel.clock.advance(GUARD_MS);
    kernel.form.querySelectorAll("button").find((made) => made.textContent === "Close")?.click();
    await until(() => kernel.frames().length === 1);
    const anew = application(kernel);
    await until(() => anew.messages.some(({ refused }) => refused));
    return { kernel, told: anew.messages.flatMap(({ refused }) => (refused ? [refused] : [])) };
  })();
  assert.deepEqual(taken.told, [{ ...kept, why: no.message }]);
  taken.kernel.end();
  // It is told once: whatever its home says after says nothing of it, and neither does the tab, loaded anew.
  mine.kernel.home.last.heard.close();
  mine.kernel.clock.advance(250);
  mine.kernel.home.greet("app1");
  await settle();
  assert.deepEqual([mine.told().filter(Boolean), mine.kernel.store.getItem("cyfr.waiting")], [[{ ...kept, why: no.message }], "{}"]);
  mine.kernel.end();
  // Another application than the one that asked is told nothing of it, and neither is any of what the kernel asked for itself.
  for (const [from, app] of [["app1", "app2"], [undefined, "app1"]] as const) {
    const other = await returns(from, app, { refusal: no });
    assert.deepEqual(other.told(), [undefined], `${from} in ${app}`);
    other.kernel.end();
  }
  // What was done, and what may have been done, is no refusal to fill in again.
  for (const outcome of [{ ok: { removed: { device: "key-1" } } }, { refusal: { class: "uncertain", reason: "answer_lost", message: "Lost.", stage: "surface" } }]) {
    const none = await returns("app1", "app1", outcome);
    assert.deepEqual(none.told().filter(Boolean), [], JSON.stringify(outcome));
    none.kernel.end();
  }
});

test("cards that are set aside are counted in the bar, with when the first runs out where that is soon, and are asked again from there", async (t) => {
  // At noon, by the clock of wherever this runs: a time of another day is said with its day.
  t.mock.timers.enable({ apis: ["Date"], now: new Date(2026, 11, 31, 12) });
  const kernel = await document_();
  kernel.home.greet("app1");
  const app = application(kernel);
  await settle();
  const count = kernel.header.elements.at(-1) as FakeElement;
  const [soon, late] = [Date.now() + 600_000, Date.now() + 7_200_000];
  const at = new Date(soon).toLocaleTimeString(undefined, { timeStyle: "short" });
  const press = (label: string) => kernel.system.querySelectorAll("button").find((made) => made.textContent === label)?.click();
  const cards = [{ ...line, deadline: late }, { ...line, card: CARD.replace(/.$/, "1"), title: "Send another?", deadline: soon }];
  for (const [seq, data] of cards.entries()) kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: seq + 1, data });
  assert.deepEqual([count.hidden, kernel.system.open], [true, true]);
  // What is set aside is counted with when the first of it runs out: setting a card aside stops no deadline.
  kernel.clock.advance(GUARD_MS);
  press("Later");
  assert.deepEqual([count.hidden, count.textContent, kernel.system.querySelectorAll("h2")[0]?.textContent], [false, `1 card, until ${new Date(late).toLocaleTimeString(undefined, { timeStyle: "short" })}`, "Send another?"]);
  kernel.clock.advance(GUARD_MS);
  press("Later");
  assert.deepEqual([count.hidden, count.textContent, kernel.system.open], [false, `2 cards, one until ${at}`, false]);
  // The application is told that nothing is asked now and that two wait, and the home is told nothing.
  await until(() => app.messages.some(({ t, open, waiting }) => t === "sys_state" && !open && waiting === 2));
  assert.deepEqual([app.messages.at(-1), calledBy(kernel.home)], [{ t: "sys_state", open: false, waiting: 2 }, []]);
  // An application that is loaded while they are set aside is told how many wait, as the one before was.
  kernel.home.last.heard.close();
  kernel.clock.advance(250);
  kernel.home.greet("app2");
  const next = application(kernel);
  await until(() => next.messages.some(({ t }) => t === "sys_state"));
  assert.deepEqual([next.messages.find(({ t }) => t === "sys_state"), count.textContent], [{ t: "sys_state", open: false, waiting: 2 }, `2 cards, one until ${at}`]);
  // Pressed, the count takes them up again, the first of them first.
  count.click();
  assert.deepEqual([count.hidden, kernel.system.open, kernel.system.querySelectorAll("h2")[0]?.textContent], [true, true, line.title]);
  kernel.end();
});

test("a card says how long it may still be answered, and so does the count once it is set aside: in seconds that count down where that is short", async (t) => {
  let now = Date.UTC(2026, 11, 31, 9, 0);
  t.mock.method(Date, "now", () => now);
  const kernel = await document_();
  const count = kernel.header.elements.at(-1) as FakeElement;
  kernel.home.greet();
  const time = () => kernel.system.elements.find((made) => made.getAttribute("class") === "time")?.textContent;
  const asks = (seq: number, more: Json) => kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq, data: { ...line, revision: seq, ...more } });
  // Time passes, and the kernel looks.
  const passes = (ms: number) => ((now += ms), kernel.clock.advance(50));
  const press = (label: string) => kernel.system.querySelectorAll("button").find((made) => made.textContent === label)?.click();
  asks(1, {});
  assert.equal(time(), undefined);
  asks(2, { deadline: now + 121_000 });
  // By its reader's own clock, as every other time they read, and with the day where that is not today.
  const ends = new Date(now + 121_000);
  const [day, at] = [ends.toLocaleDateString(undefined, { day: "numeric", month: "short" }), ends.toLocaleTimeString(undefined, { timeStyle: "short" })];
  assert.ok([`This can be answered until ${at}.`, `This can be answered until ${day}, ${at}.`].includes(time() ?? ""), time());
  kernel.clock.advance(GUARD_MS);
  passes(2_000);
  assert.equal(time(), "This can be answered for 119 more seconds.");
  passes(90_500);
  // Half a second of it is left as well. The count holds nothing back: a press is taken as ever.
  assert.equal(time(), "This can be answered for 29 more seconds.");
  press("Later");
  assert.deepEqual([kernel.system.open, count.hidden, count.textContent], [false, false, "1 card, for 29 more seconds"]);
  // Its time is over once nothing of it is left, and not before: on both surfaces.
  passes(27_501);
  for (const left of [999, 1]) {
    assert.equal(count.textContent, "1 card, for 1 more second", `${left} ms`);
    count.click();
    assert.equal(time(), "This can be answered for 1 more second.", `${left} ms`);
    kernel.clock.advance(GUARD_MS);
    press("Later");
    passes(left === 999 ? 998 : 1);
  }
  // Its time is over by this browser's clock, and the home has not said what came of it, as while it is out of reach: no moment is promised, however long that takes.
  assert.equal(count.textContent, "1 card, out of time");
  count.click();
  for (const later of [0, 600_000]) {
    passes(later);
    assert.equal(time(), "Time’s up. Waiting for this CYFR to say what happened.");
  }
  kernel.clock.advance(GUARD_MS);
  // A browser that translates the page writes over neither.
  assert.deepEqual([count, kernel.system.elements.find((made) => made.getAttribute("class") === "time")].map((made) => made?.getAttribute("translate")), ["no", "no"]);
  press("Later");
  // The widest it ever says stands behind it, so that it is as wide from the first.
  assert.deepEqual(count.getAttribute("data-room")?.split("\n"), ["1 card, out of time", "1 card, for 120 more seconds", `1 card, ${LONGEST[1]}`]);
  // The room is kept for a time as its reader's clock writes one, with its day.
  const wide = new Date(2000, 8, 30, 22, 0);
  assert.equal(LONGEST[1], `until ${wide.toLocaleDateString(undefined, { day: "numeric", month: "short" })}, ${wide.toLocaleTimeString(undefined, { timeStyle: "short" })}`);
  // Of two, the first that runs out is counted.
  asks(3, { card: OTHER_CARD, deadline: now + 40_000 });
  kernel.clock.advance(GUARD_MS);
  press("Later");
  asks(4, { state: "expired", deadline: now });
  asks(5, { card: fixtureId("card", 3), deadline: now + 60_000 });
  kernel.clock.advance(GUARD_MS);
  press("Later");
  assert.equal(count.textContent, "2 cards, one for 40 more seconds");
  passes(41_000);
  assert.equal(count.textContent, "2 cards, one out of time");
  kernel.end();
});

test("a card that was set aside goes from the count by itself once its time is over, with nobody pressing anything", async () => {
  const kernel = await document_();
  const count = kernel.header.elements.at(-1) as FakeElement;
  kernel.home.greet();
  const tells = (seq: number, more: Json) => kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq, data: { ...line, revision: seq, deadline: Date.now() + 300_000, ...more } });
  tells(1, {});
  kernel.clock.advance(GUARD_MS);
  kernel.system.querySelectorAll("button").find((made) => made.textContent === "Later")?.click();
  assert.deepEqual([kernel.system.open, count.hidden], [false, false]);
  tells(2, { state: "expired", verdicts: [] });
  assert.deepEqual([kernel.system.open, count.hidden, calledBy(kernel.home)], [false, true, []]);
  kernel.end();
});

test("a card's time is the home's: where this device's clock is wrong it shows another, and the home alone says whether an answer came in time", async (t) => {
  const now = Date.UTC(2026, 11, 31, 9, 0);
  for (const [wrong, says] of [[1_200_000, /^Time’s up\. Waiting for this CYFR/], [-1_200_000, /^This can be answered until /]] as const) {
    const clock = t.mock.method(Date, "now", () => now + wrong);
    const kernel = await document_();
    kernel.home.greet();
    application(kernel);
    await settle();
    const said = (name: string) => kernel.system.all.find((made) => made.getAttribute("class") === name)?.textContent ?? "";
    kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: { ...line, deadline: now + 300_000 } });
    assert.match(said("time"), says);
    kernel.clock.advance(GUARD_MS);
    kernel.system.querySelectorAll("button").find((made) => made.textContent === "Allow once")?.click();
    const asked = kernel.home.sent.filter(({ op }) => op === "system.settle");
    assert.equal(asked.length, 1, `${wrong}`);
    const message = "This card has expired.";
    kernel.home.say({ t: "ret", id: asked[0]?.id, refusal: { class: "conflict", reason: "card_settled", message, stage: "handler" } });
    await until(() => said("status") === message);
    kernel.end();
    clock.mock.restore();
  }
});

test("whatever moves an answer has all wait anew, in the step that moved it: on a card, in a form, and in the bar", async () => {
  const kernel = await document_();
  kernel.home.greet();
  const app = application(kernel);
  const held = () => (globalThis.document as unknown as FakeDocument).body.getAttribute("data-held");
  const key = (within: FakeElement, label: string) => within.querySelectorAll("button").find((made) => made.textContent === label) as FakeElement;
  /** What stands above the answers changes, and `by` how much they move for it. */
  const changes = async (above: FakeElement, moved: FakeElement, by: number) => {
    moved.offsetTop += by;
    above.textContent = `${above.textContent}.`;
    await settle();
  };
  const settled = () => kernel.home.sent.filter(({ op }) => op === "system.settle").length;
  await settle();
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: { ...line, deadline: Date.now() + 60_000 } });
  await settle();
  kernel.clock.advance(GUARD_MS);
  assert.equal(held(), "");
  const above = kernel.system.all.find((made) => made.getAttribute("class") === "status") as FakeElement;
  await changes(above, key(kernel.system, "Allow once"), 0);
  assert.equal(held(), "", "what is said and moves nothing holds nothing back");
  await changes(above, key(kernel.system, "Allow once"), 11);
  assert.equal(held(), "guard all");
  key(kernel.system, "Allow once").click();
  assert.equal(settled(), 0);
  // What moves it and changes nothing of the page is seen at the next look.
  kernel.clock.advance(GUARD_MS);
  assert.equal(held(), "");
  key(kernel.system, "Deny").offsetLeft += 5;
  kernel.clock.advance(50);
  assert.equal(held(), "guard all");
  kernel.clock.advance(GUARD_MS);
  key(kernel.system, "Allow once").click();
  assert.equal(settled(), 1);
  kernel.home.say({ t: "ret", id: kernel.home.sent.at(-1)?.id, ok: {} });
  await settle();
  // The bar, which what else is said beside it moves.
  app.send({ t: "host", id: 1, act: "copy", arg: "Example" });
  const bar = kernel.header.querySelectorAll("aside")[0] as FakeElement;
  await until(() => !bar.hidden);
  kernel.clock.advance(GUARD_MS);
  assert.equal(held(), "");
  await changes(kernel.status, key(bar, "Copy"), 20);
  assert.equal(held(), "guard all");
  key(bar, "Copy").click();
  await settle();
  assert.deepEqual([kernel.copied, bar.hidden], [[], false]);
  key(bar, "Cancel").click();
  // A form.
  app.send({ t: "host", id: 2, act: "secret_form" });
  await until(() => kernel.form.open);
  await settle();
  kernel.clock.advance(GUARD_MS);
  assert.equal(held(), "");
  await changes(kernel.form.querySelectorAll("h2")[0] as FakeElement, key(kernel.form, "Continue"), 20);
  assert.equal(held(), "guard all");
  kernel.end();
});

test("back with a signature, the kernel says that what was signed for is done, whatever it was", async () => {
  const kernel = await comesBack({});
  const [settled] = kernel.calls();
  kernel.home.say({ t: "ret", id: settled?.id, ok: {} });
  await settle();
  const again = kernel.calls()[1] as Json;
  assert.deepEqual([again.op, again.idem, again.confirmation], ["pairing.remove", "k1", CARD]);
  kernel.home.say({ t: "ret", id: again.id, ok: { removed: { device: "key-1" } } });
  await settle();
  assert.deepEqual([kernel.form.open, kernel.said()], [true, ["That device can’t open this CYFR anymore", "Is it lost or stolen? Then remove it everywhere:"]]);
  kernel.end();
});

test("a signature that comes back into another session settles nothing and makes no call, and one that comes back late by the browser's clock is the home's to judge", async () => {
  const theirs = await comesBack({}, OTHER);
  assert.deepEqual([theirs.calls(), theirs.said()], [[], ["That wasn’t done", "You signed in again after you asked for this, so it wasn’t done. Ask for it again."]]);
  assert.equal(theirs.store.getItem("cyfr.waiting"), "{}");
  theirs.end();

  const late = await comesBack({ deadline: Date.now() - 86_400_000 });
  assert.deepEqual(late.calls().map(({ op }) => op), ["system.settle"]);
  late.home.say({ t: "ret", id: late.calls()[0]?.id, refusal: { class: "conflict", reason: "card_settled", message: "This card has expired.", stage: "handler" } });
  await settle();
  // It was never signed: the call is not made again, no card comes of it, and one thing is said.
  assert.deepEqual([late.calls().map(({ op }) => op), late.said(), late.store.getItem("cyfr.waiting")], [["system.settle"], ["This card has expired.", ""], "{}"]);
  late.end();
});

test("a sign-in's return is exchanged at the door before the socket opens", async () => {
  const store = new FakeStore();
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "sign_in" }));
  const kernel = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
  assert.deepEqual(kernel.doors(), [{ signed: "c2lnbmVk" }]);
  assert.equal(store.getItem("cyfr.handoff"), null);
  assert.equal(kernel.home.sockets.length, 1);

  // Only a session makes the page's address the home's own: with none, it stays where sign-in returns to.
  kernel.home.last.heard.open();
  kernel.home.say({ t: "revoke", reason: "no_session" });
  assert.equal(kernel.arrivals(), 0);
  kernel.signIn.click();
  await settle();
  const signedIn = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
  signedIn.home.greet();
  assert.equal(signedIn.arrivals(), 1);
  signedIn.end();
});

/** The home answers that nobody is signed in. */
function nobody(kernel: Awaited<ReturnType<typeof document_>>): void {
  kernel.home.last.heard.open();
  kernel.home.say({ t: "revoke", reason: "no_session" });
}

/** What is said of a link the home did not take, by the page it was opened at. */
const DEAD: Record<string, string> = {
  "/setup": "This setup link no longer works. Ask for a new one.",
  "/invite": "This invitation didn’t work. It was used, cancelled or expired, or this account is blocked here. Ask the person who sent it for a new one.",
};
/** What the home itself refuses each link with, once it is the end of that link. */
const ENDED: Record<string, Json> = {
  "/setup": { class: "forbidden", reason: "setup_closed", message: "This setup link opens nothing. Ask for a new one.", stage: "handler" },
  "/invite": { class: "forbidden", reason: "not_admitted", message: "This CYFR doesn’t let this account in.", stage: "handler" },
};

/** What a home's own links hold: the token it is set up by, and an invitation's code. */
const links = [
  { page: "/setup", door: "/auth/setup", word: "a1".repeat(32), name: "token", says: "Set up this CYFR" },
  { page: "/invite", door: "/auth/invite", word: Buffer.alloc(32, 7).toString("base64url"), name: "code", says: "Join this CYFR" },
] as const;

test("a link that sets up a home or invites to it is signed for, and its word goes to its own door, once", async () => {
  for (const { page, door, word, name, says } of links) {
    // The tab had left to sign in, and kept something of whoever was here before.
    const store = new FakeStore();
    store.setItem("cyfr.handoff", JSON.stringify({ kind: "sign_in" }));
    store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { op: "vault.put", args: VAULT_PUT, idem: "k1", session_id: SESSION } }));
    const kernel = await document_({ store, page, fragment: word });
    // The word is out of the address and in the tab, in place of all it kept: loaded again, the page is as it was.
    const kept = [["cyfr.handoff", JSON.stringify({ kind: page.slice(1), [name]: word })]];
    assert.deepEqual([kernel.address(), kernel.posts, [...store.held]], [page, [], kept]);
    const again = await document_({ store, page });
    nobody(again);
    assert.deepEqual([again.signIn.textContent, again.posts, [...store.held]], [says, [], kept]);
    assert.deepEqual([kernel.signIn.textContent, kernel.signIn.hidden, kernel.status.textContent, kernel.home.sockets.length], [says, false, "", 0]);

    // Pressed, it asks its own door, and the tab keeps what it left with.
    kernel.signIn.click();
    await settle();
    assert.deepEqual(kernel.posts, [[door, "{}", {}]]);
    assert.deepEqual(kernel.left, ["https://accounts.example/account/sign#cmVxdWVzdA"]);
    assert.deepEqual([...store.held], kept);

    // Back, the word and what was signed are handed over together, and neither is kept.
    const back = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
    assert.deepEqual(back.posts, [[door, JSON.stringify({ signed: "c2lnbmVk", [name]: word }), {}]]);
    assert.deepEqual([[...store.held], back.address(), back.home.sockets.length, back.signIn.textContent], [[], "/login", 1, ""]);
    back.home.greet();
    assert.deepEqual([back.arrivals(), back.signIn.hidden, back.frames()], [1, true, [["iframe", "/_app/app1/index.html"]]]);
    back.end();
  }
});

test("back with nothing signed, as when getting a name outlasts the request, the link's door is there to ask again with the same word", async () => {
  for (const { page, door, word, name, says } of links) {
    const handoff = JSON.stringify({ kind: page.slice(1), [name]: word });
    const store = new FakeStore();
    store.setItem("cyfr.handoff", handoff);
    // However often the page is loaded, at the link's own address or where the account's pages lead back to.
    for (const at of [page, page, "/login", "/login"]) {
      const loaded = await document_({ store, page: at });
      // Whether somebody is signed in is asked first, and the word outlasts a load in between.
      assert.deepEqual([loaded.signIn.hidden, loaded.home.sockets.length, [...store.held]], [true, 1, [["cyfr.handoff", handoff]]], at);
      nobody(loaded);
      assert.deepEqual([loaded.signIn.textContent, loaded.signIn.hidden, loaded.status.textContent, loaded.posts], [says, false, "", []], at);
    }
    // Of another link's page it opens nothing.
    store.setItem("cyfr.handoff", handoff);
    const other = await document_({ store, page: page === "/setup" ? "/invite" : "/setup" });
    assert.deepEqual([other.signIn.textContent, other.home.sockets.length], ["", 1]);
    other.end();

    store.setItem("cyfr.handoff", handoff);
    const back = await document_({ store, page: "/login" });
    nobody(back);
    assert.deepEqual([back.signIn.textContent, back.signIn.hidden, back.status.textContent, back.posts], [says, false, "", []]);
    back.signIn.click();
    await settle();
    // The door is asked for a new request, and the account's pages get that alone.
    assert.deepEqual(back.posts, [[door, "{}", {}]]);
    assert.deepEqual([back.left, [...store.held]], [["https://accounts.example/account/sign#cmVxdWVzdA"], [["cyfr.handoff", handoff]]]);
    const again = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
    assert.deepEqual(again.posts, [[door, JSON.stringify({ signed: "c2lnbmVk", [name]: word }), {}]]);
    again.end();

    // Whoever opens the home's own address instead has given the link up: it opens as it ever does.
    store.setItem("cyfr.handoff", handoff);
    const own = await document_({ store });
    assert.deepEqual([own.home.sockets.length, own.signIn.textContent, [...store.held]], [1, "", []]);
    own.end();
  }
});

test("a word the tab kept is offered to nobody who is signed in: a browser may bring back one that was used", async () => {
  for (const { page, word, name } of links) {
    for (const at of [page, "/login"]) {
      const store = new FakeStore();
      store.setItem("cyfr.handoff", JSON.stringify({ kind: page.slice(1), [name]: word }));
      const kernel = await document_({ store, page: at });
      kernel.home.greet();
      assert.deepEqual([kernel.signIn.hidden, kernel.status.textContent, kernel.frames().length, kernel.arrivals()], [true, "", 1, 1], at);
      assert.deepEqual([kernel.posts, [...store.held]], [[], []], at);
      // Signed out of later, the page is at sign-in, and the word is no more.
      kernel.home.say({ t: "revoke", reason: "signed_out" });
      assert.deepEqual([kernel.signIn.textContent, kernel.status.textContent], ["Sign in", "Sign in to open this CYFR."], at);
    }
  }
});

test("a card's address opened in a tab where a link waits, or that left to sign, opens the home: only where the account's pages lead back to is an answer read", async () => {
  const waits = [...links.map(({ page, word, name }) => ({ kind: page.slice(1), [name]: word })), { kind: "sign_in" }, { kind: "confirm", card: CARD, revision: 2 }];
  for (const left of waits) {
    const store = new FakeStore();
    store.setItem("cyfr.handoff", JSON.stringify(left));
    const kernel = await document_({ store, fragment: CARD });
    kernel.home.greet();
    await settle();
    assert.deepEqual([kernel.posts, calledBy(kernel.home), [...store.held]], [[], [], []], left.kind);
    assert.deepEqual([kernel.status.textContent, kernel.frames().length], ["", 1], left.kind);
    kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
    assert.equal(kernel.system.open, true, left.kind);
    kernel.end();
  }
});

test("a door that is not reached was handed nothing: the word is there to try again with", async () => {
  for (const { page, word, name, says } of links) {
    const handoff = JSON.stringify({ kind: page.slice(1), [name]: word });
    const store = new FakeStore();
    store.setItem("cyfr.handoff", handoff);
    const kernel = await document_({ store, page: "/login", fragment: "c2lnbmVk", unreached: true });
    assert.deepEqual([kernel.signIn.textContent, kernel.status.textContent, [...store.held]], [says, "This CYFR couldn’t be reached.", [["cyfr.handoff", handoff]]]);
  }
});

test("a tab that keeps nothing opens a link all the same", async () => {
  for (const { page, word, says } of links) {
    const store = new FakeStore();
    store.setItem = () => {
      throw new DOMException("The quota has been exceeded.", "QuotaExceededError");
    };
    const kernel = await document_({ store, page, fragment: word });
    assert.deepEqual([kernel.signIn.textContent, kernel.signIn.hidden], [says, false]);
  }
});

test("a word is gone from the tab before its door hears it, and one that is refused is not handed over again", async () => {
  for (const { page, door, word, name } of links) {
    const store = new FakeStore();
    store.setItem("cyfr.handoff", JSON.stringify({ kind: page.slice(1), [name]: word }));
    const kernel = await document_({ store, page: "/login", fragment: "c2lnbmVk", refuses: ENDED[page] as Json });
    assert.deepEqual([kernel.posts.map(([path]) => path), kernel.shown], [[door], [["/login", []]]]);
    // Its person is at sign-in, and no older session is opened in place of the one that was asked for.
    assert.deepEqual([kernel.home.sockets.length, kernel.signIn.hidden, kernel.signIn.textContent, kernel.status.textContent, kernel.frames()], [0, false, "Sign in", DEAD[page], []]);
    const again = await document_({ store, page: "/login" });
    assert.deepEqual([again.posts, [...store.held]], [[], []]);
    again.end();

    // A door that gives nothing to sign judges no link: its word has not been handed over yet. It says to try again, nothing is left for, and the same button stands.
    const closed = await document_({ store, page, fragment: word, refuses: true });
    closed.signIn.click();
    await settle();
    assert.deepEqual([closed.left, closed.status.textContent, closed.signIn.hidden, closed.signIn.textContent === "Sign in"], [[], "That didn’t sign you in. Try again.", false, false]);
    closed.end();

    // A link is not called dead for a reason that passes: a home that is busy, a signature whose time ran out, an answer that cannot be read. It says so, the tab keeps the word, and its button can be pressed again.
    const passing: [Json | boolean, string][] = [
      [{ class: "unavailable", reason: "busy", message: "This CYFR is busy. Try again in a moment.", stage: "handler" }, "This CYFR is busy. Try again in a moment."],
      [{ class: "forbidden", reason: "signature_refused", message: "That didn’t sign you in. Try again.", stage: "handler" }, "That didn’t sign you in. Try again."],
      [true, "That didn’t sign you in. Try again."],
    ];
    for (const [refuses, says] of passing) {
      const kept = new FakeStore();
      kept.setItem("cyfr.handoff", JSON.stringify({ kind: page.slice(1), [name]: word }));
      const back = await document_({ store: kept, page: "/login", fragment: "c2lnbmVk", refuses });
      assert.deepEqual([back.status.textContent, back.signIn.hidden, back.signIn.textContent === "Sign in", [...kept.held]], [says, false, false, [["cyfr.handoff", JSON.stringify({ kind: page.slice(1), [name]: word })]]], JSON.stringify(refuses));
      back.end();
    }
  }
});

test("whoever is not let in reads why, and whoever was removed is told that whichever way they come", async () => {
  const of = (reason: string, message: string) => ({ class: "forbidden", reason, message, stage: "handler" });
  const removed = of("removed", "This CYFR's administrators took you out of it. What you kept is still here.");
  const stranger = of("not_admitted", "This CYFR doesn’t let this account in.");
  const comes = async (left: Json, refuses: Json) => {
    const store = new FakeStore();
    store.setItem("cyfr.handoff", JSON.stringify(left));
    const kernel = await document_({ store, page: "/login", fragment: "c2lnbmVk", refuses });
    return kernel;
  };
  for (const refuses of [removed, stranger]) {
    const kernel = await comes({ kind: "sign_in" }, refuses);
    kernel.home.last.heard.open();
    kernel.home.say({ t: "revoke", reason: "no_session" });
    assert.deepEqual([kernel.status.textContent, kernel.signIn.hidden], [refuses.message, false]);
    kernel.end();
    // Somebody who is signed in here still is not told of the account that was refused.
    const open = await comes({ kind: "sign_in" }, refuses);
    open.home.greet();
    assert.deepEqual([open.status.textContent, open.signIn.hidden], ["", true]);
    open.end();
  }
  for (const { page, word, name } of links) {
    for (const [refuses, says] of [[removed, removed.message], [ENDED[page] as Json, DEAD[page]]] as const) {
      const kernel = await comes({ kind: page.slice(1), [name]: word }, refuses);
      assert.deepEqual([kernel.status.textContent, kernel.signIn.hidden, kernel.home.sockets.length], [says, false, 0]);
    }
  }
});

/** Moves `clock` past `times` waits of a page whose home is busy. */
async function waits(clock: FakeClock, times: number) {
  for (let nth = 0; nth < times; nth++) {
    await settle();
    clock.advance(3_000);
  }
  await settle();
}

test("a home that is busy is handed a link again until it reads it, and one that stays busy leaves the link as good as it was", async () => {
  for (const { page, door, word, name, says } of links) {
    const handoff = JSON.stringify({ kind: page.slice(1), [name]: word });
    const store = new FakeStore();
    store.setItem("cyfr.handoff", handoff);
    const clock = new FakeClock();
    const opening = document_({ store, page: "/login", fragment: "c2lnbmVk", clock, busy: 2 });
    await waits(clock, 2);
    const kernel = await opening;
    const handed = [door, JSON.stringify({ signed: "c2lnbmVk", [name]: word }), {}];
    assert.deepEqual([kernel.posts, kernel.home.sockets.length, kernel.status.textContent], [[handed, handed, handed], 1, ""]);
    kernel.end();

    store.setItem("cyfr.handoff", handoff);
    const staying = document_({ store, page: "/login", fragment: "c2lnbmVk", clock, busy: 10 });
    await waits(clock, 9);
    const stayed = await staying;
    assert.deepEqual([stayed.posts.length, stayed.home.sockets.length], [10, 0]);
    assert.deepEqual([stayed.signIn.textContent, stayed.signIn.hidden, stayed.status.textContent], [says, false, "This CYFR is busy. Try again in a moment."]);
    // Pressed, it asks the link's own door, and leaves with the link's word.
    stayed.signIn.click();
    await settle();
    assert.deepEqual([stayed.posts.at(-1), stayed.left.length, store.getItem("cyfr.handoff")], [[door, "{}", {}], 1, handoff]);
  }
});

test("a link that was read and refused for coming too often is not handed over again, and is asked for anew once the home takes more", async () => {
  for (const { page, door, word, name, says } of links) {
    const store = new FakeStore();
    store.setItem("cyfr.handoff", JSON.stringify({ kind: page.slice(1), [name]: word }));
    const kernel = await document_({ store, page: "/login", fragment: "c2lnbmVk", often: 37 });
    assert.deepEqual([kernel.posts.map(([path]) => path), kernel.home.sockets.length], [[door], 0]);
    assert.deepEqual([kernel.signIn.textContent, kernel.signIn.hidden, kernel.signIn.disabled], [says, false, true]);
    assert.equal(kernel.status.textContent, "Too many tries. Try again in 37 seconds.");
    kernel.clock.advance(36_000);
    await settle();
    assert.deepEqual([kernel.signIn.disabled, kernel.posts.length], [true, 1]);
    kernel.clock.advance(1_000);
    assert.deepEqual([kernel.signIn.disabled, kernel.status.textContent, kernel.posts.length], [false, "", 1]);
    kernel.signIn.click();
    await settle();
    // What was signed is spent: it asks for something new to sign, at the link's own door.
    assert.deepEqual(kernel.posts.at(-1), [door, "{}", {}]);
  }
});

test("signing out is asked once for a press, however busy the home is", async () => {
  const kernel = await document_({ busy: 1 });
  kernel.home.greet();
  kernel.own.querySelectorAll("button").find((made) => made.textContent === "Sign out")?.click();
  await waits(kernel.clock, 3);
  assert.deepEqual([kernel.posts.length, kernel.status.textContent], [1, "You are still signed in. Try again in a moment."]);
});

test("a sign-in at a busy home is said to wait, and goes on once the home reads it", async () => {
  const kernel = await document_({ busy: 1 });
  kernel.home.last.heard.open();
  kernel.home.say({ t: "revoke", reason: "no_session" });
  const { textContent: stood } = kernel.status;
  kernel.signIn.click();
  await settle();
  assert.deepEqual([kernel.status.textContent, kernel.left], ["This CYFR is busy. Trying again…", []]);
  kernel.clock.advance(3_000);
  await settle();
  assert.deepEqual([kernel.status.textContent, kernel.left], [stood, ["https://accounts.example/account/sign#cmVxdWVzdA"]]);
});

test("an application that loads and says nothing is loaded again, and one that spoke is left alone", async () => {
  const kernel = await document_();
  kernel.home.greet();
  // The home is there all the while.
  const passes = (ms: number) => (kernel.clock.advance(ms), kernel.home.say({ t: "ping" }));
  const [first] = kernel.stage.elements;
  // While it is still on its way, however long that is, it is waited for.
  passes(4_000);
  assert.equal(kernel.stage.elements[0], first);
  first?.dispatch("load");
  passes(3_000);
  assert.notEqual(kernel.stage.elements[0], first);
  assert.deepEqual([kernel.frames(), kernel.status.textContent], [[["iframe", "/_app/app1/index.html"]], "This CYFR is busy. Trying again…"]);
  // The next is given longer.
  const [second] = kernel.stage.elements;
  const app = application(kernel);
  passes(3_000);
  assert.equal(kernel.stage.elements[0], second);
  app.send({ t: "sub", id: 1, stream: "thread.events", args: { thread: THREAD }, credit: 1 });
  await until(() => kernel.status.textContent === "");
  passes(3_000);
  assert.equal(kernel.stage.elements[0], second);
  kernel.end();
});

test("a link whose word is none opens nothing, and the page is as it ever is", async () => {
  const [setup, invite] = links.map(({ word }) => word) as [string, string];
  const none = {
    "/setup": ["", setup.slice(1), `${setup}a`, setup.toUpperCase(), `${setup.slice(1)}g`, invite, "<b>".padEnd(64, "a")],
    "/invite": ["", invite.slice(1), `${invite}A`, `${invite.slice(1)}=`, `${invite.slice(1)}+`, setup],
    "/": [setup, invite],
    "/login": [setup, invite],
  };
  for (const [page, words] of Object.entries(none)) {
    for (const fragment of words) {
      const link = page in { "/setup": 0, "/invite": 0 };
      const store = new FakeStore();
      store.setItem("cyfr.waiting", "{}");
      const kernel = await document_({ store, page, fragment });
      assert.deepEqual([kernel.posts, kernel.left, kernel.home.sockets.length, [...store.held.keys()]], [[], [], 1, ["cyfr.waiting"]], page + fragment);
      if (link) assert.equal(kernel.address(), page);
      // With no session it stands at sign-in, and says why the link did nothing.
      kernel.home.last.heard.open();
      kernel.home.say({ t: "revoke", reason: "no_session" });
      assert.deepEqual([kernel.status.textContent, kernel.signIn.hidden, kernel.signIn.textContent], [link ? "This link doesn’t work." : "Sign in to open this CYFR.", false, "Sign in"], page + fragment);
      kernel.signIn.click();
      await settle();
      assert.deepEqual(kernel.posts.map(([path]) => path), ["/auth/sign-in"]);

      // With one it opens, and says so once.
      const open = await document_({ page, fragment });
      open.home.greet();
      // A link's page with no word in it is one whose link was used: somebody who is in is told nothing of it.
      assert.deepEqual([open.status.textContent, open.signIn.hidden, open.frames().length], [link && fragment ? "This link doesn’t work." : "", true, 1]);
      open.home.last.heard.close();
      open.clock.advance(250);
      open.home.greet();
      assert.equal(open.status.textContent, "");
      open.end();
    }
  }
});

test("a home that names no accounts has nothing to press, whatever link opens it", async () => {
  for (const { page, word } of links) {
    const kernel = await document_({ page, fragment: word, pages: "" });
    assert.deepEqual([kernel.signIn.hidden, kernel.status.textContent, kernel.posts], [true, "This CYFR has no account service to sign in with.", []]);
  }
});

test("what another service answers is handed to the home once, and is in no address, store or frame", async () => {
  const { callback_path: page, pages, scheme, path } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/oauth_return.json", import.meta.url), "utf8"));
  const { query, posts } = pages.find((asked: Json) => asked.posts && asked.query.includes("%2F"));
  // A hand-off this tab never came back from is not taken for this return, whatever fragment a service adds.
  const store = new FakeStore();
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "sign_in" }));
  const kernel = await document_({ store, page, query, fragment: "_=_" });
  assert.deepEqual(kernel.posts, [[page, JSON.stringify(posts), {}]]);
  // The address was the home's own before anything was posted.
  assert.deepEqual([kernel.shown, kernel.address(), kernel.home.sockets.length], [[["/", []]], "/", 1]);
  kernel.home.greet();
  const app = application(kernel);
  await until(() => app.messages[0]?.t === "home");
  assert.deepEqual([kernel.status.textContent, kernel.frames()], ["", [["iframe", "/_app/app1/index.html"]]]);
  const everywhere = JSON.stringify([[...store.held], kernel.home.sockets.map(({ texts }) => texts), app.messages, kernel.fetched()]);
  for (const word of [posts.state, posts.code, encodeURIComponent(posts.code)]) assert.equal(everywhere.includes(word), false, word);
  kernel.end();

  for (const asked of pages) {
    const back = await document_({ page, query: asked.query });
    assert.equal(back.address(), "/", asked.why);
    if (asked.link) {
      // The app asked. The page offers the one way back to it, and asks the home nothing.
      const [link, ...more] = back.stage.elements.filter(({ textContent }) => textContent !== "");
      assert.deepEqual([link?.tagName, link?.getAttribute("href"), link?.textContent, more], ["a", asked.link, "Return to the CYFR app", []], asked.why);
      assert.ok(asked.link.startsWith(`${scheme}:${path}?`));
      assert.deepEqual([back.posts, back.home.sockets, back.signIn.hidden, back.own.hidden], [[], [], true, true], asked.why);
      continue;
    }
    assert.deepEqual(back.posts, asked.posts ? [[page, JSON.stringify(asked.posts), {}]] : [], asked.why);
    back.home.greet();
    assert.deepEqual([back.status.textContent, back.frames().length], [asked.posts ? "" : "That account wasn’t connected.", 1], asked.why);
    back.end();
  }

  // One that the home refuses is not posted again, and it says so.
  const failed = await document_({ page, query, refuses: true });
  assert.deepEqual([failed.posts.length, failed.address(), failed.home.sockets.length], [1, "/", 1]);
  failed.home.greet();
  assert.deepEqual([failed.status.textContent, failed.frames().length], ["That account wasn’t connected.", 1]);
  failed.end();

  // Where its answer is lost, is somebody else's, or says that it does not know, the account may be there.
  for (const lost of [{ unreached: true }, { refuses: {} }, { refuses: { reason: "bad_gateway" } }, { refuses: { class: "uncertain", reason: "commit_uncertain" } }]) {
    const unsure = await document_({ page, query, ...lost });
    unsure.home.greet();
    assert.deepEqual([unsure.posts.length, unsure.status.textContent], [1, "That account wasn’t confirmed. Look under Settings → Credentials before you try again."], JSON.stringify(lost));
    unsure.end();
  }
});

test("another session's ready drops all that the last one showed, and shows what is the new one's", async () => {
  const store = new FakeStore();
  const kernel = await document_({ store });
  kernel.home.greet("app1");
  const app = application(kernel);
  app.send({ t: "host", id: 2, act: "share_form" });
  await until(() => kernel.home.sent.some(({ op }) => op === "shared_thread.list"));
  await opensShare(kernel.home);
  app.send({ t: "op", id: 3, op: "message.send", args: { body: "hi" }, idem: "k1" });
  await settle();
  store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { op: "vault.put", args: VAULT_PUT, idem: "k1", session_id: SESSION } }));
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  assert.deepEqual([kernel.frames().length, kernel.form.open, kernel.system.open], [1, true, true]);

  // The same opening of the home, the same application, and another person's session.
  kernel.home.last.heard.close();
  kernel.clock.advance(250);
  kernel.home.greet("app1", "act_1", OTHER);
  await settle();
  assert.deepEqual([kernel.form.open, kernel.system.open, [...store.held]], [false, false, []]);
  assert.deepEqual([kernel.signIn.hidden, kernel.status.textContent, kernel.frames()], [true, "", [["iframe", "/_app/app1/index.html"]]]);
  // It is a frame of its own, and not the last session's, and the home hears of nothing but the cards and who is signed in now.
  assert.equal(kernel.fetched().filter((page) => page === "/_app/app1/index.html").length, 2);
  assert.deepEqual(kernel.home.sent.slice(1).map(({ t, stream, op, cursor }) => [t, stream ?? op, cursor]), [["call", "athanor.get", undefined], ["call", "session.whose", undefined], ["sub", "system.cards", undefined]]);
  const next = application(kernel);
  await until(() => next.messages[0]?.t === "home");
  assert.equal(next.messages[0]?.home.epoch, 2);
  // Its cards are read, and are the only ones there are.
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: { ...line, title: "Another?" } });
  assert.deepEqual([kernel.system.open, kernel.system.querySelectorAll("h2")[0]?.textContent], [true, "Another?"]);
  kernel.end();
  app.close();
});

test("the application opens no form over a card, and what the kernel says over one is put beneath it, its guard begun anew", async () => {
  // Back from signing: the kernel says what became of it, here that it was not done, and a card waits too.
  const store = new FakeStore();
  store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { op: "vault.put", args: VAULT_PUT, idem: "k1", session_id: SESSION } }));
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
  const kernel = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
  kernel.home.greet("app1");
  const app = application(kernel);
  const approve = () => kernel.system.querySelectorAll("button").find((made) => made.textContent === "Allow once")?.click();
  const verdicts = () => kernel.home.sent.filter(({ op, args }) => op === "system.settle" && args.verdict !== "sign").length;
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: { ...line, card: CARD.replace("8798", "8799") } });
  kernel.clock.advance(400);

  // The notice opens after the card, and so over it: the card is shown again on top, and is not answered where the notice was.
  for (const op of ["system.settle", "vault.put"]) {
    await settle();
    assert.equal(calledBy(kernel.home).at(-1)?.op, op);
    const id = calledBy(kernel.home).at(-1)?.id;
    kernel.home.say(op === "vault.put" ? { t: "ret", id, refusal: { class: "conflict", reason: "entry_taken", message: "That name is taken.", stage: "handler" } } : { t: "ret", id, ok: {} });
  }
  await settle();
  assert.deepEqual([kernel.form.querySelectorAll("h2")[0]?.textContent, kernel.system.shows], ["That wasn’t done", 2]);
  approve();
  kernel.clock.advance(399);
  approve();
  assert.equal(verdicts(), 0, "an approving click right after the card was uncovered isn’t taken");

  // While the card waits, the application's forms are refused: nothing the application asks covers it.
  for (const [id, act] of ["secret_form", "pair_form", "share_form"].entries()) app.send({ t: "host", id, act });
  await settle();
  assert.deepEqual(app.replies().filter(({ refusal }) => refusal).map(({ id, refusal }) => [id, refusal.reason]), [[0, "card_open"], [1, "card_open"], [2, "card_open"]]);
  assert.deepEqual([kernel.form.querySelectorAll("h2")[0]?.textContent, kernel.form.shows], ["That wasn’t done", 1]);
  kernel.clock.advance(1);
  approve();
  assert.equal(verdicts(), 1);
  kernel.end();
});

test("what is typed while the kernel asks is typed to the kernel: an application that has the focus then is taken down until its person is done", async () => {
  const kernel = await document_();
  kernel.home.greet("app1");
  application(kernel);
  const page = globalThis.document as unknown as FakeDocument;
  const frame = () => kernel.stage.elements[0] as FakeElement;
  // Its person works in the application: its frame has the focus, and keeps it.
  page.activeElement = frame();
  kernel.clock.advance(50);
  assert.equal(kernel.frames().length, 1);

  // A card comes and takes the focus for its safe answer. A script of the application takes it back.
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  const deny = kernel.system.querySelectorAll("button")[0] as FakeElement;
  assert.equal(page.activeElement, deny);
  kernel.system.dispatch("focusin", { target: deny });
  kernel.clock.advance(50);
  assert.equal(kernel.frames().length, 1);
  page.activeElement = frame();
  kernel.clock.advance(50);
  const said = () => kernel.system.all.find((made) => made.getAttribute("class") === "notice") as FakeElement;
  assert.deepEqual(
    [kernel.frames(), said().textContent, said().hidden, page.activeElement === deny, kernel.system.open],
    [[], "The page behind this took the keyboard, so it was closed. It opens again when you’re done here.", false, true, true],
  );

  // The card is answered as ever, and the application is loaded anew.
  kernel.clock.advance(GUARD_MS);
  deny.click();
  await settle();
  const settled = kernel.home.sent.at(-1) as Json;
  assert.deepEqual([settled.op, settled.args.verdict], ["system.settle", "deny"]);
  kernel.home.say({ t: "ret", id: settled.id, ok: {} });
  await settle();
  assert.deepEqual([kernel.frames().length, kernel.status.textContent, kernel.system.open], [1, "", false]);
  kernel.end();
});

test("that the application took the keyboard is said for the dialog it took it under, and no longer: not in another session, nor after an application that never spoke was given up", async () => {
  const TAKEN = "The page behind this took the keyboard, so it was closed. It opens again when you’re done here.";
  /** A card comes over an application that has the focus and keeps it, which is taken down for it. Says what both dialogs say of that. */
  const taken = async (speaks: boolean) => {
    const kernel = await document_();
    kernel.home.greet("app1");
    if (speaks) application(kernel);
    else kernel.stage.elements[0]?.dispatch("load");
    const page = globalThis.document as unknown as FakeDocument;
    kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
    const deny = kernel.system.querySelectorAll("button").find((made) => made.textContent === "Deny") as FakeElement;
    kernel.system.dispatch("focusin", { target: deny });
    page.activeElement = kernel.stage.elements[0];
    kernel.clock.advance(50);
    const said = () => [kernel.system.all, ...(kernel.form.open ? [kernel.form.all] : [])].flat().filter((made) => made.getAttribute("class") === "notice").map((made) => [made.textContent, made.hidden]);
    assert.deepEqual([kernel.frames(), said()], [[], [[TAKEN, false]]]);
    return { kernel, deny, said };
  };

  // The session ends while it is said. The next one's card says nothing of an application of the last.
  const ended = await taken(true);
  ended.kernel.home.last.heard.close();
  ended.kernel.clock.advance(250);
  ended.kernel.home.greet("app1", "act_1", OTHER);
  application(ended.kernel);
  ended.kernel.home.say({ t: "ev", id: ended.kernel.reading("system.cards"), seq: 1, data: line });
  assert.deepEqual([ended.kernel.system.open, ended.kernel.frames().length, ended.said()], [true, 1, [["", true]]]);
  ended.kernel.end();

  // An application that loaded and never spoke is given up while the card stands. It is said until the card is answered, and not under the next.
  const silent = await taken(false);
  silent.kernel.clock.advance(3_000);
  assert.deepEqual(silent.said(), [[TAKEN, false]]);
  silent.kernel.clock.advance(GUARD_MS);
  silent.deny.click();
  await settle();
  silent.kernel.home.say({ t: "ret", id: silent.kernel.home.sent.at(-1)?.id, ok: {} });
  silent.kernel.home.say({ t: "ev", id: silent.kernel.reading("system.cards"), seq: 2, data: { ...line, state: "settled", verdict: "deny" } });
  await settle();
  silent.kernel.home.say({ t: "ev", id: silent.kernel.reading("system.cards"), seq: 3, data: { ...line, card: line.card.replace(/.$/, "7") } });
  assert.deepEqual([silent.kernel.system.open, silent.said()], [true, [["", true]]]);
  silent.kernel.end();
});

test("what the bar asks says that it waits while the kernel does not know who is signed in, and no longer once it does", async () => {
  const kernel = await document_();
  kernel.home.who = undefined;
  kernel.home.account = undefined;
  const asks = () => kernel.home.sent.filter(({ op }) => op === "athanor.get");
  kernel.home.greet("app1");
  const app = application(kernel);
  app.send({ t: "host", id: 5, act: "copy", arg: "Example clipboard text" });
  const bar = kernel.header.querySelectorAll("aside")[0] as FakeElement;
  await until(() => !bar.hidden);
  const question = () => bar.querySelectorAll("p")[0]?.textContent ?? "";
  const copy = () => bar.querySelectorAll("button").at(-1)?.click();
  kernel.home.say({ t: "ret", id: asks().at(-1)?.id, refusal: { class: "unavailable", reason: "busy", message: "Not now.", stage: "handler" } });
  await settle();
  kernel.clock.now += GUARD_MS;
  copy();
  await settle();
  assert.deepEqual([kernel.copied, question().endsWith(" This waits until this CYFR says who is signed in.")], [[], true]);
  // It is asked again in a while. Once the home says who it is, the bar says so no more and its yes is taken.
  kernel.home.account = SAM_ACCOUNT;
  kernel.clock.advance(2_000);
  kernel.home.say({ t: "ret", id: asks().at(-1)?.id, ok: { athanor: SAM } });
  await settle();
  assert.equal(question().includes("This waits"), false);
  kernel.clock.now += GUARD_MS;
  copy();
  await until(() => app.replies().some(({ id }) => id === 5));
  assert.deepEqual(kernel.copied, ["Example clipboard text"]);
  kernel.end();
});

test("while a dialog of the kernel's is open something of it has the focus: where the control that had it is disabled, taken away or drawn anew the dialog has it in that step, and a window that has the focus for a moment then takes no application down", async () => {
  const kernel = await document_();
  kernel.home.greet("app1");
  application(kernel);
  const page = globalThis.document as unknown as FakeDocument;
  const channel = { channel: "std_01a09fee-045b-770b-b745-a62792bb8798", platform: "discord", state: "active", allow_once: false, chat: "general" };
  const READS: Record<string, Json> = {
    "pairing.expected": { nobody: {} },
    "session.list": { listed: { more: false, devices: [], sessions: [] } },
    "settings.ways": { ways: { app: false } },
    "vault.list": { entries: { entries: [], more: false } },
    "channel.list": { channels: { channels: [channel], more: false } },
    "schedule.list": { schedules: { schedules: [] } },
    "feed.list": { feeds: { feeds: [] } },
    "webhook.list": { webhooks: { webhooks: [] } },
    "system.answers": { answers: { answers: [], more: false } },
  };
  let read = kernel.home.sent.length;
  /** Answers what the Security page reads, and resolves to what else was called since. */
  const reads = async () => {
    await settle();
    const rest: Json[] = [];
    // An answer makes room for the next call, which is sent within it.
    for (; read < kernel.home.sent.length; read++) {
      const call = kernel.home.sent[read] as Json;
      if (call.t === "call" && READS[call.op]) kernel.home.say({ t: "ret", id: call.id, ok: READS[call.op] });
      else if (call.t === "call" && !WHO.has(call.op)) rest.push(call);
    }
    await settle();
    return rest;
  };
  const key = (label: string) => kernel.form.querySelectorAll("button").find((made) => made.textContent === label) as FakeElement;
  /** Its person has the focus on `on`, as the page hears of it. */
  const focuses = (on: FakeElement) => {
    page.activeElement = on;
    kernel.form.dispatch("focusin", { target: on });
  };
  /** What a browser does with the focus at its next frame: a control that is disabled or gone has it no more, and the page has it. */
  const fixes = () => {
    const at = page.activeElement;
    if (at && at !== page.body && (at.disabled || !page.body.contains(at))) page.activeElement = page.body;
  };
  /** Another window has the focus for a moment, and gives it back before the kernel looks again. */
  const flickers = () => {
    fixes();
    page.focused = false;
    page.tell("blur");
    page.focused = true;
    kernel.clock.advance(0);
    return [kernel.frames().length, kernel.form.all.find((made) => made.getAttribute("class") === "notice")?.hidden, page.activeElement === kernel.form];
  };
  const STAYS = [1, true, true];
  kernel.header.querySelectorAll("button").find((made) => made.textContent === "Security")?.click();
  while (!kernel.form.open) await reads();
  assert.equal(kernel.frames().length, 1);

  // Pause is disabled while it is asked for.
  focuses(key("Pause"));
  kernel.clock.advance(GUARD_MS);
  key("Pause").click();
  const [paused] = await reads();
  assert.deepEqual([paused?.op, key("Pause").disabled, ...flickers()], ["channel.update", true, ...STAYS]);
  // Refused, it can be pressed again, and has the focus again.
  kernel.home.say({ t: "ret", id: paused?.id, refusal: { class: "busy", reason: "busy", message: "Not now.", stage: "handler" } });
  await settle();
  assert.deepEqual([key("Pause").disabled, page.activeElement === key("Pause")], [false, true]);

  // Its row is drawn anew once it is done and read, and another of its keys, which had the focus by then, goes with that.
  kernel.clock.advance(GUARD_MS);
  key("Pause").click();
  const [again] = await reads();
  focuses(key("Let it allow cards once"));
  Object.assign(channel, { state: "suspended", reason: "paused", allow_once: true });
  kernel.home.say({ t: "ret", id: again?.id, ok: { done: {} } });
  await reads();
  assert.deepEqual([key("Pause"), ...flickers()], [undefined, ...STAYS]);

  // Continue is disabled while an invitation is asked for, with the field beside it.
  kernel.clock.advance(GUARD_MS);
  key("Invite someone").click();
  await until(() => kernel.form.querySelectorAll("h2")[0]?.textContent === "Invite someone");
  (kernel.form.querySelectorAll("input")[0] as FakeElement).value = "Robin";
  focuses(key("Continue"));
  kernel.clock.advance(GUARD_MS);
  const proceed = key("Continue");
  send(kernel.form);
  const [invites] = await reads();
  assert.deepEqual([invites?.op, proceed.disabled, ...flickers()], ["invitation.create", true, ...STAYS]);
  kernel.home.say({ t: "ret", id: invites?.id, refusal: { class: "busy", reason: "busy", message: "Not now.", stage: "handler" } });
  await settle();
  assert.deepEqual([proceed.disabled, page.activeElement === proceed, kernel.frames().length], [false, true, 1]);
  // Whoever went on to Cancel while it was asked for is left there: Enter is for Cancel then, and sends nothing a second time.
  kernel.clock.advance(GUARD_MS);
  send(kernel.form);
  const [once, ...more] = await reads();
  focuses(key("Cancel"));
  kernel.home.say({ t: "ret", id: once?.id, refusal: { class: "busy", reason: "busy", message: "Not now.", stage: "handler" } });
  await settle();
  assert.deepEqual([once?.op, more, proceed.disabled, page.activeElement === key("Cancel")], ["invitation.create", [], false, true]);
  // A frame that takes the focus is taken down as ever.
  page.activeElement = page.body;
  page.tell("blur");
  assert.deepEqual(kernel.frames(), []);
  key("Cancel").click();
  assert.deepEqual([kernel.form.querySelectorAll("h2")[0]?.textContent === "Invite someone", await reads()], [false, []]);
  kernel.end();

  // A row of a form that is taken away had the key that was pressed.
  const next = await document_();
  next.home.greet();
  application(next).send({ t: "host", id: 1, act: "secret_form" });
  await until(() => hasSaid(next));
  const kind = next.form.querySelectorAll("select")[0] as FakeElement;
  kind.value = "bundle";
  kind.dispatch("change");
  const of = (label: string) => next.form.querySelectorAll("button").find((made) => made.textContent === label) as FakeElement;
  next.clock.advance(GUARD_MS);
  of("Add another").click();
  const away = of("Remove");
  const other = globalThis.document as unknown as FakeDocument;
  other.activeElement = away;
  next.form.dispatch("focusin", { target: away });
  away.click();
  await settle();
  assert.deepEqual([of("Remove"), other.activeElement === next.form], [undefined, true]);
  next.end();
});

test("an application that takes the focus under a card and gives it back at once is taken down as it takes it, and another window taking the focus takes nothing down", async () => {
  const kernel = await document_();
  kernel.home.greet("app1");
  application(kernel);
  const page = globalThis.document as unknown as FakeDocument;
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  const deny = kernel.system.querySelectorAll("button")[0] as FakeElement;
  kernel.system.dispatch("focusin", { target: deny });
  // Another window has the focus: the page lost it, and so did its window.
  page.focused = false;
  page.tell("blur");
  kernel.clock.advance(0);
  page.focused = true;
  assert.equal(kernel.frames().length, 1);
  // Another window has it for a moment only, and the page's window has it back before anything looks again. What had the focus in the card has it still, so nothing of the page took it.
  page.focused = false;
  page.tell("blur");
  page.focused = true;
  kernel.clock.advance(0);
  kernel.clock.advance(50);
  assert.deepEqual([kernel.frames().length, kernel.system.all.find((made) => made.getAttribute("class") === "notice")?.hidden, page.activeElement === deny], [1, true, true]);
  // Nothing of the card has the focus, as where its person pressed beside its answers. Another window for a moment reads the same then as a frame that took the focus and gave it back, so only what the page hears with the event counts: the application stays.
  page.activeElement = page.body;
  kernel.clock.advance(50);
  page.focused = false;
  page.tell("blur");
  page.focused = true;
  kernel.clock.advance(0);
  kernel.clock.advance(50);
  assert.deepEqual([kernel.frames().length, kernel.system.all.find((made) => made.getAttribute("class") === "notice")?.hidden], [1, true]);
  page.activeElement = deny;
  kernel.system.dispatch("focusin", { target: deny });
  // A script of the application takes the focus and hands it to the page's body before anything could look.
  page.activeElement = page.body;
  page.tell("blur");
  assert.deepEqual(kernel.frames(), [], "it is down as the page hears of it");
  kernel.clock.advance(0);
  assert.equal(page.activeElement, deny);
  // With nothing asked, the application takes the focus as it likes.
  kernel.clock.advance(GUARD_MS);
  deny.click();
  await settle();
  kernel.home.say({ t: "ret", id: kernel.home.sent.at(-1)?.id, ok: {} });
  await until(() => kernel.frames().length === 1);
  page.tell("blur");
  kernel.clock.advance(50);
  assert.equal(kernel.frames().length, 1);
  kernel.end();
});

test("an application that is given the focus as a card closes stays while the next one opens, and one that takes it just then is taken down", async () => {
  /** A card is closed by Escape and, as the browser has given the focus back to the application, asked again in that same moment. */
  const between = async () => {
    const kernel = await document_();
    kernel.home.greet("app1");
    application(kernel);
    const page = globalThis.document as unknown as FakeDocument;
    kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
    const deny = () => kernel.system.querySelectorAll("button").find((made) => made.textContent === "Deny") as FakeElement;
    kernel.system.close();
    page.activeElement = kernel.stage.elements[0];
    page.tell("blur");
    await settle();
    assert.deepEqual([kernel.system.open, kernel.system.shows, page.activeElement === deny()], [true, 2, true]);
    kernel.system.dispatch("focusin", { target: deny() });
    return { kernel, page, deny };
  };
  const notice = (kernel: { system: FakeElement }) => kernel.system.all.find((made) => made.getAttribute("class") === "notice")?.hidden;

  const given = await between();
  given.kernel.clock.advance(50);
  assert.deepEqual([given.kernel.frames().length, notice(given.kernel), given.page.activeElement === given.deny()], [1, true, true]);
  // It is watched as before: what it takes itself from here on is the end of it.
  given.page.activeElement = given.page.body;
  given.page.tell("blur");
  assert.deepEqual([given.kernel.frames(), notice(given.kernel)], [[], false]);
  given.kernel.end();

  // A script of the application takes the focus in the moment the card is there again, before anything was looked at.
  const taken = await between();
  taken.page.activeElement = taken.page.body;
  taken.page.tell("blur");
  assert.deepEqual([taken.kernel.frames(), notice(taken.kernel)], [[], false], "it is down as the page hears of it");
  taken.kernel.clock.advance(0);
  assert.equal(taken.page.activeElement, taken.deny());
  taken.kernel.end();

  // One that had it before and never let go of it tells nothing, and is seen by looking.
  const kept = await between();
  kept.page.activeElement = kept.kernel.stage.elements[0];
  kept.kernel.clock.advance(50);
  assert.deepEqual([kept.kernel.frames(), notice(kept.kernel), kept.page.activeElement === kept.deny()], [[], false, true]);
  kept.kernel.end();
});

test("a browser that says only a moment later that its window kept the focus is asked once more, and the application is down by then", async () => {
  const kernel = await document_();
  kernel.home.greet("app1");
  application(kernel);
  const page = globalThis.document as unknown as FakeDocument;
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  const deny = kernel.system.querySelectorAll("button")[0] as FakeElement;
  kernel.system.dispatch("focusin", { target: deny });
  // As the page hears that it lost the focus, its browser says its window lost it too: nothing is taken down for that.
  page.focused = false;
  page.activeElement = page.body;
  page.tell("blur");
  assert.equal(kernel.frames().length, 1);
  // A moment later it says the window has it: it was the application that took it.
  page.focused = true;
  kernel.clock.advance(0);
  assert.deepEqual([kernel.frames(), page.activeElement === deny], [[], true]);
  kernel.end();
});

test("a revoke with a card open and a newer application waiting never makes a frame, at any point", async () => {
  const kernel = await document_();
  kernel.home.greet("app1");
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  // A newer bundle is named while the card is open: it waits for the card to close.
  kernel.home.last.heard.close();
  kernel.clock.advance(250);
  kernel.home.greet("app2");
  assert.deepEqual(kernel.fetched(), ["/_app/app1/index.html"]);
  assert.equal(kernel.system.open, true);

  // The revoke ends the card stream, which closes the card, which is when the waiting bundle would load.
  kernel.home.say({ t: "revoke", reason: "signed_out" });
  await settle();
  kernel.clock.advance(60_000);
  await settle();
  assert.deepEqual(kernel.fetched(), ["/_app/app1/index.html"]);
  assert.deepEqual([kernel.frames(), kernel.system.open, kernel.form.open, kernel.signIn.hidden], [[], false, false, false]);
});

test("a revoke while a signed card is being settled opens nothing over sign-in afterwards", async () => {
  const store = new FakeStore();
  store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { op: "channel.pair", args: { platform: "telegram", bot: "e" }, idem: "k1", session_id: SESSION } }));
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
  const kernel = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
  kernel.home.greet();
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  await settle();
  assert.equal(calledBy(kernel.home).at(-1)?.op, "system.settle");
  const shows = [kernel.form.shows, kernel.system.shows];

  // The settlement is cut off by the revoke: its end is the last session's, and says nothing in this one.
  kernel.home.say({ t: "revoke", reason: "signed_out" });
  await settle();
  await settle();
  assert.deepEqual([kernel.form.shows, kernel.system.shows], shows);
  assert.deepEqual([kernel.form.open, kernel.system.open, kernel.frames(), kernel.signIn.hidden], [false, false, [], false]);
  // What the tab kept for its person is not kept for whoever signs in next: only that somebody was signed out.
  assert.deepEqual([...store.held], [["cyfr.out", "ended"]]);
  assert.equal(kernel.status.textContent, "Sign in to open this CYFR.");
});

test("the tab's title says that something is unread, and not what, for as long as the application that said so is there", async () => {
  const kernel = await document_();
  kernel.home.greet();
  const app = application(kernel);
  app.send({ t: "unread", unread: true });
  await until(() => document.title === "• CYFR");
  app.send({ t: "unread", unread: false });
  await until(() => document.title === "CYFR");
  app.send({ t: "unread", unread: true });
  await until(() => document.title === "• CYFR");
  kernel.home.say({ t: "revoke", reason: "session" });
  assert.deepEqual([kernel.frames(), document.title], [[], "CYFR"]);
});

test("the application is taken down before the form for a secret is drawn, and is loaded anew afterwards on the page its person was on", async () => {
  for (const state of ["done", "closed", "signing"]) {
    const kernel = await document_();
    kernel.home.greet();
    const app = application(kernel);
    // In a thread that is one's page it is that thread.
    const place = state === "closed" ? { page: "thread", thread: "thr_01a09fee-045b-770b-b745-a62792bb8798" } : { page: "settings.shares" };
    app.send({ t: "page", ...place });
    app.send({ t: "host", id: 1, act: "secret_form" });
    await until(() => hasSaid(kernel));
    assert.equal(kernel.form.querySelectorAll("h2")[0]?.textContent, "Add a credential");
    // With no page of the application's there is nobody to listen, however busy the kernel is.
    assert.deepEqual([kernel.frames(), kernel.fetched().length], [[], 1]);
    const [name, secret, hosts] = kernel.form.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement];
    [name.value, secret.value, hosts.value] = ["weather-api", "not-a-real-key", "wttr.in"];
    if (state === "closed") kernel.form.querySelectorAll("button")[0]?.click();
    else {
      const key = await crypto.subtle.generateKey(curve, true, ["deriveBits"]);
      const public_key = toBase64Url(new Uint8Array(await crypto.subtle.exportKey("raw", key.publicKey)));
      kernel.clock.advance(GUARD_MS);
      send(kernel.form);
      const intake = await called(kernel, "vault.intake");
      kernel.home.say({ t: "ret", id: intake.id, ok: { intake: { home: "h", athanor: "a", kid: "k1", public_key } } });
      const put = await called(kernel, "vault.put");
      kernel.home.say({ t: "ret", id: put.id, ...(state === "done" ? { ok: { stored: { entry: "e", revision: 1 } } } : { refusal: signs }) });
    }
    // The form is over: the application is loaded anew, and told the page its person was on in its first word alone.
    await until(() => !kernel.form.open && kernel.frames().length === 1);
    assert.deepEqual([kernel.fetched().length, secret.value, kernel.store.getItem("cyfr.page")], [2, "", JSON.stringify(place)]);
    const anew = application(kernel);
    await until(() => anew.messages.length >= 2);
    assert.deepEqual(anew.messages.map(({ t, page, thread }) => [t, page, thread]), [["home", place.page, place.thread], ["sys_state", undefined, undefined]]);
    kernel.end();
  }
});

async function called(kernel: Awaited<ReturnType<typeof document_>>, op: string, nth = 1) {
  const calls = () => kernel.home.sent.filter((frame) => frame.op === op);
  await until(() => calls().length === nth);
  return calls().at(-1) as Json;
}

/** An application's call and the card its answer may ask for. */
async function asked(before: (kernel: Awaited<ReturnType<typeof document_>>) => void = () => {}) {
  const kernel = await document_();
  kernel.home.greet();
  const app = application(kernel);
  before(kernel);
  const op = "message.send";
  app.send({ t: "op", id: 1, op, args: { thread: THREAD, body: "Hello" }, idem: "k1" });
  const call = (nth = 1) => called(kernel, op, nth);
  const first = await call();
  const card = (more: Json) => kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: { card: CARD, revision: 1, kind: "fresh_confirmation", title: "Send this message", facts: [], verdicts: [], ...more } });
  return { kernel, app, replies: app.replies, first, call, card, ok: { sent: {} } };
}

const signs = { class: "confirmation_required", reason: "sign", message: "Sign for it.", stage: "fresh", card: CARD };
const openCard = { state: "open", verdicts: ["cancel", "sign"], signing: "eyJhIjoxfQ" };
const signedCard = { state: "settled", verdict: "sign", revision: 2 };
const ret = (outcome: Json) => ({ t: "ret", id: 1, ...outcome });

test("the application receives the answer to its call only after its card is signed and the call repeated", async () => {
  const { kernel, replies, first, call, card, ok } = await asked();
  kernel.home.say({ t: "ret", id: first.id, refusal: signs });
  card(openCard);
  await settle();
  assert.deepEqual([kernel.system.open, replies()], [true, []]);
  card(signedCard);
  const again = await call(2);
  assert.deepEqual([again.args, again.idem, again.confirmation], [first.args, first.idem, CARD]);
  card(signedCard);
  await settle();
  assert.equal(kernel.home.sent.filter(({ op }) => op === "message.send").length, 2);
  assert.deepEqual(replies(), []);
  kernel.home.say({ t: "ret", id: again.id, ok });
  await until(() => replies().length === 1);
  assert.deepEqual(replies(), [ret({ ok })]);
  card(signedCard);
  await settle();
  assert.equal(kernel.home.sent.filter(({ op }) => op === "message.send").length, 2);
  kernel.end();
});

test("the application hears the refusal when its call's card ends without a signature or its retry is refused", async () => {
  const unavailable = { class: "unavailable", reason: "busy", message: "Not now.", stage: "handler" };
  const ways: [string, (at: Awaited<ReturnType<typeof asked>>) => Promise<void> | void][] = [
    ["cancelled here", async ({ kernel }) => {
      kernel.clock.advance(GUARD_MS);
      kernel.system.querySelectorAll("button")[0]?.click();
      kernel.home.say({ t: "ret", id: (await called(kernel, "system.settle")).id, ok: { settled: {} } });
    }],
    ["cancelled elsewhere", ({ card }) => card({ state: "settled", verdict: "cancel", revision: 2 })],
    ["never answered", ({ card }) => card({ state: "expired", revision: 2 })],
    ["withdrawn", ({ card }) => card({ state: "withdrawn", revision: 2 })],
    ["signed but refused", async ({ kernel, card, call }) => {
      card(signedCard);
      kernel.home.say({ t: "ret", id: (await call(2)).id, refusal: unavailable });
    }],
  ];
  for (const [why, way] of ways) {
    const at = await asked();
    at.kernel.home.say({ t: "ret", id: at.first.id, refusal: signs });
    at.card(openCard);
    await settle();
    assert.equal(at.kernel.system.open, true);
    await way(at);
    await until(() => at.replies().length === 1);
    assert.deepEqual(at.replies(), [ret({ refusal: why === "signed but refused" ? unavailable : signs })], why);
    at.kernel.end();
  }
});

test("a call whose card nobody waits for here is not made again when the card is signed", async () => {
  const kernel = await document_();
  kernel.home.greet();
  const app = application(kernel);
  app.send({ t: "host", id: 2, act: "share_form" });
  await until(() => kernel.home.sent.some(({ op }) => op === "shared_thread.list"));
  await opensShare(kernel.home);
  const [what, , who] = kernel.form.querySelectorAll("select") as [FakeElement, FakeElement, FakeElement];
  [what.value, who.value] = [fixtureId("ent", 1), OTHER_PERSON];
  kernel.clock.advance(GUARD_MS);
  send(kernel.form);
  await settle();
  await opensShare(kernel.home);
  const calls = () => kernel.home.sent.filter(({ op }) => op === "share.create");
  await until(() => calls().length === 1);
  kernel.home.say({ t: "ret", id: calls()[0]?.id, refusal: signs });
  await until(() => !kernel.form.open);
  // Only a page that comes back with the card's signature makes it. Made here too, it would be made twice.
  assert.ok(kernel.store.held.get("cyfr.waiting")?.includes(CARD));
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: { card: CARD, revision: 2, kind: "fresh_confirmation", state: "settled", title: "Share this", facts: [], verdicts: [], verdict: "sign" } });
  await settle();
  assert.equal(calls().length, 1);
  assert.equal(kernel.store.held.get("cyfr.waiting"), "{}", "and a card that is over is signed no more: the call kept for it is dropped");
  kernel.end();
});

test("a session ending during a repeated call leaves no waiting card and answers under its old epoch", async () => {
  for (const ending of ["revoked", "changed"]) {
    const { kernel, app, replies, first, call, card } = await asked();
    kernel.home.say({ t: "ret", id: first.id, refusal: signs });
    card(openCard);
    await settle();
    card(signedCard);
    await call(2);
    if (ending === "revoked") kernel.home.say({ t: "revoke", reason: "signed_out" });
    else {
      kernel.home.last.heard.close();
      kernel.clock.advance(250);
      kernel.home.greet("app1", "act_1", OTHER);
    }
    await until(() => replies().length === 1);
    assert.deepEqual([kernel.form.open, kernel.system.open], [false, false], ending);
    assert.equal(kernel.store.held.has("cyfr.waiting"), false, ending);
    const answer = app.messages.find(({ msg }) => msg?.t === "ret");
    assert.deepEqual([answer?.epoch, answer?.msg.refusal.reason], [1, "uncertain"], ending);
    assert.equal(kernel.signIn.hidden, ending === "changed");
    kernel.end();
  }
});

test("a card that ends before the call it was raised for is answered is acted on all the same", async () => {
  for (const verdict of ["sign", "cancel"]) {
    const { kernel, replies, first, call, card, ok } = await asked();
    card(openCard);
    card({ state: "settled", verdict, revision: 2 });
    // Cards of other calls ending in the meantime cannot hide this one.
    for (let nth = 100; nth < 300; nth++) card({ card: `card_01a09fee-045b-770b-b745-a62792bb8${nth}`, state: "expired", revision: 2 });
    assert.deepEqual(replies(), []);
    kernel.home.say({ t: "ret", id: first.id, refusal: signs });
    if (verdict === "sign") {
      const again = await call(2);
      assert.deepEqual([again.idem, again.confirmation], [first.idem, CARD]);
      kernel.home.say({ t: "ret", id: again.id, ok });
    }
    await until(() => replies().length === 1);
    assert.deepEqual(replies(), [ret(verdict === "sign" ? { ok } : { refusal: signs })]);
    assert.equal(kernel.home.sent.filter(({ op }) => op === "message.send").length, verdict === "sign" ? 2 : 1);
    kernel.end();
  }
});

test("losing the card stream ends a wait for a card, and a call already repeated is still answered", async () => {
  for (const making of [false, true]) {
    const { kernel, replies, first, call, card, ok } = await asked();
    kernel.home.say({ t: "ret", id: first.id, refusal: signs });
    card(openCard);
    await settle();
    if (making) {
      card(signedCard);
      await call(2);
    }
    kernel.home.say({ t: "end", id: kernel.reading("system.cards"), reason: "gap" });
    if (making) {
      await settle();
      assert.deepEqual(replies(), []);
      kernel.home.say({ t: "ret", id: (await call(2)).id, ok });
    }
    await until(() => replies().length === 1);
    assert.deepEqual(replies(), [ret(making ? { ok } : { refusal: signs })]);
    kernel.end();
  }
});

test("a card that may have gone by unheard is not waited for, and one that is only late is", async () => {
  type Asked = Awaited<ReturnType<typeof asked>>;
  const other = "card_01a09fee-045b-770b-b745-a62792bba001";
  const over = (at: Asked, many: number) => {
    for (let nth = 0; nth < many; nth++) at.card({ card: `card_01a09fee-045b-770b-b745-a62792bb9${String(nth).padStart(3, "0")}`, state: "expired", revision: 2 });
  };
  const ends = ({ kernel }: Asked, reason: string) => kernel.home.say({ t: "end", id: kernel.reading("system.cards"), reason });
  const ways: [string, boolean, (at: Asked) => void][] = [
    ["settled in a gap", false, (at) => (at.card(openCard), ends(at, "gap"))],
    ["heard of no more", false, (at) => ends(at, "closed")],
    ["settled in a gap, others heard since", false, (at) => (at.card(openCard), ends(at, "gap"), at.card({ card: other, state: "expired" }))],
    ["not here yet, while many others are over", true, (at) => over(at, 200)],
    ["not here yet", true, () => {}],
    ["open, whatever else was over", true, (at) => (over(at, 60), at.card(openCard), over(at, 64))],
    ["open still after a gap", true, (at) => (at.card(openCard), ends(at, "gap"), at.card(openCard))],
  ];
  for (const [why, waits, way] of ways) {
    const at = await asked();
    way(at);
    at.kernel.home.say({ t: "ret", id: at.first.id, refusal: signs });
    if (waits) {
      await settle();
      assert.deepEqual(at.replies(), [], why);
      at.card(signedCard);
      at.kernel.home.say({ t: "ret", id: (await at.call(2)).id, ok: at.ok });
    }
    await until(() => at.replies().length === 1);
    assert.deepEqual(at.replies(), [ret(waits ? { ok: at.ok } : { refusal: signs })], why);
    at.kernel.end();
  }
});

test("a call made after the card stream ended is answered without waiting for a card", async () => {
  const at = await asked((kernel) => kernel.home.say({ t: "end", id: kernel.reading("system.cards"), reason: "closed" }));
  at.kernel.home.say({ t: "ret", id: at.first.id, refusal: signs });
  await until(() => at.replies().length === 1);
  assert.deepEqual(at.replies(), [ret({ refusal: signs })]);
  at.kernel.end();
});

test("a tab with no room to keep a call to sign for answers the application and stops tracking the cards for it", async (t) => {
  const { kernel, replies, first } = await asked();
  const { setItem } = kernel.store;
  kernel.store.setItem = (key, value) => {
    if (key === "cyfr.waiting") throw new DOMException("The quota has been exceeded.", "QuotaExceededError");
    setItem(key, value);
  };
  kernel.home.say({ t: "ret", id: first.id, refusal: signs });
  await until(() => replies().length === 1);
  assert.deepEqual([replies()[0]?.refusal.reason, replies()[0]?.refusal.message], [
    "not_kept",
    "This browser couldn’t keep what this CYFR asks you to sign. Cancel the card, and try again.",
  ]);
  const other = "card_01a09fee-045b-770b-b745-a62792bb8799";
  const kept = t.mock.method(Map.prototype, "set");
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: { ...line, card: other, state: "expired", verdicts: [] } });
  assert.deepEqual(kept.mock.calls.filter(({ arguments: [key] }) => key === other), []);
  kept.mock.restore();
  kernel.end();
});

test("signing out is asked at the home's own door, and only a session is offered it", async () => {
  const kernel = await document_();
  assert.equal(kernel.own.hidden, true);
  kernel.home.greet();
  assert.equal(kernel.own.hidden, false);
  const button = (label: string) => kernel.own.querySelectorAll("button").find((made) => made.textContent === label) as FakeElement;
  button("Sign out").click();
  await settle();
  assert.deepEqual(kernel.posts, [["/api/v2/call/session.end", JSON.stringify({ session: SESSION }), {}]]);
  // The home says that the session is over, and the page goes by that alone.
  assert.equal(kernel.own.hidden, false);
  kernel.home.say({ t: "revoke", reason: "ended" });
  assert.deepEqual([kernel.own.hidden, kernel.signIn.hidden, kernel.frames()], [true, false, []]);

  const refusing = await document_({ refuses: true });
  refusing.home.greet();
  refusing.own.querySelectorAll("button").find((made) => made.textContent === "Sign out")?.click();
  await settle();
  // It answered, and did not do it: it was reached.
  assert.equal(refusing.status.textContent, "You are still signed in. Try again in a moment.");
  refusing.end();
  const away = await document_({ unreached: true });
  away.home.greet();
  away.own.querySelectorAll("button").find((made) => made.textContent === "Sign out")?.click();
  await settle();
  assert.equal(away.status.textContent, "You are still signed in. This CYFR couldn’t be reached.");
  away.end();
});

test("that the computer isn't its person's is said as what to sign is asked for, by either key, and is still so once they are back", async () => {
  const store = new FakeStore();
  const ticks = (kernel: Awaited<ReturnType<typeof document_>>) => kernel.stage.querySelectorAll("input").filter((made) => made.getAttribute("type") === "checkbox") as unknown as (FakeElement & { checked: boolean })[];
  const first = await document_({ store });
  nobody(first);
  const [tick] = ticks(first);
  assert.ok(tick && !tick.checked);
  tick.checked = true;
  tick.dispatch("change");
  first.signIn.click();
  await settle();
  // What goes to the account's pages is what the home asked to have signed, and says nothing of it.
  assert.deepEqual([first.doors(), first.left], [[{ borrowed: true }], ["https://accounts.example/account/sign#cmVxdWVzdA"]]);
  first.end();
  // Back, and not let in: what was signed goes to the home without it, which knows, and the next try is at the same computer.
  const back = await document_({ store, page: "/login", fragment: "c2lnbmVk", refuses: { class: "unauthenticated", reason: "signature_refused", message: "That didn’t work.", stage: "handler" } });
  nobody(back);
  assert.deepEqual([back.doors(), ticks(back).map(({ checked }) => checked)], [[{ signed: "c2lnbmVk" }], [true]]);
  back.end();
  // Once they are in it was used, for that sign-in alone. Ended by itself, over a reload too, the page is the first page and says no reasons, and whoever signs in next says nothing unless they say it.
  (await document_({ store })).home.greet();
  const there = await document_({ store });
  there.home.greet();
  there.home.say({ t: "revoke", reason: "expired" });
  for (const kernel of [there, await document_({ store })]) {
    if (kernel !== there) nobody(kernel);
    assert.deepEqual((kernel.stage.elements[0] as FakeElement).elements.filter((made) => made.tagName === "h2" || made.tagName === "p").map((made) => made.textContent), ["", "Welcome to this CYFR", "You sign in with your account at accounts.example and come back here."]);
    assert.ok(!ticks(kernel)[0]?.checked);
    kernel.signIn.click();
    await settle();
    assert.deepEqual(kernel.doors(), [{}]);
    kernel.end();
  }
  // An invitation has it too. Whoever sets a CYFR up is not asked.
  for (const { page, door, word } of links) {
    const kernel = await document_({ page, fragment: word });
    const [tick] = ticks(kernel);
    assert.equal(tick !== undefined, page === "/invite", page);
    if (tick) tick.checked = true;
    kernel.signIn.click();
    await settle();
    assert.deepEqual(kernel.posts.map(([path, body]) => [path, JSON.parse(body)]), [[door, tick ? { borrowed: true } : {}]]);
    kernel.end();
  }
});

test("what one person said of the computer counts for nobody after them: it goes as they sign out, and as another's link is opened", async () => {
  const box = (kernel: Awaited<ReturnType<typeof document_>>) => kernel.stage.querySelectorAll("input").find((made) => made.getAttribute("type") === "checkbox") as unknown as FakeElement & { checked: boolean };
  const says = async (store: FakeStore) => {
    const kernel = await document_({ store });
    nobody(kernel);
    box(kernel).checked = true;
    box(kernel).dispatch("change");
    kernel.end();
  };
  const next = async (store: FakeStore, at: { page?: string; fragment?: string } = {}) => {
    const kernel = await document_({ store, ...at });
    if (!at.page) nobody(kernel);
    const checked = Boolean(box(kernel)?.checked);
    kernel.signIn.click();
    await settle();
    kernel.end();
    return [checked, JSON.parse(kernel.posts[0]?.[1] ?? "")];
  };
  // By their own press, and it is not said of how that ended.
  const out = new FakeStore();
  await says(out);
  const leaves = await document_({ store: out });
  leaves.home.greet();
  leaves.own.querySelectorAll("button").find((made) => made.textContent === "Sign out")?.click();
  await settle();
  leaves.home.say({ t: "revoke", reason: "ended" });
  assert.deepEqual([Boolean(box(leaves).checked), out.getItem("cyfr.borrowed")], [false, null]);
  leaves.end();
  assert.deepEqual(await next(out), [false, {}]);
  // Somebody else's invitation, or a setup link, in the tab where the first went away.
  for (const { page, word } of links) {
    const left = new FakeStore();
    await says(left);
    assert.deepEqual(await next(left), [true, { borrowed: true }]);
    assert.deepEqual(await next(left, { page, fragment: word }), [false, {}], page);
    assert.deepEqual(await next(left), [false, {}], page);
  }
  // Nor for whoever is signed out by itself after them.
  const ended = new FakeStore();
  await says(ended);
  const inside = await document_({ store: ended });
  inside.home.greet();
  inside.home.say({ t: "revoke", reason: "expired" });
  assert.deepEqual([Boolean(box(inside).checked), ended.getItem("cyfr.borrowed")], [false, null]);
  inside.end();
});

test("whoever was signed out has the first page under a line that passes and says no reasons: over a reload too, until somebody signs in or is refused", async () => {
  const store = new FakeStore();
  // The line that passes, the title, and what stands under it.
  const says = (kernel: Awaited<ReturnType<typeof document_>>) => {
    const made = (kernel.stage.elements[0] as FakeElement).elements;
    return [made.filter((one) => one.getAttribute("class") === "passing").map((one) => one.textContent), made.filter((one) => one.tagName === "h2" || (one.tagName === "p" && one.getAttribute("class") !== "passing")).map((one) => one.textContent)];
  };
  const page = ["Welcome to this CYFR", "You sign in with your account at accounts.example and come back here."];
  const never = await document_({ store });
  nobody(never);
  assert.deepEqual(says(never), [[], page]);
  never.end();
  // Signed out by itself: the page a stranger has, and the line says it once the page is there. It says it of every tab alike, and goes by itself.
  const first = await document_({ store });
  first.home.greet();
  first.home.say({ t: "revoke", reason: "ended" });
  assert.deepEqual(says(first), [[""], page]);
  first.clock.advance(300);
  assert.deepEqual(says(first), [["You were signed out."], page]);
  // However often the page is drawn meanwhile, it passes once.
  first.home.say({ t: "revoke", reason: "no_session" });
  assert.deepEqual(says(first), [["You were signed out."], page]);
  first.clock.advance(6_000);
  assert.deepEqual(says(first), [[""], page]);
  first.end();
  const loaded = await document_({ store });
  nobody(loaded);
  loaded.clock.advance(300);
  assert.deepEqual(says(loaded), [["You were signed out."], page]);
  loaded.end();
  // By their own press it says that they are.
  const leaves = await document_({ store });
  leaves.home.greet();
  leaves.own.querySelectorAll("button").find((made) => made.textContent === "Sign out")?.click();
  await settle();
  leaves.home.say({ t: "revoke", reason: "ended" });
  leaves.clock.advance(300);
  assert.deepEqual(says(leaves), [["You’re signed out."], page]);
  leaves.end();
  // A link that is opened then says what the link does, and nothing of who was here.
  const link = await document_({ store, page: "/invite", fragment: "K7Q2M" });
  link.clock.advance(300);
  assert.deepEqual(says(link)[0], []);
  link.end();
  // And whoever signs in and is not let in reads that alone.
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "sign_in" }));
  const refused = await document_({ store, page: "/login", fragment: "c2lnbmVk", refuses: { class: "forbidden", reason: "not_admitted", message: "This CYFR doesn’t let this account in." } });
  nobody(refused);
  refused.clock.advance(300);
  assert.deepEqual([refused.status.textContent, says(refused)], ["This CYFR doesn’t let this account in.", [[], page]]);
  refused.end();
});

test("a card that opens over what the bar asks and closes again leaves the bar waiting anew, in the document itself", async () => {
  const kernel = await document_();
  kernel.home.greet();
  const app = application(kernel);
  app.send({ t: "host", id: 5, act: "copy", arg: "Example clipboard text" });
  const bar = kernel.header.querySelectorAll("aside")[0] as FakeElement;
  await until(() => !bar.hidden);
  const copy = () => bar.querySelectorAll("button").at(-1)?.click();
  const card = (state: string) => kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: { ...line, state } });
  card("open");
  kernel.clock.now += 2000;
  card("withdrawn");
  assert.deepEqual([kernel.system.open, bar.hidden], [false, false]);
  copy();
  await settle();
  assert.deepEqual([kernel.copied, bar.hidden], [[], false]);
  kernel.clock.now += 400;
  copy();
  await until(() => app.replies().some(({ id }) => id === 5));
  assert.deepEqual([kernel.copied, bar.hidden], [["Example clipboard text"], true]);
});

test("only what the home itself refused is handed back, also where it was too busy or closing to read it: not what may have been done, what another window did, what another card is asked for, or what the kernel could not keep or read", async (t) => {
  const other = CARD.replace(/.$/, "9");
  const no = { class: "invalid_argument", reason: "not_a_text", message: "Please choose another value.", stage: "handler" };
  for (const kind of ["declined", "busy", "closing", "another surface word", "uncertain", "already used", "replaced", "replaced without space", "unreadable answer"]) {
    await t.test(kind, async () => {
      const kernel = await comesBack({ from: "app1" });
      const seen = application(kernel);
      kernel.home.say({ t: "ret", id: kernel.calls()[0]?.id, ok: {} });
      await settle();
      const repeated = kernel.calls()[1] as Json;
      assert.equal(repeated.confirmation, CARD);
      const reply: Json = { t: "ret", id: repeated.id, refusal: no };
      if (kind === "uncertain") reply.refusal = { ...no, class: "uncertain", reason: "lost" };
      // A home with no place for a call, or one that is closing, says so before it reads it, as the kernel says its own refusals.
      if (kind === "busy") reply.refusal = { class: "rate_limited", reason: "too_many_at_once", message: "Try again in a moment.", stage: "surface" };
      if (kind === "closing") reply.refusal = { class: "unavailable", reason: "home_closing", message: "This CYFR takes nothing new just now.", stage: "surface" };
      if (kind === "another surface word") reply.refusal = { class: "unavailable", reason: "not_kept", message: "Not kept.", stage: "surface" };
      if (kind === "already used") reply.refusal = { ...no, class: "conflict", reason: "confirmation_used" };
      if (kind === "unreadable answer") delete reply.refusal;
      if (kind.startsWith("replaced")) {
        reply.refusal = { ...signs, card: other };
        kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: { ...line, ...openCard, card: other, kind: "fresh_confirmation" } });
        if (kind === "replaced without space") {
          const { setItem } = kernel.store;
          kernel.store.setItem = (key, value) => {
            if (key === "cyfr.waiting" && value.includes(other)) throw new DOMException("The quota has been exceeded.", "QuotaExceededError");
            setItem(key, value);
          };
        }
      }
      kernel.home.say(reply);
      kernel.home.say(reply);
      await settle();
      await settle();
      // It is handed over once the kernel's own word of it is closed, and not before.
      assert.deepEqual(seen.messages.flatMap(({ refused }) => refused ? [refused] : []), [], kind);
      kernel.clock.advance(GUARD_MS);
      kernel.form.querySelectorAll("button").find((made) => made.textContent === "Close")?.click();
      await settle();
      const returned = seen.messages.flatMap(({ refused }) => refused ? [refused] : []);
      t.diagnostic(JSON.stringify({ kind, count: returned.length, says: kernel.said(), open: kernel.system.open }));
      assert.deepEqual(returned, ["declined", "busy", "closing"].includes(kind) ? [{ op: repeated.op, args: repeated.args, why: reply.refusal.message }] : [], kind);
      kernel.end();
    });
  }
});

test("a refusal that comes after another application or another session took the place is handed to nobody", async (t) => {
  for (const [app, session] of [["app1", SESSION], ["app2", SESSION], ["app1", OTHER]] as const) {
    await t.test(app + (session === SESSION ? " same person" : " new session"), async () => {
      const kernel = await comesBack({from: "app1"});
      const previous = application(kernel);
      kernel.home.say({t: "ret", id:kernel.calls()[0]?.id, ok:{}});
      await settle();
      const call = kernel.calls()[1] as Json;
      assert.equal(call.confirmation, CARD);
      kernel.home.last.heard.close();
      kernel.clock.advance(250);
      kernel.home.greet(app, "act_1", session);
      const same = app === "app1" && session === SESSION;
      const result = {t:"ret", id:call.id, refusal:{class:"invalid_argument", reason:"not_a_text", message:"Please correct.",stage:"handler"}};
      kernel.home.say(result);
      kernel.home.say(result);
      await settle();
      await settle();
      kernel.clock.advance(GUARD_MS);
      kernel.form.querySelectorAll("button").find((made) => made.textContent === "Close")?.click();
      await settle();
      // A newer application is loaded once the kernel's word is closed, as over any.
      const current = same ? previous : application(kernel);
      await settle();
      const told = current.messages.filter(m=>m.refused);
      assert.equal(told.length, same ? 1 : 0);
      if(!same) assert.equal(previous.messages.filter(m=>m.refused).length,0);
      kernel.end();
    });
  }
});

test("a card that was set aside stays so when the cards are read anew after a gap in their stream", async () => {
  const kernel = await document_();
  kernel.home.greet();
  const receive = () => kernel.home.say({t:"ev", id:kernel.reading("system.cards"), seq:1, data:line});
  receive();
  kernel.clock.advance(GUARD_MS);
  kernel.system.querySelectorAll("button").find(b=>b.textContent==="Later")!.click();
  const counter = kernel.header.elements.at(-1) as FakeElement;
  assert.deepEqual([kernel.system.open, counter.hidden, counter.textContent], [false,false,"1 card waiting"]);
  const old=kernel.reading("system.cards");
  kernel.home.say({t:"end", id:old, reason:"gap"});
  assert.notEqual(old,kernel.reading("system.cards"));
  receive();
  assert.deepEqual([kernel.system.open, counter.hidden, counter.textContent],[false,false,"1 card waiting"]);
  kernel.end();
});

test("a card that was set aside stays so over a new connection of the same session, to the same run of the home or another", async (t) => {
  for (const activation of ["act_1","act_2"]) await t.test(activation, async () => {
    const kernel=await document_();
    kernel.home.greet();
    const app=application(kernel);
    const event = () => kernel.home.say({t:"ev",id:kernel.reading("system.cards"),seq:1,data:line});
    event();
    kernel.clock.advance(GUARD_MS);
    kernel.system.querySelectorAll("button").find(b=>b.textContent==="Later")!.click();
    const counter=kernel.header.elements.at(-1) as FakeElement;
    assert.deepEqual([kernel.system.open,counter.hidden,counter.textContent],[false,false,"1 card waiting"]);
    kernel.home.last.heard.close();
    kernel.clock.advance(250);
    kernel.home.greet("app1",activation,SESSION);
    if(activation==="act_2")event();
    await until(()=> app.messages.some(m=>m.home?.activation===activation));
    assert.equal(kernel.fetched().length,1);
    assert.deepEqual([kernel.system.open,counter.hidden,counter.textContent],[false,false,"1 card waiting"]);
    kernel.end();
  });
});

test("a call kept since the cards were read survives another card's end, and goes when its own card runs out", async () => {
  const at=await asked();
  at.kernel.home.say({t:"ret",id:at.first.id,refusal:signs});
  await settle();
  const kept=()=>JSON.parse(at.kernel.store.getItem("cyfr.waiting")??"{}");
  assert.equal(kept()[CARD]?.from,"app1");
  at.card({card:CARD.replace(/.$/,"2"),state:"expired",revision:2});
  at.card(openCard);
  await settle();
  assert.equal(kept()[CARD]?.from,"app1");
  // The card is this tab's own to sign or to cancel, and cannot be set aside: its call waits here.
  assert.deepEqual([at.kernel.system.open, at.kernel.system.querySelectorAll("button").map((made) => made.textContent)], [true, ["Cancel", "Sign"]]);
  at.card({state:"expired",revision:2});
  await until(()=>at.replies().length===1);
  assert.deepEqual(kept(),{});
  assert.equal(at.kernel.header.elements.at(-1)?.hidden,true);
  assert.deepEqual(at.replies(),[ret({refusal:signs})]);
  at.kernel.end();
});

test("a refused call is handed to the first frame of its application that speaks: one that loads and says nothing leaves it to the next", async () => {
  const k = await comesBack({ from: "app1" });
  const first = k.stage.elements[0] as FakeElement;
  first.dispatch("load");
  // Model a busy response to the application request. No application was there to receive the port.
  first.posted[0]?.ports[0]?.close();
  k.home.say({ t: "ret", id: k.calls()[0]?.id, ok: {} });
  await settle();
  k.home.say({ t: "ret", id: k.calls()[1]?.id, refusal: { class: "invalid_argument", reason: "wrong", message: "Correct this.", stage: "handler" } });
  await until(() => hasSaid(k));
  k.clock.advance(GUARD_MS);
  k.form.querySelectorAll("button").find(b => b.textContent === "Close")!.click();
  assert.equal(k.form.open, false);
  k.clock.advance(3000);
  k.home.say({ t: "ping" });
  await settle();
  assert.notEqual(k.stage.elements[0], first);
  const loaded = application(k);
  loaded.send({ t: "sub", id: 1, stream: "thread.events", args: { thread: THREAD }, credit: 1 });
  await until(() => loaded.messages.some(m => m.t === "home") && k.status.textContent === "");
  await settle();
  assert.deepEqual(loaded.messages.filter(m => m.t === "home" && m.refused).map(m => m.refused), [{ op: "pairing.remove", args: { device: "key-1" }, why: "Correct this." }]);
  k.end();
});

test("a refused call is handed over once the last of the kernel's dialogs has closed, whichever it was: also a card that came while a silent application was loaded again", async t => {
  for (const withCard of [false, true]) await t.test(withCard ? "new card" : "no card", async () => {
    const call = { op: "program.create", args: { program: "notes", way: "terminal", command: "notes", folder: { scratch: {} } } };
    const k = await comesBack({ from: "app1", title: "Add this program", ...call });
    const first = k.stage.elements[0] as FakeElement;
    first.dispatch("load");
    first.posted[0]?.ports[0]?.close();
    k.home.say({ t: "ret", id: k.calls()[0]?.id, ok: {} });
    await settle();
    assert.deepEqual([k.calls()[1]?.op, k.calls()[1]?.args, k.calls()[1]?.confirmation], [call.op, call.args, CARD]);
    k.home.say({ t: "ret", id: k.calls()[1]?.id, refusal: { class: "invalid_argument", reason: "wrong", message: "Correct this.", stage: "handler" } });
    await until(() => hasSaid(k));
    k.clock.advance(GUARD_MS);
    k.form.querySelectorAll("button").find(b => b.textContent === "Close")!.click();
    await settle();
    if (withCard) k.home.say({ t: "ev", id: k.reading("system.cards"), seq: 1, data: { ...line, card: CARD.replace(/.$/, "2") } });
    k.clock.advance(3000);
    k.home.say({ t: "ping" });
    await settle();
    if (withCard) {
      assert.equal(k.system.open, true);
      k.system.querySelectorAll("button").find(b => b.textContent === "Later")!.click();
      await settle();
    }
    assert.equal(k.system.open, false);
    assert.notEqual(k.stage.elements[0], first);
    const loaded = application(k);
    loaded.send({ t: "sub", id: 1, stream: "thread.events", args: { thread: THREAD }, credit: 1 });
    await until(() => loaded.messages.some(m => m.t === "home") && k.status.textContent === "");
    await settle();
    assert.deepEqual(loaded.messages.filter(m => m.t === "sys_state").at(-1)?.waiting, withCard ? 1 : 0);
    const got = loaded.messages.filter(m => m.refused).map(m => m.refused);
    t.diagnostic(JSON.stringify({ withCard, got, frames: k.fetched() }));
    assert.deepEqual(got, [{ ...call, why: "Correct this." }]);
    k.end();
  });
});

/** What the application is given of what was not sent, in the first word it hears. */
async function givenBack(kernel: Awaited<ReturnType<typeof document_>>) {
  const app = application(kernel);
  await until(() => app.messages.length > 0);
  return app.messages[0]?.draft;
}

test("what was written and not sent is there again after a visit to the account's pages, a reload and an update of the home, in the session it was written in", async () => {
  const store = new FakeStore();
  const words = JSON.stringify([[THREAD, "Half a thought", false]]);
  const first = await document_({ store });
  first.home.greet();
  application(first).send({ t: "draft", draft: words });
  await until(() => store.getItem("cyfr.draft") !== null);
  assert.deepEqual(JSON.parse(store.getItem("cyfr.draft") ?? ""), { session_id: SESSION, draft: words });
  // A lost connection takes nothing of it.
  first.home.last.heard.close();
  first.clock.advance(250);
  first.home.greet();
  assert.notEqual(store.getItem("cyfr.draft"), null);
  // The home comes back as another release, and its page is opened anew.
  first.home.last.heard.close();
  first.clock.advance(500);
  first.home.last.heard.open();
  first.home.say(another);
  assert.deepEqual(first.left, ["/"]);

  const second = await document_({ store });
  second.home.greet();
  assert.equal(await givenBack(second), words);
  // Back from the account's pages, with something signed.
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 1 }));
  const third = await document_({ store, page: "/login", fragment: "c2lnbmVk" });
  third.home.greet();
  assert.equal(await givenBack(third), words);
  third.end();
});

test("what was written and not sent is kept no longer than that: not once it is sent, not after its session, and not for another", async () => {
  const words = JSON.stringify([[THREAD, "Half a thought", false]]);
  const written = async (store: FakeStore) => {
    const kernel = await document_({ store });
    kernel.home.greet();
    const app = application(kernel);
    app.send({ t: "draft", draft: words });
    await until(() => store.getItem("cyfr.draft") !== null);
    return { kernel, app };
  };
  const sent = new FakeStore();
  const { kernel, app } = await written(sent);
  app.send({ t: "draft", draft: "" });
  await until(() => sent.getItem("cyfr.draft") === null);
  kernel.end();
  // The session ends in this tab.
  const ended = new FakeStore();
  (await written(ended)).kernel.home.say({ t: "revoke", reason: "ended" });
  assert.equal(ended.getItem("cyfr.draft"), null);
  // It ended while the tab was at another page: nobody is signed in there now, or somebody else is.
  for (const greets of [(home: FakeHome) => nobody({ home } as Awaited<ReturnType<typeof document_>>), (home: FakeHome) => home.greet("app1", "act_1", OTHER)]) {
    const store = new FakeStore();
    await written(store);
    const next = await document_({ store });
    greets(next.home);
    assert.equal(store.getItem("cyfr.draft"), null);
    if (next.frames().length > 0) assert.equal(await givenBack(next), undefined);
    next.end();
  }
  // The page of a link is of nobody yet, and what was written before stands in its tab no longer.
  for (const { page, word } of links) {
    const store = new FakeStore();
    await written(store);
    const link = await document_({ store, page, fragment: word });
    assert.equal(store.getItem("cyfr.draft"), null, page);
    link.end();
  }
  // Another session takes the place of the one there was, on the page as it stands.
  const store = new FakeStore();
  const { kernel: page } = await written(store);
  page.home.last.heard.close();
  page.clock.advance(250);
  page.home.greet("app1", "act_1", OTHER);
  assert.deepEqual([store.getItem("cyfr.draft"), await givenBack(page)], [null, undefined]);
  page.end();
});

test("a tab with no room for what was written keeps nothing older in its place, and what is typed into a form of the kernel's is in no tab's storage", async () => {
  const store = new FakeStore();
  const kernel = await document_({ store });
  kernel.home.greet();
  const app = application(kernel);
  app.send({ t: "draft", draft: "older" });
  await until(() => store.getItem("cyfr.draft") !== null);
  const { setItem } = store;
  store.setItem = (key, value) => {
    if (key === "cyfr.draft") throw new DOMException("No room.", "QuotaExceededError");
    setItem(key, value);
  };
  // Nothing else that the tab keeps goes with it.
  app.send({ t: "page", page: "files" });
  app.send({ t: "draft", draft: "newer" });
  await until(() => store.getItem("cyfr.draft") === null);
  assert.equal(store.getItem("cyfr.page"), '{"page":"files"}');
  app.send({ t: "host", id: 1, act: "secret_form" });
  await until(() => kernel.form.open);
  for (const field of kernel.form.querySelectorAll("input")) {
    field.value = "not-a-real-key";
    field.dispatch("input");
  }
  assert.equal(JSON.stringify([...store.held.values()]).includes("not-a-real-key"), false);
  // It holds what was typed, which is said before it goes.
  for (let presses = 0; presses < 2; presses++) {
    kernel.form.querySelectorAll("button")[0]?.click();
    kernel.clock.advance(GUARD_MS);
  }
  // The application that is loaded after the form has the newest words all the same.
  await until(() => kernel.frames().length === 1);
  assert.equal(await givenBack(kernel), "newer");
  kernel.end();
});

test("cards whose stream ended are read again while the session goes on, later each time it ends, and soon again once one has stood", async () => {
  const kernel = await document_();
  kernel.home.greet();
  const subs = () => kernel.home.sent.filter(({ t, stream }) => t === "sub" && stream === "system.cards").length;
  const ends = () => kernel.home.say({ t: "end", id: kernel.reading("system.cards"), reason: "ended" });
  /** Time passes with the home there, which says so. */
  const passes = (ms: number) => {
    for (let left = ms; left > 0; left -= 1_000) (kernel.clock.advance(Math.min(left, 1_000)), kernel.home.say({ t: "ping" }));
  };
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  let read = 1;
  for (const wait of [1_000, 5_000, 30_000, 30_000]) {
    ends();
    assert.deepEqual([subs(), kernel.system.open], [read, false]);
    passes(wait - 1);
    assert.equal(subs(), read, `not before ${wait} ms`);
    passes(1);
    assert.equal(subs(), ++read, `after ${wait} ms`);
    // What waits is asked, though its stream had ended before.
    kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
    assert.equal(kernel.system.open, true);
  }
  passes(60_000);
  ends();
  passes(1_000);
  assert.equal(subs(), ++read);
  // With the session over, nothing is read again.
  ends();
  const over = kernel.home.sent.length;
  kernel.home.say({ t: "revoke", reason: "ended" });
  kernel.clock.advance(60_000);
  assert.deepEqual([kernel.home.sockets.length, kernel.home.sent.length], [1, over]);
});

test("what a press does nothing to yet is marked so, by what it waits for, and no longer once it is taken", async () => {
  const kernel = await document_();
  kernel.home.who = undefined;
  kernel.home.greet();
  const says = () => kernel.home.say({ t: "ret", id: kernel.home.sent.findLast(({ op }) => op === "athanor.get")?.id, ok: { athanor: SAM } });
  const held = () => (globalThis.document as unknown as FakeDocument).body.getAttribute("data-held");
  const settled = () => kernel.home.sent.filter(({ op }) => op === "system.settle").length;
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  const keys = () => kernel.system.querySelectorAll("button").filter((made) => made.getAttribute("data-waits") !== "nothing").map((made) => [made.textContent, made.getAttribute("data-waits")]);
  assert.deepEqual([keys(), held()], [[["Deny", "guard"], ["Allow once", "all"], ["Later", "guard"]], "guard all"]);
  // The card has stood: a no is taken. A yes waits until the line says who is signed in, and its guard after that.
  kernel.clock.advance(GUARD_MS);
  assert.equal(held(), "all");
  says();
  await settle();
  assert.equal(held(), "guard all");
  kernel.clock.advance(GUARD_MS - 1);
  assert.equal(held(), "guard all");
  kernel.system.querySelectorAll("button").find((made) => made.textContent === "Allow once")?.click();
  assert.equal(settled(), 0);
  // The mark goes with the kernel's next look, and never before a press is taken.
  kernel.clock.advance(50);
  assert.equal(held(), "");
  // Whatever moves the page holds all back again, and says so in that step.
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 2, data: { ...line, revision: 2 } });
  assert.equal(held(), "guard all");
  // What only takes back what was not sent waits for nothing, and is never marked as waiting: Cancel of a form, and of a question.
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 3, data: { ...line, state: "withdrawn", revision: 3 } });
  const app = application(kernel);
  const cancel = (within: FakeElement) => within.querySelectorAll("button").find((made) => made.textContent === "Cancel")?.getAttribute("data-waits");
  const bar = kernel.header.querySelectorAll("aside")[0] as FakeElement;
  app.send({ t: "host", id: 1, act: "copy", arg: "Example" });
  await until(() => !bar.hidden);
  assert.deepEqual([held(), cancel(bar)], ["guard all", "nothing"]);
  app.send({ t: "cancel", id: 1 });
  app.send({ t: "host", id: 2, act: "secret_form" });
  await until(() => kernel.form.open);
  assert.deepEqual([held(), cancel(kernel.form)], ["guard all", "nothing"]);
  kernel.end();
  // The styles dim what the mark holds back, and nothing else.
  const css = readFileSync(new URL("../src/kernel.css", import.meta.url), "utf8");
  assert.deepEqual([...css.matchAll(/\[data-held~="(\w+)"\] \[data-waits="(\w+)"\]/g)].map(([, holds, waits]) => [holds, waits]), [["guard", "guard"], ["all", "all"]]);
});

test("a frame has the keyboard once its application has spoken and not before: what closes until then leaves it for then, and nobody is taken from where they went meanwhile", async () => {
  const key = (kernel: { header: FakeElement }) => kernel.header.querySelectorAll("button").find((made) => made.textContent === "Security") as FakeElement;
  /** A card comes and is settled elsewhere while the frame is there and its application has said nothing yet. */
  const early = async () => {
    const kernel = await document_();
    kernel.home.greet("app1");
    const page = globalThis.document as unknown as FakeDocument;
    const frame = kernel.stage.elements[0] as FakeElement;
    kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
    assert.equal(kernel.system.open, true);
    kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 2, data: { ...line, state: "settled", verdict: "deny" } });
    await until(() => !kernel.system.open);
    // A browser gives the focus of a dialog that closed back to nothing first, and tells of the close after that.
    page.activeElement = page.body;
    kernel.system.dispatch("close");
    return { kernel, page, frame };
  };
  const left = await early();
  assert.notEqual(left.page.activeElement, left.frame, "a frame that may hold no document of its own yet is given nothing");
  application(left.kernel).send({ t: "sub", id: 1, stream: "thread.events", args: { thread: THREAD }, credit: 2 });
  await until(() => left.page.activeElement === left.frame);
  left.kernel.end();

  // One browser names the dialog that closed as what has the focus for a moment more, and gives it to nothing then: its application speaks in that moment, and has the keyboard all the same.
  const named = await early();
  named.page.activeElement = named.kernel.system;
  application(named.kernel).send({ t: "sub", id: 1, stream: "thread.events", args: { thread: THREAD }, credit: 2 });
  await until(() => named.page.activeElement === named.frame);
  named.kernel.end();

  // Its person went to a key of the kernel's line while it loaded: they are there still.
  const gone = await early();
  const security = key(gone.kernel);
  gone.page.activeElement = security;
  const app = application(gone.kernel);
  app.send({ t: "sub", id: 1, stream: "thread.events", args: { thread: THREAD }, credit: 2 });
  await until(() => gone.kernel.home.sent.some(({ t, stream }) => t === "sub" && stream === "thread.events"));
  assert.equal(gone.page.activeElement, security);
  gone.kernel.end();
});

test("the question in the bar has the keys: Cancel has the focus as it comes, Escape is Cancel, and the application has the focus again however it ends", async () => {
  const kernel = await document_();
  kernel.home.greet();
  const app = application(kernel);
  const page = globalThis.document as unknown as FakeDocument;
  const frame = kernel.stage.elements[0] as FakeElement;
  const bar = kernel.header.querySelectorAll("aside")[0] as FakeElement;
  let id = 0;
  const asks = async () => {
    page.activeElement = frame;
    app.send({ t: "host", id: ++id, act: "copy", arg: "Example" });
    await until(() => !bar.hidden);
    assert.deepEqual([page.activeElement?.textContent, bar.contains(page.activeElement)], ["Cancel", true]);
  };
  const said = async () => {
    await until(() => app.replies().length === id);
    return [app.replies().at(-1)?.ok, bar.hidden, page.activeElement === frame];
  };
  await asks();
  // Escape that is still down from before the question came is not meant for it.
  bar.dispatch("keydown", { key: "Escape", repeat: true });
  assert.equal(bar.hidden, false);
  bar.dispatch("keydown", { key: "Escape", repeat: false });
  assert.deepEqual(await said(), [{ cancelled: {} }, true, true]);
  // The same from its other key, and by a press of either.
  await asks();
  page.activeElement = bar.querySelectorAll("button").at(-1);
  bar.dispatch("keydown", { key: "Escape", repeat: false });
  assert.deepEqual(await said(), [{ cancelled: {} }, true, true]);
  await asks();
  bar.querySelectorAll("button")[0]?.click();
  assert.deepEqual(await said(), [{ cancelled: {} }, true, true]);
  await asks();
  kernel.clock.advance(GUARD_MS);
  bar.querySelectorAll("button").at(-1)?.click();
  assert.deepEqual([await said(), kernel.copied], [[{ copied: {} }, true, true], ["Example"]]);
  // A card that came over the question keeps the focus as the question is taken back.
  app.send({ t: "host", id: ++id, act: "copy", arg: "Example" });
  await until(() => !bar.hidden);
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  app.send({ t: "cancel", id });
  await until(() => bar.hidden);
  assert.equal(kernel.system.contains(page.activeElement), true);
  kernel.end();
});

/** The kernel's own page over a home that answers what it reads, and of what it changes what `READS` has: what is not there it leaves unanswered. */
function keeps(kernel: Awaited<ReturnType<typeof document_>>) {
  const READS: Record<string, Json> = {
    "pairing.expected": { nobody: {} },
    "session.list": { listed: { more: false, devices: [], sessions: [] } },
    "settings.ways": { ways: { app: false } },
    "vault.list": { entries: { entries: [], more: false } },
    "channel.list": { channels: { channels: [{ channel: fixtureId("std", 1), platform: "discord", state: "active", allow_once: false, chat: "general" }], more: false } },
    "schedule.list": { schedules: { schedules: [] } },
    "feed.list": { feeds: { feeds: [] } },
    "webhook.list": { webhooks: { webhooks: [] } },
    "system.answers": { answers: { answers: [], more: false } },
    "channel.update": { done: {} },
    "invitation.create": { invited: { invitation: "i", code: "A".repeat(43), expires_at: Date.now() + 7 * 86_400_000 } },
  };
  let read = kernel.home.sent.length;
  const answers = async () => {
    await settle();
    for (; read < kernel.home.sent.length; await settle()) for (const { t, id, op } of kernel.home.sent.slice(read, (read = kernel.home.sent.length))) if (t === "call" && READS[op]) kernel.home.say({ t: "ret", id, ok: READS[op] });
  };
  const press = async (label: string) => {
    kernel.clock.advance(GUARD_MS);
    kernel.form.querySelectorAll("button").find((made) => made.textContent === label)?.click();
    await answers();
  };
  const opens = async () => {
    kernel.header.querySelectorAll("button").find((made) => made.textContent === "Security")?.click();
    await answers();
    assert.equal(kernel.form.open, true);
  };
  return { READS, press, opens };
}

test("the application is told once, as the last of the kernel's pages closes, that something was done there, and nothing where nothing was", async () => {
  const kernel = await document_();
  kernel.home.greet();
  const app = application(kernel);
  await until(() => app.messages.length > 0);
  const { READS, press, opens } = keeps(kernel);
  /** How often it was told, once what it was told before that came. */
  const told = async () => {
    const was = app.messages.length;
    app.send({ t: "op", id: ++asked_, op: "system.settle", args: {}, idem: "k" });
    await until(() => app.messages.slice(was).some(({ msg }) => msg?.t === "ret"));
    return app.messages.filter(({ signed }) => signed === true).length;
  };
  let asked_ = 0;
  // Opened and closed, it changed nothing.
  await opens();
  await press("Close");
  assert.deepEqual([kernel.form.open, await told()], [false, 0]);
  // Something is done, and more: it is told as the page closes, once.
  await opens();
  await press("Pause");
  await press("Let it allow cards once");
  assert.equal(await told(), 0);
  await press("Close");
  assert.equal(await told(), 1);
  // An invitation, whose link stands until its person closes it.
  await opens();
  await press("Invite someone");
  (kernel.form.querySelectorAll("input")[0] as FakeElement).value = "Sam";
  await press("Continue");
  assert.deepEqual([kernel.form.querySelectorAll("h2")[0]?.textContent, await told()], ["Send them this link", 1]);
  await press("Close");
  assert.equal(await told(), 2);
  // One that was let go of is none.
  await opens();
  await press("Invite someone");
  await press("Cancel");
  assert.equal(await told(), 2);
  // What is still on its way as the page closes is told once it is done, and not before; what the home refuses then is told to its person alone.
  for (const [label, op, closes] of [["Pause", "channel.update", "Close"], ["Continue", "invitation.create", "Cancel"]] as const) {
    for (const isDone of [true, false]) {
      await opens();
      if (label === "Continue") {
        await press("Invite someone");
        (kernel.form.querySelectorAll("input")[0] as FakeElement).value = "Sam";
      }
      const { [op]: answer } = READS;
      delete READS[op];
      await press(label);
      await press(closes);
      const before = await told();
      assert.equal(kernel.form.open, false);
      const { id } = kernel.home.sent.findLast((frame) => frame.op === op) as Json;
      kernel.home.say({ t: "ret", id, ...(isDone ? { ok: answer } : { refusal: { class: "busy", reason: "busy", message: "Not now.", stage: "handler" } }) });
      await settle();
      assert.equal(await told(), before + (isDone ? 1 : 0), `${label}, ${isDone ? "done" : "refused"}`);
      const says = !isDone ? "That wasn’t done" : label === "Continue" ? "Send them this link" : undefined;
      assert.equal(kernel.form.querySelectorAll("h2")[0]?.textContent, says);
      await press("Close");
      assert.equal(kernel.form.open, false);
      READS[op] = answer as Json;
    }
  }
  kernel.end();
});

test("whoever closes a form while it asks hears how that ended, over nothing they went on to, and not once the session is over", async () => {
  /** Somebody is invited, and the form closed before the home has answered: what says so then. */
  const closed = async () => {
    const kernel = await document_();
    kernel.home.greet();
    const { READS, press, opens } = keeps(kernel);
    const { "invitation.create": ok } = READS;
    delete READS["invitation.create"];
    const name = () => kernel.form.querySelectorAll("input")[0] as FakeElement;
    const invites = async (label: string) => {
      await opens();
      await press("Invite someone");
      name().value = label;
    };
    await invites("Sam");
    await press("Continue");
    await press("Cancel");
    assert.equal(kernel.form.open, false);
    const { id } = kernel.home.sent.findLast(({ op }) => op === "invitation.create") as Json;
    const answers = async () => (kernel.home.say({ t: "ret", id, ok }), await settle());
    const title = () => (kernel.form.open ? kernel.form.querySelectorAll("h2")[0]?.textContent : undefined);
    return { kernel, press, invites, name, answers, title };
  };
  const LINK = "Send them this link";
  // Nothing else stands there: it is said at once.
  const alone = await closed();
  await alone.answers();
  assert.equal(alone.title(), LINK);
  alone.kernel.end();
  // Another form does, or a card: what is typed there stays, and the link comes after it.
  const typing = await closed();
  await typing.invites("Kim");
  await typing.answers();
  assert.deepEqual([typing.title(), typing.name().value], ["Invite someone", "Kim"]);
  await typing.press("Cancel");
  assert.equal(typing.title(), LINK);
  typing.kernel.end();
  const asked = await closed();
  const card = (more: Json) => asked.kernel.home.say({ t: "ev", id: asked.kernel.reading("system.cards"), seq: 1, data: { ...line, ...more } });
  card({});
  await asked.answers();
  assert.deepEqual([asked.kernel.system.open, asked.title()], [true, undefined]);
  card({ revision: 2, state: "withdrawn", verdicts: [] });
  await settle();
  assert.deepEqual([asked.kernel.system.open, asked.title()], [false, LINK]);
  asked.kernel.end();
  // Why something of the Security page was not done is no word of the form that stands there by then.
  const row = await document_();
  row.home.greet();
  const { READS, press, opens } = keeps(row);
  delete READS["channel.update"];
  await opens();
  await press("Pause");
  const { id: pauses } = row.home.sent.findLast(({ op }) => op === "channel.update") as Json;
  await press("Invite someone");
  const status = () => row.form.querySelectorAll("p").find((made) => made.getAttribute("class") === "status")?.textContent;
  row.home.say({ t: "ret", id: pauses, refusal: { class: "conflict", reason: "busy", message: "Not now.", stage: "handler" } });
  await settle();
  assert.equal(status(), "");
  await press("Cancel");
  assert.match(row.form.textContent, /That wasn’t done.*Not now\./);
  row.end();
  // Its answer was lost with the line it was asked on: it may be there.
  const lost = await closed();
  lost.kernel.home.last.heard.close();
  await settle();
  assert.equal(lost.title(), "That may have been done");
  lost.kernel.clock.advance(1_000);
  lost.kernel.home.greet();
  lost.kernel.end();
  // The session is over, before the answer or while that waits: whoever is there next is told nothing.
  for (const waits of [false, true]) {
    for (const another of [false, true]) {
      const over = await closed();
      if (waits) {
        await over.invites("Kim");
        await over.answers();
      }
      if (another) {
        // The line is back, and this browser is in another session by then.
        over.kernel.home.last.heard.close();
        over.kernel.clock.advance(1_000);
        over.kernel.home.greet("app1", "act_1", OTHER);
      } else over.kernel.home.say({ t: "revoke", reason: "signed_out" });
      await settle();
      assert.deepEqual([over.title(), over.kernel.signIn.hidden], [undefined, another], `${waits ? "it waited" : "it was on its way"}, ${another ? "another" : "none"}`);
      over.kernel.end();
    }
  }
});

test("a press that is sent again to a home that began anew is answered: on the question where it waits yet, and else in the bar by its name", async () => {
  const OF = {
    busy: { class: "unavailable", reason: "busy", message: "Not now.", stage: "handler" },
    expired: { class: "conflict", reason: "card_settled", message: "This card has expired.", stage: "handler" },
    lost: { class: "uncertain", reason: "answer_lost", message: "What was asked may or may not have happened.", stage: "once" },
  };
  for (const [what, refusal] of Object.entries(OF)) {
    const kernel = await document_();
    const { home, clock, system, status } = kernel;
    home.greet("app1", "act_1");
    const show = () => home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: { ...line } });
    show();
    home.say({ t: "ret", id: home.sent.findLast(({ op }) => op === "athanor.get")?.id, ok: { athanor: { ...SAM, name: "sam" } } });
    await settle();
    clock.advance(GUARD_MS);
    system.querySelectorAll("button").find((made) => made.textContent === "Deny")?.click();
    const first = home.sent.find(({ op }) => op === "system.settle") as Json;
    home.last.heard.close();
    clock.advance(8_000);
    home.greet("app1", "act_2");
    const second = home.sent.find(({ op }) => op === "system.settle") as Json;
    assert.deepEqual([second.idem, system.open], [first.idem, false]);
    const isThere = what === "busy";
    if (isThere) show();
    home.say({ t: "ret", id: second.id, refusal });
    await settle();
    assert.deepEqual([system.open && system.textContent.includes(refusal.message), status.textContent], isThere ? [true, ""] : [false, `${line.title}: ${refusal.message}`], what);
    kernel.end();
  }
});
