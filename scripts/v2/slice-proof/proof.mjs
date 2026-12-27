// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The slice, whole and real: a person in this machine's Chrome, at a home
// that is `cyfrd`, `cyfr-teller` and the carried Locus as they are built,
// each in a container under a user of its own, with Prism as it is built
// and the seed as it is shipped. What is outside a home is stood in for,
// over HTTPS and by its own name (`world.mjs`). The person's passkey is one
// of the browser's own.
//
//   node scripts/v2/slice-proof/proof.mjs [--keep]
//
// They set the home up by the link its operator was given; store a model's
// key; ask their Aqua something and let the key be used; stop a turn before
// its answer, after it and as it comes; look the weather up in a tincture;
// pair a chat and are answered there. Then the home's memory, its folder and
// all that every part wrote are searched for the key and the bot's token, in
// every form `scan.mjs` lists, and the home closes and opens again.
//
// It needs Docker, openssl, Chrome, Node and what builds the parts. Built,
// it takes about a minute, and it removes all it made. One that fails says at
// which step and how each part stands, and nothing anyone wrote or was
// written; --keep leaves its containers for whoever looks why.

import assert from "node:assert/strict";
import { createHash, createPrivateKey, randomBytes } from "node:crypto";
import { readFile } from "node:fs/promises";

import { inventory } from "../../../crates/teller/tests/custody-proof/scan.mjs";
import { browser, click, says, until } from "../../../web/prism/test/browser.mjs";
import { APP, FORM, TINCTURE, lookUp, person, say } from "../../../web/prism/test/person.mjs";
import { HOME, PARTS, USERS, heldIn, keeping, stack } from "./stack.mjs";

