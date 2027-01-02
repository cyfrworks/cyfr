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
import { setTimeout as sleep } from "node:timers/promises";

import { OPEN_MS } from "../../web/prism/test/browser.mjs";
import { GUARD_MS } from "../../web/prism/test/person.mjs";
import { APP } from "./app.mjs";
import { closed } from "./closed.mjs";
import { lock } from "./lock.mjs";
import { ASKING, answered, asksElsewhere, openAgain, ready } from "./notices.mjs";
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
/** The thread in which everything is that is come back to. It has a title, and so no day: today's is another one once the day turns, as it may while this runs. */
const THREAD = "Errands";
const KEY = `sk-proj-${randomBytes(36).toString("base64url")}`;

const [packaged, beside, pictures] = process.argv.slice(2).filter((it) => !it.startsWith("--")).map((it) => resolve(it));
const [taken, older] = ["taken", "older"].map((which) => join(beside, `${which}${extname(packaged)}`));
await mkdir(pictures, { recursive: true });

/** How long a card has stood there as they answer it, which is longer than it takes no press. */
const STANDS_MS = 1_000;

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
/** In a page: presses what has this id, once it can be seen. It is the mouse that presses: a browser hands a second link to the app only where its person has pressed since. */
async function pressed(page, where, id) {
  await page.waitFor(where, `#${id}`, (id) => document.getElementById(id)?.checkVisibility(), id);
  const [x, y] = await page.call(where, (id) => {
    const it = document.getElementById(id);
    it.scrollIntoView({ block: "center" });
    const { left, top, width, height } = it.getBoundingClientRect();
    return [left + width / 2, top + height / 2];
  }, id);
  await page.press(x, y);
}

const app = pages(desk);
/** Says whose it is where the proof stops. */
const whose = watched(desk, ["home.test", "work.test", ACCOUNTS]);
/** Whether the app has a window before its person that is called `title`. */
const isCalled = async (title) => (await desk.shows()).split("\n").includes(`frame: ${title}`);

/** Signs in from where the app asks for it, by the passkey `held`, until the app shows `then`, as the desktop `tells` whoever is at the browser. Returns the passkey as it is after that. */
async function signsIn(held, then, tells) {
  await app.signsIn();
  const DEVICE = at("/account/device");
  const { page, passkeys } = await desk.signsIn(DEVICE, held);
  await page.waitFor(DEVICE, "who it is for", (name) => document.getElementById("who-name")?.checkVisibility() && document.getElementById("who-name").textContent.startsWith(`@${name} `), NAME);
  await desk.picture("browser-asks");
  said("the system's browser opens on the account's page, which knows whose account was made here");
  await pressed(page, DEVICE, "use-passkey");
  await page.waitFor(DEVICE, "that it is signed", () => document.getElementById("signed")?.checkVisibility());
  const written = await page.call(DEVICE, () => document.documentElement.outerHTML + location.href + JSON.stringify({ ...localStorage }));
  for (const its of ["signature", "client_data", `${APP}:`]) assert.ok(!written.includes(its), `what was signed stands nowhere in the browser's page: ${its}`);
  const after = await passkeys();
  await desk.comesBack(page, tells);
  await desk.sees(then);
  // The next sign-in has a page of its own at the same address.
  await page.goto("about:blank");
  return after;
}

/** With the home at `host` open, whose window goes as its person signs out: they are asked to sign in by a page that names nobody, also by a start of the app, and are at that home again once they have. Returns the passkey as it is after that. */
async function signsOut(host, held) {
  await app.signsOut();
  await until("the home's window gone", async () => !(await desk.shows()).includes(host));
  assert.ok(!(await desk.shows()).includes(`@${NAME}`), "it says who was signed in");
  await desk.picture("signed-out");
  await desk.opens();
  const again = await signsIn(held, SAYS.live(host), SAYS.signedInAgain);
  if (desk.notices) await openAgain(desk);
  await desk.picture("signed-in-again");
  said("signed out with a home open, which is asked about first, the app asks its person to sign in and says of nobody that they were there, which a start of it leads to, and is at that home again after one touch");
  return again;
}

