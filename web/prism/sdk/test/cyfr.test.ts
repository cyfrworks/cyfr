// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { CyfrError, type Page, connect } from "../src/cyfr.ts";

/** A page whose parent is `parent`, and what posts a message to it. */
function page() {
  const parent = {};
  let heard: (event: MessageEvent) => void = () => {};
  let late: () => void = () => {};
  const window: Page = { parent, addEventListener: (_type, listener) => void (heard = listener) };
  const cyfr = connect(window, (_ms, run) => void (late = run));
  const post = (source: unknown, data: unknown, ports: MessagePort[]) => heard({ source, data, ports } as unknown as MessageEvent);
  return { cyfr, parent, post, late: () => late() };
}

function next(port: MessagePort): Promise<unknown> {
  return new Promise((resolve) => {
    port.addEventListener("message", (event) => resolve(event.data), { once: true });
    port.start();
  });
}
const settle = () => new Promise((resolve) => setImmediate(resolve));

test("what a page asks before its port comes is sent once it does, in order", async () => {
  const { cyfr, parent, post } = page();
  const { port1: kernel, port2: frame } = new MessageChannel();
  cyfr.ready();
  const answer = cyfr.invoke("r:local.http:2.0.4", "api#fetch", { url: "https://wttr.in/Paris?format=j1" });
  assert.equal(cyfr.frame, null);

  post(parent, { cyfr: "port", frame: "frm_01a09fee-045b-770b-b745-a62792bb8798" }, [frame]);
  assert.equal(cyfr.frame, "frm_01a09fee-045b-770b-b745-a62792bb8798");
  assert.deepEqual(await next(kernel), { t: "verb", verb: "ready", args: {} });
  assert.deepEqual(await next(kernel), {
    t: "invoke",
    id: 1,
    ref: "r:local.http:2.0.4",
    fn: "api#fetch",
    args: { url: "https://wttr.in/Paris?format=j1" },
  });

  kernel.postMessage({ t: "result", id: 1, ok: { ok: { status: 200, body: "e30=" } } });
  assert.deepEqual(await answer, { ok: { status: 200, body: "e30=" } });
  kernel.close();
});

test("a port is taken from the parent alone, and only the first", async () => {
  const { cyfr, parent, post } = page();
  const stranger = new MessageChannel();
  const first = new MessageChannel();
  const second = new MessageChannel();

  post({}, { cyfr: "port" }, [stranger.port2]);
  post(parent, { cyfr: "other" }, [stranger.port2]);
  post(parent, { cyfr: "port" }, []);
  post(parent, { cyfr: "port" }, [first.port2]);
  post(parent, { cyfr: "port" }, [second.port2]);

  cyfr.title("Weather");
  assert.deepEqual(await next(first.port1), { t: "verb", verb: "title", args: { title: "Weather" } });
  let strayed = false;
  for (const port of [stranger.port1, second.port1]) port.onmessage = () => void (strayed = true);
  await settle();
  assert.equal(strayed, false);
  for (const channel of [stranger, first, second]) channel.port1.close();
});

test("a refusal rejects as a CyfrError, and events reach their own call", async () => {
  const { cyfr, parent, post } = page();
  const { port1: kernel, port2: frame } = new MessageChannel();
  post(parent, { cyfr: "port" }, [frame]);

  const events: object[] = [];
  const heard = cyfr.invoke("r:local.http:2.0.4", "api#fetch", {}, { onEvent: (event) => events.push(event) });
  const refused = cyfr.invoke("r:local.other:1.0.0", "api#run");
  kernel.postMessage({ t: "event", id: 1, event: { type: "execution.started" } });
  kernel.postMessage({ t: "event", id: 2, event: { type: "stray" } });
  kernel.postMessage({ t: "event", id: 9, event: { type: "nobody's" } });
  kernel.postMessage({
    t: "result",
    id: 2,
    refusal: { class: "forbidden", reason: "undeclared", message: "This tincture does not name that reagent.", stage: "may" },
  });
  kernel.postMessage({ t: "result", id: 1, ok: 7 });

  await assert.rejects(refused, (error: unknown) => {
    assert.ok(error instanceof CyfrError);
    assert.deepEqual([error.message, error.code, error.stage], ["This tincture does not name that reagent.", "forbidden", "may"]);
    return true;
  });
  assert.equal(await heard, 7);
  assert.deepEqual(events, [{ type: "execution.started" }]);
  kernel.close();
});

test("a call that names no reagent, or hears with no function, is refused unsent", async () => {
  const { cyfr } = page();
  for (const call of [
    () => cyfr.invoke(7 as unknown as string, "api#fetch"),
    () => cyfr.invoke("r:local.http:2.0.4", "api#fetch", [] as unknown as object),
    () => cyfr.invoke("r:local.http:2.0.4", "api#fetch", {}, { onEvent: "loud" as unknown as () => void }),
  ]) {
    await assert.rejects(call(), { code: "invalid_argument" });
  }
});

test("a page no port came to is no frame", async () => {
  const { cyfr, parent, post, late } = page();
  const waiting = cyfr.invoke("r:local.http:2.0.4", "api#fetch");
  late();
  await assert.rejects(waiting, { code: "no_frame" });
  await assert.rejects(cyfr.invoke("r:local.http:2.0.4", "api#fetch"), { code: "no_frame" });
  const { port1: kernel, port2: frame } = new MessageChannel();
  post(parent, { cyfr: "port" }, [frame]);
  assert.equal(cyfr.frame, null);
  kernel.close();
});
