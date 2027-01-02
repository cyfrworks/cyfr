// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A Mac, for proof.mjs, beside what it has in common with a Windows
// (`beside.mjs`). The screen is locked by the system, and opened by its
// person's password at the system's own lock.

import { readFile, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { APP as NAME } from "./app.mjs";
import { until } from "./waits.mjs";
import { run } from "../slice-proof/stack.mjs";
import * as beside from "./beside.mjs";

const HERE = fileURLToPath(new URL(".", import.meta.url));
const APP = "/Applications/CYFR.app";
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

const MAC = {
  python: "python3",
  chrome: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  isSystems: (agent) => agent.includes("Safari/") && !agent.includes("Chrome/"),
  async believes(root, names) {
    await run("sudo", ["security", "add-trusted-cert", "-d", "-r", "trustRoot", "-k", "/Library/Keychains/System.keychain", root]);
    await run("sudo", ["tee", "-a", "/etc/hosts"], { input: `127.0.0.1 ${names.join(" ")}\n` });
    await run("sudo", ["dscacheutil", "-flushcache"]);
  },
  async makes(scratch) {
    const hand = join(scratch, "hand");
    const compiled = await run("swiftc", ["-O", "-swift-version", "5", join(HERE, "hand.swift"), "-o", hand], { check: false });
    if (compiled.code !== 0) throw new Error(`hand.swift does not compile:\n${compiled.stderr}`);
    return [hand];
  },
  pictured: (_, file) => run("screencapture", ["-x", file], { check: false }),
  /** The system asks whether the app may have a page opened to sign in at, and they say yes. */
  lets: (desk) => desk.presses("button", "Continue", "*"),
  said: async (scratch) => `the app says: ${await readFile(join(scratch, "said"), "utf8").catch(String)}\n${await text(run("log", ["show", "--last", "4m", "--style", "compact", "--predicate", `process == "prism" AND subsystem == "${NAME}"`], { check: false }))}`,

  async desk({ desk, hand, scratch, packages }) {
    const own = join(scratch, "own");
    await writeFile(own, await password(), { mode: 0o600 });
    const isRunning = async () => (await run("pgrep", ["-x", "prism"], { check: false })).code === 0;
    return {
      isRunning,
      /** Installs the app from its image, over the one that is there. */
      async installs(file) {
        if (!packages.includes(file)) throw new Error(`${file} is not among the packages`);
        const volume = join(scratch, "volume");
        await run("hdiutil", ["attach", "-nobrowse", "-readonly", "-mountpoint", volume, file]);
        await rm(APP, { recursive: true, force: true });
        await run("ditto", [join(volume, "CYFR.app"), APP]);
        await run("hdiutil", ["detach", "-quiet", volume]);
      },
      asks: (address) => run("nscurl", [address]),
      version: () => text(run("defaults", ["read", `${APP}/Contents/Info`, "CFBundleShortVersionString"], { check: false })),
      opens: () => run("open", ["--stdout", join(scratch, "said"), "--stderr", join(scratch, "said"), APP]),
      /** By its window's own button, which leaves the app in the Dock where its person wants that. */
      async closesWindow() {
        await hand("goes", "prism");
        await wait(500);
        await hand("closes", "prism");
      },
      /** They put its window into the Dock, and quit it there. */
      async quitsFromAway() {
        await hand("goes", "prism");
        await wait(500);
        await hand("puts away", "prism");
        await wait(1500);
        await hand("quits", "prism");
      },
      /** They go to a program that runs, as by its picture in the Dock. */
      goesToApp: () => run("open", [APP]),
      async goesToBrowser() {
        await run("open", ["-a", "Safari"]);
        await until("their browser in front", async () => (await desk.before()).front.startsWith("Safari:"));
      },
      ticks: (entry) => hand("chooses", "CYFR", entry),
      async closes() {
        await hand("goes", "prism");
        await wait(500);
        await desk.keys("cmd+q");
        await until("the app's end", async () => !(await isRunning()));
      },
      /** They type where the file is, which the window for files takes once it is asked for a place, and take what it then has. */
      async picks(file) {
        await desk.sees("Cancel");
        await desk.keys("cmd+shift+g");
        await wait(1000);
        await hand("writes", file);
        await wait(500);
        await desk.keys("Return");
        await wait(1000);
        await desk.picture("a-file-is-picked");
        await desk.keys("Return");
      },
      /** Says to the system's own question that it is them. */
      async isThere() {
        await until("the system's question", desk.isAsked);
        await wait(1000);
        await desk.picture("is-it-you");
        await hand("types", "a file's text", own);
        await until("the end of the system's question", async () => !(await desk.isAsked()));
      },
      /** Calls the system's own question off. */
      async callsOff() {
        await until("the system's question", desk.isAsked);
        await wait(1000);
        await desk.keys("Escape");
        await until("the end of the system's question", async () => !(await desk.isAsked()));
      },
      /** Whether the system asks them whether it is them. */
      isAsked: async () => (await hand("screen")).some((window) => ASKS.test(window)),
      /** They open the list of licences from the app's menu, in what their Mac opens a text with, and close that. */
      async opensLicences() {
        await hand("goes", "prism");
        await hand("chooses", "CYFR", "Licences");
        await desk.sees("licences", "TextEdit");
        await desk.picture("licences");
        await run("pkill", ["-x", "TextEdit"]);
        // Once it is gone the app is not always in front again, and a press of this hand does not always bring it there.
        await hand("goes", "prism");
      },
      /** The system locks the screen, as by the key for it. */
      async locks() {
        await hand("locks");
        await until("the system's lock", () => hand("locked"));
        await wait(1000);
      },
      /** They open it by their password, and type it once more where the lock did not take every key of it: what it refused is typed over there. */
      async unlocks() {
        for (let tries = 1; await hand("locked"); tries++) {
          await hand("types", "a file's text", own);
          try {
            await until("the end of the system's lock", async () => !(await hand("locked")));
          } catch (why) {
            if (tries === 2) throw why;
          }
        }
      },
      /** The files its person has, by name. */
      files: () => text(run("find", [join(process.env.HOME, "Downloads"), join(process.env.HOME, "Desktop"), "-name", "taken*"], { check: false })),
    };
  },
};

export const begin = (of) => beside.begin(MAC, of);
