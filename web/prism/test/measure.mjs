// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Prism's scorecard numbers, measured on this machine: what the kernel
// weighs, how long a build takes, and how long an edit to the application
// takes to be on a signed-in screen. The edit is a real one, to the
// application's heading, and the source is put back as it was.
//
//   node test/measure.mjs

import { execFile } from "node:child_process";
import { readFile, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

import { KERNEL_GZIP_BYTES, build } from "../build.mjs";
import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click } from "./browser.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const RUNS = 10;
/** How often an edit is made: a kernel whose socket is dropped again and again waits longer each time, and that would be what is measured. */
const EDITS = 3;
const median = (times) => times.toSorted((a, b) => a - b)[Math.floor(times.length / 2)];
const ms = (time) => `${time.toFixed(0)} ms`;

async function timed(run) {
  const started = performance.now();
  await run();
  return performance.now() - started;
}

const manifest = await build();
const warm = [];
for (let run = 0; run < RUNS; run++) warm.push(await timed(() => build()));
const cold = [];
for (let run = 0; run < RUNS; run++) cold.push(await timed(() => promisify(execFile)(process.execPath, [at("../build.mjs")])));

// An edit to the application, to its reloaded screen: the source is written,
// built, and the stub home drops its sockets as the development loop does.
const source = at("../app/src/thread-view.ts");
const original = await readFile(source, "utf8");
const home = await stubHome({ dist: at("../dist") });
const page = await browser();
const edits = [];
try {
  const KERNEL = /:\d+\/(login)?$/;
  const heading = (text) => document.querySelector("h1")?.textContent === text;
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await page.waitFor(/account\/sign/, "the account's sign page", () => document.getElementById("sign") !== null);
  await page.call(/account\/sign/, () => document.getElementById("sign").click());
  await page.waitFor(/\/_app\//, "the application", heading, "Today");
  for (let run = 0; run < EDITS; run++) {
    const edited = `Today ${run}`;
    edits.push(
      await timed(async () => {
        await writeFile(source, original.replace('el("h1", {}, "Today")', `el("h1", {}, ${JSON.stringify(edited)})`));
        await build();
        await home.reload();
        await page.waitFor(/\/_app\//, "the edited heading", heading, edited);
      }),
    );
  }
} finally {
  await writeFile(source, original);
  await build();
  await page.close();
  await home.close();
}

const { gzip_bytes: bytes, source_lines: lines } = manifest.kernel;
console.log(`kernel bundle, gzipped:        ${bytes} bytes (${(bytes / 1000).toFixed(2)} kB) of ${KERNEL_GZIP_BYTES}, from ${lines} lines`);
console.log(`application at start, gzipped: ${manifest.app.gzip_bytes} bytes`);
console.log(`application lazy, gzipped:     ${manifest.app.waiting_gzip_bytes} bytes`);
console.log(`rebuild, in process:           ${ms(median(warm))} (median of ${RUNS}; ${ms(Math.min(...warm))} to ${ms(Math.max(...warm))})`);
console.log(`rebuild, a new process:        ${ms(median(cold))} (median of ${RUNS}; ${ms(Math.min(...cold))} to ${ms(Math.max(...cold))})`);
console.log(`edit to reloaded screen:       ${ms(median(edits))} (median of ${EDITS}; ${ms(Math.min(...edits))} to ${ms(Math.max(...edits))})`);
