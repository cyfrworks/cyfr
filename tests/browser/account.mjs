// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The account pages a directory serves (`/account/*`, built from
// apps/cyfr/assets/account), driven as a person drives them, and a CYFR's
// pages that send the browser there and take it back: an account made at
// `/account/new`, a request signed at `/account/sign` (a sign-in, a
// confirmation in the tab the system layer opens), a device added at
// `/account/add`, the recovery code's page `/account/recover` and the
// devices page `/account/devices`. Every passkey is made and used by
// Chromium's virtual WebAuthn authenticator (lib.mjs `virtualAuthenticator`),
// so these are Chromium's alone.
//
// A person's passkeys are held by the proof (`passkeys()`), as their
// platform keeps them: an authenticator lives in one page, so each page a
// ceremony runs in is given one holding every credential the person has,
// and what each authenticator holds is read back after every ceremony.
// One holder is one person: a discoverable assertion picks the one
// credential of the page's host it holds.
//
// The pages show one section of their `main` at a time; each step here
// waits for the section a step leads to, or for the error the page says,
// and answers what it saw. A recovery code the page shows is read as the
// person reads it and joins the proof's `secrets` (lib.mjs `redact`)
// before it is decoded, its secret once decoded.
//
// With RELEASE_BOOT_STACK=v2 a CYFR is asked at its own doors, `/auth/*`, by a
// page of its origin that is nobody's: `signIn`, `setUp` and `join` there are a
// person's browser and their account's pages, and press nothing of whatever
// client the CYFR serves. A change is confirmed in the tab that asked for it
// (`confirmHere`).

import { randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { SESSION_COOKIE, askHome, virtualAuthenticator, waitFor } from "./lib.mjs";

const STEP_MS = 60_000;
const V2 = process.env.RELEASE_BOOT_STACK === "v2";
// How long a return page that said "Confirmed" has to close its tab.
const CLOSE_MS = 15_000;

// A person's passkeys: every credential an authenticator of theirs made,
// given to each page `attach` names. `list()` reads them back first.
// `initial`, credentials another holder listed, start it as a synced
// passkey reaches another device of the person's.
export function passkeys(initial = []) {
  const held = new Map(initial.map((credential) => [credential.credentialId, credential]));
  const attached = new Map();
  const sync = async () => {
    for (const [page, authenticator] of attached) {
      if (page.isClosed()) {
        attached.delete(page);
        continue;
      }
      const credentials = await authenticator.credentials().catch(() => null);
      if (!credentials) continue;
      for (const credential of credentials) {
        const known = held.get(credential.credentialId);
        if (!known || credential.signCount >= known.signCount) held.set(credential.credentialId, credential);
      }
    }
  };
  return {
    async attach(page) {
      if (attached.has(page)) return attached.get(page);
      await sync();
      const authenticator = await virtualAuthenticator(page);
      for (const credential of held.values()) await authenticator.add(credential);
      attached.set(page, authenticator);
      return authenticator;
    },
    sync,
    async list() {
      await sync();
      return [...held.values()];
    },
  };
}

// The section of `main` the page shows, and the error that section says.
async function shown(page) {
  return page.evaluate(() => {
    const section = [...document.querySelectorAll("main > section")].find((s) => !s.hidden);
    if (!section) return { section: null, error: null };
    const error = [...section.querySelectorAll(".error, #refused-text")]
      .map((e) => (e.hidden ? "" : e.textContent.trim())).find(Boolean);
    return { section: section.id, error: error || null };
  }).catch(() => ({ section: null, error: null }));
}

// The section once it is one of `sections`, or once the one shown says an
// error (with `orError`): `{section, error}`.
async function settle(page, sections, { orError = true, timeoutMs = STEP_MS } = {}) {
  return waitFor(async () => {
    const now = await shown(page);
    if (sections.includes(now.section) || (orError && now.error) || now.section === "refused") return now;
    return null;
  }, { timeoutMs, stepMs: 100, what: `the account page to show ${sections.join(" or ")}` });
}

// The account pages' own recovery code reader: from the checkout beside
// this file, or, in the Playwright container, from the assets it mounts at
// /assets (harness.sh `playwright_run`).
const READER = "account/recovery_code.js";
let reader = null;
function codeReader() {
  if (!reader) {
    const beside = new URL(`../../apps/cyfr/assets/${READER}`, import.meta.url);
    reader = import(existsSync(beside) ? beside.href : pathToFileURL(`/assets/${READER}`).href);
  }
  return reader;
}

// The recovery code `code`, as `where` showed it, decoded:
// `{code, identifier, secret}`, both joined to `secrets` as they are read.
export async function decodeCode(code, secrets, where = "the page") {
  secrets.push(code);
  const { decodeRecoveryCode } = await codeReader();
  const read = await decodeRecoveryCode(code);
  if (read.error) throw new Error(`the recovery code ${where} shows does not read: ${read.error}`);
  secrets.push(read.secret);
  return { code, identifier: read.identifier, secret: read.secret };
}

// The recovery code the page shows (`#code`), read as the person reads it
// (`decodeCode`).
export async function readShownCode(page, secrets) {
  await page.locator("#show-code:not([hidden]) #code").waitFor({ timeout: STEP_MS });
  return decodeCode((await page.locator("#code").textContent()).trim(), secrets);
}

// A key's short code, as a device and the pages show it.
export const shortCode = (kid) => kid.slice("sha256:".length, "sha256:".length + 16);

// ---------------------------------------------------------------------------
// The account pages
// ---------------------------------------------------------------------------

// `url` opened afresh: a page already at the same address but its fragment
// is left first, since a change of fragment alone would not load it again.
async function openAfresh(page, url) {
  if (page.url().split("#")[0] === url.split("#")[0]) await page.goto("about:blank");
  await page.goto(url);
}

// An account made at `/account/new`: at `directory`'s page with `name`
// in its fragment, or, with no directory, on the page the browser was sent
// to (a CYFR's "Get your @name", whose request the page answers
// after). `name` typed, "That's me", which makes the passkey,
// the code read (`readShownCode`), "I saved it", which submits.
// Answers the code, the section the page ends on (`done`, or `done-return`
// when a CYFR's request waits) and any error it says.
export async function createAccount(page, keys, options) {
  const begun = await beginAccount(page, keys, options);
  return begun.section === "show-code" ? finishAccount(page, keys, begun, options) : begun;
}

// `createAccount` up to the code shown: the name chosen and the passkey
// made, nothing sent to the registry yet. Answers the section the page is
// on (`show-code` when it got there), the code and any error it says.
export async function beginAccount(page, keys, { directory = null, name, secrets, timeoutMs = STEP_MS }) {
  await keys.attach(page);
  if (directory) await openAfresh(page, `${directory.origin}/account/new#name=${encodeURIComponent(name)}`);
  else await page.waitForURL((url) => url.pathname === "/account/new", { timeout: timeoutMs });
  const chose = await settle(page, ["choose"], { timeoutMs });
  if (chose.section !== "choose") return { ...chose, code: null };
  await page.locator("#name").fill(name);
  // A registry that names a policy asks it accepted before a first claim.
  if (await page.locator("#acceptance:not([hidden])").count()) await page.locator("#accept").check();
  await page.locator("#create").click();
  const codeShown = await settle(page, ["show-code"], { timeoutMs });
  if (codeShown.section !== "show-code") return { ...codeShown, code: null };
  return { ...codeShown, code: await readShownCode(page, secrets) };
}

// The rest of `createAccount` on a page `beginAccount` left at its code:
// "I saved it", which sends the account, its passkey and its name.
export async function finishAccount(page, keys, begun, { timeoutMs = STEP_MS } = {}) {
  await keys.attach(page);
  await page.locator("#saved").click();
  const ended = await settle(page, ["done", "done-return", "rename", "policy-again"], { timeoutMs });
  await keys.sync();
  return { ...ended, code: begun.code };
}

// "Open your CYFR" on the new page's last section: the passkey asked
// once more, and the browser sent to the request's return.
export async function continueToCyfr(page, keys, home, { timeoutMs = STEP_MS } = {}) {
  await keys.attach(page);
  const label = (await page.locator("#continue").textContent()).trim();
  await page.locator("#continue").click();
  const left = await waitFor(async () => {
    if (new URL(page.url()).origin === home.origin) return { left: true };
    const now = await shown(page);
    return now.error ? { left: false, error: now.error } : null;
  }, { timeoutMs, stepMs: 100, what: "the new page to return to the CYFR" });
  await keys.sync();
  return { label, ...left };
}

// The sign page the browser is on, its request signed with the passkey:
// what the page asks ("Sign in to …", the change a confirmation names, a registry
// operation in words) and whether it returned, or the error it says.
export async function usePasskey(page, keys, { timeoutMs = STEP_MS } = {}) {
  await page.waitForURL((url) => url.pathname === "/account/sign", { timeout: timeoutMs });
  await keys.attach(page);
  const asked = await settle(page, ["ask"], { timeoutMs });
  if (asked.section !== "ask") return { what: null, returned: false, error: asked.error };
  const what = (await page.locator("#what").textContent()).trim();
  await page.locator("#use-passkey").click();
  const outcome = await waitFor(async () => {
    if (new URL(page.url()).pathname !== "/account/sign") return { returned: true, error: null };
    const now = await shown(page);
    return now.error ? { returned: false, error: now.error } : null;
  }, { timeoutMs, stepMs: 100, what: "the sign page to return" });
  await keys.sync();
  return { what, ...outcome };
}

// A sign-in at `home` from a browser whose passkey the browser refuses, as
// one holding none for the account does: whether the sign page showed "Use
// your recovery code" before any passkey was asked for (`atOnce`), the
// sentence it then says, whether it offers "Create a passkey" from the start
// and still once refused, and that opens the page asking the account's
// name, whether "Use your recovery code" carries the sign page's request,
// and the recovery page it opens.
export async function refusedPasskey(page, keys, home, { timeoutMs = STEP_MS } = {}) {
  if (V2) await asksToSign(page, home, await requested(page, home, "sign_in"));
  else {
    await page.goto(`${home.origin}/login`);
    await page.waitForSelector(".phx-connected", { timeout: timeoutMs });
    await page.locator('[data-test="sign-in"]').click();
  }
  await page.waitForURL((url) => url.pathname === "/account/sign", { timeout: timeoutMs });
  await keys.attach(page);
  const asked = await settle(page, ["ask"], { timeoutMs });
  if (asked.section !== "ask") return { error: asked.error, atOnce: false, offered: false, carries: false, recover: null };
  const request = new URL(page.url()).hash.slice(1);
  const atOnce = await page.locator("#recover-link").isVisible();
  const early = await page.locator("#offer-start").isVisible();
  await page.locator("#use-passkey").click();
  const said = await settle(page, [], { timeoutMs });
  let offered = early && (await page.locator("#offer-start").isVisible());
  if (offered) {
    await page.locator("#offer-start").click();
    offered = (await settle(page, ["offer"], { timeoutMs })).section === "offer" && (await page.locator("#offer-name").isVisible());
    // The same request again, read from the address, to follow the other way on.
    await page.reload();
    await settle(page, ["ask"], { timeoutMs });
  }
  const carries = (await page.locator("#recover-link").getAttribute("href")) === `recover#request=${request}`;
  await page.locator("#recover-link").click();
  await page.waitForURL((url) => url.pathname === "/account/recover", { timeout: timeoutMs });
  const opened = await settle(page, ["enter"], { timeoutMs });
  return { error: said.error, atOnce, offered, carries: carries && new URL(page.url()).hash === `#request=${request}`, recover: opened.section };
}

// A device added to the account of the passkey the person picks, at
// `directory`'s `/account/add` with the device's key and short code in the
// fragment, as the device's QR code names it: the code the page shows, and
// the section it ends on (`added`) or the error it says.
export async function addDevice(page, keys, { directory, device, code = shortCode(device.kid), timeoutMs = STEP_MS }) {
  await keys.attach(page);
  await openAfresh(page, `${directory.origin}/account/add#key=${device.pub}&alg=ed25519&kind=device&code=${code}`);
  const asked = await settle(page, ["ask"], { timeoutMs });
  if (asked.section !== "ask") return { ...asked, shown: null };
  const shownCode = (await page.locator("#device-code").textContent()).trim();
  await page.locator("#add").click();
  const ended = await settle(page, ["added"], { timeoutMs });
  await keys.sync();
  return { ...ended, shown: shownCode };
}

// The rows a key list (`#keys`) shows, as their text.
const listed = (page) => page.$$eval("#keys li > span", (els) => els.map((e) => e.textContent.trim()));

// Click the Remove of `kid`'s row.
async function removeRow(page, kid) {
  const row = page.locator(`#keys li[data-kid="${kid}"]`);
  if ((await row.count()) !== 1) throw new Error(`the page lists ${await row.count()} rows for the key ${shortCode(kid)}`);
  // Remove asks first: the row then holds the question, its own Remove
  // (the one that acts) and Keep.
  await row.locator("button", { hasText: "Remove" }).click();
  await row.locator("button.danger", { hasText: "Remove" }).click();
}

// The recovery code's page at `directory`, opened with `code`: `opened`
// (the section it shows, `account`, or the error it says) and what the
// page then offers, each step settling once the directory's log changed
// (`readLog`, `identifier`) or the page said why not:
//   keys()            the rows it lists
//   addCode(secrets)  another code drawn, shown, read and saved, then submitted
//   replace(secrets)  every key replaced: a new code, the account's only one
//   removeKey(kid)    a key removed
//   addPasskey()      a new passkey for the account
export async function recoveryPage(page, keys, { directory, code, identifier, timeoutMs = STEP_MS }) {
  await keys.attach(page);
  await openAfresh(page, `${directory.origin}/account/recover#`);
  await settle(page, ["enter"], { timeoutMs });
  await page.locator("#code-input").fill(code);
  await page.locator("#enter-code").click();
  const opened = await settle(page, ["account"], { timeoutMs });
  const submitted = async (act) => {
    const before = (await readLog(directory, identifier)).length;
    await act();
    const outcome = await waitFor(async () => {
      const now = await shown(page);
      if (now.error) return { done: false, error: now.error };
      const log = await readLog(directory, identifier);
      return log.length > before && now.section === "account" ? { done: true, error: null } : null;
    }, { timeoutMs, stepMs: 200, what: "the recovery page's change to reach the log" });
    await keys.sync();
    return outcome;
  };
  const drawn = async (button, secrets) => {
    await page.locator(button).click();
    const fresh = await settle(page, ["show-code"], { timeoutMs });
    if (fresh.section !== "show-code") return { code: null, ...fresh };
    const next = await readShownCode(page, secrets);
    return { code: next, ...(await submitted(() => page.locator("#saved").click())) };
  };
  return {
    opened,
    keys: () => listed(page),
    addCode: (secrets) => drawn("#add-code", secrets),
    replace: (secrets) => drawn("#replace", secrets),
    removeKey: (kid) => submitted(() => removeRow(page, kid)),
    addPasskey: () => submitted(() => page.locator("#add-passkey").click()),
  };
}

// The devices page at `directory`, opened with the passkey: `opened` and
// `keys()` as `recoveryPage` has them, and `removeKey(kid)`, a key removed
// with the passkey in use, settling once the log changed.
export async function devicesPage(page, keys, { directory, identifier, timeoutMs = STEP_MS }) {
  await keys.attach(page);
  await openAfresh(page, `${directory.origin}/account/devices#`);
  await settle(page, ["ask"], { timeoutMs });
  await page.locator("#open").click();
  const opened = await settle(page, ["list"], { timeoutMs });
  await keys.sync();
  return {
    opened,
    keys: () => listed(page),
    async removeKey(kid) {
      const before = (await readLog(directory, identifier)).length;
      await removeRow(page, kid);
      const outcome = await waitFor(async () => {
        const now = await shown(page);
        if (now.error) return { done: false, error: now.error };
        return (await readLog(directory, identifier)).length > before ? { done: true, error: null } : null;
      }, { timeoutMs, stepMs: 200, what: "the removal to reach the log" });
      await keys.sync();
      return outcome;
    },
  };
}

// ---------------------------------------------------------------------------
// A CYFR's pages
// ---------------------------------------------------------------------------

// Where a CYFR's page left the browser once an answer came back: `landed`
// at `home` off its sign-in, setup and invitation pages, or the error the
// page it stayed on shows.
export async function landing(page, home, { timeoutMs = STEP_MS } = {}) {
  const errors = page.locator('[data-test="sign-in-error"], [data-test="setup-error"], [data-test="invite-error"]');
  return waitFor(async () => {
    const url = new URL(page.url());
    if (url.origin === home.origin && !["/login", "/setup", "/invite"].includes(url.pathname) &&
      !url.pathname.startsWith("/auth/")) return { landed: true, at: url.pathname, error: null };
    if (await errors.count().catch(() => 0)) {
      const error = (await errors.first().innerText().catch(() => "")).trim();
      if (error) return { landed: false, at: url.pathname, error };
    }
    return null;
  }, { timeoutMs, stepMs: 100, what: `the browser to land at ${home.host}` });
}

// A sign-in at `home`: its sign-in page's one button, the sign page's
// passkey, and the landing.
export async function signIn(page, keys, home, { timeoutMs = STEP_MS } = {}) {
  if (V2) return comesIn(page, keys, home, { timeoutMs });
  await page.goto(`${home.origin}/login`);
  await page.waitForSelector(".phx-connected", { timeout: timeoutMs });
  await page.locator('[data-test="sign-in"]').click();
  const asked = await usePasskey(page, keys, { timeoutMs });
  if (!asked.returned) return { ...asked, landed: false };
  return { what: asked.what, ...(await landing(page, home, { timeoutMs })) };
}

// `home` set up by its first person through its setup link (`token` in
// the fragment): "Sign in with your @name", the sign page's passkey, and
// the landing; answers what the sign page asked and where the browser
// landed.
export async function setUp(page, keys, home, token, { timeoutMs = STEP_MS } = {}) {
  if (V2) return comesIn(page, keys, home, { door: "setup", word: token, timeoutMs });
  await page.goto(`${home.origin}/setup#${token}`);
  await page.locator('[data-test="setup-sign-in"]').click({ timeout: timeoutMs });
  const asked = await usePasskey(page, keys, { timeoutMs });
  if (!asked.returned) return { ...asked, landed: false };
  return { what: asked.what, ...(await landing(page, home, { timeoutMs })) };
}

// ---------------------------------------------------------------------------
// A V2 CYFR's doors
// ---------------------------------------------------------------------------

// Each door, and what the word of the link that opens it is called there.
const DOORS = { sign_in: { path: "/auth/sign-in" }, setup: { path: "/auth/setup", word: "token" }, invite: { path: "/auth/invite", word: "code" } };
// Where a CYFR has the account's pages send a browser back to.
const RETURN = "/login";

// Whether `url` is that page of `home`'s.
const returnOf = (home) => (url) => url.origin === home.origin && url.pathname === RETURN;

// While `does` runs, that page is an empty one of the CYFR's origin: what a
// client there does with an answer is done here. The CYFR's own is served again
// after.
async function withEmptyReturn(page, home, does) {
  const isReturn = returnOf(home);
  const empty = (route) => route.fulfill({ contentType: "text/html; charset=utf-8", body: "<!doctype html><title>back</title>" });
  await page.route(isReturn, empty);
  try {
    return await does();
  } finally {
    await page.unroute(isReturn, empty);
  }
}

// `body` posted to `path` by the page `page` is at, as a client there posts it:
// the status and the JSON it was answered.
const posts = (page, path, body) => page.evaluate(async ([path, body]) => {
  const answer = await fetch(path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
  return { status: answer.status, said: await answer.json().catch(() => null) };
}, [path, body]);

// Why a CYFR did not do something, for a proof's record: its reason and its sentence.
const refusal = ({ status, said }) => ({ reason: said?.reason ?? String(status), error: said?.message ?? `answered ${status}` });

// The request `home` has a browser sign at `door`.
async function requested(page, home, door) {
  const asked = await withEmptyReturn(page, home, async () => {
    await openAfresh(page, `${home.origin}${RETURN}`);
    return posts(page, DOORS[door].path, {});
  });
  if (asked.status !== 200) throw new Error(`${home.host} asks nothing at its door ${door}: ${refusal(asked).reason}`);
  return asked.said.request;
}

// Sends `page` to have `request` signed, at the account service `home` names on
// its sign-in page before any script of it runs (tests/fixtures/login_directory.json).
async function asksToSign(page, home, request) {
  const { status, body } = await askHome(home, RETURN);
  const directory = /\sdata-account-directory="(https?:\/\/[^"&]+)"/.exec(body)?.[1];
  if (!directory) throw new Error(`${home.host} names no account service at ${RETURN}: ${status}`);
  await openAfresh(page, `${directory}/account/sign#${request}`);
}

