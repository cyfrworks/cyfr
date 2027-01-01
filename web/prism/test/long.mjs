// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A long thread in a real browser. What it costs is held by counts and by no
// clock: each line is put in once, and the thread is drawn no more often than
// the screen is. What it keeps: the end stays the end, and whoever reads
// further up stays at the line they read, whatever comes and wherever they
// go, also where the thread is read from its start because they fell behind;
// what they selected stays selected; and every line is found.
//
//   node build.mjs && node test/long.mjs                   this machine's Chrome
//   ENGINE=firefox node test/long.mjs                      Playwright's Firefox
//   ENGINE=webkit node test/long.mjs                       Playwright's WebKit

import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { ME } from "../kernel/test/stub-roster.ts";
import { click, proof } from "./browser.mjs";
import { ENGINE, engine } from "./engines.mjs";
import { APP, person } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const LINES = 400;
/** Of many heights, so that no guess of how high one is holds for all. */
const BODIES = [
  "Yes, please.",
  "I read the three quotes. The second is the cheapest, and it leaves out the tiles.",
  "Here is what I found:\n\n- **Oak**: 2,400\n- *Beech*: 1,900\n- Pine: `1,150`\n\nI would take the beech.",
  "The letter is written. It asks for the deposit back by the end of the month, names the two repairs that were agreed on in March, and has both invoices with it. Read it once more before it goes out.\n\n```\nDear Mr. Ott,\n\nthe flat was handed over on 2 March.\n```\n\nShall I send it today, or do you want to look at it tonight? I can also put it among your files.",
];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)) }));
  const page = keep(await engine());
  await page.resize(1280, 860);
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await person(page, KERNEL).sign();
  await page.waitFor(APP, "today's thread", () => document.querySelector(".composer textarea") !== null);

  // ── it opens ────────────────────────────────────────────────
  assert.equal(await page.call(APP, click, ".rail button", "Entries"), true);
  await page.waitFor(APP, "the entries", () => document.querySelector(".said") === null);
  const from = Date.now() - LINES * 60_000;
  const says = (nth, body = `${BODIES[nth % BODIES.length]}${nth % 50 === 7 ? ` The word is marigold-${nth}.` : ""}`) => home.say({ message: { id: `msg_${nth}`, at: from + nth * 60_000, author: nth % 4 === 0 ? { person: ME } : { aqua: ME }, body } });
  for (let nth = 0; nth < LINES; nth++) says(nth);
  // From before the thread is there: each line that is put in or taken out, in how many goes, and how often the screen was drawn meanwhile.
  await page.call(APP, () => {
    const seen = (globalThis.seen = { added: 0, removed: 0, goes: 0, frames: 0, since: performance.now() });
    const counts = (log) => new MutationObserver((changes) => {
      seen.goes++;
      for (const { addedNodes, removedNodes } of changes) [seen.added, seen.removed] = [seen.added + addedNodes.length, seen.removed + removedNodes.length];
    }).observe(log, { childList: true });
    const looks = new MutationObserver(() => {
      const log = document.querySelector(".said");
      if (!log) return;
      looks.disconnect();
      seen.added = log.children.length;
      counts(log);
    });
    looks.observe(document.querySelector("main"), { childList: true });
    const frame = () => (seen.frames++, requestAnimationFrame(frame));
    requestAnimationFrame(frame);
  });
  await page.call(APP, () => [...document.querySelectorAll(".thread-link")].find((made) => made.textContent.includes("Today")).click());
  await page.waitFor(APP, "every line", (lines) => document.querySelectorAll(".said > li").length === lines, LINES);
  await sleep(400);
  const opened = await page.call(APP, () => ({ ...globalThis.seen, took: performance.now() - globalThis.seen.since }));
  assert.deepEqual([opened.added, opened.removed], [LINES, 0], "each line is put in once");
  // Where the screen is drawn more seldom than four times a second, a clock draws as often as that.
  assert.ok(opened.goes <= opened.frames + Math.ceil(opened.took / 250) + 1 && opened.goes < LINES / 2, `drawn ${opened.goes} times in ${opened.frames} frames and ${Math.round(opened.took)} ms`);
  const end = () => {
    const log = document.querySelector(".said");
    const last = log.lastElementChild.getBoundingClientRect();
    const box = log.getBoundingClientRect();
    return { at: log.scrollHeight - log.scrollTop - log.clientHeight < 2, seen: last.bottom <= box.bottom + 1 && last.bottom > box.top };
  };
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true });
  step(`a thread of ${LINES} opens at its end, with each line put in once, and drawn no more often than the screen is`);

  // ── one more ────────────────────────────────────────────────
  await page.call(APP, () => {
    const line = document.querySelector(".said").children[390];
    Object.assign(globalThis, { line, word: line.querySelector("p") ?? line });
    getSelection().selectAllChildren(globalThis.word);
  });
  const selected = () => [globalThis.line.isConnected, getSelection().toString() !== "" && globalThis.word.contains(getSelection().anchorNode)];
  const more = async (nth, body) => {
    const had = await page.call(APP, () => Object.assign(globalThis.seen, { added: 0, removed: 0 }) && document.querySelectorAll(".said > li").length);
    says(nth, body);
    await page.waitFor(APP, "the next line", (lines) => document.querySelectorAll(".said > li").length === lines, had + 1);
    await sleep(150);
    return page.call(APP, () => [globalThis.seen.added, globalThis.seen.removed]);
  };
  assert.deepEqual(await more(LINES, BODIES[3]), [1, 0]);
  assert.deepEqual([await page.call(APP, end), await page.call(APP, selected)], [{ at: true, seen: true }, [true, true]]);
  step("one more line is the one that is put in: the end stays the end, and what was selected stays selected");

  // ── further up ──────────────────────────────────────────────
  /** The line in the middle of what is in view: which it is, and where it stands. */
  const reads = () => {
    const log = document.querySelector(".said");
    const box = log.getBoundingClientRect();
    const lines = [...log.children];
    const nth = lines.findIndex((line) => line.getBoundingClientRect().bottom > box.top + box.height / 2);
    return { nth, top: lines[nth].getBoundingClientRect().top };
  };
  const stands = (nth) => document.querySelector(".said").children[nth].getBoundingClientRect().top;
  /** Goes up by `goes` turns of a wheel: what is read then moves by as much, and by nothing of itself. */
  const climbs = async (goes) => {
    const jumps = [];
    for (let go = 0; go < goes; go++) {
      const { nth, top } = await page.call(APP, reads);
      await page.call(APP, () => void (document.querySelector(".said").scrollTop -= 300));
      await sleep(40);
      jumps.push(Math.round((await page.call(APP, stands, nth)) - top - 300));
    }
    assert.ok(jumps.every((jump) => Math.abs(jump) <= 2), `what is read moves by itself: ${jumps.join(" ")}`);
  };
  await climbs(50);
  const held = await page.call(APP, reads);
  for (let nth = 1; nth < 6; nth++) assert.deepEqual(await more(LINES + nth, BODIES[nth % 4]), [1, 0]);
  assert.ok(Math.abs((await page.call(APP, stands, held.nth)) - held.top) <= 1, "what comes moves nobody who reads further up");
  assert.equal(await page.call(APP, () => document.querySelector(".said-below").checkVisibility()), true);
  step("whoever goes further up stays at the line they read, as they go and as more is said");

  // ── found ───────────────────────────────────────────────────
  /** Searches as the browser does, and goes to what it found. */
  const finds = (word) => {
    getSelection().removeAllRanges();
    const isFound = find(word);
    getSelection().anchorNode?.parentElement?.scrollIntoView({ block: "center" });
    return isFound;
  };
  const isSeen = (word) => {
    const box = document.querySelector(".said").getBoundingClientRect();
    const at = getSelection().getRangeAt(0).getBoundingClientRect();
    return getSelection().toString() === word && at.top >= box.top && at.bottom <= box.bottom;
  };
  for (const nth of [7, 207, 357]) {
    assert.equal(await page.call(APP, finds, `marigold-${nth}`), true, `marigold-${nth}`);
    await sleep(150);
    assert.equal(await page.call(APP, isSeen, `marigold-${nth}`), true, `marigold-${nth}, in view`);
  }
  step("a word is found in a line that was out of sight, and brought into view");

  await page.call(APP, () => document.querySelector(".said-below").click());
  await sleep(200);
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true });
  step("and one press leads back to the end");

  // ── read from its start ─────────────────────────────────────
  const lines = () => page.call(APP, () => document.querySelectorAll(".said > li").length);
  const anew = async () => {
    const had = await lines();
    await page.call(APP, () => document.querySelectorAll(".said > li").forEach((line) => line.setAttribute("data-before", "")));
    home.fallBehind();
    await page.waitFor(APP, "every line, drawn anew", (had) => document.querySelectorAll(".said > li:not([data-before])").length === had && document.querySelector("[data-before]") === null, had);
    await sleep(200);
  };
  await anew();
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true });
  await climbs(30);
  const further = await page.call(APP, reads);
  await anew();
  assert.ok(Math.abs((await page.call(APP, stands, further.nth)) - further.top) <= 1, "the line that is read stands where it stood");
  assert.equal(await page.call(APP, () => document.querySelector(".said-below").checkVisibility()), false, "nothing is new to them");
  await climbs(3);
  // So is what they read of a file, and a line that comes moves neither.
  const file = Array.from({ length: 200 }, (_, nth) => `line ${nth}`).join("\n");
  home.say({ message: { id: "msg_01a09fee-045b-770b-b745-a62792bb87b1", at: Date.now(), author: { person: ME }, body: "The list." } }, undefined, [{ name: "list.txt", media_type: "text/plain", base64: Buffer.from(file).toString("base64") }]);
  await page.call(APP, () => document.querySelector(".said-below").click());
  await page.call(APP, click, "figure button", "Show");
  await page.waitFor(APP, "the file", () => document.querySelector("figure pre") !== null);
  const filed = () => {
    const text = document.querySelector("figure pre");
    return [Math.round(text.scrollTop), Math.round(text.getBoundingClientRect().top)];
  };
  await page.call(APP, () => {
    document.querySelector("figure pre").scrollTop = 1500;
    document.querySelector(".said").scrollTop -= 150;
  });
  await sleep(100);
  const open = await page.call(APP, filed);
  assert.equal(open[0], 1500);
  await anew();
  assert.deepEqual(await page.call(APP, filed), open);
  await page.call(APP, () => void (document.querySelector("figure pre").scrollTop = 300));
  await more(LINES + 6, BODIES[1]);
  assert.deepEqual(await page.call(APP, filed), [300, open[1]]);
  await page.call(APP, () => document.querySelector(".said-below").click());
  await sleep(100);
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true });
  step("where the thread is read from its start, whoever was at its end is there, and whoever read further up, or in the middle of a file, is at the same line");

  // ── another width ───────────────────────────────────────────
  // Each line is as high as it is in this one: the end is the end, and the way up is as even.
  await page.resize(620, 860);
  await sleep(500);
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true });
  await climbs(25);
  step("in a window of another width the end is the end, and whoever goes up stays at their line");
  console.log(`\n${passed} steps passed in ${ENGINE}`);
});
