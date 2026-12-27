// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The three rings together, in plain Node, against the stub home over a
// real socket: the kernel's own classes, the application's client and the
// SDK, each on its own side of a real MessageChannel.
//
//   node build.mjs && node --test "test/*.test.ts"

import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";

import type { Drawn } from "../app/src/gen/frame.ts";
import { Kernel, Refused } from "../app/src/kernel.ts";
import { type State, Thread } from "../app/src/thread.ts";
import { Bar } from "../kernel/src/bar.ts";
import { Bridge } from "../kernel/src/app.ts";
import { Guard, SystemLayer } from "../kernel/src/cards.ts";
import { Confirmations, elsewhere } from "../kernel/src/confirm.ts";
import { Forms } from "../kernel/src/forms.ts";
import { Frames } from "../kernel/src/frames.ts";
import { Sync } from "../kernel/src/sync.ts";
import { type FakeElement, FakeStore, type Json, fakeDocument, until } from "../kernel/test/fakes.ts";
import { families } from "../kernel/test/gathered.ts";
import { type StubHome, stubHome } from "../kernel/test/stub-home.ts";
import { CyfrError, type Thread as Told, connect } from "../sdk/src/cyfr.ts";

const at = (path: string) => fileURLToPath(new URL(path, import.meta.url));
const SECRET = "sk-test-not-a-real-key-4729";
const TOKEN = "4729:test-not-a-real-bot-token";
let home: StubHome;

before(async () => {
  home = await stubHome({ dist: at("../dist"), tincture: at("../../../seed/entries/local/t/weather-lookup/0.5.0"), signedIn: true });
});
/** What ends each page there was. One a failed test left open would dial its home for ever. */
const ends: (() => void)[] = [];
after(() => {
  for (const end of ends) end();
  return home.close();
});

// A canvas is told of every kind of thread the home answers it with, and of no other: the types hold the two lists to each other.
const KINDS: Record<Told["kind"], Drawn["kind"]> & Record<Drawn["kind"], Told["kind"]> = { daily: "daily", workspace: "workspace", crew: "crew", shared: "shared" };

/** A kernel document's parts over a real socket to the stub home, and an application on its port. */
function rings(store = new FakeStore()) {
  const document = fakeDocument();
  const stage = document.createElement("main");
  stage.clientWidth = 1000;
  stage.clientHeight = 700;
  const left: string[] = [];
  const sys: [boolean, number][] = [];
  const sync = new Sync(
    (heard) => {
      const socket = new WebSocket(`${home.origin.replace("http", "ws")}/sync`);
      socket.onopen = heard.open;
      socket.onmessage = (event) => heard.message(event.data);
      socket.onclose = heard.close;
      return socket;
    },
    { ready() {}, revoke() {}, connected: (is) => void (is || frames.lost()), frame: (frameId, msg) => frames.deliver(frameId, msg), post: async () => undefined },
    { after: (ms, run) => setTimeout(run, ms), cancel: (timer) => clearTimeout(timer as NodeJS.Timeout) },
  );
  const confirmations = new Confirmations(sync, store, home.accounts, (url) => void left.push(url));
  const guard = new Guard(() => performance.now());
  const forms = new Forms(confirmations, () => layer.open, guard);
  const { port1: kernelEnd, port2: appEnd } = new MessageChannel();
  const frames = new Frames(stage as unknown as HTMLElement, {
    send: (frameId, msg) => sync.frame(frameId, msg),
    tell: (message) => kernelEnd.postMessage(message),
    credential: async (name, app) => (layer.open || forms.dialog.open ? undefined : forms.credential(name, app)),
  }, new Bar(guard, () => layer.open || forms.dialog.open));
  const layer = new SystemLayer({
    settle: (card, verdict) => confirmations.settle(card, verdict),
    sign(card) {
      const framed = card.app !== undefined;
      if (!framed && !confirmations.holds(card.card)) return elsewhere().message;
      confirmations.leave({ kind: "confirm", card: card.card, revision: card.revision, framed }, card.signing ?? "");
      return undefined;
    },
    state: (open, waiting) => void sys.push([open, waiting]),
    guard,
  });
  const bridge = new Bridge({ sync, calls: confirmations, frames, forms, host: { copy: async () => {}, save() {} }, tell: (message) => kernelEnd.postMessage(message) });
  kernelEnd.onmessage = (event) => bridge.heard(event.data);
  sync.sub("system.cards", {}, { ev: (_seq, card) => layer.take(card), end() {} });
  sync.start();

  const verbs: Json[] = [];
  const app = new Kernel((message) => appEnd.postMessage(message), { sysState() {}, frameVerb: (verb) => void verbs.push(verb) });
  appEnd.onmessage = (event) => app.heard(event.data);

  const dialog = layer.dialog as unknown as FakeElement;
  /** Waits for a card titled `title`, past its guard, and gives the answer labelled `label`. */
  const answer = async (title: string, label: string) => {
    await until(() => dialog.open && dialog.querySelectorAll("h2")[0]?.textContent === title);
    await new Promise((resolve) => setTimeout(resolve, 410));
    dialog.querySelectorAll("button").find((button) => button.textContent === label)?.click();
  };
  const end = () => {
    sync.stop("done");
    frames.closeAll();
    kernelEnd.close();
  };
  ends.push(end);
  return { sync, confirmations, forms, frames, layer, dialog, stage, left, sys, app, appEnd, verbs, store, answer, end };
}

