// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A Mac, for proof.mjs: the one it runs on, with the person who is signed in
// at it. The homes run in a small Linux beside it (`machine.mjs`), and this
// Mac is told where their names lead and to believe the proof's authority. So
// it belongs on a machine that is thrown away, and begins nowhere else.
//
// The app is asked nothing but by the mouse and the keyboard, and what it shows
// is read as a screen reader reads it (`hand.swift`). The screen is locked by
// the system, and opened by its person's password at the system's own lock.
//
// A Mac signs its person in on the system's browser, whose page no script can
// give a passkey. So that browser is shown a page that hands on what the app
// asks, the account's own page is asked it in a browser that has the passkey,
// and what comes of it goes back the same way.

import { spawn } from "node:child_process";
import { appendFile, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer, request as ask } from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

import { theirs, until } from "../../web/prism/test/browser.mjs";
import { run } from "../slice-proof/stack.mjs";
import { machine } from "./machine.mjs";

const HERE = fileURLToPath(new URL(".", import.meta.url));
const ROOT = join(HERE, "../..");
const APP = "/Applications/CYFR.app";
const CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
/** Whose window it is that asks whether the Mac's person is there. */
const ASKS = /^(coreautha|LocalAuthenticationRemoteService|SecurityAgent):/;
const text = async (done) => (await done).stdout.toString().trim();
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** The password that this machine signs its person in by, from where the system keeps it for that. It is said to nobody. */
async function password() {
  const { stdout } = await run("sudo", ["cat", "/etc/kcpassword"]);
  const key = [0x7d, 0x89, 0x52, 0x23, 0xd2, 0xbc, 0xdd, 0xea, 0xa3, 0xb9, 0x1f];
  const held = stdout.map((byte, nth) => byte ^ key[nth % key.length]);
  return held.subarray(0, held.indexOf(0));
}

/** What the system's browser is shown in place of the account's page. */
const HANDS_ON = `<!doctype html><title>Sign in</title><h1>The account's page is open in another browser</h1><script>
fetch("/proof/asks", { method: "POST", body: location.hash.slice(1) }).then((answer) => answer.text()).then((link) => location.replace(link));
</script>`;

/** Serves the account pages at a port of this machine's, as `accounts`, and gives the system's browser the page above. */
async function served(accounts, scratch, tls, begins, relay) {
  const [behind, port] = [8701, 8700];
  const said = await begins("accounts", "python3", "-I", join(ROOT, "tests/registry-stand-in/standin.py"), "--address", "127.0.0.1", "--port", behind, "--state", join(scratch, "state"), "--ready-file", join(scratch, "ready"),
    "--origin", `https://${accounts}`, "--directory", `https://${accounts}`, "--pages", join(ROOT, "web/account/dist"), "--tls", join(tls, "tls.crt"), join(tls, "tls.key"));
  await until("the account pages", () => readFile(join(scratch, "ready")).then(() => true, () => false)).catch(async () => {
    throw new Error(`the account pages did not begin: ${(await said()).slice(-1000)}`);
  });
  const server = createServer({ cert: await readFile(join(tls, "tls.crt")), key: await readFile(join(tls, "tls.key")) }, async (request, response) => {
    const agent = request.headers["user-agent"] ?? "";
    const isSystems = agent.includes("Safari/") && !agent.includes("Chrome/");
    if (isSystems && request.url.startsWith("/account/device")) return response.writeHead(200, { "content-type": "text/html; charset=utf-8" }).end(HANDS_ON);
    if (request.url === "/proof/asks") {
      let body = "";
      for await (const piece of request) body += piece;
      relay.handed.push(`${body.length} letters by ${agent}`);
      if (body !== "") relay.asks(body);
      return response.writeHead(200, { "content-type": "text/plain" }).end(await relay.link);
    }
    const on = ask({ host: "127.0.0.1", port: behind, servername: accounts, method: request.method, path: request.url, headers: request.headers, rejectUnauthorized: false }, (answer) => {
      response.writeHead(answer.statusCode, answer.rawHeaders);
      answer.pipe(response);
    });
    on.on("error", () => response.destroy());
    return request.pipe(on);
  });
  await new Promise((resolve) => server.listen(port, "127.0.0.1", resolve));
  return { port, close: () => server.close() };
}

