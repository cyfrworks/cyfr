// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The far ends of the four transports. A delivery has its own sequence
// number, separate from the identity of the message being delivered.
import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import { setTimeout as sleep } from "node:timers/promises";
import { opened } from "../../tests/slice-proof/websocket.mjs";
import { json } from "../../tests/slice-proof/asked.mjs";
import { confirmed, destination, home, token, until } from "../teller-proof/home.mjs";

const POLL_MS = 250;

function telegram({ hosts, key, record }) {
  const queue = [];
  let next = 1000;
  let polls = 0;
  hosts.set("api.telegram.org", async (req, res, body) => {
    assert.ok(req.url.startsWith("/bot" + key + "/"));
    const args = JSON.parse(body);
    const answer = (result) => json(res, { ok: true, result });
    switch (req.url.split("/").at(-1)) {
      case "getUpdates": {
        polls++;
        // Telegram discards updates acknowledged by a higher offset.
        while (queue.length && queue[0].update_id < (args.offset ?? 0)) queue.shift();
        if (!queue.length) await sleep(POLL_MS);
        return answer(queue);
      }
      case "answerCallbackQuery":
        return answer(true);
      case "sendMessage": {
        const buttons = args.reply_markup?.inline_keyboard.flat().filter((it) => it.callback_data) ?? [];
        const id = record(args.text, buttons.map((it) => [it.text, it.callback_data]));
        return answer({ message_id: id });
      }
      default: assert.fail("unexpected Telegram method");
    }
  });
  return async ({ id, user, group, text, press, inactive }) => {
    const chat = { id: user, type: group ? "group" : "private" };
    const from = { id: user, is_bot: false };
    const event = press ? { callback_query: { id: String(id), from, message: { chat }, data: press } }
      : { message: { message_id: id, chat, from, text } };
    // Let any outstanding long poll finish, then offer the message for
    // three poll intervals. It expires at the stand-in before resumption.
    if (inactive) await sleep(2 * POLL_MS);
    const before = polls;
    const update = { update_id: next++, ...event };
    queue.push(update);
    if (inactive) {
      await sleep(3 * POLL_MS);
      assert.equal(polls, before, "Telegram kept polling");
      assert.ok(queue.pop() === update);
    }
  };
}

function slack({ hosts, outside, key, second, record, track }) {
  let connection;
  let sequence = 0;
  const heard = new Set();
  hosts.set("slack.com", (req, res, body) => {
    if (req.url === "/api/apps.connections.open") {
      assert.ok(req.headers.authorization === "Bearer " + second);
      return json(res, { ok: true, url: "wss://wss.slack.com/link/?ticket=offline" });
    }
    assert.equal(req.url, "/api/chat.postMessage");
    assert.ok(req.headers.authorization === "Bearer " + key);
    const { text, blocks } = JSON.parse(body);
    const buttons = blocks?.find((it) => it.type === "actions")?.elements.filter((it) => it.value) ?? [];
    const ts = record(text, buttons.map((it) => [it.text.text, it.value]));
    json(res, { ok: true, ts: String(ts) });
  });
  outside.on("upgrade", (req, stream, first) => {
    if (req.headers.host !== "wss.slack.com") return;
    track(stream);
    assert.equal(req.url, "/link/?ticket=offline");
    const socket = opened(req, stream, first, {
      heard: ({ envelope_id }) => heard.add(envelope_id),
      over() { if (connection === socket) connection = undefined; },
    });
    socket.say({ type: "hello" });
    connection = socket;
  });
  return async ({ id, user, group, text, press, inactive }) => {
    const socket = inactive ? connection : await until("Slack Socket Mode", () => connection);
    if (!socket) return;
    const channel = (group ? "C" : "D") + user;
    const person = "U" + user;
    const envelope_id = String(++sequence);
    let type = "events_api";
    let payload = { event: { type: "message", channel_type: group ? "channel" : "im", channel, user: person, ts: String(id), text } };
    if (press) {
      type = "interactive";
      payload = { type: "block_actions", channel: { id: channel }, user: { id: person }, actions: [{ value: press, action_ts: String(id) }] };
    } else if (text.startsWith("/")) {
      type = "slash_commands";
      payload = { channel_id: channel, user_id: person, trigger_id: String(id), command: text, text: "" };
    }
    socket.say({ type, payload, envelope_id });
    if (!inactive) await until("Slack acknowledgement", () => heard.has(envelope_id));
  };
}

