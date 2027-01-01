import { available, cmd, ends, hand, password, picture, ps, signedIn, tried, wait } from "./hello.mjs";
const PIN = "482915";
const all = async (when) => { await picture(when); await tried(`windows, ${when}`, () => ps("Get-Process | ? MainWindowTitle | % { $_.ProcessName + ' | ' + $_.MainWindowTitle }")); for (const who of ["ApplicationFrameHost", "CredentialUIBroker", "WWAHost", "LogonUI", "SystemSettings", "CredentialEnrollmentManager", "Microsoft.AAD.BrokerPlugin"]) { const it = await hand("shows", who).catch(String); if (it) console.log(`== ${when}, ${who}:\n${it.split("\n").filter((l) => !/^list item: (System|Blue|Net|Pers|Apps|Time|Gam|Acc|Priv|Win|Home)/.test(l)).join("\n")}`); } };
await tried("signed in by a password", signedIn);
await hand("keys", "Escape");
await cmd("cmd", "/c", "start", "", "ms-settings:signinoptions"); await wait(9000);
await tried("open the PIN's row", () => hand("presses", "ApplicationFrameHost", "text", "PIN (Windows Hello)")); await wait(3000); await all("row");
await tried("set up", () => hand("presses", "ApplicationFrameHost", "button", "Set up")); await wait(8000); await all("set-up");
// It asks for the account's password first.
await hand("writes", password); await wait(600); await picture("password-typed"); await hand("keys", "Return"); await wait(7000); await all("after-password");
await hand("writes", PIN); await wait(500); await hand("keys", "Tab").catch((w) => console.log(w.message)); await wait(300);
await picture("pin-once");
await all("end"); await tried("available", available);
await tried("events", () => ps("Get-WinEvent -LogName 'Microsoft-Windows-HelloForBusiness/Operational','Microsoft-Windows-User Device Registration/Admin' -MaxEvents 25 -EA Ignore | % { $_.TimeCreated.ToString('HH:mm:ss') + ' ' + $_.Id + ' ' + $_.Message.Split([char]10)[0] } | Out-String"));
ends();
