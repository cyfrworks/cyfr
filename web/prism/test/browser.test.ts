// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the proofs drive a browser by, against one that fails as it opens:
// whoever asked for it is told, and nothing of it is left. Nor is anything
// left of one whose proof is killed. On Linux it hears nothing of the
// machine's network. And no proof clicks on nothing.

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdir, mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { networkInterfaces, tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const DRIVER = String(new URL("./browser.mjs", import.meta.url));
const { click, until } = await import(DRIVER);

// A browser as far as its first request, which it answers in the way of `END`.
const FAKE = `#!${process.execPath}
const { createHash } = require("node:crypto");
const { mkdirSync, writeFileSync } = require("node:fs");
const profile = process.argv.find((flag) => flag.startsWith("--user-data-dir=")).split("=")[1];
mkdirSync(profile);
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

/** Has `browser` be one whose program is `program`, for `run`. What it writes goes into `own` of the folder, where nobody else's does. */
async function stoodIn(program: string, run: (browser: () => Promise<unknown>, folder: string, own: string) => Promise<void>) {
  const folder = await mkdtemp(join(tmpdir(), "prism-fake-browser-"));
  const own = join(folder, "own");
  const { TMPDIR } = process.env;
  try {
    process.env.TMPDIR = own;
    await mkdir(own);
    process.env.CHROME = join(folder, "chrome");
    await writeFile(process.env.CHROME, program, { mode: 0o755 });
    // Read anew, with the browser it is to start.
    const { browser } = await import(`${DRIVER}?${folder}`);
    await run(browser, folder, own);
  } finally {
    delete process.env.CHROME;
    if (TMPDIR === undefined) delete process.env.TMPDIR;
    else process.env.TMPDIR = TMPDIR;
    await rm(folder, { recursive: true, force: true });
  }
}

for (const [how, end, why] of [
  ["drops its connection", "socket.destroy()", /connection is gone/],
  ["ends", "process.exit(1)", /connection is gone|ended as it started/],
] as const) {
  test(`a browser that ${how} at its first request is said to, and leaves nothing`, { timeout: 10_000 }, () =>
    stoodIn(FAKE.replace("END", end), async (browser, _, own) => {
      await assert.rejects(browser(), why);
      assert.deepEqual(await readdir(own), []);
    }));
}

test("a browser on Linux hears nothing of the machine's network interfaces, and is reached all the same", { skip: process.platform !== "linux", timeout: 10_000 }, () => {
  assert.notDeepEqual(networkInterfaces(), {}, "the control: whoever starts it hears of them");
  const tells = `let heard = "nothing";
try { heard = Object.keys(require("node:os").networkInterfaces()).join(); } catch {}
require("node:fs").writeFileSync(__dirname + "/heard", heard);
`;
  return stoodIn(FAKE.replace("END", "socket.destroy()") + tells, async (browser, folder) => {
    await assert.rejects(browser(), /connection is gone/);
    assert.equal(await readFile(join(folder, "heard"), "utf8"), "nothing");
  });
});

// A display, as far as the browser on it knows.
const DISPLAY = `#!${process.execPath}
require("node:fs").writeFileSync(3, "77\\n");
setInterval(() => {}, 1_000);
`;
/** Makes a program say in `file` which process it is, and on which display. */
const telling = (program: string, file: string) => `${program}require("node:fs").writeFileSync(${JSON.stringify(file)}, process.pid + " " + process.env.DISPLAY);\n`;

/** Whether the process `id` runs. */
function runs(id: number) {
  try {
    return process.kill(id, 0);
  } catch {
    return false;
  }
}

/** A proof with a browser on a display, both of them stand-ins whose files are in `folder`: the process of each, the proof's first. What the proof leaves would be in `own`. */
async function opened(folder: string, own: string, display = DISPLAY): Promise<number[]> {
  await mkdir(own);
  for (const [name, program] of [["chrome", FAKE.replace("END", "0")], ["Xvfb", display]] as const) {
    await writeFile(join(folder, name), telling(program, join(folder, `${name}.runs`)), { mode: 0o755 });
  }
  const opens = `import(${JSON.stringify(DRIVER)}).then(({ browser }) => browser({ windows: true }))`;
  const proof = spawn(process.execPath, ["--eval", opens], {
    stdio: ["ignore", "ignore", "inherit"],
    detached: true,
    env: { ...process.env, TMPDIR: own, CHROME: join(folder, "chrome"), PATH: `${folder}:${process.env.PATH}` },
  });
  const started = [proof.pid!];
  for (const name of ["Xvfb", "chrome"]) {
    const [id, on] = (await until(`the ${name} that is started`, () => readFile(join(folder, `${name}.runs`), "utf8").catch(() => ""))).split(" ");
    started.push(Number(id));
    if (name === "chrome") assert.equal(on, ":77");
  }
  return started;
}

for (const [what, all] of [
  ["alone", false],
  ["with all of its group", true],
] as const) {
  test(`a browser, its display and its folder are gone once their proof is killed ${what}`, { timeout: 20_000 }, async () => {
    const folder = await mkdtemp(join(tmpdir(), "prism-fake-browser-"));
    const own = join(folder, "own");
    let started: number[] = [];
    try {
      started = await opened(folder, own);
      assert.equal((await readdir(own)).length, 1);
      assert.deepEqual(started.map(runs), [true, true, true]);
      const [proof] = started as [number];
      process.kill(all ? -proof : proof, "SIGKILL");
      await until("the end of all that was started", () => !started.some(runs), 5_000);
      await until("the end of the folder", async () => (await readdir(own)).length === 0, 5_000);
    } finally {
      for (const id of started) if (runs(id)) process.kill(id, "SIGKILL");
      await rm(folder, { recursive: true, force: true });
    }
  });
}

test("what a display started goes as the display ends, while its number is its own, and the browser stays", { timeout: 20_000 }, async () => {
  const folder = await mkdtemp(join(tmpdir(), "prism-fake-browser-"));
  let started: number[] = [];
  try {
    const helper = `const { pid } = require("node:child_process").spawn(process.execPath, ["--eval", "setInterval(() => {}, 1_000)"], { stdio: "ignore" });
require("node:fs").writeFileSync(${JSON.stringify(join(folder, "helper"))}, String(pid));
`;
    started = await opened(folder, join(folder, "own"), DISPLAY + helper);
    const [, display, browser] = started as [number, number, number];
    const left = Number(await readFile(join(folder, "helper"), "utf8"));
    started.push(left);
    assert.ok(runs(left));
    process.kill(display, "SIGKILL");
    await until("the end of what it started", () => !runs(left), 5_000);
    assert.ok(runs(browser));
  } finally {
    for (const id of started) if (runs(id)) process.kill(id, "SIGKILL");
    await rm(folder, { recursive: true, force: true });
  }
});

test("a click waits for what it is to press, clicks it once, and fails by its name where that never comes", async (t) => {
  let clicked = 0;
  const shown: object[] = [];
  const held = Object.getOwnPropertyDescriptor(globalThis, "document");
  Object.defineProperty(globalThis, "document", { configurable: true, value: { querySelectorAll: () => shown } });
  try {
    const pressed = click("button", "Show");
    shown.push({ textContent: " Show ", click: () => void clicked++ });
    assert.deepEqual([await pressed, clicked], [true, 1]);
    assert.deepEqual([click("button", "Show"), clicked], [true, 2]);
    let now = 0;
    t.mock.method(performance, "now", () => (now += 6_000));
    await assert.rejects(click("button", "Hide"), /never: "Hide" to click, at button/);
  } finally {
    if (held) Object.defineProperty(globalThis, "document", held);
    else Reflect.deleteProperty(globalThis, "document");
  }
});
