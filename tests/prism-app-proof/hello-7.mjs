// The makers' program before and after the session was locked and opened once.
import { readFile, writeFile } from "node:fs/promises";
import { resolve } from "node:path";
import { run } from "../slice-proof/stack.mjs";
import { ends, hand, picture, ps, signedIn, tried, wait } from "./hello.mjs";
const exe = resolve("deaf-menu.exe");
await hand("keys", "Escape"); for (const it of ["WWAHost.exe", "SystemPropertiesPerformance.exe", "OneDrive.exe"]) await run("taskkill", ["/f", "/im", it], { check: false }); await ps("(New-Object -ComObject Shell.Application).MinimizeAll()", "powershell"); await wait(1500);
const counts = async (when, ...how) => { await run("cmd", ["/c", `start /b /wait "" "${exe}" ${how.join(" ")} > counted.txt`], { check: false }); const said = (await readFile("counted.txt", "utf8")).trim().split(/\r?\n/); console.log(`== ${when} ${how.join(" ")}: ${said.at(-1)}`); };
await counts("warm", "rest");
for (const how of [["twitch"], ["rest"]]) await counts("before", ...how);
await tried("locked and opened", signedIn); await hand("keys", "Escape"); await wait(1500);
for (const how of [["twitch"], ["rest"], ["twitch", "disabled"], ["rest", "disabled"], ["twitch"]]) await counts("after", ...how);
await picture("end"); ends();