// `request` signed on the account's page with the passkey, and `back` done with
// what it sent the browser back with, on a page of `home`'s origin: what the
// sign page asked and what `back` answers, or the error the sign page says.
async function signsFor(page, keys, home, request, back, { timeoutMs }) {
  await asksToSign(page, home, request);
  return withEmptyReturn(page, home, async () => {
    const { what, returned, error } = await usePasskey(page, keys, { timeoutMs });
    if (!returned) return { what, error };
    const at = new URL(page.url());
    if (!returnOf(home)(at)) return { what, error: `the sign page went to ${at.origin}${at.pathname}` };
    return { what, ...(await back(at.hash.slice(1))) };
  });
}

// A person let in at `door` of `home`, with the `word` its link has: what the
// sign page asked and whether the browser was given a session, or why not.
async function comesIn(page, keys, home, { door = "sign_in", word, timeoutMs = STEP_MS } = {}) {
  const { path, word: named } = DOORS[door];
  const outcome = await signsFor(page, keys, home, await requested(page, home, door), async (signed) => {
    const answer = await posts(page, path, { signed, ...(named ? { [named]: word } : {}) });
    return answer.status === 200 ? { landed: true, error: null } : refusal(answer);
  }, { timeoutMs });
  return { landed: false, ...outcome };
}

