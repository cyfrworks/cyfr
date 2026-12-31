// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Linux, for proof.mjs: a desktop in a container, with a login manager, a
// keyring, polkit and a screen of its own (`apps/prism/platform/proof/linux`),
// its person seated at it, and beside it the homes and the account pages
// (`slice-proof/stack.mjs`). What the desktop answers to is what proof.mjs asks
// of any system's.
//
// The app is asked nothing but by the mouse and the keyboard, and what it shows
// is read as a screen reader reads it (`hand.py`). The screen is locked by a
// locker that the login manager asks to, and opened by its person's password.
// Beside that the desktop is looked at from outside: which windows came to be on its screen, and which
// sockets lead out of it.

import { spawn } from "node:child_process";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

import { theirs, until } from "../../web/prism/test/browser.mjs";
import { keeping, run, stack } from "../slice-proof/stack.mjs";

const HERE = fileURLToPath(new URL(".", import.meta.url));
const ROOT = join(HERE, "../..");
const text = async (done) => (await done).stdout.toString().trim();
/** Lays what is at `from` on this machine into a container, to be read there at `to`. */
const laid = (from, to) => ["--mount", `type=bind,src=${from},dst=${to},readonly`];

/** Builds the desktop's image, which goes by what it is made of. */
async function built() {
  const [machine] = (await text(run("docker", ["build", "--quiet", "--target", "app", join(ROOT, "apps/prism/platform/proof/linux")]))).split("\n");
  // Docker takes an image to build from by a name alone.
  const name = `cyfr-prism-platform:${machine.slice("sha256:".length, 23)}`;
  await run("docker", ["tag", machine, name]);
  return text(run("docker", ["build", "--quiet", "--build-arg", `MACHINE=${name}`, HERE]));
}

/** Begins it all: two homes of one person's, neither of which knows of the other, the account pages at the name `accounts`, and the desktop. */
export async function begin({ accounts, packages, pictures, keeps }) {
  const image = await built();
  const homes = [];
  let desk;
  /** Ends it all, unless it failed and is to be kept. */
  async function ends(isFailed) {
    await desk?.leaves();
    for (const { name, remove } of homes) {
      if (isFailed && keeps) console.error(keeping(name));
      else await remove();
    }
  }
  try {
    homes.push(await stack({ kept: keeps, directory: accounts }));
    const [home] = homes;
    homes.push(await stack({ kept: keeps, host: "work.test", id: "ponmlkjihgfedcba", directory: accounts, authority: home.authority }));
    const [, work] = homes;
    const pages = `${home.name}-accounts`;
    await run("docker", ["run", "--detach", "--name", pages, ...home.beside, "--network-alias", accounts, ...laid(join(ROOT, "web/account/dist"), "/pages"), ...laid(join(ROOT, "tests/registry-stand-in/standin.py"), "/standin.py"),
      "--entrypoint", "python3", image, "-I", "/standin.py", "--address", "0.0.0.0", "--port", 443, "--state", "/tmp/state", "--ready-file", "/tmp/ready",
      "--origin", `https://${accounts}`, "--directory", `https://${accounts}`, "--pages", "/pages", "--tls", "/tls/tls.crt", "/tls/tls.key"]);
    await work.joins(pages, accounts);
    desk = await desktop({ home, work, image, packages, pictures });
    return { home, work, desk, ends };
  } catch (why) {
    await ends(true);
    throw why;
  }
}

/**
 * Starts a desktop of `image` beside both homes, and seats its person.
 * `packages` are laid where they can be installed from, each under its own
 * name, and a picture of the screen goes to the folder `pictures` whenever one
 * is taken.
 */
