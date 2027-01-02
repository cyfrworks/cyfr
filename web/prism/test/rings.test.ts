// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's HostBridge and the kernel over a real MessageChannel,
// with the kernel connected to the stub home over HTTP and /sync.
//
//   node build.mjs && node --test "test/*.test.ts"

import { fixtureId } from "./fixture-names.ts";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";

import { portTransport } from "../app/src/bridge.ts";
import type { Home } from "../shared/src/port.ts";
import { Kernel, Refused } from "../app/src/kernel.ts";
import { type State, Thread } from "../app/src/thread.ts";
import { Bar } from "../kernel/src/bar.ts";
import { Bridge } from "../kernel/src/app.ts";
import { Assets } from "../kernel/src/assets.ts";
import { SystemLayer } from "../kernel/src/cards.ts";
import { GUARD_MS, Guard } from "../kernel/src/guard.ts";
import { Confirmations } from "../kernel/src/confirm.ts";
import { Forms } from "../kernel/src/forms.ts";
import { Sync } from "../kernel/src/sync.ts";
import { type FakeElement, FakeStore, type Json, fakeDocument, until, send, known } from "../kernel/test/fakes.ts";
import { families } from "../kernel/test/gathered.ts";
import { type StubHome, stubHome } from "../kernel/test/stub-home.ts";
import { OTHER_PERSON } from "../kernel/test/stub-roster.ts";

const at = (path: string) => fileURLToPath(new URL(path, import.meta.url));
const { FRAME_POLICY, applicationPolicy, deploymentPath } = await import(at("./frame-policy.mjs"));
const SECRET = "sk-test-not-a-real-key-4729";
const TOKEN = "4729:test-not-a-real-bot-token";
let home: StubHome;

before(async () => {
  home = await stubHome({ dist: at("../dist"), signedIn: true });
});
/** What ends each page there was. One a failed test left open would dial its home for ever. */
const ends: (() => void)[] = [];
after(() => {
  for (const end of ends) end();
  return home.close();
});

/** Lets every guard there is run out: what was shown has stood. */
const stands: (() => void)[] = [];
/** Sends the form that is open in `dialog` by a press of its key, once it has stood for its guard. */
function sends(dialog: FakeElement): void {
  for (const stand of stands) stand();
  send(dialog);
}