// Somebody new come in at a V2 `home` by the `code` of an invitation's link.
export const join = (page, keys, home, code, { timeoutMs = STEP_MS } = {}) => comesIn(page, keys, home, { door: "invite", word: code, timeoutMs });

// A change its person signs for in the tab they ask in: `op` called with `args`
// in `session`, theirs at a V2 `home` (tests/lib/home.mjs `Home.session`), the
// card it raises signed on the account's page, which `page` leaves for and comes
// back from, and the very same call made again, naming the card. Answers what
// the sign page asked, whether the change was `confirmed` and what it did, as
// `answer`, or the `error`. One that raised no card is done, and asked nothing.
export async function confirmHere(page, keys, home, session, op, args, { timeoutMs = STEP_MS } = {}) {
  const idem = randomUUID();
  let card;
  try {
    return { what: null, confirmed: true, answer: await session.call(op, args, { idem }) };
  } catch (why) {
    card = why.rejection?.class === "confirmation_required" ? why.rejection.card : null;
    if (!card) throw why;
  }
  const { revision, signing } = await session.card(card);
  const outcome = await signsFor(page, keys, home, signing, async (signed) => {
    try {
      await session.call("system.settle", { card, revision, verdict: "sign", signed });
      return { confirmed: true, answer: await session.call(op, args, { idem, confirmation: card }) };
    } catch (why) {
      if (!why.rejection) throw why;
      return refusal({ status: why.status, said: why.rejection });
    }
  }, { timeoutMs });
  return { confirmed: false, ...outcome };
}

