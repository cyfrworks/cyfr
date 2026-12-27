// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a page asks while it loads, before its port is there: the real SDK
// against the real frame manager, which takes no number twice and none that
// is lower than the one before it.
//
//   node build.mjs && node --test "test/*.test.ts"

import assert from "node:assert/strict";
import { after, test } from "node:test";

import { type FakeElement, fakeDocument, until } from "../kernel/test/fakes.ts";
import { type Cyfr, connect } from "../sdk/src/cyfr.ts";
import { type Json, TinctureHome } from "./tincture-home.ts";

const FRAME = "frm_01a09fee-045b-770b-b745-a62792bb8798";
const canvas = { prefs: { document: { widgets: {} }, revision: 3 }, appearance: { mode: "dark" }, person: { name: null } };
const ends: (() => void)[] = [];
after(() => {
  for (const end of ends) end();
});

/** A frame whose page asks what `ask` does before its port comes. */
function loading<Asked>(ask: (cyfr: Cyfr) => Asked, opened: Json = {}): { asked: Asked; home: TinctureHome } {
  const stage = fakeDocument().createElement("main");
  Object.assign(stage, { clientWidth: 1200, clientHeight: 800 });
  const home = new TinctureHome(stage as unknown as HTMLElement);
  ends.push(() => home.frames.closeAll());
  assert.equal(home.open({ frame: FRAME, path: `/_t/${FRAME}/index.html`, streams: { "frame.state": [] }, ...opened }), true);
  const parent = {};
  let post: (event: MessageEvent) => void = () => {};
  const asked = ask(connect({ parent, addEventListener: (_type, heard) => void (post = heard), removeEventListener() {} }));
  const frame = stage.elements[0] as FakeElement;
  frame.dispatch("load");
  post({ source: parent, data: frame.posted[0]?.data, ports: frame.posted[0]?.ports } as unknown as MessageEvent);
  return { asked, home };
}
const weather = (cyfr: Cyfr) => cyfr.invoke("r:local.http:2.0.4", "api#fetch", { url: "https://wttr.in/Paris" }) as Promise<Json>;

test("a stream and a call are both answered", async () => {
  const { asked, home } = loading((cyfr) => [cyfr.stream("frame.state", null, () => {}), weather(cyfr)] as const);
  const [stream, answer] = await Promise.all(asked);
  assert.deepEqual([stream.state, answer.ok.status], ["live", 200]);
  assert.deepEqual(home.sent.map(({ t, id }) => [t, id]), [["sub", 1], ["invoke", 2]]);
});

test("preferences and a put are both carried", async () => {
  const { asked, home } = loading((cyfr) => [cyfr.prefs({ widgets: { runs: { on: false } } }), cyfr.put("draft", 1, { base: 0 })] as const, { canvas });
  await until(() => home.sent.length === 2);
  assert.deepEqual(home.sent.map(({ t, id }) => [t, id]), [["prefs", 1], ["put", 2]]);
  assert.equal((await asked[0]).outcome, "saved");
  home.frames.deliver(FRAME, { t: "result", id: 2, ok: { saved: { revision: 1 } } });
  assert.deepEqual(await asked[1], { outcome: "saved", revision: 1 });
});

test("a request and a call are each answered for what they are", async () => {
  const { asked, home } = loading((cyfr) => [cyfr.request("schedule.create"), weather(cyfr)] as const);
  const [decided, answer] = await Promise.all(asked);
  // The catalog lets an app ask for nothing yet: it is refused as that, and never for its number.
  assert.deepEqual([decided, answer.ok.status], [{ outcome: "refused", reason: "forbidden" }, 200]);
  assert.deepEqual(home.sent.map(({ t, id }) => [t, id]), [["invoke", 2]]);
});
