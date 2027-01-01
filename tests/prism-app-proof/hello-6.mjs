import { spawn } from "node:child_process";
import { resolve } from "node:path";
import { createInterface } from "node:readline";
import { run } from "../slice-proof/stack.mjs";
import { ends, hand, picture, ps, signedIn, tried, wait } from "./hello.mjs";
if (process.env.RUNNER_ARCH === "ARM64") await tried("signed in by a password", signedIn); await hand("keys", "Escape");
for (const it of ["SystemPropertiesPerformance.exe", "OneDrive.exe"]) await run("taskkill", ["/f", "/im", it], { check: false }); await ps("(New-Object -ComObject Shell.Application).MinimizeAll()", "powershell");
const child = spawn(resolve("menus.exe"), { stdio: ["ignore", "pipe", "inherit"] }); const all = {}; let heard = 0;
createInterface({ input: child.stdout }).on("line", (line) => { heard++; const [, way, chosen] = line.split(" "); const it = (all[way] ??= { chosen: 0, other: 0, nothing: 0, at: "" }); const how = chosen === "two" ? "chosen" : chosen === "NOTHING" ? "nothing" : "other"; it[how]++; it.at += how === "chosen" ? "." : how === "nothing" ? "X" : "?"; if (how !== "chosen") console.log(`== ${line}`); else if (heard < 15) console.log(`== ${line}`); });
await hand("sees", "menus", "name"); const [x, y, wide, high] = await hand("measures", "menus", "button", "name"); const name = [x + wide / 2, y + high / 2].map((it) => String(Math.round(it)));
await hand("press", ...name); await wait(1200); await picture("the-menu"); const [mx, my, mw, mh] = await hand("measures", "menus", "menu item", "work.test"); const line = [mx + mw / 2, my + mh / 2].map((it) => String(Math.round(it))); await hand("press", ...line); await wait(600);
console.log(`== the name at ${name}, the line at ${line}`);
const until = Date.now() + 240_000; while (Date.now() < until) { await hand("press", ...name); await wait(450); await hand("press", ...line); await wait(350); }
console.log(`== in all ${heard}`); for (const [way, it] of Object.entries(all)) console.log(`== ${way}: ${it.nothing} deaf of ${it.chosen + it.nothing + it.other}, ${it.other} other ${it.at}`);
child.kill(); ends();