// ---------------------------------------------------------------------------
// The account service's operator's part, asked of run.sh (`ask` as the proof
// has it; harness-v2.sh `browser_account_service`)
// ---------------------------------------------------------------------------

// `does` while the account service answers nobody, which it does again after
// however that ends.
export async function whileUnreachable(ask, does) {
  await ask({ op: "directory", mode: "down" });
  try {
    return await does();
  } finally {
    await ask({ op: "directory", mode: "none" });
  }
}

// The account `identifier` closed for good: its log is gone from here on.
export async function closeAccount(ask, identifier) {
  const answer = await ask({ op: "tombstone", identifier });
  if (answer.result !== "gone" || answer.identifier !== identifier) throw new Error(`the account service did not close the account: ${JSON.stringify(answer)}`);
  return answer;
}

// The session cookie `page`'s browser holds for `home`, the value a run
// reads the session from (harness.sh `browser_session`), or null.
export async function sessionCookie(page, home) {
  const cookie = (await page.context().cookies(home.origin)).find((c) => c.name === SESSION_COOKIE.name);
  return cookie ? cookie.value : null;
}

// Chromium's launch options under which its popup blocker decides, as in a
// person's browser: Playwright turns the blocker off by default, so there
// a tab the page opens with no user activation left opens all the same. A
// proof that walks a confirmation launches with them, so `confirmInTab`'s
// tab opens only from the person's click.
export const POPUPS_BLOCKED = Object.freeze({ ignoreDefaultArgs: ["--disable-popup-blocking"] });

