// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// What every browser of the harness's matrix finds at the homes of one
// `cyfr-hostd` (run-v2.sh, whose header says what each check is):
//
//   node smoke.mjs HOMES.json ACCOUNTS.json NAME OUT KEEPS_TO_TLS
//
// HOMES.json is the harness's, whose routed names are no home's. NAME is an
// account of ACCOUNTS.json (tests/lib/accounts.mjs), whose person set up every
// home. A browser signs them in itself, from a page of the home's own origin,
// so that the cookie it has is the one the home's answer set; the passkey's
// signature alone is made here, as their account's page has it made.
// KEEPS_TO_TLS is the one Strict-Transport-Security a home's answer has.

import { randomBytes } from "node:crypto";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import {
  BROWSERS, HARNESS, SESSION_COOKIE, crossedCookies, framedRequest, launchBrowser, readHomes, roundTripFragment, secureContext, startProxy,
} from "../browser/lib.mjs";
import { accountsIn } from "../lib/accounts.mjs";
import { passkeySigns } from "../lib/home.mjs";

const [homesFile, accountsFile, name, outDir, keepsToTls] = process.argv.slice(2);
const { homes, unsigned, routed: strangers } = readHomes(homesFile);
const [alpha, beta] = homes;
const pairs = [[alpha, beta], [beta, alpha]];
const accounts = accountsIn(accountsFile);
if (!Object.hasOwn(accounts, name)) {
  console.error(`FAIL: ${accountsFile} has no account ${name}`);
  process.exit(1);
}
const person = accounts[name];
mkdirSync(outDir, { recursive: true });

// A browser's refusal of a certificate, as each names it.
const CERTIFICATE_REFUSED = /ERR_CERT_|SEC_ERROR_|SSL_ERROR_|TLS certificate/;
const rows = [];

