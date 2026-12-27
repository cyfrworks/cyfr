// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Stands in for three chat apps, each with one bot and one person who writes
// to it. The proof has the person write; what the bot says is kept with
// whatever else the world is asked, and is answered with the token it came
// with in a header, as a careless upstream would.
//
//   Telegram   the Bot API's queue and its sending, the token in the path.
//   Discord    the REST API, and the Gateway: a session whose events are
//              numbered, over a socket the proof may close. What was said
//              while there was none is said again to whoever resumes, at an
//              address of the session's own.
//   WhatsApp   the Graph API, and Meta's own posts to the address an app was
//              set up with: first asked whether it is that app's, and then
//              signed with the app's secret.

import { createHmac } from "node:crypto";

import { json, keep } from "./asked.mjs";
import { opened } from "./websocket.mjs";

const now = () => Math.floor(Date.now() / 1000);
/** Every message has an id of its own, whichever app it is in. */
let messages = 100;
const echo = (token) => ({ "x-seen": `it was ${token}` });

// ── Telegram ────────────────────────────────────────────────

const USER = { id: 4729, is_bot: false, first_name: "Alice" };
const CHAT = { id: 4729, type: "private", first_name: "Alice" };
/** What people sent the bot, and who waits to hear of it. */
const updates = [];
const waiting = new Set();

export function telegram(request, response, body) {
  const [, token, method] = request.url.match(/^\/bot([^/]+)\/(\w+)$/) ?? [];
  const about = keep("api.telegram.org", request, `/bot{}/${method}`, token, body);
  const answer = (result) => json(response, { ok: true, result }, 200, echo(token));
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

function toTelegram({ text }) {
  const id = 900 + updates.length;
  updates.push({ update_id: id, message: { message_id: ++messages, from: USER, chat: CHAT, date: now(), text } });
  for (const tell of [...waiting]) tell();
}

// ── Discord ─────────────────────────────────────────────────

const CHANNEL = "1300000000000000004";
const ALICE = { id: "1300000000000000003", username: "alice", discriminator: "0", global_name: "Alice" };
const BOT = { id: "1300000000000000002", username: "Aqua", discriminator: "1234", global_name: null, bot: true };
/** Where a session is gone on with: a name of its own below Discord's. */
const RESUMES_AT = "gateway-slice.discord.gg";
/** The bot's session: all that happened in it, each by its number, and the socket that is told of it while there is one. */
const session = { id: "slice-session", events: [], socket: undefined };

/** Something happens in the session, and whoever listens is told. */
function happens(t, d) {
  const event = { op: 0, t, s: session.events.length + 1, d };
  session.events.push(event);
  session.socket?.say(event);
  return event;
}
const written = (content, author) => ({ type: 0, id: String(1310000000000000000n + BigInt(++messages)), channel_id: CHANNEL, channel_type: 1, author, content, timestamp: new Date().toISOString(), edited_timestamp: null, tts: false, pinned: false, mention_everyone: false, mentions: [], mention_roles: [], attachments: [], embeds: [], components: [], flags: 0 });

export function discord(request, response, body) {
  const token = (request.headers.authorization ?? "").replace("Bot ", "");
  const about = keep("discord.com", request, request.url, token, body);
  if (request.method !== "POST" || request.url !== `/api/v10/channels/${CHANNEL}/messages`) return json(response, { code: 10003, message: "Unknown Channel" }, 404);
  const message = written(about.body.content, BOT);
  json(response, message, 200, echo(token));
  // Whoever writes in a chat is told of it as the others there are.
  happens("MESSAGE_CREATE", message);
}

/** One socket to the Gateway: greeted, it begins a session or goes on with the one there is. */
export function gateway(request, stream, first) {
  const { host } = request.headers;
  const plain = (op, d) => socket.say({ op, d, s: null, t: null });
  const heard = ({ op, d }) => {
    if (op === 1) return plain(11, null);
    const { token, ...said } = d;
    keep(host, request, request.url, token, JSON.stringify({ op, ...said }));
    const isNew = op === 2;
    if (!isNew && (host !== RESUMES_AT || said.session_id !== session.id)) return plain(9, false);
    if (isNew) session.events = [];
    else for (const event of session.events) if (event.s > said.seq) socket.say(event);
    session.socket = socket;
    if (isNew) happens("READY", { v: 10, user: BOT, guilds: [], session_id: session.id, resume_gateway_url: `wss://${RESUMES_AT}`, shard: [0, 1], application: { id: "1300000000000000001", flags: 0 } });
    else happens("RESUMED", {});
  };
  const over = () => {
    if (session.socket === socket) session.socket = undefined;
  };
  const socket = opened(request, stream, first, { heard, over });
  plain(10, { heartbeat_interval: 45_000 });
}

/** The person writes to the bot. With `closing`, the socket is closed first, with that code, and nobody is told. Answers the number of what they wrote. */
function toDiscord({ text, closing }) {
  if (closing) {
    session.socket.close(closing);
    session.socket = undefined;
  }
  return { number: happens("MESSAGE_CREATE", written(text, ALICE)).s };
}

// ── WhatsApp ────────────────────────────────────────────────

const NUMBER = "100000000000002";
const PHONE = "12025550143";
/** The app as its owner set it up with Meta: where it is posted to, the word that shows it is theirs, and the secret Meta signs with. */
let app;

export function whatsapp(request, response, body) {
  const token = (request.headers.authorization ?? "").replace("Bearer ", "");
  const about = keep("graph.facebook.com", request, request.url, token, body);
  if (request.method !== "POST" || request.url !== `/v27.0/${NUMBER}/messages`) return json(response, { error: { code: 100, message: "Unsupported request" } }, 404);
  json(response, { messaging_product: "whatsapp", contacts: [{ input: about.body.to, wa_id: PHONE }], messages: [{ id: `wamid.${++messages}` }] }, 200, echo(token));
}

/** Meta is told of an app, and asks its address whether it is that app's. Answers what the address said. */
async function subscribes(told) {
  app = told;
  const asks = new URLSearchParams({ "hub.mode": "subscribe", "hub.challenge": "1158201444", "hub.verify_token": app.word });
  const answer = await fetch(`${app.address}?${asks}`);
  return { status: answer.status, said: await answer.text() };
}

/** The person writes to the number, and Meta posts it: signed with the app's secret, or `forged`, with another. Answers what was said to that. */
async function toWhatsapp({ text, forged }) {
  const message = { from: PHONE, id: `wamid.${++messages}`, timestamp: String(now()), type: "text", text: { body: text } };
  const value = { messaging_product: "whatsapp", metadata: { display_phone_number: "12025550100", phone_number_id: NUMBER }, contacts: [{ profile: { name: "Alice" }, wa_id: PHONE }], messages: [message] };
  const body = JSON.stringify({ object: "whatsapp_business_account", entry: [{ id: "100000000000001", changes: [{ value, field: "messages" }] }] });
  const signature = createHmac("sha256", forged ? "the secret of another app" : app.secret).update(body).digest("hex");
  const { status } = await fetch(app.address, { method: "POST", headers: { "content-type": "application/json", "x-hub-signature-256": `sha256=${signature}` }, body });
  return { status };
}

/** What the proof has happen in each. */
export const happening = { telegram: toTelegram, discord: toDiscord, whatsapp: toWhatsapp, subscribes };
