// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The publish proof, run in the Playwright image by run.sh, whose steps
// README.md says:
//
//   node proof.mjs OUT_DIR PAGES COMMIT
//
// PAGES is the real cyfr.run, built from COMMIT. Everything is done as a person
// does it: on cyfr.run's account pages and in the screens a home serves, with a
// passkey of their own. `run.sh` does what they do outside a browser: it makes
// their signing key and runs the lines a page prints.

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync } from "node:fs";

import { createAccount, passkeys, setUp, usePasskey } from "../browser/account.mjs";
import { ask as asks, askHome, homeOf, launchBrowser, readHomes, redact, routedNamed, sleep, startProxy, waitFor } from "../browser/lib.mjs";

const [outDir, pages, commit] = process.argv.slice(2);
const { homes, routed } = readHomes();
const [A, B, REG] = [homeOf(homes, "a.test"), homeOf(homes, "b.test"), { ...routedNamed(routed, "directory"), origin: pages }];
const REGISTRY = "https://registry.run.test";
/** Every recovery code, its secret, the setup tokens and the publishing keys. */
const secrets = [];
const ask = (request, options) => asks(request, { outDir, timeoutMs: 120_000, refuseError: true, ...options });
const step = (what) => console.log(`ok  ${what}`);
const PICTURES = `${outDir}/pictures`;
mkdirSync(PICTURES, { recursive: true });
/** A desk's window and a phone's. */
const SIZES = [["desk", { width: 1280, height: 860 }], ["phone", { width: 390, height: 844 }]];
let taken = 0;

/** One picture of what `page` shows, at a desk and at a phone's width, under `name`. It is left at a desk's. */
async function pictures(page, name) {
  const at = String(++taken).padStart(2, "0");
  for (const [size, viewport] of [...SIZES].reverse()) {
    await page.setViewportSize(viewport);
    await sleep(400);
    await page.screenshot({ path: `${PICTURES}/${at}-${name}-${size}.png` });
  }
}

/** The application of the home `page` is at: the one frame its kernel holds. */
const app = (page) => page.frameLocator("iframe");
const exactly = (text) => new RegExp(`^\\s*${text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}\\s*$`);
/** The form of `within` that is called `title`, opened. */
async function formOf(within, title) {
  const form = within.locator("details").filter({ has: within.locator("summary", { hasText: exactly(title) }) }).last();
  await form.waitFor({ timeout: 30_000 });
  if (!(await form.evaluate((made) => made.open))) await form.locator("summary").first().click();
  return form;
}
/** What is filled in under `label` in `form`: by the words beside it, or by the name it has for a reader. */
const fieldOf = (form, label) => form.locator(`label:has(span:text-is(${JSON.stringify(label)})) :is(input, textarea, select), [aria-label=${JSON.stringify(label)}]`).first();
/** Fills `form` in by its labels. A choice is made by what it is called. */
async function fills(form, values) {
  for (const [label, value] of Object.entries(values)) {
    const field = fieldOf(form, label);
    if ((await field.evaluate((made) => made.tagName)) !== "SELECT") {
      await field.fill(value);
      continue;
    }
    const choice = field.locator("option").filter({ hasText: value }).first();
    await choice.waitFor({ state: "attached", timeout: 30_000 });
    await field.selectOption(await choice.getAttribute("value"));
  }
}
/** The key of `within` that says `label`. */
const keyOf = (within, label) => within.locator("button:visible").filter({ hasText: exactly(label) }).first();
/** Presses it. */
const presses = (within, label) => keyOf(within, label).click();
/** How long the kernel keeps a page that is only read from being closed, in milliseconds. */
const GUARD_MS = 400;
/** Closes the kernel's page that has nothing to send, once it has stood for the guard's time, as its person does who has read it. */
async function shuts(page) {
  await sleep(GUARD_MS + 100);
  await presses(page.locator("dialog.form[open]"), "Close");
}
/** Goes to a page of the application by its keys, one after another. */
async function goes(page, ...labels) {
  for (const label of labels) await presses(app(page), label);
}

/** What the kernel says in its own form, once it says how something ended, and not that it is at work: its heading and its first sentence. */
async function said(page, { timeoutMs = 60_000 } = {}) {
  const form = page.locator("dialog.form[open]:not([aria-busy])");
  await form.waitFor({ timeout: timeoutMs });
  const [title, ...rest] = await form.locator("h2, p").allInnerTexts();
  return [title, rest.filter(Boolean)[0] ?? ""];
}

