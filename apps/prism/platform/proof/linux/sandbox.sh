#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Opens the app as ada's desktop does, and looks from outside at the process of
# its page. It has to be shut in; and where it cannot be, there is no page, and
# a window that says why. And it looks at who has the keyboard as the app
# starts: it takes it from no other program.
set -euo pipefail

# The engine builds no sandbox where it takes itself to be in a container.
rm -f /.dockerenv
/seated.sh true
of_ada() { systemd-run --quiet --user --machine=ada@.host --collect "$@"; }
as_ada() { runuser -u ada -- env DISPLAY=:7 "$@"; }
of_ada --unit=windows openbox
said=/home/ada/said

fails() {
  echo "refused: $*" >&2
  cat "$said" >&2
  exit 1
}
until_so() {
  for _ in {1..100}; do
    if "$@"; then return; fi
    sleep 0.1
  done
  fails "it never came to be: $*"
}
page() { pgrep -o -x WebKitWebProces; }
# The first process of the app, and the one that waits beside it.
app() { pgrep -x prism | while read -r id; do grep -qz -- --witness "/proc/$id/cmdline" || echo "$id"; done | grep .; }
witness() { pgrep -f '^/usr/bin/prism --witness$'; }
window() { as_ada xdotool search --onlyvisible --name '^CYFR$' >/dev/null 2>&1; }

# In a scope, as a desktop starts a program: what it leaves behind goes on.
started=/usr/bin/prism
opens() {
  of_ada --unit=opened "$@" sh -c "systemd-run --user --quiet --scope $started >$said 2>&1; sleep 60"
}
# Its page ends a moment after the app: one that is left would be taken for that
# of the next.
closes() {
  pkill -x prism || true
  until_so eval '! pgrep -x prism >/dev/null && ! page >/dev/null'
  systemctl --user --machine=ada@.host stop opened 2>/dev/null || true
}

# Another program, which keeps what is typed into it.
other() { as_ada xdotool search --name '^OTHER$' | tail -1; }
has_keyboard() { as_ada xdotool getwindowname "$(as_ada xdotool getwindowfocus)" 2>/dev/null; }
is_at() { [ "$(has_keyboard)" = "$1" ]; }
types() {
  as_ada xdotool type --delay 5 "$1"
  as_ada xdotool key Return
}

echo "The keyboard"
of_ada --unit=other xterm -T OTHER -e sh -c 'cat >/tmp/typed'
until_so eval '[ -n "$(other)" ]'
as_ada xdotool windowactivate "$(other)" 2>/dev/null
until_so is_at OTHER
echo "  a start that nobody pressed for leaves it where it is, and what is typed arrives there"
opens
until_so window
sleep 1
types unasked
until_so grep -qx unasked /tmp/typed
is_at OTHER || fails "the keyboard is with $(has_keyboard)"
closes
echo "  a start that its person pressed for has it"
is_at OTHER || fails "the keyboard is with $(has_keyboard) before the app is started"
opens --setenv=DESKTOP_STARTUP_ID=a-press
until_so is_at CYFR
closes
systemctl --user --machine=ada@.host stop other

echo "The app's pages"
echo "  each runs shut in, though the sandbox is switched off from outside"
opens --setenv=WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1
until_so page >/dev/null
until_so eval '! witness >/dev/null'
page="$(page)"
until_so window
# The app is where every program of ada's is, and lets none of them look.
for space in mnt net pid user; do
  its="$(as_ada readlink "/proc/$page/ns/$space")" own="$(as_ada readlink "/proc/self/ns/$space")"
  { [ -n "$its" ] && [ "$its" != "$own" ]; } || fails "the page has the $space namespace of any program of ada's"
done
grep -qx 'Seccomp:[[:space:]]*2' "/proc/$page/status" || fails "the page's system calls are not filtered"
closes

# Has the next app have `$1` below it from before its first page, under the name
# of a page's process and with the rest as what it is given: a shell starts that,
# and becomes the app.
beside() {
  ln -s "$1" /usr/local/bin/WebKitWebProcess
  started=/usr/local/bin/beside
  printf '#!/bin/sh\n/usr/local/bin/WebKitWebProcess %s &\nexec /usr/bin/prism\n' "${*:2}" >"$started"
  chmod 0755 "$started"
}
alone() {
  pkill -KILL -x WebKitWebProces || true
  rm /usr/local/bin/WebKitWebProcess "$started"
  started=/usr/bin/prism
}
echo "  also beside the process of one that has ended, and that nobody has taken note of yet"
beside /bin/sh -c exit
opens
until_so page >/dev/null
until_so eval '! witness >/dev/null'
until_so window
sleep 1
grep -q '^State:[[:space:]]*Z' "/proc/$(page)/status" || fails "there is none that has ended"
{ app >/dev/null && window; } || fails "the app went away"
alone
closes

# What is not so on this desktop, and what the person is told.
refuses() {
  local why="$1"
  opens "${@:2}"
  until_so witness >/dev/null
  until_so eval '! app >/dev/null'
  until_so window
  ! page >/dev/null || fails "there is a page"
  grep -qF "$why" "$said" || fails "it does not say: $why"
  sleep 1
  { witness >/dev/null && window; } || fails "the window went away by itself"
  closes
}
echo "  none opens where the system has no bubblewrap, and it says so"
# With the title bar GTK draws itself, whose icons may need that very program.
chmod a-x /usr/bin/bwrap
refuses 'The package bubblewrap is missing.' --setenv=GTK_CSD=1
chmod a+x /usr/bin/bwrap

echo "  nor where it has no xdg-dbus-proxy"
mv /usr/bin/xdg-dbus-proxy /usr/bin/elsewhere
refuses 'The package xdg-dbus-proxy is missing.'
mv /usr/bin/elsewhere /usr/bin/xdg-dbus-proxy

echo "  nor where the system allows no sandbox"
mv /usr/bin/bwrap /usr/bin/elsewhere
printf '#!/bin/sh\necho "bwrap: setting up uid map: Permission denied" >&2\nexit 1\n' >/usr/bin/bwrap
chmod 0755 /usr/bin/bwrap
refuses 'This system does not allow one: setting up uid map: Permission denied.'
mv /usr/bin/elsewhere /usr/bin/bwrap

echo "  nor where the engine leaves it out and says nothing"
printf '[Application]\nname=org.example.App\n' >/.flatpak-info
refuses 'The web engine does not use one here.'
rm /.flatpak-info

echo "  nor beside one that only looks as if it had ended: its first thread has, and another goes on"
cat >/tmp/goes-on.py <<'END'
import ctypes, os, threading, time
threading.Thread(target=time.sleep, args=(60,)).start()
ctypes.CDLL(None).syscall(60 if os.uname().machine == "x86_64" else 93, 0)
END
beside /usr/bin/python3 /tmp/goes-on.py
# It looks so before the app begins: the app would find it alive otherwise.
sed -i '/^exec/i until grep -q "^State:.Z" /proc/$!/status; do sleep 0.1; done' "$started"
opens
until_so app >/dev/null
grep -qx 'Threads:[[:space:]]*2' "/proc/$(page)/status" || fails "nothing of it goes on"
until_so eval '! app >/dev/null'
# What says why outlives the app.
until_so grep -qF 'The web engine does not use one here.' "$said"
alone
closes
echo "proved"
