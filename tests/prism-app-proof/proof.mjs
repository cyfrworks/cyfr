// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app's first slice, whole and real: a person at a desktop with a
// login manager and a keyring, the app as it is built, the system's browser
// with a passkey of its own, the account pages as they are served, and a home
// that is `cyfrd`, `cyfr-teller` and the carried Locus (`slice-proof/stack.mjs`).
//
//   node tests/prism-app-proof/proof.mjs PROGRAM DESKTOP PICTURES [--keep]
//
// PROGRAM is the app, DESKTOP the image that slice.sh builds, and a picture of
// each step goes to the folder PICTURES.
// The app is asked nothing but by the mouse and the keyboard of its desktop,
// and what it shows is read as a screen reader reads it (`hand.py`). The
// browser's DevTools give it its passkey, and press what the account pages
// show.
//
// Everything it makes is removed as it ends, unless it failed and was told to
// --keep.

import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { join, resolve } from "node:path";

import { click, theirs, until } from "../../web/prism/test/browser.mjs";
import { APP } from "../../web/prism/test/person.mjs";
import { person } from "../slice-proof/acts.mjs";
import { keeping, run, stack } from "../slice-proof/stack.mjs";

const ROOT = fileURLToPath(new URL("../..", import.meta.url));
/** The name of the account pages, which the app is built with. */
const ACCOUNTS = "cyfr.run";
const NAME = "ada";
const KERNEL = /^https:\/\/home\.test\/(login)?(#.*)?$/;
const KEY = `sk-proj-${randomBytes(36).toString("base64url")}`;

const [program, IMAGE, pictures] = process.argv.slice(2).filter((it) => !it.startsWith("--")).map((it, nth) => (nth === 1 ? it : resolve(it)));
const keeps = process.argv.includes("--keep");
await mkdir(pictures, { recursive: true });

const began = performance.now();
const said = (what) => console.log(`${((performance.now() - began) / 1000).toFixed(1).padStart(6)} s  ${what}`);
const text = async (done) => (await done).stdout.toString().trim();

const home = await stack({ kept: keeps, directory: ACCOUNTS });
const desk = `${home.name}-desk`;
const accounts = `${home.name}-accounts`;
const open = new Set();

/** Starts the account pages, and the desktop with its person seated at it. */
async function desktop() {
  const pages = join(ROOT, "web/account/dist");
  const standin = join(ROOT, "tests/registry-stand-in/standin.py");
  await run("docker", ["run", "--detach", "--name", accounts, ...home.beside, "--network-alias", ACCOUNTS, "--volume", `${pages}:/pages:ro`, "--volume", `${standin}:/standin.py:ro`,
    "--entrypoint", "python3", IMAGE, "-I", "/standin.py", "--address", "0.0.0.0", "--port", 443, "--state", "/tmp/state", "--ready-file", "/tmp/ready",
    "--origin", `https://${ACCOUNTS}`, "--directory", `https://${ACCOUNTS}`, "--pages", "/pages", "--tls", "/tls/tls.crt", "/tls/tls.key"]);
  // Its systemd keeps the container's own cgroups, for which it may mount. The
  // machine's switch for sleep and its terminals are laid over, so that nothing
  // asked in there is asked of this machine.
  await run("docker", ["run", "--detach", "--name", desk, ...home.beside, "--memory", "4g", "--pids-limit", 2000, "--shm-size", "1g",
    "--cap-add", "SYS_ADMIN", "--security-opt", "apparmor=unconfined", "--security-opt", "seccomp=unconfined", "--cgroupns", "private",
    "--tmpfs", "/run", "--tmpfs", "/tmp", "--tmpfs", "/sys/devices/virtual/tty", "--volume", "/dev/null:/sys/power/state", "--env", "container=docker",
    "--volume", "/opt/google/chrome:/opt/google/chrome:ro", "--volume", `${program}:/usr/local/bin/prism:ro`, IMAGE]);
  const root = (script) => run("docker", ["exec", desk, "timeout", 30, "sh", "-ec", script]);
  // It believes the proof's authority as a computer does that has it in its
  // system's store, and its browser by its own rule for that.
  await root(`
    cp /tls/root.crt /usr/local/share/ca-certificates/proof.crt && update-ca-certificates >/dev/null 2>&1
    mkdir -p /etc/opt/chrome/policies/managed
    printf '{"CACertificates":["%s"]}' "$(grep -v CERTIFICATE /tls/root.crt | tr -d '\\n')" >/etc/opt/chrome/policies/managed/proof.json
    until systemctl is-system-running --wait >/dev/null 2>&1; do sleep 0.1; done
    /seated.sh true`);
  await ada("--unit=windows", "openbox");
  await ada("--unit=devtools", "socat", "TCP-LISTEN:9223,fork,reuseaddr", "TCP:127.0.0.1:9222");
}

/** Has the desktop's person run `command`, in their own session. */
const ada = (...command) => run("docker", ["exec", desk, "systemd-run", "--quiet", "--user", "--machine=ada@.host", "--collect", ...command]);
/** One thing its person does with the program `of`, which fails with what they never saw. */
async function hand(of, does, ...rest) {
  const done = await run("docker", ["exec", desk, "systemd-run", "--quiet", "--user", "--machine=ada@.host", "--collect", "--pipe", "--wait", "python3", "/hand.py", does, of, ...rest], { check: false });
  if (done.code !== 0) throw new Error(`${does} in ${of}: ${done.stderr.toString().trim().split("\n").at(-1)}`);
  return done;
}
const sees = (what) => hand("prism", "sees", what);
const presses = (role, name) => hand("prism", "presses", role, name);
const types = (role, name, words) => hand("prism", "types", role, name, words);
const shows = () => text(hand("prism", "shows"));
const opens = () => ada("--unit=prism", "/usr/local/bin/prism");
let pictured = 0;
async function picture(name) {
  const file = `${String(++pictured).padStart(2, "0")}-${name}.png`;
  const { stdout } = await ada("--pipe", "--wait", "import", "-window", "root", "png:-");
  await writeFile(join(pictures, file), stdout);
}

/** The browser's page at an address matching `where`, with the passkeys `credentials`. */
async function tab(where, credentials = []) {
  const at = await text(run("docker", ["inspect", "--format", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", desk]));
  const page = await until("the browser's DevTools", () => theirs(`${at}:9223`, where).catch((why) => (String(why).includes("fetch failed") ? undefined : Promise.reject(why))));
  open.add(page);
  await page.devtools("WebAuthn.enable");
  const options = { protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true };
  const { authenticatorId } = await page.devtools("WebAuthn.addVirtualAuthenticator", { options });
  for (const credential of credentials) await page.devtools("WebAuthn.addCredential", { authenticatorId, credential });
  return { page, passkeys: async () => (await page.devtools("WebAuthn.getCredentials", { authenticatorId })).credentials };
}
/** In a page: presses what has this id, once it can be seen. */
async function pressed(page, where, id) {
  await page.waitFor(where, `#${id}`, (id) => document.getElementById(id)?.checkVisibility(), id);
  await page.call(where, (id) => document.getElementById(id).click(), id);
}

async function slice() {
  // ── somebody with an account ────────────────────────────────
  await ada("xdg-open", `https://${ACCOUNTS}/account/new`);
  const NEW = /\/account\/new/;
  const { page: begins, passkeys } = await tab(NEW);
  await begins.waitFor(NEW, "the name's field", () => document.getElementById("name")?.checkVisibility());
  await begins.call(NEW, (name) => {
    const field = document.getElementById("name");
    field.value = name;
    field.dispatchEvent(new Event("input", { bubbles: true }));
    const accept = document.getElementById("accept");
    if (accept.checkVisibility()) accept.click();
  }, NAME);
  await pressed(begins, NEW, "create");
  await pressed(begins, NEW, "saved");
  await begins.waitFor(/\/account\//, "the account", () => document.getElementById("done")?.checkVisibility());
  const held = await passkeys();
  assert.equal(held.length, 1);
  said(`@${NAME} has an account, and a passkey in the browser`);

  // ── signing in to the app ───────────────────────────────────
  await opens();
  await sees("Sign in to CYFR");
  await picture("asks-to-sign-in");
  said("the app opens and asks its person to sign in");
  await presses("button", "Sign in");
  await sees("Go on in your browser");
  const DEVICE = /\/account\/device/;
  const { page: signs } = await tab(DEVICE, held);
  await signs.waitFor(DEVICE, "the question", () => document.getElementById("match")?.checkVisibility());
  const [called, code] = await signs.call(DEVICE, () => ["device-name", "device-code"].map((id) => document.getElementById(id).textContent.trim()));
  const waiting = await shows();
  assert.ok(waiting.includes(called), `the app shows the name ${called}`);
  assert.ok(waiting.includes(code), `the app shows the code ${code}`);
  await picture("browser-asks");
  said("the system's browser opens on the account's page, and both show one name and one code");
  await pressed(signs, DEVICE, "match");
  await hand("Google Chrome", "presses", "button", "Open CYFR");
  await sees("Is this you?");
  assert.match(await shows(), new RegExp(`@${NAME} \\(…[0-9a-f]{8}\\)`));
  await picture("is-this-you");
  said("the browser hands its link to the app, which shows whose account it is and asks");
  await presses("button", "This is me");

  // ── a home ──────────────────────────────────────────────────
  await sees("Your CYFRs");
  await picture("your-cyfrs");
  await types("entry", "Its address, or a link you were given to it", home.setup);
  await presses("button", "Add");
  await sees("Live · home.test");
  await sees("Today is your thread with your Aqua");
  await picture("the-application");
  said("the link of the home's operator is pasted, the home lets the device in, and its application is there");

  // ── closed, and opened again ────────────────────────────────
  await ada("--pipe", "--wait", "xdotool", "key", "alt+F4");
  await until("the app's end", async () => (await text(run("docker", ["exec", desk, "pgrep", "-x", "prism"], { check: false }))) === "");
  said("its window is closed, and the app ends");

  // Meanwhile its person gives their Aqua what it thinks with, in the browser.
  await ada("xdg-open", "https://home.test/");
  const { page: web } = await tab(KERNEL, held);
  const { sign, store } = person(web, KERNEL, "use-passkey");
  await web.waitFor(KERNEL, "the sign-in", () => [...document.querySelectorAll("button")].some((it) => it.textContent === "Sign in" && it.checkVisibility()));
  await web.call(KERNEL, click, "button", "Sign in");
  await sign();
  await web.waitFor(APP, "the thread view", () => document.querySelector(".composer textarea") !== null);
  await store("api_key", "OpenAI", KEY, "api.openai.com");
  said("the same person signs in at the home in the browser, and stores a model's key there");
  await opens();
  await sees("Live · home.test");
  assert.ok(!(await shows()).includes("Sign in"), "nobody is asked to sign in");
  said("opened again, the app is signed in and at the home it was at");

  // ── a turn, and its card ────────────────────────────────────
  await types("entry", "Message", "Hello there");
  await presses("button", "Send");
  await sees("Use a credential");
  await picture("a-card");
  said("a message begins a turn, whose card stands on the system surface");
  await presses("button", "Allow once");
  await sees("You said: Hello there");
  await picture("the-run-goes-on");
  const asked = (await home.asked()).filter(({ host }) => host === "api.openai.com");
  assert.equal(asked.length, 1);
  said("allowed once, the run goes on: the model was asked once, and its answer is in the thread");

  // ── a secret, sealed by the app's own WebView ───────────────
  await presses("button", "Add a credential");
  await types("entry", "Name", "Another key");
  await types("password text", "Secret", KEY);
  await types("entry", "Hosts it may be sent to", "api.example.com");
  await ada("--pipe", "--wait", "xdotool", "key", "Return");
  await sees("Fingerprint of the limits sealed with this secret");
  await picture("sealed");
  said("a secret typed into the app's own form is sealed there, and the home asks for it to be signed for");
}

try {
  await desktop();
  await slice();
  said("done");
} catch (why) {
  process.exitCode = 1;
  console.error(why);
  await picture("failed").catch(() => {});
  console.error(await text(run("docker", ["exec", desk, "journalctl", "--no-pager", "--lines", "40", "--output", "cat", "_SYSTEMD_USER_UNIT=prism.service"], { check: false })));
} finally {
  for (const page of open) await page.close();
  if (process.exitCode && keeps) console.error(keeping(home.name));
  else await home.remove();
}
