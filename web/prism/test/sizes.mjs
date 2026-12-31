// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application at the sizes the desktop app's window has: the one it opens
// with, the least it can be made, and a low screen between them. At each, a
// thread with something new is in sight in the strip or has a sign at the
// edge it lies beyond, and a file shown in a thread is read to the end of its
// lines.
//
//   node build.mjs && node test/sizes.mjs [a folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { OTHER_PERSON } from "../kernel/test/stub-roster.ts";
import { browser, click, proof, until } from "./browser.mjs";
import { APP, person } from "./person.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const SIZES = [[1280, 800], [1024, 600], [400, 640]];
const PAIR = "sth_01a09fee-045b-770b-b745-a62792bb8799";
const group = (nth) => `sth_01a09fee-045b-770b-b745-a62792bb87a${nth}`;
const RECEIPTS = "date,what,amount\n2026-12-03,paper and ink,148.20\n2026-12-09,train to the printer and back again on the same day,61.00\n2026-12-17,studio rent January,900.00\n";
const pictures = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);

/** Where the thread called `title` stands in the strip: in sight, or beyond an edge that says so and leads to it. */
const stands = (title) => {
  const link = [...document.querySelectorAll(".thread-link")].find((made) => made.querySelector(".thread-title").textContent === title);
  const [list, row] = [document.querySelector(".thread-groups").getBoundingClientRect(), link.getBoundingClientRect()];
  const inSight = link.checkVisibility() && row.top >= list.top - 1 && row.bottom <= list.bottom + 1 && row.bottom <= innerHeight;
  const signs = [...document.querySelectorAll(".thread-new")].filter((made) => made.checkVisibility() && made.getBoundingClientRect().bottom <= innerHeight);
  // A sign stands in room of its own: over no row of the list.
  const over = signs.some((made) => made.getBoundingClientRect().top < list.bottom - 1 && made.getBoundingClientRect().bottom > list.top + 1);
  return { inSight, isNew: link.querySelector(".news") !== null, signs: signs.map((made) => made.textContent), over };
};

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: at("../dist") }));
  const page = keep(await browser({ flags: ["--enable-unsafe-swiftshader"] }));
  const { sign } = person(page, KERNEL);
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  await page.waitFor(APP, "today's thread", () => document.querySelector(".page h1")?.textContent === "Today");
  // The desktop app has no bar of its host's over the application: the host's own ways stand at the foot of the strip, with the cards that wait. The browser's bar is as high as the window is made higher by here.
  const bar = await page.call(KERNEL, () => Math.round(document.querySelector("iframe").getBoundingClientRect().top));
  const asDesktop = () => {
    document.querySelector(".host-ways").hidden = false;
    const waits = document.querySelector(".host-waits");
    waits.hidden = false;
    const words = document.createElement("span");
    words.append("1", Object.assign(document.createElement("span"), { textContent: " card waiting" }));
    waits.replaceChildren(waits.firstElementChild, words);
  };
  const sized = async (width, height) => {
    await page.resize(width, height + bar);
    await page.waitFor(APP, `the window ${width} wide`, (width, height) => innerWidth === width && innerHeight === height, width, height);
    await page.call(APP, asDesktop);
  };
  const picture = async (name, [width, height]) => {
    if (!pictures) return;
    for (const look of ["light", "dark"]) {
      await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: look }] });
      await writeFile(join(pictures, `${name}-${width}x${height}-${look}.png`), await page.screenshot());
    }
    await page.devtools("Emulation.setEmulatedMedia", { features: [] });
  };
  /** In a hand the threads are behind their way, which is marked while any has something new. */
  const lists = async (width) => {
    if (width >= 720) return;
    assert.equal(await page.call(APP, () => document.querySelector(".drawer .news")?.checkVisibility() ?? false), true, "the way to the threads says that something is new");
    await page.call(APP, () => document.querySelector(".drawer").click());
    await page.waitFor(APP, "the list of threads", () => document.querySelector(".threads.open") !== null);
  };
  const away = (width) => (width >= 720 ? undefined : page.call(APP, () => document.querySelector(".drawer-shade").click()));

  home.shares({ thread: PAIR, kind: "pair", title: "" });
  await page.waitFor(APP, "the thread of two", () => [...document.querySelectorAll(".thread-title")].some((made) => made.textContent === "@bob"));
  home.say({ message: { id: "msg_01a09fee-045b-770b-b745-a62792bb87b1", at: Date.now(), author: { person: OTHER_PERSON }, body: "Here are the receipts for December." } }, PAIR, [{ name: "december-receipts.csv", media_type: "text/csv", base64: Buffer.from(RECEIPTS).toString("base64") }]);
  await page.waitFor(APP, "its mark", () => document.querySelector(".thread-link .news") !== null);
  for (const size of SIZES) {
    await sized(...size);
    await lists(size[0]);
    assert.deepEqual(await page.call(APP, stands, "@bob"), { inSight: true, isNew: true, signs: [], over: false }, size.join(" x "));
    await picture("strip", size);
    await away(size[0]);
  }
  step("a thread with something new is in sight in the strip at each size, with a card that waits and the host's own ways below it");

  for (const [nth, title] of ["Garden", "Orchard", "Kitchen", "Cellar", "Attic", "Loft", "Roof"].entries()) home.shares({ thread: group(nth), title });
  await page.waitFor(APP, "the last of them", () => [...document.querySelectorAll(".thread-title")].some((made) => made.textContent === "Roof"));
  home.say({ message: { id: "msg_01a09fee-045b-770b-b745-a62792bb87b2", at: Date.now(), author: { person: OTHER_PERSON }, body: "Under the roof." } }, group(6));
  await page.waitFor(APP, "its mark", () => document.querySelectorAll(".thread-link .news").length === 2);
  for (const size of SIZES) {
    await sized(...size);
    await lists(size[0]);
    await page.call(APP, () => void (document.querySelector(".thread-groups").scrollTop = 0));
    const first = await until("what the edge says", async () => {
      const now = await page.call(APP, stands, "Roof");
      return (now.inSight || now.signs.join() === "New ↓") && now;
    });
    assert.deepEqual([first.isNew, first.over], [true, false], size.join(" x "));
    await picture("strip-many", size);
    if (!first.inSight) {
      await page.call(APP, click, ".thread-new", "New ↓");
      await until("the thread it leads to", async () => (await page.call(APP, stands, "Roof")).inSight);
      // The first of them is beyond the other edge now, and has its sign there.
      await until(`its sign there, ${size.join(" x ")}`, async () => (await page.call(APP, stands, "@bob")).signs.join() === "New ↑");
    }
    await away(size[0]);
  }
  step("more threads than fit are seen to go on, and one with something new beyond an edge has a way to it there");

  await sized(...SIZES[0]);
  await page.call(APP, () => [...document.querySelectorAll(".thread-link")].find((made) => made.querySelector(".thread-title").textContent === "@bob").click());
  await page.waitFor(APP, "the thread", () => document.querySelector(".page h1")?.textContent === "@bob");
  await page.call(APP, click, "figure button", "Show");
  await page.waitFor(APP, "the file's text", () => document.querySelector(".said figure pre") !== null);
  for (const size of SIZES) {
    await sized(...size);
    assert.deepEqual(await page.call(APP, () => {
      const text = document.querySelector(".said figure pre");
      return [text.scrollWidth <= text.clientWidth, text.textContent.endsWith("900.00\n"), [...document.querySelectorAll("figure button")].map((made) => made.textContent)];
    }), [true, true, ["Save", "Hide"]], size.join(" x "));
    await picture("thread", size);
  }
  await page.call(APP, click, "figure button", "Hide");
  assert.deepEqual(await page.call(APP, () => [document.querySelector(".said figure pre"), [...document.querySelectorAll("figure button")].map((made) => made.textContent)]), [null, ["Save", "Show"]]);
  step("a file shown in a thread is read to the end of each line at each size, and is put away again");

  for (const size of SIZES) {
    await sized(...size);
    await page.call(APP, click, ".rail button", "Settings");
    if (size[0] < 720) await page.call(APP, () => document.querySelector(".settings-sections-toggle").click());
    await page.call(APP, click, ".sections button", "This CYFR");
    await page.waitFor(APP, "who else is here", () => [...document.querySelectorAll(".row button")].some((made) => made.textContent === "Begin a thread"));
    await picture("this-cyfr", size);
    // Beside the page the sections are no higher than it, and the last of them is come to by scrolling them.
    if (size[0] >= 720) {
      assert.deepEqual(await page.call(APP, () => {
        const sections = document.querySelector(".settings-nav");
        sections.scrollTop = sections.scrollHeight;
        const { top, bottom } = [...sections.querySelectorAll("button")].at(-1).getBoundingClientRect();
        return [sections.clientHeight <= innerHeight, top >= 0 && bottom <= innerHeight];
      }), [true, true], size.join(" x "));
    }
    await page.call(APP, click, ".rail button", "Threads");
    await page.waitFor(APP, "the thread again", () => document.querySelector(".page h1")?.textContent === "@bob");
  }
  step("the sections of the settings are all come to at each size");

  assert.deepEqual(page.troubles.filter((trouble) => !/favicon\.ico|focus-without-user-activation/.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
}, 120_000);
