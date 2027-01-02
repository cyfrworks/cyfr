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
    console.log(`-- ${new Date().toISOString().slice(11, 23)} there: ${(await text(run("tasklist", ["/nh"]))).split(/\r?\n/).filter((it) => /onedrive/i.test(it)).join("; ")}`);
    if (process.env.WITHOUT) {
      await rules("HKLM\\SOFTWARE\\Policies\\Microsoft\\Windows\\OneDrive", "DisableFileSyncNGSC");
      for (const its of ["OneDriveSetup.exe", "OneDrive.exe"]) await run("taskkill", ["/f", "/im", its], { check: false });
    }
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
      /** Puts the trial's own program in the place of the installed one. */
      kills: async () => {
        for (const one of ["prism.exe", "msedge.exe"]) await run("taskkill", ["/f", "/t", "/im", one], { check: false });
        await until("the app gone", async () => !(await isRunning()));
        await wait(500);
      },
      async others() {
        const { readFile } = await import("node:fs/promises"); const { tmpdir } = await import("node:os");
        const all = (await readFile(join(tmpdir(), "prism-trace.txt"), "utf8")).split("\n");
        return [...all.filter((it) => it.includes("HOOK: another")), (await text(run("tasklist", ["/nh"]))).split(/\r?\n/).filter((it) => /onedrive/i.test(it)).join("; ")].map((it) => `--    ${it}`).join("\n");
      },
      swaps: () => run("cmd", ["/c", "copy", "/y", process.env.TRACED, app]),
      async trail(lines) {
        const { readFile } = await import("node:fs/promises"); const { tmpdir } = await import("node:os");
        const all = (await readFile(join(tmpdir(), "prism-trace.txt"), "utf8").catch(String)).split("\n");
        const title = (await desk.shows()).split("\n").filter((it) => /^(document web|text: (That press|Your computer|Your browser))/.test(it)).join("\n").replaceAll(" ~ ", "\n");
        return [...all.slice(-lines), "-- the pages", ...title.split("\n")].map((it) => `--    ${it}`).join("\n");
      },
      /** They have Narrator on, go to the key of a card that is called `label` by Tab, and press it by Return. */
      async allowsByNarrator(label) {
        // It begins with a window of its own else, which says what it is.
        await run("reg", ["add", "HKCU\\Software\\Microsoft\\Narrator\\NarratorHome", "/v", "AutoStart", "/t", "REG_DWORD", "/d", 0, "/f"]);
        await run("cmd", ["/c", "start", "", join(process.env.SystemRoot, "System32", "Narrator.exe")], { stdio: "ignore" });
        // It reads, and about ten seconds later comes before them with what is new in it. They have read that, and by then it takes the keys too.
        await until("what Narrator says is new in it", async () => (await hand("shows", "ShellHost")).includes("Narrator updates"), OPEN_MS);
        await hand("presses", "ShellHost", "button", "Close");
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