/** A kernel connected to the stub home, and an application on its port. */
function rings(store = new FakeStore()) {
  fakeDocument();
  const left: string[] = [];
  const sys: [boolean, number][] = [];
  const homes: Home[] = [];
  const assetReads: { thread: string; blob: string; from?: number }[] = [];
  const transferred: number[] = [];
  /** What this kernel sent its home, whoever else is there. */
  const carried: { t: string; op?: string; stream?: string }[] = [];
  const clock = { after: (ms: number, run: () => void) => setTimeout(run, ms), cancel: (timer: unknown) => clearTimeout(timer as NodeJS.Timeout) };
  const { port1: kernelEnd, port2: appEnd } = new MessageChannel();
  const assets = new Assets((body, signal) => {
    assetReads.push(JSON.parse(body));
    return fetch(`${home.origin}/api/v2/call/canvas.asset`, { method: "POST", headers: { origin: home.origin, "content-type": "application/json" }, body, signal }).catch(() => undefined);
  }, clock, 64_000_000);
  let activation = "";
  /** Resolves once the home said which session this is: what comes back with a signature is held against it. */
  let greeted = () => {};
  const ready = new Promise<void>((resolve) => void (greeted = resolve));
  const tellHome = (state: "live" | "lost") => kernelEnd.postMessage({ t: "home", home: { origin: home.origin, name: "Test home", epoch: 1, activation, state } });
  const sync = new Sync(
    (heard) => {
      const socket = new WebSocket(`${home.origin.replace("http", "ws")}/sync`);
      socket.onopen = heard.open;
      socket.onmessage = (event) => heard.message(event.data);
      socket.onclose = heard.close;
      return { send: (text) => (carried.push(JSON.parse(text)), socket.send(text), true), close: () => socket.close() };
    },
    {
      ready(ready) {
        activation = ready.activation;
        confirmations.session(ready.session_id);
        greeted();
        tellHome("live");
      },
      revoke() {},
      connected(is) {
        assets.connected(is);
        if (!is) tellHome("lost");
      },
      post: async () => undefined,
    },
    clock,
  );
  const confirmations = new Confirmations(sync, store, home.accounts, (url) => void left.push(url), (card) => layer.anew(card));
  let now = 0;
  const guard = known(new Guard(() => now));
  stands.push(() => void (now += GUARD_MS));
  const forms = new Forms(confirmations, () => layer.open, guard, { alone() {}, shown() {}, copy: async () => ({ ok: {} }), changed() {} });
  const layer = new SystemLayer({
    settle: (card, verdict) => confirmations.settle(card, verdict),
    removes: ({ device }) => confirmations.call("pairing.remove", { device: device?.key }),
    sign: (card) => confirmations.sign(card),
    isAgain: ({ card }) => confirmations.isAgain(card),
    isFilled: ({ card }) => confirmations.isFilled(card),
    own: ({ card }) => confirmations.holds(card),
    signed: ({ card }) => confirmations.settles(card),
    over() {},
    shown() {},
    later() {},
    state: (open, waiting) => kernelEnd.postMessage({ t: "sys_state", open, waiting }),
    guard,
  });
  const bridge = new Bridge({
    app: "app1",
    sync, calls: confirmations, forms, bar: new Bar(guard, () => layer.open || forms.dialog.open, () => {}), assets, host: { copy: async () => {}, save() {} },
    tell(message, bytes = []) {
      kernelEnd.postMessage(message, bytes);
      for (const buffer of bytes) transferred.push(buffer.byteLength);
    },
    draft() {},
    page() {},
    cards() {},
    unread() {},
  });
  bridge.raise(1);
  bridge.enable();
  kernelEnd.onmessage = (event) => bridge.heard(event.data);
  confirmations.hearing();
  sync.sub("system.cards", {}, {
    ev(_seq, item) {
      const card = layer.take(item);
      if (card) confirmations.heard(card);
    },
    end: () => confirmations.unheard(),
  });
  sync.start();

  const app = new Kernel(portTransport(appEnd), { sysState: (open, waiting) => void sys.push([open, waiting]), home: (told) => void homes.push(told) });
  const dialog = layer.dialog as unknown as FakeElement;
  /** Waits for a card titled `title`, advances its guard, and gives the answer labelled `label`. */
  const answer = async (title: string, label: string) => {
    await until(() => dialog.open && dialog.querySelectorAll("h2")[0]?.textContent === title);
    now += GUARD_MS;
    const button = dialog.querySelectorAll("button").find((button) => button.textContent === label);
    assert.ok(button, label);
    button.click();
  };
  const end = () => {
    bridge.over();
    sync.stop("done");
    assets.connected(false);
    kernelEnd.close();
    appEnd.close();
  };
  ends.push(end);
  return { sync, confirmations, forms, dialog, left, sys, app, homes, assetReads, transferred, carried, store, answer, end, ready };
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

test("the kernel's bytes are those of all of its script, with what is generated into it", () => {
  const { kernel } = JSON.parse(readFileSync(at("../dist/manifest.json"), "utf8"));
  assert.equal(kernel.gzip_bytes, gzipSync(readFileSync(at(`../dist/${kernel.script}`)), { level: 9 }).length);
});

test("the application may not reach what is the kernel's alone, over a real port", async () => {
  const { app, carried, end } = rings();
  for (const op of ["vault.intake", "vault.put", "channel.pair", "system.settle", "share.create"] as const) {
    await assert.rejects(app.call(op as never, {} as never), (why: unknown) => why instanceof Refused && why.refusal.reason === "kernel_only", op);
  }
  const ended = new Promise((resolve) => app.sub("system.cards" as never, {} as never, { item() {}, end: resolve }));
  assert.equal(await ended, "refused");
  await app.call("thread.stop", { thread: "thr_01a09fee-045b-770b-b745-a62792bb8798" });
  assert.deepEqual(carried.filter(({ t }) => t === "call").map(({ op }) => op), ["thread.stop"]);
  assert.deepEqual(carried.filter(({ t }) => t === "sub").map(({ stream }) => stream), ["system.cards"]);
  end();
});

/** Stores a credential through the kernel's form and its signature, as a person does across the two pages. */
async function stored(kind: "api_key" | "chat" | "signing", named: string, host: string, typed: string, under = "") {
  const first = rings();
  const filled = first.app.form("secret_form");
  const form = first.forms.dialog as unknown as FakeElement;
  await until(() => form.open);
  const of = form.querySelectorAll("select")[0] as FakeElement;
  of.value = kind;
  of.dispatch("change");
  const [name, secret, hosts] = form.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement | undefined];
  name.value = named;
  secret.value = typed;
  // A signing secret is sent nowhere, and is asked for no address. Where in a
  // request any other goes the form fills in, as the hosts are typed.
  if (hosts) hosts.value = host;
  hosts?.dispatch("input");
  if (under) (form.querySelectorAll("textarea")[0] as FakeElement).value = under;
  sends(form);
  assert.deepEqual(await filled, { state: "signing" });

  // The home asks with a card, and signing it leaves for the account's pages.
  await first.answer("Store this credential", "Sign");
  await until(() => first.left.length === 1);
  assert.ok(first.left[0]?.startsWith(`${home.accounts}/account/sign#`));
  assert.equal(home.opened.some(({ fields }) => fields.value === typed), false);
  first.end();

  // Back in a new page of the same tab: the card is settled and the call made again.
  const second = rings(first.store);
  await second.ready;
  const handoff = second.confirmations.returned();
  assert.equal(handoff?.kind, "confirm");
  const { card, revision } = handoff as { card: string; revision: number };
  const { asked, outcome } = await second.confirmations.signed(card, revision, signedBy(first.left[0] as string));
  second.forms.done(asked, outcome);
  second.end();
  return { card, asked, outcome, store: first.store };
}

