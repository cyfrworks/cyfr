// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The computer's lock, for proof.mjs: while it is locked or asleep the app
// signs nothing, and so no home has it. That is read off the connections that
// lead to the home, and not off what the app says alone.

import assert from "node:assert/strict";

import { until } from "../../web/prism/test/browser.mjs";
import { asks } from "./stores.mjs";

/** What a credential is called whose storing the lock comes between. */
const KEPT = "Kept over the lock";
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
/** How long nothing is to come of a locked computer. An app that is let to is back at its home in one or two of these. */
const STILL = 5000;

/** `hosts` are the homes the app has, the first of which it shows. */
export async function lock(desk, hosts, said) {
  const [host] = hosts;
  const sockets = async () => (await Promise.all(hosts.map(desk.sockets))).reduce((all, its) => all + its);
  /** The app has left every home, and stays away. */
  async function isAway() {
    await until("no connection to a home", async () => (await sockets()) === 0);
    await wait(STILL);
    assert.equal(await sockets(), 0, "a locked computer has gone to a home");
  }
  async function isBack() {
    const began = performance.now();
    await desk.sees(`Live · ${host}`);
    assert.ok((await desk.sockets(host)) > 0);
    if (desk.isThere) assert.ok(!(await desk.isAsked()), "the system asks whether its person is there");
    return `${((performance.now() - began) / 1000).toFixed(1)} s`;
  }

  /** A change waits for its person's word when the computer is locked. */
  async function waits() {
    await desk.presses("button", "Settings");
    await asks(desk, KEPT, "sk-proj-kept-over-the-lock-0123456789012345678901234");
    await desk.answers("Sign");
    await until("the system's question", desk.isAsked);
    await desk.locks();
    await until("the end of the system's question", async () => !(await desk.isAsked()));
    if (desk.isReadLocked) await desk.sees(`Locked · ${host}`);
    await isAway();
    await desk.picture("locked");
    said("the computer is locked: the question whether its person is there goes, the app leaves its home, and stays away");
    await desk.unlocks();
    const back = await isBack();
    // What was asked for is asked again, and is done once it is signed.
    await desk.sees("Store this credential");
    assert.doesNotMatch(await desk.shows(), new RegExp(`${KEPT}.* sent to`), "it is stored, and nobody signed");
    await desk.picture("unlocked");
    // The system's question and the card went with the lock, and the desktop
    // may have given the keyboard to another program's window. A press counts
    // only in a window that has it, so the first brings the card's back to it.
    await desk.presses("heading", "Store this credential");
    await desk.answers("Sign");
    await desk.isThere();
    await desk.presses("button", "Close");
    await desk.sees(KEPT);
    await desk.picture("signed-after-it");
    said(`unlocked, it is back at its home in ${back} and signs nothing by itself: the card is there again, and once its person has signed, what they asked for is done`);
  }

  if (desk.isThere) await waits();
  else {
    await desk.locks();
    if (desk.isReadLocked) await desk.sees(`Locked · ${host}`);
    await isAway();
    await desk.picture("locked");
    await desk.unlocks();
    said(`the computer is locked: the app leaves its home, and stays away; unlocked, it is back in ${await isBack()}`);
  }

  if (desk.sleeps) {
    await desk.sleeps();
    await isAway();
    await desk.unlocks();
    said(`it sleeps, and the app is not at its home, nor once the computer is awake and still locked; unlocked, it is back in ${await isBack()}`);
  } else said("that a sleep does the same is not shown here: this machine cannot sleep");

  // Opened by something else than its person, who has locked the screen.
  await desk.closes();
  await desk.locks();
  await desk.starts();
  await until("the app's page", async () => (await desk.walls()).length > 0);
  await isAway();
  await desk.unlocks();
  said(`opened while the computer is locked, it goes to no home; unlocked, it is there in ${await isBack()}`);
}
