// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Stands in for everything outside a home that the slice meets, each by its
// own name over HTTPS:
//
//   dir.test          the account directory, with the log of the account the
//                     directory's fixture holds, and the page that account
//                     signs on. Its passkey is the browser's.
//   api.openai.com    a model that repeats what it is told, streaming. One
//                     told to be slow says half and waits to be let go on,
//                     and one told to be silent waits before it says a thing.
//                     One asked what it was called with says it, as a
//                     careless upstream would, and it comes cut in two.
//   api.telegram.org  the Bot API's queue and its sending.
//   wttr.in           a forecast.
//
// The proof steers it on a port of its own, over plain HTTP, and reads from
// it each request it was made: with the SHA-256 of the credential it came
// with, and never the credential. It holds every credential it was given for
// as long as it runs.
//
//   node world.mjs <folder of tls.crt and tls.key> <fixture>

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer as plain } from "node:http";
import { createServer } from "node:https";

const [folder, fixture] = process.argv.slice(2);
const { directory, entries, keys } = JSON.parse(readFileSync(fixture, "utf8"));
const ACCOUNT = "dir.test";
const LOG = [entries["genesis-alice"], entries["add-passkey"]];
const sha256 = (text) => createHash("sha256").update(text).digest("hex");
const PERSON = `per_${sha256(LOG[0])}`;

const credentials = new Set();
/** Each request with something to say of it, in order. */
const asked = [];
/** The model's answers that wait to be let go on. */
const held = new Set();
/** What people sent the bot, and who waits to hear of it. */
const updates = [];
const waiting = new Set();

const json = (response, value, status = 200, more = {}) =>
  response.writeHead(status, { "content-type": "application/json", ...more }).end(JSON.stringify(value));

/** One request, kept as the proof may read it. */
function keep(host, request, path, credential, body) {
  const about = { host, method: request.method, path, credential: null, body: body === "" ? null : JSON.parse(body) };
  if (credential) {
    credentials.add(credential);
    about.credential = sha256(credential);
  }
  asked.push(about);
  return about;
}

// ── the account directory ───────────────────────────────────

/** The account's page: its passkey signs the digest of what the fragment asks, and the answer goes back in the fragment of the page that asked. */
const SIGN = `<!doctype html><html lang="en"><meta charset="utf-8"><title>Sign</title><h1 id="what"></h1><button id="sign">Sign</button><p id="why"></p><script type="module">
const encode = (bytes) => btoa(String.fromCharCode(...new Uint8Array(bytes))).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
const decode = (text) => Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0));
const asked = decode(location.hash.slice(1));
const request = JSON.parse(new TextDecoder().decode(asked));
document.getElementById("what").textContent = request.purpose === "sign_in" ? "Sign in to " + request.audience : request.title;
document.getElementById("sign").onclick = async () => {
  try {
    const { response } = await navigator.credentials.get({
      publicKey: {
        challenge: await crypto.subtle.digest("SHA-256", asked),
        rpId: location.hostname,
        allowCredentials: [{ type: "public-key", id: decode("${keys["alice-passkey"].credential_id}") }],
        userVerification: "required",
      },
    });
    const answer = {
      authenticator_data: encode(response.authenticatorData),
      challenge: request.challenge,
      client_data: encode(response.clientDataJSON),
      credential_id: "${keys["alice-passkey"].credential_id}",
      identifier: "${PERSON}",
      signature: encode(response.signature),
    };
    location.replace(request.return + "#" + encode(new TextEncoder().encode(JSON.stringify(answer))));
  } catch (why) {
    document.getElementById("why").textContent = String(why);
  }
};
</script>`;

function account(request, response) {
  const { pathname, searchParams } = new URL(request.url, directory);
  if (pathname === "/account/sign") return response.writeHead(200, { "content-type": "text/html; charset=utf-8" }).end(SIGN);
  if (pathname !== `/directory/v1/${PERSON}`) return json(response, { error: "not_found" }, 404);
  const from = Number(searchParams.get("after") ?? -1) + 1;
  json(response, { identifier: PERSON, from, next: null, head: `sha256:${sha256(LOG.at(-1))}`, length: LOG.length, entries: LOG.slice(from).map((entry) => JSON.parse(entry)) });
}

// ── the model ───────────────────────────────────────────────

const usage = { input_tokens: 12, output_tokens: 7, input_tokens_details: { cached_tokens: 0 } };

