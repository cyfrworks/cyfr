// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a Mac and a Windows have in common, for proof.mjs: the desktop is the
// one that this runs on, with the person who is signed in at it, and the homes
// run in a small Linux beside it (`machine.mjs`). The computer is told where
// their names lead and to believe the proof's authority. So this belongs on a
// machine that is thrown away, and begins nowhere else.
//
// The app is asked nothing but by the mouse and the keyboard, and what it shows
// is read as a screen reader reads it: a small program of the system's own
// kind does both (`hand.swift`, `hand/`).
//
// The app signs its person in on the system's browser, whose page no script can
// give a passkey. So that browser is shown a page that hands on what the app
// asks, the account's own page is asked it in a browser that has the passkey,
// and what comes of it goes back the same way.

import { spawn } from "node:child_process";
import { appendFile, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer, request as ask } from "node:https";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

import { OPEN_MS, theirs, within } from "../../web/prism/test/browser.mjs";
import { GITHUB } from "../slice-proof/stack.mjs";
import { APP } from "./app.mjs";
import { machine } from "./machine.mjs";
import { SAYS } from "./pages.mjs";
import { HAND_MS, byHand, noted, until } from "./waits.mjs";

const ROOT = fileURLToPath(new URL("../..", import.meta.url));
/** Where the browser that has the passkey is asked, on this computer alone. */
const DEVTOOLS = "127.0.0.1:9222";
/** The port of this computer's at which GitHub is stood in for. */
const RELEASES = 8702;

/** What the system's browser is shown in place of the account's page. */
const HANDS_ON = `<!doctype html><title>Sign in</title><h1>The account's page is open in another browser</h1><script>
fetch("/proof/asks", { method: "POST", body: location.pathname + location.hash }).then((answer) => answer.text()).then((link) => location.replace(link));
</script>`;

/** Serves the account pages at a port of this computer's, as `accounts`, and gives the system's browser, whose name for itself `isSystems` knows, the page above. */
async function served({ accounts, scratch, tls, begins, relay, isSystems, python }) {
  const [behind, port] = [8701, 8700];
  const said = await begins("accounts", python, "-I", join(ROOT, "tests/registry-stand-in/standin.py"), "--address", "127.0.0.1", "--port", behind, "--state", join(scratch, "state"), "--ready-file", join(scratch, "ready"),
    "--origin", `https://${accounts}`, "--directory", `https://${accounts}`, "--pages", join(ROOT, "web/account/dist"), "--tls", join(tls, "tls.crt"), join(tls, "tls.key"));
  await until("the account pages", () => readFile(join(scratch, "ready")).then(() => true, () => false)).catch(async () => {
    throw new Error(`the account pages did not begin: ${(await said()).slice(-1000)}`);
  });
  const ca = await readFile(join(tls, "root.crt"));
  const server = createServer({ cert: await readFile(join(tls, "tls.crt")), key: await readFile(join(tls, "tls.key")) }, async (request, response) => {
    const agent = request.headers["user-agent"] ?? "";
    if (isSystems(agent) && /^\/account\/(?:app|sign)$/.test(request.url)) return response.writeHead(200, { "content-type": "text/html; charset=utf-8" }).end(HANDS_ON);
    if (request.url === "/proof/asks") {
      let body = "";
      for await (const piece of request) body += piece;
      relay.handed.push(`${body.length} letters by ${agent}`);
      if (body.includes("#")) relay.asks(body);
      return response.writeHead(200, { "content-type": "text/plain" }).end(await relay.link);
    }
    const on = ask({ host: "127.0.0.1", port: behind, servername: accounts, method: request.method, path: request.url, headers: request.headers, ca }, (answer) => {
      response.writeHead(answer.statusCode, answer.rawHeaders);
      answer.pipe(response);
    });
    on.on("error", () => response.destroy());
    return request.pipe(on);
  });
  await new Promise((resolve) => server.listen(port, "127.0.0.1", resolve));
  return { port, close: () => server.close() };
}