/**
 * Signs the card the kernel shows with the passkey, on the account's page, and comes back: what the card said, what
 * the sign page asked and the facts below it.
 */
async function signs(page, keys, home, name) {
  const card = page.locator("dialog.system[open]");
  await card.waitFor({ timeout: 60_000 });
  const shown = (await card.innerText()).replace(/\s+/g, " ");
  if (name) await pictures(page, `${name}-card`);
  // A card takes no approving press for a moment after it came, after a form behind it went, and before its end was read.
  await waitFor(async () => {
    if (new URL(page.url()).pathname === "/account/sign") return true;
    await card.evaluate((dialog) => void (dialog.scrollTop = dialog.scrollHeight)).catch(() => {});
    await card.getByRole("button", { name: "Sign", exact: true }).click({ timeout: 1_000 }).catch(() => {});
    await sleep(500);
    return new URL(page.url()).pathname === "/account/sign";
  }, { timeoutMs: 60_000, stepMs: 100, what: "the card to send its person to sign" });
  await page.locator("#use-passkey").waitFor({ timeout: 60_000 });
  if (name) await pictures(page, `${name}-sign`);
  const { what, facts, returned, error } = await usePasskey(page, keys);
  assert.equal(returned, true, error ?? "the sign page did not return");
  await page.waitForURL((url) => url.origin === home.origin, { timeout: 60_000 });
  return { shown, what, facts };
}

