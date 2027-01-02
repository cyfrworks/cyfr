import { spawn, execFile } from "node:child_process"; import { createInterface } from "node:readline"; import { promisify } from "node:util"; import { join } from "node:path";
const run = (c, a) => promisify(execFile)(c, a).then(({ stdout }) => stdout, (why) => `! ${why.code}`); const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const hand = spawn("handout/hand.exe", [], { stdio: ["pipe", "pipe", "inherit"] }); const lines = createInterface({ input: hand.stdout })[Symbol.asyncIterator]();
const does = async (...it) => { hand.stdin.write(`${JSON.stringify(it)}\n`); const { value } = await lines.next(); const { never, did } = JSON.parse(value); if (never) throw new Error(never); return did; };
const say = (...it) => console.log("==", ...it);
const kept = async () => { const all = {}; for (const key of ["HKCU\\Software\\Microsoft\\Narrator", "HKCU\\Software\\Microsoft\\Windows NT\\CurrentVersion\\Accessibility"]) { let at = key; for (const line of (await run("reg", ["query", key, "/s"])).split(/\r?\n/)) { if (/^HKEY/.test(line)) at = line; else if (line.trim()) { const [name, kind, ...v] = line.trim().split(/\s{4}/); all[`${at.slice(18)} :: ${name}`] = v.join(" ").slice(0, 120); } } } return all; };
let was = await kept();
const changes = async (what) => { const is = await kept(); const diff = []; for (const k of new Set([...Object.keys(was), ...Object.keys(is)])) if (was[k] !== is[k]) diff.push(`${k}: ${was[k]} -> ${is[k]}`); say(`${what}: ${diff.length} changed`); for (const d of diff) say("   ", d); was = is; };
const updates = async () => (await does("shows", "ShellHost")).includes("Narrator updates");
const runs = async () => /Narrator\.exe/i.test(await run("tasklist", ["/nh"]));
const on = async () => { await run("cmd", ["/c", "start", "", join(process.env.SystemRoot, "System32", "Narrator.exe")]); };
const watches = async (most) => { const began = performance.now(); let read; while (performance.now() - began < most) { if (!read && (await does("is read"))) { read = performance.now() - began; say(`reads after ${Math.round(read)} ms`); } if (await updates()) { say(`UPDATES came after ${Math.round(performance.now() - began)} ms`); return true; } await wait(300); } say(`no updates in ${most} ms`); return false; };
await run("taskkill", ["/f", "/im", "WWAHost.exe"]);
await run("reg", ["add", "HKCU\\Software\\Microsoft\\Narrator\\NarratorHome", "/v", "AutoStart", "/t", "REG_DWORD", "/d", "0", "/f"]);
for (const one of process.env.PRESET.split(",")) { const [name, value] = one.split("="); await run("reg", ["add", "HKCU\\Software\\Microsoft\\Narrator", "/v", `DiscoverabilityDialog${name}`, "/t", "REG_DWORD", "/d", value, "/f"]); }
await changes("as the proof sets it");
for (let nth = 1; nth <= 2; nth++) {
  await on(); const came = await watches(45_000); await changes(`start ${nth}`);
  if (came) { await does("presses", "ShellHost", "button", "Close"); await wait(1500); await changes("closed"); say("there still:", await updates()); }
  if (process.env.ENDS === "keys") { await does("keys", "win+ctrl+Return"); await wait(3000); } else await run("taskkill", ["/f", "/im", "Narrator.exe"]);
  await wait(1000); say("Narrator runs after its end:", await runs(), "reads:", await does("is read")); await changes("ended");
}
process.exit(0);
