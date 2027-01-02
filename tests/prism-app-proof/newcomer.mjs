// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Somebody new at the desktop app, whole and real: from the address of their
// CYFR to being in it, by an account that the app itself makes for them, with a
// name, a passkey and a recovery code. And somebody who stopped halfway, whose
// account the app finishes later. The app, its pages, the account service and
// the CYFR are what they are for anybody (proof.mjs). In the place of the
// system's own window for a passkey, which a Mac alone has and which takes no
// press of a proof's, the package has a passkey of the proof's
// (`newcomer/passkeys.rs`), and is made for this alone.
//
//   node tests/prism-app-proof/newcomer.mjs PACKAGE PICTURES [--x11|--wayland] [--keep]
//
// PACKAGE is `newcomer`, as packages.sh makes it for Linux. A picture of each
// step goes to the folder PICTURES.

import assert from "node:assert/strict";
import { mkdir } from "node:fs/promises";
import { resolve } from "node:path";

import { OPEN_MS } from "../../web/prism/test/browser.mjs";
import { begin } from "./linux.mjs";
import { pages, SAYS } from "./pages.mjs";
import { nearest, until } from "./waits.mjs";
import { watched } from "./whose.mjs";

/** The name of the account pages, which the app is built with. */
const ACCOUNTS = "cyfr.run";
const [packaged, pictures] = process.argv.slice(2).filter((it) => !it.startsWith("--")).map((it) => resolve(it));
await mkdir(pictures, { recursive: true });

const began = performance.now();
const said = (what) => console.log(`${((performance.now() - began) / 1000).toFixed(1).padStart(6)} s  ${what}`);

const screen = process.argv.includes("--wayland") ? "wayland" : "x11";
const { home, desk, service, ends } = await begin({ accounts: ACCOUNTS, packages: [packaged], pictures, keeps: process.argv.includes("--keep"), screen, alone: true }).catch((why) => {
  console.error(why);
  console.error("==> look first at the proof or its machine: it had not come as far as the app");
  process.exit(1);
});
said("the desktop is there, with a home and the account pages");

const app = pages(desk);
const whose = watched(desk, ["home.test", ACCOUNTS]);
/** What its person does as the app asks for their passkey, once its `page` says what for, which is pictured as it is `called`. */
async function passkey(does, page, called) {
  await desk.sees(page);
  await desk.picture(called);
  await desk.saves("passkey-says", `${does}\n`);
}
/** Whose the account service says that `name` is. */
const holder = async (name) => JSON.parse(await desk.reads(`https://${ACCOUNTS}/v1/handles/${name}`)).identifier;

/** Chooses `name` and has their passkey made. Answers the recovery code, which is before them then. */
async function becomes(name) {
  await app.isCalled(name);
  await passkey("touches", SAYS.making, `${name}-makes-a-passkey`);
  const code = await app.readsCode();
  assert.match(code, /^CYFR(-[0-9A-HJKMNP-TV-Z]{8}){14}$/);
  await desk.picture(`${name}-the-code`);
  return code;
}

/** From the address of their CYFR on: one touch makes the account, and one more lets this computer in. */
async function somebodyNew() {
  await desk.starts();
  await until("the app's first window", async () => (await desk.shows()).includes(SAYS.signIn), OPEN_MS);
  await app.givesLink(home.setup);
  await passkey("has none", SAYS.signingIn("home.test"), "signing-in");
  await desk.sees(SAYS.where);
  await desk.picture("where-is-it");
  await app.getsTheirName();
  said("their CYFR's link is pasted; the system has no passkey of theirs, and they say that they are new");
  const code = await becomes("bea");
  await app.savesCode();
  said("they have a name, a passkey, and a code, which they say that they saved");
  await passkey("touches", SAYS.letsIn, "one-more-touch");
  await app.isLetIn("home.test");
  await desk.picture("in-their-cyfr");
  assert.match(await holder("bea"), /^per_[0-9a-f]{64}$/);
  said("the name is theirs, and by one touch more they are in the CYFR that they gave at the beginning");
  await holdsNothing(code);
}

/** The account service goes away as they say that they saved the code, and they close the app. It finishes their account at a later start, however often they left its page. */
async function whoeverStops() {
  await app.leavesAround();
  await app.signsOut(SAYS.removes);
  await app.getsTheirName();
  const code = await becomes("cleo");
  await service.stops();
  await app.savesCode();
  await desk.sees(SAYS.getting("cleo"));
  await desk.sees(SAYS.unreached(ACCOUNTS));
  await desk.picture("out-of-reach");
  await desk.closes();
  await desk.starts();
  await desk.sees(SAYS.finish("cleo"));
  await desk.sees(SAYS.twoTouches);
  await desk.picture("finish-it");
  // What is looked for in their files is found where it is there.
  assert.match(await desk.holding("cleo"), /kept\.json$/m);
  await holdsNothing(code);
  said("whoever closes the app as the account service is out of reach finds their account at the next start, and reads how many touches finish it; what the app kept of it has no part of the code");
  await app.leaves();
  await desk.sees(SAYS.signIn);
  await app.getsTheirName();
  await desk.sees(SAYS.finish("cleo"));
  await service.goes();
  await app.goesOn();
  await passkey("touches", SAYS.accepts, "one-touch-for-the-terms");
  await passkey("touches", SAYS.forName, "one-for-the-name");
  await desk.sees(SAYS.first);
  assert.match(await desk.shows(), SAYS.signedIn("cleo"));
  await desk.picture("finished");
  assert.notEqual(await holder("cleo"), await holder("bea"));
  said("they leave it there, come back to it by saying that they are new, and two touches finish it");
}

/** The recovery code stands in no file of theirs, nor any part of it. */
async function holdsNothing(code) {
  for (const group of code.split("-").slice(1)) assert.equal(await desk.holding(group), "", "a part of the recovery code is in a file");
}

try {
  await desk.installs(packaged);
  await somebodyNew();
  await whoeverStops();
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
  console.error(first);
} finally {
  await ends(process.exitCode);
}
// Whoever still waits for an answer of this proof's waits no more.
process.exit();