test("the kernel seals and stores a secret under a signature", async () => {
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
        placement: "authorization: Bearer {}",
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
  assert.deepEqual([home.opened.at(-1)?.binding.kind, home.opened.at(-1)?.binding.placement], ["chat", "/bot{}"]);

  // The form offers that bot, and no other credential.
  const first = rings(bot.store);
  const filled = first.app.form("pair_form");
  const form = first.forms.dialog as unknown as FakeElement;
  await until(() => form.open);
  assert.deepEqual(form.querySelectorAll("option").map((option) => option.textContent), ["Telegram", "Slack", "Discord", "WhatsApp", "A script or app of your own", "Telegram bot"]);
  sends(form);
  assert.deepEqual(await filled, { state: "signing" });
  await first.answer("Connect a chat", "Sign");
  await until(() => first.left.length === 1);
  first.end();

  const second = rings(bot.store);
  await second.ready;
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
  sends(form);
  assert.deepEqual(await filled, { state: "signing" });
  await first.answer("Connect a chat", "Sign");
  await until(() => first.left.length === 1);
  first.end();

  const second = rings(signing.store);
  await second.ready;
  const { card, revision } = second.confirmations.returned() as { card: string; revision: number };
  const { asked, outcome } = await second.confirmations.signed(card, revision, signedBy(first.left[0] as string));
  assert.deepEqual([asked?.args.platform, asked?.args.signed_with], ["whatsapp", signing.asked?.args.entry]);
  second.forms.done(asked, outcome);
  const { channel, verify_token } = (outcome as { ok: Json }).ok.unpaired;
  const said = second.forms.dialog as unknown as FakeElement;
  assert.deepEqual(said.querySelectorAll("dd").map((made) => made.textContent), [`${location.origin}/chat/whatsapp/${channel}`, verify_token]);
  second.end();
});

