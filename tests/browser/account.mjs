// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The account pages a directory serves (`/account/*`, built from
// web/account/src), driven as a person drives them, and a CYFR's
// pages that send the browser there and take it back: an account made at
// `/account/new`, a request signed at `/account/sign` (a sign-in, a
// change confirmed in the tab that asked for it, a device let in), an app signed in at
// `/account/device`, the recovery code's page `/account/recover` and the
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
// A CYFR is asked at its own doors, `/auth/*`, by a page of its origin that is
// nobody's: `signIn`, `setUp` and `join` are a person's browser and their
// account's pages, and press nothing of whatever client the CYFR serves. A
// change is confirmed in the tab that asked for it (`confirmHere`).

import { randomBytes, randomUUID } from "node:crypto";
import { SESSION_COOKIE, askHome, virtualAuthenticator, waitFor } from "./lib.mjs";

const STEP_MS = 60_000;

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

// The account pages' own recovery code reader, beside this file as it is in the
// checkout; harness.sh `playwright_run` has it there in the container too.
let reader = null;
const codeReader = () => (reader ??= import("../../web/account/src/recovery_code.js"));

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

// A key's short code, as the pages list it.
const shortCode = (kid) => kid.slice("sha256:".length, "sha256:".length + 16);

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

// "Open <the CYFR's address>" on the new page's last section: the passkey asked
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

// The sign page the browser is on, its request signed with the passkey: `what`
// the page asks ("Sign in to …", the title of the change a confirmation names, a
// registry operation in words), the `facts` below it, each its label and its
// lines, and whether it returned, or the error it says.
export async function usePasskey(page, keys, { timeoutMs = STEP_MS } = {}) {
  await page.waitForURL((url) => url.pathname === "/account/sign", { timeout: timeoutMs });
  await keys.attach(page);
  const asked = await settle(page, ["ask"], { timeoutMs });
  if (asked.section !== "ask") return { what: null, facts: [], returned: false, error: asked.error };
  const said = await asksOf(page);
  await page.locator("#use-passkey").click();
  const outcome = await waitFor(async () => {
    if (new URL(page.url()).pathname !== "/account/sign") return { returned: true, error: null };
    const now = await shown(page);
    return now.error ? { returned: false, error: now.error } : null;
  }, { timeoutMs, stepMs: 100, what: "the sign page to return" });
  await keys.sync();
  return { ...said, ...outcome };
}

/** What the sign page asks, and the facts below it. */
async function asksOf(page) {
  const what = (await page.locator("#what").textContent()).trim();
  const facts = await page.locator("#what-facts dt").evaluateAll((labels) => labels.map((label) => [label, ...label.nextElementSibling.children].map((said) => said.textContent)));
  return { what, facts };
}

// A sign-in at `home` from a browser whose passkey the browser refuses, as
// one holding none for the account does: whether the sign page showed "Get
// your @name" and "Use your recovery code" before any passkey was asked for
// (`atOnce`) and still once refused (`stays`), the sentence it then says,
// whether both carry the sign page's request, and the recovery page the
// second opens.
export async function refusedPasskey(page, keys, home, { timeoutMs = STEP_MS } = {}) {
  await asksToSign(page, home, await requested(page, home, "sign_in"));
  await page.waitForURL((url) => url.pathname === "/account/sign", { timeout: timeoutMs });
  await keys.attach(page);
  const asked = await settle(page, ["ask"], { timeoutMs });
  if (asked.section !== "ask") return { error: asked.error, atOnce: false, stays: false, carries: false, recover: null };
  const request = new URL(page.url()).hash.slice(1);
  const ways = async () => (await page.locator("#new-link").isVisible()) && (await page.locator("#recover-link").isVisible());
  const atOnce = await ways();
  await page.locator("#use-passkey").click();
  const said = await settle(page, [], { timeoutMs });
  const stays = await ways();
  const leads = (id) => page.locator(id).getAttribute("href");
  const carries = (await leads("#new-link")) === `new#request=${request}` && (await leads("#recover-link")) === `recover#request=${request}`;
  await page.locator("#recover-link").click();
  await page.waitForURL((url) => url.pathname === "/account/recover", { timeout: timeoutMs });
  const opened = await settle(page, ["enter"], { timeoutMs });
  return { error: said.error, atOnce, stays, carries: carries && new URL(page.url()).hash === `#request=${request}`, recover: opened.section };
}

// The CYFR app on `device` signed in to the account of the passkey the person
// uses, at `directory`'s `/account/device`, opened as the app opens it
// (`cyfr-native-sign-in/v2`): the section it ends on (`signed`) or the error it
// says, what the passkey signed, as the link back to the app brings it, and,
// where that is an entry, the status that the directory answered it with, sent
// as the app sends it. `account` and `known` are the account of an app that has
// one, and the kid of the key it already holds.
export async function addDevice(page, keys, { directory, device, account, known, attempt = randomBytes(32).toString("base64url"), timeoutMs = STEP_MS }) {
  const { fragment } = await import("../../web/account/src/sign_in.js");
  const request = { v: 2, attempt, key: device.pub, expires_at: Date.now() + 600_000, ...(account && { account }), ...(known && { known }) };
  await keys.attach(page);
  await openAfresh(page, `${directory.origin}/account/device#${fragment(request)}`);
  const asked = await settle(page, ["ask"], { timeoutMs });
  if (asked.section !== "ask") return { ...asked, signed: null, written: null };
  // A directory takes an entry from whoever brings it: here from its own page, in the app's place.
  let written = null;
  const ended = await signsForTheApp(page, keys, `done?attempt=${attempt}&signed=`, { timeoutMs }, async (signed) => {
    if (signed?.entry) written = (await posts(page, `/directory/v1/${signed.account}/append`, signed.entry)).status;
  });
  return { ...ended, written };
}

