// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// contracts/vectors/host_bridge.json, replayed through the kernel as the
// CYFR app's host replays it: what the application may say to its host, and
// what it is told. `framing` and `generations` are a native host's: here
// bytes are handed over with the message they are in, and one page is one
// home's for as long as it is there.

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { mock, test } from "node:test";

import { may } from "../src/allow.ts";
import { savedAs, weighs } from "../src/app.ts";
import { GUARD_MS } from "../src/guard.ts";
import { LIMITS, type ToHost, fault, faults, isWithinAPick, readToHost } from "../src/wire/port.ts";
import { bridged } from "./bridged.ts";
import { type FakeElement, type Json, settle, until, send } from "./fakes.ts";

const vector: Json = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/host_bridge.json", import.meta.url), "utf8"));
const enveloped = (msg: unknown, epoch = 1) => ({ epoch, msg });

test("a host counts and refuses as the vector says, and knows of no reason but those", () => {
  assert.deepEqual(Object.keys(vector).sort(), ["answers", "catalog", "comment", "exchanges", "framing", "generations", "homes", "limits", "malformed", "picks", "refusals", "saves", "sites", "sizes", "taken", "unread"]);
  assert.deepEqual(LIMITS, vector.limits);
  assert.deepEqual(
    faults().map((reason) => ({ reason, class: fault(reason).class })),
    vector.refusals.map(({ reason, class: cls }: Json) => ({ reason, class: cls })),
  );
  for (const { reason, message } of vector.refusals) if (message !== undefined) assert.equal(fault(reason).message, message, reason);
  for (const [name, { kernel_only, door }] of Object.entries<Json>(vector.catalog.operations)) assert.deepEqual([may("operations", name), may("http", name)], [!kernel_only, door === "http"], name);
  for (const [name, { kernel_only }] of Object.entries<Json>(vector.catalog.streams)) assert.equal(may("streams", name), !kernel_only, name);
  for (const { why, sizes, handed_over } of vector.picks) assert.equal(isWithinAPick(sizes), handed_over, why);
  for (const { path, name, size, weighs: says } of vector.saves) assert.deepEqual([savedAs(path), weighs(size)], [name, says], path);
  for (const { url, site } of vector.sites) {
    assert.notEqual(typeof readToHost(enveloped({ t: "host", id: 1, act: "open_link", arg: url }), 1), "string", url);
    assert.equal(new URL(url).host, site);
  }
});

test("a malformed message never claims its number, even where the port can answer it", () => {
  for (const { why, msg } of vector.taken) assert.deepEqual(readToHost(enveloped(msg), 1), msg, why);
  const [first] = vector.taken;
  for (const { why, msg } of vector.malformed) {
    const { says, told, sent } = bridged({ malformedCalls: ["message.send"] });
    assert.equal(says(msg), "malformed", why);
    // The number it named is still to be brought.
    assert.equal(says(first.msg), undefined, why);
    const answerable = Number.isSafeInteger(msg?.id) && msg.id > 0;
    const expected = answerable ? [{ t: "ret", id: msg.id, refusal: fault("malformed") }] : [];
    assert.deepEqual([told, sent().length], [expected, 1], why);
  }
});

test("what is no message as a whole says what is wrong with it", () => {
  // A port carries values: a text that spells none is none that comes here.
  const spelled = (text: string): unknown => {
    try {
      return JSON.parse(text);
    } catch {
      return undefined;
    }
  };
  const read = vector.unread.map(({ why, text, refusal }: Json) => {
    const value = spelled(text);
    // A member that is there twice is there once in a value.
    if (why === "a member twice") return value !== undefined;
    assert.equal(readToHost(value, 1), refusal, why);
    return true;
  });
  assert.equal(read.filter(Boolean).length, vector.unread.length);
  // And what a port carries that JSON does not is no part of one.
  const self: Json = {};
  self.self = self;
  const named = Object.assign([1], { name: 1 });
  for (const args of [{ a: undefined }, { a: Number.NaN }, { a: new Date() }, { a: new Map() }, { a: new Uint8Array(1) }, { a: 1n }, { a: "\ud800" }, { a: new Array(4_000_000_000) }, { a: named }]) {
    assert.equal(readToHost(enveloped({ t: "op", id: 1, op: "message.send", args, idem: "k1" }), 1), "malformed", Object.prototype.toString.call(args.a));
  }
  assert.equal(readToHost(enveloped({ t: "op", id: 1, op: "message.send", args: self, idem: "k1" }), 1), "unsendable");
});

