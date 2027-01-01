// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What linux.mjs asks of the desktop's screen, for each kind there is: how its
// person comes to a window and has the app opened, how a picture is taken, and
// every window that came to be on it, whoever's it is and however short. Each is
// begun with what the desktop has: `ada` runs a program of its person's, `root`
// a script of the system's, and `hand` is `hand.py`. What an entry `has` is the
// desk's own.

import assert from "node:assert/strict";

import { SAYS } from "./pages.mjs";
import { until } from "./waits.mjs";
import { run } from "../slice-proof/stack.mjs";

/**
 * The lockers of a desktop: how each is begun for a session, how it is asked to
 * lock, by what it says that it does, and what it wants before a password. The
 * app hears of the one from the login manager, and of the other from itself.
 */
const LOCKERS = {
  "xss-lock": (session, { root, ada, text }) => ({
    begins: () => ada("--unit=locker", "xss-lock", `--session=${session}`, "--", "i3lock", "--nofork"),
    locks: () => root(`loginctl lock-session ${session}`),
    isLocked: async () => (await text(root(`loginctl show-session ${session} --property LockedHint --value`))) === "yes",
    asks: () => {},
  }),
  "xfce4-screensaver": (session, { root, ada, text, hand }) => ({
    begins: () => ada("--unit=locker", `--setenv=XDG_SESSION_ID=${session}`, "xfce4-screensaver"),
    locks: () => ada("--pipe", "--wait", "xfce4-screensaver-command", "--lock"),
    isLocked: async () => (await text(ada("--pipe", "--wait", "busctl", "--user", "call", "org.xfce.ScreenSaver", "/org/xfce/ScreenSaver", "org.xfce.ScreenSaver", "GetActive"))) === "b true",
    /** It asks for the password once somebody is there. */
    async asks() {
      await hand("keys", "shift");
      await until("the locker's question", async () => (await text(root("pgrep -f xfce4-screensaver-dialog || true"))) !== "");
      await new Promise((resolve) => setTimeout(resolve, 1000));
    },
  }),
};

/** An X server, with openbox for its windows and the locker that the desktop has. */
export async function x11({ name, root, ada, text, hand, notices, locker: kind }) {
  const session = await text(root("loginctl show-user ada --property Display --value"));
  await ada("--unit=windows", "openbox");
  const locker = LOCKERS[kind](session, { root, ada, text, hand });
  await locker.begins();
  await ada("--unit=screen-watch", "sh", "-c", "exec xev -root -event substructure >/tmp/screen");
  const { isLocked } = locker;
  const screen = {
    isLocked,
    unasked: [],
    pictures: ["import", "-window", "root", "png:-"],
    /** They go to the app's window, as by a desktop's list of windows, once it is there to go to. */
    activates: () => until("the app's window", async () => {
      const went = await run("docker", ["exec", name, "runuser", "-u", "ada", "--", "env", "DISPLAY=:7", "timeout", 1, "xdotool", "search", "--onlyvisible", "--class", "^prism$", "windowactivate", "--sync"], { check: false });
      return went.code === 0;
    }),
    /**
     * Chrome hands on no press where the desktop is X11's, so the app is not in
     * front as its link comes, and its person hears from the desktop that it is
     * ready, beside the `before` notices there were. They go there, as by a
     * desktop's list of windows, and the notice goes.
     */
    async comesBack(before) {
      const ready = await until("a notice that the app is ready", async () => (await notices.told()).gives[before]);
      assert.deepEqual([ready.title, ready.text], ["CYFR", SAYS.ready]);
      await screen.activates();
      await until("that notice gone", async () => (await notices.told()).takes.includes(ready.number));
    },
    has: {
      /** They open it in a menu, which says when they pressed, by the clock of the desktop's. One more start while it runs is a `unit` of its own. */
      async opens(unit = "prism") {
        const pressed = await text(run("docker", ["exec", name, "python3", "-c", "import time; print(time.monotonic_ns() // 1000000 % 2**32)"]));
        await ada(`--unit=${unit}`, `--setenv=DESKTOP_STARTUP_ID=proof_TIME${pressed}`, "/usr/bin/prism");
      },
      async windows() {
        const said = await text(root(`
          sed -n '/^MapNotify/{n;s/.* window \\(0x[0-9a-f]*\\), override.*/\\1/p}' /tmp/screen | while read -r id; do
            runuser -u ada -- env DISPLAY=:7 xwininfo -id "$id" 2>/dev/null | sed -n 's/^xwininfo: Window id: 0x[0-9a-f]* //p' | grep . || echo gone
          done`));
        return said.split("\n").filter(Boolean);
      },

      /** The locker is one more window, and what stands behind it can be read as ever. */
      isReadLocked: true,
      /** Their session is asked to lock, as by the key for it, and their locker stands over the screen. */
      async locks() {
        await locker.locks();
        await until("the locker", isLocked);
      },
      /** It sleeps, and is woken a second later, with the locker over the screen. */
      async sleeps() {
        await root("systemctl suspend");
        await until("the locker", isLocked);
      },
      /** They open it by their password. */
      async unlocks() {
        await locker.asks();
        await hand("writes", "lovelace");
        await hand("keys", "Return");
        await until("the end of the locker", async () => !(await isLocked()));
      },
    },
  };
  return screen;
}

