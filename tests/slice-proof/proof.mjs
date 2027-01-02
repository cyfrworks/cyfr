// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The slice, whole and real: a person in this machine's Chrome, at a home
// that is `cyfrd`, `cyfr-teller` and the carried Locus as they are built,
// each in a container under a user of its own, with Prism as it is built
// and the seed as it is shipped. What is outside a home is stood in for,
// over HTTPS and by its own name (`world.mjs`). The person's passkey is one
// of the browser's own.
//
//   node tests/slice-proof/proof.mjs [--keep]
//
// They set the home up by the link its operator was given; store a model's
// key and have it used by the first of their crew, who is their Aqua; ask them
// something and let the key be used; stop a turn before
// its answer, after it and as it comes; look up the weather with a reagent;
// have their Aqua keep a note, place a tile and draw a canvas form;
// answer the form; draw notes of their own and take each back; pair a chat
// with their bot on Telegram, on Discord and on WhatsApp, are refused one
// whose token may not go where it has to, and are answered in each. Then the home's memory, its folder and
// all that every part wrote are searched for the key, the bots' tokens and
// the secret WhatsApp's posts are signed with, in every form `scan.mjs`
// lists. The home closes and opens again: the chats go on, the canvas
// shows who used the form, and what was said before is remembered.
//
// It needs Docker, openssl, Chrome, Node and what builds the parts. Built,
// it takes under a minute, and it removes all it made. One that fails says at
// which step and how each part stands, of an error of the page its first line
// with the secrets masked, and nothing else anyone wrote or was written; --keep
// leaves its containers for whoever looks why.

import assert from "node:assert/strict";
import { createHash, createPrivateKey, randomBytes } from "node:crypto";
import { readFile } from "node:fs/promises";

import { inventory } from "../../crates/teller/tests/custody-proof/scan.mjs";
import { browser, click, says, until } from "../../web/prism/test/browser.mjs";
import { APP, FORM, say } from "../../web/prism/test/person.mjs";
import { person } from "./acts.mjs";
import { HOME, PARTS, USERS, heldIn, keeping, stack } from "./stack.mjs";