/** Starts the program that is its person's hands: `hand` has it do one thing, by hand or with their eyes, and fails with what they never saw. */
function hands([command, ...args]) {
  const child = spawn(command, args, { stdio: ["pipe", "pipe", "inherit"] });
  const answers = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  let done = Promise.resolve();
  function hand(...does) {
    const comes = done.then(async () => {
      child.stdin.write(`${JSON.stringify(does)}\n`);
      const { value, done: isGone } = await answers.next();
      if (isGone) throw new Error(`${does[0]}: there is no hand any more`);
      const { never, did } = JSON.parse(value);
      if (never) throw new Error(`${does[0]}: never: ${never}`);
      return did;
    });
    done = comes.catch(() => {});
    // It gives up by itself, unless the system never answers it. A Windows that is locked for the first time has taken 42 s.
    return noted(byHand(does), HAND_MS, within(comes, `an end of ${byHand(does)}`, 6 * HAND_MS));
  }
  return { hand, rests: () => child.stdin.end() };
}

/**
 * Begins it all on `system`, whose file this is called from: the homes, the
 * account pages at the name `accounts`, and this computer as their person has
 * it. A system says who its browser calls itself (`isSystems`), how it is told
 * of `names` and has the authority `root` believed (`believes`), where Chrome
 * and Python are, how its hand is made (`makes`), and what its desk does that
 * no other's does so (`desk`), among it how the computer itself asks for an
 * address, which it finds and believes as the app's engine does (`asks`).
 */
