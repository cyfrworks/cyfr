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
for (let n = 0; n < 2; n++) for (const how of [["timer"], ["event"], ["timer", "disabled"]]) await counts(...how); await run("taskkill", ["/f", "/im", "deaf-menu.exe"], { check: false }); await picture("makers"); ends();