/**
 * A Wayland compositor, sway. It says which windows came. What a window has open
 * over it, as a list or a menu, is none to it: of the app, its own library says
 * whenever it asks for one.
 */
export async function wayland({ root, ada, text }) {
  const said = "/tmp/prism.said";
  const unasked = ["--setenv=WAYLAND_DEBUG=client", `--property=StandardError=append:${said}`];
  await ada("--unit=screen-watch", "sh", "-c", `exec swaymsg --type subscribe --monitor '["window"]' >/tmp/screen`);
  const told = async (what) => JSON.parse(await text(ada("--pipe", "--wait", "swaymsg", "--raw", "--type", what)));
  /** The app's windows, the last that was used first. */
  async function its() {
    const all = [await told("get_tree")];
    for (const { nodes, floating_nodes: over } of all) all.push(...nodes, ...over);
    return all.filter(({ app_id: whose }) => whose === "prism").reverse();
  }
  return {
    unasked,
    pictures: ["grim", "-"],
    /** What the app itself said, without what its library says for `windows`. */
    said: () => text(root(`grep -v '^\\[' ${said} | tail -40 || true`)),
    /** They go to the app's window, as by a desktop's list of windows, once it is there to go to. */
    async activates() {
      const [window] = await until("the app's window", async () => ((all) => all.length > 0 && all)(await its()));
      await ada("--pipe", "--wait", "swaymsg", `[con_id=${window.id}] focus`);
    },
    has: {
      /** They open it by a key of the desktop's, which hands it the right to the front. One more start while it runs is a `unit` of its own. */
      opens: (unit = "prism") => ada("--pipe", "--wait", "swaymsg", "exec", `systemd-run --quiet --user --collect --unit=${unit} --setenv=XDG_ACTIVATION_TOKEN ${unasked.join(" ")} /usr/bin/prism`),
      async windows() {
        const names = new Map();
        const came = [];
        for (const line of (await text(root("cat /tmp/screen"))).split("\n").filter(Boolean)) {
          const { change, container } = JSON.parse(line);
          if (change === "new") came.push(container.id);
          names.set(container.id, `${container.app_id}: ${container.name ?? names.get(container.id) ?? ""}`);
        }
        const over = Number(await text(root(`cat ${said} 2>/dev/null | grep -c 'xdg_surface[@#][0-9]*\\.get_popup(' || true`)));
        return [...came.map((id) => names.get(id)), ...Array.from({ length: over }, () => "prism: something open over its window")];
      },
    },
  };
}