export async function begin(system, { accounts, packages, pictures, keeps }) {
  if (!process.env.CI) throw new Error("this proof changes the computer it runs on: it begins on a machine that is thrown away");
  const scratch = await mkdtemp(join(tmpdir(), `${process.env.PROOF_RUN_PREFIX ?? ""}cyfr-desk-`));
  const relay = {
    handed: [],
    /** The page that the app has its person sign on next, with what it asks there, and the link that answers it. */
    begins() {
      relay.asked = new Promise((resolve) => (relay.asks = resolve));
      relay.link = new Promise((resolve) => (relay.answers = resolve));
    },
  };
  relay.begins();
  const pagesOpen = new Map();
  /** What GitHub has, for `releases.mjs`, and what it was asked for. */
  const releases = { folder: join(scratch, "releases") };
  let pages;
  let homes;
  let person;
  let browser;
  async function ends(isFailed) {
    person?.rests();
    browser?.kill();
    for (const page of pagesOpen.keys()) await page.close().catch(() => {});
    if (homes) await appendFile(join(pictures, "homes.log"), (await homes.log()).replace(/setup#\w+/g, "setup#…"));
    pages?.close();
    await homes?.remove(isFailed);
    // Windows lets go of a file a moment after whoever had it open has ended.
    if (!(isFailed && keeps)) await rm(scratch, { recursive: true, force: true, maxRetries: 20, retryDelay: 250 });
  }
  try {
    const { python, isSystems } = system;
    homes = await machine({
      folder: process.env.PROOF_MACHINE,
      homes: [{ host: "home.test", id: "abcdefghijklmnop" }, { host: "work.test", id: "ponmlkjihgfedcba" }],
      directory: accounts,
      async beside(tls, begins) {
        pages = await served({ accounts, scratch, tls, begins, relay, isSystems, python });
        await mkdir(releases.folder);
        releases.asked = await begins("releases", process.execPath, join(ROOT, "tests/prism-app-proof/releases.mjs"), tls, releases.folder, RELEASES);
        await releases.asked.until(/^listening$/m);
        return { [accounts]: pages.port, ...Object.fromEntries(GITHUB.map((name) => [name, RELEASES])) };
      },
      keeps,
    });
    await system.believes(join(homes.tls, "root.crt"), homes.names);
    person = hands(await system.makes(scratch));
    const { hand } = person;
    browser = spawn(system.chrome, ["--headless=new", `--remote-debugging-port=${DEVTOOLS.split(":")[1]}`, `--user-data-dir=${join(scratch, "browser")}`, "--no-first-run", "--no-default-browser-check", "about:blank"], { stdio: "ignore" });
    let pictured = 0;
    /** What was pressed last. */
    let pressed;
    const desk = {
      releases,
      /** Its homes run on processors that are emulated. */
      isEmulated: true,
      /**
       * They look for `what`. A home whose processors are emulated may be too
       * slow for what they asked for last. Then it says so, and they ask for it
       * again. Or it is at it still, and they look once more.
       */
      async sees(what, of = "prism") {
        for (let tries = 1; ; tries++) {
          try {
            return await hand("sees", of, what);
          } catch (why) {
            const isOver = (await hand("shows", of)).includes(SAYS.tooSlow);
            if (tries >= (isOver ? 3 : 2)) throw why;
            console.log(`          the emulated home was too slow to show "${what}", and its person ${isOver ? "asks" : "looks"} again`);
            if (isOver) await hand("presses", ...pressed);
          }
        }
      },
      presses(role, called, of = "prism") {
        pressed = [of, role, called];
        return hand("presses", ...pressed);
      },
      /** Has it pressed by no hand, as a screen reader has it. */
      acts: (role, called) => hand("acts", "prism", role, called),
      types: (role, called, words) => hand("types", "prism", role, called, words),
      /** Answers the card that stands with `label`, once its end has been read. */
      async answers(label) {
        await hand("scrolls", "prism");
        await desk.presses("button", label);
      },
      shows: () => hand("shows", "prism"),
      /** Where what is called so begins, and how wide and how high it is drawn. */
      measures: (role, called) => hand("measures", "prism", role, called),
      /** Puts a file into their own folder, and says where it is. */
      async saves(called, bytes) {
        const file = join(homedir(), called);
        await writeFile(file, bytes);
        return file;
      },
      /** Keys pressed, wherever they go. */
      keys: (...names) => hand("keys", ...names),
      /** Has a browser of theirs go to `address`. */
      browses: (address) => until("the browser", () => fetch(`http://${DEVTOOLS}/json/new?${encodeURIComponent(address)}`, { method: "PUT" }).then(({ ok }) => ok, () => false), OPEN_MS),
      /** How many connections stand between this computer and `host`. */
      sockets: async (host) => homes.count(host),
      /** The windows that have come to be on the screen so far, by whose each is and what it is called. */
      windows: () => hand("windows"),
      /** Whose window is in front, and whose lies where they pressed last. */
      before: () => hand("before"),
      /** Of each page's process of the app's, what does not hold it. */
      walls: () => hand("unheld"),
      picture: (called) => system.pictured(hand, join(pictures, `${String(++pictured).padStart(2, "0")}-${called}.png`)),
      /** The browser's page at an address matching `where`, with the passkeys `credentials`. */
      async tab(where, credentials = []) {
        const page = await until("the browser's page", () => theirs(DEVTOOLS, where).catch(() => undefined), OPEN_MS);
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
      /** A Mac has what it starts in front, whoever had it started. The others say it themselves. */
      starts: () => desk.opens(),
      /** The page that the app had the system's browser open. */
      async signsIn(where, credentials) {
        await system.lets?.(desk);
        await desk.browses(`https://${accounts}${await relay.asked}`);
        return desk.tab(where, credentials);
      },
      /** What came of it goes back to the system's browser, which hands it to the app. */
      async comesBack(page) {
        // The page writes down nowhere what was signed, and has its browser go to the app with it.
        relay.answers(await until("the way back to the app", async () => page.went.find((address) => address.startsWith(`${APP}:`))));
        relay.begins();
        await system.handsOver?.(desk);
      },
      /** What was said on the way, for whoever looks into a failure. */
      async log() {
        const said = [`handed on: ${relay.handed.join(", ") || "nothing"}`];
        for (const [page, where] of pagesOpen) said.push(`the browser shows at ${where}: ${await page.call(where, () => document.body.innerText).catch(String)}`);
        said.push(await system.said(scratch));
        return said.join("\n");
      },
    };
    Object.assign(desk, await system.desk({ desk, hand, scratch, packages }));
    const [home, work] = homes.homes;
    return { home, work, desk, ends };
  } catch (why) {
    await ends(true);
    throw why;
  }
}