test("a share is made in the kernel's form, with the audience its person chose, under a signature", { timeout: 5000 }, async () => {
  // Two keys of its own: one that may go below one path, and one that may go anywhere at its host.
  const [lent, wide] = [await stored("api_key", "Lent", "lent.example", `${SECRET}-lent`, "/v1"), await stored("api_key", "Wide", "wide.example", `${SECRET}-wide`)];
  const [subject, unbounded] = [String(lent.asked?.args.entry), String(wide.asked?.args.entry)];
  const first = rings();
  const filled = first.app.form("share_form");
  const form = first.forms.dialog as unknown as FakeElement;
  await until(() => form.open);
  const [what, , who] = form.querySelectorAll("select") as [FakeElement, FakeElement, FakeElement];
  // The one is offered by its name, as is whoever else is here. The other is shown with what it lacks, and the home refuses it before anybody signs.
  const offered = new Map(what.elements.map((option) => [option.getAttribute("value"), option.textContent]));
  assert.deepEqual([offered.get(subject), offered.has(unbounded), who.elements[1]?.textContent], ["“Lent”, may be sent to lent.example", false, "@bob"]);
  assert.match(form.textContent, /Limit it to a path such as \/v1 .*“Wide”, may be sent to wide\.example/);
  const refused = await first.confirmations.call("share.create", { subject: unbounded, audience: { person: OTHER_PERSON } });
  assert.equal("refusal" in refused && refused.refusal.reason, "credential_unbounded");
  what.value = subject;
  who.value = OTHER_PERSON;
  sends(form);
  assert.deepEqual(await filled, { state: "signing" });
  await first.answer("Share this", "Sign");
  await until(() => first.left.length === 1);
  first.end();

  const second = rings(first.store);
  await second.ready;
  const { card, revision } = second.confirmations.returned() as { card: string; revision: number };
  const { asked, outcome } = await second.confirmations.signed(card, revision, signedBy(first.left[0] as string));
  assert.deepEqual(asked?.args, { subject, audience: { person: OTHER_PERSON } });
  assert.match(((outcome as Json).ok.shared.share as string) ?? "", /^shr_/);
  second.forms.done(asked, outcome);
  assert.equal((second.forms.dialog as unknown as FakeElement).querySelectorAll("h2")[0]?.textContent, "Shared");
  const shares = home.heard.map((text) => JSON.parse(text)).filter(({ op, args }) => op === "share.create" && args.subject === subject);
  assert.deepEqual(shares.map(({ idem, confirmation }) => [idem, confirmation]), [[asked?.idem, undefined], [asked?.idem, card]]);
  second.end();
});

test("an ask and a restore's checklist come by the same stream, and are answered with their own answers", async () => {
  const { answer, dialog, sys, end } = rings();
  const payload = '{"to":"sam@example.com","body":"<b>green</b>"}';
  const asked = home.raise({ kind: "ask", title: "Send an email", sentence: "Tell Sam the build is green", verdicts: ["deny", "allow_once", "allow_always"], payload });
  const restored = home.raise({
    kind: "news",
    title: "This CYFR was restored",
    sentence: "These were suspended.",
    facts: [{ label: "Credential", value: "OpenAI", untrusted: false }],
    verdicts: ["dismiss"],
  });
  await until(() => dialog.open && sys.at(-1)?.[1] === 2);
  assert.deepEqual(dialog.querySelectorAll("pre")[0]?.children, [payload]);
  await answer("Send an email", "Always allow");
  assert.equal(await asked, "allow_always");
  await until(() => dialog.querySelectorAll("h2")[0]?.textContent === "This CYFR was restored");
  assert.deepEqual(dialog.querySelectorAll("button").map((button) => button.textContent), ["Dismiss", "Later"]);
  await answer("This CYFR was restored", "Dismiss");
  assert.equal(await restored, "dismiss");
  await until(() => !dialog.open);
  end();
});

test("a device's ticket is taken once, in a form, from this home's own page and no other", async () => {
  const redeem = (ticket: string, headers: Record<string, string>, body = `ticket=${ticket}`) =>
    fetch(`${home.origin}/auth/device/complete`, { method: "POST", headers: { "content-type": "application/x-www-form-urlencoded", ...headers }, body });
  const ticket = home.ticket();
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
  await thread.send(thread.says({ text: "What is the weather in Paris?", aside: false, files: [] }));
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
  await thread.send(thread.says({ text: "And tomorrow?", aside: false, files: [] }));
  await until(() => thread.state.turn?.state === "waiting" && sys.at(-1)?.[0] === true);
  await thread.stop();
  await until(() => thread.state.turn?.state === "stopped" && sys.at(-1)?.[0] === false);
  end();
});