async function desktop({ home, work, image, packages, pictures }) {
  const name = `${home.name}-desk`;
  const inside = (file) => `/packages/${basename(file)}`;
  // Its systemd keeps the container's own cgroups, for which it may mount. The
  // machine's switch for sleep and its terminals are laid over, so that nothing
  // asked in there is asked of this machine: it finds a switch that says that
  // it can sleep, and is a file.
  const over = await mkdtemp(join(tmpdir(), "cyfr-desk-"));
  await writeFile(join(over, "sleeps"), "freeze mem\n");
  await run("docker", ["run", "--detach", "--name", name, "--user", "root", ...home.beside, "--memory", "4g", "--pids-limit", 2000, "--shm-size", "1g",
    "--cap-add", "SYS_ADMIN", "--cap-add", "NET_ADMIN", "--security-opt", "apparmor=unconfined", "--security-opt", "seccomp=unconfined",
    "--security-opt", "systempaths=unconfined", "--cgroupns", "private",
    "--tmpfs", "/run", "--tmpfs", "/tmp", "--tmpfs", "/sys/devices/virtual/tty", "--volume", `${join(over, "sleeps")}:/sys/power/state`, "--env", "container=docker",
    ...laid("/opt/google/chrome", "/opt/google/chrome"), ...packages.flatMap((file) => laid(file, inside(file))), image]);
  await work.joins(name);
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
    return comes;
  }
  const app = async () => text(run("docker", ["exec", name, "pgrep", "-x", "prism"], { check: false }));
  /** Whether the login manager was told by their locker that the session is locked. */
  const isLocked = async () => (await text(root(`loginctl show-session ${session} --property LockedHint --value`))) === "yes";
  const pages = new Set();
  let pictured = 0;

  // It believes the proof's authority as a computer does that has it in its
  // system's store, and its browser by its own rule for that. The engine shuts
  // its pages in only where it takes itself to be in no container.
  await root(`
    rm -f /.dockerenv
    cp /tls/root.crt /usr/local/share/ca-certificates/proof.crt && update-ca-certificates >/dev/null 2>&1
    mkdir -p /etc/opt/chrome/policies/managed
    printf '{"CACertificates":["%s"]}' "$(grep -v CERTIFICATE /tls/root.crt | tr -d '\\n')" >/etc/opt/chrome/policies/managed/proof.json
    until systemctl is-system-running --wait >/dev/null 2>&1; do sleep 0.1; done
    /seated.sh true`);
  const session = await text(root("loginctl show-user ada --property Display --value"));
  await ada("--unit=windows", "openbox");
  await ada("--unit=locker", "xss-lock", `--session=${session}`, "--", "i3lock", "--nofork");
  await ada("--unit=devtools", "socat", "TCP-LISTEN:9223,fork,reuseaddr", "TCP:127.0.0.1:9222");
  hands = spawn("docker", ["exec", "--interactive", name, "systemd-run", "--quiet", "--user", "--machine=ada@.host", "--collect", "--pipe", "--wait", "python3", "/hand.py"], { stdio: ["pipe", "pipe", "inherit"] });
  hands.answers = createInterface({ input: hands.stdout })[Symbol.asyncIterator]();
  // Where a browser saves files, as a desktop has it.
  await ada("--pipe", "--wait", "sh", "-c", `mkdir -p ~/Downloads ~/.config && echo 'XDG_DOWNLOAD_DIR="$HOME/Downloads"' >~/.config/user-dirs.dirs`);
  // Every window that comes to be on the screen, whoever's it is and however short.
  await ada("--unit=screen-watch", "sh", "-c", "exec xev -root -event substructure >/tmp/screen");

  /** They go to the app's window, as by a desktop's list of windows, once it is there to go to. */
  const activates = () => until("the app's window", async () => {
    const went = await run("docker", ["exec", name, "runuser", "-u", "ada", "--", "env", "DISPLAY=:7", "timeout", 1, "xdotool", "search", "--onlyvisible", "--class", "^prism$", "windowactivate", "--sync"], { check: false });
    return went.code === 0;
  });
  const desk = {
    /** Installs a package as the system does, over the one that is there. */
    installs: (file) => root(`dpkg --install ${inside(file)} >/tmp/installed 2>&1 || { cat /tmp/installed >&2; exit 1; }`),
    sees: (what, of = "prism") => hand("sees", of, what),
    presses: (role, called, of = "prism") => hand("presses", of, role, called),
    types: (role, called, words) => hand("types", "prism", role, called, words),
    /** Answers the card that stands with `label`, once its end has been read. */
    async answers(label) {
      await hand("scrolls", "prism");
      await desk.presses("button", label);
    },
    shows: () => hand("shows", "prism"),
    /** The locker is one more window, and what is behind it can be read. A Mac and Windows show nothing of a locked session to anybody. */
    isReadLocked: true,
    /** Keys pressed, wherever they go. */
    keys: (...names) => hand("keys", ...names),
    /** They open it in a menu, which says when they pressed, by the clock of the desktop's. */
    async opens() {
      const pressed = await text(run("docker", ["exec", name, "python3", "-c", "import time; print(time.monotonic_ns() // 1000000 % 2**32)"]));
      await ada("--unit=prism", `--setenv=DESKTOP_STARTUP_ID=proof_TIME${pressed}`, "/usr/bin/prism");
    },
    /** Nobody's press starts it, so it takes the keyboard from no other program: they go to its window themselves, unless the screen is locked. */
    async starts() {
      await ada("--unit=prism", "/usr/bin/prism");
      if (!(await isLocked())) await activates();
    },
    async closes() {
      // They go to its window, which has not the keyboard where it opened under the locker.
      await activates();
      await desk.keys("alt+F4");
      await until("the app's end", async () => (await app()) === "");
    },
    /** Has their browser go to `address`. */
    browses: (address) => ada("xdg-open", address),
    /** Says to the system's own question that it is them. */
    async isThere() {
      await desk.sees("To sign what CYFR shows you, confirm that it is you", "polkit");
      await desk.picture("is-it-you");
      await hand("writes", "lovelace");
      await desk.presses("button", "Authenticate", "polkit");
    },
    /** Whether the system asks them whether it is them. */
    isAsked: async () => (await hand("shows", "polkit")).includes("To sign what CYFR shows you"),

    // ── its lock ──────────────────────────────────────────────
    /** Their session is asked to lock, as by the key for it, and their locker stands over the screen. */
    async locks() {
      await root(`loginctl lock-session ${session}`);
      await until("the locker", isLocked);
    },
    /** It sleeps, and is woken a second later, with the locker over the screen. */
    async sleeps() {
      await root("systemctl suspend");
      await until("the locker", isLocked);
    },
    /** They open it by their password. */
    async unlocks() {
      await hand("writes", "lovelace");
      await hand("keys", "Return");
      await until("the end of the locker", async () => !(await isLocked()));
    },

    // ── from outside ──────────────────────────────────────────
    /** How many connections stand between the desktop and `host`. */
    async sockets(host) {
      return Number(await text(root(`
        at=$(getent ahostsv4 ${host} | head -1 | cut -d ' ' -f 1)
        peer=$(printf '%s\\n' "$at" | awk -F. '{printf "%02X%02X%02X%02X:01BB", $4, $3, $2, $1}')
        awk -v peer="$peer" '$3 == peer && $4 == "01"' /proc/net/tcp | wc -l`)));
    },
    /** The windows that have come to be on the screen so far, each as often as it did, by what it is called. */
    async windows() {
      const said = await text(root(`
        sed -n '/^MapNotify/{n;s/.* window \\(0x[0-9a-f]*\\), override.*/\\1/p}' /tmp/screen | while read -r id; do
          runuser -u ada -- env DISPLAY=:7 xwininfo -id "$id" 2>/dev/null | sed -n 's/^xwininfo: Window id: 0x[0-9a-f]* //p' | grep . || echo gone
        done`));
      return said.split("\n").filter(Boolean);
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
    /** The files its person has, by name. */
    files: () => text(root("find /home/ada -type f -name 'taken*'")),

    async picture(called) {
      const file = `${String(++pictured).padStart(2, "0")}-${called}.png`;
      const { stdout } = await ada("--pipe", "--wait", "import", "-window", "root", "png:-");
      await writeFile(join(pictures, file), stdout);
    },
    /** The browser's page at an address matching `where`, with the passkeys `credentials`. */
    async tab(where, credentials = []) {
      const [at] = (await text(run("docker", ["inspect", "--format", "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}", name]))).split(" ");
      const page = await until("the browser's DevTools", () => theirs(`${at}:9223`, where).catch((why) => (String(why).includes("fetch failed") ? undefined : Promise.reject(why))));
      pages.add(page);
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
    /** The browser asks whether to open the app, and they say yes. Chrome hands on no press where the desktop is X11's, so the app is not in front: they go there, as by a desktop's list of windows. */
    async comesBack() {
      await desk.presses("button", "Open CYFR", "Google Chrome");
      await activates();
    },
    /** What the app itself said, for whoever looks into a failure. */
    log: () => text(run("docker", ["exec", name, "journalctl", "--no-pager", "--lines", "40", "--output", "cat", "_SYSTEMD_USER_UNIT=prism.service"], { check: false })),
    async leaves() {
      hands.stdin.end();
      for (const page of pages) await page.close();
      await rm(over, { recursive: true, force: true });
    },
  };
  return desk;
}
