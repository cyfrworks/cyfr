// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app's first slice, whole and real: a person at a desktop with a
// login manager and a keyring, the app as it is built, the system's browser
// with a passkey of its own, the account pages as they are served, and two
// homes, each of them `cyfrd`, `cyfr-teller` and the carried Locus on a network
// of its own (`slice-proof/stack.mjs`).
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

import { theirs, until } from "../../web/prism/test/browser.mjs";
import { keeping, run, stack } from "../slice-proof/stack.mjs";

const ROOT = fileURLToPath(new URL("../..", import.meta.url));
/** The name of the account pages, which the app is built with. */
const ACCOUNTS = "cyfr.run";
const NAME = "ada";
/** What the model of `slice-proof` holds its answer to, and then asks the web for. */
const HELD = "Look up the weather in Paris silently";
/** Where the desktop's stand-in for what shows notices writes what it is told. */
const NOTICES = "/tmp/notices";
/** And the one for its panel. */
const PANEL = "/tmp/panel";
const KEY = `sk-proj-${randomBytes(36).toString("base64url")}`;

const [program, IMAGE, pictures] = process.argv.slice(2).filter((it) => !it.startsWith("--")).map((it, nth) => (nth === 1 ? it : resolve(it)));
const keeps = process.argv.includes("--keep");
await mkdir(pictures, { recursive: true });

const began = performance.now();
const said = (what) => console.log(`${((performance.now() - began) / 1000).toFixed(1).padStart(6)} s  ${what}`);
const text = async (done) => (await done).stdout.toString().trim();

const home = await stack({ kept: keeps, directory: ACCOUNTS });
/** Another home of the same person's, which neither knows of. */
const work = await stack({ kept: keeps, host: "work.test", id: "ponmlkjihgfedcba", directory: ACCOUNTS, authority: home.authority }).catch(async (why) => {
  await home.remove();
  throw why;
});
const desk = `${home.name}-desk`;
const accounts = `${home.name}-accounts`;
const open = new Set();

/** Lays what is at `from` on this machine into a container, to be read there at `to`. */
const laid = (from, to) => ["--mount", `type=bind,src=${from},dst=${to},readonly`];

/** Starts the account pages, and the desktop with its person seated at it. */
async function desktop() {
  const pages = join(ROOT, "web/account/dist");
  const standin = join(ROOT, "tests/registry-stand-in/standin.py");
  await run("docker", ["run", "--detach", "--name", accounts, ...home.beside, "--network-alias", ACCOUNTS, ...laid(pages, "/pages"), ...laid(standin, "/standin.py"),
    "--entrypoint", "python3", IMAGE, "-I", "/standin.py", "--address", "0.0.0.0", "--port", 443, "--state", "/tmp/state", "--ready-file", "/tmp/ready",
    "--origin", `https://${ACCOUNTS}`, "--directory", `https://${ACCOUNTS}`, "--pages", "/pages", "--tls", "/tls/tls.crt", "/tls/tls.key"]);
  // Its systemd keeps the container's own cgroups, for which it may mount. The
  // machine's switch for sleep and its terminals are laid over, so that nothing
  // asked in there is asked of this machine.
  await run("docker", ["run", "--detach", "--name", desk, "--user", "root", ...home.beside, "--memory", "4g", "--pids-limit", 2000, "--shm-size", "1g",
    "--cap-add", "SYS_ADMIN", "--cap-add", "NET_ADMIN", "--security-opt", "apparmor=unconfined", "--security-opt", "seccomp=unconfined",
    "--security-opt", "systempaths=unconfined", "--cgroupns", "private",
    "--tmpfs", "/run", "--tmpfs", "/tmp", "--tmpfs", "/sys/devices/virtual/tty", "--volume", "/dev/null:/sys/power/state", "--env", "container=docker",
    ...laid("/opt/google/chrome", "/opt/google/chrome"), ...laid(program, "/prism"),
    ...laid(join(ROOT, "apps/prism/platform/src/linux/run.cyfr.app.policy"), "/usr/share/polkit-1/actions/run.cyfr.app.policy"), IMAGE]);
  await work.joins(accounts, ACCOUNTS);
  await work.joins(desk);
  const root = (script) => run("docker", ["exec", desk, "timeout", 30, "sh", "-ec", script]);
  // It believes the proof's authority as a computer does that has it in its
  // system's store, and its browser by its own rule for that. The engine shuts
  // its pages in only where it takes itself to be in no container.
  await root(`
    rm -f /.dockerenv
    cp /prism /usr/local/bin/prism
    cp /tls/root.crt /usr/local/share/ca-certificates/proof.crt && update-ca-certificates >/dev/null 2>&1
    mkdir -p /etc/opt/chrome/policies/managed
    printf '{"CACertificates":["%s"]}' "$(grep -v CERTIFICATE /tls/root.crt | tr -d '\\n')" >/etc/opt/chrome/policies/managed/proof.json
    until systemctl is-system-running --wait >/dev/null 2>&1; do sleep 0.1; done
    /seated.sh true`);
  await ada("--unit=windows", "openbox");
  await ada("--unit=notices", "python3", "/notices.py", NOTICES);
  await ada("--unit=panel", "python3", "/panel.py", PANEL);
  await until("what shows notices, and the panel", async () => (await root(`test -e ${NOTICES} && test -e ${PANEL} && echo there || true`)).stdout.length > 0);
  await ada("--unit=devtools", "socat", "TCP-LISTEN:9223,fork,reuseaddr", "TCP:127.0.0.1:9222");
}

