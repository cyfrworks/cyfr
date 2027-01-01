// Trial for the reading of #2125: node who.mjs PART [WHO.EXE]
import { spawn } from "node:child_process";
import { resolve } from "node:path";
import { createInterface } from "node:readline";
import { run } from "../slice-proof/stack.mjs";
import { available, cmd, ends, exe, hand, password, picture, ps, signedIn, tried, wait } from "./hello.mjs";
import { writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
const [part, program = "who.exe"] = process.argv.slice(2);
const PIN = "482915", S = "ApplicationFrameHost", A = "CredentialUIBroker";
const into = async (what) => { const f = join(tmpdir(), "typed"); await writeFile(f, what); const session = await ps("(Get-Process -Id $PID).SessionId"); await run("schtasks", ["/create", "/f", "/tn", "hello", "/sc", "once", "/st", "00:00", "/ru", "SYSTEM", "/rl", "highest", "/tr", `"${exe}" into ${session} "${f}"`]); await run("schtasks", ["/run", "/tn", "hello"]); for (let i = 0; i < 30 && (await hand("locked")); i++) await wait(500); return `locked ${await hand("locked")}`; };
await tried("signed in by a password", signedIn); await hand("keys", "Escape"); for (const it of ["SystemPropertiesPerformance.exe", "OneDrive.exe"]) await run("taskkill", ["/f", "/im", it], { check: false }); await ps("(New-Object -ComObject Shell.Application).MinimizeAll()", "powershell");
await cmd("cmd", "/c", "start", "", "ms-settings:signinoptions"); await hand("sees", S, "Ways to sign in");
await hand("presses", S, "text", "PIN (Windows Hello)"); await hand("presses", S, "button", "Set up"); await hand("types", A, "password text", "Password", password); await hand("presses", A, "button", "OK");
await hand("types", A, "password text", "New PIN", PIN); await hand("types", A, "password text", "Confirm PIN", PIN); await hand("presses", A, "button", "OK"); await hand("sees", S, "Change PIN"); await hand("presses", S, "button", "Close Settings");
console.log(`== a PIN: ${await available()}`);

const begun = Date.now();
function starts(mode, called = mode) {
  const child = spawn(resolve(program), [mode], { stdio: ["pipe", "pipe", "inherit"] }); const lines = []; const waits = new Set();
  createInterface({ input: child.stdout }).on("line", (l) => { const at = l.slice(0, l.indexOf(" ")), said = l.slice(l.indexOf(" ") + 1); lines.push(said); console.log(`   ${at} ${called.padEnd(5)} ${said}`); for (const w of [...waits]) if (w.what.test(said)) { waits.delete(w); w.done(said); } });
  const it = { pid: child.pid, lines, does: (line) => child.stdin.write(`${line}\n`), hears: (what, ms = 8000) => new Promise((done) => { const w = { what, done }; waits.add(w); setTimeout(() => { if (waits.delete(w)) done(null); }, ms); }), kill: () => child.kill() };
  it.asks = (line, what, ms) => { const h = it.hears(what, ms); it.does(line); return h; };
  return it;
}
const press = (x, y) => types.asks(`press ${x} ${y}`, /^pressed at/);
let cyfr, other, look, types;
async function fresh() {
  for (const it of [cyfr, other, look, types]) it?.kill(); await run("taskkill", ["/f", "/im", "CredentialUIBroker.exe"], { check: false }); await wait(700);
  other = starts("other", "OTHER"); await other.hears(/^ready/); cyfr = starts("cyfr", "CYFR"); await cyfr.hears(/^ready/); look = starts("hand", "look"); types = starts("hand", "types"); await wait(600); await press(530, 600);
}
const said = async () => `CYFR ${await cyfr.asks("counts", /^counts/)} | OTHER ${await other.asks("counts", /^counts/)}`;
/** The question is up and ready for its person. */
async function asked() { const came = look.hears(/says it is CYFR/, 9000); look.does("watch 7000"); await wait(50); cyfr.does("ask"); const it = await came; await wait(1200); return it; }
const X = [700, 4];
const totals = {};
const counts = (what, line) => { const t = (totals[what] ??= {}); for (const [, who, all] of line.matchAll(/(CYFR|OTHER) counts \{([^}]*)\}/g)) for (const [, k, n] of all.matchAll(/"([^"]+)": (\d+)/g)) t[k] = (t[k] ?? 0) + Number(n); t.times = (t.times ?? 0) + 1; };
const one = async (what, n, f) => { for (let i = 0; i < n; i++) { console.log(`\n== ${what}, ${i + 1}`); await fresh(); await tried(what, async () => { const line = await f(i); if (line) counts(what, line); return line; }); } };

if (part === "typing") {
  for (const step of [5, 30]) await one(`answered, and typed on every ${step} ms`, 4, async (i) => { if (!(await asked())) return "never asked"; if (!i) await picture("asks"); await types.asks(`types ${PIN} ${Math.round(3600 / step)} ${step}`, /^typed/, 20000); await wait(300); await types.asks("front", /^front/); return said(); });
  for (const step of [5, 30]) await one(`taken back while it is typed every ${step} ms`, 4, async () => { await asked(); types.does(`types - ${Math.round(3000 / step)} ${step}`); await wait(700); cyfr.does("drop"); await types.hears(/^typed/, 20000); await wait(300); await types.asks("front", /^front/); return said(); });
  await one("taken back while figures are typed every 80 ms", 4, async () => { await asked(); types.does("types - 38 80 figures"); await wait(700); cyfr.does("drop"); await types.hears(/^typed/, 20000); await wait(300); await types.asks("front", /^front/); return said(); });
  await one("the other is in front, and it is taken back", 3, async () => { await asked(); await press(60, 600); await said(); types.does(`types - ${X.join(" ")}`); await wait(700); cyfr.does("drop"); await types.hears(/^typed/, 15000); return said(); });
  await one("a full screen is in front, and it is taken back", 3, async (i) => { await asked(); await other.asks("full", /is active/, 1500); await press(900, 120); if (!i) await picture("full"); await said(); types.does(`types - ${X.join(" ")}`); await wait(700); cyfr.does("drop"); await types.hears(/^typed/, 15000); return said(); });
  await one("a full screen goes while it is asked", 2, async () => { await asked(); other.does("full"); await wait(300); await press(900, 120); await said(); types.does(`types - ${X.join(" ")}`); await wait(700); other.does("unfull"); await types.hears(/^typed/, 15000); const line = await said(); cyfr.does("drop"); await wait(900); await types.asks("front", /^front/); return line; });
  await one("CYFR's second window is pressed, and it is taken back", 3, async () => { await asked(); await press(890, 600); await types.asks("front", /^front/); await said(); types.does(`types - ${X.join(" ")}`); await wait(700); cyfr.does("drop"); await types.hears(/^typed/, 15000); return said(); });
  console.log(`\n== in all, of ${X[0]} x each time`); for (const [what, t] of Object.entries(totals)) console.log(`== ${what}: ${JSON.stringify(t)}`);
}
const looks = () => look.asks("look", /^looked/, 9000);
if (part === "figures") for (const late of [450, 560, 700, 900]) await one(`a wrong PIN is typed, and it is taken back ${late} ms after its first figure`, 4, async () => {
  await asked(); await look.hears(/^watched/, 9000); types.does("types - 6 80 figures"); await wait(late); cyfr.does("drop"); await wait(4000); await looks(); await types.asks("front", /^front/); return said();
});
if (part === "two") {
  for (const by of ["hello", "cred"]) await one(`both are up, by ${by}; CYFR's pressed again; taken back`, 3, async (i) => {
    await asked(); await look.hears(/^watched/, 9000); await press(60, 600); other.does(`ask ${by}`); await wait(2500); console.log("-- both"); await looks(); if (!i) await picture(`both-${by}`);
    await types.asks("fronts", /^fronts/, 4000);
    console.log("-- CYFR's was pressed"); await looks(); cyfr.does("drop"); await wait(1500); console.log("-- CYFR's was taken back"); await looks(); if (!i) await picture(`after-${by}`);
  });
}
if (part === "near") for (const gap of [0, 60, 150, 300]) await one(`the other asks ${gap} ms after CYFR, and CYFR takes back at once`, 3, async () => {
  const done = look.hears(/^watched/, 9000); look.does("watch 5000"); await wait(60); cyfr.does("ask"); await cyfr.hears(/^CYFR asks/, 3000); await wait(gap); other.does("ask hello"); await wait(30); cyfr.does("drop"); await done; await looks();
});
if (part === "before") for (const gap of [40, 90, 140, 200, 260]) await one(`the other asks ${gap} ms before CYFR, and CYFR takes back after a second`, 3, async () => {
  const done = look.hears(/^watched/, 9000); look.does("watch 5000"); await wait(60); other.does("ask hello"); await other.hears(/^OTHER asks/, 3000); await wait(gap); cyfr.does("ask"); await wait(1000); cyfr.does("drop"); await done; await looks();
});
if (part === "locked") await one("asked, locked, read, taken back", 2, async (i) => {
  await asked(); await look.hears(/^watched/, 9000); await looks(); await hand("locks"); await wait(2500); console.log(`-- locked ${await hand("locked")}`); await looks(); cyfr.does("drop"); await wait(1500); await looks(); console.log(`-- opened: ${await into(password)}`); await wait(2500); await types.asks("front", /^front/); await looks();
});
if (part === "end") await one("asked, and CYFR ends; then the PIN is typed", 3, async (i) => {
  await asked(); await look.hears(/^watched/, 9000); await looks(); cyfr.kill(); await wait(1200); console.log("-- CYFR has ended"); await looks(); if (!i) await picture("ended"); await types.asks(`types ${PIN} 100 4`, /^typed/, 9000); await wait(1500); await looks(); return `OTHER ${await other.asks("counts", /^counts/)}`;
});
if (part === "again") for (const gap of [20, 200]) await one(`taken back, and the same is asked ${gap} ms after`, 3, async (i) => {
  await asked(); await look.hears(/^watched/, 9000); look.does("watch 5000"); await wait(60); cyfr.does("drop"); await wait(gap); cyfr.does("ask"); await wait(4000); await looks(); if (!i) await picture(`again-${gap}`); const came = cyfr.hears(/came to/, 6000); await types.asks(`types ${PIN} 0 5`, /^typed/, 9000); await came; await wait(500); await looks(); return said();
});
if (part === "quits") await one("asked, and CYFR quits", 4, async () => { await asked(); await look.hears(/^watched/, 9000); await cyfr.asks("quit", /^quits/, 20000); await looks(); await types.asks("front", /^front/); });
const pin = async () => { for (const role of ["link", "button", "text"]) { try { await hand("presses", A, role, "I forgot my PIN"); return role; } catch (w) { console.log(`no ${role}: ${String(w.message).slice(0, 80)}`); } } return "none"; };
if (part === "titles") for (let t = 0; t < 10; t++) await one(`the title ${t}`, 1, async () => { const came = look.hears(/^comes/, 9000); look.does("watch 2600"); await wait(50); cyfr.does(`ask ${t}`); await came; await look.hears(/^watched/, 9000); await looks(); await picture(`title-${t}`); cyfr.does("drop"); await wait(1500); await looks(); });
if (part === "forgot") {
  await one("I forgot my PIN is pressed, then it is taken back", 2, async (i) => { await asked(); await look.hears(/^watched/, 9000); console.log(`-- pressed: ${await pin()}`); await wait(2500); await looks(); await picture("forgot"); cyfr.does("drop"); for (const s of [2000, 15500]) { await wait(s); console.log(`-- ${s} ms on`); await looks(); } await picture("forgot-after"); await types.asks("front", /^front/); console.log("-- asked again"); cyfr.does("ask"); await cyfr.hears(/came to/, 4000); await looks(); await picture("forgot-again"); });
  await one("I forgot my PIN is pressed, then it is taken back, and asked again at once", 1, async () => { await asked(); await look.hears(/^watched/, 9000); await pin(); await wait(2000); cyfr.does("drop"); await wait(300); cyfr.does("ask"); await cyfr.hears(/came to/, 20000); await looks(); await picture("forgot-next"); });
  await one("I forgot my PIN is pressed, and CYFR quits", 1, async () => { await asked(); await look.hears(/^watched/, 9000); await pin(); await wait(2000); await cyfr.asks("quit", /^quits/, 30000); await looks(); await picture("forgot-quits"); });
}
if (part === "tries") await one("a wrong PIN again and again, then it is taken back", 1, async () => { await asked(); await look.hears(/^watched/, 9000); for (let n = 1; n < 8; n++) { await types.asks("types - 6 80 figures", /^typed/, 9000); await wait(2500); console.log(`-- wrong ${n}`); await looks(); await picture(`wrong-${n}`); } cyfr.does("drop"); await wait(2500); console.log("-- taken back"); await looks(); await picture("wrong-after"); await wait(14000); await looks(); await types.asks("front", /^front/); });
if (part === "ends") {
  await one("its window is told to close while it is asked", 2, async () => { await asked(); cyfr.does("sysclose"); await wait(1200); cyfr.does("drop"); await wait(1200); cyfr.does("sysclose"); await wait(500); });
  await one("its window goes while it is asked, then it is taken back", 3, async () => { await asked(); await look.hears(/^watched/, 9000); cyfr.does("goes"); await wait(1000); await looks(); cyfr.does("drop"); await wait(1500); await looks(); await types.asks("front", /^front/); });
  for (const late of [0, 150, 350]) await one(`it is taken back, and its window goes ${late} ms after`, 3, async () => { await asked(); await look.hears(/^watched/, 9000); cyfr.does("drop"); await wait(late); cyfr.does("goes"); await wait(1500); await looks(); await types.asks("front", /^front/); });
  await one("it is answered, and its window goes at once", 3, async () => { await asked(); const came = cyfr.hears(/came to/, 9000); await types.asks(`types ${PIN} 0 5`, /^typed/, 9000); await came; cyfr.does("goes"); await wait(900); await types.asks("front", /^front/); });
}
if (part === "hung") {
  await one("Hello hangs for 26 s as it is taken back", 2, async (i) => {
    await asked(); await look.hears(/^watched/, 9000); look.does("freeze 0 26000"); await wait(60); cyfr.does("drop");
    for (const [s, at] of [[3000, "3 s on"], [14500, "17 s on"]]) { await wait(s); console.log(`-- ${at}`); await types.asks("front", /^front/); await press(530, 600); cyfr.does("sysclose"); await wait(400); }
    await picture("hung"); console.log("-- asked again"); cyfr.does("ask"); await cyfr.hears(/came to/, 3000); await look.hears(/^thawed/, 20000); await wait(2500); console.log("-- thawed"); await looks(); await types.asks("front", /^front/); await picture("hung-after");
  });
  await one("Hello hangs for 26 s, and the next question is asked at once", 1, async () => { await asked(); await look.hears(/^watched/, 9000); look.does("freeze 0 26000"); await wait(60); cyfr.does("drop"); await wait(200); cyfr.does("ask"); await cyfr.hears(/came to/, 22000); await types.asks("front", /^front/); await look.hears(/^thawed/, 20000); await wait(2500); await looks(); });
  await one("Hello hangs for 26 s, and CYFR quits", 1, async () => { await asked(); await look.hears(/^watched/, 9000); look.does("freeze 0 26000"); await wait(60); await cyfr.asks("quit", /^quits/, 30000); await look.hears(/^thawed/, 20000); await wait(2500); await looks(); });
}
if (part === "killed") await one("Hello's process ends while it is asked", 3, async () => { await asked(); await look.hears(/^watched/, 9000); await run("taskkill", ["/f", "/im", "CredentialUIBroker.exe"], { check: false }); await cyfr.hears(/came to/, 6000); await wait(800); await types.asks("front", /^front/); await press(530, 600); await looks(); });
if (part === "sleep") for (const late of [0, 30, 120]) await one(`it is taken back, and ${late} ms after all of it sleeps for 17 s`, 3, async () => { await asked(); await look.hears(/^watched/, 9000); cyfr.does("drop"); if (late) await wait(late); await look.asks(`freeze ${cyfr.pid} 17000`, /^thawed/, 30000); await wait(2500); await looks(); await types.asks("front", /^front/); });
for (const it of [cyfr, other, look, types]) it?.kill(); ends();