/** Gives the computer away: everything of theirs goes from it as they sign out. So the app is as on its first day, also once it is started again, and whoever signs in then has no CYFR there. */
async function removesAll(held) {
  await app.leavesMenu();
  await app.signsOut(SAYS.removes);
  await desk.picture("everything-removed");
  await desk.closes();
  await desk.opens();
  await desk.sees(SAYS.signIn);
  await signsIn(held, SAYS.first, SAYS.word);
  assert.match(await desk.shows(), SAYS.signedIn(NAME));
  await desk.picture("signed-in-anew");
  said("whoever has everything removed as they sign out leaves nothing there: the app opens as for somebody new, and whoever signs in has no CYFR in it");
}

/** Closes the app and opens it again, where it is at `host` by itself. */
async function opensAgain(host) {
  await desk.closes();
  await desk.opens();
  await desk.sees(SAYS.live(host));
}

/** Allows the card that asks `what` as whoever has the screen read to them does, by no hand, and after they were at their browser. While they are there nothing comes of that. Windows brings the card before them by such a press, and a slow computer may hand the press itself on only once the guard is over (architecture/SECURITY.md §1.3): then it counts, and nothing is shown. Answers whether it was. */
async function allowsByNoHand(what) {
  await desk.goesToBrowser();
  const begun = (await home.asked()).length;
  const took = await desk.acts("button", "Allow once");
  await sleep(STANDS_MS);
  if (!(await desk.shows()).includes(what)) {
    assert.ok(took >= GUARD_MS, `a card was answered while another program was in front, by a press that took ${took} ms`);
    return false;
  }
  assert.equal((await home.asked()).length, begun, "what it asks for was done all the same");
  await desk.goesToApp();
  await until("the keyboard at what asks", async () => (await desk.before()).front === ASKING);
  await sleep(STANDS_MS);
  await desk.acts("button", "Allow once");
  return true;
}

/** Whose each part of the app is. */
async function opensLicences() {
  await desk.opensLicences();
  said("the app's menu opens the list of everything of others in its package, as the system opens a text");
}