test("a message is as large as one may be and no larger", () => {
  const bytes = (value: unknown) => Buffer.byteLength(JSON.stringify(value));
  let spaces = 0;
  for (const { why, msg, fill, refusal } of vector.sizes) {
    const said = enveloped(structuredClone(msg)) as Json;
    const path = (fill.at as string).split("/").slice(1);
    const last = path.pop() as string;
    const holder = path.reduce((held, name) => held[name], said.msg as Json);
    const deepened = (levels: number) => Array.from({ length: levels }).reduce((within) => ({ a: within }), 0 as unknown);
    const depthOf = (value: unknown): number => (typeof value === "object" && value !== null ? 1 + Math.max(0, ...Object.values(value).map(depthOf)) : 0);
    // Spaces before the text are what a text has and a value does not: here, that much is no part of any message.
    if (fill.beside_bytes) {
      spaces++;
      continue;
    }
    if (fill.depth) {
      // As deep as the whole is with nothing in it, and as many more as it takes.
      holder[last] = deepened(fill.depth - depthOf(said));
      assert.equal(depthOf(said), fill.depth, why);
    } else {
      const letter = fill.of ?? "a";
      const more = fill.chars ? fill.chars - [...holder[last]].length : fill.message_bytes ? fill.message_bytes - bytes(said) : fill.args_bytes - bytes(said.msg.args);
      holder[last] += letter.repeat(more);
    }
    const read = readToHost(said, 1);
    assert.equal(typeof read === "string" ? read : undefined, refusal, why);
  }
  assert.equal(spaces, 2);
  // What is beside a large call's arguments is held to as much, here by the longest name and key there are.
  const large = { t: "op", id: 1, op: "message.send", args: { a: "a".repeat(300_000) }, idem: "k1" };
  assert.deepEqual(readToHost(enveloped(large), 1), large);
  assert.equal(readToHost(enveloped({ ...large, more: "a".repeat(LIMITS.beside_bytes) }), 1), "too_large");
});

test("what a request comes to is said under its number, with the bytes that are in it", async (t) => {
  t.after(() => mock.restoreAll());
  for (const { why, msg: asked, ok } of vector.answers as Json[]) {
    // The broker gives out what its hash says: the asset is asked for by the hash of what the vector answers.
    const msg = asked.t === "asset" ? { ...asked, blob: `sha256:${createHash("sha256").update(Buffer.from(ok.bytes.$base64, "base64")).digest("hex")}` } : asked;
    const { says, said, handed, bar, forms, door, document, answer, confirmations } = bridged({ malformedCalls: msg.act === "download" ? ["file.read"] : [] });
    if (ok.state === "signing") mock.method(confirmations, "call", async () => ({ refusal: { class: "confirmation_required", reason: "sign", message: "Sign it.", stage: "fresh", card: "card_01a09fee-045b-770b-b745-a62792bb8701" } }));
    assert.equal(says(msg), undefined, why);
    const answers = (yes: boolean) => {
      // Past the guard of what is asked.
      const now = performance.now();
      mock.method(performance, "now", () => now + GUARD_MS);
      bar.querySelectorAll(msg.act === "open_link" && yes ? "a" : "button").at(yes ? -1 : 0)?.click();
    };
    await settle();
    if (msg.t === "asset") {
      door.asked[0]?.answers(true, { piece: { media: ok.media, size: ok.size, base64: ok.bytes.$base64 } });
      await settle();
    } else if (ok.state) {
      if (ok.state === "closed") forms.end();
      else {
        const dialog = forms.dialog as unknown as FakeElement;
        // What the form filled in itself, its person leaves.
        for (const field of dialog.querySelectorAll("input")) field.value ||= "typed";
        // The form has stood for its guard.
        const stood = performance.now() + GUARD_MS;
        mock.method(performance, "now", () => stood);
        send(dialog);
        if (ok.state === "done") forms.end("done");
      }
    } else if (msg.act === "download") {
      await answer({ ok: { piece: { content: { text: "a" }, revision: 1, size: 1 } } });
      answers(true);
    } else if (msg.act === "pick") {
      answers(true);
      await settle();
      const picker = document.body.querySelectorAll("input")[0] as FakeElement & Json;
      assert.deepEqual([picker.getAttribute("type"), picker.getAttribute("accept"), picker.getAttribute("multiple")], ["file", "", ""]);
      picker.files = (ok.picked ?? []).map(({ name, media, bytes }: Json) => new File([Buffer.from(bytes.$base64, "base64")], name, { type: media }));
      picker.dispatch(ok.picked ? "change" : "cancel");
      await settle();
      assert.deepEqual(document.body.querySelectorAll("input"), []);
    } else answers(!ok.cancelled);
    // A picked file's bytes are read, and an asset's are hashed.
    await until(() => said.length > 0);
    const spelled = structuredClone(said[0]) as Json;
    const bytes: ArrayBuffer[] = [];
    const written = (held: Json) => (bytes.push(held.bytes), (held.bytes = { $base64: Buffer.from(held.bytes).toString("base64") }));
    for (const file of spelled?.msg?.ok?.picked ?? (msg.t === "asset" ? [spelled.msg.ok] : [])) written(file);
    assert.deepEqual([said.length, spelled], [1, { epoch: 1, msg: { t: "ret", id: 1, ok } }], why);
    assert.deepEqual(handed[0]?.map((held) => held.byteLength), bytes.map((held) => held.byteLength), why);
    mock.restoreAll();
  }
});