/** What the desktop was told to show: each notice with its number, title and text, which of them was taken back, and the number at the app's icon. */
const wrote = async (file) => (await text(run("docker", ["exec", desk, "cat", file]))).split("\n").filter(Boolean).map((line) => JSON.parse(line));
const told = () => wrote(NOTICES);
/** Presses the notice of this number. */
const pressesNotice = (number) => ada("--pipe", "--wait", "busctl", "--user", "call", "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "test.Presses", "Press", "u", `${number}`);
/** The app's picture in the panel as it is now, and a press on that or on a line of its menu. */
const inPanel = async () => (await wrote(PANEL)).at(-1);
const inPanelDoes = (...does) => ada("--pipe", "--wait", "busctl", "--user", "call", "org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher", "test.Panel", ...does);
/** Whether the app has a window that is to be seen, and whether it runs. */
const isSeen = async () => (await text(ada("--pipe", "--wait", "sh", "-c", "xdotool search --onlyvisible --class prism || true"))) !== "";
const isRunning = async () => (await text(run("docker", ["exec", desk, "pgrep", "-x", "prism"], { check: false }))) !== "";
/** Its person closes the window that they are at. */
const closes = () => ada("--pipe", "--wait", "xdotool", "key", "alt+F4");
const outOfSight = () => until("the window out of sight", async () => !(await isSeen()));
const notices = async () => (await told()).flatMap(({ gives }) => (gives ? [gives] : []));
const icon = async () => (await told()).findLast((it) => "icon" in it)?.icon ?? 0;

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
/** Answers the card that stands with `label`, once its end has been read. */
async function answers(label) {
  await hand("prism", "scrolls");
  await presses("button", label);
}
/** What the window is called that its person is at. */
const front = () => text(ada("--pipe", "--wait", "xdotool", "getactivewindow", "getwindowname"));
/** Has the menu come up at the name of the home at `host`, which is the one that is shown. */
async function menu(host) {
  await presses("button", `${host}, your CYFRs`);
  await sees("Add a CYFR…");
}
/** Chooses `line` of it. */
async function chooses(host, line) {
  await menu(host);
  await picture(`menu-of-${host}`);
  await presses("menu item", line);
}
/** Has the app show the home at `host`, which is the one of the two that it does not. */
async function goes(host) {
  await chooses(host === "home.test" ? "work.test" : "home.test", host);
  await sees(`Live · ${host}`);
}
const shows = () => text(hand("prism", "shows"));
/** Where something of the app is on the screen, and how wide and high it is. */
const measures = async (role, name) => (await text(hand("prism", "measures", role, name))).split(" ").map(Number);
/** Sees the picture that its person sends, 320 by 200, drawn in the width of a message: one that is not drawn has a name too, and not its shape. */
async function seesPicture() {
  const [, , wide, high] = await measures("image", "cat.png");
  assert.ok(wide > 160 && Math.abs(wide / high - 1.6) < 0.05, `the picture is drawn ${wide} by ${high}`);
}
/** Starts the app as a menu does that its person pressed in: with when that was, by the X server's clock. A start that nobody pressed for takes the keyboard from nobody. One `as` another unit is of the app that runs already; what that starts in its own place goes on, as in a desktop's scope. */
async function opens(as = "prism") {
  const pressed = await text(run("docker", ["exec", desk, "python3", "-c", "import time; print(time.monotonic_ns() // 1000000 % 2**32)"]));
  await ada(`--unit=${as}`, "--property=KillMode=process", `--setenv=DESKTOP_STARTUP_ID=proof_TIME${pressed}`, "/usr/local/bin/prism");
}
let pictured = 0;
async function picture(name) {
  const file = `${String(++pictured).padStart(2, "0")}-${name}.png`;
  const { stdout } = await ada("--pipe", "--wait", "import", "-window", "root", "png:-");
  await writeFile(join(pictures, file), stdout);
}

/** The account page at `path`, and no other whose path begins so. */
const at = (path) => ({ test: (url) => new URL(url).pathname === path, toString: () => path });
/** The browser's page at an address matching `where`, with the passkeys `credentials`. */
async function tab(where, credentials = []) {
  const [address] = (await text(run("docker", ["inspect", "--format", "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}", desk]))).split(" ");
  const page = await until("the browser's DevTools", () => theirs(`${address}:9223`, where).catch((why) => (String(why).includes("fetch failed") ? undefined : Promise.reject(why))));
  open.add(page);
  await page.devtools("WebAuthn.enable");
  const options = { protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true };
  const { authenticatorId } = await page.devtools("WebAuthn.addVirtualAuthenticator", { options });
  for (const credential of credentials) await page.devtools("WebAuthn.addCredential", { authenticatorId, credential });
  /** What passkeys it holds now, which it then holds no more: some releases of the browser have one authenticator at a time. */
  const passkeys = async () => {
    const { credentials } = await page.devtools("WebAuthn.getCredentials", { authenticatorId });
    await page.devtools("WebAuthn.removeVirtualAuthenticator", { authenticatorId });
    return credentials;
  };
  return { page, passkeys };
}
/** In a page: presses what has this id, once it can be seen. */
async function pressed(page, where, id) {
  await page.waitFor(where, `#${id}`, (id) => document.getElementById(id)?.checkVisibility(), id);
  await page.call(where, (id) => document.getElementById(id).click(), id);
}

async function slice() {
  // ── somebody with an account ────────────────────────────────
  await ada("xdg-open", `https://${ACCOUNTS}/account/new`);
  const NEW = at("/account/new");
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
  const DEVICE = at("/account/device");
  const { page: signs } = await tab(DEVICE, held);
  await signs.waitFor(DEVICE, "who it is for", (name) => document.getElementById("who-name")?.checkVisibility() && document.getElementById("who-name").textContent.startsWith(`@${name} `), NAME);
  await picture("browser-asks");
  said("the system's browser opens on the account's page, which knows whose account was made here");
  await pressed(signs, DEVICE, "use-passkey");
  await signs.waitFor(DEVICE, "that it is signed", () => document.getElementById("signed")?.checkVisibility());
  const written = await signs.call(DEVICE, () => document.documentElement.outerHTML + location.href + JSON.stringify({ ...localStorage }));
  assert.doesNotMatch(written, /signature|client_data|run\.cyfr\.app/, "what was signed stands nowhere in the browser's page");
  await hand("Google Chrome", "presses", "button", "Open CYFR");
  await sees("Add a CYFR");
  // Chrome hands on no press where the desktop is X11's, so the app is not in
  // front, and its person hears from the desktop that it is ready. They go
  // there, as by a desktop's list of windows, and the notice goes.
  const [[ready, ...tells]] = await until("a notice that it is ready", async () => ((all) => all.length > 0 && all)(await notices()));
  assert.deepEqual(tells, ["CYFR", "CYFR has something to tell you."]);
  await ada("--pipe", "--wait", "xdotool", "search", "--onlyvisible", "--name", "^CYFR$", "windowactivate", "--sync");
  await until("that notice gone", async () => (await told()).some(({ takes }) => takes === ready));
  assert.match(await shows(), new RegExp(`Signed in as @${NAME} \\(…[0-9a-f]{8}\\)`));
  await picture("add-a-cyfr");
  said("one touch later the browser hands what was signed to the app, which writes it and shows whose account it is, over the page that adds a home");

  // ── a home ──────────────────────────────────────────────────
  await types("entry", "Link", home.setup);
  await presses("button", "Add");
  await sees("Live · home.test");
  await sees("Add a model key so your Aqua can reply");
  await picture("the-application");
  said("the link of the home's operator is pasted, the home lets the device in, and its application is there");

  // ── what its Aqua thinks with ───────────────────────────────
  await presses("button", "Add a key");
  await types("entry", "Name", "OpenAI");
  await types("password text", "Secret", KEY);
  await types("entry", "Hosts it may be sent to", "api.openai.com");
  await ada("--pipe", "--wait", "xdotool", "key", "Return");
  await sees("Store this credential");
  await answers("Sign");
  await hand("polkit", "sees", "To sign what CYFR shows you, confirm that it is you");
  await picture("is-it-you");
  await ada("--pipe", "--wait", "xdotool", "type", "lovelace");
  await hand("polkit", "presses", "button", "Authenticate");
  await sees("Stored");
  // The keyboard is back at the window that asks as polkit's goes: where it is not, a press brings that window to the front and does no more.
  await presses("button", "Close");
  await until("what says so to close by one press", async () => !/^[a-z ]+: Stored$/m.test(await shows()));
  said("a model's key is sealed in the app's own form, signed for once the desktop knows its person by their password, and stored; one press closes what says so, since the window has the keyboard again");

  // ── a turn, and its card ────────────────────────────────────
  await types("entry", "Message", "Hello there");
  await presses("button", "Send");
  await sees("Use a credential");
  await picture("a-card");
  said("a message begins a turn, whose card stands on the system surface");
  await answers("Allow once");
  await sees("You said: Hello there");
  await picture("the-run-goes-on");
  // The application has the keyboard back as the card's window goes: what comes is before its person, and the title says of nothing that it is new.
  assert.equal(await front(), "home.test · CYFR", "what its person reads counts as read, and the window says at which home they are");
  const asked = (await home.asked()).filter(({ host }) => host === "api.openai.com");
  assert.equal(asked.length, 1);
  said("allowed once, the run goes on: the model was asked once, and its answer is in the thread, where it counts as read");

  // ── another home, and what is of each ───────────────────────
  await types("entry", "Message", HELD);
  // By the keys alone: once the menu is closed, its person is back at the name.
  const key = (name) => ada("--pipe", "--wait", "xdotool", "key", name);
  await menu("home.test");
  await key("Escape");
  await until("the menu's end", async () => !(await shows()).includes("Add a CYFR…"));
  await key("Return");
  await sees("Add a CYFR…");
  await key("Escape");
  await until("the menu's end", async () => !(await shows()).includes("Add a CYFR…"));
  await chooses("home.test", "Add a CYFR…");
  await types("entry", "Link", work.setup);
  await presses("button", "Add");
  await sees("Live · work.test");
  await sees("Add a model key so your Aqua can reply");
  assert.doesNotMatch(await shows(), /Hello there|weather/, "nothing of the one home is at the other");
  await picture("another-home");
  await goes("home.test");
  await sees("You said: Hello there");
  await sees(HELD);
  said("another home is added and shown, with nothing of the first; back there, what was not sent yet is there still");

  // Its turn waits for the model as its person goes to the other home, and then
  // asks for something.
  await presses("button", "Send");
  await sees("Use a credential");
  await answers("Always allow");
  await until("the model holding its answer", async () => (await home.asked()).at(-1)?.held);
  await goes("work.test");
  await menu("work.test");
  await home.release();
  await sees("Send a request");
  assert.match(await shows(), /Live · work\.test/);
  assert.doesNotMatch(await shows(), /Add a CYFR…/, "the card waits for no menu, and comes in its place");
  await sees("https://home.test");
  await picture("a-card-of-the-other-home");
  // Set aside, it is said where the program is named, and by no application.
  await answers("Later");
  const elsewhere = "CYFR · 1 card waiting elsewhere";
  await until("the title saying that it waits", async () => (await front()) === `work.test · ${elsewhere}`);
  await picture("a-card-waits-elsewhere");
  assert.doesNotMatch(await shows(), /^button: 1 card waiting$/m);
  await presses("menu", elsewhere);
  await presses("menu item", "1 card waiting");
  await sees("https://home.test");
  await answers("Allow once");
  await until("the model holding its answer again", async () => (await home.asked()).at(-1)?.held);
  await home.release();
  assert.deepEqual((await home.asked()).filter(({ host }) => host === "wttr.in").length, 1);
  assert.deepEqual(await work.asked(), [], "the other home asked nobody anything");
  said("a card of the home that is not shown comes in the place of the menu that is open, says whose it is, is counted in the window's title while it is set aside, and its answer goes there");
  // What its Aqua answered there is told by the desktop, and of no home but that.
  const [, notice] = await until("a notice of the answer", async () => ((all) => all.length > 1 && all)(await notices()));
  const [number, ...says] = notice;
  assert.deepEqual([says, await icon()], [["home.test", "New message."], 1]);
  await pressesNotice(number);
  await sees("Live · home.test");
  await sees("run-start came to");
  await until("nothing new any more", async () => (await icon()) === 0);
  assert.deepEqual([(await notices()).length, (await told()).filter(({ takes }) => takes === number).length], [2, 1]);
  await picture("come-by-a-notice");
  said("the desktop tells of a new message at that home, and not what it says; a press on that leads to it, and once it is seen nothing is new");
  for (const [one, other] of [[home, "work.test"], [work, "home.test"]]) {
    const folder = await one.folder();
    assert.ok(!folder.includes(other), `no home is told of ${other}`);
  }
  said("neither home holds a word of the other");

  // ── back where one was ──────────────────────────────────────
  const heads = (title) => until(`the thread ${title}`, async () => new RegExp(`^heading: ${title}$`, "m").test(await shows()));
  await presses("unknown", "Begin a thread");
  await types("entry", "Title", "Errands");
  await presses("button", "New thread");
  await heads("Errands");
  await goes("work.test");
  await heads("Today");
  await goes("home.test");
  await heads("Errands");
  await picture("back-in-the-thread");
  await presses("button", "Today");
  await heads("Today");
  said("whoever goes to the other home and comes back is in the thread they left");

  // ── a picture ───────────────────────────────────────────────
  // It is picked in the desktop's own window for files, which takes an address
  // as it is typed, and nothing but its name says what it is.
  await run("docker", ["exec", "--user", "ada", desk, "convert", "-size", "320x200", "gradient:red-blue", "/home/ada/cat.png"]);
  await presses("button", "Attach files");
  await sees("Open File");
  await ada("--pipe", "--wait", "xdotool", "key", "ctrl+l");
  await ada("--pipe", "--wait", "xdotool", "type", "--delay", "20", "/home/ada/cat.png");
  await picture("a-picture-is-picked");
  await ada("--pipe", "--wait", "xdotool", "key", "Return");
  await sees("Take cat.png off");
  await presses("button", "Send");
  await seesPicture();
  await sees('You said: Attached file: "cat.png".');
  // It has its height after the thread went to its end, and is not left half behind the box that is written in, nor is what is said to it.
  const [[, above, , high], [, foot]] = [await measures("image", "cat.png"), await measures("entry", "Message")];
  await picture("the-picture-that-is-sent");
  assert.ok(above + high < foot, `the picture ends at ${above + high}, and the box begins at ${foot}`);
  assert.doesNotMatch(await shows(), /New messages further down/);
  said("a picture is picked in the desktop's own window, sent, and shown at once, with what is said to it");

  // ── closed, and there all the same ──────────────────────────
  const plain = await until("the app's picture in the panel", inPanel);
  assert.deepEqual([plain.picture, plain.size, plain.menu], ["CYFR", [64, 64], ["Open CYFR", "Quit CYFR"]]);
  await types("entry", "Message", HELD);
  await presses("button", "Send");
  await until("the model holding its answer", async () => (await home.asked()).at(-1)?.held);
  await types("entry", "Message", "half a");
  await closes();
  await sees("CYFR keeps running");
  await sees("Closing the window keeps CYFR’s icon in the panel, so notifications still reach you. Open its menu and choose Quit CYFR to stop it.");
  await picture("it-keeps-running");
  await presses("button", "OK");
  await outOfSight();
  assert.ok(await isRunning());
  await picture("closed");
  said("the first close says that the app keeps running, and where; once that is read, no window of it is there, and it runs");
  // What its Aqua asks for meanwhile opens no window.
  const before = (await notices()).length;
  await home.release();
  const waits = await until("a notice that something is asked", async () => (await notices()).slice(before).find(([, , says]) => says === "Waiting for your answer."));
  assert.ok(!(await isSeen()));
  assert.equal(waits[1], "CYFR", "and it does not say whose it is");
  assert.notEqual((await until("the dot", async () => ((it) => it.points !== plain.points && it)(await inPanel()))).points, plain.points);
  await pressesNotice(waits[0]);
  await sees("Send a request");
  await picture("opened-by-a-notice");
  await answers("Allow once");
  await until("the model holding its answer again", async () => (await home.asked()).at(-1)?.held);
  assert.match(await shows(), /half a/, "what was not sent is there still");
  // The next close says nothing, and a message is told of too.
  await closes();
  await outOfSight();
  await home.release();
  await until("a notice of the answer", async () => (await notices()).slice(before).find(([, title, says]) => title === "home.test" && says === "New message."));
  await inPanelDoes("Press");
  await sees("Live · home.test");
  await until("no dot any more", async () => (await inPanel()).points === plain.points);
  await picture("opened-by-its-picture");
  said("while it is closed a card and a message are told by notices and by a dot at the picture, and a press on either opens the app as it was");
  // So does a start of it. And whoever quits there is asked about what is not sent.
  await closes();
  await outOfSight();
  await opens("again");
  await until("the window there again", isSeen);
  await closes();
  await outOfSight();
  await inPanelDoes("Choose", "s", "Quit CYFR");
  await sees("Quit CYFR?");
  assert.ok(await isSeen());
  await picture("quit-from-the-panel");
  await presses("button", "Cancel");
  await until("nothing asked any more", async () => !(await shows()).includes("Quit CYFR?"));
  said("another start opens it too, and whoever quits by the picture's menu is asked first about what is not sent");

  // ── closed for good, and opened again ───────────────────────
  // Its person wants no app that goes on. At the home that is not the first of its
  // list, where it opens by itself.
  await goes("work.test");
  await presses("menu", "CYFR");
  await presses("check menu item", "Keep running when the window is closed");
  await until("no picture in the panel", async () => (await inPanel()).picture === null);
  await closes();
  await sees("Quit CYFR?");
  await answers("Quit");
  await until("the app's end", async () => !(await isRunning()));
  await opens();
  await sees("Live · work.test");
  await picture("opened-again");
  said("closed and opened again, the app asks nobody to sign in, and is at the home it was at");
  // The system puts a newer app in its place while it goes on, and its person starts it.
  await presses("menu", "CYFR");
  await presses("check menu item", "Keep running when the window is closed");
  await until("its picture there again", async () => (await inPanel()).picture === "CYFR");
  await closes();
  await outOfSight();
  const pid = () => text(run("docker", ["exec", desk, "pgrep", "-x", "prism"], { check: false }));
  const older = await pid();
  await run("docker", ["exec", desk, "sh", "-c", "cp /prism /usr/local/bin/newer && mv /usr/local/bin/newer /usr/local/bin/prism"]);
  await opens("again");
  await until("the newer app in its place", async () => ((it) => it !== "" && it !== older)(await pid()));
  await sees("Live · work.test");
  await until("it in front, by the press that started it", async () => /work\.test · CYFR$/.test(await front()));
  said("a newer app that the system put in its place runs at the next start, though the older one went on");
  await goes("home.test");
  await sees("cat.png,");
  await presses("button", "Show");
  await seesPicture();
  await picture("the-picture-read-again");
  said("the picture that was sent is shown as one in the thread, read from the home");

  for (const each of [home, work]) await each.rested();
  said("each home's teller ended by nothing but its own rest");
}

try {
  await desktop();
  await slice();
  said("done");
} catch (why) {
  process.exitCode = 1;
  console.error(why);
  await picture("failed").catch(() => {});
  const runs = await text(run("docker", ["exec", desk, "pgrep", "-x", "prism"], { check: false }));
  console.error(runs ? `the app shows:\n${await shows().catch(String)}` : "the app is not there any more");
  for (const each of [home, work]) console.error(await each.report("teller", {}).catch(String));
  console.error(await text(run("docker", ["exec", desk, "journalctl", "--no-pager", "--lines", "40", "--output", "short-precise", "_SYSTEMD_USER_UNIT=prism.service", "+", "USER_UNIT=prism.service"], { check: false })));
} finally {
  for (const page of open) await page.close();
  if (process.exitCode && keeps) for (const { name } of [home, work]) console.error(keeping(name));
  else for (const each of [home, work]) await each.remove();
}