/** What the account's pages would send back for what they were handed. */
function signedBy(url: string): string {
  const request = JSON.parse(Buffer.from(new URL(url).hash.slice(1), "base64url").toString());
  return Buffer.from(JSON.stringify({ challenge: request.challenge })).toString("base64url");
}

test("the kernel a home serves has every family's list in it, as these tests' kernel has", () => {
  const { kernel } = JSON.parse(readFileSync(at("../dist/manifest.json"), "utf8"));
  const script = readFileSync(at(`../dist/${kernel.script}`), "utf8");
  const names = families.flatMap((family) => [...(family.operations ?? []), ...(family.streams ?? [])]);
  assert.ok(names.length > 0);
  for (const name of names) assert.ok(script.includes(`"${name}"`), name);
});

test("the kernel's lines are counted of what is written by hand, and its bytes of all of it", () => {
  const { kernel } = JSON.parse(readFileSync(at("../dist/manifest.json"), "utf8"));
  const source = readdirSync(at("../kernel/src"), { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile() && entry.name.endsWith(".ts"));
  const lines = (generated: boolean) =>
    source
      .filter((entry) => `${entry.parentPath}/`.startsWith(at("../kernel/src/gen/")) === generated)
      .reduce((total, entry) => total + readFileSync(`${entry.parentPath}/${entry.name}`, "utf8").split("\n").length - 1, 0);
  assert.ok(lines(true) > 0);
  assert.equal(kernel.source_lines, lines(false));
  assert.ok(kernel.source_lines <= 2600);
  // What is generated is in the script that is weighed.
  assert.equal(kernel.gzip_bytes, gzipSync(readFileSync(at(`../dist/${kernel.script}`)), { level: 9 }).length);
  assert.ok(kernel.gzip_bytes < 20_000);
});

test("the application may not reach what is the kernel's alone, over a real port", async () => {
  const { app, appEnd, end } = rings();
  const before = home.heard.length;
  for (const op of ["vault.intake", "vault.put", "channel.pair", "system.settle", "share.create"] as const) {
    await assert.rejects(app.call(op as never, {} as never), (why: unknown) => why instanceof Refused && why.refusal.reason === "kernel_only", op);
  }
  const ended = new Promise((resolve) => app.sub("system.cards" as never, {} as never, { item() {}, end: resolve }));
  assert.equal(await ended, "refused");
  appEnd.postMessage({ t: "call", id: 1, op: "system.settle", args: {} });
  await app.call("thread.stop", { thread: "thr_01a09fee-045b-770b-b745-a62792bb8798" });
  const carried = home.heard.slice(before).map((text) => JSON.parse(text));
  assert.deepEqual(carried.filter(({ t }) => t === "call").map(({ op }) => op), ["thread.stop"]);
  assert.deepEqual(carried.filter(({ t }) => t === "sub").map(({ stream }) => stream), ["system.cards"]);
  end();
});

/** Stores a credential through the kernel's form and its signature, as a person does across the two pages. */
async function stored(kind: "api_key" | "chat" | "signing", named: string, host: string, typed: string) {
  const first = rings();
  const filled = first.app.form("secret_form");
  const form = first.forms.dialog as unknown as FakeElement;
  await until(() => form.open);
  const [name, secret, hosts] = form.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement];
  (form.querySelectorAll("select")[0] as FakeElement).value = kind;
  name.value = named;
  secret.value = typed;
  hosts.value = host;
  form.querySelectorAll("form")[0]?.dispatch("submit");
  assert.deepEqual(await filled, { state: "signing" });

  // The home asks with a card, and signing it leaves for the account's pages.
  await first.answer("Store this credential", "Sign");
  await until(() => first.left.length === 1);
  assert.ok(first.left[0]?.startsWith(`${home.accounts}/account/sign#`));
  assert.equal(home.opened.some(({ fields }) => fields.value === typed), false);
  first.end();

  // Back in a new page of the same tab: the card is settled and the call made again.
  const second = rings(first.store);
  const handoff = second.confirmations.returned();
  assert.equal(handoff?.kind, "confirm");
  const { card, revision } = handoff as { card: string; revision: number };
  const { asked, outcome } = await second.confirmations.signed(card, revision, signedBy(first.left[0] as string));
  second.forms.done(asked, outcome);
  second.end();
  return { card, asked, outcome, store: first.store };
}

