// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The app that goes on once its person closed its window, for proof.mjs: they
// are told so once, no window of it is there then, and it is as it was when they
// open it again. What asks meanwhile waits for them. Where the desktop has a
// panel (`panel.py`) and says what it was told to show, they hear of it there.
//
// It ends with an app that is closed for good, as its person wants it then: from
// here on the close of its window ends it.

import assert from "node:assert/strict";

import { APP } from "./app.mjs";
import { ANSWERED, ASKING, hears, one } from "./notices.mjs";
import { isAt, pages, SAYS } from "./pages.mjs";
import { until } from "./waits.mjs";

const WORDS = "half a";
/** The thread that it is all in, so that the one before it stays as it was. */
const THREAD = "While it is closed";
/** A link of the app's that it never sent anybody for. */
const NOBODYS = `${APP}:/oauth?state=n.${"A".repeat(43)}&code=for-it`;
/** The app looks every five seconds whether it is seen still, and its window comes back after ten. */
const COMES_BACK = 30_000;

/** At the home `home`, which is shown. `held` is what its model holds the answer to, and then asks the web for. */
export async function closed(desk, home, held, said) {
  const app = pages(desk);
  const { panel, notices } = desk;
  const isInSight = async () => /^frame: /m.test(await desk.shows());
  const outOfSight = () => until("the app's window out of sight", async () => !(await isInSight()));
  const holds = () => until("the model holding its answer", async () => (await home.asked()).at(-1)?.held);
  /** They close its window, and no word comes before it goes. */
  async function closes() {
    await desk.closesWindow();
    await outOfSight();
    assert.ok(await desk.isRunning(), "the app goes on");
  }
  /** The app is at its home again, also where a card stands over its page. */
  const isHome = () => until("the app at its home again", async () => isAt(await desk.shows(), "home.test"));
  async function opens() {
    await desk.opens();
    await isHome();
  }

  await app.begins(THREAD);
  let plain;
  if (panel) {
    await panel.begins();
    plain = await until("the app's picture in the panel", panel.now);
    assert.deepEqual([plain.picture, plain.size, plain.menu], ["CYFR", [64, 64], ["Open CYFR", "Quit CYFR"]]);
  }

  // ── told once, while something else comes to ask ────────────
  if (desk.isThere && !process.env.RAW) {
    await app.writes(held);
    await app.sends();
    await holds();
  }
  await app.writes(WORDS);
  await desk.closesWindow();
  await desk.sees(SAYS.keepsRunning);
  await desk.picture("it-keeps-running");
  if (process.env.RAW) {
    const { execFileSync } = await import("node:child_process");
    for (const ms of [0, 3000, 8000]) {
      await new Promise((done) => setTimeout(done, ms));
      console.log(`-- shows after ${ms}\n${await desk.shows()}`);
      console.log(`-- raw after ${ms}\n${execFileSync(process.env.RAW, ["prism"])}`);
    }
    throw new Error("as far as this goes");
  }
  if (desk.isThere) {
    await home.release();
    await desk.sees(SAYS.asks);
  }
  await app.takesIt();
  await outOfSight();
  assert.ok(await desk.isRunning());
  await desk.picture("closed");
  said(`the first close says that the app keeps running, and where; once that is read no window of it is there${desk.isThere ? ", and none of a card that came meanwhile" : ""}, and it runs`);
  await opens();
  if (desk.isThere) {
    await desk.sees(SAYS.request);
    await desk.picture("the-card-that-came-meanwhile");
    await app.allows();
    await holds();
  }
  await desk.sees(WORDS);
  await closes();
  said("another start opens it as it was, with what asks and what was not sent, and the next close says nothing");

  if (panel && notices && desk.isThere) {
    // ── what comes while it is closed ───────────────────────────
    await notices.news();
    await home.release();
    const told = await one(desk, ANSWERED("home.test"));
    await until("the dot of its picture", async () => (await panel.now()).points !== plain.points);
    assert.ok(!(await isInSight()));
    await notices.presses(told);
    await isHome();
    await until("no dot any more", async () => (await panel.now()).points === plain.points);
    await closes();
    await desk.hands(NOBODYS);
    await hears(desk, SAYS.word);
    assert.ok(!(await isInSight()), "a link that nobody here waits for opens nothing");
    await panel.presses();
    await desk.sees(SAYS.notFinished);
    await until("the app in front, by that press", async () => (await desk.before()).front.startsWith("prism:"));
    // What went wrong stays until it is read, and its one key says so.
    await app.takesIt();
    await desk.sees(WORDS);
    assert.deepEqual(await notices.news(), [ANSWERED("home.test"), ["CYFR", SAYS.word]]);
    said("while it is closed a message is told by a notice and by the dot of its picture, and a link that it never asked for by a notice alone; a press on the notice opens it, and so does one on the picture");

    // ── where the picture goes ──────────────────────────────────
    await closes();
    await desk.goesToBrowser();
    const { front } = await desk.before();
    const before = await desk.putsAway?.();
    await panel.ends();
    await until("the window there again", isInSight, COMES_BACK);
    assert.equal((await desk.before()).front, front, "they are at their browser still");
    assert.equal(await desk.putsAway?.(), desk.putsAway && before + 1);
    await panel.begins();
    await until("its picture there again", async () => (await panel.now())?.picture === "CYFR");
    said("where the panel goes that showed it, its window comes back, and not before their browser");
  }

  if (panel) {
    // ── a newer app in its place ────────────────────────────────
    await closes();
    const older = await desk.process();
    const isNewer = async (than) => ((it) => it !== "" && it !== than)(await desk.process());
    await desk.replaces();
    await desk.opens();
    await desk.sees(SAYS.newer);
    await desk.picture("a-newer-app");
    await app.startsNewer();
    await until("the newer app in its place", () => isNewer(older));
    await isHome();
    const newer = await desk.process();
    await closes();
    await desk.replaces();
    await desk.opens();
    await until("the next in its place, asking nothing", () => isNewer(newer));
    await isHome();
    await until("it in front, by the press that started it", async () => (await desk.before()).front.startsWith("prism:"));
    said("a newer app that the system puts in its place begins at the next start, in front, and is asked about first where something is not sent");
    await app.writes(WORDS);
  } else {
    if (desk.isThere) await home.release();
    await opens();
  }

  // ── closed for good ─────────────────────────────────────────
  /** They quit it from where it is put away, with something not sent: it comes before them and asks, and they stay. */
  async function quitsFromAway() {
    await desk.quitsFromAway();
    await desk.sees(SAYS.quits);
    await until("the keyboard at what asks", async () => (await desk.before()).front === ASKING);
    await desk.picture("asked-from-where-it-was-put-away");
    await desk.presses("button", "Cancel");
    await desk.sees(WORDS);
  }
  // By the menu of its picture, where there is one.
  if (panel) await quitsFromAway();
  await desk.ticks(SAYS.keeps);
  if (panel) await until("no picture in the panel", async () => (await panel.now()).picture === null);
  else await quitsFromAway();
  await desk.closesWindow();
  await desk.sees(SAYS.quits);
  await app.quits();
  await until("the app's end", async () => !(await desk.isRunning()));
  await panel?.ends();
  await opens();
  if (notices) assert.deepEqual(await notices.news(), [], "nothing more was told of");
  said("whoever turns that off closes the app for good, and is asked first about what is not sent, also where it was put away as they quit");
}