const KERNEL = /^https:\/\/home\.test\/(login|setup)?(#.*)?$/;
const KEY = `sk-proj-${randomBytes(36).toString("base64url")}`;
/** The token of the bot in each chat app, and what Meta signs with for the app that WhatsApp's is of. */
const TELEGRAM = `${randomBytes(5).readUIntBE(0, 5)}:AA${randomBytes(25).toString("base64url")}`;
const DISCORD = [randomBytes(14), randomBytes(4), randomBytes(28)].map((part) => part.toString("base64url")).join(".");
const WHATSAPP = `EAA${randomBytes(90).toString("base64url")}`;
const SIGNS = randomBytes(16).toString("hex");
const SECRETS = { key: KEY, "Telegram token": TELEGRAM, "Discord token": DISCORD, "WhatsApp token": WHATSAPP, "app secret": SIGNS };
const sha256 = (text) => createHash("sha256").update(text).digest("hex");
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const began = performance.now();
const passed = [];
/** How many errors the page had by the end of each step. */
const troubled = [];
const step = (what) => {
  passed.push(what);
  troubled.push(page.troubles.length);
  console.log(`ok  ${((performance.now() - began) / 1000).toFixed(1).padStart(5)} s  ${what}`);
};

/** Every form of the secrets, by its name. */
const secrets = inventory(SECRETS);
/** The same of the word the home makes for Meta, from when it was shown. It is the home's to read, and nobody's to keep. */
const word = {};
/** `text` with the name of a form in the place of each that is in it. */
function redacted(text) {
  let bytes = Buffer.from(text);
  for (const [name, form] of Object.entries({ ...secrets, ...word }))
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
const { answer, asksToPair, pair, sign, store, usesKey } = person(page, KERNEL);
step("the home is ready: cyfrd, cyfr-teller, Locus and the edge, each under a user of its own");

// ── what the page was told ────────────────────────────────────

/** All the kernel's socket carried, as it was. */
const frames = () => Buffer.from(page.carried.map(({ text }) => text).join("\n"));
/** What the kernel's socket carried, in order. */
const carried = () => page.carried.map(({ sent, text }) => ({ sent, ...JSON.parse(text) }));

const over = ({ states }) => ["answered", "stopped", "failed"].includes(states.at(-1));
/** Each turn the thread told of, in order: its states, and what the Aqua said in it. */
function turns() {
  const all = new Map();
  const heard = new Set();
  let [last, replies] = [undefined, []];
  for (const { t, seq, data } of carried()) {
    // A thread that is shown anew is told again from where it begins.
    if (t !== "ev" || !(data.turn || data.message) || heard.has(seq)) continue;
    heard.add(seq);
    if (data.message) {
      if ("aqua" in data.message.author) replies.push(data.message.body);
      continue;
    }
    const { id, state } = data.turn;
    const isNew = !all.has(id);
    const turn = all.get(id) ?? { id, states: [], replies: [] };
    all.set(id, turn);
    turn.states.push(state);
    // One that is told of once it is over is told of behind what was said in it. Whatever else was said is of the one before.
    (isNew && over(turn) ? turn : (last ?? turn)).replies.push(...replies);
    [last, replies] = [turn, []];
  }
  last?.replies.push(...replies);
  return [...all.values()];
}

/** Says `text` in the application, and answers the number of the turn it begins. */
async function ask(text) {
  await page.waitFor(APP, "the thread view", () => document.querySelector(".composer textarea") !== null);
  const before = turns().length;
  await page.call(APP, say, text);
  await until(`a turn for "${text}"`, () => turns().length > before);
  return before;
}
const ended = (turn) => until(`the end of turn ${turn}`, () => over(turns()[turn]) && turns()[turn], 60_000);
const shown = () => page.call(APP, () => [...document.querySelectorAll(".said li")].map((said) => [said.className, said.textContent]));
/** The last that the thread shows comes to be `what`: it is drawn with the screen's next frame, after the socket carried it. */
const comesToShow = (...what) => until("the last of the thread", async () => JSON.stringify((await shown()).slice(-what.length)) === JSON.stringify(what));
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
/** Clicks Stop and waits for that call's reply before another turn can begin. */
async function stop() {
  const before = page.carried.length;
  await page.call(APP, () => [...document.querySelectorAll("button")].find((made) => made.textContent === "Stop").click());
  return until("the stop answered", () => {
    const since = carried().slice(before);
    const call = since.find(({ sent, op }) => sent && op === "thread.stop");
    return call && since.find(({ sent, t, id }) => !sent && t === "ret" && id === call.id);
  });
}

/** Whether `schema`, as far as those of the tools go, takes `value`. */
function takes({ type, properties = {}, required = [], additionalProperties, items, enum: one }, value) {
  if (one && !one.includes(value)) return false;
  if (type === "array") return Array.isArray(value) && value.every((item) => takes(items, item));
  if (type === "object") return required.every((name) => name in value) && Object.entries(value).every(([name, member]) => (name in properties ? takes(properties[name], member) : additionalProperties !== false));
  return type === undefined || (type === "integer" ? Number.isInteger(value) : typeof value === type);
}
/** Asks for what the model calls `tool` for, and answers what the tool came to: as the model was told it, and as it then said. */
async function askFor(text, tool) {
  const before = (await model()).length;
  const done = outcome(await ended(await ask(text)));
  const [first, then, ...more] = (await model()).slice(before);
  const [call, came] = then.body.input.slice(-2);
  assert.deepEqual([call.type, call.name, came.type, came.call_id, more.length], ["function_call", tool, "function_call_output", call.call_id, 0]);
  const { parameters } = first.body.tools.find(({ name }) => name === tool);
  assert.ok(takes(parameters, JSON.parse(call.arguments)), `${tool} is called as it was told it is`);
  assert.deepEqual(done, answered(`${tool} came to ${came.output}`));
  return JSON.parse(came.output);
}

/** Clicks an application button with the user activation that lets it move focus. */
async function clickAppButton(selector, label) {
  const button = await page.call(APP, (selector, label) => {
    const found = [...document.querySelectorAll(selector)].find((made) => made.textContent.trim() === label);
    if (!found) return null;
    const { left, top, width, height } = found.getBoundingClientRect();
    const x = left + width / 2;
    const y = top + height / 2;
    const visible = width > 0 && height > 0 && found.checkVisibility({ opacityProperty: true }) && found.contains(document.elementFromPoint(x, y));
    return { x, y, visible };
  }, selector, label);
  assert.ok(button, `the ${label} button is present`);
  assert.ok(button.visible, `the ${label} button is visible`);
  await clickAppAt(button, label);
}

/** Clicks at a place in the application, going there as a hand does. */
async function clickAppAt(place, label) {
  const point = await page.call(KERNEL, ({ x, y }) => {
    const frame = document.querySelector('iframe[src^="/_app/"]');
    if (!frame) return null;
    const { left, top } = frame.getBoundingClientRect();
    const at = { x: left + frame.clientLeft + x, y: top + frame.clientTop + y };
    return document.elementFromPoint(at.x, at.y) === frame ? at : null;
  }, place);
  assert.ok(point, `the ${label} button is visible through the Prism frame`);

  for (const back of [24, 16, 8, 0]) await page.devtools("Input.dispatchMouseEvent", { type: "mouseMoved", x: point.x, y: point.y + back });
  const input = { ...point, button: "left", clickCount: 1 };
  await page.devtools("Input.dispatchMouseEvent", { type: "mousePressed", ...input });
  await page.devtools("Input.dispatchMouseEvent", { type: "mouseReleased", ...input });
}

/** Opens the thread's canvas and reads the form and who used it last. */
async function meetingForm(title) {
  await page.call(APP, click, ".tabs button", "On the canvas");
  await page.waitFor(APP, "the meeting form on the canvas", says, ".cv-form[data-node=meeting] h3", title);
  return page.call(APP, () => {
    const form = document.querySelector(".cv-form[data-node=meeting]");
    return {
      choices: [...form.querySelectorAll(".cv-choice")].map((choice) => choice.textContent.trim()),
      acted: form.querySelector(".cv-acted")?.textContent ?? "",
    };
  });
}

/** Has the canvas say what the person's notes on it are, once they are `wanted`, and answers what it says was not done. */
async function notesAre(wanted) {
  await page.waitFor(APP, `the notes ${wanted}`, (wanted) => JSON.stringify([...document.querySelectorAll(".cv-note .cv-text")].map((note) => note.textContent).sort()) === JSON.stringify(wanted), wanted);
  return page.call(APP, () => [...document.querySelectorAll(".cv-notices li")].map((said) => said.textContent));
}

/** What is said to the Aqua to be found again: noted by it, and remembered of its person. */
const NOTE = "The lilacs bloom in May";
const SAID = "We planted the orchard in April";
/** What is written from each chat, and to Discord's bot while nobody listens. */
const HELLO = { Telegram: "Hello from my phone", Discord: "Hello from Discord", WhatsApp: "Hello from WhatsApp" };
const MEANWHILE = "Written while nobody listened";
const AFTERWARDS = "Written once somebody did";
const WRITES = { Telegram: home.telegram, Discord: home.discord, WhatsApp: home.whatsapp };
/** Where the bot of each chat app speaks, to whom and by which token, and its words in what it sends there. */
const BOTS = {
  Telegram: { host: "api.telegram.org", path: "/bot{}/sendMessage", token: TELEGRAM, reads: ({ chat_id, text }) => [chat_id, text], whom: 4729 },
  Discord: { host: "discord.com", path: "/api/v10/channels/1300000000000000004/messages", token: DISCORD, reads: ({ content }) => [undefined, content], whom: undefined },
  WhatsApp: { host: "graph.facebook.com", path: "/v27.0/100000000000002/messages", token: WHATSAPP, reads: ({ to, text }) => [to, text.body], whom: "+12025550143" },
};
/** All the bot of `app` said there, which was all said to the one it is paired with and by its own token. */
async function spoken(app) {
  const { host, path, token, reads, whom } = BOTS[app];
  return (await home.asked())
    .filter((request) => request.host === host && request.path !== "/bot{}/getUpdates")
    .map((request) => {
      const [to, words] = reads(request.body);
      assert.deepEqual([request.method, request.path, request.credential, to], ["POST", path, sha256(token), whom]);
      return words;
    });
}
/** Waits for the Aqua's answer to `text` in `app`: said to the model once, asked of it once, and answered there once. */
async function answeredIn(app, text) {
  const answers = async () => (await spoken(app)).filter((words) => words === `You said: ${text}`).length;
  await until(`the Aqua's answer in ${app}`, async () => (await answers()) > 0, 60_000);
  const told = (await model()).map(({ body }) => body.input.filter(({ role }) => role === "user").map(({ content }) => content[0].text));
  const times = Math.max(...told.map((said) => said.filter((words) => words === text).length));
  assert.deepEqual([times, told.filter((said) => said.at(-1) === text).length, await answers()], [1, 1, 1]);
}
/** Sends the code from `app`, which its bot answers first of all, and then a message, by `writes`. */
async function talks(app, { code }, writes = WRITES[app]) {
  await WRITES[app](code);
  await until(`the word of the bot in ${app} that the chat is paired`, async () => (await spoken(app)).length > 0);
  await writes(HELLO[app]);
  await answeredIn(app, HELLO[app]);
  const [paired, ...rest] = await spoken(app);
  assert.match(paired, new RegExp(`^This chat is connected to this CYFR\\. .* ${app} can read every message`));
  assert.deepEqual(rest, [`You said: ${HELLO[app]}`]);
}
/** Each socket to Discord's Gateway: where, by which token, and the session it began or went on with, and from where on. */
const sockets = async () => (await home.asked()).filter(({ host }) => host.endsWith(".discord.gg")).map(({ host, path, credential, body: { op, session_id, seq } }) => [host, path, credential, op, session_id, seq]);

// ── the secrets ───────────────────────────────────────────────

/** What every part of the home knows: the search that finds it looks in the right place. */
const known = { "the home's id": Buffer.from(HOME) };

/** Fails unless all the memory of `role` was read, and holds what is known and nothing of `wanted`. */
async function holdsNone(role, wanted = secrets) {
  const seen = await home.memory(role, { ...wanted, ...known });
  assert.ok(seen.whole, `all of its memory was read: ${JSON.stringify(seen)}`);
  holds(`the memory of ${role}`, seen.found, Object.keys(known));
  return seen;
}

try {
  const users = Object.fromEntries(await Promise.all(Object.keys(USERS).map(async (role) => [role, await home.users(role)])));
  for (const [role, user] of Object.entries(USERS)) assert.deepEqual(users[role], [user, user, user, user], role);

  // ── 1. setting the home up ──────────────────────────────────
  const { keys } = JSON.parse(await readFile(new URL("../../contracts/vectors/directory_wire.json", import.meta.url), "utf8"));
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
  await page.waitFor(APP, "the thread view", () => document.querySelector(".composer textarea") !== null);
  assert.equal(carried().filter(({ t }) => t === "ready").length, 1);
  step("a passkey sets the home up by its operator's link: the session is a cookie no script reads, /sync says ready, and the application is mounted");

  // ── 2. a model's key ────────────────────────────────────────
  await store("api_key", "OpenAI", KEY, "api.openai.com");
  const puts = () => carried().filter(({ sent, op }) => sent && op === "vault.put");
  assert.deepEqual(puts().map(({ confirmation }) => typeof confirmation), ["undefined", "string"], "put once for its card, and once with it signed");
  holds("what the socket carried", heldIn(frames(), secrets), []);
  step("a model's key is sealed in the kernel, signed for and kept by the teller, and no frame of the socket held it");

  await usesKey("OpenAI");
  const adds = carried().filter(({ sent, op }) => sent && op === "crew.set");
  const brain = { model: { reagent: "r:local.openai", model: "gpt-5.2" } };
  assert.deepEqual(adds.map(({ args: { title, seen, brain } }) => ({ title, seen, brain })), [{ title: "OpenAI", seen: 0, brain }]);
  const roles = carried().filter(({ sent, op }) => sent && op === "crew.make_aqua");
  assert.deepEqual(roles.map(({ args, confirmation }) => [args, confirmation]), [[{ name: adds[0].args.name }, undefined]], "the first of a crew is the Aqua with nobody asked: the home is asked once whether they are, since another screen may have added one first");
  step("one press on Today has their Aqua use that key: the first of their crew is added, and is their Aqua");

  // ── 3. a message, and the key let go ────────────────────────
  const hello = await ask("Hello there");
  await answer("Use a credential", "Allow once");
  assert.deepEqual(outcome(await ended(hello)), answered("You said: Hello there"));
  await comesToShow(["mine", "Hello there"], ["theirs", "You said: Hello there"]);
  assert.equal((await shown()).length, 2);
  assert.equal(await page.call(APP, () => document.querySelector(".said li.theirs").getAttribute("data-by")), "OpenAI", "over an answer stands the name of who answered, and nothing more");
  const [first, ...more] = await model();
  assert.deepEqual([first.method, first.path, first.credential, first.body.model, more.length], ["POST", "/v1/responses", sha256(KEY), brain.model.model, 0]);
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
    during ??= await holdsNone("cyfrd");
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

  const late = await stop();
  assert.deepEqual(late.ok, { idle: {} });
  assert.deepEqual(outcome(turns().at(-1)), answered("You said: And on"));
  await comesToShow(["theirs", "You said: And on"]);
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

  // ── 5. a reagent that calls the web ─────────────────────────
  const [{ ok: forecast }] = await Promise.all([
    askFor("Look up the weather in Paris", "run-start"),
    answer("Send a request", "Allow once"),
  ]);
  assert.equal(forecast.status, 200);
  const { current_condition: [weather], nearest_area: [area] } = JSON.parse(Buffer.from(forecast.body, "base64"));
  assert.deepEqual([area.areaName[0].value, area.country[0].value, weather.temp_C, weather.weatherDesc[0].value], ["Paris", "France", "18", "Partly cloudy"]);
  const forecasts = (await home.asked()).filter(({ host }) => host === "wttr.in");
  assert.deepEqual(forecasts.map(({ method, path, credential }) => [method, path, credential]), [["GET", "/Paris?format=j1", null]]);
  step("the thread's Aqua asks the web reagent for weather, and Locus reaches its address after the person allows the request");

  // ── 6. what the Aqua itself does, and a card it asks with ───
  const offered = Object.fromEntries((await model()).at(-1).body.tools.map(({ name, parameters }) => [name, parameters]));
  const needs = Object.entries({ put_tiles: ["tiles"], "note-add": ["body"], "memory-recall": ["about"] });
  assert.deepEqual(needs.map(([tool]) => [tool, offered[tool]?.required]), needs);
  const { added } = await askFor(`Keep a note: ${NOTE}`, "note-add");
  assert.equal(typeof added.note, "string");
  await clickAppButton(".rail button", "Settings");
  await clickAppButton(".sections button", "Your Aqua");
  await page.waitFor(APP, "the note among the person's own", (note) => [...document.querySelectorAll(".row")].some((row) => row.textContent.includes(note) && row.textContent.includes("your Aqua")), NOTE);
  await clickAppButton(".thread-link", "Today");
  assert.deepEqual(outcome(await ended(await ask(SAID))), answered(`You said: ${SAID}`));
  step("the model is told what each tool takes, by a schema it calls it by; it keeps a note, which is among its person's own");

  const question = "Which day do we meet?";
  const { put } = await askFor(`Ask me: ${question}`, "put_tiles");
  assert.equal(typeof put.tiles[0].tile, "string");
  await page.waitFor(APP, "the tile", says, "li.tile h3", question);

  const { applied } = await askFor(`Draw a meeting form: ${question}`, "canvas-apply");
  assert.ok(applied.revision > 0);
  const choices = ["Monday", "Tuesday"];
  assert.deepEqual(await meetingForm(question), { choices, acted: "" });
  const before = turns().length;
  const sentBefore = carried().length;
  await page.call(APP, () => document.querySelector(".cv-form[data-node=meeting] input[data-key='day.1']").click());
  assert.equal(await page.call(APP, click, ".cv-form[data-node=meeting] button.send", "Send"), true);
  const submitted = await until("the canvas act answered", () => {
    const messages = carried().slice(sentBefore);
    const call = messages.find(({ sent, op }) => sent && op === "canvas.act");
    const reply = call && messages.find(({ sent, t, id }) => !sent && t === "ret" && id === call.id);
    return reply && { call, reply };
  });
  assert.equal(submitted.call.args.node, "meeting");
  assert.deepEqual(submitted.call.args.did, { sent: [{ key: "day", value: { picked: [1] } }] });
  assert.deepEqual(submitted.reply.ok, { acted: { revision: applied.revision + 1, told: true } });
  assert.equal(carried().slice(sentBefore).filter(({ sent, op }) => sent && op === "canvas.act").length, 1);

  await page.call(APP, click, ".tabs button", "Messages");
  await until("a turn for the submitted form", () => turns().length > before);
  const sentForm = outcome(await ended(before));
  assert.deepEqual(sentForm.states, ["answered"]);
  assert.equal(sentForm.replies.length, 1);
  assert.match(sentForm.replies[0], /sent the form "Which day do we meet\?" on this thread's canvas\. You drew it, as the item "meeting"\. They answered:\n"Day": \["Tuesday"\]$/);
  step("Aqua puts a tile in the thread and draws a form on its canvas. One submission is recorded and wakes Aqua with the person's choice");

  // Notes of their own, and the last of them removed. Each press of Undo takes back one thing, the last first: the note comes back, and then goes as it came.
  await page.call(APP, click, ".tabs button", "On the canvas");
  const notes = ["Bring the plans", "Call the mill", "Order the glue"];
  for (const [nth, note] of notes.entries()) {
    await clickAppButton(".cv-add > summary", "Add a note");
    await page.call(APP, () => document.querySelector(".cv-add textarea").focus());
    await page.type(note);
    await clickAppButton(".cv-add button", "Add");
    await notesAre(notes.slice(0, nth + 1));
    await page.call(APP, () => void (document.querySelector(".cv-add").open = false));
  }
  const line = await page.call(APP, (last) => {
    const note = [...document.querySelectorAll(".cv-note")].find((made) => made.textContent.includes(last));
    const { left, top, width, height } = note.getBoundingClientRect();
    return { x: left + width / 2, y: top + height / 2 };
  }, notes[2]);
  await clickAppAt(line, notes[2]);
  await page.waitFor(APP, "the note picked out", (last) => document.querySelector(".cv-note.cv-picked")?.textContent.includes(last), notes[2]);
  await clickAppButton(".cv-note.cv-picked .cv-remove", "Remove");
  await notesAre(notes.slice(0, 2));
  for (const left of [3, 2, 1, 0]) {
    await page.waitFor(APP, "Undo to be pressed", () => !document.querySelector(".cv-undo").disabled);
    await clickAppButton(".cv-undo", "Undo");
    assert.deepEqual(await notesAre(notes.slice(0, left)), [], "nothing is said to be left");
  }
  assert.equal(await page.call(APP, says, ".cv-form[data-node=meeting] h3", question), true);
  await page.call(APP, click, ".tabs button", "Messages");
  step("Undo, pressed again and again, brings back a note that was removed and then takes back each that was added, the last first");

  // ── 7. chats ────────────────────────────────────────────────
  await store("chat", "Telegram bot", TELEGRAM, "api.telegram.org");
  await talks("Telegram", await pair("Telegram", "Telegram bot"));
  step("a chat is paired by its code and told so, and a message from it is answered there, the token placed in the path by the teller");

  await store("chat", "Discord bot that cannot listen", DISCORD, "discord.com");
  const cards = () => carried().filter(({ t, data }) => t === "ev" && data.verdicts).length;
  const raised = cards();
  await asksToPair("Discord", "Discord bot that cannot listen");
  const lacks = await until("why it is not paired", () => page.call(KERNEL, () => document.querySelector("dialog.form[open] .status")?.textContent));
  assert.match(lacks, /^Discord needs the bot's token sent as socket \/d\/token \+ authorization: Bot \{\} by GET to gateway\.discord\.gg and \*\.discord\.gg at the path \/, and this credential isn't allowed to\./);
  // Each page numbers its calls from the first.
  const asked = carried().findLast(({ sent, op }) => sent && op === "channel.pair");
  const { refusal } = carried().findLast(({ sent, t, id }) => !sent && t === "ret" && id === asked.id);
  assert.deepEqual([refusal.class, refusal.reason], ["invalid_argument", "bot_destination_mismatch"]);
  assert.deepEqual([await page.call(KERNEL, () => document.querySelector("dialog.system").open), cards()], [false, raised]);
  await page.call(KERNEL, click, "dialog.form button", "Cancel");
  step("a bot whose token may not go where its app has it go is not paired: the form says what is lacking, and nobody is asked to sign");

  await store("chat", "Discord bot", DISCORD, "discord.com, *.discord.gg", "GET, POST");
  const paired = await pair("Discord", "Discord bot");
  // What is written before a bot listens at all is told to nobody.
  await until("the bot listening on Discord", async () => (await sockets()).length > 0);
  await talks("Discord", paired);
  const { number } = await home.discord(MEANWHILE, { closing: 4000 });
  await answeredIn("Discord", MEANWHILE);
  // Had it come again, that would have been before this.
  await home.discord(AFTERWARDS);
  for (const text of [AFTERWARDS, MEANWHILE]) await answeredIn("Discord", text);
  assert.deepEqual(await sockets(), [
    ["gateway.discord.gg", "/?v=10&encoding=json", sha256(DISCORD), 2, undefined, undefined],
    ["gateway-slice.discord.gg", "/?v=10&encoding=json", sha256(DISCORD), 6, "slice-session", number - 1],
  ]);
  step("a bot on Discord listens on a socket the teller put its token into; closed, its session goes on where it said to, and what was written meanwhile is answered once");

  await store("chat", "WhatsApp bot", WHATSAPP, "graph.facebook.com");
  await store("signing", "WhatsApp app", SIGNS);
  const { code, address, word: given } = await pair("WhatsApp", "WhatsApp bot", "WhatsApp app");
  Object.assign(word, inventory({ "verify token": given }));
  assert.match(address, /^https:\/\/home\.test\/chat\/whatsapp\/std_[0-9a-f-]{36}$/);
  assert.equal((await home.subscribes({ address, word: "another", secret: SIGNS })).status, 401);
  assert.deepEqual(await home.subscribes({ address, word: given, secret: SIGNS }), { status: 200, said: "1158201444" });
  await talks("WhatsApp", { code }, async (text) => {
    // Signed by anybody else, the same is nobody's.
    assert.equal((await home.whatsapp(text, { forged: true })).status, 401);
    assert.equal((await home.whatsapp(text)).status, 200);
  });
  step("WhatsApp's posts are taken at the address and by the word its person was shown, each signed with the app's secret; what somebody else signed is refused and answered by nobody");

  // ── 8. custody ──────────────────────────────────────────────
  holds("what the socket carried", heldIn(frames(), secrets), []);
  const world = await home.memory("world", { ...secrets, ...word });
  for (const name of [...Object.keys(SECRETS), "verify token"]) assert.ok(world.found.includes(`${name} as it is`), `the search finds the ${name} where it was sent`);
  const after = await holdsNone("cyfrd");
  const locus = await holdsNone("locus", { ...secrets, ...word });
  step(`all ${after.mapped} bytes of cyfrd's memory hold none of the ${Object.keys(SECRETS).length} secrets, nor did the ${during.mapped} it had with a request under way, nor do Locus's ${locus.mapped}; the world's hold them all`);

  const said = Object.fromEntries(Object.entries(HELLO).map(([app, text]) => [`what was said on ${app}`, Buffer.from(text)]));
  const wanted = { ...secrets, ...word, ...said };
  const files = await home.folder();
  holds("the home's folder, open,", heldIn(files, wanted), Object.keys(said));
  for (const file of ["./home.db", "./home.db-wal"]) assert.ok(files.includes(`${file}\0`), `${file} was searched`);
  assert.equal(await home.stop(), 0);
  holds("the home's folder, closed,", heldIn(await home.folder(), wanted), Object.keys(said));
  const logs = Object.fromEntries(await Promise.all(PARTS.map(async (role) => [role, await home.log(role)])));
  for (const [role, log] of Object.entries(logs)) holds(`the log of ${role}`, heldIn(log, wanted), []);
  step(`none is in the ${files.length} bytes of its folder, home.db and its log among them, open or closed, nor in what any part wrote; nor is the word the home made for Meta`);

  // ── the same home, opened again ─────────────────────────────
  await home.start();
  await home.says("cyfrd", '"t":"ready"', 2);
  await page.waitFor(KERNEL, "the socket back", () => document.querySelector("header p").textContent === "");
  const again = await ask("Are you still there?");
  assert.deepEqual(outcome(await ended(again)), answered("You said: Are you still there?"));
  for (const [app, writes] of Object.entries(WRITES)) {
    await writes(`And on ${app}?`);
    await answeredIn(app, `And on ${app}?`);
  }
  // Nothing from before was answered again.
  for (const [app, text] of [...Object.entries(HELLO), ["Discord", MEANWHILE]]) await answeredIn(app, text);
  assert.deepEqual((await sockets()).slice(2).map(([host, , , op, session]) => [host, op, session]), [["gateway-slice.discord.gg", 6, "slice-session"]]);
  step("the home ends with 0 when it is asked to and opens again: the same page and the same chats go on with it, Discord's in the session it had");

  const restoredForm = await meetingForm(question);
  assert.deepEqual(restoredForm.choices, choices);
  assert.match(restoredForm.acted, /used by 1 person/);
  assert.equal(await page.call(APP, click, ".cv-form[data-node=meeting] button.cv-all", "All"), true);
  await page.waitFor(APP, "Tuesday as the recorded choice", () => document.querySelector(".cv-acts li")?.textContent.endsWith("Sent: Day = Tuesday"));
  await page.call(APP, click, ".cv-acts button", "Close");
  await page.call(APP, click, ".tabs button", "Messages");
  const { recalled } = await askFor("What do you remember of orchard", "memory-recall");
  assert.ok(recalled.memories.some(({ kind, text }) => kind === "person" && text === SAID), "what was said before the home closed is remembered");
  step("the canvas shows who answered Tuesday, and Aqua recalls what was said before the home closed");

  assert.equal(await home.stop(), 0);
  const status = (await home.log("cyfrd")).toString().split("\n").filter((line) => line.startsWith('{"t":')).map((line) => JSON.parse(line));
  // It says that it rests where nobody comes for a while, as before a browser that is slow to open, and that it is at work again. Whatever else it says is held to.
  const steps = status.filter(({ t }) => t !== "idle" && t !== "busy");
  assert.deepEqual(steps.map(({ t, generation }) => (t === "exit" ? [t, generation] : [t])), [["ready"], ["exit", 1], ["ready"], ["exit", 2]]);

  await home.rested();

  // A browser's request for an icon and the socket's tries while the home was closed.
  const expected = /favicon\.ico|WebSocket connection|ERR_CONNECTION|502/;
  // Each by its kind, where it was, and after which step: without what an address was asked, which may be a word somebody was given.
  const own = page.troubles.flatMap((trouble, nth) =>
    expected.test(trouble) ? [] : [`after step ${troubled.filter((count) => count <= nth).length}: ${trouble.split("\n")[0].replace(/[?#]\S+/g, "")}`]);
  assert.equal(own.length, 0, `errors of Prism's own: ${own.join("; ")}`);
  console.log(`\n${passed.length} steps passed`);
} catch (why) {
  console.error(`\nFAILED after ${passed.length} steps`);
  fails(why);
  // How many, and nothing read of them: one that does not read is as likely why.
  const sent = page.carried.filter((frame) => frame.sent).length;
  console.error(`the page had ${page.troubles.length} troubles, and its socket carried ${sent} frames out and ${page.carried.length - sent} in`);
  for (const role of PARTS) console.error(await home.report(role, { ...secrets, ...word }).catch(String));
} finally {
  await ends();
}
