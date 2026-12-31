// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What linux.mjs asks of the desktop's screen, for each kind there is: how its
// person comes to a window and has the app opened, how a picture is taken, and
// every window that came to be on it, whoever's it is and however short. Each is
// begun with what the desktop has: `ada` runs a program of its person's, `root`
// a script of the system's, and `hand` is `hand.py`. What an entry `has` is the
// desk's own.

import { until } from "../../web/prism/test/browser.mjs";
import { run } from "../slice-proof/stack.mjs";

/** An X server, with openbox for its windows and i3lock for its lock. */
export async function x11({ name, root, ada, text, hand }) {
  const session = await text(root("loginctl show-user ada --property Display --value"));
  await ada("--unit=windows", "openbox");
  await ada("--unit=locker", "xss-lock", `--session=${session}`, "--", "i3lock", "--nofork");
  await ada("--unit=screen-watch", "sh", "-c", "exec xev -root -event substructure >/tmp/screen");
  /** Whether the login manager was told by their locker that the session is locked. */
  const isLocked = async () => (await text(root(`loginctl show-session ${session} --property LockedHint --value`))) === "yes";
  return {
    isLocked,
    unasked: [],
    pictures: ["import", "-window", "root", "png:-"],
    /** They go to the app's window, as by a desktop's list of windows, once it is there to go to. */
    activates: () => until("the app's window", async () => {
      const went = await run("docker", ["exec", name, "runuser", "-u", "ada", "--", "env", "DISPLAY=:7", "timeout", 1, "xdotool", "search", "--onlyvisible", "--class", "^prism$", "windowactivate", "--sync"], { check: false });
      return went.code === 0;
    }),
    /** Does what they do in their browser, which came in front as it was asked for its page. */
    atBrowser: (does) => does(),
    has: {
      /** They open it in a menu, which says when they pressed, by the clock of the desktop's. */
      async opens() {
        const pressed = await text(run("docker", ["exec", name, "python3", "-c", "import time; print(time.monotonic_ns() // 1000000 % 2**32)"]));
        await ada("--unit=prism", `--setenv=DESKTOP_STARTUP_ID=proof_TIME${pressed}`, "/usr/bin/prism");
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
    },
  };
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
  /** The windows of the program `its`, the last that was used first. */
  async function windowsOf(its) {
    const all = [await told("get_tree")];
    for (const { nodes, floating_nodes: over } of all) all.push(...nodes, ...over);
    return all.filter(({ app_id: whose }) => whose === its).reverse();
  }
  /** They go to a window of the program `its`, as by a desktop's list of windows, once it is there to go to. */
  async function goesTo(its) {
    const [window] = await until(`a window of ${its}`, async () => ((all) => all.length > 0 && all)(await windowsOf(its)));
    await ada("--pipe", "--wait", "swaymsg", `[con_id=${window.id}] focus`);
  }
  return {
    unasked,
    pictures: ["grim", "-"],
    activates: () => goesTo("prism"),
    /** Does what they do in their browser. No program comes in front here for being asked something, unless whoever asks hands it the right to: they go there, and put it away once it is done. */
    async atBrowser(does) {
      await goesTo("google-chrome");
      await does();
      await ada("--pipe", "--wait", "swaymsg", `[app_id="google-chrome"] move scratchpad`);
    },
    has: {
      /** They open it by a key of the desktop's, which hands it the right to the front. */
      opens: () => ada("--pipe", "--wait", "swaymsg", "exec", `systemd-run --quiet --user --collect --unit=prism --setenv=XDG_ACTIVATION_TOKEN ${unasked.join(" ")} /usr/bin/prism`),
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