test("a secret is sealed in the kernel, signed for, and stored: neither ring 2 nor the socket sees it", async () => {
  const { card, asked, outcome, store } = await stored("api_key", "OpenAI", "api.openai.com", SECRET);
  assert.deepEqual(outcome, { ok: { stored: { entry: asked?.args.entry, revision: 1 } } });

  // The stub's teller opened it under the binding the arguments spell.
  assert.deepEqual(home.opened, [
    {
      binding: {
        home: "abcdefghijklmnop",
        athanor: "ath_01a09fee-045b-770b-b745-a62792bb8798",
        entry: asked?.args.entry,
        revision: 1,
        kind: "api_key",
        destination: { hosts: ["api.openai.com"], scheme: "https", port: 443, methods: ["POST"], paths: [] },
        disclosable: false,
      },
      fields: { value: SECRET },
    },
  ]);
  assert.equal(home.heard.join("\n").includes(SECRET), false);
  assert.equal(JSON.stringify([...store.held]).includes(SECRET), false);
  const puts = home.heard.map((text) => JSON.parse(text)).filter(({ op }) => op === "vault.put");
  assert.deepEqual(puts.map(({ idem, confirmation }) => [idem, confirmation]), [[asked?.idem, undefined], [asked?.idem, card]]);
});

test("a chat is paired with a stored chat credential, under a signature of its own, once", async () => {
  // An API key is no bot: the home refuses it before anyone is asked to sign.
  const key = [...home.heard].reverse().map((text) => JSON.parse(text)).find(({ op }) => op === "vault.put").args.entry;
  const refusing = rings();
  const refused = await refusing.confirmations.call("channel.pair", { platform: "telegram", bot: key });
  assert.equal("refusal" in refused && refused.refusal.reason, "not_a_chat_credential");
  refusing.end();

  // The bot's token is stored through the same form, as a credential of its own kind.
  const bot = await stored("chat", "Telegram bot", "api.telegram.org", TOKEN);
  assert.deepEqual(home.opened.at(-1)?.fields, { value: TOKEN });
  assert.equal(home.opened.at(-1)?.binding.kind, "chat");

  // The form offers that bot, and no other credential.
  const first = rings(bot.store);
  const filled = first.app.form("pair_form");
  const form = first.forms.dialog as unknown as FakeElement;
  await until(() => form.open);
  assert.deepEqual(form.querySelectorAll("option").map((option) => option.textContent), ["Telegram", "Slack", "Discord", "WhatsApp", "Telegram bot"]);
  form.querySelectorAll("form")[0]?.dispatch("submit");
  assert.deepEqual(await filled, { state: "signing" });
  await first.answer("Pair a chat", "Sign");
  await until(() => first.left.length === 1);
  first.end();

  const second = rings(bot.store);
  const { card, revision } = second.confirmations.returned() as { card: string; revision: number };
  // A signature for another card does not settle this one, and its call is not made.
  const forged = await second.confirmations.signed(card, revision, Buffer.from('{"challenge":"other"}').toString("base64url"));
  assert.equal("refusal" in forged.outcome && forged.outcome.refusal.reason, "signature_invalid");
  const done = await second.confirmations.signed(card, revision, signedBy(first.left[0] as string));
  second.forms.done(done.asked, done.outcome);
  const said = second.forms.dialog as unknown as FakeElement;
  assert.deepEqual([said.querySelectorAll("h2")[0]?.textContent, said.querySelectorAll("p")[0]?.textContent], ["Send this code to your bot", "PAIR-4729"]);

  // The home answers a pairing once: the same call made again is refused, so the kernel never makes it again.
  const again = await second.sync.call("channel.pair", done.asked?.args as object, done.asked?.idem as string, card, true);
  assert.equal("refusal" in again && again.refusal.reason, "already_answered");
  assert.equal(home.heard.map((text) => JSON.parse(text)).filter(({ op, confirmation }) => op === "channel.pair" && confirmation).length, 2);
  second.end();
});