// A confirmation given with the passkey: `click` makes the page ask (the
// system layer's "Confirm with a passkey", which opens the sign page in a
// new tab), the tab's request is signed, and the tab returns to the CYFR's
// return page, which confirms the record and only then says so and closes
// its tab, the page that asked going on by itself. Answers what the sign
// page asked and whether the return page `confirmed` it, or the error it
// shows, and `by` which sign it was: `closed` (the tab closed itself),
// `said` ("Confirmed", the tab still open `CLOSE_MS` after it said so) or
// `went` (to the page the request named); a tab left open is closed. The
// page says "Confirmed" as it asks its tab to close, so "said" is answered
// only once the tab had that long to close: a proof of a flow that
// promises the tab closes requires `closed`.
export async function confirmInTab(page, keys, home, click, { timeoutMs = STEP_MS } = {}) {
  const [tab] = await Promise.all([page.context().waitForEvent("page", { timeout: timeoutMs }), click()]);
  // Whether the tab came back to `home`, seen as it navigates: the return
  // page may close the tab before any reading of its address.
  let back = false;
  tab.on("framenavigated", (frame) => {
    if (frame === tab.mainFrame() && new URL(frame.url()).origin === home.origin) back = true;
  });
  try {
    const asked = await usePasskey(tab, keys, { timeoutMs });
    if (!asked.returned) return { ...asked, confirmed: false };
    const outcome = await confirmed(tab, home, () => back, { timeoutMs });
    if (outcome.by === "said" && (tab.isClosed() || await tab.waitForEvent("close", { timeout: CLOSE_MS }).then(() => true, () => false)))
      return { what: asked.what, ...outcome, by: "closed" };
    return { what: asked.what, ...outcome };
  } finally {
    await keys.sync();
    await tab.close().catch(() => {});
  }
}