function discord({ hosts, outside, key, record, track }) {
  let connection;
  let sequence = 0;
  hosts.set("discord.com", (req, res, body) => {
    if (req.url.endsWith("/callback")) return res.writeHead(204).end();
    assert.match(req.url, /^\/api\/v10\/channels\/\d+\/messages$/);
    assert.ok(req.headers.authorization === "Bot " + key);
    const { content, components } = JSON.parse(body);
    const buttons = components?.[0]?.components.filter((it) => it.custom_id) ?? [];
    const id = record(content, buttons.map((it) => [it.label, it.custom_id]));
    json(res, { id: String(id) });
  });
  outside.on("upgrade", (req, stream, first) => {
    if (!["gateway.discord.gg", "gateway-slice.discord.gg"].includes(req.headers.host)) return;
    track(stream);
    const dispatch = (t, d) => socket.say({ op: 0, t, s: ++sequence, d });
    const socket = opened(req, stream, first, {
      heard({ op, d }) {
        if (op === 1) return socket.say({ op: 11, d: null, s: null, t: null });
        assert.ok(d.token === key);
        if (op === 2) dispatch("READY", { session_id: "session", resume_gateway_url: "wss://gateway-slice.discord.gg", user: { id: "100" } });
        else {
          assert.equal(op, 6);
          dispatch("RESUMED", {});
        }
        connection = dispatch;
      },
      over() { if (connection === dispatch) connection = undefined; },
    });
    socket.say({ op: 10, d: { heartbeat_interval: 45000 }, t: null, s: null });
  });
  return async ({ id, user, group, text, press, inactive }) => {
    const dispatch = inactive ? connection : await until("Discord Gateway", () => connection);
    if (!dispatch) return;
    const where = { id: String(id), channel_id: String(user + 1000) };
    const person = { id: String(user) };
    if (press) dispatch("INTERACTION_CREATE", { ...where, type: 3, token: "ack", user: person, data: { custom_id: press } });
    else dispatch("MESSAGE_CREATE", { ...where, type: 0, author: person, content: text, channel_type: 1, ...(group && { guild_id: "12" }) });
  };
}

function whatsapp({ hosts, key, second, record }) {
  const number = "100000000000002";
  hosts.set("graph.facebook.com", (req, res, body) => {
    assert.equal(req.url, "/v27.0/" + number + "/messages");
    assert.ok(req.headers.authorization === "Bearer " + key);
    const { text, interactive } = JSON.parse(body);
    const buttons = interactive?.action.buttons ?? [];
    const id = record(text?.body ?? interactive.body.text, buttons.map(({ reply }) => [reply.title, reply.id]));
    json(res, { messages: [{ id: "wamid." + id }] });
  });
  return async ({ channel, id, user, group, text, press, inactive }) => {
    const sent = press ? { type: "interactive", interactive: { type: "button_reply", button_reply: { id: press } } }
      : { type: "text", text: { body: text } };
    const timestamp = String(Math.floor(Date.now() / 1000));
    const message = { ...sent, id: "wamid." + id, from: "1202555" + user, timestamp, ...(group && { group_id: "friends" }) };
    const value = { metadata: { phone_number_id: number }, messages: [message] };
    const body = JSON.stringify({ object: "whatsapp_business_account", entry: [{ changes: [{ field: "messages", value }] }] });
    const signature = createHmac("sha256", second).update(body).digest("hex");
    const { status, body: answer } = await home.send("POST", "/chat/whatsapp/" + channel, { origin: null, body,
      headers: { "x-hub-signature-256": "sha256=" + signature, "content-type": "application/json" } });
    assert.equal(status, inactive ? 401 : 200);
    if (inactive) assert.equal(JSON.parse(answer).reason, "delivery_refused");
  };
}