/** Everything a person does from their first day on. Returns their passkey as it is at the end. */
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

  const comes = async (what, most) => { for (const end = performance.now() + most; performance.now() < end; await sleep(100)) if (await what()) return true; return false; };
  const clock = () => new Date().toISOString().slice(11, 23);
  let [counted, lost] = [0, 0];
  if (process.env.KIND === "watch") {
    await desk.starts();
    await sleep(9 * 60_000);
    console.log(`-- who had the front in between\n${await desk.others()}`);
    throw new Error("as far as this goes");
  }
  if (process.env.KIND === "first") {
    for (const end = performance.now() + 6 * 60_000; performance.now() < end;) {
      await desk.starts();
      await until("the app's first window", async () => (await desk.shows()).includes(SAYS.signIn), OPEN_MS);
      await desk.sees(SAYS.signIn);
      await desk.presses("button", "Sign in"); const at = clock();
      if (await comes(async () => (await desk.shows()).includes(SAYS.browser), 6000)) counted++;
      else console.log(`-- LOST after ${++lost + counted}, pressed at ${at}\n${await desk.trail(40)}`);
      if (counted === 1) console.log(`-- one that counted, pressed at ${at}\n${await desk.trail(40)}`);
      await desk.kills();
    }
    console.log(`-- first: ${counted} counted, ${lost} lost`);
    throw new Error("as far as this goes");
  }
  // ── signing in to the app ───────────────────────────────────
  await desk.starts();
  // Just installed, all of it and of the engine that it has from the system is read from the disk, which takes a slow Windows 12 s.
  await until("the app's first window", async () => (await desk.shows()).includes(SAYS.signIn), OPEN_MS);
  await desk.sees(SAYS.signIn);
  await desk.picture("asks-to-sign-in");
  said("the app opens and asks its person to sign in");
  const again = await signsIn(held, SAYS.first, SAYS.word);
  assert.match(await desk.shows(), SAYS.signedIn(NAME));
  await desk.picture("add-a-cyfr");
  said("one touch later the browser hands what was signed to the app, which writes it and says whose account it is, over the page that adds a home");
  if (desk.notices) await ready(desk, said);

  // ── a home ──────────────────────────────────────────────────
  await app.addsFirst("home.test", home.setup);
  await desk.picture("the-application");
  said("the link of the home's operator is pasted, the home lets the device in, and its application is there");
  await app.isShownAround();
  said("whoever is new at a home is shown around, one thing after another with a ring round it, as far as the name that leads to their other homes, and leaves it");

  if (!desk.isThere) {
    await app.begins(THREAD);
    await sendsPicture(desk, said);
    await closed(desk, home, HELD, said);
    await opensAgain("home.test");
    await app.goesTo(THREAD);
    await readsPicture(desk, said);
    const later = await signsOut("home.test", again);
    await opensLicences();
    said("what its person signs for is not shown here: this machine cannot ask whether they are there");
    return later;
  }

  // ── what its Aqua thinks with ───────────────────────────────
  // A first page has nothing before its person but the way to set their Aqua up. A key alone is added in Settings.
  if (process.env.KIND === "whole") {
    await app.looksAtSettings();
    await stores(desk, "OpenAI", KEY, said);
    await desk.kills();
    await desk.starts();
    await app.looksAtSettings();
    await stores(desk, "Another", KEY, said);
    console.log("-- whole: nothing lost");
    throw new Error("as far as this goes");
  }
  await app.looksAtSettings();
  for (const end = performance.now() + 6 * 60_000; performance.now() < end;) {
    await app.asksToStore(`A try ${counted + lost}`, KEY);
    for (const nth of [1, 2]) {
      await app.signs(); const at = clock();
      if (await comes(desk.isAsked, 5000)) counted++;
      else {
        console.log(`-- LOST after ${++lost + counted}, press ${nth}, at ${at}\n${await desk.trail(40)}`);
        await app.signs(); await until("the question by a second press", desk.isAsked);
      }
      await desk.callsOff();
      await desk.sees(SAYS.unanswered);
    }
    for (let n = 0; n < 4 && (await desk.shows()).includes(`dialog: ${SAYS.store}`); n++) { await app.cancels(); await sleep(1500); }
  }
  console.log(`-- sign: ${counted} counted, ${lost} lost`);
  throw new Error("as far as this goes");
  await app.looksAtSettings();
  await stores(desk, "OpenAI", KEY, said);
  await app.goesTo("Today");
  said("a model's key is sealed in the app's own form; the desktop's question whether it is them is called off, which signs nothing, and asked again; known by their own, they have it stored, which the page shows and no window says");
  await app.usesKey();
  said("one press on Today has their Aqua use that key: the first of their crew is added, and is their Aqua");

  // ── a turn, and its card ────────────────────────────────────
  await app.writes("Hello there");
  await app.sends();
  await desk.sees(SAYS.use);
  await desk.picture("a-card");
  said("a message begins a turn, whose card stands on the system surface");
  const isShown = await allowsByNoHand(SAYS.use);
  await desk.sees("You said: Hello there");
  await desk.picture("the-run-goes-on");
  // The application has the keyboard back as the card's window goes: what comes is before its person, and the title says of nothing that it is new.
  assert.ok(await isCalled(SAYS.title("home.test")), "what its person reads counts as read, and the window says at which home they are");
  const asked = (await home.asked()).filter(({ host }) => host === "api.openai.com");
  assert.equal(asked.length, 1);
  const stays = isShown ? "the card is not answered while its person is at their browser, and is once they are back" : "the card is answered, and this computer is too slow to show that it is not while its person is at their browser";
  said(`pressed by no hand, as a screen reader presses, ${stays}: the run goes on, the model was asked once, and its answer is in the thread, where it counts as read`);

  // ── another home, and what is of each ───────────────────────
  await app.begins(THREAD);
  await app.writes(HELD);
  // By the keys alone: once the menu is closed, its person is back at the name.
  await app.looksAtHomes();
  await app.leavesMenu();
  await desk.keys("Return");
  await desk.sees(SAYS.another);
  await desk.picture("the-menu-at-the-name");
  await app.leavesMenu();
  await app.comesToAll("home.test");
  await app.goesBackByRow("home.test");
  await desk.sees(SAYS.live("home.test"));
  said("the name leads on by the pointer and by a key, and to the list of them all where a screen reader presses it; the list is left by Escape, and by the row of the home that is open");
  await app.adds("work.test", work.setup);
  await app.leavesAround();
  await app.isIn("Today");
  assert.doesNotMatch(await desk.shows(), new RegExp(`Hello there|weather|${THREAD}`), "nothing of the one home is at the other");
  await desk.picture("another-home");
  await app.goes("home.test");
  await app.isIn(THREAD);
  await desk.sees(HELD);
  await desk.picture("back-in-the-thread");
  said("another home is added and shown, with nothing of the first; back there, its person is in the thread they left, and what was not sent yet is there still");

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
  // The page under a card takes nothing and says nothing but that something is open: which home it is, its window's title says.
  assert.ok(shown.includes(`frame: ${SAYS.title("work.test")}`));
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
  if (desk.allowsByNarrator) {
    await desk.allowsByNarrator("Allow once");
    said("whoever has Narrator on goes to that by Tab and allows it by Return, as Narrator presses it for them");
  } else await app.allows();
  await until("the model holding its answer again", async () => (await home.asked()).at(-1)?.held);
  await home.release();
  assert.deepEqual((await home.asked()).filter(({ host }) => host === "wttr.in").length, 1);
  assert.deepEqual(await work.asked(), [], "the other home asked nobody anything");
  said("a card of the home that is not shown comes in the place of the menu that is open, says whose it is, is counted in the window's title while it is set aside, and its answer goes there");
  // By the desktop's notice of what its Aqua answered there, where it shows any, and else by the menu, where that home is marked.
  if (desk.notices) await answered(desk, "home.test", said);
  else {
    await until("the title saying that something is new", () => isCalled(`work.test · ${SAYS.newElsewhere}`));
    await app.goes("home.test", SAYS.isNew);
  }
  await desk.sees("run-start came to");
  for (const [one, other] of [[home, "work.test"], [work, "home.test"]]) {
    const folder = await one.folder();
    assert.ok(!folder.includes(other), `no home is told of ${other}`);
  }
  said("neither home holds a word of the other");

  // ── asked while they are elsewhere ──────────────────────────
  if (desk.notices) {
    await app.writes(HELD);
    await app.sends();
    await until("the model holding its answer", async () => (await home.asked()).at(-1)?.held);
    await asksElsewhere(desk, home.release, said);
    await until("the model holding its answer again", async () => (await home.asked()).at(-1)?.held);
    await home.release();
  }

  // ── a picture ───────────────────────────────────────────────
  await sendsPicture(desk, said);

  // ── closed, and there all the same ──────────────────────────
  await closed(desk, home, HELD, said);

  // ── closed, and opened again ────────────────────────────────
  // At the home that is not the first of its list, where it opens by itself.
  await app.goes("work.test");
  await opensAgain("work.test");
  await desk.picture("opened-again");
  said("closed and opened again, the app asks nobody to sign in, and is at the home it was at");
  await app.goes("home.test");
  await app.goesTo(THREAD);
  await readsPicture(desk, said);

  // ── signed out, and in again ────────────────────────────────
  const later = await signsOut("home.test", again);

  await opensLicences();

  for (const each of [home, work]) await each.rested();
  said("each home's teller ended by nothing but its own rest");
  return later;
}

/** The homes that the app has: the second is added by what is signed for. */
const HOMES = desk.isThere ? ["home.test", "work.test"] : ["home.test"];
try {
  await desk.installs(packaged);
  await desk.swaps();
  const held = await slice();
  if (desk.locks) await lock(desk, HOMES, said);
  else said("the lock is not shown here: this desktop has no locker");
  await desk.closes();
  await desk.installs(taken);
  await desk.opens();
  await wall(desk, home, "home.test", said, work && desk.isThere ? "work.test" : undefined);
  await desk.closes();
  await update(desk, { packaged, older }, HOMES, said);
  await removesAll(held);
  said("done");
  console.log(`          nearest to what was given for it: ${nearest()}`);
} catch (why) {
  process.exitCode = 1;
  // Before anything else is asked of the computer, which may have windows of its own come.
  const first = await whose();
  console.error(why);
  console.error(`-- the trail\n${await desk.trail(70).catch(String)}`);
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
