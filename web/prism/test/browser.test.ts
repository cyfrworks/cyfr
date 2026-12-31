// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the proofs drive a browser by, against one that fails as it opens:
// whoever asked for it is told, and nothing of it is left.

import assert from "node:assert/strict";
import { mkdir, mkdtemp, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

// A browser as far as its first request, which it answers in the way of `END`.
const FAKE = `#!${process.execPath}
const { createHash } = require("node:crypto");
const { writeFileSync } = require("node:fs");
const profile = process.argv.find((flag) => flag.startsWith("--user-data-dir=")).split("=")[1];
const server = require("node:http").createServer((_, response) => {
  response.end(JSON.stringify({ webSocketDebuggerUrl: "ws://127.0.0.1:" + server.address().port + "/devtools" }));
});
server.on("upgrade", (request, socket) => {
  const accept = createHash("sha1").update(request.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
  socket.write("HTTP/1.1 101 Switching Protocols\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Accept: " + accept + "\\r\\n\\r\\n");
  socket.once("data", () => END);
});
server.listen(0, "127.0.0.1", () => writeFileSync(profile + "/DevToolsActivePort", server.address().port + "\\n"));
`;

for (const [how, end, why] of [
  ["drops its connection", "socket.destroy()", /connection is gone/],
  ["ends", "process.exit(1)", /connection is gone|ended as it started/],
] as const) {
  test(`a browser that ${how} at its first request is said to, and leaves nothing`, { timeout: 10_000 }, async () => {
    const folder = await mkdtemp(join(tmpdir(), "prism-fake-browser-"));
    const { TMPDIR } = process.env;
    try {
      // What it writes goes where nobody else's does.
      process.env.TMPDIR = join(folder, "own");
      await mkdir(process.env.TMPDIR);
      process.env.CHROME = join(folder, "chrome");
      await writeFile(process.env.CHROME, FAKE.replace("END", end), { mode: 0o755 });
      // Read anew, with the browser it is to start.
      const driver = `${new URL("./browser.mjs", import.meta.url)}?${end}`;
      const { browser } = await import(driver);
      await assert.rejects(browser(), why);
      assert.deepEqual(await readdir(process.env.TMPDIR), []);
    } finally {
      delete process.env.CHROME;
      if (TMPDIR === undefined) delete process.env.TMPDIR;
      else process.env.TMPDIR = TMPDIR;
      await rm(folder, { recursive: true, force: true });
    }
  });
}
