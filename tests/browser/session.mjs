// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// A person's browser at a V2 home, signed in as they sign in: the home's own
// door, the account's sign page at the directory, their passkey, and back
// (account.mjs). It is the V2 side of session.exs, which minted a session's
// cookie inside the release; the only cookie here is the one the home set.
//
// Run by harness-v2.sh `browser_sign_in` in Playwright's image, as Chromium,
// which alone has an authenticator to give a passkey to:
//
//   node session.mjs HOST SIGN-IN.json COOKIE
//
// SIGN-IN.json is fixture.mjs's `account`: the passkey, and the door it opens
// with the word that is for it. The cookie's value is written to COOKIE.

import { readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

import { join, passkeys, sessionCookie, setUp, signIn } from "./account.mjs";
import { homeOf, launchBrowser, readHomes, redact, startProxy } from "./lib.mjs";

/** Has the browser come in at `home` by `door`, with the `word` its link has. */
function comesBy(door, page, keys, home, word) {
  switch (door) {
    case "sign_in":
      return signIn(page, keys, home);
    case "setup":
      return setUp(page, keys, home, word);
    case "invite":
      return join(page, keys, home, word);
    default:
      throw new Error(`a home has no door ${door}`);
  }
}

async function main([host, file, cookie], secrets) {
  const { credential, door, word } = JSON.parse(readFileSync(file, "utf8"));
  secrets.push(credential.privateKey, word);
  const { homes, routed } = readHomes();
  const home = homeOf(homes, host);
  // The other homes of the run may not be started yet.
  const proxy = await startProxy({ homes: [home], routed });
  const browser = await launchBrowser("chromium", proxy);
  try {
    const page = await (await browser.newContext()).newPage();
    const { what, landed, error } = await comesBy(door, page, passkeys([credential]), home, word);
    if (!landed) throw new Error(`${home.host} did not let its person in: ${error}`);
    const value = await sessionCookie(page, home);
    if (!value) throw new Error(`${home.host} let its person in and set no cookie`);
    writeFileSync(cookie, value, { mode: 0o600 });
    console.log(`signed in at ${home.host} by ${door}, asked to "${what}"`);
  } finally {
    await browser.close();
    proxy.close();
  }
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  // What a browser says went wrong may be the address it was at, with the word.
  const secrets = [];
  await main(process.argv.slice(2), secrets).then(() => process.exit(0), (why) => {
    console.error(redact(why.message, secrets));
    process.exit(1);
  });
}
