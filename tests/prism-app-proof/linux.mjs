// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Linux, for proof.mjs: a desktop in a container, with a login manager, a
// keyring, polkit and a screen of its own (`apps/prism/platform/proof/linux`),
// its person seated at it, and beside it the homes and the account pages
// (`slice-proof/stack.mjs`). What the desktop answers to is what proof.mjs asks
// of any system's.
//
// The app is asked nothing but by the mouse and the keyboard, and what it shows
// is read as a screen reader reads it (`hand.py`). Beside that the desktop is
// looked at from outside: which windows came to be on its screen, and which
// sockets lead out of it. The screen is an X server's or a Wayland compositor's,
// and what only one of them has is in `screens.mjs`.

import { spawn } from "node:child_process";
import { chmod, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, extname, join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

import { OPEN_MS, theirs } from "../../web/prism/test/browser.mjs";
import { GITHUB, image as partImage, keeping, run, stack } from "../slice-proof/stack.mjs";
import { hears, shown } from "./notices.mjs";
import { pages, SAYS } from "./pages.mjs";
import * as screens from "./screens.mjs";
import { HAND_MS, byHand, noted, until } from "./waits.mjs";

const HERE = fileURLToPath(new URL(".", import.meta.url));
const ROOT = join(HERE, "../..");
const text = async (done) => (await done).stdout.toString().trim();
/** Lays what is at `from` on this machine into a container, to be read there at `to`. */
const laid = (from, to) => ["--mount", `type=bind,src=${from},dst=${to},readonly`];

const PLATFORM = join(ROOT, "apps/prism/platform/proof/linux");
/** Builds an image, and answers by what it goes. Most of it comes from a system's archives, and one that does not answer is asked again. */
async function imageOf(...of) {
  for (let times = 1; ; times++) {
    const { code, stdout, stderr } = await run("docker", ["build", "--quiet", ...of], { check: false });
    if (code === 0) return stdout.toString().trim();
    if (times === 3) throw new Error(`the desktop could not be built:\n${stderr.toString().trim().split("\n").slice(-20).join("\n")}`);
    console.error("the desktop could not be built, and is tried again");
    await new Promise((resolve) => setTimeout(resolve, 20_000));
  }
}
/** Where the stand-in for the desktop's panel (`panel.py`) writes what it shows, each time that it is another picture. */
const PANEL = "/tmp/panel";
/** Who installs a package by its ending: the image of a desktop of that system's, which goes by what it is made of, the locker of its own, and how it is told of an authority, of a package and of the version it has. */
const SYSTEMS = {
  ".deb": {
    async built() {
      const [machine] = (await imageOf("--target", "app", PLATFORM)).split("\n");
      // Docker takes an image to build from by a name alone.
      const name = `cyfr-prism-platform:${machine.slice("sha256:".length, 23)}`;
      await run("docker", ["tag", machine, name]);
      return imageOf("--build-arg", `MACHINE=${name}`, HERE);
    },
    locker: "xss-lock",
    believes: "cp /tls/root.crt /usr/local/share/ca-certificates/proof.crt && update-ca-certificates",
    installs: "dpkg --install",
    version: "dpkg-query --show --showformat '${Version}' cyfr",
  },
  ".rpm": {
    built: () => imageOf("--build-context", `platform=${PLATFORM}`, "--file", join(HERE, "fedora.Dockerfile"), HERE),
    locker: "xfce4-screensaver",
    believes: "cp /tls/root.crt /etc/pki/ca-trust/source/anchors/proof.crt && update-ca-trust",
    // Each way, over a newer one and over itself. rpm asks for a signature that
    // no package for Linux has; dnf does not, by which a person installs it
    // (`apps/prism/package/linux/check.sh`) and updates it here.
    installs: "rpm --upgrade --force --nosignature",
    version: "rpm --query --queryformat '%{VERSION}' cyfr",
  },
};

/** The image of the desktop at which a package of this ending is installed. */
export const built = (ending) => SYSTEMS[ending].built();

/** Begins it all: two homes of one person's, neither of which knows of the other, or one where that is enough (`alone`), the account pages at the name `accounts`, and the desktop. */
export async function begin({ accounts, packages, pictures, keeps, screen, alone = false }) {
  const system = SYSTEMS[extname(packages[0])];
  const image = await system.built();
  const homes = [];
  /** What GitHub has, for `releases.mjs`, and what it was asked for. */
  const releases = {};
  let desk;
  /** Ends it all, unless it failed and is to be kept. */
  async function ends(isFailed) {
    await desk?.leaves();
    if (releases.folder) await rm(releases.folder, { recursive: true, force: true });
    for (const { name, remove } of homes) {
      if (isFailed && keeps) console.error(keeping(name));
      else await remove();
    }
  }
  try {
    homes.push(await stack({ kept: keeps, directory: accounts }));
    const [home] = homes;
    if (!alone) homes.push(await stack({ kept: keeps, host: "work.test", id: "ponmlkjihgfedcba", directory: accounts, authority: home.authority }));
    const [, work] = homes;
    const pages = `${home.name}-accounts`;
    await run("docker", ["run", "--detach", "--name", pages, ...home.beside, "--network-alias", accounts, ...laid(join(ROOT, "web/account/dist"), "/pages"), ...laid(join(ROOT, "tests/registry-stand-in/standin.py"), "/standin.py"),
      "--entrypoint", "python3", image, "-I", "/standin.py", "--address", "0.0.0.0", "--port", 443, "--state", "/tmp/state", "--ready-file", "/tmp/ready",
      "--origin", `https://${accounts}`, "--directory", `https://${accounts}`, "--pages", "/pages", "--tls", "/tls/tls.crt", "/tls/tls.key"]);
    await work?.joins(pages, accounts);
    // GitHub, as far as the app asks it for a newer release.
    releases.folder = await mkdtemp(join(tmpdir(), `${process.env.PROOF_RUN_PREFIX ?? ""}cyfr-releases-`));
    await chmod(releases.folder, 0o755);
    const github = `${home.name}-github`;
    releases.asked = () => text(run("docker", ["logs", github]));
    await run("docker", ["run", "--detach", "--name", github, ...home.beside, ...GITHUB.flatMap((name) => ["--network-alias", name]), ...laid(join(HERE, "releases.mjs"), "/releases.mjs"), ...laid(releases.folder, "/releases"),
      partImage(), "node", "/releases.mjs", "/tls", "/releases"]);
    desk = await desktop({ home, work, system, image, packages, pictures, screen, releases });
    /** The account service, which is out of reach for a while. */
    const service = {
      stops: () => run("docker", ["kill", pages]),
      async goes() {
        await run("docker", ["start", pages]);
        await until("the account service", () => desk.asks(`https://${accounts}/`).then(() => true, () => false));
      },
    };
    return { home, work, desk, service, ends };
  } catch (why) {
    await ends(true);
    throw why;
  }
}

/**
 * Starts a desktop of `image`, which is `system`'s, beside both homes, and seats its person.
 * `packages` are laid where they can be installed from, each under its own
 * name, and a picture of the screen goes to the folder `pictures` whenever one
 * is taken. `screen` says which kind it has.
 */
async function desktop({ home, work, system, image, packages, pictures, screen: kind, releases }) {
  const name = `${home.name}-desk`;
  const inside = (file) => `/packages/${basename(file)}`;
  // Its systemd keeps the container's own cgroups, for which it may mount. The
  // machine's switch for sleep and its terminals are laid over, so that nothing
  // asked in there is asked of this machine: it finds a switch that says that
  // it can sleep, and is a file.
  const over = await mkdtemp(join(tmpdir(), `${process.env.PROOF_RUN_PREFIX ?? ""}cyfr-desk-`));
  await writeFile(join(over, "sleeps"), "freeze mem\n");
  // Of the tasks that the container may have, its systemd gives 15 in a hundred
  // to a program and 33 to its person. A browser has more threads the more
  // processors there are: of 16, some hundreds.
  await run("docker", ["run", "--detach", "--name", name, "--user", "root", ...home.beside, "--memory", "4g", "--pids-limit", 20_000, "--shm-size", "1g",
    "--cap-add", "SYS_ADMIN", "--cap-add", "NET_ADMIN", "--security-opt", "apparmor=unconfined", "--security-opt", "seccomp=unconfined",
    "--security-opt", "systempaths=unconfined", "--cgroupns", "private",
    "--tmpfs", "/run", "--tmpfs", "/tmp", "--tmpfs", "/sys/devices/virtual/tty", "--volume", `${join(over, "sleeps")}:/sys/power/state`, "--env", "container=docker",
    ...laid("/opt/google/chrome", "/opt/google/chrome"), ...packages.flatMap((file) => laid(file, inside(file))), image]);
  await work?.joins(name);
  const root = (script) => run("docker", ["exec", name, "timeout", 60, "sh", "-ec", script]);
  /** Has the desktop's person run `command`, in their own session. */
  const ada = (...command) => run("docker", ["exec", name, "systemd-run", "--quiet", "--user", "--machine=ada@.host", "--collect", ...command]);
  let hands;
  let done = Promise.resolve();
  /** One thing its person does, by hand or with their eyes, which fails with what they never saw. */
  function hand(...does) {
    const comes = done.then(async () => {
      hands.stdin.write(`${JSON.stringify(does)}\n`);
      const { value, done: isGone } = await hands.answers.next();
      if (isGone) throw new Error(`${does[0]}: there is no hand any more`);
      const { never, did } = JSON.parse(value);
      if (never) throw new Error(`${does[0]}: never: ${never}`);
      return did;
    });
    done = comes.catch(() => {});
    return noted(byHand(does), HAND_MS, comes);
  }
  const isRunning = async () => (await running()) !== "";
  const tabs = new Set();
  let pictured = 0;

  // It believes the proof's authority as a computer does that has it in its
  // system's store, and its browser by its own rule for that. The engine shuts
  // its pages in only where it takes itself to be in no container.
  await root(`
    rm -f /.dockerenv
    { ${system.believes}; } >/dev/null 2>&1
    mkdir -p /etc/opt/chrome/policies/managed
    printf '{"CACertificates":["%s"]}' "$(grep -v CERTIFICATE /tls/root.crt | tr -d '\\n')" >/etc/opt/chrome/policies/managed/proof.json
    until systemctl is-system-running --wait >/dev/null 2>&1; do sleep 0.1; done
    SCREEN=/${kind}.sh /seated.sh true`);
  await ada("--unit=devtools", "socat", "TCP-LISTEN:9223,fork,reuseaddr", "TCP:127.0.0.1:9222");
  hands = spawn("docker", ["exec", "--interactive", name, "systemd-run", "--quiet", "--user", "--machine=ada@.host", "--collect", "--pipe", "--wait", "python3", "/hand.py"], { stdio: ["pipe", "pipe", "inherit"] });
  hands.answers = createInterface({ input: hands.stdout })[Symbol.asyncIterator]();
  // Whoever reads the screen is there before any program that is read.
  await hand("shows", "prism");
  // Where a browser saves files, as a desktop has it.
  await ada("--pipe", "--wait", "sh", "-c", `mkdir -p ~/Downloads ~/.config && echo 'XDG_DOWNLOAD_DIR="$HOME/Downloads"' >~/.config/user-dirs.dirs`);
  let desk;
  /** The desktop has no panel until it begins one. */
  const panel = {
    async begins() {
      await ada("--unit=panel", "python3", "/panel.py", PANEL);
      await until("the panel", async () => (await text(root(`test -e ${PANEL} && echo there || true`))) === "there");
    },
    ends: () => ada("--pipe", "--wait", "sh", "-c", `systemctl --user stop panel && rm ${PANEL}`),
    /** What it shows of the app now: its picture, and the lines of its menu. */
    now: async () => (await text(root(`cat ${PANEL}`))).split("\n").filter(Boolean).map((line) => JSON.parse(line)).at(-1),
    presses: async () => ada("--pipe", "--wait", "busctl", "--user", "call", "org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher", "test.Panel", "Press", "s", await screen.press()),
    chooses: async (line) => ada("--pipe", "--wait", "busctl", "--user", "call", "org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher", "test.Panel", "Choose", "ss", line, await screen.press()),
  };
  const running = () => text(run("docker", ["exec", name, "pgrep", "-x", "prism"], { check: false }));
  /** By which unit the app is started. One that runs has its own, in which whatever it starts in its place goes on, as in a desktop's scope. */
  const unit = async () => [`--unit=${(await running()) === "" ? "prism" : "again"}`, "--property=KillMode=process"];
  const screen = await screens[kind]({ name, root, ada, text, hand, unit, locker: system.locker });
  const notices = await shown({ root, ada, text });
  desk = {
    releases,
    panel,
    process: running,
    /** The system puts a newer app where the one is that runs. */
    replaces: () => root("cp /usr/bin/prism /usr/bin/prism.newer && mv /usr/bin/prism.newer /usr/bin/prism"),
    /** The desktop hands the app a link of its own, as it does for any program. */
    hands: (link) => ada("xdg-open", link),
    /** Which version the system says is installed. What follows a hyphen in a release's stands behind a tilde there. */
    version: async () => (await text(root(system.version))).replace("~", "-"),
    /** The app tells them by which command the system installs what it fetched. They run that very one, say yes to what it asks, and open the app again. */
    async updates() {
      await desk.sees(SAYS.install);
      const [, command] = /^paragraph: (sudo (?:apt|dnf) install \S+)$/m.exec(await desk.shows());
      await desk.picture("the-command");
      await pages(desk).leaves();
      await desk.closes();
      await ada("--pipe", "--wait", "--setenv=DEBIAN_FRONTEND=noninteractive", "sh", "-ec", `yes | ${command}`);
      await desk.opens();
    },
    /** Installs a package as the system does, over the one that is there. */
    installs: (file) => root(`${system.installs} ${inside(file)} >/tmp/installed 2>&1 || { cat /tmp/installed >&2; exit 1; }`),
    sees: (what, of = "prism") => hand("sees", of, what),
    presses: (role, called, of = "prism") => hand("presses", of, role, called),
    /** Has it pressed by no hand, as a screen reader has it. */
    acts: (role, called) => hand("acts", "prism", role, called),
    types: (role, called, words) => hand("types", "prism", role, called, words),
    /** Answers the card that stands with `label`, once its end has been read. */
    async answers(label) {
      await hand("scrolls", "prism");
      await desk.presses("button", label);
    },
    shows: () => hand("shows", "prism"),
    /** Where what is called so begins, and how wide and how high it is drawn. */
    measures: (role, called) => hand("measures", "prism", role, called),
    /** Puts a file into their own folder, and says where it is. */
    async saves(called, bytes) {
      const file = `/home/ada/${called}`;
      await run("docker", ["exec", "--interactive", "--user", "ada", name, "sh", "-c", 'cat >"$1"', "sh", file], { input: bytes });
      return file;
    },
    /** They look into their own folder in the window for files, and take the file there. */
    async picks(file) {
      await desk.presses("label", "Home");
      await desk.presses("table cell", basename(file));
      await desk.picture("a-file-is-picked");
      await desk.presses("button", "Open");
    },
    /** Types `text`, wherever it goes. */
    writes: (text) => hand("writes", text),
    /** Keys pressed, wherever they go. */
    keys: (...names) => hand("keys", ...names),
    /** Nobody's press starts it, so it takes the keyboard from no other program: they go to its window themselves, unless the screen is locked. */
    async starts() {
      await ada(...(await unit()), ...screen.unasked, "/usr/bin/prism");
      if (!(await screen.isLocked?.())) await screen.activates();
    },
    async closesWindow() {
      // They go to its window, which has not the keyboard where it opened under the locker.
      await screen.activates();
      await desk.keys("alt+F4");
    },
    async ticks(entry) {
      await desk.presses("menu", "CYFR");
      await desk.presses("check menu item", entry);
    },
    async closes() {
      await desk.closesWindow();
      await until("the app's end", async () => !(await isRunning()));
    },
    /** Has their browser go to `address`. */
    browses: (address) => ada("xdg-open", address),
    /** Has the desktop itself ask for `address`, which finds and believes it as the app's engine does. */
    asks: (address) => ada("--pipe", "--wait", "curl", "--silent", "--show-error", address),
    /** Says to the system's own question that it is them. */
    async isThere() {
      await desk.sees("To sign what CYFR shows you, confirm that it is you", "polkit");
      await desk.picture("is-it-you");
      await hand("writes", "lovelace");
      await desk.presses("button", "Authenticate", "polkit");
    },
    /** Calls the system's own question off. */
    callsOff: () => desk.presses("button", "Cancel", "polkit"),
    /** Whether the system asks them whether it is them. */
    isAsked: async () => (await hand("shows", "polkit")).includes("To sign what CYFR shows you"),

    // ── from outside ──────────────────────────────────────────
    /** How many connections stand between the desktop and `host`. */
    async sockets(host) {
      return Number(await text(root(`
        at=$(getent ahostsv4 ${host} | head -1 | cut -d ' ' -f 1)
        peer=$(printf '%s\\n' "$at" | awk -F. '{printf "%02X%02X%02X%02X:01BB", $4, $3, $2, $1}')
        awk -v peer="$peer" '$3 == peer && $4 == "01"' /proc/net/tcp | wc -l`)));
    },
    /** Of each page's process of the app's, what does not hold it: namespaces that are not its own, or a filter of system calls that is not there. */
    async walls() {
      const said = await text(root(`
        app=$(pgrep -o -x prism || true)
        for page in $(pgrep -x WebKitWebProces || true); do
          for space in mnt net pid user; do
            its=$(runuser -u ada -- readlink /proc/$page/ns/$space)
            [ "$its" != "$(runuser -u ada -- readlink /proc/$app/ns/$space)" ] || printf '%s ' $space
          done
          grep -qx 'Seccomp:[[:space:]]*2' /proc/$page/status || printf 'system calls'
          echo .
        done`));
      return said.split("\n").filter(Boolean).map((its) => its.slice(0, -1).trim());
    },
    /** They open the list of licences from the app's menu, in what their desktop opens a text with, and go back to the app. */
    async opensLicences() {
      await desk.presses("menu", "CYFR");
      await desk.presses("menu item", "Licences");
      const { page } = await desk.tab(/^file:\/\/\/usr\/share\/cyfr\/licences\.txt$/);
      await page.waitFor(/^file:/, "the parts", () => /^tauri \S+: /m.test(document.body.innerText));
      await desk.picture("licences");
      await screen.activates();
    },
    /** What the system says is at `address`. */
    reads: (address) => text(ada("--pipe", "--wait", "curl", "--silent", "--show-error", "--fail", address)),
    /** The files of its person's that have `words` in them. */
    holding: (words) => text(root(`grep -rlaF -- '${words}' /home/ada || true`)),
    /** The files its person has, by name. */
    files: () => text(root("find /home/ada -type f -name 'taken*'")),

    async picture(called) {
      const file = `${String(++pictured).padStart(2, "0")}-${called}.png`;
      const { stdout } = await ada("--pipe", "--wait", ...screen.pictures);
      await writeFile(join(pictures, file), stdout);
    },
    /** The browser's page at an address matching `where`, with the passkeys `credentials`. */
    async tab(where, credentials = []) {
      const [at] = (await text(run("docker", ["inspect", "--format", "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}", name]))).split(" ");
      const page = await until("the browser's DevTools", () => theirs(`${at}:9223`, where).catch((why) => (String(why).includes("fetch failed") ? undefined : Promise.reject(why))), OPEN_MS);
      tabs.add(page);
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
    },
    /** The page that the app had the system's browser open. */
    signsIn: (where, credentials) => desk.tab(where, credentials),
    /** The browser came in front with its page. It asks whether to open the app, and they say yes. Where it hands on no press the app is not in front: the desktop has what `tells` them, and they go there. */
    async comesBack(_, tells) {
      await desk.presses("button", "Open CYFR", "Google Chrome");
      if (screen.isHandedOn) return;
      await hears(desk, tells);
      await screen.activates();
    },
    isHandedOn: screen.isHandedOn,
    putsAway: screen.putsAway,
    /** They put the app away, and quit it by its picture's menu. */
    async quitsFromAway() {
      await screen.goesAway();
      await panel.chooses("Quit CYFR");
    },
    notices,
    /** They go to a program's window, as by a desktop's list of windows. */
    goesToApp: () => screen.activates(),
    goesToBrowser: () => screen.activates("google-chrome"),
    isRunning,
    /** Whose window is in front, and whose lies where they pressed last. */
    before: () => hand("before"),
    /** What the app itself said, for whoever looks into a failure. */
    async log() {
      const unit = text(run("docker", ["exec", name, "journalctl", "--no-pager", "--lines", "40", "--output", "short-precise", "_SYSTEMD_USER_UNIT=prism.service", "+", "USER_UNIT=prism.service"], { check: false }));
      return [await screen.said?.(), await unit].filter(Boolean).join("\n");
    },
    async leaves() {
      hands.stdin.end();
      for (const page of tabs) await page.close();
      await rm(over, { recursive: true, force: true });
    },
  };
  return Object.assign(desk, screen.has);
}
