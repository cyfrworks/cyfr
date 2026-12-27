// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// A person's browser at a V2 home, signed in as they sign in: the button of the
// home's own page, the account's sign page at the directory (account.mjs
// `usePasskey`), their passkey, and back. It is the V2 side of session.exs,
// which minted a session's cookie inside the release; the only cookie here is
// the one the home set.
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

import { passkeys, sessionCookie, usePasskey } from "./account.mjs";
import { homeOf, launchBrowser, readHomes, redact, startProxy, waitFor } from "./lib.mjs";

const STEP_MS = 30_000;
/** Each door of a home: the page it is on, and what its button says. */
const DOORS = {
  sign_in: { path: "/login", button: "Sign in" },
  setup: { path: "/setup", button: "Set up this CYFR" },
  invite: { path: "/invite", button: "Join this CYFR" },
};

/** What the home's page says beside its button, which is why somebody was not let in. */
const said = (page) => page.locator("header p[role=status]").innerText().catch(() => "");

/**
 * `page`, whose person has the passkeys `keys`, signed in at `home` by `door`,
 * with the `word` its link has. Answers what the sign page asked, and whether
 * the home let them in: its page then shows the application, and else says why
 * in `error`.
 */
export async function signIn(page, keys, home, { door = "sign_in", word = "", timeoutMs = STEP_MS } = {}) {
  const { path, button } = DOORS[door];
  await page.goto(`${home.origin}${path}${word ? `#${word}` : ""}`);
  await page.getByRole("button", { name: button, exact: true }).click({ timeout: timeoutMs });
  const asked = await usePasskey(page, keys, { timeoutMs });
  if (!asked.returned) return { ...asked, landed: false };
  const outcome = await waitFor(async () => {
    if (new URL(page.url()).origin !== home.origin) return null;
    if (await page.locator("iframe.app").count()) return { landed: true, error: null };
    const offered = await page.locator("header button").isVisible().catch(() => false);
    return offered ? { landed: false, error: await said(page) } : null;
  }, { timeoutMs, stepMs: 50, what: `${home.host} to let its person in` });
  return { what: asked.what, ...outcome };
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
    const { what, landed, error } = await signIn(page, passkeys([credential]), home, { door, word });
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