/** Begins it all: the homes, the account pages at the name `accounts`, and this Mac as their person has it. */
export async function begin({ accounts, packages, pictures, keeps }) {
  if (!process.env.CI) throw new Error("this proof changes the Mac it runs on: it begins on a machine that is thrown away");
  const scratch = await mkdtemp(join(tmpdir(), "cyfr-mac-"));
  const relay = { handed: [] };
  relay.asked = new Promise((resolve) => (relay.asks = resolve));
  relay.link = new Promise((resolve) => (relay.answers = resolve));
  let pages;
  let homes;
  let desk;
  async function ends(isFailed) {
    await desk?.leaves();
    pages?.close();
    await homes?.remove(isFailed);
    if (!(isFailed && keeps)) await rm(scratch, { recursive: true, force: true });
  }
  try {
    homes = await machine({
      folder: process.env.PROOF_MACHINE,
      homes: [{ host: "home.test", id: "abcdefghijklmnop" }, { host: "work.test", id: "ponmlkjihgfedcba" }],
      directory: accounts,
      accounts: async (tls, begins) => (pages = await served(accounts, scratch, tls, begins, relay)).port,
      keeps,
    });
    await run("sudo", ["security", "add-trusted-cert", "-d", "-r", "trustRoot", "-k", "/Library/Keychains/System.keychain", join(homes.tls, "root.crt")]);
    await run("sudo", ["tee", "-a", "/etc/hosts"], { input: `127.0.0.1 ${homes.names.join(" ")}\n` });
    await run("sudo", ["dscacheutil", "-flushcache"]);
    desk = await seated({ homes, scratch, relay, accounts, packages, pictures });
    const [home, work] = homes.homes;
    return { home, work, desk, ends };
  } catch (why) {
    await ends(true);
    throw why;
  }
}

