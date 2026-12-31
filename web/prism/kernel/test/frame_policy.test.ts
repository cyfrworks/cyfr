// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { mount } from "../src/app.ts";
import { fakeDocument } from "./fakes.ts";

const policy = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/frame_policy.json", import.meta.url), "utf8"));

test("the application frame has exactly the sandbox and permissions in the policy vector", { timeout: 2000 }, async () => {
  const stage = fakeDocument().createElement("main");
  const hash = policy.at.application.split("/")[2];
  const frameHandle = mount(stage as unknown as HTMLElement, hash, () => {});
  try {
    const [frame] = stage.elements;
    assert.ok(frame);
    const { sandbox, allow } = policy.application_frame;
    assert.equal(frame.tagName, "iframe");
    assert.deepEqual({ sandbox: frame.getAttribute("sandbox"), allow: frame.getAttribute("allow") }, { sandbox, allow });
    assert.equal(frame.getAttribute("src"), `${policy.at.application}index.html`);

    frame.dispatch("load");
    frame.dispatch("load");
    assert.equal(frame.posted.length, 1);
    const [transfer] = frame.posted;
    assert.ok(transfer);
    const { ports, data, origin } = transfer;
    assert.deepEqual([data, origin, ports.length], [{ cyfr: "port" }, "*", 1]);
    const [port] = ports;
    assert.ok(port);
    try {
      const received = new Promise((resolve) => port.addEventListener("message", (event) => resolve(event.data), { once: true }));
      port.start();
      const bytes = Uint8Array.of(1, 2, 3).buffer;
      frameHandle.tell({ epoch: 1, msg: { t: "ret", id: 1, ok: { media: "png", size: 3, bytes } } }, [bytes]);
      assert.equal(bytes.byteLength, 0);
      assert.deepEqual(await received, { epoch: 1, msg: { t: "ret", id: 1, ok: { media: "png", size: 3, bytes: Uint8Array.of(1, 2, 3).buffer } } });
    } finally {
      port.close();
    }
  } finally {
    frameHandle.unmount();
  }
});
