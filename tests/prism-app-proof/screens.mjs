// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What linux.mjs asks of the desktop's screen, for each kind there is: how its
// person comes to a window and has the app opened, how a picture is taken, and
// every window that came to be on it, whoever's it is and however short. Each is
// begun with what the desktop has: `ada` runs a program of its person's, `root`
// a script of the system's, and `hand` is `hand.py`. What an entry `has` is the
// desk's own.

import { APP } from "./app.mjs";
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
export async function x11({ name, root, ada, text, hand, unit, locker: kind }) {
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
    /** Chrome hands on no press where the desktop is X11's, so the app is not in front as its link comes. */
    isHandedOn: false,
    /** They go to the app's window, or that of `program`, as by a desktop's list of windows, once it is there to go to. The program may hand the keyboard on to another of its own, as the app does where it asks something. What it says beside the mouse is a window to the screen too, which takes no keyboard. */
    activates: (program = APP) => until(`the window of ${program}`, async () => {
      const goes = 'all=$(xdotool search --onlyvisible --class "$1") && for it in $all; do xdotool windowactivate "$it" && sleep 0.2 && echo "$all" | grep -qx "$(xdotool getactivewindow)" && exit 0; done; exit 1';
      const went = await run("docker", ["exec", name, "runuser", "-u", "ada", "--", "env", "DISPLAY=:7", "timeout", 2, "sh", "-c", goes, "sh", `^${program.replaceAll(".", "\\.")}$`], { check: false });
      return went.code === 0;
    }),
    /** A press at a panel, which hands on none where the desktop is X11's, as KDE's does there. */
    press: async () => "",
    /** They put its window away, as by the button for it. */
    goesAway: () => ada("--pipe", "--wait", "sh", "-c", `xdotool search --onlyvisible --class '^${APP.replaceAll(".", "\\.")}$' windowminimize && sleep 1`),
    has: {
      /** They open it in a menu, which says when they pressed, by the clock of the desktop's. */
      async opens() {
        const pressed = await text(run("docker", ["exec", name, "python3", "-c", "import time; print(time.monotonic_ns() // 1000000 % 2**32)"]));
        await ada(...(await unit()), `--setenv=DESKTOP_STARTUP_ID=proof_TIME${pressed}`, "/usr/bin/prism");
      },
      async windows() {
        const said = await text(root(`
          sed -n '/^MapNotify/{n;s/.* window \\(0x[0-9a-f]*\\), override.*/\\1/p}' /tmp/screen | while read -r id; do
            runuser -u ada -- env DISPLAY=:7 xwininfo -id "$id" 2>/dev/null | sed -n 's/^xwininfo: Window id: 0x[0-9a-f]* //p' | grep . || echo gone
          done`));
        return said.split("\n").filter(Boolean);
      },
      /** How large the picture is that each window of the app's hands the desktop for its title and for its lists of windows, or that it hands on none. */
      async icons() {
        const said = await text(ada("--pipe", "--wait", "sh", "-c", `
          for it in $(xprop -root _NET_CLIENT_LIST | grep -o '0x[0-9a-f]*'); do
            xprop -id "$it" WM_CLASS | grep -qF '"${APP}"' || continue
            xprop -id "$it" -f _NET_WM_ICON 32c ' $0 x $1\\n' _NET_WM_ICON | grep -o '[0-9]* x [0-9]*$' || echo none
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
export async function wayland({ root, ada, text, unit }) {
  const said = "/tmp/prism.said";
  const PRESS = "/tmp/press";
  const unasked = ["--setenv=WAYLAND_DEBUG=client", `--property=StandardError=append:${said}`];
  await ada("--unit=screen-watch", "sh", "-c", `exec swaymsg --type subscribe --monitor '["window"]' >/tmp/screen`);
  const told = async (what) => JSON.parse(await text(ada("--pipe", "--wait", "swaymsg", "--raw", "--type", what)));
  /** The windows of `program`, the last that was used first. */
  async function its(program) {
    const all = [await told("get_tree")];
    for (const { nodes, floating_nodes: over } of all) all.push(...nodes, ...over);
    return all.filter(({ app_id: whose }) => whose === program).reverse();
  }
  const screen = {
    unasked,
    pictures: ["grim", "-"],
    /** What the app itself said, without what its library says for `windows`. */
    said: () => text(root(`grep -v '^\\[' ${said} | tail -40 || true`)),
    /** How often the app had a window of its put away. This desktop hears that and does nothing. */
    putsAway: async () => Number(await text(root(`grep -c 'xdg_toplevel[@#][0-9]*\\.set_minimized(' ${said} || true`))),
    /** Chrome hands on the press that it has, by which the app comes in front as its link does. */
    isHandedOn: true,
    /** They go to the app's window, or that of `program`, as by a desktop's list of windows, once it is there to go to. */
    async activates(program = APP) {
      const [window] = await until(`the window of ${program}`, async () => ((all) => all.length > 0 && all)(await its(program)));
      await ada("--pipe", "--wait", "swaymsg", `[con_id=${window.id}] focus`);
    },
    /** A press at a panel, as the desktop hands it on. */
    async press() {
      await ada("--pipe", "--wait", "swaymsg", "exec", `printenv XDG_ACTIVATION_TOKEN >${PRESS}`);
      return until("the press", () => text(root(`test -s ${PRESS} && cat ${PRESS} && rm ${PRESS} || true`)));
    },
    /** This desktop puts no window away: they go to another program. */
    goesAway: () => screen.activates("google-chrome"),
    has: {
      /** They open it by a key of the desktop's, which hands it the right to the front. */
      opens: async () => ada("--pipe", "--wait", "swaymsg", "exec", `systemd-run --quiet --user --collect ${(await unit()).join(" ")} --setenv=XDG_ACTIVATION_TOKEN ${unasked.join(" ")} /usr/bin/prism`),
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
  return screen;
}
