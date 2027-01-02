// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The door for a new computer, in this machine's Chrome: Security opens it
// for one's own account and, for an administrator, for somebody else's; each
// shows the private link, says until when, and closes it again. This CYFR
// says which ways lead to it, to be read alone. By day and by night, in a
// narrow window, with large letters, and by the keys.
//
//   node build.mjs && node test/doors.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { PLAIN_LINK } from "../kernel/test/stub-roster.ts";
import { browser, click, proof } from "./browser.mjs";
import { APP, person } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const folder = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** In the kernel: the page of its own that stands open, as whoever reads it has it. */
const stands = () => {
  const form = document.querySelector("dialog.form[open]");
  if (!form) return undefined;
  const seen = (made) => made.checkVisibility() && made.textContent.trim() !== "";
  const box = form.getBoundingClientRect();
  return {
    title: form.querySelector("h2").textContent,
    says: [...form.querySelectorAll("p")].filter(seen).map((made) => made.textContent),
    keys: [...form.querySelectorAll("button")].filter(seen).map((made) => made.textContent),
    focus: document.activeElement?.textContent,
    // Its name and what it is said to be, to whoever does not see it.
    named: [form.getAttribute("aria-labelledby"), form.getAttribute("aria-describedby")].every((ids) => (ids ?? "").split(" ").every((id) => id !== "" && document.getElementById(id) !== null)),
    // Nothing of it is wider than it, and the link is whole in it.
    fits: [...form.querySelectorAll("p, button, h2, select")].filter(seen).every((made) => made.getBoundingClientRect().right <= box.right + 1 && made.getBoundingClientRect().left >= box.left - 1) && form.scrollWidth <= form.clientWidth + 1,
  };
};

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)) }));
  const page = keep(await browser());
  const shoot = async (name) => {
    if (!folder) return;
    for (const scheme of ["light", "dark"]) {
      await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }] });
      await sleep(150);
      await writeFile(join(folder, `${name}-${scheme === "light" ? "day" : "night"}.png`), await page.screenshot());
    }
    await page.devtools("Emulation.setEmulatedMedia", { features: [] });
  };
  const { sign, free, pressOnceFree } = person(page, KERNEL);
  /** Presses a key of the kernel's page once its guard lets a press count. */
  const press = (label) => pressOnceFree("dialog.form[open] button", label);
  const shown = (title) => page.waitFor(KERNEL, title, (title) => document.querySelector("dialog.form[open] h2")?.textContent === title, title);
  const enter = { key: "Enter", code: "Enter", windowsVirtualKeyCode: 13, text: "\r" };
  const key = async (of) => {
    await free();
    await page.devtools("Input.dispatchKeyEvent", { type: "keyDown", ...of });
    await page.devtools("Input.dispatchKeyEvent", { type: "keyUp", ...of });
  };
  /** Everything a person read on the kernel's pages, as it stood each time it was looked at: none of it says our own name for what the link does. */
  const read = [];
  const looks = async () => {
    const now = await page.call(KERNEL, stands);
    read.push(now.title, ...now.says, ...now.keys);
    return now;
  };
  const asked = (op) => home.heard.map((text) => JSON.parse(text)).filter((frame) => frame.op === op).map(({ args }) => args);

  await page.resize(1280, 860);
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  // Whoever signs in on a computer that isn't theirs says so, by a press of its words or by the keys.
  const tick = () => {
    const label = [...document.querySelectorAll(".outside label")].find((made) => made.textContent === "This isn’t my computer");
    const [box, on] = [label.getBoundingClientRect(), document.querySelector(".outside button").getBoundingClientRect()];
    const square = label.querySelector("input").getBoundingClientRect();
    return { at: [box.x + box.width / 2, box.y + box.height / 2], checked: label.querySelector("input").checked, whole: box.x >= 0 && box.right <= innerWidth && box.bottom <= innerHeight, apart: box.bottom <= on.top && square.right <= label.querySelector("span").getBoundingClientRect().left };
  };
  for (const width of [1280, 360]) {
    await page.resize(width, 860);
    const { whole, apart, checked } = await page.call(KERNEL, tick);
    assert.deepEqual([whole, apart, checked], [true, true, false], `${width}`);
  }
  await shoot("0-sign-in-on-a-phone");
  await page.resize(1280, 860);
  await page.press(...(await page.call(KERNEL, tick)).at);
  assert.equal((await page.call(KERNEL, tick)).checked, true);
  await page.call(KERNEL, () => document.querySelector(".outside input").focus());
  const space = { key: " ", code: "Space", windowsVirtualKeyCode: 32, text: " " };
  for (const checked of [false, true]) {
    await key(space);
    assert.equal((await page.call(KERNEL, tick)).checked, checked);
  }
  await shoot("0-sign-in-on-a-borrowed-computer");
  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  assert.deepEqual(home.borrowed, [{ borrowed: true }]);
  await page.waitFor(APP, "today's thread", () => document.querySelector(".page h1")?.textContent === "Today");

  // ── one's own ───────────────────────────────────────────────
  await page.call(KERNEL, click, "button", "Security");
  await shown("Security");
  const security = await looks();
  assert.ok(security.keys.includes("Add another computer") && security.keys.includes("Let someone add a computer"), `${security.keys}`);
  await page.call(KERNEL, () => [...document.querySelectorAll("dialog.form[open] button")].find((made) => made.textContent === "Add another computer").scrollIntoView({ block: "center" }));
  await shoot("1-security-add-a-computer");
  // By the keys alone: the key, then what opens the door, and nothing is opened before that.
  await page.call(KERNEL, () => [...document.querySelectorAll("dialog.form[open] button")].find((made) => made.textContent === "Add another computer").focus());
  await key(enter);
  await shown("Add another computer");
  const before = await looks();
  assert.deepEqual([before.keys, before.named, before.fits, asked("pairing.expect")], [["Cancel", "Get a link"], true, true, []]);
  await shoot("2-add-a-computer");
  await page.call(KERNEL, () => [...document.querySelectorAll("dialog.form[open] button")].find((made) => made.textContent === "Get a link").focus());
  await key(enter);
  await shown("Open this link on the new computer");
  const own = await looks();
  assert.deepEqual([own.says[1], own.keys, own.named, own.fits, asked("pairing.expect")], [PLAIN_LINK, ["Cancel the link", "Close", "Copy"], true, true, [{ open: true }]]);
  assert.equal(own.says[2], "Send it to yourself, in a message or an email, and open it on the other computer. It lets nobody in without your passkey.");
  assert.match(own.says[3], /^One new computer of yours can ask to be let in with this link until \d.*\.$/);
  // The keyboard is at what there is to do with the link, and the link is copied by it.
  assert.equal(own.focus, "Copy");
  await shoot("3-the-link-for-a-computer-of-yours");
  await key(enter);
  await page.waitFor(KERNEL, "that it was copied", () => /Copied|Select it and copy it/.test(document.querySelector("dialog.form[open] .status")?.textContent ?? ""));
  await press("Cancel the link");
  await shown("Cancelled");
  assert.deepEqual([(await looks()).says, asked("pairing.expect")], [["The link for adding your computer was cancelled."], [{ open: true }, { open: false }]]);
  await shoot("4-called-off");
  await press("Close");
  step("Security opens the door for another computer of one's own by the keys alone, shows the link and until when, copies it, and closes the door again");

  // ── somebody else's, by an administrator ────────────────────
  await page.call(KERNEL, click, "button", "Security");
  await shown("Security");
  await press("Let someone add a computer");
  await shown("Let someone add a computer");
  const whose = await page.call(KERNEL, () => [...document.querySelectorAll("dialog.form[open] option")].map((made) => made.textContent));
  assert.equal(whose[0], "Choose one");
  assert.ok(whose.some((one) => one.startsWith("@bob ")), `${whose}`);
  await shoot("5-let-someone-add-a-computer");
  // Nothing is sent before it is said whose.
  await press("Get a link");
  await sleep(200);
  assert.deepEqual(asked("door.expect"), []);
  await page.call(KERNEL, () => {
    const list = document.querySelector("dialog.form[open] select");
    list.value = [...list.options].find((made) => made.textContent.startsWith("@bob ")).value;
    list.dispatchEvent(new Event("change", { bubbles: true }));
  });
  await press("Get a link");
  await shown("Send them this link");
  const theirs = await looks();
  assert.deepEqual([theirs.says[1], theirs.says.at(-1), theirs.keys, theirs.named, theirs.fits], [PLAIN_LINK, "The link alone lets nobody in: they confirm with their own passkey. While it works, their Security page shows that an administrator made it.", ["Cancel the link", "Close", "Copy"], true, true]);
  assert.match(theirs.says[2], /^One new computer of @bob \(…\w+\) can ask to be let in with this link until \d.*\.$/);
  assert.deepEqual(asked("door.expect"), [{ account: "bob", open: true }]);
  await shoot("6-the-link-for-somebody");

  // A narrow window, and large letters: the link is whole, and nothing is wider than its page.
  await page.resize(360, 720);
  await sleep(200);
  assert.equal((await looks()).fits, true, "360 wide");
  await shoot("7-the-link-narrow");
  await page.devtools("Emulation.setDeviceMetricsOverride", { width: 640, height: 430, deviceScaleFactor: 2, mobile: false });
  await sleep(200);
  assert.equal((await looks()).fits, true, "with large letters");
  await shoot("8-the-link-large-letters");
  await page.devtools("Emulation.clearDeviceMetricsOverride", {});
  await page.resize(1280, 860);
  await press("Cancel the link");
  await shown("Cancelled");
  assert.deepEqual([(await looks()).says, asked("door.expect").at(-1)], [["The link for adding a computer of @bob (…bob) was cancelled."], { account: "bob", open: false }]);
  await press("Close");
  step("an administrator opens the door for somebody else's new computer, is told what that does not do, and the link is whole in a narrow window and with large letters");

  // ── who is allowed again, from the page of people ───────────
  await page.call(APP, click, ".rail button", "Settings");
  await page.call(APP, click, ".sections button", "People");
  await page.waitFor(APP, "who is here", () => document.querySelectorAll(".part .row").length > 0);
  assert.equal(await page.call(APP, () => [...document.querySelectorAll(".part button")].some((made) => /^Allow/.test(made.textContent))), false);
  await shoot("9-people");
  await page.call(APP, click, ".part button", "Open Security");
  await shown("Security");
  await press("Allow someone again");
  await shown("Allow someone again");
  await page.call(KERNEL, () => {
    const list = document.querySelector("dialog.form[open] select");
    list.value = [...list.options].at(-1).value;
    list.dispatchEvent(new Event("change", { bubbles: true }));
  });
  const again = await looks();
  assert.deepEqual([again.keys, again.named, again.fits], [["Cancel", "Allow again"], true, true]);
  await shoot("10-allow-someone-again");
  await press("Allow again");
  await page.waitFor(KERNEL, "that it is done", () => document.querySelector("dialog.form[open] h2")?.textContent.endsWith(" is allowed again"));
  assert.equal(asked("door.allow").length, 1);
  await press("Close");
  step("the page of people lets nobody in, and opens the host's, where an administrator allows somebody again");

  // ── This CYFR ───────────────────────────────────────────────
  await page.call(APP, click, ".rail button", "Settings");
  await page.call(APP, click, ".sections button", "This CYFR");
  await page.waitFor(APP, "how it is reached", () => [...document.querySelectorAll(".part h2")].some((made) => made.textContent === "How this CYFR is reached") && document.querySelector(".part .pill") !== null);
  const reached = await page.call(APP, () => {
    const part = [...document.querySelectorAll(".part")].find((made) => made.querySelector("h2").textContent === "How this CYFR is reached");
    part.scrollIntoView({ block: "center" });
    return { rows: [...part.querySelectorAll(".row")].map((row) => row.innerText.replace(/\s+/g, " ").trim()), says: [...part.querySelectorAll(":scope > p")].map((made) => made.textContent), keys: part.querySelectorAll("button, input, select").length };
  });
  assert.deepEqual(reached, { rows: ["The CYFR app, by a private link Turned on Open to members and people who were invited.", "A browser, at home.example Turned on Open to anyone. Only members can sign in."], says: ["To change this, run cyfr access on the computer CYFR runs on."], keys: 0 });
  await shoot("11-this-cyfr-how-it-is-reached");
  await page.resize(360, 720);
  await sleep(200);
  assert.equal(await page.call(APP, () => document.documentElement.scrollWidth <= innerWidth), true);
  await shoot("12-this-cyfr-narrow");
  step("This CYFR says which ways lead to it, with nothing to press, and that they are changed on its server");

  assert.deepEqual([read.length > 40, read.filter((words) => /\bdoors?\b/i.test(words))], [true, []], "no page says door");
  assert.deepEqual(page.troubles.filter((trouble) => !/favicon\.ico|focus-without-user-activation/.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
});