const apps = new Map([
  ["telegram", [telegram, destination(["api.telegram.org"]), "/bot{}"]],
  ["slack", [slack, destination(["slack.com"]), "authorization: Bearer {}"]],
  ["discord", [discord, destination(["discord.com", "*.discord.gg"], ["GET", "POST"]), "socket /d/token + authorization: Bot {}"]],
  ["whatsapp", [whatsapp, destination(["graph.facebook.com"]), "authorization: Bearer {}"]],
]);
export const channels = async (who) => (await who.call("channel.list", {})).channels.channels;

export async function pair(ctx, platform) {
  const { alice } = ctx;
  const key = token();
  const second = token();
  const [app, target, placement] = apps.get(platform) ?? [];
  if (typeof app !== "function") assert.fail("Unknown chat platform");
  const store = async (name, value, kind = "chat") =>
    (await alice.stores({ name: platform + " " + name, kind, fields: { value }, ...(kind === "signing" ? {} : { destination: target, placement }) })).entry;
  const args = { platform, bot: await store("bot", key) };
  if (platform === "slack") args.opened_with = await store("opener", second);
  if (platform === "whatsapp") args.signed_with = await store("signature", second, "signing");
  const sent = [];
  const record = (text, buttons) => sent.push({ text, buttons: new Map(buttons) });
  const sockets = new Set();
  let connections = 0;
  const track = (stream) => {
    connections++;
    sockets.add(stream);
    stream.once("close", () => sockets.delete(stream));
  };
  const deliver = app({ ...ctx, key, second, record, track });
  const { unpaired: { code, channel, verify_token } } = await confirmed(alice, "channel.pair", args);
  if (platform === "whatsapp") {
    const query = new URLSearchParams({ "hub.mode": "subscribe", "hub.challenge": "4821", "hub.verify_token": verify_token });
    const { status, body } = await home.send("GET", "/chat/whatsapp/" + channel + "?" + query, { origin: null });
    assert.equal(status, 200);
    assert.equal(body.toString(), "4821");
  }
  let next = 0;
  const send = async (text, { id = ++next, user = 4729, group = false, press, inactive = false } = {}) => {
    await deliver({ channel, id, user, group, text, press, inactive });
    return id;
  };
  // Attempt delivery on any socket still connected at the transition.
  // Losing it and reconnecting must not pass for staying disconnected.
  const blocked = async (reason) => {
    const before = connections;
    await send("While " + reason + " on " + platform, { inactive: true });
    await sleep(3 * POLL_MS);
    assert.equal(sockets.size, 0, platform + " socket still open");
    assert.equal(connections, before, platform + " reconnected");
  };
  const reply = (from, matches) => until(platform + " reply " + matches, () => sent.slice(from).find(({ text }) => matches.test(text)));
  const button = (from) => until(platform + " card", () => sent.slice(from).find(({ buttons }) => buttons.size));
  const status = async () => (await channels(alice)).find((it) => it.channel === channel);
  const update = (patch) => alice.call("channel.update", { channel, ...patch });
  assert.equal((await status()).reason, "unpaired");
  await send(code, { group: true });
  await send("Hello before pairing", { user: 4730 });
  await reply(0, /^This chat isn't connected/);
  assert.equal((await status()).reason, "unpaired");
  await send(code);
  await reply(0, /^This chat is connected/);
  const paired = await status();
  assert.equal(paired.state, "active");
  assert.equal(paired.allow_once, false);
  const at = sent.length;
  await send(code, { user: 4731 });
  await reply(at, /^This chat isn't connected/);
  assert.deepEqual(await status(), paired);
  console.log("ok  one-use pairing", platform);
  return { platform, channel, sent, send, blocked, reply, button, update, status };
}
