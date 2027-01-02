// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Windows, for proof.mjs, beside what it has in common with a Mac
// (`beside.mjs`). The session is locked by Windows, and opened by its person's
// password at Windows' own lock.
//
// The app asks by Windows Hello whether its person is there. They set up a PIN
// for it in Windows' own Settings, as anybody does, and sign by that. A Windows
// Server offers none: nothing is signed for there (there is no `isThere`).

import { randomBytes, randomInt } from "node:crypto";
import { appendFile, readdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { OPEN_MS } from "../../web/prism/test/browser.mjs";
import { SAYS } from "./pages.mjs";
import { until } from "./waits.mjs";
import { run } from "../slice-proof/stack.mjs";
import * as beside from "./beside.mjs";

const HERE = fileURLToPath(new URL(".", import.meta.url));
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const text = async (done) => (await done).stdout.toString().trim();
/** One line of Windows' own shell. */
const shell = (line) => text(run("pwsh", ["-NoProfile", "-NonInteractive", "-Command", line]));
/** Has the rule `name` of `key` hold for this Windows. */
const rules = (key, name) => run("reg", ["add", key, "/v", name, "/t", "REG_DWORD", "/d", 1, "/f"]);

/** How long Narrator takes to begin. */
const NARRATOR_MS = 8_000;

/** Who shows Windows' settings, and who shows its question whether somebody is there. */
const [SETTINGS, ASKS] = ["ApplicationFrameHost", "CredentialUIBroker"];

/** Sets up a PIN in Windows' settings, and answers what its person does by it. */
async function hello({ desk, hand, password }) {
  const pin = String(randomInt(1e6)).padStart(6, "0");
  await run("cmd", ["/c", "start", "", "ms-settings:signinoptions"], { stdio: "ignore" });
  await hand("sees", SETTINGS, "Ways to sign in");
  await hand("presses", SETTINGS, "text", "PIN (Windows Hello)");
  await hand("presses", SETTINGS, "button", "Set up");
  await hand("types", ASKS, "password text", "Password", password);
  await hand("presses", ASKS, "button", "OK");
  await hand("types", ASKS, "password text", "New PIN", pin);
  await hand("types", ASKS, "password text", "Confirm PIN", pin);
  await hand("presses", ASKS, "button", "OK");
  await hand("sees", SETTINGS, "Change PIN");
  await desk.picture("a-pin-is-set-up");
  await hand("presses", SETTINGS, "button", "Close Settings");
  const isAsked = async () => (await hand("shows", ASKS)) !== "";
  return {
    isAsked,
    /** Calls the system's own question off. */
    callsOff: () => hand("presses", ASKS, "button", "Cancel"),
    /** Says to the system's own question that it is them. Windows takes a PIN with its last figure. */
    async isThere() {
      await until("the system's question", isAsked);
      await wait(1000);
      await desk.picture("is-it-you");
      await hand("writes", pin);
      await until("the end of the system's question", async () => !(await isAsked()));
    },
  };
}

const WINDOWS = {
  python: "python",
  chrome: join(process.env.ProgramFiles ?? "", "Google/Chrome/Application/chrome.exe"),
  isSystems: (agent) => agent.includes("Edg/"),
  async believes(root, names) {
    await run("certutil", ["-addstore", "-f", "Root", root]);
    await appendFile(join(process.env.SystemRoot, "System32/drivers/etc/hosts"), `\r\n127.0.0.1 ${names.join(" ")}\r\n`);
    await run("ipconfig", ["/flushdns"]);
  },
  async makes(scratch) {
    const out = join(scratch, "hand");
    const compiled = await run("dotnet", ["build", join(HERE, "hand"), "--configuration", "Release", "--output", out, "--nologo"], { check: false });
    if (compiled.code !== 0) throw new Error(`hand.cs does not compile:\n${compiled.stdout}`);
    return [join(out, "hand.exe")];
  },
  /** While it is locked, the screen is the system's alone, and there is nothing to have a picture of. */
  pictured: async (hand, file) => (await hand("locked")) || hand("picture", file),
  /** The system's browser hands a second link to the app only where its person has pressed in it since. */
  lets: (desk) => desk.presses("heading", "The account's page is open in another browser", "msedge"),
  /** The system's browser asks whether to open the app, and they say yes. */
  handsOver: (desk) => desk.presses("button", "Open", "msedge"),
  said: () => shell("Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = (Get-Date).AddMinutes(-5) } -ErrorAction Ignore | Where-Object Message -Match 'prism|WebView2' | Select-Object -First 5 | Format-List TimeCreated, Message | Out-String").catch(String),

  async desk({ desk, hand, scratch, packages }) {
    // A password they know, and a lock that asks for it at once, as Windows has
    // it on a person's computer: a server first wants three keys pressed that no
    // program can press.
    const own = join(scratch, "own");
    const password = `Ada-${randomBytes(9).toString("hex")}!`;
    await writeFile(own, password);
    await run("net", ["user", process.env.USERNAME, password]);
    await rules("HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Policies\\System", "DisableCAD");
    // They are past the welcome of a computer that is new, which lies over the
    // screen on arm64, and past their browser's.
    await run("taskkill", ["/f", "/im", "WWAHost.exe"], { check: false });
    await rules("HKLM\\SOFTWARE\\Policies\\Microsoft\\Edge", "HideFirstRunExperience");
    // GitHub's own agent asks after Windows' Linux every half a minute, which has
    // a window come up on arm64. What is started in its place is a program of
    // Windows' own that says nothing and ends.
    await run("reg", ["add", "HKLM\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Image File Execution Options\\wsl.exe", "/v", "Debugger", "/t", "REG_SZ", "/d", "systray.exe", "/f"]);
    const session = await shell("(Get-Process -Id $PID).SessionId");
    const program = join(scratch, "hand", "hand.exe");
    const app = join(process.env.LOCALAPPDATA, "CYFR", "prism.exe");
    const isRunning = async () => (await text(run("tasklist", ["/fi", "imagename eq prism.exe", "/nh"]))).includes("prism.exe");
    /** They go to the window of `program` by Alt and Tab, one window further each time: a single Tab goes back and forth between the last two. */
    const goesTo = (program, tabs = 0) => until(`${program} in front`, async () => {
      if ((await desk.before()).front.startsWith(`${program}:`)) return true;
      await desk.keys(`alt${"+Tab".repeat(++tabs)}`);
      await wait(500);
      return false;
    });
    const its = {
      isRunning,
      /** What stands behind the lock can be read there as ever. */
      isReadLocked: true,
      /** Installs the app by its installer, over the one that is there. */
      async installs(file) {
        if (!packages.includes(file)) throw new Error(`${file} is not among the packages`);
        await run(file, ["/S"]);
      },
      // What an authority of the proof's has taken back is said nowhere.
      asks: (address) => run(join(process.env.SystemRoot, "System32", "curl.exe"), ["--silent", "--show-error", "--ssl-no-revoke", address]),
      version: () => shell(`(Get-Item '${app}' -ErrorAction Ignore).VersionInfo.ProductVersion`),
      /** They remove it, since an older one does not go over it. What it keeps for them stays. */
      async removes() {
        await run(join(process.env.LOCALAPPDATA, "CYFR", "uninstall.exe"), ["/S"]);
        // It goes on by a copy of itself, and Windows' own list says when it is through.
        const listed = "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\CYFR";
        const goesOn = async () => /^Un\.exe/im.test(await text(run("tasklist", ["/nh"])));
        await until("the app's removal", async () => (await run("reg", ["query", listed], { check: false })).code !== 0 && !(await goesOn()));
      },
      /** By Windows' own line for what to open: what their press starts comes to the front. */
      async opens() {
        await desk.keys("win+r");
        await hand("sees", "explorer", "Open:");
        await hand("writes", app);
        await desk.keys("Return");
      },
      /** By nobody's press, which Windows gives no front: they go to its window themselves, unless the screen is locked. Whatever starts it hands it what it writes to, and would wait for the app's end. */
      async starts() {
        await run("cmd", ["/c", "start", "", app], { stdio: "ignore" });
        if (await hand("locked")) return;
        await desk.presses("title bar", "CYFR");
        await until("the app in front", async () => (await desk.before()).front.startsWith("prism:"));
      },
      closesWindow: () => desk.presses("button", "Close"),
      goesToApp: () => goesTo("prism"),
      goesToBrowser: () => goesTo("msedge"),
      async newsOver() {
        const say = (...it) => console.log("--", ...it);
        await hand("scrolls", "prism"); await wait(1500); await desk.picture("live");
        for (const way of ["ended", "closed"]) {
          await run("cmd", ["/c", "start", "", join(process.env.SystemRoot, "System32", "Narrator.exe")], { stdio: "ignore" });
          await until("Narrator", () => hand("is read"), OPEN_MS);
          await until("its news", async () => (await hand("shows", "ShellHost")).includes("Narrator updates"), 60_000);
          await wait(1500); say(way, "news over it, in front:", (await desk.before()).front); await desk.picture(`${way}-news-over`);
          const began = performance.now();
          if (way === "ended") await run("taskkill", ["/f", "/im", "Narrator.exe"], { check: false }); else await hand("presses", "ShellHost", "button", "Close");
          let was; for (const at of [500, 2000, 6000]) { while (performance.now() - began < at) { const { front } = await desk.before(); if (front !== was) say(way, Math.round(performance.now() - began), "ms, in front:", (was = front)); await wait(60); } await desk.picture(`${way}-after-${at}`); say(way, "news still there:", (await hand("shows", "ShellHost")).includes("Narrator updates")); }
          await desk.presses("button", "Sign");
          let asked = false; for (let n = 0; n < 40 && !asked; n++) { asked = await desk.isAsked(); await wait(100); }
          say(way, "a press counted:", asked); await desk.picture(`${way}-pressed`);
          if (asked) { await desk.callsOff(); await desk.sees(SAYS.unanswered); await hand("scrolls", "prism"); await wait(1500); }
        }
        throw new Error("as far as this goes");
      },
      /** They have Narrator on, go to the key of a card that is called `label` by Tab, and press it by Return. */
      async allowsByNarrator(label) {
        // It begins with a window of its own else, which says what it is, and some seconds later another comes before them, of what is new in it. They have read both, the second as it is by this number.
        const keeps = (key, name, value) => run("reg", ["add", `HKCU\\Software\\Microsoft\\Narrator${key}`, "/v", name, "/t", "REG_DWORD", "/d", value, "/f"]);
        await keeps("\\NarratorHome", "AutoStart", 0);
        await keeps("", "DiscoverabilityDialogRegistryReset", 10);
        await keeps("", "DiscoverabilityDialogDoneCount", 1);
        await run("cmd", ["/c", "start", "", join(process.env.SystemRoot, "System32", "Narrator.exe")], { stdio: "ignore" });
        await until("Narrator", () => hand("is read"), OPEN_MS);
        // It takes the keys a while after it says that it is there.
        await wait(NARRATOR_MS);
        await goesTo("prism");
        await until(`the keyboard at "${label}"`, async () => {
          if ((await hand("focused")) === label) return true;
          await desk.keys("Tab");
          await wait(500);
          return false;
        });
        await wait(1000);
        await desk.picture("narrator-at-it");
        await desk.keys("Return");
        await until("the end of what asked", async () => !(await desk.shows()).split("\n").includes(`button: ${label}`));
        // By its own keys, as they turn it off: where its program is ended instead, it counts as on, and Windows starts it again as the computer is unlocked.
        await desk.keys("win+ctrl+Return");
        await until("Narrator's end", async () => !(await hand("is read")));
      },
      /** They put its window away, and close it in the taskbar. */
      async quitsFromAway() {
        await desk.presses("button", "Minimize");
        await wait(1000);
        await hand("closes", "prism");
      },
      async ticks(entry) {
        await desk.presses("menu", "CYFR");
        await desk.presses("menu item", entry);
      },
      /** By its window's own button. An app that was opened under the lock takes their first press as what brings it to them, and they press again. */
      async closes() {
        for (let presses = 1; ; presses++) {
          await desk.presses("button", "Close");
          try {
            return await until("the app's end", async () => !(await isRunning()), 5000);
          } catch (why) {
            if (presses === 2) throw why;
          }
        }
      },
      /** They type where the file is, by its name. */
      async picks(file) {
        await desk.types("entry", "File name:", file);
        await desk.picture("a-file-is-picked");
        await desk.keys("Return");
      },
      /** They open the list of licences from the app's menu, in what their Windows opens a text with, and close that. */
      async opensLicences() {
        await desk.presses("menu", "CYFR");
        await desk.presses("menu item", "Licences");
        await desk.sees("licences.txt", "notepad");
        await desk.picture("licences");
        await run("taskkill", ["/f", "/im", "notepad.exe"]);
      },
      /** Windows locks the session, as by the key for it. */
      async locks() {
        await hand("locks");
        await until("the system's lock", () => hand("locked"));
        await wait(2000);
      },
      /** They open it by their password, which the lock's own desktop takes from the system alone. */
      async unlocks() {
        await run("schtasks", ["/create", "/f", "/tn", "cyfr-proof", "/sc", "once", "/st", "00:00", "/ru", "SYSTEM", "/rl", "highest", "/tr", `"${program}" into ${session} "${own}"`]);
        await run("schtasks", ["/run", "/tn", "cyfr-proof"]);
        await until("the end of the system's lock", async () => !(await hand("locked")), 40_000);
      },
      /** The files its person has, by name. */
      files: async () => (await readdir(join(process.env.USERPROFILE, "Downloads")).catch(() => [])).filter((name) => name.startsWith("taken")).join("\n"),
    };
    // What Windows keeps for them, the app's key among it, opens by the password
    // that they came in with. The one that was set for them counts from the next
    // time they do.
    await its.locks();
    await its.unlocks();
    // Nothing of Windows' own stays open over the desktop or comes up there, such
    // as its menu, what it says on arm64 of its paging file, and the first
    // greeting of its OneDrive, nor the window that GitHub's agent writes to.
    await hand("keys", "Escape");
    await run("taskkill", ["/f", "/im", "SystemPropertiesPerformance.exe"], { check: false });
    await run("taskkill", ["/f", "/im", "OneDrive.exe"], { check: false });
    await run("powershell", ["-NoProfile", "-NonInteractive", "-Command", "(New-Object -ComObject Shell.Application).MinimizeAll()"]);
    const kind = await shell("(Get-ItemProperty 'HKLM:\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion').InstallationType");
    return Object.assign(its, kind === "Server" ? {} : await hello({ desk, hand, password }));
  },
};

export const begin = (of) => beside.begin(WINDOWS, of);
