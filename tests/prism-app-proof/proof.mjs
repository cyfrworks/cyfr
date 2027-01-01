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

import { until } from "../../web/prism/test/browser.mjs";
import { lock } from "./lock.mjs";
import { pages, SAYS } from "./pages.mjs";
import { readsPicture, sendsPicture } from "./picture.mjs";
import { stores } from "./stores.mjs";
import { update } from "./update.mjs";
import { wall } from "./wall.mjs";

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
const { home, work, desk, ends } = await begin({ accounts: ACCOUNTS, packages: [packaged, taken, older], pictures, keeps: process.argv.includes("--keep"), screen: process.argv.includes("--wayland") ? "wayland" : "x11" });
said("the desktop is there, with its homes and the account pages");

/** The account page at `path`, and no other whose path begins so. */
const at = (path) => ({ test: (url) => new URL(url).pathname === path, toString: () => path });
/** In a page: presses what has this id, once it can be seen. */
async function pressed(page, where, id) {
  await page.waitFor(where, `#${id}`, (id) => document.getElementById(id)?.checkVisibility(), id);
  await page.call(where, (id) => document.getElementById(id).click(), id);
}

const app = pages(desk);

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
  await desk.sees(SAYS.signIn);
  await desk.picture("asks-to-sign-in");
  said("the app opens and asks its person to sign in");
  await app.signsIn();
  const DEVICE = at("/account/device");
  const { page: signs } = await desk.signsIn(DEVICE, held);
  await signs.waitFor(DEVICE, "the question", () => document.getElementById("match")?.checkVisibility());
  const [called, code] = await signs.call(DEVICE, () => ["device-name", "device-code"].map((id) => document.getElementById(id).textContent.trim()));
  const waiting = await desk.shows();
  assert.ok(waiting.includes(called), `the app shows the name ${called}`);
  assert.ok(waiting.includes(code), `the app shows the code ${code}`);
  await desk.picture("browser-asks");
  said("the system's browser opens on the account's page, and both show one name and one code");
  await pressed(signs, DEVICE, "match");
  await desk.comesBack(signs, DEVICE);
  await desk.sees(SAYS.who);
  assert.match(await desk.shows(), new RegExp(`@${NAME} \\(…[0-9a-f]{8}\\)`));
  await desk.picture("is-this-you");
  said("the browser hands its link to the app, which shows whose account it is and asks");
  await app.isThem();

  // ── a home ──────────────────────────────────────────────────
  await desk.picture("your-cyfrs");
  await app.adds("home.test", home.setup);
  await desk.picture("the-application");
  said("the link of the home's operator is pasted, the home lets the device in, and its application is there");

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
  assert.ok((await desk.shows()).split("\n").includes(`frame: ${SAYS.title}`), "what its person reads counts as read");
  const asked = (await home.asked()).filter(({ host }) => host === "api.openai.com");
  assert.equal(asked.length, 1);
  said("allowed once, the run goes on: the model was asked once, and its answer is in the thread, where it counts as read");

  // ── another home, and what is of each ───────────────────────
  await app.writes(HELD);
  await app.looksAtHomes();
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
  await home.release();
  await desk.sees(SAYS.request);
  assert.ok((await desk.shows()).includes(SAYS.live("work.test")));
  await desk.sees("https://home.test");
  await desk.picture("a-card-of-the-other-home");
  await app.allows();
  await until("the model holding its answer again", async () => (await home.asked()).at(-1)?.held);
  await home.release();
  assert.deepEqual((await home.asked()).filter(({ host }) => host === "wttr.in").length, 1);
  assert.deepEqual(await work.asked(), [], "the other home asked nobody anything");
  said("a card of the home that is not shown says whose it is, and its answer goes there");
  await app.goes("home.test");
  await desk.sees("run-start came to");
  for (const [one, other] of [[home, "work.test"], [work, "home.test"]]) {
    const folder = await one.folder();
    assert.ok(!folder.includes(other), `no home is told of ${other}`);
  }
  said("neither home holds a word of the other");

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
  await desk.closes();
  await desk.installs(taken);
  await desk.opens();
  await wall(desk, home, "home.test", said, work && desk.isThere ? "work.test" : undefined);
  await desk.closes();
  await update(desk, { packaged, older }, HOMES, said);
  said("done");
} catch (why) {
  process.exitCode = 1;
  console.error(why);
  await desk.picture("failed").catch(() => {});
  console.error(await desk.shows().catch(String));
  console.error(await desk.log());
  for (const each of [home, work]) console.error(await each.report("teller", {}).catch(String));
} finally {
  await ends(process.exitCode);
}
// Whoever still waits for an answer of this proof's waits no more.
process.exit();