/** Whether `heard` is `said`: a refusal of the host's own is held to its class and its reason, and its words are the host's. */
function same(heard: Json, said: Json): Json {
  const refusal = said.msg.refusal as Json | undefined;
  if (!refusal || "message" in refusal) return heard;
  const { message, stage, ...rest } = heard.msg.refusal;
  assert.ok(message && stage === "surface");
  return { ...heard, msg: { ...heard.msg, refusal: rest } };
}

test("each exchange goes as the vector says, whatever the application, its home and its host say", async () => {
  for (const { why, steps } of vector.exchanges as Json[]) {
    const { bridge, says, said, sent, home, door, assets, forms } = bridged({ agreed: false, malformedCalls: ["message.send"] });
    /** The socket's number for what the application asked last under each of its own. */
    const carried = new Map<number, number>();
    let read = 0;
    let asset: number | undefined;
    for (const [nth, step] of steps.entries()) {
      const at = `${why}, step ${nth + 1}`;
      let heard: unknown;
      const before = [sent().length, door.count];
      if (step.session !== undefined) bridge.raise(step.session);
      else if (step.agrees) bridge.enable(), assets.connected(true);
      else if (step.shut) bridge.shut(step.shut);
      else if (step.app) {
        heard = says(step.app.msg, step.app.epoch);
        await settle();
        const { t: kind, id } = step.app.msg as ToHost & { id: number };
        if (kind === "asset" && step.gives === "taken") asset = id;
        if ((kind === "op" || kind === "sub") && sent().length > before[0]!) carried.set(id, sent().at(-1)?.id);
        // What is taken is carried to the home, opens a page of the host's own or calls one off, and nothing comes of what is dropped.
        const did = sent().length !== before[0] || door.count !== before[1];
        if (step.gives === "taken" && kind === "host") assert.ok(forms.dialog.open, at);
        else if (step.gives === "taken" && kind === "cancel") assert.ok(asset === id ? door.asked.length === 0 : !forms.dialog.open, at);
        else if (step.gives) assert.equal(did, step.gives === "taken", at);
      } else if (step.home) {
        const { answers, item, ends, ...more } = step.home;
        const id = carried.get(answers ?? item ?? ends) ?? 1_000;
        home.say(answers !== undefined ? { t: "ret", id, ...more } : item !== undefined ? { t: "ev", id, ...more } : { t: "end", id, ...more });
      }
      // What the host did for a request is said once: here its person closes the page. One that was called off, or is answered already, is there no more to come to anything.
      else if (step.host && step.says.length > 0) forms.end(step.host.ok.state);
      await settle();
      assert.equal(heard, step.refusal, at);
      const now = said.slice(read) as Json[];
      read = said.length;
      const expected = (step.browser_says ?? step.says ?? []) as Json[];
      assert.deepEqual(now.map((one, nth) => same(one, expected[nth] ?? { msg: {} })), expected, at);
    }
  }
});