async function model(request, response, body) {
  const key = (request.headers.authorization ?? "").replace("Bearer ", "");
  const about = keep("api.openai.com", request, request.url, key, body);
  const [last] = about.body.input.filter(({ role }) => role === "user").at(-1).content;
  const reply = `You said: ${last.text}`;
  const half = Math.ceil(reply.length / 2);
  const deltas = last.text.includes("What key") ? ["You called me with ", key, "."] : [reply.slice(0, half), reply.slice(half)];
  if (last.text.includes("silently") && !(await letGoOn(about, response))) return;
  response.writeHead(200, { "content-type": "text/event-stream", "x-seen": `it was ${key}` });
  /** One event, in two pieces: cut inside the key where it holds it. */
  const say = async (type, data) => {
    const event = `event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`;
    const cut = event.includes(key) ? event.indexOf(key) + Math.floor(key.length / 2) : Math.floor(event.length / 2);
    response.write(event.slice(0, cut));
    await new Promise((resolve) => setTimeout(resolve, 2));
    response.write(event.slice(cut));
  };
  const message = { type: "message", id: "msg_1", role: "assistant" };
  await say("response.created", { response: { status: "in_progress" } });
  await say("response.output_item.added", { output_index: 0, item: { type: "message" } });
  for (const [at, delta] of deltas.entries()) {
    if (at === 1 && last.text.includes("slowly") && !(await letGoOn(about, response))) return;
    await say("response.output_text.delta", { output_index: 0, content_index: 0, delta });
  }
  await say("response.output_item.done", { output_index: 0, item: message });
  const content = [{ type: "output_text", text: deltas.join("") }];
  await say("response.completed", { response: { status: "completed", model: about.body.model, output: [{ ...message, content }], usage } });
  response.end();
}

/** Waits until the proof lets the model go on, and answers whether it did before it was hung up on. */
async function letGoOn(about, response) {
  about.held = true;
  const released = await new Promise((resolve) => {
    held.add(resolve);
    response.once("close", () => held.delete(resolve) && resolve(false));
  });
  about.held = false;
  about.hung_up = !released;
  return released;
}

// ── the bot ─────────────────────────────────────────────────

const USER = { id: 4729, is_bot: false, first_name: "Alice" };
const CHAT = { id: 4729, type: "private", first_name: "Alice" };
const now = () => Math.floor(Date.now() / 1000);
let messages = 100;

function bot(request, response, body) {
  const [, token, method] = request.url.match(/^\/bot([^/]+)\/(\w+)$/) ?? [];
  const about = keep("api.telegram.org", request, `/bot{}/${method}`, token, body);
  const answer = (result) => json(response, { ok: true, result }, 200, { "x-seen": `it was ${token}` });
  if (method === "sendMessage") return answer({ message_id: ++messages, chat: CHAT, date: now(), text: about.body.text });
  if (method !== "getUpdates") return json(response, { ok: false, error_code: 404, description: "Not Found" }, 404);
  const { offset = 0, timeout = 0 } = about.body;
  const come = () => updates.filter(({ update_id }) => update_id >= offset);
  const tell = () => {
    clearTimeout(over);
    waiting.delete(tell);
    answer(come());
  };
  const over = setTimeout(tell, timeout * 1000);
  response.once("close", () => {
    clearTimeout(over);
    waiting.delete(tell);
  });
  if (come().length > 0) tell();
  else waiting.add(tell);
}

function heard(text) {
  const id = 900 + updates.length;
  updates.push({ update_id: id, message: { message_id: ++messages, from: USER, chat: CHAT, date: now(), text } });
  for (const tell of [...waiting]) tell();
}

// ── the forecast ────────────────────────────────────────────

function forecast(request, response) {
  const { pathname } = new URL(request.url, "https://wttr.in");
  keep("wttr.in", request, request.url, undefined, "");
  json(response, {
    current_condition: [{ temp_C: "18", temp_F: "64", FeelsLikeC: "17", FeelsLikeF: "63", humidity: "60", windspeedKmph: "11", winddir16Point: "NW", weatherDesc: [{ value: "Partly cloudy" }] }],
    nearest_area: [{ areaName: [{ value: decodeURIComponent(pathname.slice(1)) }], country: [{ value: "France" }], region: [{ value: "" }] }],
  });
}

// ── the listeners ───────────────────────────────────────────

const read = async (request) => {
  let body = "";
  for await (const piece of request) body += piece;
  return body;
};
const world = createServer({ cert: readFileSync(`${folder}/tls.crt`), key: readFileSync(`${folder}/tls.key`) }, async (request, response) => {
  const body = await read(request);
  switch (request.headers.host) {
    case ACCOUNT:
      return account(request, response);
    case "api.openai.com":
      return model(request, response, body);
    case "api.telegram.org":
      return bot(request, response, body);
    case "wttr.in":
      return forecast(request, response);
    default:
      return void response.writeHead(421).end();
  }
});
const steering = plain(async (request, response) => {
  const body = await read(request);
  if (request.url === "/telegram") heard(JSON.parse(body).text);
  else if (request.url === "/release") {
    for (const resolve of [...held]) if (held.delete(resolve)) resolve(true);
  }
  json(response, asked);
});
world.listen(443, () => steering.listen(8080, () => process.stdout.write('{"listening":true}\n')));