test("the two documents carry the policies the vector pins", async () => {
  const { app } = JSON.parse(readFileSync(at("../dist/manifest.json"), "utf8"));
  const path = `/_app/${app.hash}/`;
  const framed = { headers: { "sec-fetch-dest": "iframe" } };
  const [document, application] = await Promise.all([
    fetch(`${home.origin}/`),
    fetch(home.origin + deploymentPath(FRAME_POLICY.in_a_frame.opens[0], path), framed),
  ]);
  assert.equal(document.status, 200);
  assert.equal(application.status, 200);
  assert.equal(document.headers.get("content-security-policy"), FRAME_POLICY.kernel_document.content_security_policy);
  assert.equal(application.headers.get("content-security-policy"), applicationPolicy(home.origin, path));
  assert.equal(application.headers.get("access-control-allow-origin"), "*");
  assert.equal(application.headers.get("set-cookie"), null);
  const refusals: string[] = FRAME_POLICY.in_a_frame.refused;
  await Promise.all(refusals.map(async (route) => {
    const response = await fetch(home.origin + deploymentPath(route, path), framed);
    assert.equal(response.status, FRAME_POLICY.in_a_frame.answer.status, route);
  }));
});

test("a numbered browser envelope refusal settles calls and streams over the port", { timeout: 3000 }, async () => {
  const { app, homes, end } = rings();
  try {
    await until(() => homes.at(-1)?.state === "live");
    await assert.rejects(app.asset("invalid-thread", "invalid-hash"), (error) => error instanceof Refused && error.refusal.reason === "malformed");
    const reason = await new Promise((resolve) => app.sub("thread.events", { thread: "thr_01a09fee-045b-770b-b745-a62792bb8798" }, { item: () => assert.fail("refused stream"), end: resolve }, "invalid-cursor"));
    assert.equal(reason, "malformed");
  } finally {
    end();
  }
});

test("the browser's HostBridge answers canvas assets with transferred bytes while the kernel reads them over HTTP", async () => {
  const { app, homes, assetReads, transferred, carried, end } = rings();
  const { threads: { threads } } = await app.call("thread.list", {});
  const thread = threads.find(({ kind }) => kind === "daily")?.id;
  assert.ok(thread);

  const files = [["orange.png", "png"], ["moving.glb", "glb"], ["uastc.ktx2", "ktx2"]] as const;
  const assets = files.map(([file, media], index) => {
    const bytes = readFileSync(at(`../../../tests/fixtures/canvas_assets/${file}`));
    return { asset: `asset_${index + 1}`, blob: home.storeAsset(bytes), media, size: bytes.length, texture_bytes: 0, bytes };
  });
  home.canvas = { revision: 1, nodes: [], assets: assets.map(({ bytes, ...facts }) => facts) };
  try {
    const { blob } = assets[0]!;
    await assert.rejects(app.call("canvas.asset" as never, { thread, blob } as never), (why) => why instanceof Refused && why.refusal.reason === "use_asset");
    const read = await app.call("canvas.read", { thread });
    assert.ok("canvas" in read);
    assert.deepEqual(read.canvas.assets.map(({ blob }) => blob), assets.map(({ blob }) => blob));

    const answers = await Promise.all(assets.map(({ blob }) => app.asset(thread, blob)));
    assert.deepEqual(answers.map(({ media, size, bytes }) => [media, size, Buffer.from(bytes)]), assets.map(({ media, size, bytes }) => [media, size, bytes]));
    assert.deepEqual(transferred, assets.map(() => 0));
    assert.deepEqual(assetReads, assets.map(({ blob }) => ({ thread, blob })));

    assert.deepEqual(carried.filter(({ t }) => t === "call").map(({ op }) => op), ["thread.list", "canvas.read"]);
    assert.ok(carried.every(({ t, op, stream }) => t !== "frame" && !/^(?:frame|layout)\./.test(op ?? stream ?? "")));

    await home.reload();
    await until(() => homes.some(({ state }) => state === "lost") && homes.at(-1)?.state === "live");
    assert.deepEqual(homes.slice(-3).map(({ state }) => state), ["live", "lost", "live"]);
  } finally {
    home.canvas = undefined;
    end();
  }
});