const KERNEL = /^https:\/\/home\.test\/(login|setup)?(#.*)?$/;
const KEY = `sk-proj-${randomBytes(36).toString("base64url")}`;
const TOKEN = `${randomBytes(5).readUIntBE(0, 5)}:AA${randomBytes(25).toString("base64url")}`;
/** The chat the world's person writes in, as Telegram's ids are sent. */
const CHAT = 4729;
const sha256 = (text) => createHash("sha256").update(text).digest("hex");
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const began = performance.now();
const passed = [];
const step = (what) => {
  passed.push(what);
  console.log(`ok  ${((performance.now() - began) / 1000).toFixed(1).padStart(5)} s  ${what}`);
};

/** Every form of the two secrets, by its name. */
const secrets = inventory({ key: KEY, token: TOKEN });
/** `text` with the name of a form in the place of each that is in it. */
function redacted(text) {
  let bytes = Buffer.from(text);
  for (const [name, form] of Object.entries(secrets))
    for (let at = bytes.indexOf(form); at >= 0; at = bytes.indexOf(form))
      bytes = Buffer.concat([bytes.subarray(0, at), Buffer.from(`[${name}]`), bytes.subarray(at + form.length)]);
  return bytes.toString();
}
/** What went wrong and where. What an assertion compared, and what did not read, may be what somebody wrote, and is not said. */
function failure(why) {
  // A socket that fails to open is told of by an event, which has no stack.
  let said = String(why?.message);
  // Its own words are the first line. What it compared is behind them.
  if (why instanceof assert.AssertionError) said = why.generatedMessage ? `it is not so (${why.operator})` : said.split("\n")[0];
  if (why instanceof SyntaxError) said = "it does not read";
  const at = String(why?.stack).split("\n").filter((line) => line.startsWith("    at "));
  return redacted([`${why?.name ?? "Error"}: ${said}`, why?.cause?.code, ...at].filter(Boolean).join("\n"));
}
/** Says what went wrong. The run has failed from here on, and whatever ends it finds that it has. */
function fails(why) {
  process.exitCode = 1;
  console.error(failure(why));
}
/** Fails unless `what` was found to hold the forms `expected`, by their names, and no other. */
const holds = (what, found, expected) => assert.deepEqual(found, expected, `${what} holds ${found.join(", ") || "nothing"}, and was to hold ${expected.join(", ") || "nothing"}`);

const keeps = process.argv.includes("--keep");
/** The stack and the browser, each from when it begins to start. One that does not start clears itself away. */
let starting;
let opening;
/** Ends what there is of both, each whether or not the other does, and says what did not. */
let ending;
const ends = () =>
  (ending ??= (async () => {
    const kept = process.exitCode && keeps;
    const undoes = (home) => (kept ? console.error(keeping(home.name)) : home.remove());
    const nothing = () => {};
    for (const { reason } of await Promise.allSettled([opening?.then((page) => page.close(), nothing), starting?.then(undoes, nothing)])) {
      if (reason) fails(reason);
    }
  })());
for (const signal of ["SIGINT", "SIGTERM"]) {
  process.once(signal, () => {
    process.exitCode = 1;
    void ends().then(() => process.exit());
  });
}
/** What nobody else heard of is said in the same words, and not in Node's, which are all there is of it. */
async function dies(why) {
  fails(why);
  await ends();
  process.exit();
}
// Before there is anything to go wrong.
process.once("uncaughtException", dies);
starting = stack({ kept: keeps });
const home = await starting.catch(dies);
// It may have been told to end meanwhile: then nothing more begins.
if (ending) await ending.then(() => process.exit());
opening = browser({ flags: home.flags });
const page = await opening.catch(dies);
const { answer, sign, store } = person(page, KERNEL);
step("the home is ready: cyfrd, cyfr-teller, Locus and the edge, each under a user of its own");

// ── what the page was told ────────────────────────────────────

/** All the kernel's socket carried, as it was. */
const frames = () => Buffer.from(page.carried.map(({ text }) => text).join("\n"));
/** What the kernel's socket carried, in order. */
const carried = () => page.carried.map(({ sent, text }) => ({ sent, ...JSON.parse(text) }));

/** Each turn the thread told of, in order: its states, and what the Aqua said in it. */
function turns() {
  const all = new Map();
  let last;
  for (const { t, data } of carried()) {
    if (t !== "ev") continue;
    if (data.turn) {
      last = all.get(data.turn.id) ?? { id: data.turn.id, states: [], replies: [] };
      all.set(last.id, last);
      last.states.push(data.turn.state);
    } else if (data.message && "aqua" in data.message.author) last.replies.push(data.message.body);
  }
  return [...all.values()];
}
const over = ({ states }) => ["answered", "stopped", "failed"].includes(states.at(-1));

/** Says `text` in the application, and answers the number of the turn it begins. */
async function ask(text) {
  await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);
  const before = turns().length;
  await page.call(APP, say, text);
  await until(`a turn for "${text}"`, () => turns().length > before);
  return before;
}
const ended = (turn) => until(`the end of turn ${turn}`, () => over(turns()[turn]) && turns()[turn], 60_000);
const shown = () => page.call(APP, () => [...document.querySelectorAll(".said li")].map((said) => [said.className, said.textContent]));
const answered = (to) => ({ states: ["answered"], replies: [to] });
/** How a turn ended and what was said in it. */
const outcome = ({ states, replies }) => ({ states: states.slice(-1), replies });

/** The model's requests so far. */
const model = async () => (await home.asked()).filter(({ host }) => host === "api.openai.com");
/** Asks for an answer the model holds: half of it, or all where it is to be had `how` "silently". Resolves once it does. */
async function askHeld(text, how = "slowly") {
  const before = (await model()).length;
  const turn = await ask(`${text}, ${how}`);
  await until("the model holding its answer", async () => (await model())[before]?.held);
  return { turn, request: before };
}
const stop = () => page.call(APP, () => [...document.querySelectorAll("button")].find((made) => made.textContent === "Stop").click());

// ── the two secrets ───────────────────────────────────────────

/** What every part of the home knows: the search that finds it looks in the right place. */
const known = { "the home's id": Buffer.from(HOME) };

/** Fails unless all the memory of `role` was read, and holds what is known and neither secret. */
async function holdsNeither(role) {
  const seen = await home.memory(role, { ...secrets, ...known });
  assert.ok(seen.whole, `all of its memory was read: ${JSON.stringify(seen)}`);
  holds(`the memory of ${role}`, seen.found, Object.keys(known));
  return seen;
}

