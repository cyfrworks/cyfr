// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Session.sync covers calls and streams. A frame asks over a different
// envelope on that same protocol. Only short, whole JSON messages are
// exchanged on this connection.
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { readFileSync, readdirSync } from "node:fs";
import { authority, home } from "../teller-proof/home.mjs";

export async function checkFrame(alice) {
  const declarations = readdirSync("contracts/catalog").filter((f) => f.endsWith(".yaml"))
    .flatMap((f) => [...readFileSync("contracts/catalog/" + f, "utf8").matchAll(/^    requestable: (\w+)/gm)]);
  assert.equal(declarations.length, 122);
  assert.ok(declarations.every((m) => m[1] === "false"));
  assert.deepEqual(authority.frame_requests.needs, ["frame_live", "requestable", "declared", "shaped"]);
  for (const [surface, expected] of [["channel", ["deny"]], ["kernel", ["approve", "deny"]]]) {
    assert.deepEqual(authority.settlements.filter((it) => it.surface === surface && it.card === "frame_request")
      .map((it) => it.verdict).sort(), expected);
  }
  const { opened: { frame } } = await alice.call("frame.open", { entry: "t:local.weather-lookup" });
  const { socket, head } = await home.upgrade("/sync", { headers: alice.headers, signal: AbortSignal.timeout(home.within) });
  const send = (value) => {
    const mask = randomBytes(4);
    const body = Buffer.from(JSON.stringify(value));
    assert.ok(body.length < 65536);
    const length = body.length < 126 ? [128 + body.length] : [254, body.length >> 8, body.length & 255];
    socket.write(Buffer.concat([Buffer.from([129, ...length]), mask, body.map((b, i) => b ^ mask[i % 4])]));
  };
  const parts = socket[Symbol.asyncIterator]();
  let bytes = head;
  const read = async (size) => {
    while (bytes.length < size) {
      const next = await parts.next();
      assert.ok(!next.done);
      bytes = Buffer.concat([bytes, next.value]);
    }
    const part = bytes.subarray(0, size);
    bytes = bytes.subarray(size);
    return part;
  };
  async function receive() {
    for (;;) {
      const [text, size] = await read(2);
      assert.equal(text, 129);
      assert.ok(size < 127);
      const data = JSON.parse(await read(size === 126 ? (await read(2)).readUInt16BE() : size));
      if (data.t !== "ping") return data;
      send({ t: "pong" });
    }
  }
  try {
    send({ t: "hello", v: 1 });
    assert.equal((await receive()).t, "ready");
    send({ t: "frame", frame_id: frame, msg: { t: "request", id: 1, operation: "message.send", args: {} } });
    const { t, frame_id, msg } = await receive();
    assert.deepEqual([t, frame_id, msg.t, msg.id], ["frame", frame, "result", 1]);
    assert.deepEqual([msg.refusal.class, msg.refusal.reason], ["forbidden", "not_a_frames_to_ask"]);
    console.log("ok  frame request refused, catalog and verdicts held");
  } finally {
    socket.destroy();
  }
}