// Whether the return page took the confirmation the tab brought back. It
// closes its tab (`account:close`) only once the record is confirmed,
// showing "Confirmed" meanwhile, and shows its error otherwise; a request
// that named a page to go back to sends the tab there once confirmed. A
// tab that closed before it came back to `home` confirmed nothing.
async function confirmed(tab, home, cameBack, { timeoutMs = STEP_MS } = {}) {
  const error = tab.locator('[data-test="sign-in-error"]');
  return waitFor(async () => {
    if (tab.isClosed()) {
      return cameBack()
        ? { confirmed: true, by: "closed", error: null }
        : { confirmed: false, by: null, error: `the tab closed before it came back to ${home.host}` };
    }
    const url = new URL(tab.url());
    if (url.origin !== home.origin || url.pathname.startsWith("/auth/")) return null;
    if (url.pathname !== "/login") return { confirmed: true, by: "went", at: url.pathname, error: null };
    if (await tab.locator('[data-test="confirmed"]').count().catch(() => 0))
      return { confirmed: true, by: "said", error: null };
    const said = (await error.first().innerText().catch(() => "")).trim();
    return said ? { confirmed: false, by: null, error: said } : null;
  }, { timeoutMs, stepMs: 100, what: `the return page at ${home.host} to confirm` });
}

// ---------------------------------------------------------------------------
// The directory's log, as any reader reads it
// ---------------------------------------------------------------------------

// `identifier`'s log at `directory`'s cell (`GET /directory/v1/{id}`,
// every page of it): its status, length and head, each entry's kind, and
// the state its entries leave: the keys listed (kid and kind) and how many
// recovery keys. A refused read answers its status and error alone.
export async function readLog(directory, identifier) {
  const entries = [];
  let after = -1;
  let page;
  for (;;) {
    const answer = await askHome(directory, `/directory/v1/${identifier}${after < 0 ? "" : `?after=${after}`}`);
    if (answer.status !== 200) {
      let error = null;
      try { error = JSON.parse(answer.body).error; } catch { error = null; }
      return { status: answer.status, error, length: 0, head: null, kinds: [], keys: [], recovery: 0 };
    }
    page = JSON.parse(answer.body);
    entries.push(...page.entries);
    if (page.next === null || page.next === undefined) break;
    after = page.next;
  }
  let keys = [];
  let recovery = [];
  for (const entry of entries) {
    if (entry.kind === "genesis") recovery = entry.recovery;
    if (entry.kind === "add_key") keys.push({ kid: entry.key.kid, kind: entry.key.kind });
    if (entry.kind === "remove_key") keys = keys.filter((k) => k.kid !== entry.kid);
    if (entry.kind === "recover") {
      keys = entry.keys.map((k) => ({ kid: k.kid, kind: k.kind }));
      recovery = entry.recovery;
    }
    if (entry.kind === "add_recovery") recovery = entry.recovery;
  }
  return {
    status: 200, error: null, length: page.length, head: page.head, kinds: entries.map((e) => e.kind),
    keys, recovery: recovery.length,
  };
}