test("a chat app that posts what is written to it is paired with what it signs with, and its address and word are the kernel's alone to say", async () => {
  await stored("chat", "Shop bot", "graph.facebook.com", "wa-token-1");
  const signing = await stored("signing", "Shop secret", "graph.facebook.com", "wa-secret-1");
  assert.equal(home.opened.at(-1)?.binding.kind, "signing");
  const first = rings(signing.store);
  const filled = first.app.form("pair_form");
  const form = first.forms.dialog as unknown as FakeElement;
  await until(() => form.open);
  const [platform, bot] = form.querySelectorAll("select") as [FakeElement, FakeElement];
  platform.value = "whatsapp";
  platform.dispatch("change");
  bot.value = bot.querySelectorAll("option").find((option) => option.textContent === "Shop bot")?.getAttribute("value") ?? "";
  assert.deepEqual(form.querySelectorAll("select")[2]?.querySelectorAll("option").map((option) => option.textContent), ["Shop secret"]);
  form.querySelectorAll("form")[0]?.dispatch("submit");
  assert.deepEqual(await filled, { state: "signing" });
  await first.answer("Pair a chat", "Sign");
  await until(() => first.left.length === 1);
  first.end();

  const second = rings(signing.store);
  const { card, revision } = second.confirmations.returned() as { card: string; revision: number };
  const { asked, outcome } = await second.confirmations.signed(card, revision, signedBy(first.left[0] as string));
  assert.deepEqual([asked?.args.platform, asked?.args.signed_with], ["whatsapp", signing.asked?.args.entry]);
  second.forms.done(asked, outcome);
  const { channel, verify_token } = (outcome as { ok: Json }).ok.unpaired;
  const said = second.forms.dialog as unknown as FakeElement;
  assert.deepEqual(said.querySelectorAll("dd").map((made) => made.textContent), [`${location.origin}/chat/whatsapp/${channel}`, verify_token]);
  second.end();
});

test("a share is made in the kernel's form, with the audience its person chose, under a signature", async () => {
  const first = rings();
  const filled = first.app.form("share_form" as never);
  const form = first.forms.dialog as unknown as FakeElement;
  await until(() => form.open);
  const [what, who] = form.querySelectorAll("input") as [FakeElement, FakeElement];
  what.value = "t:local.weather-lookup:0.5.0";
  who.value = "sam";
  form.querySelectorAll("form")[0]?.dispatch("submit");
  assert.deepEqual(await filled, { state: "signing" });
  await first.answer("Share this", "Sign");
  await until(() => first.left.length === 1);
  first.end();

  const second = rings(first.store);
  const { card, revision } = second.confirmations.returned() as { card: string; revision: number };
  const { asked, outcome } = await second.confirmations.signed(card, revision, signedBy(first.left[0] as string));
  assert.deepEqual(asked?.args, { subject: "t:local.weather-lookup:0.5.0", audience: { person: "sam" } });
  assert.match(((outcome as Json).ok.shared.share as string) ?? "", /^shr_/);
  second.forms.done(asked, outcome);
  assert.equal((second.forms.dialog as unknown as FakeElement).querySelectorAll("h2")[0]?.textContent, "Shared");
  const shares = home.heard.map((text) => JSON.parse(text)).filter(({ op }) => op === "share.create");
  assert.deepEqual(shares.map(({ idem, confirmation }) => [idem, confirmation]), [[asked?.idem, undefined], [asked?.idem, card]]);
  second.end();
});

