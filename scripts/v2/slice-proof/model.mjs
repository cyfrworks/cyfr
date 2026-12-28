// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Stands in for api.openai.com: a model that repeats what it is told, by the
// Responses API, streaming. One told to be slow says half and waits to be let
// go on, and one told to be silent waits before it says a thing. One asked
// what it was called with says it, as a careless upstream would, and it comes
// cut in two. Asked for what one of its tools does, it calls that tool, and
// then says what the tool came to.

import { keep } from "./asked.mjs";

/** The answers that wait to be let go on. */
const held = new Set();
/** What a message begins with that asks for a tool: which, and what the rest of the message has it called with. */
const TOOLS = [
  ["Ask me: ", "put_cards", (title) => ({ cards: [{ card_kind: "question", title, asks: "one", choices: ["Monday", "Tuesday"] }] })],
  ["Look up the weather in ", "run-start", (city) => ({
    entry: "r:local.http:2.0.4", function: "api#fetch", input: { url: `https://wttr.in/${encodeURIComponent(city)}?format=j1` },
  })],
  ["Draw a meeting form: ", "canvas-apply", (title) => ({
    base: 0,
    ops: [{ add: { node: "meeting", is: { form: {
      title,
      send: "Send",
      fields: [{ key: "day", label: "Day", asks: "one", choices: ["Monday", "Tuesday"], needed: true }],
    } } } }],
  })],
  ["Keep a note: ", "note-add", (body) => ({ body })],
  ["What do you remember of ", "memory-recall", (about) => ({ about })],
];
const usage = { input_tokens: 12, output_tokens: 7, input_tokens_details: { cached_tokens: 0 } };
let calls = 0;

const halves = (text) => [text.slice(0, Math.ceil(text.length / 2)), text.slice(Math.ceil(text.length / 2))];

/** What the tools that were called last came to, each by its name, where that is what the model is told now. */
function came(input) {
  const results = input.slice(input.findLastIndex(({ type }) => type !== "function_call_output") + 1);
  const name = (id) => input.find(({ type, call_id }) => type === "function_call" && call_id === id).name;
  return results.map(({ call_id, output }) => `${name(call_id)} came to ${output}`);
}

/** The one thing the model answers `text` with, in the pieces it comes in. */
function answers(input, text, key) {
  const results = came(input);
  const [words, name, args] = (results.length === 0 && TOOLS.find(([words]) => text.startsWith(words))) || [];
  if (name) {
    const written = JSON.stringify(args(text.slice(words.length)));
    const id = ++calls;
    return { item: { type: "function_call", id: `fc_${id}`, call_id: `call_${id}`, name, arguments: written, status: "completed" }, pieces: halves(written) };
  }
  const pieces = text.includes("What key") ? ["You called me with ", key, "."] : halves(results.join("\n") || `You said: ${text}`);
  return { item: { type: "message", id: "msg_1", role: "assistant", content: [{ type: "output_text", text: pieces.join("") }] }, pieces };
}

export async function model(request, response, body) {
  const key = (request.headers.authorization ?? "").replace("Bearer ", "");
  const about = keep("api.openai.com", request, request.url, key, body);
  const { input } = about.body;
  const [{ text }] = input.filter(({ role }) => role === "user").at(-1).content;
  const { item, pieces } = answers(input, text, key);
  if (text.includes("silently") && !(await letGoOn(about, response))) return;
  response.writeHead(200, { "content-type": "text/event-stream", "x-seen": `it was ${key}` });
  /** One event, in two pieces: cut inside the key where it holds it. */
  const say = async (type, data) => {
    const event = `event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`;
    const cut = event.includes(key) ? event.indexOf(key) + Math.floor(key.length / 2) : Math.floor(event.length / 2);
    response.write(event.slice(0, cut));
    await new Promise((resolve) => setTimeout(resolve, 2));
    response.write(event.slice(cut));
  };
  const isCall = item.type === "function_call";
  await say("response.created", { response: { status: "in_progress" } });
  await say("response.output_item.added", { output_index: 0, item: { ...item, status: "in_progress", ...(isCall ? { arguments: "" } : { content: [] }) } });
  for (const [at, delta] of pieces.entries()) {
    if (at === 1 && text.includes("slowly") && !(await letGoOn(about, response))) return;
    await say(isCall ? "response.function_call_arguments.delta" : "response.output_text.delta", { item_id: item.id, output_index: 0, ...(isCall ? {} : { content_index: 0 }), delta });
  }
  await say("response.output_item.done", { output_index: 0, item });
  await say("response.completed", { response: { status: "completed", model: about.body.model, output: [item], usage } });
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

/** Lets every answer that waits go on. */
export function release() {
  for (const resolve of [...held]) if (held.delete(resolve)) resolve(true);
}