try {
  const users = Object.fromEntries(await Promise.all(Object.keys(USERS).map(async (role) => [role, await home.users(role)])));
  for (const [role, user] of Object.entries(USERS)) assert.deepEqual(users[role], [user, user, user, user], role);

  // ── 1. setting the home up ──────────────────────────────────
  const { keys } = JSON.parse(await readFile(new URL("../../../tests/fixtures/directory_wire.json", import.meta.url), "utf8"));
  const passkey = keys["alice-passkey"];
  const point = Buffer.from(passkey.public, "base64url");
  const jwk = { kty: "EC", crv: "P-256", d: passkey.private, x: point.subarray(1, 33).toString("base64url"), y: point.subarray(33).toString("base64url") };
  await page.devtools("WebAuthn.enable");
  const options = { protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true };
  const { authenticatorId } = await page.devtools("WebAuthn.addVirtualAuthenticator", { options });
  const credential = {
    credentialId: Buffer.from(passkey.credential_id, "base64url").toString("base64"),
    isResidentCredential: false,
    rpId: "dir.test",
    privateKey: createPrivateKey({ key: jwk, format: "jwk" }).export({ type: "pkcs8", format: "der" }).toString("base64"),
    signCount: 1,
  };
  await page.devtools("WebAuthn.addCredential", { authenticatorId, credential });

  await page.goto(home.setup);
  await page.waitFor(KERNEL, "the setup button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Set up this CYFR" && !made.hidden));
  assert.equal(await page.call(KERNEL, () => document.querySelector("iframe")), null);
  await page.call(KERNEL, click, "button", "Set up this CYFR");
  await sign();
  const { cookies } = await page.devtools("Network.getCookies", { urls: ["https://home.test/"] });
  assert.deepEqual(cookies.map(({ name, httpOnly, secure, sameSite }) => ({ name, httpOnly, secure, sameSite })), [{ name: "__Host-cyfr_session", httpOnly: true, secure: true, sameSite: "Strict" }]);
  await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);
  assert.equal(carried().filter(({ t }) => t === "ready").length, 1);
  step("a passkey sets the home up by its operator's link: the session is a cookie no script reads, /sync says ready, and the application is mounted");

  // ── 2. a model's key ────────────────────────────────────────
  await store("api_key", "OpenAI", KEY, "api.openai.com");
  const puts = () => carried().filter(({ sent, op }) => sent && op === "vault.put");
  assert.deepEqual(puts().map(({ confirmation }) => typeof confirmation), ["undefined", "string"], "put once for its card, and once with it signed");
  holds("what the socket carried", heldIn(frames(), secrets), []);
  step("a model's key is sealed in the kernel, signed for and kept by the teller, and no frame of the socket held it");

  // ── 3. a message, and the key let go ────────────────────────
  const hello = await ask("Hello there");
  await answer("Use a credential", "Allow once");
  assert.deepEqual(outcome(await ended(hello)), answered("You said: Hello there"));
  assert.deepEqual(await shown(), [["mine", "Hello there"], ["theirs", "You said: Hello there"]]);
  const [first, ...more] = await model();
  assert.deepEqual([first.method, first.path, first.credential, first.body.model, more.length], ["POST", "/v1/responses", sha256(KEY), "gpt-5.2", 0]);
  step("a message begins a turn on the carried Locus, which waits at a card; allowed, the teller attaches the key and the answer comes back to the thread");

  const repeated = await ask("What key were you called with?");
  await answer("Use a credential", "Always allow");
  const repeats = await ended(repeated);
  holds("what the thread was told", heldIn(frames(), secrets), []);
  assert.deepEqual(outcome(repeats), answered("You called me with [REDACTED]."));
  step("a model that repeats the key it was called with is heard without it");

  // ── 4. stopping, before the answer, after it and as it comes ─
  let during;
  for (const [how, then] of [["slowly", "Go on"], ["silently", "And on"]]) {
    const pending = await askHeld("Tell me", how);
    during ??= await holdsNeither("cyfrd");
    await stop();
    assert.deepEqual(outcome(await ended(pending.turn)), { states: ["stopped"], replies: [] });
    await until(`the model hung up on, that was to answer ${how}`, async () => (await model())[pending.request].hung_up);
    await home.release();
    const next = await ask(then);
    assert.deepEqual(outcome(await ended(next)), answered(`You said: ${then}`));
    assert.deepEqual(outcome(turns()[pending.turn]), { states: ["stopped"], replies: [] });
    assert.equal((await shown()).some(([, said]) => said.includes("You said: Tell me")), false);
  }
  step("a stop before the answer, with half of it come and with nothing: the model is hung up on, the turn is stopped, its answer never lands, and the next message is answered");

  await stop();
  const late = await until("the late stop answered", () => {
    const [, , third] = carried().filter(({ sent, op }) => sent && op === "thread.stop");
    return third && carried().find(({ sent, t, id }) => !sent && t === "ret" && id === third.id);
  });
  assert.deepEqual(late.ok, { idle: {} });
  assert.deepEqual(outcome(turns().at(-1)), answered("You said: And on"));
  assert.deepEqual((await shown()).at(-1), ["theirs", "You said: And on"]);
  step("a stop after the answer: nothing was going on, and the answer stays");

  const ends = { answered: 0, stopped: 0 };
  for (const [round, later] of [-30, -10, 0, 5, 10, 15, 20, 25, 30, 40, 60, 90].entries()) {
    const { turn } = await askHeld(`Round ${round}`);
    const [sooner, wait] = later < 0 ? [stop, home.release] : [home.release, stop];
    await Promise.all([sooner(), sleep(Math.abs(later)).then(wait)]);
    const { states, replies } = outcome(await ended(turn));
    assert.deepEqual(replies, states[0] === "answered" ? [`You said: Round ${round}, slowly`] : [], `round ${round} was ${states[0]}`);
    ends[states[0]]++;
  }
  assert.equal(ends.answered + ends.stopped, 12);
  assert.ok(ends.answered > 0 && ends.stopped > 0, `both orders were seen: ${JSON.stringify(ends)}`);
  for (const { id, states, replies } of turns()) {
    assert.equal(states.filter((state) => ["answered", "stopped", "failed"].includes(state)).length, 1, `${id} ended once`);
    assert.equal(replies.length, states.at(-1) === "answered" ? 1 : 0, `${id} was ${states.at(-1)}`);
  }
  step(`a stop as the answer comes, 12 times: ${ends.answered} answered whole and ${ends.stopped} stopped with nothing said, each once`);

  // ── 5. a tincture ───────────────────────────────────────────
  await page.call(APP, click, "button", "Open Weather Lookup");
  await page.waitFor(TINCTURE, "the tincture's page with its SDK", () => typeof cyfr?.invoke === "function" && document.getElementById("city-input") !== null);
  await page.waitFor(KERNEL, "the frame placed", () => !document.querySelector("iframe.tincture").hidden);
  await page.call(TINCTURE, lookUp, "Paris");
  await answer("Send a request", "Allow once");
  await page.waitFor(TINCTURE, "the weather", () => !document.getElementById("weather-card").classList.contains("hidden"));
  const weather = () => ["city-name", "temp-c", "weather-desc"].map((id) => document.getElementById(id).textContent);
  assert.deepEqual(await page.call(TINCTURE, weather), ["Paris, France", "18°C", "Partly cloudy"]);
  const forecasts = (await home.asked()).filter(({ host }) => host === "wttr.in");
  assert.deepEqual(forecasts.map(({ method, path, credential }) => [method, path, credential]), [["GET", "/Paris?format=j1", null]]);
  await page.call(APP, click, ".pane button", "Close");
  step("the seed tincture asks through the kernel, the web reagent runs on Locus behind a card for its address, and the weather is drawn");

  // ── 6. a chat ───────────────────────────────────────────────
  await store("chat", "Telegram bot", TOKEN, "api.telegram.org");
  await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);
  await page.call(APP, click, "button", "Pair a chat");
  await page.waitFor(KERNEL, "the pairing form", says, FORM, "Pair a chat");
  await page.call(KERNEL, () => document.querySelector("dialog.form form").requestSubmit());
  await answer("Pair a chat", "Sign");
  await sign();
  await page.waitFor(KERNEL, "the pairing code", says, FORM, "Send this code to your bot");
  const code = await page.call(KERNEL, () => document.querySelector("dialog.form p").textContent);
  await page.call(KERNEL, click, "dialog.form button", "Close");
  const sent = async () => (await home.asked()).filter(({ path }) => path === "/bot{}/sendMessage");
  await home.telegram(code);
  await until("the bot's word that the chat is paired", async () => (await sent()).length === 1);
  await home.telegram("Hello from my phone");
  await until("the Aqua's answer in the chat", async () => (await sent()).length === 2, 60_000);
  const messages = await sent();
  const theirs = [CHAT, sha256(TOKEN)];
  assert.deepEqual(messages.map(({ body, credential }) => [body.chat_id, credential]), [theirs, theirs]);
  assert.match(messages[0].body.text, /^This chat is paired with your CYFR\./);
  assert.equal(messages[1].body.text, "You said: Hello from my phone");
  step("a chat is paired by its code and told so, and a message from it is answered there, the token placed in the path by the teller");

  // ── 7. custody ──────────────────────────────────────────────
  const world = await home.memory("world", secrets);
  assert.ok(world.found.includes("key as it is") && world.found.includes("token as it is"), "the search finds both where they were sent");
  const after = await holdsNeither("cyfrd");
  const locus = await holdsNeither("locus");
  step(`all ${after.mapped} bytes of cyfrd's memory hold neither secret, nor did the ${during.mapped} it had with a request under way, nor do Locus's ${locus.mapped}; the world's hold both`);

  const said = { "what was said": Buffer.from("Hello from my phone") };
  const files = await home.folder();
  holds("the home's folder, open,", heldIn(files, { ...secrets, ...said }), Object.keys(said));
  for (const file of ["./home.db", "./home.db-wal"]) assert.ok(files.includes(`${file}\0`), `${file} was searched`);
  assert.equal(await home.stop(), 0);
  holds("the home's folder, closed,", heldIn(await home.folder(), { ...secrets, ...said }), Object.keys(said));
  const logs = Object.fromEntries(await Promise.all(PARTS.map(async (role) => [role, await home.log(role)])));
  for (const [role, log] of Object.entries(logs)) holds(`the log of ${role}`, heldIn(log, { ...secrets, ...said }), []);
  step(`neither is in the ${files.length} bytes of its folder, home.db and its log among them, open or closed, nor in what any part wrote`);

  // ── the same home, opened again ─────────────────────────────
  await home.start();
  await home.says("cyfrd", '"t":"ready"', 2);
  await page.waitFor(KERNEL, "the socket back", () => document.querySelector("header p").textContent === "");
  const again = await ask("Are you still there?");
  assert.deepEqual(outcome(await ended(again)), answered("You said: Are you still there?"));
  await home.telegram("And here?");
  await until("the Aqua's answer in the chat", async () => (await sent()).some(({ body }) => body.text === "You said: And here?"), 60_000);
  assert.equal(await home.stop(), 0);
  const status = (await home.log("cyfrd")).toString().split("\n").filter((line) => line.startsWith('{"t":')).map((line) => JSON.parse(line));
  // It says that it rests where nobody comes for a while, as before a browser that is slow to open, and that it is at work again. Whatever else it says is held to.
  const steps = status.filter(({ t }) => t !== "idle" && t !== "busy");
  assert.deepEqual(steps.map(({ t, generation }) => (t === "exit" ? [t, generation] : [t])), [["ready"], ["exit", 1], ["ready"], ["exit", 2]]);
  step("the home ends with 0 when it is asked to, opens again, and the same page and the same chat go on with it");

  // A browser's own request for an icon, the tincture's focus at load, which a frame is not given,
  // and the socket's tries while the home was closed.
  const expected = /favicon\.ico|focus-without-user-activation|WebSocket connection|ERR_CONNECTION|502/;
  assert.deepEqual(page.troubles.filter((trouble) => !expected.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed.length} steps passed`);
} catch (why) {
  console.error(`\nFAILED after ${passed.length} steps`);
  fails(why);
  // How many, and nothing read of them: one that does not read is as likely why.
  const sent = page.carried.filter((frame) => frame.sent).length;
  console.error(`the page had ${page.troubles.length} troubles, and its socket carried ${sent} frames out and ${page.carried.length - sent} in`);
  for (const role of PARTS) console.error(await home.report(role, secrets).catch(String));
} finally {
  await ends();
}