// An error's first line, without the fragment a navigation carried.
const firstLine = (error) => error.message.split("\n")[0].replace(/#[\w-]{32,}/g, "#…").slice(0, 400);

// One check in a context of its own, so a check leaves the next nothing:
// `body(page)` answers [held, detail].
async function attempt(browser, check, subject, body) {
  let held = false;
  let detail;
  const context = await browser.newContext();
  try {
    [held, detail] = await body(await context.newPage());
  } catch (error) {
    detail = { error: firstLine(error) };
  } finally {
    await context.close();
  }
  const engine = browser.browserType().name();
  rows.push({ browser: engine, check, subject, held: !!held, detail });
  console.log(`${held ? "held  " : "FAILED"} ${engine} ${check} ${subject}: ${JSON.stringify(detail)}`);
}

/** Posts `value` from the page, to its own home: the status, and the JSON that came back. */
const posts = (page, path, value) =>
  page.evaluate(async ([to, body]) => {
    const headers = { "content-type": "application/json", "idempotency-key": crypto.randomUUID() };
    const answer = await fetch(to, { method: "POST", headers, body: JSON.stringify(body) });
    return { status: answer.status, read: await answer.json().catch(() => null) };
  }, [path, value]);

const atHome = (page, site) => page.goto(`${site.origin}${HARNESS}/page`);
/** The status of a call of the page's person at its home. */
const calls = async (page) => (await posts(page, "/api/v2/call/athanor.get", {})).status;

/** What the person's passkey says to `site`, whose page `page` is then on. */
async function signs(page, site) {
  await atHome(page, site);
  const { status, read } = await posts(page, "/auth/sign-in", {});
  if (status !== 200) throw new Error(`${site.host} asked for no signature: ${status}`);
  return { signed: passkeySigns(person, read.request) };
}

/** Has the page's browser signed in at `site`. */
async function enters(page, site) {
  const { status } = await posts(page, "/auth/sign-in", await signs(page, site));
  if (status !== 200) throw new Error(`${site.host} did not let its person in: ${status}`);
}

/** The session cookie that `context` has for `site`, whole. */
const sessionOf = async (context, site) => (await context.cookies(site.origin)).find((it) => it.name === SESSION_COOKIE.name);

/** Every Strict-Transport-Security that an answer has. */
const toldOfTls = (response) => response.headerValues("strict-transport-security");

async function home(page, proxy, site) {
  const url = `${site.origin}/`;
  const response = await page.goto(url);
  const facts = await secureContext(page);
  const seen = proxy.seen.findLast((r) => r.url === url && r.fetch?.dest === "document");
  const framedByNothing = (seen?.answered?.policy ?? "").includes("frame-ancestors 'none'");
  const told = await toldOfTls(response);
  return [
    response.status() === 200 && facts.protocol === "https:" && facts.secure && facts.subtle && facts.digest && framedByNothing &&
      told.length === 1 && told[0] === keepsToTls,
    { status: response.status(), ...facts, framed_by_nothing: framedByNothing, strict_transport_security: told },
  ];
}

async function refused(page, site) {
  try {
    await page.goto(`${site.origin}/`, { timeout: 20_000 });
    return [false, { loaded: page.url() }];
  } catch (error) {
    return [CERTIFICATE_REFUSED.test(firstLine(error)), { refused: firstLine(error) }];
  }
}

async function unknown(page, site) {
  const response = await page.goto(`${site.origin}/`);
  const cookies = (await page.context().cookies()).length;
  const told = await toldOfTls(response);
  return [response.status() === 421 && cookies === 0 && told.length === 0, { status: response.status(), cookies, strict_transport_security: told }];
}

async function passkey(page, site, other) {
  await atHome(page, site);
  const before = await calls(page);
  // What was signed for the other home is nothing here.
  const foreign = await signs(page, other);
  await atHome(page, site);
  const { status: refusedAs } = await posts(page, "/auth/sign-in", foreign);
  const none = (await sessionOf(page.context(), site)) === undefined;
  await enters(page, site);
  const after = await calls(page);
  return [
    before === 401 && refusedAs >= 400 && refusedAs < 500 && none && after === 200,
    { before, signed_for_the_other: refusedAs, cookie_by_that: !none, after },
  ];
}

async function cookies(page, proxy) {
  const context = page.context();
  const mark = proxy.seen.length;
  const scripted = [];
  const own = [];
  for (const site of homes) {
    // The home's answer sets its session cookie; its script sets one for
    // itself and asks for one for the whole of `.test`.
    await enters(page, site);
    const value = randomBytes(12).toString("hex");
    const mine = `harness_${site.name}`;
    const readable = await page.evaluate(([n, v]) => {
      const before = document.cookie;
      document.cookie = `${n}=${v}; Secure; SameSite=None; Path=/`;
      document.cookie = `${n}_wide=${v}; Domain=test; Secure; SameSite=None; Path=/`;
      return before;
    }, [mine, value]);
    scripted.push({ host: site.host, name: mine, value }, { host: site.host, name: `${mine}_wide`, value });
    const { domain, path, secure, httpOnly, sameSite } = await sessionOf(context, site);
    own.push({ host: site.host, domain, path, secure, httpOnly, sameSite, read_by_a_script: readable !== "", call: await calls(page) });
  }
  for (const [from, to] of pairs) {
    // From the one home's page: a request of the other, and a navigation to it.
    await atHome(page, from);
    await page.evaluate(async (url) => {
      try {
        await fetch(url, { mode: "no-cors", credentials: "include" });
      } catch {
        // Refused or not, what reached the network is the proxy's account.
      }
    }, `${to.origin}${HARNESS}/page?from=${from.name}`);
    await page.evaluate((url) => setTimeout(() => location.assign(url), 0), `${to.origin}/`);
    await page.waitForURL(`${to.origin}/`, { timeout: 30_000 });
  }
  const crossed = crossedCookies(proxy.seen.slice(mark), scripted);
  const wide = (await context.cookies()).filter((c) => c.domain.replace(/^\./, "") === "test").map((c) => c.name);
  // One that is taken to the other home all the same, which no browser does.
  const taken = [];
  for (const [from, to] of pairs) {
    const stolen = await context.browser().newContext();
    const { value } = await sessionOf(context, from);
    await stolen.addCookies([{ ...SESSION_COOKIE, value, url: to.origin, httpOnly: true, secure: true }]);
    const there = await stolen.newPage();
    await atHome(there, to);
    const carried = proxy.seen.length;
    const status = await calls(there);
    const went = proxy.seen.slice(carried).some((r) => r.host === to.host && (r.cookies ?? []).some(([, it]) => it === value));
    await stolen.close();
    taken.push({ from: from.host, to: to.host, went, status });
  }
  return [
    crossed.length === 0 && wide.length === 0 && taken.every((it) => it.went && it.status === 401) &&
      own.every((it) => it.domain === it.host && it.path === "/" && it.secure && it.httpOnly && it.sameSite === SESSION_COOKIE.sameSite && !it.read_by_a_script && it.call === 200),
    { crossed, stored_for_all_of_test: wide, sessions: own, taken_to_the_other: taken },
  ];
}

async function framed(page, proxy, parent, target) {
  const seen = await framedRequest(page, proxy, parent, target, "/", { timeoutMs: 15_000 });
  return [seen.dest === "iframe" && seen.status === 403 && seen.sets.length === 0, seen];
}

async function fragment(page, proxy, from, to) {
  const trip = await roundTripFragment(page, proxy, from, to);
  return [trip.intact && !trip.leaked && trip.hops.length === 3, trip];
}

let proxy;
try {
  proxy = await startProxy({ homes, unsigned, routed: strangers });
} catch (error) {
  console.error(`FAIL: ${firstLine(error)}`);
  process.exit(1);
}
const versions = {};
for (const engine of BROWSERS) {
  const browser = await launchBrowser(engine, proxy);
  versions[engine] = browser.version();
  console.log(`== ${engine} ${versions[engine]}`);
  try {
    const run = (check, subject, body) => attempt(browser, check, subject, body);
    for (const site of homes) await run("home", site.host, (page) => home(page, proxy, site));
    for (const site of unsigned) await run("unsigned", site.host, (page) => refused(page, site));
    for (const site of strangers) await run("unknown", site.host, (page) => unknown(page, site));
    for (const [site, other] of pairs) await run("passkey", site.host, (page) => passkey(page, site, other));
    await run("cookies", "both homes", (page) => cookies(page, proxy));
    for (const [parent, target] of [...pairs, [alpha, alpha], [beta, beta]]) {
      await run("framed", `${target.host} in ${parent.host}`, (page) => framed(page, proxy, parent, target));
    }
    for (const [from, to] of pairs) await run("fragment", `${from.host} to ${to.host} and back`, (page) => fragment(page, proxy, from, to));
  } finally {
    await browser.close();
  }
}
proxy.close();

const failed = rows.filter((r) => !r.held);
writeFileSync(join(outDir, "multi-home-smoke.json"), JSON.stringify({ versions, homes, unsigned, unknown: strangers, rows, refusals: proxy.refusals }, null, 2));
const subjects = [...new Set(rows.map((r) => `${r.check}|${r.subject}`))];
const cell = (engine, key) => (rows.find((r) => r.browser === engine && `${r.check}|${r.subject}` === key).held ? "held" : "FAILED");
const table = [
  `| check | subject | ${BROWSERS.map((it) => `${it} ${versions[it]}`).join(" | ")} |`,
  `|---|---|${BROWSERS.map(() => "---|").join("")}`,
  ...subjects.map((key) => `| ${key.split("|").join(" | ")} | ${BROWSERS.map((it) => cell(it, key)).join(" | ")} |`),
];
writeFileSync(join(outDir, "multi-home-smoke.md"), table.join("\n") + "\n");
console.log(table.join("\n"));
if (failed.length) {
  console.error(`FAIL: ${failed.length} check(s) did not hold`);
  for (const r of failed) console.error(`  ${r.browser} ${r.check} ${r.subject}: ${JSON.stringify(r.detail)}`);
}
process.exit(failed.length ? 1 : 0);