test("an ask and a restore's checklist come by the same stream, and are answered with their own answers", async () => {
  const { answer, dialog, sys, end } = rings();
  const payload = '{"to":"sam@example.com","body":"<b>green</b>"}';
  const asked = home.raise({ kind: "ask", title: "Send an email", sentence: "Tell Sam the build is green", verdicts: ["deny", "allow_once", "allow_always"], payload });
  const restored = home.raise({
    kind: "restore_checklist",
    title: "Your CYFR was restored",
    sentence: "These were suspended.",
    facts: [{ label: "Credential", value: "OpenAI", untrusted: false }],
    verdicts: ["dismiss"],
  });
  await until(() => dialog.open && sys.at(-1)?.[1] === 1);
  assert.deepEqual(dialog.querySelectorAll("pre")[0]?.children, [payload]);
  await answer("Send an email", "Always allow");
  assert.equal(await asked, "allow_always");
  await until(() => dialog.querySelectorAll("h2")[0]?.textContent === "Your CYFR was restored");
  assert.deepEqual(dialog.querySelectorAll("button").map((button) => button.textContent), ["Dismiss"]);
  await answer("Your CYFR was restored", "Dismiss");
  assert.equal(await restored, "dismiss");
  await until(() => !dialog.open);
  end();
});

test("a device's ticket is taken once, in a form, from this home's own page and no other", async () => {
  const redeem = (ticket: string, headers: Record<string, string>, body = `ticket=${ticket}`) =>
    fetch(`${home.origin}/auth/device/complete`, { method: "POST", headers: { "content-type": "application/x-www-form-urlencoded", ...headers }, body });
  const ticket = home.ticket();
  assert.equal((await fetch(`${home.origin}/auth/device/complete`)).headers.get("content-security-policy")?.includes("require-trusted-types-for 'script'"), true);
  // Another origin's page, a request that names no origin, and a body that is no form: none of them spends the ticket.
  assert.equal((await redeem(ticket, { origin: home.accounts })).status, 403);
  assert.equal((await redeem(ticket, {})).status, 403);
  assert.equal((await redeem(ticket, { origin: home.origin, "content-type": "application/json" }, JSON.stringify({ ticket }))).status, 403);
  const taken = await redeem(ticket, { origin: home.origin });
  assert.equal(taken.status, 204);
  assert.match(taken.headers.get("set-cookie") ?? "", /^cyfr_session=[\w-]+; HttpOnly; SameSite=Strict; Path=\/$/);
  assert.equal((await redeem(ticket, { origin: home.origin })).status, 403);
});

test("a message is sent, its turn streams, and the line card it raises is settled by the kernel", async () => {
  const { app, answer, sys, end } = rings();
  const states: State[] = [];
  const thread = new Thread(app, (state) => void states.push(state));
  await thread.send("What is the weather in Paris?");
  await until(() => thread.working);
  await answer("Send your OpenAI key?", "Allow once");
  await until(() => thread.state.turn?.state === "answered");
  const said = thread.state.items.flatMap((item) => ("said" in item ? [item.said] : []));
  assert.deepEqual(said.map(({ mine, body }) => [mine, body]), [
    [true, "What is the weather in Paris?"],
    [false, "You said: What is the weather in Paris?"],
  ]);
  assert.deepEqual(sys.at(-1), [false, 0]);

  // A turn that waits at a card is stopped, and its card is withdrawn.
  await thread.send("And tomorrow?");
  await until(() => thread.state.turn?.state === "waiting" && sys.at(-1)?.[0] === true);
  await thread.stop();
  await until(() => thread.state.turn?.state === "stopped" && sys.at(-1)?.[0] === false);
  end();
});