async function main(browser) {
  const opens = async () => (await browser.newContext({ viewport: SIZES[0][1] })).newPage();
  const [author, reader] = [{ keys: passkeys(), page: await opens() }, { keys: passkeys(), page: await opens() }];
  /** Sets a home up by `who`, and opens the screens it serves. */
  const setsUp = async ({ page, keys }, home) => {
    const { token } = await ask({ op: "setup_token", cell: home.name }, { secret: true });
    secrets.push(token);
    const came = await setUp(page, keys, home, token);
    assert.deepEqual([came.what, came.landed], [`Sign in to ${home.origin}`, true], came.error);
    await page.goto(`${home.origin}/`);
    await keyOf(app(page), "Settings").waitFor({ timeout: 60_000 });
  };

  /** Has `who` use the registry at their home, asked with the credential that says `credential`, and signs for it. */
  const uses = async ({ page, keys }, home, credential, pictured) => {
    await goes(page, "Settings", "Registries");
    const add = await formOf(app(page), "Use a registry");
    await fills(add, { Address: REGISTRY });
    await fills(add, { Credential: credential });
    if (pictured) await pictures(page, `${pictured}-form`);
    await presses(add, "Use a registry");
    const signed = await signs(page, keys, home, pictured);
    assert.match(signed.shown, /registry\.run\.test/);
    // It is said to be done, over the page that was left to sign, which has it by then.
    assert.deepEqual(await said(page), ["Use a registry", "It is used from now on."]);
    if (pictured) await pictures(page, `${pictured}-used`);
    await shuts(page);
    await app(page).locator(".row").filter({ hasText: REGISTRY }).first().waitFor({ timeout: 30_000 });
  };
  /** Holds the namespace `proof` to the key `signer` at the home `page` shows, or to none. */
  const holds = async (page, signer, pictured) => {
    await goes(page, "Settings", "Registries");
    const held = app(page).locator(".row").filter({ hasText: /^\s*proof/ });
    if (signer === undefined) {
      await presses(held.first(), "Remove");
      await held.first().waitFor({ state: "detached", timeout: 30_000 });
      return;
    }
    const place = await formOf(app(page), "Choose where a namespace comes from");
    await fills(place, { Namespace: "proof", Registry: REGISTRY, "Signing key (public), if its entries must be signed": signer });
    if (pictured) await pictures(page, pictured);
    await presses(place, "Choose where a namespace comes from");
    // The form closes once the home has it: a namespace that was held to another key reads the same before and after.
    await waitFor(async () => ((await place.evaluate((made) => made.open).catch(() => false)) ? null : true), { timeoutMs: 30_000, stepMs: 100, what: "the namespace's key at the home" });
    await held.filter({ hasText: "Signed" }).first().waitFor({ timeout: 30_000 });
  };
  /** What cyfr.run answers anybody who asks for the release `version` of `r:proof.NAME`: whether it has one, and the digest of the very bytes it hands out for it. */
  const released = async (name, version) => {
    const { status, body } = await askHome(REG, `/v2/proof/r/${name}/manifests/${version}`, { accept: "application/vnd.oci.image.manifest.v1+json" });
    return status === 200 ? `sha256:${createHash("sha256").update(body, "utf8").digest("hex")}` : status;
  };

  // account
  for (const [who, name] of [[author, "proof"], [reader, "reader"]]) {
    const made = await createAccount(who.page, who.keys, { directory: REG, name, secrets });
    assert.deepEqual([made.section, made.error], ["done", null]);
  }
  step(`account: @proof and @reader are made at cyfr.run's pages, built from ${commit.slice(0, 12)}`);

  /** Makes a key for `name` at /account/publishing with `who`'s passkey, and reads it as it is shown, once. */
  const makesKey = async ({ page, keys }, name, label, pictured) => {
    await page.goto(`${REG.origin}/account/publishing`);
    await keys.attach(page);
    await page.locator("#open").waitFor();
    if (pictured) await pictures(page, "publishing-ask");
    await page.locator("#open").click();
    await page.locator("#make:not([hidden])").waitFor({ timeout: 60_000 });
    if (pictured) await pictures(page, "publishing-none");
    await page.locator("#label").fill(label);
    assert.deepEqual(await page.locator("#namespace option").allInnerTexts(), [`@${name}`]);
    await page.locator("#make-key").click();
    await page.locator("#made:not([hidden])").waitFor({ timeout: 60_000 });
    const key = (await page.locator("#key").innerText()).trim();
    secrets.push(key);
    assert.match(key, /^cyfr_pt_/);
    if (pictured) await pictures(page, "publishing-made");
    await page.locator("#saved").click();
    await page.locator("#list:not([hidden])").waitFor();
    if (pictured) await pictures(page, "publishing-list");
    await keys.sync();
    return key;
  };
  /** Stores `secret` at `who`'s home as a registry login called `name`, one that publishes or one that only gets, and signs for it. */
  const stores = async ({ page, keys }, home, name, secret, publishes, pictured) => {
    await goes(page, "Settings", "Credentials");
    const form = page.locator("dialog.form[open]");
    // The press opens a form of the kernel's over the application, and a browser may not say that the press was done.
    await keyOf(app(page), "Add a credential").click({ timeout: 5_000 }).catch(() => {});
    await form.waitFor();
    await fills(form, { Name: name, Kind: "Registry login" });
    await fills(form, { Secret: secret, "Hosts it may be sent to": "registry.run.test" });
    if (publishes) await form.locator("label.check input").check();
    if (pictured) await pictures(page, "credential-form");
    // The kernel's own form takes no press for a moment after it came.
    await waitFor(async () => {
      if (await page.locator("dialog.system[open]").count()) return true;
      await presses(form, "Continue").catch(() => {});
      await sleep(600);
      return null;
    }, { timeoutMs: 60_000, stepMs: 50, what: "the card for a credential" });
    const signed = await signs(page, keys, home, pictured && "credential");
    // That it is stored has no page of its own: what says that it is at work goes, and nothing of the kernel's stands there after it.
    await waitFor(async () => ((await page.locator("dialog.form[open][aria-busy], dialog.system[open]").count()) === 0 ? true : null), { timeoutMs: 60_000, stepMs: 50, what: `the credential ${name} stored` });
    await sleep(300);
    assert.deepEqual(await page.locator("dialog.form[open] h2").allInnerTexts(), [], signed.shown);
    if (pictured) await pictures(page, "credential-stored");
  };

  // key
  const { page } = author;
  const key = await makesKey(author, "proof", "My CYFR at a.test", true);
  step("key: a publishing key for the name is made at /account/publishing with the passkey, and shown once");

  // settings
  await setsUp(author, A);
  await pictures(page, "home");
  await stores(author, A, "cyfr.run key", key, true, true);
  await uses(author, A, "cyfr.run key", "registry");
  await app(page).getByText("Uses “cyfr.run key”").first().waitFor({ timeout: 30_000 });
  await pictures(page, "registries");
  step("settings: the key is stored as a registry login that publishes and chosen for the registry, each signed for with the passkey");

  /** Makes `r:proof.NAME` of the reagent `r:local.NAME` this home came with, and opens its page. */
  const copies = async (name) => {
    await goes(page, "Entries");
    const row = app(page).locator(".row").filter({ hasText: `r:local.${name}` }).first();
    await row.waitFor({ timeout: 30_000 });
    await presses(row, "Details");
    const copy = await formOf(app(page), "Make your own copy");
    await fills(copy, { "Your copy": `r:proof.${name}` });
    await presses(copy, "Make your own copy");
    await keyOf(app(page), "Publish this").waitFor({ timeout: 30_000 });
    return (await app(page).locator("h1").first().innerText()).trim();
  };
  /** Presses "Publish this" once, and answers what the button then says. */
  const asksToPublish = async () => {
    await presses(app(page), "Publish this");
    const note = app(page).locator(".asks");
    await waitFor(async () => ((await note.innerText().catch(() => "")).includes("press again") ? true : null), { timeoutMs: 30_000, what: "what would be public" });
    return (await note.innerText()).replace(/\s+/g, " ");
  };
  /** Publishes the version the page is of: what the button said, what the card said, and how the kernel says it ended. */
  const publishes = async (name) => {
    let says;
    // The button says what the card will say, at each width: a press at another width begins anew.
    for (const [size, viewport] of name ? [...SIZES].reverse() : [SIZES[0]]) {
      await page.setViewportSize(viewport);
      await keyOf(app(page), "Publish this").scrollIntoViewIfNeeded();
      says = await asksToPublish();
      if (name) await page.screenshot({ path: `${PICTURES}/${String(++taken).padStart(2, "0")}-${name}-press-${size}.png` });
    }
    await app(page).locator("button.sure").click();
    const signed = await signs(page, author.keys, A, name);
    // The account's page asks for the same, and names it below.
    assert.equal(signed.what, "Publish this");
    assert.ok(signed.facts.some(([, ...lines]) => lines.some((line) => /^r:proof\.[a-z]+:\S+$/.test(line))), `the page does not say which version: ${JSON.stringify(signed.facts)}`);
    const ended = await said(page);
    if (name) await pictures(page, `${name}-ended`);
    await shuts(page);
    return { says, ...signed, ended };
  };

  // unsigned
  await copies("http");
  const plain = await publishes("unsigned");
  assert.match(plain.says, /goes to https:\/\/registry\.run\.test as sha256:[0-9a-f]{64}, unsigned\./);
  const [, digest] = /as (sha256:[0-9a-f]{64})/.exec(plain.says);
  const versionOf = ({ says }) => /^.*?Version (\S+) goes to/.exec(says)[1];
  for (const fact of ["r:proof.http", REGISTRY, digest, "Signed no"]) assert.ok(plain.shown.includes(fact), `${fact} in ${plain.shown}`);
  assert.equal(plain.ended[0], "The version is public");
  assert.ok(plain.ended[1].includes(digest) && plain.ended[1].startsWith("You sent no signature this time."), plain.ended[1]);
  // What anybody gets there is what was signed for, byte for byte.
  assert.equal(await released("http", versionOf(plain)), digest);
  step("unsigned: a copy of a reagent is published under the name, to the digest the button and the card both said, and the kernel says how it ended");

  // signed
  const { public: signer } = await ask({ op: "signing_key", whose: "publisher" });
  await holds(page, signer, "namespace-form");
  await copies("openai");
  await presses(app(page), "Publish this");
  const signature = app(page).locator('textarea[aria-label="Signature"]');
  await signature.waitFor({ timeout: 30_000 });
  const lines = (await app(page).locator(".code pre").innerText()).trim();
  // It says where the tool comes from and how its key is made, for whoever has neither.
  assert.match(await app(page).locator(".signing").innerText(), /cosign comes from sigstore\.dev, and cosign generate-key-pair makes cosign\.key, and cosign\.pub, the signing key you give the namespace in Settings → Registries\./);
  await pictures(page, "signing-step");
  const { bundle } = await ask({ op: "sign", lines });
  await signature.fill(bundle);
  const sealed = await publishes("signed");
  assert.match(sealed.says, /as sha256:[0-9a-f]{64}, with the signature you pasted, which is checked before anything is sent\./);
  assert.ok(sealed.shown.includes("Signed yes"), sealed.shown);
  assert.equal(sealed.ended[0], "Published, signed");
  assert.equal(await released("openai", versionOf(sealed)), /as (sha256:[0-9a-f]{64})/.exec(sealed.says)[1]);
  step("signed: the namespace is held to a key, the release is signed with cosign by the two lines the page prints, and it is published with its signature");

  // pull
  const there = reader.page;
  // A home of this run reaches the registry by its teller alone, which is told who vouches for it here. So the
  // reader asks with a key of their own name, kept as a login that only gets.
  const theirs = await makesKey(reader, "reader", "To get entries");
  await setsUp(reader, B);
  await stores(reader, B, "to get entries", theirs, false);
  await uses(reader, B, "to get entries");
  /** Gets `r:proof.NAME` at `version` from the registry: what the form says, once it has an answer. */
  const gets = async (name, version) => {
    await goes(there, "Entries");
    const get = await formOf(app(there), "Get an entry from a registry");
    await fills(get, { Entry: `r:proof.${name}:${version}` });
    const before = (await get.innerText()).replace(/\s+/g, " ");
    await presses(get, "Get an entry from a registry");
    // It ends with the page's word that it is there, or with the form's why it is not.
    const came = app(there).getByText(`You have r:proof.${name} ${version} now.`);
    const says = async () => ((await get.evaluate((made) => made.open).catch(() => false)) ? (await get.innerText().catch(() => before)).replace(/\s+/g, " ") : before);
    await waitFor(async () => ((await came.count()) > 0 || (await says()) !== before ? true : null), { timeoutMs: 60_000, stepMs: 200, what: `an answer about r:proof.${name}` });
    if ((await came.count()) === 0) return { has: false, says: await says() };
    // Among what is installed, and not among what the registry offers.
    await app(there).locator(".row").filter({ hasText: `r:proof.${name}` }).filter({ has: app(there).locator("button", { hasText: exactly("Details") }) }).first().waitFor({ timeout: 30_000 });
    return { has: true, says: await came.innerText() };
  };
  // Held to somebody else's key: the release is signed, and not by that one.
  const { public: others } = await ask({ op: "signing_key", whose: "another" });
  await holds(there, others);
  const forged = await gets("openai", versionOf(sealed));
  assert.equal(forged.has, false, forged.says);
  assert.match(forged.says, /This isn’t signed by its namespace’s key, so it wasn’t kept\./);
  // Held to the publisher's key: the signed release is let in, and the unsigned one is not.
  await holds(there, signer);
  const verified = await gets("openai", versionOf(sealed));
  assert.equal(verified.has, true, verified.says);
  const unsigned = await gets("http", versionOf(plain));
  assert.equal(unsigned.has, false, unsigned.says);
  assert.match(unsigned.says, /This isn’t signed, and its namespace requires a signature\./);
  await pictures(there, "pull-refused");
  // Held to no key, it gets what is public.
  await holds(there, undefined);
  const fetched = await gets("http", versionOf(plain));
  assert.equal(fetched.has, true, fetched.says);
  await pictures(there, "pulled");
  step("pull: another home is refused the signed release where it holds the namespace to another key, gets it where it holds it to the publisher's, is refused the unsigned one, and gets that once it holds the namespace to none");

  // end
  await page.goto(`${REG.origin}/account/publishing`);
  await author.keys.attach(page);
  await page.locator("#open").click();
  const held = page.locator("#keys li");
  await held.first().waitFor({ timeout: 60_000 });
  assert.equal(await held.count(), 1);
  await pictures(page, "publishing-key");
  await presses(held.first(), "End");
  await pictures(page, "publishing-end");
  await held.first().locator("button.danger").click();
  await page.locator("#no-keys:not([hidden])").waitFor({ timeout: 60_000 });
  await author.keys.sync();
  await page.goto(`${A.origin}/`);
  await keyOf(app(page), "Settings").waitFor({ timeout: 60_000 });
  await holds(page, undefined);
  await copies("openrouter");
  const late = await publishes("ended");
  assert.equal(late.ended[0], "That wasn’t done", late.ended[1]);
  // The refusal of a key that is no more, and of nothing else that keeps a release from going out.
  assert.match(late.ended[1], /^The registry didn't allow this credential to publish here\. A publishing key is for one namespace and may have been revoked/);
  assert.equal(await released("openrouter", versionOf(late)), 404);
  step(`end: the key is ended at /account/publishing, and the next publication is refused: ${JSON.stringify(late.ended[1])}`);
}

const proxy = await startProxy({ homes, routed });
const browser = await launchBrowser("chromium", proxy);
try {
  await main(browser);
} catch (failed) {
  console.error(redact(failed.stack ?? String(failed), secrets));
  let at = 0;
  for (const page of browser.contexts().flatMap((context) => context.pages())) {
    await page.screenshot({ path: `${PICTURES}/failed-${++at}.png` }).catch(() => {});
    for (const frame of page.frames()) {
      const text = await frame.locator("body").innerText({ timeout: 2_000 }).catch(() => "unread");
      console.error(`  at ${frame.url().replace(/#.*/, "#…")}: ${JSON.stringify(redact(text, secrets).slice(0, 2_500))}`);
    }
  }
  process.exitCode = 1;
} finally {
  await browser.close();
  proxy.close();
}
process.exit();