/** This Mac, and its person's hands. */
async function seated({ homes, scratch, relay, accounts, packages, pictures }) {
  const own = join(scratch, "own");
  await writeFile(own, await password(), { mode: 0o600 });
  const compiled = await run("swiftc", ["-O", "-swift-version", "5", join(HERE, "hand.swift"), "-o", join(scratch, "hand")], { check: false });
  if (compiled.code !== 0) throw new Error(`hand.swift does not compile:\n${compiled.stderr}`);
  const hands = spawn(join(scratch, "hand"), { stdio: ["pipe", "pipe", "inherit"] });
  const answers = createInterface({ input: hands.stdout })[Symbol.asyncIterator]();
  let done = Promise.resolve();
  /** One thing its person does, by hand or with their eyes, which fails with what they never saw. */
  function hand(...does) {
    const comes = done.then(async () => {
      hands.stdin.write(`${JSON.stringify(does)}\n`);
      const { value, done: isGone } = await answers.next();
      if (isGone) throw new Error(`${does[0]}: there is no hand any more`);
      const { never, did } = JSON.parse(value);
      if (never) throw new Error(`${does[0]}: never: ${never}`);
      return did;
    });
    done = comes.catch(() => {});
    return comes;
  }
  const browser = spawn(CHROME, ["--headless=new", "--remote-debugging-port=9222", `--user-data-dir=${join(scratch, "browser")}`, "--no-first-run", "--no-default-browser-check", "about:blank"], { stdio: "ignore" });
  const isRunning = async () => (await run("pgrep", ["-x", "prism"], { check: false })).code === 0;
  const pagesOpen = new Map();
  let pictured = 0;

  const desk = {
    /** Installs the app from its image, over the one that is there. */
    async installs(file) {
      if (!packages.includes(file)) throw new Error(`${file} is not among the packages`);
      const volume = join(scratch, "volume");
      await run("hdiutil", ["attach", "-quiet", "-nobrowse", "-readonly", "-mountpoint", volume, file]);
      await rm(APP, { recursive: true, force: true });
      await run("ditto", [join(volume, "CYFR.app"), APP]);
      await run("hdiutil", ["detach", "-quiet", volume]);
    },
    sees: (what, of = "prism") => hand("sees", of, what),
    presses: (role, called, of = "prism") => hand("presses", of, role, called),
    types: (role, called, words) => hand("types", "prism", role, called, words),
    scrolls: () => hand("scrolls", "prism"),
    shows: () => hand("shows", "prism"),
    /** Keys pressed, wherever they go. */
    keys: (...names) => hand("keys", ...names),
    opens: () => run("open", ["--stdout", join(scratch, "said"), "--stderr", join(scratch, "said"), APP]),
    async closes() {
      await hand("goes", "prism");
      await wait(500);
      await desk.keys("cmd+q");
      await until("the app's end", async () => !(await isRunning()));
    },
    /** Has a browser of theirs go to `address`. */
    browses: (address) => until("the browser", () => fetch(`http://127.0.0.1:9222/json/new?${encodeURIComponent(address)}`, { method: "PUT" }).then(({ ok }) => ok, () => false)),
    /** Says to the system's own question that it is them. */
    async isThere() {
      await until("the system's question", desk.isAsked);
      await wait(1000);
      await desk.picture("is-it-you");
      await hand("types", "a file's text", own);
      await until("the end of the system's question", async () => !(await desk.isAsked()));
    },
    /** Whether the system asks them whether it is them. */
    isAsked: async () => (await hand("screen")).some((window) => ASKS.test(window)),

    // ── its lock ──────────────────────────────────────────────
    /** The system locks the screen, as by the key for it. */
    async locks() {
      await hand("locks");
      await until("the system's lock", () => hand("locked"));
      await wait(1000);
    },
    /** They open it by their password. */
    async unlocks() {
      await hand("types", "a file's text", own);
      await until("the end of the system's lock", async () => !(await hand("locked")));
    },

    // ── from outside ──────────────────────────────────────────
    /** How many connections stand between this Mac and `host`. */
    sockets: async (host) => homes.count(host),
    /** The windows that have come to be on the screen so far, by whose each is and what it is called. */
    windows: () => hand("windows"),
    /** Of each page's process of the app's, what does not hold it. */
    walls: () => hand("unheld"),
    /** The files its person has, by name. */
    files: () => text(run("find", [join(process.env.HOME, "Downloads"), join(process.env.HOME, "Desktop"), "-name", "taken*"], { check: false })),

    async picture(called) {
      await run("screencapture", ["-x", join(pictures, `${String(++pictured).padStart(2, "0")}-${called}.png`)], { check: false });
    },
    /** The browser's page at an address matching `where`, with the passkeys `credentials`. */
    async tab(where, credentials = []) {
      const page = await until("the browser's page", () => theirs("127.0.0.1:9222", where).catch(() => undefined));
      pagesOpen.set(page, where);
      await page.devtools("WebAuthn.enable");
      const options = { protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true };
      const { authenticatorId } = await page.devtools("WebAuthn.addVirtualAuthenticator", { options });
      for (const credential of credentials) await page.devtools("WebAuthn.addCredential", { authenticatorId, credential });
      const passkeys = async () => {
        const { credentials } = await page.devtools("WebAuthn.getCredentials", { authenticatorId });
        await page.devtools("WebAuthn.removeVirtualAuthenticator", { authenticatorId });
        return credentials;
      };
      return { page, passkeys };
    },
    /** The page that the app had the system's browser open, once they said to the system that it may. */
    async signsIn(where, credentials) {
      await desk.presses("button", "Continue", "*");
      await desk.browses(`https://${accounts}/account/device#${await relay.asked}`);
      return desk.tab(where, credentials);
    },
    /** What came of it goes back to the system's browser, which hands it to the app by itself. */
    async comesBack(page, where) {
      await page.waitFor(where, "the way back to the app", () => document.getElementById("return")?.checkVisibility());
      relay.answers(await page.call(where, () => document.getElementById("return").getAttribute("href")));
    },
    /** What the app itself said, for whoever looks into a failure. */
    async log() {
      const said = [`handed on: ${relay.handed.join(", ") || "nothing"}`];
      for (const [page, where] of pagesOpen) said.push(`the browser shows at ${where}: ${await page.call(where, () => `${location.href.split("#").map((part, nth) => (nth ? part.length : part)).join(" ")} ${document.body.innerText}`).catch(String)}`);
      said.push(`the app says: ${await readFile(join(scratch, "said"), "utf8").catch(String)}`);
      said.push((await text(run("log", ["show", "--last", "3m", "--style", "compact", "--predicate", '(process == "prism" AND subsystem == "run.cyfr.app") OR (process == "prism" AND subsystem == "com.apple.WebKit" AND category IN {"Process", "Loading", "ProcessSwapping", "ResourceLoading"} AND NOT (eventMessage CONTAINS "ccessibility"))'], { check: false }))).split("\n").slice(-70).join("\n"));
      said.push(await text(run("sh", ["-c", "ps -axo pid,ppid,etime,comm | grep -E 'WebKit|prism' | grep -v grep; sample prism 1 -mayDie 2>/dev/null | sed -n '/Thread_/,/^$/p' | head -45"], { check: false })));
      return said.join("\n");
    },
    async leaves() {
      hands.stdin.end();
      browser.kill();
      for (const page of pagesOpen.keys()) await page.close().catch(() => {});
      await appendFile(join(pictures, "homes.log"), (await homes.log()).replace(/setup#\w+/g, "setup#…"));
    },
  };
  return desk;
}
