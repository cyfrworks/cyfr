// Trial: what Windows itself offers of Hello on this machine, and how far a person's hand gets with a PIN.
import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { mkdir, mkdtemp, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { run } from "../slice-proof/stack.mjs";
const HERE = fileURLToPath(new URL(".", import.meta.url));
export const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const text = async (d) => { const { stdout, stderr, code } = await d; return `${stdout.toString().trim()}${code ? ` [${code}] ${stderr.toString().trim().slice(0, 300)}` : ""}`; };
export const ps = (line, exe = "pwsh") => text(run(exe, ["-NoProfile", "-NonInteractive", "-Command", line], { check: false }));
export const cmd = (...a) => text(run(a[0], a.slice(1), { check: false }));
export const pictures = resolve("pictures"); await mkdir(pictures, { recursive: true });
const scratch = await mkdtemp(join(tmpdir(), "hello-")); const out = join(scratch, "hand");
const made = await run("dotnet", ["build", join(HERE, "hand"), "--configuration", "Release", "--output", out, "--nologo"], { check: false }); if (made.code) throw new Error(made.stdout.toString());
export const exe = join(out, "hand.exe"); const child = spawn(exe, { stdio: ["pipe", "pipe", "inherit"] }); const answers = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
export const hand = async (...does) => { child.stdin.write(`${JSON.stringify(does)}\n`); const { value } = await answers.next(); const { never, did } = JSON.parse(value); if (never) throw new Error(`${does[0]}: ${never}`); return did; };
export const tried = async (what, f) => { try { const it = await f(); console.log(`== ${what}: ${typeof it === "string" ? it : JSON.stringify(it)}`); return it; } catch (why) { console.log(`== ${what} FAILED: ${String(why.message ?? why).slice(0, 400)}`); } };
let n = 0; export const picture = (name) => hand("picture", join(pictures, `${String(++n).padStart(2, "0")}-${name}.png`)).catch((w) => console.log(`no picture ${name}: ${w.message}`));
export const password = `Ada-${randomBytes(9).toString("hex")}!`;
export const ends = () => { child.stdin.end(); process.exit(0); };
/** As windows.mjs: a password they know, and the session opened once by it. */
export async function signedIn() {
  const own = join(scratch, "own"); await writeFile(own, password);
  await run("net", ["user", process.env.USERNAME, password]);
  await run("reg", ["add", "HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Policies\\System", "/v", "DisableCAD", "/t", "REG_DWORD", "/d", "1", "/f"]);
  await run("taskkill", ["/f", "/im", "WWAHost.exe"], { check: false });
  await run("reg", ["add", "HKLM\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Image File Execution Options\\wsl.exe", "/v", "Debugger", "/t", "REG_SZ", "/d", "systray.exe", "/f"]);
  const session = (await ps("(Get-Process -Id $PID).SessionId")); await hand("locks"); for (let i = 0; i < 20 && !(await hand("locked")); i++) await wait(500); await wait(2000);
  await run("schtasks", ["/create", "/f", "/tn", "hello", "/sc", "once", "/st", "00:00", "/ru", "SYSTEM", "/rl", "highest", "/tr", `"${exe}" into ${session} "${own}"`]); await run("schtasks", ["/run", "/tn", "hello"]);
  for (let i = 0; i < 80 && (await hand("locked")); i++) await wait(500); return `session ${session}, locked ${await hand("locked")}`;
}
export const AVAILABLE = "$null = [Windows.Security.Credentials.UI.UserConsentVerifier,Windows.Security.Credentials.UI,ContentType=WindowsRuntime]; Add-Type -AssemblyName System.Runtime.WindowsRuntime; $a = [Windows.Security.Credentials.UI.UserConsentVerifier]::CheckAvailabilityAsync(); $t = ([System.WindowsRuntimeSystemExtensions].GetMethods() | ? { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0].MakeGenericMethod([Windows.Security.Credentials.UI.UserConsentVerifierAvailability]).Invoke($null, @($a)); $t.Wait(8000) | Out-Null; $t.Result";
export const available = () => ps(AVAILABLE, "powershell");
