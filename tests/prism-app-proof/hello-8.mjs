// What the makers' program lacks: a click from outside, or a menu from a timer.
import { spawn } from "node:child_process";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { createInterface } from "node:readline";
import { run } from "../slice-proof/stack.mjs";
import { ends, hand, picture, ps, wait } from "./hello.mjs";
await hand("keys", "Escape"); for (const it of ["WWAHost.exe", "SystemPropertiesPerformance.exe", "OneDrive.exe"]) await run("taskkill", ["/f", "/im", it], { check: false }); await ps("(New-Object -ComObject Shell.Application).MinimizeAll()", "powershell"); await wait(1500);
const exe = resolve("deaf-menu.exe");
const counts = (...how) => new Promise((done) => { const its = spawn(exe, how, { stdio: ["ignore", "pipe", "inherit"] }); let said = ""; its.stdout.on("data", (it) => (said += it)); const late = setTimeout(async () => { await picture(`late-${how.join("-")}`); its.kill(); }, 100_000); its.once("exit", () => { clearTimeout(late); const lines = said.trim().split(/\r?\n/); console.log(`== makers' ${how.join(" ")}: ${lines.at(-1)} (${lines.filter((it) => it.includes("NOTHING")).length} of ${lines.length - 2})`); done(); }); });
await counts("rest"); await counts("rest", "outside"); await counts("twitch", "outside"); await counts("twitch"); await counts("twitch", "outside", "disabled"); await run("taskkill", ["/f", "/im", "deaf-menu.exe"], { check: false }); await picture("makers");
const child = spawn(resolve("menus.exe"), { stdio: ["ignore", "pipe", "inherit"] }); const all = {};
createInterface({ input: child.stdout }).on("line", (line) => { const [, way, chosen] = line.split(" "); const it = (all[way] ??= { n: 0, deaf: 0, at: "" }); it.n++; if (chosen === "two") it.at += "."; else { it.deaf++; it.at += "X"; } });
await hand("sees", "menus", "name"); const [x, y, wide, high] = await hand("measures", "menus", "button", "name"); const name = [x + wide / 2, y + high / 2].map((it) => String(Math.round(it)));
await hand("press", ...name); await wait(1200); const [mx, my, mw, mh] = await hand("measures", "menus", "menu item", "work.test"); const line = [mx + mw / 2, my + mh / 2].map((it) => String(Math.round(it))); await hand("press", ...line); await wait(600);
const until = Date.now() + 150_000; while (Date.now() < until) { await hand("press", ...name); await wait(450); await hand("press", ...line); await wait(350); }
for (const [way, it] of Object.entries(all)) console.log(`== first program, ${way}: ${it.deaf} deaf of ${it.n} ${it.at}`);
child.kill(); ends();
