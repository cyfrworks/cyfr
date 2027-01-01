// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app as a person has it, whole and real: installed from its
// package on a desktop, signed in to by the system's browser and the account
// pages as they are served, and at two homes, each of them `cyfrd`,
// `cyfr-teller` and Locus. Then what a release of it stands on (N12): that the
// computer's lock stops every signature (`lock.mjs`), and that an application
// that was taken over gets nothing (`wall.mjs`), and that it becomes what its
// own key signed and nothing else (`update.mjs`).
//
//   node tests/prism-app-proof/proof.mjs PACKAGE BESIDE PICTURES [--x11|--wayland] [--keep]
//
// PACKAGE is the package a person installs. In the folder BESIDE are two of the
// same sources that `packages.sh` made: `taken`, whose application was taken
// over (`taken/`), and `older`, which says it is of an older version. A picture of each step goes to
// the folder PICTURES. What is a system's own is in the file of its name beside
// this one: the desktop, its person's hands, and where the homes run.
//
// On Linux the desktop's screen is an X server's, or with --wayland a Wayland
// compositor's, where the lock is not shown. Everything it makes is removed as it
// ends, unless it failed and was told to --keep.

import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { mkdir } from "node:fs/promises";
import { extname, join, resolve } from "node:path";

import { OPEN_MS } from "../../web/prism/test/browser.mjs";
import { lock } from "./lock.mjs";
import { pages, SAYS } from "./pages.mjs";
import { readsPicture, sendsPicture } from "./picture.mjs";
import { stores } from "./stores.mjs";
import { update } from "./update.mjs";
import { nearest, until } from "./waits.mjs";
import { wall } from "./wall.mjs";
import { watched } from "./whose.mjs";

/** The name of the account pages, which the app is built with. */
const ACCOUNTS = "cyfr.run";
const NAME = "ada";
/** What the model of `slice-proof` holds its answer to, and then asks the web for. */
const HELD = "Look up the weather in Paris silently";
const KEY = `sk-proj-${randomBytes(36).toString("base64url")}`;

const [packaged, beside, pictures] = process.argv.slice(2).filter((it) => !it.startsWith("--")).map((it) => resolve(it));
const [taken, older] = ["taken", "older"].map((which) => join(beside, `${which}${extname(packaged)}`));
await mkdir(pictures, { recursive: true });

const began = performance.now();
const said = (what) => console.log(`${((performance.now() - began) / 1000).toFixed(1).padStart(6)} s  ${what}`);

const { begin } = await import({ linux: "./linux.mjs", darwin: "./mac.mjs", win32: "./windows.mjs" }[process.platform]);
const { home, work, desk, ends } = await begin({ accounts: ACCOUNTS, packages: [packaged, taken, older], pictures, keeps: process.argv.includes("--keep"), screen: process.argv.includes("--wayland") ? "wayland" : "x11" }).catch((why) => {
  console.error(why);
  console.error("==> look first at the proof or its machine: it had not come as far as the app");
  process.exit(1);
});
said("the desktop is there, with its homes and the account pages");

/** The account page at `path`, and no other whose path begins so. */
const at = (path) => ({ test: (url) => new URL(url).pathname === path, toString: () => path });
/** In a page: presses what has this id, once it can be seen. */
async function pressed(page, where, id) {
  await page.waitFor(where, `#${id}`, (id) => document.getElementById(id)?.checkVisibility(), id);
  await page.call(where, (id) => document.getElementById(id).click(), id);
}

const app = pages(desk);
/** Says whose it is where the proof stops. */
const whose = watched(desk, ["home.test", "work.test", ACCOUNTS]);
/** Whether the app has a window before its person that is called `title`. */
const isCalled = async (title) => (await desk.shows()).split("\n").includes(`frame: ${title}`);

/** Closes the app and opens it again, where it is at `host` by itself. */
async function opensAgain(host) {
  await desk.closes();
  await desk.opens();
  await desk.sees(SAYS.live(host));
}

/** Whose each part of the app is. */
async function opensLicences() {
  await desk.opensLicences();
  said("the app's menu opens the list of everything of others in its package, as the system opens a text");
}

