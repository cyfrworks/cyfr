import { spawn } from "node:child_process";
import { writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { run } from "../slice-proof/stack.mjs";
import { available, cmd, ends, exe, hand, password, picture, ps, signedIn, tried, wait } from "./hello.mjs";
const into = async (what) => { const f = join(tmpdir(), "typed"); await writeFile(f, what); const session = await ps("(Get-Process -Id $PID).SessionId"); await run("schtasks", ["/create", "/f", "/tn", "hello", "/sc", "once", "/st", "00:00", "/ru", "SYSTEM", "/rl", "highest", "/tr", `"${exe}" into ${session} "${f}"`]); await run("schtasks", ["/run", "/tn", "hello"]); for (let i = 0; i < 24 && (await hand("locked")); i++) await wait(500); return `locked ${await hand("locked")}`; };
const PIN = "482915", S = "ApplicationFrameHost", A = "CredentialUIBroker", over = resolve("over.exe");
await tried("signed in by a password", signedIn); await hand("keys", "Escape"); await run("taskkill", ["/f", "/im", "SystemPropertiesPerformance.exe"], { check: false }); await ps("(New-Object -ComObject Shell.Application).MinimizeAll()", "powershell");
await cmd("cmd", "/c", "start", "", "ms-settings:signinoptions"); await hand("sees", S, "Ways to sign in");
await hand("presses", S, "text", "PIN (Windows Hello)"); await hand("presses", S, "button", "Set up"); await hand("types", A, "password text", "Password", password); await hand("presses", A, "button", "OK");
await hand("types", A, "password text", "New PIN", PIN); await hand("types", A, "password text", "Confirm PIN", PIN); await hand("presses", A, "button", "OK"); await hand("sees", S, "Change PIN"); await hand("presses", S, "button", "Close Settings");
console.log(`== a PIN: ${await available()}`);
await run("cmd", ["/c", "start", "", "msedge", "--no-first-run", "about:blank"], { stdio: "ignore" }); await wait(6000); await picture("edge");
for (const [kind, by] of [["owned-helper-rooted-letgo", "pin"], ["owned-helper-rooted-letgo-closed", "wait"], ["owned-helper-rooted-letgo", "cancel"], ["owned-helper-rooted-letgo-closed", "wait"], ["alone-helper-rooted-letgo", "pin"]]) {
  const child = spawn(over, [kind], { stdio: ["ignore", "pipe", "inherit"] }); let said = ""; child.stdout.on("data", (it) => (said += it)); const ended = new Promise((r) => child.once("exit", r));
  await wait(1500);
  await tried(`${kind} by ${by}`, async () => {
    await hand("presses", "over", "button", "Sign here"); if (by === "early") { await wait(4500); await picture(kind); return hand("before"); } let i = 0; for (; i < 50 && !(await hand("shows", A)); i++) await wait(200); if (i === 50) { await picture(`${kind}-never-asks`); return { never: await hand("before"), shows: await hand("shows", "over") }; } await wait(2500); await picture(`${kind}-asks`);
    if (by === "early") return hand("before");
    if (by === "wait" || by === "lock") {
      if (by === "lock") await hand("locks");
      for (let n = 0; n < 4; n++) { await wait(2000); console.log(`== ${kind} ${by}, ${n * 2 + 2} s on: locked ${await hand("locked")}, Hello shows ${JSON.stringify((await hand("shows", A).catch(String)).slice(0, 60))}`); }
      if (by === "lock") { console.log(`== opened by the password: ${await into(password)}`); if (await hand("locked")) console.log(`== opened by the PIN: ${await into(PIN)}`); await wait(2500); }
      await picture(`${kind}-${by}-after`); console.log(`== after: Hello shows ${JSON.stringify((await hand("shows", A).catch(String)).slice(0, 60))}`); return hand("before");
    }
    if (by === "aside") { await hand("presses", "over", "button", "Sign here"); await wait(1500); await picture(`${kind}-pressed-aside`); console.log(`== after a press beside it: ${JSON.stringify(await hand("before"))}`); await hand("presses", A, "password text", "PIN"); await wait(500); console.log(`== and one on it: ${JSON.stringify(await hand("before"))}`); await hand("writes", PIN); } else if (by === "pin") await hand("writes", PIN); else await hand("presses", A, "button", "Cancel");
    await wait(3000); await picture(`${kind}-after-${by}`); return hand("before");
  });
  child.kill(); await ended; await run("taskkill", ["/f", "/im", "CredentialUIBroker.exe"], { check: false }); await wait(800); console.log(said);
}
ends();