// The page that the app opened, signed with the passkey: the section it ends on
// or the error it says, and what it `signed`, which the link back to the app says
// after `way`, and `meanwhile` is given while the page stands.
async function signsForTheApp(page, keys, way, { timeoutMs }, meanwhile = async () => {}) {
  const { parseFragment } = await import("../../web/account/src/sign_in.js");
  const { back: leads } = await import("../../web/account/src/native_sign_in.js");
  // The page shows the link nowhere: it is seen as the browser goes to it.
  const back = leads(way);
  let link = null;
  const goes = (request) => { if (request.url().startsWith(back)) link = request.url(); };
  page.on("request", goes);
  await page.locator("#use-passkey").click();
  const ended = await settle(page, ["signed"], { timeoutMs });
  await keys.sync();
  if (ended.section === "signed") await waitFor(async () => link, { timeoutMs, stepMs: 100, what: "the page to lead back to the app" });
  page.off("request", goes);
  const signed = link && parseFragment(link.slice(back.length));
  await meanwhile(signed);
  // Chromium asks its person whether to open the app, and until they answer or
  // the tab goes elsewhere it asks for no passkey there.
  await page.goto("about:blank");
  return { ...ended, signed };
}

// A device let in by its person's passkey, at `directory`'s `/account/sign`,
// opened as its app opens it with the home's `request` (`letsIn`, device.mjs):
// what the page asked and its `facts`, as `usePasskey` has them, and the passkey's
// `answer`, which the link back brings the app, or the error the page says.
export async function letsInHere(page, keys, { directory, request, timeoutMs = STEP_MS }) {
  const { fragment } = await import("../../web/account/src/sign_in.js");
  await keys.attach(page);
  await openAfresh(page, `${directory.origin}/account/sign#${fragment(request)}`);
  const asked = await settle(page, ["ask"], { timeoutMs });
  if (asked.section !== "ask") return { what: null, facts: [], answer: null, error: asked.error };
  const said = await asksOf(page);
  const { signed, error } = await signsForTheApp(page, keys, "let-in?answer=", { timeoutMs });
  return { ...said, answer: signed, error };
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
  const drawn = async (buttons, secrets) => {
    for (const button of buttons) await page.locator(button).click();
    const fresh = await settle(page, ["show-code"], { timeoutMs });
    if (fresh.section !== "show-code") return { code: null, ...fresh };
    const next = await readShownCode(page, secrets);
    return { code: next, ...(await submitted(() => page.locator("#saved").click())) };
  };
  return {
    opened,
    keys: () => listed(page),
    addCode: (secrets) => drawn(["#add-code"], secrets),
    replace: (secrets) => drawn(["#replace", "#replace-yes"], secrets),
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
// A CYFR's doors
// ---------------------------------------------------------------------------

// A sign-in at `home`: what the sign page asked, and whether the browser
// `landed` with a session, or the `error`.
export const signIn = (page, keys, home, { timeoutMs = STEP_MS } = {}) => comesIn(page, keys, home, { timeoutMs });

// `home` set up by its first person, with the `token` of its setup link.
export const setUp = (page, keys, home, token, { timeoutMs = STEP_MS } = {}) => comesIn(page, keys, home, { door: "setup", word: token, timeoutMs });

// Somebody new come in at `home` by the `code` of an invitation's link.
export const join = (page, keys, home, code, { timeoutMs = STEP_MS } = {}) => comesIn(page, keys, home, { door: "invite", word: code, timeoutMs });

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
// its sign-in page before any script of it runs (contracts/vectors/login_directory.json).
async function asksToSign(page, home, request) {
  const { status, body } = await askHome(home, RETURN);
  const directory = /\sdata-account-directory="(https?:\/\/[^"&]+)"/.exec(body)?.[1];
  if (!directory) throw new Error(`${home.host} names no account service at ${RETURN}: ${status}`);
  await openAfresh(page, `${directory}/account/sign#${request}`);
}

// `request` signed on the account's page with the passkey, and `back` done with
// what it sent the browser back with, on a page of `home`'s origin: `what` the
// sign page asked, its `facts`, and what `back` answers, or the error the sign
// page says.
async function signsFor(page, keys, home, request, back, { timeoutMs }) {
  await asksToSign(page, home, request);
  return withEmptyReturn(page, home, async () => {
    const { what, facts, returned, error } = await usePasskey(page, keys, { timeoutMs });
    if (!returned) return { what, facts, error };
    const at = new URL(page.url());
    if (!returnOf(home)(at)) return { what, facts, error: `the sign page went to ${at.origin}${at.pathname}` };
    return { what, facts, ...(await back(at.hash.slice(1))) };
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

// A change its person signs for in the tab they ask in: `op` called with `args`
// in `session`, theirs at `home` (tests/lib/home.mjs `Home.session`), the
// card it raises signed on the account's page, which `page` leaves for and comes
// back from, and the very same call made again, naming the card. Answers what
// the sign page asked and its `facts`, whether the change was `confirmed` and
// what it did, as `answer`, or the `error`. One that raised no card is done, and
// asked nothing.
export async function confirmHere(page, keys, home, session, op, args, { timeoutMs = STEP_MS } = {}) {
  const idem = randomUUID();
  let card;
  try {
    return { what: null, facts: [], confirmed: true, answer: await session.call(op, args, { idem }) };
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
// has it; harness.sh `browser_account_service`)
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

// The value of the session cookie `page`'s browser holds for `home`, or null.
export async function sessionCookie(page, home) {
  const cookie = (await page.context().cookies(home.origin)).find((c) => c.name === SESSION_COOKIE.name);
  return cookie ? cookie.value : null;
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