async function slice() {
  // ── somebody with an account ────────────────────────────────
  await desk.browses(`https://${ACCOUNTS}/account/new`);
  const NEW = at("/account/new");
  const { page: begins, passkeys } = await desk.tab(NEW);
  await begins.waitFor(NEW, "the name's field", () => document.getElementById("name")?.checkVisibility());
  await begins.call(NEW, (name) => {
    const field = document.getElementById("name");
    field.value = name;
    field.dispatchEvent(new Event("input", { bubbles: true }));
    const accept = document.getElementById("accept");
    if (accept.checkVisibility()) accept.click();
  }, NAME);
  await pressed(begins, NEW, "create");
  await pressed(begins, NEW, "saved");
  await begins.waitFor(/\/account\//, "the account", () => document.getElementById("done")?.checkVisibility());
  const held = await passkeys();
  assert.equal(held.length, 1);
  said(`@${NAME} has an account, and a passkey in the browser`);

  // ── signing in to the app ───────────────────────────────────
  await desk.starts();
  // Just installed, all of it and of the engine that it has from the system is read from the disk, which takes a slow Windows 12 s.
  await until("the app's first window", async () => (await desk.shows()).includes(SAYS.signIn), OPEN_MS);
  await desk.sees(SAYS.signIn);
  await desk.picture("asks-to-sign-in");
  said("the app opens and asks its person to sign in");
  await app.signsIn();
  const DEVICE = at("/account/device");
  const { page: signs } = await desk.signsIn(DEVICE, held);
  await signs.waitFor(DEVICE, "who it is for", (name) => document.getElementById("who-name")?.checkVisibility() && document.getElementById("who-name").textContent.startsWith(`@${name} `), NAME);
  await desk.picture("browser-asks");
  said("the system's browser opens on the account's page, which knows whose account was made here");
  await pressed(signs, DEVICE, "use-passkey");
  await signs.waitFor(DEVICE, "that it is signed", () => document.getElementById("signed")?.checkVisibility());
  const written = await signs.call(DEVICE, () => document.documentElement.outerHTML + location.href + JSON.stringify({ ...localStorage }));
  assert.doesNotMatch(written, /signature|client_data|run\.cyfr\.app/, "what was signed stands nowhere in the browser's page");
  await desk.comesBack(signs, DEVICE);
  await desk.sees(SAYS.first);
  assert.match(await desk.shows(), SAYS.signedIn(NAME));
  await desk.picture("add-a-cyfr");
  said("one touch later the browser hands what was signed to the app, which writes it and says whose account it is, over the page that adds a home");

  // ── a home ──────────────────────────────────────────────────
  await app.addsFirst("home.test", home.setup);
  await desk.picture("the-application");
  said("the link of the home's operator is pasted, the home lets the device in, and its application is there");

  {
    const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
    const CASE = process.env.CASE;
    const began = performance.now();
    const says = async (when) => { const t = await desk.trace(); console.log(`TRACE ${((performance.now() - began) / 1000).toFixed(1)} ${when}: ${/the keyboard is at [^|]*/.exec(t)?.[0]}| ${/prism \d+ active \w+/.exec(t)?.[0]} | ${/windows \[.*/.exec(t)?.[0]}`); };
    const fields = async () => (await desk.shows()).split("\n").filter((line) => /^(entry|password text): (Name|Secret|Hosts)/.test(line)).join(" // ");
    const leaves = {
      none: async () => {},
      kill: async () => { await opensLicences(); },
      quit: async () => { await desk.raw("goes", "prism"); await desk.raw("chooses", "CYFR", "Licences"); await desk.sees("licences", "TextEdit"); await desk.keys("cmd+q"); },
      close: async () => { await desk.raw("goes", "prism"); await desk.raw("chooses", "CYFR", "Licences"); await desk.sees("licences", "TextEdit"); await desk.keys("cmd+w"); await wait(800); },
      click: async () => { await desk.raw("goes", "prism"); await desk.raw("chooses", "CYFR", "Licences"); await desk.sees("licences", "TextEdit"); },
    };
    for (let n = 1; n < 5; n++) {
      try {
        await leaves[CASE]();
        for (const ms of [0, 300, 1500]) { await wait(ms); await says(`${CASE} ${n} left ${ms}`); }
        await app.looksAtSettings(); await says("pressed Settings"); await wait(400); await says("400 later");
        if (!(await desk.shows()).includes("button: Add a credential")) { console.log("TRACE no such button, Settings once more"); await app.looksAtSettings(); }
        await desk.presses("button", "Add a credential");
        for (const ms of [0, 200, 600]) { await wait(ms); await says(`pressed Add, ${ms}`); }
        await desk.sees("Hosts it may be sent to"); await says("the form is there");
        await desk.types("entry", "Name", "Kept one"); await says("typed a name"); console.log(`TRACE fields: ${await fields()}`);
        await desk.types("password text", "Secret", "secret-two"); await says("typed a secret"); console.log(`TRACE fields: ${await fields()}`);
        await desk.picture(`${CASE}-${n}`);
        await app.cancels().catch(() => {}); await wait(900); if ((await desk.shows()).includes("Hosts it may be sent to")) await desk.presses("button", "Cancel"); await wait(900);
        await desk.presses("button", "Today").catch(() => {});
      } catch (why) { console.log(`TRACE ${CASE} ${n} failed: ${String(why).slice(0, 160)}`); await desk.picture(`${CASE}-${n}-failed`); }
      await desk.runs("pkill", ["-x", "TextEdit"], { check: false });
    }
    throw new Error("the experiment is over");
  }
  if (!desk.isThere) {
    await sendsPicture(desk, said);
    await opensAgain("home.test");
    await readsPicture(desk, said);
    await opensLicences();
    return said("what its person signs for is not shown here: this machine cannot ask whether they are there");
  }

  // ── what its Aqua thinks with ───────────────────────────────
  await stores(desk, "OpenAI", KEY, said);
  said("a model's key is sealed in the app's own form, signed for once the desktop knows its person by their password, and stored; one press closes what says so");

  // ── a turn, and its card ────────────────────────────────────
  await app.writes("Hello there");
  await app.sends();
  await desk.sees(SAYS.use);
  await desk.picture("a-card");
  said("a message begins a turn, whose card stands on the system surface");
  await app.allows();
  await desk.sees("You said: Hello there");
  await desk.picture("the-run-goes-on");
  // The application has the keyboard back as the card's window goes: what comes is before its person, and the title says of nothing that it is new.
  assert.ok(await isCalled(SAYS.title("home.test")), "what its person reads counts as read, and the window says at which home they are");
  const asked = (await home.asked()).filter(({ host }) => host === "api.openai.com");
  assert.equal(asked.length, 1);
  said("allowed once, the run goes on: the model was asked once, and its answer is in the thread, where it counts as read");

  // ── another home, and what is of each ───────────────────────
  await app.writes(HELD);
  // By the keys alone: once the menu is closed, its person is back at the name.
  await app.looksAtHomes();
  await app.leavesMenu();
  await desk.keys("Return");
  await desk.sees(SAYS.another);
  await desk.picture("the-menu-at-the-name");
  await app.leavesMenu();
  await app.adds("work.test", work.setup);
  assert.doesNotMatch(await desk.shows(), /Hello there|weather/, "nothing of the one home is at the other");
  await desk.picture("another-home");
  await app.goes("home.test");
  await desk.sees("You said: Hello there");
  await desk.sees(HELD);
  said("another home is added and shown, with nothing of the first; back there, what was not sent yet is there still");

  // Its turn waits for the model as its person goes to the other home, and then
  // asks for something.
  await app.sends();
  await desk.sees(SAYS.use);
  await app.allowsAlways();
  await until("the model holding its answer", async () => (await home.asked()).at(-1)?.held);
  await app.goes("work.test");
  await app.looksAtHomes();
  await home.release();
  await desk.sees(SAYS.request);
  const shown = await desk.shows();
  assert.ok(shown.includes(SAYS.live("work.test")));
  assert.ok(!shown.includes(SAYS.another), "the card waits for no menu, and comes in its place");
  await desk.sees("https://home.test");
  await desk.picture("a-card-of-the-other-home");
  // Set aside, it is said where the program is named, and by no application.
  await app.setsAside();
  await until("the title saying that it waits", () => isCalled(`work.test · ${SAYS.elsewhere}`));
  await desk.picture("a-card-waits-elsewhere");
  assert.doesNotMatch(await desk.shows(), /^button: 1 card waiting$/m);
  await app.takesUp();
  await desk.sees("https://home.test");
  await app.allows();
  await until("the model holding its answer again", async () => (await home.asked()).at(-1)?.held);
  await home.release();
  assert.deepEqual((await home.asked()).filter(({ host }) => host === "wttr.in").length, 1);
  assert.deepEqual(await work.asked(), [], "the other home asked nobody anything");
  said("a card of the home that is not shown comes in the place of the menu that is open, says whose it is, is counted in the window's title while it is set aside, and its answer goes there");
  if (desk.notices) {
    // What its Aqua answered there is told by the desktop, and of no home but that.
    const its = async () => (await desk.notices.told()).gives.filter(({ title }) => title === "home.test");
    const [notice] = await until("a notice of the answer", async () => ((all) => all.length > 0 && all)(await its()));
    assert.deepEqual([notice.text, (await desk.notices.told()).icon], [SAYS.answered, 1]);
    await desk.notices.presses(notice);
    await desk.sees(SAYS.live("home.test"));
    await until("nothing new any more", async () => (await desk.notices.told()).icon === 0);
    const { takes } = await desk.notices.told();
    assert.deepEqual([(await its()).length, takes.filter((it) => it === notice.number).length], [1, 1]);
    await desk.picture("come-by-a-notice");
    said("the desktop tells of a new message at that home, and not what it says; a press on that leads to it, and once it is seen nothing is new");
  } else await app.goes("home.test");
  await desk.sees("run-start came to");
  for (const [one, other] of [[home, "work.test"], [work, "home.test"]]) {
    const folder = await one.folder();
    assert.ok(!folder.includes(other), `no home is told of ${other}`);
  }
  said("neither home holds a word of the other");

  // ── back where one was ──────────────────────────────────────
  await app.begins("Errands");
  await app.goes("work.test");
  await app.isIn("Today");
  await app.goes("home.test");
  await app.isIn("Errands");
  await desk.picture("back-in-the-thread");
  await app.goesToToday();
  said("whoever goes to the other home and comes back is in the thread they left");

  // ── a picture ───────────────────────────────────────────────
  await sendsPicture(desk, said);

  // ── closed, and opened again ────────────────────────────────
  // At the home that is not the first of its list, where it opens by itself.
  await app.goes("work.test");
  await opensAgain("work.test");
  await desk.picture("opened-again");
  said("closed and opened again, the app asks nobody to sign in, and is at the home it was at");
  await app.goes("home.test");
  await readsPicture(desk, said);

  await opensLicences();

  for (const each of [home, work]) await each.rested();
  said("each home's teller ended by nothing but its own rest");
}

/** The homes that the app has: the second is added by what is signed for. */
const HOMES = desk.isThere ? ["home.test", "work.test"] : ["home.test"];
try {
  await desk.installs(packaged);
  await slice();
  if (desk.locks) await lock(desk, HOMES, said);
  else said("the lock is not shown here: this desktop has no locker");
  await desk.closes();
  await desk.installs(taken);
  await desk.opens();
  await wall(desk, home, "home.test", said, work && desk.isThere ? "work.test" : undefined);
  await desk.closes();
  await update(desk, { packaged, older }, HOMES, said);
  said("done");
  console.log(`          nearest to what was given for it: ${nearest()}`);
} catch (why) {
  process.exitCode = 1;
  // Before anything else is asked of the computer, which may have windows of its own come.
  const first = await whose();
  console.error(why);
  await desk.picture("failed").catch(() => {});
  console.error(await desk.shows().catch(String));
  console.error(await desk.log());
  for (const each of [home, work]) console.error(await each.report("teller", {}).catch(String));
  console.error(first);
} finally {
  await ends(process.exitCode);
}
// Whoever still waits for an answer of this proof's waits no more.
process.exit();
