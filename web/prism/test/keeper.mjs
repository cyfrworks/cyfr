// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Keeps a browser for a proof: `node keeper.mjs FOLDER WINDOWS PROGRAM
// FLAGS...`. It makes FOLDER, which is for everything the browser writes;
// starts a display of its own for the browser's windows, where WINDOWS is
// `windows` and this machine has Xvfb; and starts PROGRAM, on Linux as one that
// hears nothing of the machine's network interfaces (unheard.pl). All of it is
// gone again before this ends, which it does once the browser has ended or
// its own input has closed. Whoever starts this holds the other end of that
// input, and the system closes it with them however they end. So this is
// started in a session of its own, where nothing that stops them stops it.

import { spawn } from "node:child_process";
import { mkdir, rm } from "node:fs/promises";
import { fileURLToPath } from "node:url";

/** The most a program takes to end once it is asked to. */
const END_MS = 5_000;
/** What starts a program in its own place, one that hears nothing of this machine's network interfaces. */
const UNHEARD = process.platform === "linux" ? ["perl", fileURLToPath(new URL("./unheard.pl", import.meta.url))] : [];

/** Ends all of the group that `pid` leads. It is asked as the leader ends and not later: once none of them is left, the system gives the number to somebody else. */
function killed(pid) {
  try {
    process.kill(-pid, "SIGKILL");
  } catch {
    // None of them is left.
  }
}

/** Starts `program` in a group of its own, and tells how it ended once it has. What else it started ends with it. */
function starts(program, args, options) {
  const child = spawn(program, args, { ...options, detached: true });
  const ended = new Promise((resolve) => {
    child.once("exit", (code, signal) => (killed(child.pid), resolve(signal ?? `exit ${code}`)));
    child.once("error", ({ message }) => resolve(message));
  });
  return { child, ended };
}

/** Ends a program, whether or not it ends when it is asked to. */
async function ends({ child, ended }) {
  child.kill();
  const stays = setTimeout(() => killed(child.pid), END_MS);
  await ended;
  clearTimeout(stays);
}

for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => {});
const alone = new Promise((resolve) => process.stdin.on("error", () => {}).once("close", () => resolve(undefined)).resume());

const [folder, windows, ...asked] = process.argv.slice(2);
const started = [];
await mkdir(folder, { mode: 0o700 });
try {
  const env = { ...process.env, TMPDIR: folder };
  if (windows === "windows") {
    const display = starts("Xvfb", ["-displayfd", "3", "-screen", "0", "1600x1200x24", "-nolisten", "tcp"], { stdio: ["ignore", "ignore", "ignore", "pipe"] });
    started.push(display);
    const number = new Promise((resolve) => display.child.stdio[3].once("data", (said) => resolve(String(said).trim())));
    const shown = await Promise.race([number, display.ended.then(() => undefined), alone]);
    if (shown !== undefined) env.DISPLAY = `:${shown}`;
  }
  const [program, ...flags] = [...UNHEARD, ...asked];
  const browser = starts(program, flags, { stdio: ["ignore", "ignore", "inherit"], env });
  started.push(browser);
  const how = await Promise.race([browser.ended, alone]);
  if (how !== undefined) console.error(`it ended by itself: ${how}`);
} finally {
  for (const each of started.reverse()) await ends(each);
  await rm(folder, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
}
// Its input may be open yet.
process.exit(0);