test("the seed tincture's call runs through its port, the kernel and the home's frame path", async () => {
  const { app, frames, stage, verbs, dialog, answer, end } = rings();
  const opened = await app.openFrame("t:local.weather-lookup", "tincture");
  assert.deepEqual([opened.entry, opened.title], ["t:local.weather-lookup:0.5.0", "Weather Lookup"]);
  const frame = stage.elements[0] as FakeElement;
  assert.equal(frame.getAttribute("src"), `/_t/${opened.frame_id}/index.html`);

  // The page the home serves there is the seed's own, with the SDK before its script.
  const page = await (await fetch(`${home.origin}/_t/${opened.frame_id}/index.html`)).text();
  assert.match(page, /<script src="\/_k\/[0-9a-f]+\.js"><\/script>[\s\S]*<script src="app\.js"><\/script>/);

  // The frame's page: the SDK, handed its port by its parent as the page loads.
  const parent = {};
  let post: (event: MessageEvent) => void = () => {};
  const cyfr = connect({ parent, addEventListener: (_type, heard) => void (post = heard), removeEventListener() {} }, () => () => {});
  cyfr.ready();
  frame.dispatch("load");
  const [handed] = frame.posted;
  post({ source: parent, data: handed?.data, ports: handed?.ports } as unknown as MessageEvent);
  assert.equal(cyfr.frame, opened.frame_id);
  await until(() => verbs.length === 1);
  assert.deepEqual(verbs, [{ t: "frame_verb", frame_id: opened.frame_id, verb: "ready", args: {} }]);

  // What app.js asks, to the letter: the reagent its manifest names.
  const events: Json[] = [];
  const asked = cyfr.invoke("r:local.http:2.0.4", "api#fetch", { url: "https://wttr.in/Paris?format=j1" }, { onEvent: (event) => events.push(event) });
  await answer("Let Weather Lookup reach wttr.in?", "Allow once");
  const result = (await asked) as Json;
  assert.equal(result.ok.status, 200);
  assert.equal(JSON.parse(atob(result.ok.body)).current_condition[0].temp_C, "18");
  assert.deepEqual(events, [{ type: "execution.started" }]);
  const carried = home.heard.map((text) => JSON.parse(text)).filter(({ t }) => t === "frame");
  assert.deepEqual(carried.at(-1), {
    t: "frame",
    frame_id: opened.frame_id,
    msg: { t: "invoke", id: 1, ref: "r:local.http:2.0.4", fn: "api#fetch", args: { url: "https://wttr.in/Paris?format=j1" } },
  });

  // A reagent it does not name is the home's to refuse, and a no is a refusal.
  await assert.rejects(cyfr.invoke("r:local.openai:2.0.3", "api#chat", {}), (why: unknown) => why instanceof CyfrError && why.code === "forbidden" && why.stage === "may");
  const denied = cyfr.invoke("r:local.http:2.0.4", "api#fetch", { url: "https://wttr.in/Oslo?format=j1" });
  await answer("Let Weather Lookup reach wttr.in?", "Deny");
  await assert.rejects(denied, { code: "forbidden", message: "You said no to that." });

  // The socket drops while a call waits at its card: the call's answer is lost and said so,
  // and the frame, whose row the home still holds, asks again over the socket that comes back.
  const lost = cyfr.invoke("r:local.http:2.0.4", "api#fetch", { url: "https://wttr.in/Rome?format=j1" });
  await until(() => dialog.open);
  await home.reload();
  await assert.rejects(lost, { code: "uncertain" });
  assert.equal(stage.elements.length, 1);
  await answer("Let Weather Lookup reach wttr.in?", "Deny");
  // The socket is back once that is settled, and the next card is another.
  await until(() => !dialog.open);
  const after = cyfr.invoke("r:local.http:2.0.4", "api#fetch", { url: "https://wttr.in/Rome?format=j1" });
  await answer("Let Weather Lookup reach wttr.in?", "Allow once");
  assert.equal(((await after) as Json).ok.status, 200);

  // The frame's own port, as a page that speaks for itself would use it: what it may not say is answered and never
  // carried, and it asks for nothing as its person, since the catalog lets an app ask for nothing yet.
  frames.place(opened.frame_id, { x: 0, y: 0, width: 560, height: 700 }, true);
  const port = handed?.ports[0] as MessagePort;
  const results = new Map<number, Json>();
  port.addEventListener("message", (event) => void (event.data.t === "result" && results.set(event.data.id, event.data)));
  const before = home.heard.length;
  port.postMessage({ t: "invoke", id: 70, ref: "r:local.http:2.0.4" });
  for (const [at, operation] of ["system.settle", "vault.put", "thread.stop", "message.send"].entries()) port.postMessage({ t: "request", id: 71 + at, operation, args: {} });
  await until(() => results.size === 5);
  assert.deepEqual([70, 71, 72, 73, 74].map((id) => [results.get(id)?.refusal.class, results.get(id)?.refusal.reason]), [
    ["invalid_argument", "malformed"],
    ...Array(4).fill(["forbidden", "not_requestable"]),
  ]);
  assert.deepEqual(home.heard.slice(before).filter((text) => JSON.parse(text).t === "frame"), []);

  // Closed by the application: the frame is gone and the home is told.
  app.closeFrame(opened.frame_id);
  await until(() => stage.elements.length === 0 && verbs.at(-1)?.verb === "close");
  end();
});
