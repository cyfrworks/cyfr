// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app's system document in a browser, under its own policy and
// over a host that says what this proof has it say: it hands over its
// channel first, a card is pressed by a mouse and by keys and answers once
// and not before the host's guard is over, is set aside, and says what
// became of it, what is typed for the system's own prompt answers nothing, a
// page keeps what was typed in it, what its person is done with stands until
// the host has it go, the kernel's own forms read and call their home by the
// host, one that the host closes says nothing more, and all of it is laid out
// in the app's window and leaves no error that nobody caught.
//
//   node build.mjs && node test/system.mjs [FOLDER FOR PICTURES]

import assert from "node:assert/strict";
import { readFile, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import APP from "../../../apps/prism/shell/tauri.conf.json" with { type: "json" };
import { ANSWERS, HELD } from "../kernel/test/held.ts";
import { reads } from "../kernel/test/stub-roster.ts";
import { browser, proof, until } from "./browser.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const { homes, exchanges, limits, pages } = JSON.parse(await readFile(at("../../../contracts/vectors/system_port.json"), "utf8"));
const { intake } = JSON.parse(await readFile(at("../../../contracts/vectors/teller_intake.json"), "utf8"));
const [alice] = homes;
const card = exchanges[0].steps[0].card;
const steps = exchanges.flatMap(({ steps }) => steps);
/** One that is signed, and what the host says of it once nobody answered the system. */
const signed = () => ({ ...steps.find(({ card }) => card?.kind === "fresh_confirmation").card, deadline: Date.now() + 5 * 60_000, sentence: "It is kept sealed, and used only where you say.", facts: [{ label: "Name", value: "OpenAI", untrusted: false }, { label: "Sent to", value: "api.openai.com", untrusted: false }] });
const UNANSWERED = { class: "unavailable", reason: "not_answered", message: "Your computer got no answer from you, so nothing was signed. Press Sign to be asked again.", stage: "surface" };
const PAGE = /^http:\/\/127\.0\.0\.1:\d+\/system\.html$/;
/** The address of a CYFR that takes two lines of a title by itself. */
const LONG = "cyfr-of-the-whole-house-at-the-lake.example";
/** The size of the app's window for it (`apps/prism/shell/src/windows.rs`). */
const WINDOW = { width: 520, height: 640 };
/** The most of the window's foot that the keys of a page under the system's window take up: a quiet line of two rows and the key under it. */
const FOOT_PX = 140;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const step = (what) => console.log(`ok  ${what}`);

/** What the framework puts in a page, as far as the document reads it: what was asked of it, and a way for this proof to say something. */
const FRAMEWORK = `(() => {
  const asked = [];
  let heard, index = 0;
  const refused = [];
  addEventListener("securitypolicyviolation", ({ violatedDirective }) => refused.push(violatedDirective));
  window.host = { asked, refused, says: (message) => heard({ index: index++, message }) };
  let runs = 0;
  window.__TAURI_INTERNALS__ = {
    transformCallback: (run) => ((heard = run), 7),
    unregisterCallback() {},
    async invoke(command, args) {
      // The host takes each in a task of its own: one that is run later may be there first.
      if (runs++ % 2 === 0) for (let turns = 0; turns < 9; turns++) await null;
      asked.push([command, args]);
    },
  };
})()`;

async function run(keep, pictures) {
  const server = createServer(async ({ url }, answer) => {
    const file = { "/system.html": "text/html", "/system.js": "text/javascript", "/nunito.woff2": "font/woff2" }[url];
    if (file) answer.writeHead(200, { "content-type": file }).end(await readFile(at(`../native${url}`)));
    else answer.writeHead(404).end();
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  keep({ close: async () => void server.close() });
  const page = keep(await browser());
  const call = (fn, ...args) => page.call(PAGE, fn, ...args);
  const says = (message) => call((message) => window.host.says(message), message);
  /** What the document said since it handed over its channel. */
  const asked = () => call(() => window.host.asked.slice(1).map(([command, { message }]) => [command, (({ arm: _, ...said }) => said)(JSON.parse(message))]));
  let shots = 0;
  const picture = async (name, window = WINDOW) => {
    // What is laid out for a window of its own is as wide as it, and nothing of it is beyond its edge.
    assert.deepEqual(await call(() => {
      const dialog = [...document.querySelectorAll("dialog")].find(({ open }) => open);
      return [dialog.offsetWidth, dialog.offsetHeight, dialog.scrollWidth <= dialog.clientWidth];
    }), [window.width, window.height, true], name);
    // Its answers stand at its right, and what is too wide there would go out at the left, where nothing scrolls to it.
    assert.deepEqual(await call(() => [...document.querySelectorAll("dialog[open] .answers button")].filter((made) => made.checkVisibility() && made.getBoundingClientRect().left < 0).map((made) => made.textContent)), [], name);
    // A row's keys stand on one line, however many they are: none is left alone under the others. So do those of a CYFR in the list.
    assert.deepEqual(await call(() => [...document.querySelectorAll("dialog[open] .row, dialog[open] .cyfr .beside")].filter((row) => new Set([...row.querySelectorAll(row.matches(".beside") ? ":scope > button" : "button")].map((made) => Math.round(made.getBoundingClientRect().top))).size > 1).map((row) => row.innerText)), [], name);
    // A page of the app's own is one column in the middle of its window: as much room is over it as between it and the line at the window's foot, and it is as far from the left as from the right. The list has the whole window, and a page that the system's own window lies over begins at the top.
    const column = await call(() => {
      const dialog = [...document.querySelectorAll("dialog")].find(({ open }) => open);
      const face = dialog.getAttribute("data-face");
      if (!face || face === "list" || dialog.hasAttribute("data-under") || dialog.scrollHeight > dialog.clientHeight) return null;
      const foot = dialog.querySelector(".foot");
      // What scrolls in a box of its own counts as that box, and not by what of it is out of sight.
      const parts = [...dialog.querySelectorAll("h2, p, button, input, dl, details, .mark, .chip, .trouble, .moving, .terms")].filter((made) => made.checkVisibility() && !foot?.contains(made) && !made.parentElement.closest(".terms") && getComputedStyle(made).position !== "absolute");
      const boxes = parts.map((made) => made.getBoundingClientRect());
      const [top, bottom] = [Math.min(...boxes.map(({ top }) => top)), Math.max(...boxes.map(({ bottom }) => bottom))];
      const title = dialog.querySelector("h2").getBoundingClientRect();
      return { over: top - parseFloat(getComputedStyle(dialog).paddingTop), under: (foot?.getBoundingClientRect().top ?? dialog.clientHeight - parseFloat(getComputedStyle(dialog).paddingBottom)) - bottom, left: title.left, right: dialog.clientWidth - title.right, wide: title.width };
    });
    if (column) {
      assert.ok(Math.abs(column.over - column.under) <= 32 && column.over > 0, `${name}: ${JSON.stringify(column)}`);
      assert.ok(Math.abs(column.left - column.right) <= 1 && column.wide <= 360, `${name}: ${JSON.stringify(column)}`);
    }
    if (!pictures) return;
    shots++;
    // What a guard held back has come to look itself again: nothing is pictured halfway there.
    // What turns for as long as something goes on never comes to rest, and is pictured as it turns. Nor does anything move in a part of the page that is closed.
    await call(() => Promise.allSettled(document.getAnimations().filter((moving) => moving.effect?.getComputedTiming().iterations !== Infinity && moving.effect.target?.checkVisibility() !== false).map((moving) => moving.finished)).then(() => null));
    // As it looks by day and by night.
    for (const look of ["light", "dark"]) {
      await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: look }] });
      await writeFile(join(pictures, `${String(shots).padStart(2, "0")}-${name}-${look}.png`), await page.screenshot());
    }
    await page.devtools("Emulation.setEmulatedMedia", { features: [] });
  };
  const spot = (label) => call((label) => {
    const { x, y, width, height } = [...document.querySelectorAll("dialog[open] button")].find((made) => made.textContent === label).getBoundingClientRect();
    return { x: x + width / 2, y: y + height / 2 };
  }, label);
  const press = async (label) => {
    const { x, y } = await spot(label);
    await page.press(x, y);
  };
  /** Waits until a key of what stands there may be pressed, which the page marks: its guard's time is over, and begins anew with whatever moves, as a letter does that is drawn once its font has come. */
  const ready = () => page.waitFor(PAGE, "that its keys may be pressed", () => document.body.getAttribute("data-held") === "");
  /** The host's own guard is over, and the page's with it. */
  const arms = (token) => says({ t: "arm", token, nth: 1 }).then(ready);

  await page.devtools("Page.addScriptToEvaluateOnNewDocument", { source: FRAMEWORK });
  await page.devtools("Emulation.setDeviceMetricsOverride", { ...WINDOW, deviceScaleFactor: 2, mobile: false });
  await page.goto(`http://127.0.0.1:${server.address().port}/system.html`);
  await page.waitFor(PAGE, "the document's channel", () => window.host?.asked.length === 1);
  assert.deepEqual(await call(() => window.host.asked), [["system_listen", { channel: "__CHANNEL__:7" }]]);
  step("the document hands over its channel first, and says nothing else");

  await says({ t: "card", showing: { token: "one", seq: 1, home: alice }, card });
  await picture("card-held");
  // The page's own guard is over by now.
  await sleep(450);
  await press("Allow once");
  assert.deepEqual(await asked(), [], "the host's guard is not over");
  await arms("one");
  await picture("card");
  await press("Allow once");
  await press("Allow once");
  assert.deepEqual(await asked(), [["system_verdict", { t: "verdict", verdict: "allow_once", token: "one" }]]);
  await says({ t: "close", token: "one", why: "replaced" });
  await says({ t: "card", showing: { token: "two", seq: 2, home: alice }, card: { ...card, title: "Another" } });
  await arms("two");
  // The safe answer has the focus.
  await page.type("\n");
  assert.deepEqual((await asked()).at(-1), ["system_verdict", { t: "verdict", verdict: "deny", token: "two" }]);
  await says({ t: "close", token: "two", why: "answered" });
  await says({ t: "card", showing: { token: "aside", seq: 3, home: alice }, card });
  await arms("aside");
  await picture("card-later");
  await press("Later");
  assert.deepEqual((await asked()).at(-1), ["system_closed", { t: "closed", token: "aside" }]);
  await says({ t: "close", token: "aside", why: "answered" });
  step("a card is answered once, by a mouse and by a key, and not before the host's guard is over, and is set aside by Later");

  // Who is in front is the host's word alone: where a screen reader presses, the page is without the focus for a moment while its window has it. What is said brings back under which arming it was.
  await says({ t: "card", showing: { token: "read", seq: 3, home: alice }, card });
  await arms("read");
  const had = (await asked()).length;
  await says({ t: "hold", token: "read" });
  await sleep(450);
  await press("Allow once");
  assert.equal((await asked()).length, had, "another window is in front");
  await says({ t: "arm", token: "read", nth: 2 });
  await call(() => {
    document.hasFocus = () => false;
    dispatchEvent(new Event("blur"));
  });
  await sleep(100);
  await press("Allow once");
  assert.deepEqual((await asked()).slice(had), [["system_verdict", { t: "verdict", verdict: "allow_once", token: "read" }]]);
  assert.equal(await call(() => JSON.parse(window.host.asked.at(-1)[1].message).arm), 2);
  await call(() => void delete document.hasFocus);
  await says({ t: "close", token: "read", why: "answered" });
  step("nothing is answered from when the host says that another window is in front until it says that this one is, and each answer says under which of its words it was given");

  /** What a page says of the passkey the system asks for stands above the system's window, in the strongest ink. What can be pressed stands at the page's foot, clear of that window: the line that has the way by the browser, and what lets go. */
  const saidAbove = async (what) => {
    const measured = () => call(() => {
      const dialog = document.querySelector("dialog[open]");
      const words = [...dialog.querySelectorAll(":is(h1, h2, h3, p, dt, dd):not(.quiet-line)")].filter((said) => said.checkVisibility() && said.textContent.trim() !== "");
      const inks = new Set([getComputedStyle(dialog).backgroundColor, ...words.map((said) => getComputedStyle(said).color)]);
      const keys = [...dialog.querySelectorAll("button")].filter((key) => key.checkVisibility()).map((key) => key.getBoundingClientRect());
      return [Math.max(...words.map((said) => said.getBoundingClientRect().bottom)), [...inks], dialog.clientHeight - Math.min(...keys.map(({ top }) => top)), dialog.clientHeight - Math.max(...keys.map(({ bottom }) => bottom)), dialog.getAttribute("data-face")];
    });
    for (const value of ["light", "dark"]) {
      await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value }] });
      const [ends, inks, from, to, face] = await measured();
      assert.ok(ends > 0 && ends <= limits.passkey_room_px, `${what} ends at ${ends}`);
      // Every such page is of one frame, and its keys are the last of it: within the foot of the window, whatever stands above.
      assert.deepEqual([face, from <= FOOT_PX, to >= 0], ["signin", true, true], `${what}: the keys stand ${from} to ${to} from the foot`);
      // The system dims all of it: its own ground and its strongest ink are the most there is, black on white by day and white on its dark ground by night.
      const [ground, ...ink] = inks;
      const dark = /^rgb\((\d+), (\d+), (\d+)\)$/.exec(ground).slice(1).every((part) => Number(part) < 64);
      assert.deepEqual([value === "dark" ? dark : ground, ink], [value === "dark" ? true : "rgb(255, 255, 255)", [value === "dark" ? "rgb(255, 255, 255)" : "rgb(0, 0, 0)"]], `${what}, ${value}: ${inks}`);
    }
    await page.devtools("Emulation.setEmulatedMedia", { features: [] });
  };

  const { page: list } = pages.find(({ page }) => page.page === "homes");
  /** Goes on by the Tab key, as whoever has pasted something does. */
  const tab = async () => {
    for (const type of ["keyDown", "keyUp"]) await page.devtools("Input.dispatchKeyEvent", { type, key: "Tab", code: "Tab", windowsVirtualKeyCode: 9 });
  };
  const presses = (type, autoRepeat = false) => page.devtools("Input.dispatchKeyEvent", { type, autoRepeat, key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
  /** Has the window be of `size`. */
  const sized = (size) => page.devtools("Emulation.setDeviceMetricsOverride", { ...size, deviceScaleFactor: 2, mobile: false });
  const escape = async () => {
    await presses("keyDown");
    await presses("keyUp");
    await sleep(50);
  };
  const types = (text) => page.type(text);
  const first = pages.find(({ why }) => why === "the list of whoever has no CYFR yet");
  const of = (said) => pages.find(({ why }) => why === said).page;
  const asking = of("one that says what the system asks a passkey for");
  const lists = {
    "homes-first": first.page,
    "homes-trying": of("the page while a home is gone to from it, of which there is nothing to say yet"),
    "homes-tried": of("one that says what came of the last try"),
    "homes-invited": of("one that an invitation by its private link leads to, where nobody answers: it may have been used"),
    "homes-waiting": of("one whose home has the device wait for its person: it is theirs by now"),
    "homes-confirming": of("one whose person is at their account's page for that"),
    "homes-not-confirmed": of("one that did not take what they signed"),
    "homes-pressed": of("the list, where a home is to say what its person signs"),
    "homes-pressed-waiting": of("one that is to say what its person signs, as they pressed for it"),
    "homes-waiting-here": of("the same where the system asks for the passkey itself"),
    "homes-confirming-instead": of("one whose person is at their account's page, as the system had no passkey to give"),
    "homes-asks": asking,
    "homes-asks-back": of("the same of one in the list, at a long address, which its person had removed this device at"),
    "homes-asks-widest": { ...asking, confirms: { ...asking.confirms, origin: `https://${"w".repeat(63)}.${"m".repeat(63)}.example` } },
    "homes-asks-by-link": of("the same of one that is reached by a private link"),
    "homes-offered": of("a link that was pressed elsewhere, which stands in the field and is sent by nobody but its person"),
    "homes-notes": of("what there is to say of a home"),
    "homes-asked-anew": of("the homes of somebody after another was signed in here, whose computer has another key for each: one that has it wait, and one where nobody answers by its link, which may not know it"),
    "homes-nobody-yet": of("the page that asks somebody whom this computer does not know for their CYFR: what their passkey signs for it says who they are"),
    "homes-nobody-yet-offered": of("the same where a link to one was pressed elsewhere, and the system asks for a passkey itself"),
    "homes-nobody-yet-asks": of("what the system asks their passkey for there"),
    // A CYFR calls itself what it likes, in as many letters as a name may have: what is signed for stands above the system's window all the same.
    "homes-nobody-yet-asks-longest": ((asks) => ({ ...asks, confirms: { ...asks.confirms, name: "W".repeat(limits.name_chars) } }))(of("what the system asks their passkey for there")),
    "homes-nobody-yet-waits": of("the same before they used any"),
    // As long as it gets: an address of three lines in the title, and two lines of what came of their passkey.
    "homes-nobody-yet-waits-longest": ((waits) => ({ ...waits, adding: { ...waits.adding, name: LONG, home: `https://${LONG}` } }))(of("the same where the system's window went wrong, of somebody who is not known here")),
    "homes-elsewhere": of("the one that asks for a home first, where the system had no passkey to give for it"),
    "homes-named": of("the one that adds a home, for whoever has their @name since just now"),
    "homes-computer": of("whose passkey signed it in a browser, and for which CYFR: nothing is done by that before they have said that it is theirs"),
    "homes-computer-by-link": of("the same of somebody who has no name, for a CYFR that is reached by a private link"),
  };
  for (const [name, page] of Object.entries(lists)) {
    await says({ t: "page", showing: { token: name, seq: 3, home: null }, page });
    await arms(name);
    await picture(name);
    let token = name;
    // Whoever has no account yet sees all that they can press there, without scrolling for it.
    if (name.startsWith("homes-nobody-yet-waits")) {
      const stands = await call(() => {
        const dialog = document.querySelector("dialog[open]");
        return { whole: dialog.scrollHeight <= dialog.clientHeight, keys: [...dialog.querySelectorAll("button")].filter((made) => made.checkVisibility()).map((made) => made.textContent) };
      });
      assert.deepEqual(stands, { whole: true, keys: ["Let this computer in", "Get your @name", "Sign in there", "Back"] }, name);
    }
    if (page === first.page) {
      // Whoever pastes a link and goes on by Tab comes to what sends the address, and to nothing that signs out: no key of the page only closes it.
      await call(() => document.querySelector("dialog[open] input").focus());
      await tab();
      assert.equal(await call(() => document.activeElement.textContent), "Add", "after the address");
      // Whoever has none yet is shown how one is started: the key names no address, which is the host's own.
      await press("Set up your own");
      assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "homes", act: { guide: {} } }, token }]);
      // The host shows the page again, which says who is signed in and signs them out: no window has a menu yet.
      token = `${name}-again`;
      await says({ t: "page", showing: { token, seq: 3, home: null }, page });
      await arms(token);
      await press("Sign out");
      assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "homes", act: { sign_out: {} } }, token }]);
    }
    if (name === "homes-tried") {
      // What there is more to say is closed until its person opens it, and is reached by the keyboard as any key is.
      assert.deepEqual(await call(() => [...document.querySelectorAll("dialog[open] details")].map((made) => made.open)), [false]);
      await call(() => document.querySelector("dialog[open] .answers .approve").focus());
      await tab();
      assert.equal(await call(() => document.activeElement.textContent), "Details");
      await types(" ");
      assert.deepEqual(await call(() => [...document.querySelectorAll("dialog[open] details")].map((made) => made.open)), [true]);
      // What it opened moved the keys under it, which wait anew for as long as the guard has them: after that nothing is held back, and its person mends the link or leaves.
      await ready();
      assert.deepEqual(await call(() => [...document.querySelectorAll("dialog[open] button:disabled")].map((made) => made.textContent)), []);
      assert.equal(await call(() => document.querySelector("dialog[open]").getAttribute("data-held")), null);
      await picture(`${name}-details`);
    }
    if (page.confirms) {
      await saidAbove(name);
      // What is signed for stands apart from the word before it, in the app's smallest window too.
      for (const size of [WINDOW, { width: 400, height: WINDOW.height }]) {
        await sized(size);
        const gaps = await call(() => [...document.querySelectorAll("dialog[open] .asked dt")].map((word) => Math.round(word.nextElementSibling.getBoundingClientRect().left - word.getBoundingClientRect().right)));
        assert.ok(gaps.length === 2 && gaps.every((gap) => gap >= 12), `${name} at ${size.width}: ${gaps}`);
      }
      await sized(WINDOW);
      // A window that changed holds its keys until the host says again that they count: it says so once the window has come to rest.
      await sleep(200);
      await says({ t: "arm", token, nth: 2 }).then(ready);
      // The end of an address is there however long it is.
      const said = await call(() => document.querySelector("dialog[open] .asked dd").textContent);
      assert.ok(page.confirms.by_link || page.confirms.origin.endsWith(said.replace("…", "")), said);
      // Whoever is not signed in yet signs in there, and whoever is confirms.
      await press(page.first ? "Sign in there" : "Confirm there");
      assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "homes", act: { confirm: { home: page.confirms.home, in_browser: true } } }, token }]);
      // Whoever lets go of it, by the key or by Escape, has the page that they pressed on, and no list that closes.
      for (const way of ["key", "escape"]) {
        await says({ t: "close", token, why: "answered" });
        token = `${name}-${way}`;
        await says({ t: "page", showing: { token, seq: 3, home: null }, page });
        await arms(token);
        await (way === "key" ? press("Cancel") : escape());
        await until("what was let go of", async () => (await asked()).at(-1)[1].token === token);
        assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "homes", act: { stop: {} } }, token }]);
      }
    }
    if (name === "homes-pressed") {
      // Whoever goes on to something else there has what they pressed for come over none of it: the host hears so at once.
      assert.notEqual((await asked()).at(-1)[1].t, "begins");
      await call(() => document.querySelector("dialog[open] .manage summary").click());
      await until("what they are at", async () => (await asked()).at(-1)[1].t === "begins");
      assert.deepEqual((await asked()).at(-1), ["system_call", { t: "begins", token }]);
    }
    if (name === "homes-waiting") {
      await press("Let this computer in");
      assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "homes", act: { confirm: { home: "https://carol.example" } } }, token }]);
    }
    if (name === "homes-nobody-yet") {
      // Whoever has no CYFR signs in by their passkey alone.
      await press("Sign in without one");
      assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "homes", act: { sign_in: {} } }, token }]);
    }
    if (name === "homes-computer") {
      // Return adds nothing: the dialog has the keyboard, and the press that says it is theirs is one they mean.
      const before = (await asked()).length;
      await types("\n");
      assert.equal((await asked()).length, before);
      await press("Let this computer in");
      assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "homes", act: { add_computer: {} } }, token }]);
    }
    await says({ t: "close", token, why: "replaced" });
  }

  // ── whose computer it is ────────────────────────────────────
  // Whoever comes in by an invitation is told that right under its link, whatever else the page says, and in the app's smallest window and with large letters too.
  const INVITATION = `https://cyfr.run/open#1/4030/tc${"A".repeat(60)}/${"k".repeat(43)}/invite/${"c".repeat(43)}`;
  const RUNS = "Anyone who runs the computer this CYFR is on could read what you keep here.";
  const gone = { home: "http://h-abc.localhost:4030", name: "CYFR", origin: "http://h-abc.localhost:4030", by_link: true, invited: true };
  const { adding: unreached } = lists["homes-invited"];
  const states = {
    "none-yet": first.page,
    "one-more": { ...list, adds: true },
    offered: { ...list, offered: INVITATION },
    connecting: { ...first.page, adding: gone },
    "connecting-one-more": { ...list, adding: gone },
    trouble: { ...first.page, adding: unreached },
    "trouble-one-more": { ...list, adding: unreached },
    list,
  };
  for (const [width, height] of [[WINDOW.width, WINDOW.height], [400, WINDOW.height], [WINDOW.width / 2, WINDOW.height / 2]]) {
    await page.devtools("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 2, mobile: false });
    for (const [state, page_] of Object.entries(states)) {
      const token = `runs-${state}-${width}`;
      await says({ t: "page", showing: { token, seq: 3, home: null }, page: page_ });
      await arms(token);
      const stands = await call((link, runs) => {
        const dialog = document.querySelector("dialog[open]");
        const field = dialog.querySelector("form > input, .pasted input");
        if (!field.disabled) {
          field.value = link;
          field.dispatchEvent(new Event("input", { bubbles: true }));
        }
        const said = [...dialog.querySelectorAll(".runs")].filter((made) => made.checkVisibility());
        const [its, at] = [said[0]?.getBoundingClientRect(), field.getBoundingClientRect()];
        // What else the form shows is beside the field, over it, or under the sentence.
        const others = [...dialog.querySelectorAll("form p, form button, form summary, form .moving")].filter((made) => made !== said[0] && made.checkVisibility() && made.textContent.trim() !== "");
        const between = others.filter((made) => {
          const box = made.getBoundingClientRect();
          return its && box.bottom > at.bottom + 1 && box.top < its.bottom - 1;
        });
        said[0]?.scrollIntoView({ block: "nearest" });
        return { says: said.map((made) => made.textContent).join() === runs, gap: Math.round(its?.top - at.bottom), between: between.map((made) => made.textContent), wide: dialog.scrollWidth <= dialog.clientWidth && its?.left >= at.left - 1 };
      }, INVITATION, RUNS);
      if (pictures) await writeFile(join(pictures, `${token}.png`), await page.screenshot());
      assert.deepEqual([stands.says, stands.gap >= 0 && stands.gap <= 12, stands.between, stands.wide], [true, true, [], true], `${token}: ${stands.gap} under the link`);
      // What was typed stays as the page is shown again: the next one begins with nothing.
      await call(() => {
        const field = document.querySelector("dialog[open] form > input");
        if (field) field.value = "";
        field?.dispatchEvent(new Event("input", { bubbles: true }));
      });
      await says({ t: "close", token, why: "replaced" });
    }
  }
  await page.devtools("Emulation.setDeviceMetricsOverride", { ...WINDOW, deviceScaleFactor: 2, mobile: false });
  step("whose computer a CYFR is on stands right under an invitation's link, in every state of both pages that take one and in the smallest window");

  await says({ t: "page", showing: { token: "three", seq: 3, home: null }, page: list });
  await arms("three");
  await picture("homes");
  // Whoever opens the list to go to another CYFR has typed nothing: no field has the keyboard before they go to it.
  assert.equal(await call(() => document.activeElement.tagName), "DIALOG");
  await page.type("x\n");
  assert.equal((await asked()).at(-1)[1].token === "three", false, "nothing is sent by what is typed at no field");
  // What is done with a CYFR beside opening it stands behind its three dots.
  const menus = () => call(() => [...document.querySelectorAll("dialog[open] .manage")].map((made) => made.open));
  const dots = (nth) => call((nth) => document.querySelectorAll("dialog[open] .manage summary")[nth].click(), nth);
  const middle = (of) => call((of) => {
    const { x, y, width, height } = document.querySelector(of).getBoundingClientRect();
    return { x: x + width / 2, y: y + height / 2 };
  }, of);
  await dots(0);
  await ready();
  await picture("homes-more");
  // A press beside the open menu puts it away, as one puts a menu away, and opens nothing: not the CYFR whose row it fell on.
  const asksBefore = (await asked()).length;
  const beside = await middle("dialog[open] .cyfr:nth-child(2) strong");
  await page.press(beside.x, beside.y);
  assert.deepEqual([await menus(), (await asked()).length], [[false, false], asksBefore]);
  // Nor does the second press of two that follow fast: the menu went from under it.
  await dots(0);
  await ready();
  for (let nth = 0; nth < 2; nth++) await page.press(beside.x, beside.y);
  await sleep(50);
  assert.deepEqual([await menus(), (await asked()).length], [[false, false], asksBefore]);
  // Escape puts the menu away, and not the page, and the keyboard is on the three dots that opened it.
  await ready();
  await dots(0);
  await call(() => document.querySelector("dialog[open] .manage[open] button").focus());
  await escape();
  await until("the menu put away", async () => (await menus()).every((isOpen) => !isOpen));
  assert.deepEqual([await menus(), await call(() => document.querySelector("dialog[open] h2").textContent), (await asked()).length], [[false, false], "Your CYFRs", asksBefore]);
  assert.equal(await call(() => document.activeElement === document.querySelector("dialog[open] .manage summary")), true, "the keyboard is on the three dots");
  // While a menu stands open the list is not drawn anew under it: a press meant for Remove falls on Remove, whatever another CYFR comes to meanwhile.
  await dots(0);
  await says({ t: "close", token: "three", why: "replaced" });
  await says({ t: "page", showing: { token: "three-b", seq: 3, home: null }, page: { ...list, homes: list.homes.map((row, at) => (at === 1 ? { ...row, state: "lost" } : row)) } });
  await arms("three-b");
  assert.deepEqual([await menus(), await call(() => document.querySelector("dialog[open] .cyfrs").innerText.includes("Out of reach"))], [[true, false], false]);
  await press("Remove");
  assert.match(await call(() => document.querySelector("dialog[open] h2").textContent), /^Remove “Alice” from this app\?$/);
  await press("Keep");
  // Back from there, the list is as the host told it last.
  await page.waitFor(PAGE, "the list again", () => document.querySelector("dialog[open] h2").textContent === "Your CYFRs");
  assert.equal(await call(() => document.querySelector("dialog[open] .cyfrs").innerText.includes("Out of reach")), true);
  assert.equal((await asked()).length, asksBefore);
  // A name that is being typed stays while another CYFR comes to stand otherwise, and whoever goes back has the list as it was told last.
  await ready();
  await dots(0);
  await ready();
  await press("Rename");
  await page.waitFor(PAGE, "the name is asked", () => document.querySelector("dialog[open] h2").textContent === "Rename “Alice”");
  await call(() => document.querySelector("dialog[open] input").select());
  await page.type("Work");
  await says({ t: "close", token: "three-b", why: "replaced" });
  await says({ t: "page", showing: { token: "three-e", seq: 3, home: null }, page: list });
  await arms("three-e");
  assert.deepEqual(await call(() => [document.querySelector("dialog[open] h2").textContent, document.querySelector("dialog[open] input").value, document.activeElement === document.querySelector("dialog[open] input")]), ["Rename “Alice”", "Work", true]);
  await picture("homes-rename-typed");
  // What was typed goes with it, which is said first: the second press closes it.
  await press("Cancel");
  await ready();
  await press("Cancel");
  await page.waitFor(PAGE, "the list again", () => document.querySelector("dialog[open] h2").textContent === "Your CYFRs");
  assert.equal(await call(() => document.querySelector("dialog[open] .cyfrs").innerText.includes("Out of reach")), false);
  // The host heard that something was typed, under each page's token, and nothing else.
  assert.deepEqual([...new Set((await asked()).slice(asksBefore).map(([, said]) => `${said.t} ${said.token}`))], ["typed three-b", "typed three-e"]);
  await says({ t: "close", token: "three-e", why: "replaced" });
  // With large letters the window has half its width for them: each CYFR is still said by its name, and what it does stands under that.
  await page.devtools("Emulation.setDeviceMetricsOverride", { width: WINDOW.width / 2, height: WINDOW.height / 2, deviceScaleFactor: 4, mobile: false });
  await says({ t: "page", showing: { token: "three-c", seq: 3, home: null }, page: list });
  await arms("three-c");
  if (pictures) await writeFile(join(pictures, "homes-large-letters.png"), await page.screenshot());
  assert.deepEqual(await call(() => [...document.querySelectorAll("dialog[open] .cyfr .meta strong")].map((made) => {
    const { left, right, width } = made.getBoundingClientRect();
    return [made.textContent, left >= 0 && right <= innerWidth && width >= 30 && made.scrollWidth <= made.clientWidth + 1];
  })), [["Alice", true], ["Bob", true]]);
  // The first of them is in sight as the page comes, beside its tile, and nothing of the page is beyond its side.
  assert.deepEqual(await call(() => {
    const [name, tile] = [".meta strong", ".tile"].map((of) => document.querySelector(`dialog[open] .cyfr ${of}`).getBoundingClientRect());
    const dialog = document.querySelector("dialog[open]");
    const words = [...document.querySelectorAll("dialog[open] .cyfr .stands > span:not([class])")].every((made) => made.getBoundingClientRect().height < 80);
    return [name.bottom <= innerHeight, Math.abs(name.top - tile.top) < 24, dialog.scrollWidth <= dialog.clientWidth, document.querySelector("dialog[open] .cyfrs").scrollWidth <= document.querySelector("dialog[open] .cyfrs").clientWidth, words, dialog.scrollTop, document.activeElement.tagName];
  }), [true, true, true, true, true, 0, "DIALOG"]);
  await says({ t: "close", token: "three-c", why: "replaced" });
  // The line above a card stays a line with a long address and large letters: name, address and account each have the width of it.
  const long = "ec2-203-0-113-25.eu-central-1.compute.example.com";
  for (const [wide, most] of [[WINDOW.width, 140], [Math.round(WINDOW.width / 1.5), 200]]) {
    await page.devtools("Emulation.setDeviceMetricsOverride", { width: wide, height: WINDOW.height, deviceScaleFactor: 2, mobile: false });
    await says({ t: "card", showing: { token: `long-${wide}`, seq: 3, home: { ...alice, name: long, origin: `https://${long}` } }, card });
    await arms(`long-${wide}`);
    const high = await call(() => document.querySelector("dialog[open] .whose").getBoundingClientRect().height);
    assert.ok(high <= most, `the line is ${high} high at ${wide} wide`);
    if (pictures) await writeFile(join(pictures, `card-long-address-${wide}.png`), await page.screenshot());
    await says({ t: "close", token: `long-${wide}`, why: "replaced" });
  }
  await page.devtools("Emulation.setDeviceMetricsOverride", { ...WINDOW, deviceScaleFactor: 2, mobile: false });
  // At the last row that is seen there is no room under it: its menu opens upward, and all of it is in sight.
  await says({ t: "page", showing: { token: "three-d", seq: 3, home: null }, page: of("what there is to say of a home") });
  await arms("three-d");
  const up = await call(() => {
    const within = document.querySelector("dialog[open] .cyfrs").getBoundingClientRect();
    const last = document.querySelectorAll("dialog[open] .manage")[5];
    // Its row begins right over the list's lower edge.
    last.closest(".cyfr").scrollIntoView({ block: "end" });
    document.querySelector("dialog[open] .cyfrs").scrollTop -= last.closest(".cyfr").offsetHeight - 64;
    last.querySelector("summary").click();
    return new Promise((resolve) => setTimeout(() => {
      const box = last.querySelector("div").getBoundingClientRect();
      resolve([last.hasAttribute("data-up"), box.top >= within.top && box.bottom <= within.bottom]);
    }, 100));
  });
  assert.deepEqual(up, [true, true]);
  await picture("homes-more-upward");
  await dots(5);
  await says({ t: "close", token: "three-d", why: "replaced" });
  await says({ t: "page", showing: { token: "three", seq: 3, home: null }, page: list });
  await arms("three");
  // The whole row opens its CYFR: a press on its name does, as one on its key.
  const name = await call(() => {
    const { x, y, width, height } = [...document.querySelectorAll("dialog[open] button.opens strong")].find((made) => made.textContent === "Alice").getBoundingClientRect();
    return { x: x + width / 2, y: y + height / 2 };
  });
  await ready();
  await page.press(name.x, name.y);
  assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "homes", act: { show: { home: alice.origin } } }, token: "three" }]);
  await says({ t: "close", token: "three", why: "replaced" });
  await says({ t: "page", showing: { token: "three", seq: 3, home: null }, page: list });
  await arms("three");
  await call(() => document.querySelector("dialog[open] input").focus());
  await page.type("carol\n");
  assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "homes", act: { add: { address: "carol" } } }, token: "three" }]);
  await says({ t: "close", token: "three", why: "replaced" });
  await says({ t: "page", showing: { token: "four", seq: 4, home: null }, page: list });
  await says({ t: "say", token: "four", field: "address", refusal: { class: "invalid_argument", reason: "no_address", message: "That’s not a CYFR’s link. One looks like cyfr.example.com.", stage: "surface" } });
  await page.waitFor(PAGE, "the refusal", () => document.querySelector("dialog[open] .status").textContent !== "");
  assert.equal(await call(() => document.querySelector("dialog[open] input").value), "carol");
  await arms("four");
  await picture("homes-refused");
  step("a page takes what is typed at once, sends it, and keeps it where the host does not take it");

  const headers = Array.from({ length: 24 }, (_, at) => ({ label: `Header ${at + 1}`, value: `value-${at + 1} `.repeat(6), untrusted: true }));
  await says({ t: "card", showing: { token: "long", seq: 4, home: alice }, card: { ...card, title: "Send a long request", facts: headers, verdicts: ["deny", "allow_once", "allow_always"] } });
  await arms("long");
  /** How many of its answers are in the window, and what it says of the rest of it. */
  const foot = () => call(() => {
    const dialog = document.querySelector("dialog[open]");
    const seen = [...dialog.querySelectorAll(".answers button")].filter((made) => made.getBoundingClientRect().bottom <= innerHeight && made.getBoundingClientRect().top >= 0);
    return [seen.length, dialog.querySelector(".more").textContent];
  });
  assert.deepEqual(await foot(), [4, "More below. Read to the end first."]);
  /** Where *Deny* stands in the window, and what the guard holds back. */
  const stood = () => call(() => {
    const deny = [...document.querySelectorAll("dialog[open] button")].find((made) => made.textContent === "Deny");
    return [Math.round(deny.getBoundingClientRect().y), document.body.getAttribute("data-held")];
  });
  const before = await stood();
  assert.equal(before[1], "", "the guard is over");
  // What approves is read while the card is: its words stand out from it as text has to, by day and by night, and nothing of it is faded.
  for (const look of ["light", "dark"]) {
    await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: look }] });
    await page.waitFor(PAGE, "the guard to be over", () => document.body.getAttribute("data-held") === "" && document.getAnimations().length === 0);
    const [faded, apart] = await call(() => {
      const light = (colour) => {
        const [red, green, blue] = colour.match(/[\d.]+/g).slice(0, 3).map((part) => (part / 255 <= 0.03928 ? part / 255 / 12.92 : ((part / 255 + 0.055) / 1.055) ** 2.4));
        return 0.2126 * red + 0.7152 * green + 0.0722 * blue;
      };
      const { opacity, color, backgroundColor } = getComputedStyle([...document.querySelectorAll("dialog[open] button")].find((made) => made.textContent === "Allow once"));
      const [ink, ground] = [light(color), light(backgroundColor)];
      return [opacity, (Math.max(ink, ground) + 0.05) / (Math.min(ink, ground) + 0.05)];
    });
    assert.deepEqual([faded, apart >= 4.5], ["1", true], `${look}: ${apart}`);
  }
  await page.devtools("Emulation.setEmulatedMedia", { features: [] });
  await page.waitFor(PAGE, "the guard to be over", () => document.body.getAttribute("data-held") === "");
  await picture("card-long");
  await press("Allow once");
  assert.notEqual((await asked()).at(-1)[1].token, "long", "it was not read to its end");
  await call(() => {
    const dialog = document.querySelector("dialog[open]");
    dialog.scrollTop = dialog.scrollHeight;
  });
  await page.waitFor(PAGE, "the card read", () => !document.querySelector("dialog[open]").hasAttribute("data-unread"));
  assert.deepEqual(await foot(), [4, ""]);
  assert.deepEqual(await stood(), before, "no answer moved as the word that there is more went, and none waits anew");
  await picture("card-long-read");
  await ready();
  await press("Allow once");
  assert.deepEqual((await asked()).at(-1), ["system_verdict", { t: "verdict", verdict: "allow_once", token: "long" }]);
  await says({ t: "close", token: "long", why: "answered" });
  // What a card would send is part of what is read: a long one makes the card long, and is no box of its own to scroll.
  const payload = [...Array.from({ length: 60 }, (_, at) => `line ${at + 1} of what would be sent`), "x".repeat(200)].join("\n");
  await says({ t: "card", showing: { token: "sent", seq: 4, home: alice }, card: { ...card, kind: "ask", title: "Send an email", payload, verdicts: ["deny", "allow_once"] } });
  await arms("sent");
  assert.deepEqual(await foot(), [3, "More below. Read to the end first."]);
  assert.deepEqual(await call(() => {
    const [dialog, pre] = [document.querySelector("dialog[open]"), document.querySelector("dialog[open] pre")];
    return [pre.scrollHeight <= pre.clientHeight + 1, dialog.scrollHeight > dialog.clientHeight, pre.scrollWidth <= pre.clientWidth];
  }), [true, true, true]);
  await says({ t: "close", token: "sent", why: "replaced" });
  // A file's card has its first lines and says how many more there are. All of it comes where it stood, as the letters it has, and is read to its end before it is allowed.
  const part = (is, text) => ({ is, text });
  const added = Array.from({ length: 60 }, (_, at) => `${at + 1}. ${at === 7 ? "<img src=x onerror=alert(1)>" : "buy what the list says, ".repeat(1 + (at % 4))}`).join("\n");
  const writes = {
    parts: [part("left_out", "16 unchanged lines"), part("same", "## Friday\n\n- [ ] call Tomas"), part("gone", "- [ ] pay the invoice"), part("new", added), part("same", "## Saturday")],
    beside: "2 characters here are invisible. Their codes are shown instead.",
  };
  const file = { ...card, title: "Change a file", line: "storage", facts: [{ label: "Path", value: "notes/plan.md", untrusted: true }, { label: "Size", value: "4 KB", untrusted: false }], verdicts: ["deny", "allow_once", "allow_always"] };
  await says({ t: "card", showing: { token: "file", seq: 4, home: alice }, card: { ...file, writes } });
  await arms("file");
  const closed = "Show what is written (56 more lines)";
  assert.deepEqual(await call(() => [...document.querySelectorAll("dialog[open] section :is(h3, p, button)")].map((made) => made.textContent)), ["What changes", "16 unchanged lines", "Removed", "New", closed]);
  await picture("card-file");
  await call(() => {
    const dialog = document.querySelector("dialog[open]");
    dialog.scrollTop = dialog.scrollHeight;
  });
  await page.waitFor(PAGE, "the card read", () => !document.querySelector("dialog[open]").hasAttribute("data-unread"));
  await picture("card-file-read");
  await press(closed);
  assert.equal(await call(() => document.querySelector("dialog[open] .more").textContent), "More below. Read to the end first.");
  assert.deepEqual(await call(() => {
    const dialog = document.querySelector("dialog[open]");
    const { scrollWidth, clientWidth } = dialog.querySelector(".file");
    return [dialog.querySelectorAll("img").length, scrollWidth <= clientWidth, document.activeElement.textContent, dialog.querySelector(".unseen").textContent];
  }), [0, true, "Show less", writes.beside]);
  await ready();
  await press("Allow once");
  assert.notEqual((await asked()).at(-1)[1].token, "file", "it was not read to its end");
  await picture("card-file-whole");
  await call(() => {
    const dialog = document.querySelector("dialog[open]");
    dialog.scrollTop = dialog.scrollHeight;
  });
  await page.waitFor(PAGE, "the card read", () => !document.querySelector("dialog[open]").hasAttribute("data-unread"));
  await ready();
  await press("Allow once");
  assert.deepEqual((await asked()).at(-1), ["system_verdict", { t: "verdict", verdict: "allow_once", token: "file" }]);
  await says({ t: "close", token: "file", why: "answered" });
  await says({ t: "card", showing: { token: "fresh", seq: 4, home: alice }, card: { ...file, title: "Write a file", writes: { parts: [part("new", "# Plan\n\nCall Tomas.")] } } });
  await arms("fresh");
  await picture("card-file-new");
  await says({ t: "close", token: "fresh", why: "replaced" });
  step("a card longer than the window keeps its answers in view and still, takes no approving one before it was read to its end, and counts what it would send as part of it");

  await says({ t: "card", showing: { token: "lost", seq: 5, home: alice }, card: { ...card, deadline: Date.now() + 90_000 }, own: true, again: true });
  await arms("lost");
  assert.deepEqual(await call(() => [...document.querySelectorAll("dialog[open] button")].map((made) => made.textContent)), ["Deny", "Allow once"], "one this app waits for is not set aside");
  assert.match(await call(() => document.querySelector("dialog[open]").textContent), /this request changed after you signed.*for \d+ more seconds/);
  await picture("card-again");
  await says({ t: "close", token: "lost", why: "expired" });
  await says({ t: "page", showing: { token: "over", seq: 5, home: alice }, page: { page: "notice", notice: "card", title: card.title, why: "expired" } });
  await arms("over");
  await picture("card-over");
  await press("Close");
  await until("that it is closed", async () => (await asked()).at(-1)[1].token === "over");
  assert.deepEqual((await asked()).at(-1), ["system_closed", { t: "closed", token: "over" }]);
  await says({ t: "close", token: "over", why: "answered" });
  await says({ t: "page", showing: { token: "unfinished", seq: 5, home: null }, page: { page: "notice", notice: "not_finished" } });
  await arms("unfinished");
  await picture("not-finished");
  await says({ t: "close", token: "unfinished", why: "answered" });
  step("a card says that it stands for one that was signed, and what is over is said on a page that is only read");

  // The person signs, the computer asks for their password, and its window goes while they type it.
  await says({ t: "card", showing: { token: "signs", seq: 5, home: alice }, card: signed(), own: true, filled: true });
  await arms("signs");
  await press("Sign");
  assert.deepEqual((await asked()).at(-1), ["system_verdict", { t: "verdict", verdict: "sign", token: "signs" }]);
  await says({ t: "wait", token: "signs" });
  await picture("card-asks-the-computer");
  const signing = (await asked()).length;
  await page.type("love");
  await says({ t: "close", token: "signs", why: "replaced" });
  await says({ t: "card", showing: { token: "unsigned", seq: 5, home: alice }, card: signed(), own: true, filled: true });
  await says({ t: "say", token: "unsigned", refusal: UNANSWERED });
  const arming = arms("unsigned");
  for (let nth = 0; nth < 3; nth++) await page.type("lace\n");
  await arming;
  await page.type(" \n");
  assert.deepEqual([(await asked()).length, await call(() => document.activeElement === document.querySelector("dialog[open]"))], [signing, true], "what was typed for the computer answers nothing");
  await ready();
  await picture("card-got-no-answer");
  // Return alone does nothing, and what was filled in is thrown away by a second press of its own.
  await page.type("\n");
  await press("Cancel");
  await ready();
  assert.equal((await asked()).length, signing);
  await picture("card-cancel-said-once");
  await press("Cancel");
  assert.deepEqual((await asked()).slice(signing), [["system_verdict", { t: "verdict", verdict: "cancel", token: "unsigned" }]]);
  await says({ t: "close", token: "unsigned", why: "answered" });
  await says({ t: "page", showing: { token: "gone", seq: 5, home: alice }, page: { page: "notice", notice: "lost", title: signed.title, again: true } });
  await arms("gone");
  await picture("card-lost");
  await says({ t: "close", token: "gone", why: "answered" });
  step("what is typed for the computer's own prompt answers no card, which says that nobody answered, and is cancelled by a second press where a form was filled in for it");

  await says({ t: "page", showing: { token: "keyring", seq: 5, home: null }, page: { ...list, homes: list.homes.map((row) => ({ ...row, state: "key_locked" })) } });
  await arms("keyring");
  await picture("homes-keyring");
  await press("Unlock keyring");
  assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "homes", act: { unlock: {} } }, token: "keyring" }]);
  await says({ t: "close", token: "keyring", why: "answered" });
  step("an app that is locked because the keyring is names it, and has it asked again at a press");

  const updates = [
    ["asks", { this: "2.1.0", newer: "2.2.0", older: ["Alice"], unknown: ["Bob"], unsent: ["Alice"], why: null, notes: "github.com/cyfrworks/cyfr/releases" }],
    ["fetching", { newer: "2.2.0" }],
    ["installing", { newer: "2.2.0" }],
    ["fetched", { newer: "2.2.0", command: `sudo apt install /home/alice/.cache/${APP.identifier}/cyfr_2.2.0_amd64.deb` }],
  ];
  for (const [step, with_] of updates) {
    const token = `update-${step}`;
    await says({ t: "page", showing: { token, seq: 5, home: null }, page: { page: "update", step, ...with_ } });
    await arms(token);
    await picture(`update-${step}`);
    await says({ t: "close", token, why: "replaced" });
  }
  await press("Copy");
  assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "update" }, token: "update-fetched" }]);
  await says({ t: "close", token: "update-fetched", why: "answered" });
  // Once the app is the newer one it says so, once.
  await says({ t: "page", showing: { token: "updated", seq: 5, home: null }, page: { page: "notice", notice: "updated", version: "2.2.0" } });
  await arms("updated");
  await picture("update-done");
  await says({ t: "close", token: "updated", why: "answered" });
  step("an update is asked, fetched and put in place on one page, and its command is copied by the host");

  const signsOut = { page: "sign_out", unsent: [] };
  for (const [token, leaves] of Object.entries({
    "unsent-quit": { page: "unsent", leaving: "quit", homes: ["Alice", "Bob"] },
    "sign-out": { ...signsOut, deadline: Date.now() + 60_000 },
    "sign-out-unsent": { ...signsOut, unsent: ["Alice", "Bob"], others: true, deadline: Date.now() + 60_000 },
  })) {
    await says({ t: "page", showing: { token, seq: 5, home: null }, page: leaves });
    await arms(token);
    await picture(token);
    // Return stays: whoever leaves does so by a press of its own.
    await page.type("\n");
    await until("they stay", async () => (await asked()).at(-1)[1].token === token);
    assert.deepEqual((await asked()).at(-1), ["system_closed", { t: "closed", token }]);
    await says({ t: "close", token, why: "answered" });
  }
  for (const [nth, [leaves, key, submit]] of [
    [{ page: "unsent", leaving: "quit", homes: ["Alice"] }, "Quit", { page: "unsent" }],
    [signsOut, "Sign out", { page: "sign_out", act: { sign_out: {} } }],
    [signsOut, "Sign out and remove everything from this computer", { page: "sign_out", act: { remove: {} } }],
  ].entries()) {
    const token = `leaves-${nth}`;
    await says({ t: "page", showing: { token, seq: 6, home: null }, page: leaves });
    await arms(token);
    await press(key);
    assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit, token }]);
    await says({ t: "close", token, why: "answered" });
  }
  step("whoever leaves is told what is not sent, stays by Return, and goes by the page's own keys: one of them has everything removed");

  for (const seen of ["dock", "clock", "panel", "nowhere"]) {
    const token = `stays-${seen}`;
    await says({ t: "page", showing: { token, seq: 6, home: null }, page: { page: "stays", seen } });
    await arms(token);
    await picture(token);
    await page.type("\n");
    await until("they have read it", async () => (await asked()).at(-1)[1].token === token);
    assert.deepEqual((await asked()).at(-1), ["system_closed", { t: "closed", token }]);
    await says({ t: "close", token, why: "answered" });
  }
  await says({ t: "page", showing: { token: "stays", seq: 6, home: null }, page: { page: "stays", seen: "dock" } });
  await arms("stays");
  await press("Quit CYFR");
  assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "stays" }, token: "stays" }]);
  await says({ t: "close", token: "stays", why: "answered" });
  step("an app that goes on without its window says so on one page, which Return closes, and its person may quit there");

  await says({ t: "ask", showing: { token: "ask", seq: 5, home: alice }, ask: "open_link", facts: [{ label: "Address", value: "example.com", untrusted: true }] });
  const stands = () => call(() => [...document.querySelectorAll("dialog[open]")].map((dialog) => [dialog.querySelector("h2").textContent, dialog.querySelectorAll("button:enabled").length]));
  // A browser closes a dialog at a second Escape whatever its page says.
  for (let nth = 0; nth < 3; nth++) await escape();
  await until("that it is closed, and stands", async () => (await asked()).at(-1)[1].token === "ask" && (await stands())[0]?.[1] === 0);
  assert.deepEqual([(await asked()).at(-1), await stands()], [["system_closed", { t: "closed", token: "ask" }], [["Open this in your browser?", 0]]]);
  await says({ t: "close", token: "ask", why: "answered" });
  assert.deepEqual(await stands(), []);
  step("a question that is closed before the host takes an answer stands until the host has it go");

  const signIns = pages.filter(({ page }) => page.page === "sign_in");
  for (const [nth, { page: signIn }] of signIns.entries()) {
    const token = `sign-in-${nth}`;
    await says({ t: "page", showing: { token, seq: 6 + nth, home: null }, page: signIn });
    await arms(token);
    await picture(`sign-in-${signIn.step}${signIn.passkey ? "-here" : ""}${signIn.offered ? "-offered" : ""}${signIn.left ? `-${signIn.left}` : ""}${signIn.held_up ? "-held-up" : ""}${signIn.why ? `-${signIn.why}` : ""}`);
    if (signIn.step === "passkey") await saidAbove(token);
    // Whoever has a key here that does not open has everything removed there, and may think better of it.
    if (signIn.why === "key_unopened" || signIn.why === "unread") {
      await press("Remove everything from this computer");
      await ready();
      await press("Keep");
      await ready();
    }
    // Return begins a sign-in, and does not call one off that is under way. Where what is kept can't be read it begins none: the key that leads on there removes it, and is pressed by nobody who only meant to go on.
    const before = (await asked()).length;
    await page.type("\n");
    assert.deepEqual((await asked()).slice(before).map(([, { submit }]) => submit.act), signIn.step === "start" || (signIn.step === "failed" && signIn.why !== "unread") ? [{ start: {} }] : [], signIn.step);
    if (signIn.step === "failed") await says({ t: "say", token, refusal: { class: "unavailable", reason: "busy", message: "Not now.", stage: "surface" } });
    // So it is in the app's smallest window, and with large letters, where the window has half its width and height for them: the page begins at its top then, and scrolls.
    for (const [look, size, scale] of [["small", { width: 400, height: WINDOW.height }, 2], ["large", { width: WINDOW.width / 2, height: WINDOW.height / 2 }, 4]]) {
      await page.devtools("Emulation.setDeviceMetricsOverride", { ...size, deviceScaleFactor: scale, mobile: false });
      await ready();
      await picture(`sign-in-${nth}-${look}`, size);
    }
    await page.devtools("Emulation.setDeviceMetricsOverride", { ...WINDOW, deviceScaleFactor: 2, mobile: false });
    // A window that changed holds its keys until the host says again that they count.
    await says({ t: "arm", token, nth: 2 }).then(ready);
  }
  step("each step of a sign-in is shown in the app's window as a column in its middle, in the smallest window and with large letters too, and Return begins one and ends none");

  const makings = pages.filter(({ page }) => page.page === "making");
  for (const [nth, { page: making, why }] of makings.entries()) {
    const token = `making-${nth}`;
    await says({ t: "page", showing: { token, seq: 40 + nth, home: null }, page: making });
    await arms(token);
    await picture(`making-${making.step}-${nth}`);
    // Each is a page with something on it, in words of its own: nothing of what the host left unsaid is spelled out.
    const [said, wide] = await call(() => [document.querySelector("dialog[open]").textContent, document.querySelector("dialog[open]").scrollWidth <= document.querySelector("dialog[open]").clientWidth]);
    assert.deepEqual([said.length > 0, said.includes("undefined"), wide], [true, false, true], why);
    if (making.step === "passkey") await saidAbove(token);
    // Return makes nothing and drops nothing where the page has no field for it: only a name that is typed is sent by it.
    if (making.step !== "name" && making.step !== "another" && making.step !== "finish" && making.step !== "failed" && making.step !== "terms" && making.step !== "saved") {
      const before = (await asked()).length;
      await page.type("\n");
      assert.equal((await asked()).length, before, why);
    }
  }
  // Terms as long as real ones, with what they are made of: the box that holds them scrolls, and what accepts them and sends the name stays in sight, in the app's smallest window too.
  const manyWords = `# Terms\n\n${Array.from({ length: 12 }, (_, nth) => `## Part ${nth + 1}\n\nWhat **we** keep of an account, and what nobody but its person has: said in as many words as such a part takes, so that it runs over some lines of the box.\n\n- one thing\n- [another](https://cyfr.run/privacy)`).join("\n\n")}`;
  const withTerms = makings.find(({ page }) => page.step === "name" && page.terms).page;
  for (const [look, size] of [["window", WINDOW], ["small", { width: 400, height: WINDOW.height }]]) {
    await page.devtools("Emulation.setDeviceMetricsOverride", { ...size, deviceScaleFactor: 2, mobile: false });
    const token = `making-terms-${look}`;
    await says({ t: "page", showing: { token, seq: 90, home: null }, page: { ...withTerms, terms: { ...withTerms.terms, text: manyWords } } });
    await arms(token);
    await picture(token, size);
    const stands = await call(() => {
      const dialog = document.querySelector("dialog[open]");
      const terms = dialog.querySelector(".terms");
      const seen = (made) => made.getBoundingClientRect().bottom <= innerHeight && made.getBoundingClientRect().top >= 0;
      return { scrolls: terms.scrollHeight > terms.clientHeight, page: dialog.scrollHeight <= dialog.clientHeight, tick: seen(dialog.querySelector(".tick")), key: seen(dialog.querySelector("button.approve")), marks: /[#*[\]]|^- /m.test(terms.textContent) };
    });
    assert.deepEqual(stands, { scrolls: true, page: true, tick: true, key: true, marks: false }, look);
    // Whoever has the keyboard alone reads all of them: Tab comes from the name to their box, whose keys scroll it, and goes on to the tick.
    await call(() => document.querySelector("dialog[open] .named input").focus());
    await tab();
    assert.equal(await call(() => document.activeElement.className), "terms", look);
    for (const type of ["keyDown", "keyUp"]) await page.devtools("Input.dispatchKeyEvent", { type, key: "PageDown", code: "PageDown", windowsVirtualKeyCode: 34 });
    await sleep(200);
    assert.ok((await call(() => document.querySelector("dialog[open] .terms").scrollTop)) > 0, `${look}: the box scrolls by its keys`);
    await tab();
    assert.equal(await call(() => document.activeElement.type), "checkbox", look);
  }
  await page.devtools("Emulation.setDeviceMetricsOverride", { ...WINDOW, deviceScaleFactor: 2, mobile: false });
  step("each step of an account that is made in the app is a page in its window, the one under the system's window says what the passkey is for above it, and long terms scroll in their box while what accepts them stays in sight");

  const answers = {
    ...HELD,
    "system.answers": { answers: { answers: ANSWERS, more: false } },
    "vault.intake": { intake: { home: "abcdefghijklmnop", athanor: "ath_01a09fee-045b-770b-b745-a62792bb8798", ...intake } },
    "shared_thread.everyone": reads("shared_thread.everyone", {}),
    "shared_thread.list": { threads: { more: false, threads: [] } },
    "athanor.get": reads("athanor.get", {}),
  };
  const credential = { entry: "ent_01a09fee-045b-770b-b745-a62792bb8798", name: "OpenAI", kind: "api_key", hosts: ["api.openai.com"], state: "live", shareable: "now", disclosable: false, revision: 1 };
  /** Shows a form of the home's, answers what it asks as it asks, and resolves once `shown` stands there. */
  let answered = (await asked()).length;
  const answer = async (more = {}) => {
    for (const [, { t, token, id, op }] of (await asked()).slice(answered)) {
      answered++;
      if (t === "call") await says({ t: "ret", token, id, ok: { ...answers, ...more }[op] ?? { done: {} } });
    }
  };
  const opens = async (form, shown, more = {}) => {
    const token = `form-${form}`;
    await says({ t: "page", showing: { token, seq: 20, home: alice }, page: { page: "form", form, accounts: "accounts.example" } });
    await until(`the form ${form}`, async () => (await answer(more), await call((shown) => document.querySelector("dialog[open]").innerText.includes(shown), shown)));
    await arms(token);
    await ready();
    // Where what came of a press is said stays in the window with the answers, however long the form is.
    assert.deepEqual(await call(() => {
      const says = document.querySelector("dialog[open] .answers .status");
      const { top, bottom } = says.getBoundingClientRect();
      return [says.getAttribute("role"), top >= 0 && bottom <= innerHeight, bottom - top, says.checkVisibility()];
    }), ["status", true, 0, true], form);
    await picture(`form-${form}`);
    return token;
  };
  const secret = await opens("secret", "Add a credential");
  const fills = (label, text) => call((label) => [...document.querySelectorAll("dialog[open] label")].find((made) => made.innerText.startsWith(label)).querySelector("input").focus(), label).then(() => page.type(text));
  await fills("Name", "Mine");
  await fills("API key", "sk-typed-here");
  await fills("Hosts it may", "api.example.com\n");
  await until("the sealed secret", async () => (await answer(), (await asked()).some(([, { op }]) => op === "vault.put")));
  const sent = await asked();
  assert.deepEqual(sent.find(([, { op }]) => op === "vault.put")[1].args.sealed.kid, intake.kid);
  assert.equal(JSON.stringify(sent).includes("sk-typed-here"), false, "the host is never handed what was typed");
  // That it closed is not the last it says: soon after, it says that nothing is typed there any more.
  await until("the form's end", async () => (await answer(), (await asked()).some(([, { t, token }]) => t === "closed" && token === secret)));
  step("a credential is typed, sealed in the page itself, and handed to the host sealed");

  await says({ t: "close", token: secret, why: "answered" });
  await opens("secret", "Add a credential");
  await fills("Name", "Mine");
  const typed = (await asked()).length;
  // Held for a second, and pressed twice at once: neither closes it.
  await presses("keyDown");
  for (let nth = 0; nth < 20; nth++) await presses("keyDown", true).then(() => sleep(50));
  await presses("keyUp");
  await fills("Name", "2");
  await escape();
  await escape();
  // The host is told that something is typed there, and that it was said: the window's own close goes by that.
  const said = (await asked()).slice(typed).map(([, { t, is }]) => [t, is]);
  assert.deepEqual([said.every(([t]) => t === "typed"), said.at(-1)], [true, ["typed", false]]);
  assert.equal(await call(() => document.querySelector("dialog[open] .status").textContent), "Press Cancel again to discard what you typed.");
  await picture("form-cancel-said-once");
  await sleep(400);
  await escape();
  assert.deepEqual((await asked()).at(-1), ["system_closed", { t: "closed", token: "form-secret" }]);
  step("a form that holds what was typed is closed by a second press, which it says");

  await opens("pair", "needs a Chat bot token", { "vault.list": { entries: { more: false, entries: [{ ...credential, name: "Bot", kind: "chat" }] } } });
  await opens("share", "One person", { "vault.list": { entries: { more: false, entries: [credential] } } });
  await opens("security", "Sign out of this app");
  const numbers = (await asked()).filter(([, { t, token }]) => t === "call" && token === "form-security").map(([, { id }]) => id);
  assert.deepEqual([numbers.length > 9, numbers], [true, [...numbers].sort((one, other) => one - other)], "each call is there before the next");
  await says({ t: "page", showing: { token: "works", seq: 30, home: alice }, page: { page: "works" } });
  await arms("works");
  await picture("works");
  await says({ t: "page", showing: { token: "done", seq: 31, home: alice }, page: { page: "form", form: "security", accounts: "accounts.example", done: { op: "invitation.create", args: { label: "Sam" }, title: "Invite Sam", ok: { invited: { code: "K7Q2M", expires_at: Date.now() + 7 * 86_400_000 } } } } });
  await arms("done");
  await picture("invited");
  const { page: removed } = pages.find(({ page }) => page.done?.op === "pairing.remove");
  await says({ t: "page", showing: { token: "removed", seq: 32, home: alice }, page: removed });
  await arms("removed");
  await picture("removed");
  const { card: news } = steps.find(({ card }) => card?.device);
  // The key that removes the device has its name, however long that is.
  await says({ t: "card", showing: { token: "news", seq: 33, home: alice }, card: { ...news, device: { ...news.device, name: "m".repeat(64) } } });
  await arms("news");
  await picture("news");
  step("each of the kernel's forms fits the app's window");

  const security = await opens("security", "Sign out of this app");
  const key = "Remove";
  await call((label) => [...document.querySelectorAll("dialog[open] .row button")].find((made) => made.textContent === label).scrollIntoView({ block: "center" }), key);
  await ready();
  await press(key);
  await until("what the row asks", async () => (await asked()).at(-1)[1].op === "pairing.remove");
  // Its home wants a signature: the host has the form go, whose call is answered to nobody, and asks the card.
  const { card: signs } = exchanges.flatMap(({ steps }) => steps).find(({ card }) => card?.kind === "fresh_confirmation");
  await says({ t: "close", token: security, why: "answered" });
  await says({ t: "card", showing: { token: "signs", seq: 40, home: alice }, card: signs });
  await arms("signs");
  assert.deepEqual(await call(() => [[...document.querySelectorAll("dialog[open] h2")].map((made) => made.textContent), document.activeElement.className]), [[signs.title], "safe"]);
  await press("Sign");
  assert.deepEqual((await asked()).at(-1), ["system_verdict", { t: "verdict", verdict: "sign", token: "signs" }]);
  step("a form that the host closes for its card leaves the card alone there, with the focus on its safe answer, and is signed for");

  assert.deepEqual(await call(() => window.host.refused), [], "nothing the document does is against its policy");
  assert.deepEqual(page.troubles.filter((trouble) => !/favicon\.ico/.test(trouble)), [], "no error of Prism's own");
  step("the document's policy refuses nothing of all this, and no error is left that nobody caught");
}

await proof((keep) => run(keep, process.argv[2]));
