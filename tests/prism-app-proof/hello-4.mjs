import { spawn } from "node:child_process";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { run } from "../slice-proof/stack.mjs";
import { AVAILABLE, available, cmd, ends, exe, hand, password, picture, ps, signedIn, tried, wait } from "./hello.mjs";
const PIN = "482915", S = "ApplicationFrameHost", A = "CredentialUIBroker";
await tried("signed in by a password", signedIn); await hand("keys", "Escape"); await ps("(New-Object -ComObject Shell.Application).MinimizeAll()", "powershell");
await cmd("cmd", "/c", "start", "", "ms-settings:signinoptions"); await hand("sees", S, "Ways to sign in");
await hand("presses", S, "text", "PIN (Windows Hello)"); await hand("presses", S, "button", "Set up"); await hand("types", A, "password text", "Password", password); await hand("presses", A, "button", "OK");
await hand("types", A, "password text", "New PIN", PIN); await hand("types", A, "password text", "Confirm PIN", PIN); await hand("presses", A, "button", "OK"); await hand("sees", S, "Change PIN"); await hand("presses", S, "button", "Close Settings");
console.log(`== a PIN: ${await available()}`);
const ASK = AVAILABLE.replace("CheckAvailabilityAsync()", "RequestVerificationAsync('CYFR wants to sign: Add “Kept” at home.test?')").replace("UserConsentVerifierAvailability", "UserConsentVerificationResult").replace("Wait(8000)", "Wait(90000)");
const asks = () => ps(ASK, "powershell");
const shown = async (when) => { await picture(when); console.log(`== ${when}: ${(await hand("shows", A).catch(String)).split("\n").join(" ; ")} || ${JSON.stringify(await hand("before").catch(String))}`); };
{ const came = asks(); await wait(7000); await shown("asks"); await hand("writes", PIN); await wait(1500); await shown("answered"); console.log(`== by the PIN: ${await came}`); }
{ const came = asks(); await wait(7000); await hand("writes", "111111"); await wait(2500); await shown("a wrong one"); await hand("presses", A, "button", "Cancel").catch((w) => console.log(w.message)); console.log(`== called off: ${await came}`); }
const into = async (what) => { const f = join(tmpdir(), "typed"); await writeFile(f, what); const session = await ps("(Get-Process -Id $PID).SessionId"); await run("schtasks", ["/create", "/f", "/tn", "hello", "/sc", "once", "/st", "00:00", "/ru", "SYSTEM", "/rl", "highest", "/tr", `"${exe}" into ${session} "${f}"`]); await run("schtasks", ["/run", "/tn", "hello"]); for (let i = 0; i < 40 && (await hand("locked")); i++) await wait(500); return `locked ${await hand("locked")}`; };
{ const came = asks(); let result; came.then((it) => (result = it)); await wait(7000); await hand("locks"); await wait(4000); console.log(`== locked meanwhile: ${await hand("locked")}, it came to ${result ?? "nothing yet"}, its window: ${(await hand("shows", A).catch(String)).slice(0, 200)}`);
  await tried("opened by the password", () => into(password)); if (await hand("locked")) await tried("opened by the PIN", () => into(PIN)); await wait(3000); await shown("back"); console.log(`== what it came to: ${result ?? "nothing yet"}`); }
await hand("locks"); await wait(3000); await tried("and by the PIN", () => into(PIN)); if (await hand("locked")) await tried("then by the password", () => into(password));
for (const f of ["typed.png"]) await run("cmd", ["/c", "copy", join(tmpdir(), f), "pictures\\lock.png"], { check: false });
ends();
