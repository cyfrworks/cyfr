#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Checks a package a person installs CYFR from on Linux, on the system it is
# checked on: apps/prism/package/linux/check.sh PACKAGE TRUSTS
#
# The .deb or .rpm installs with what it asks for from the system's own
# archive, is of this tree's version, calls itself by the one name of
# tauri.conf.json, and brings nothing that anybody but root
# may change. Its programs are the app's own and cyfr-dial, which starts and
# refuses what is no link. A person who is not root then opens a link of the app's scheme,
# as a browser does: the app opens a window, and the engine holds the page's
# process in namespaces of its own, under a filter of system calls. It trusts
# the key TRUSTS for its updates (scripts/release/app.py). Removed, it
# leaves nothing but what the person's own folder has of it.
#
# It needs root, and installs a display, a session bus and what it looks with.
# It runs the app, so it belongs on a machine that is thrown away and holds no
# signing key.
#
# Exit 0, 1 when any of it is not so, 64 on usage.
set -euo pipefail

usage() { echo "usage: $0 PACKAGE TRUSTS, as root" >&2; exit 64; }
if [ "$#" -ne 2 ] || [ -z "$2" ] || [ ! -f "$1" ] || [ "$(id -u)" -ne 0 ]; then usage; fi
package=$(realpath "$1") trusts=$2
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)
refuse() { echo "refused: $*" >&2; exit 1; }
quietly() { "$@" >"$work/said" 2>&1 || { cat "$work/said" >&2; return 1; }; }

work=$(mktemp -d)
person=cyfr-check
running=
clean() {
  [ -z "$running" ] || kill "$running" 2>/dev/null || true
  pkill -u "$person" 2>/dev/null || true
  rm -rf "$work"
}
trap clean EXIT

case $package in
  *.deb)
    export DEBIAN_FRONTEND=noninteractive
    quietly apt-get update
    quietly apt-get install -y --no-install-recommends appstream dbus-x11 libglib2.0-bin procps python3 x11-utils xauth xvfb
    install() { quietly apt-get install -y --no-install-recommends "$package"; }
    remove() { quietly apt-get remove -y cyfr; }
    files() { dpkg-query --listfiles cyfr; }
    version=$(dpkg-deb --field "$package" Version)
    ;;
  *.rpm)
    quietly dnf install -y --setopt=install_weak_deps=False appstream dbus-x11 diffutils glib2 procps-ng python3 which xorg-x11-server-Xvfb xauth xwininfo
    install() { quietly dnf install -y --setopt=install_weak_deps=False "$package"; }
    remove() { quietly dnf remove -y cyfr; }
    files() { rpm --query --list cyfr; }
    version=$(rpm --query --queryformat '%{VERSION}' --package "$package")
    ;;
  *) usage ;;
esac

tree=$("$root/scripts/release/version.sh")
called=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["identifier"])' "$root/apps/prism/shell/tauri.conf.json")
[ "$version" = "${tree/-/\~}" ] || refuse "the package is of $version, and the tree of $tree"

# What a name of the app's looks like, this one or another.
names='(run|works)\.cyfr\.[a-z0-9-]+'

# What the system has by the app's names where a package's scripts write, but
# for its logs and the package manager's own books. What the package itself
# brings is in its list.
traces() {
  find /etc /run /var -xdev \( -path /var/log -o -path /var/lib/dpkg -o -path /var/lib/dnf \) -prune -o \
    \( -iname '*cyfr*' -o -name '*prism*' \) -print | sort
}
useradd --create-home "$person"
traces >"$work/before"
install || refuse "it does not install"

while IFS= read -r path; do
  # A folder may be the system's own, and is that package's to answer for.
  [ -f "$path" ] || continue
  echo "$path" >>"$work/brought"
  [ "$(stat -c %U:%G "$path")" = root:root ] || refuse "$path is not root's"
  [ -z "$(find "$path" -perm /7022)" ] || refuse "$path has the mode $(stat -c %a "$path")"
done < <(files)

programs=$(grep '/bin/' "$work/brought" | sort | paste -sd ' ')
[ "$programs" = '/usr/bin/cyfr-dial /usr/bin/prism' ] || refuse "it brings these programs: $programs"
for of in 'three ' 'tauri ' "Rust's standard library " 'miniz_oxide ' 'tailscale.com '; do
  grep -q "^$of.*: " /usr/share/cyfr/licences.txt || refuse "its licences do not name $of"
done
# It reads a line, and goes nowhere by this one.
ended=0
says=$(echo '{}' | runuser -u "$person" -- /usr/bin/cyfr-dial 2>"$work/said") || ended=$?
[ "$ended $says" = '2 {"refused":"link"}' ] || refuse "cyfr-dial ends with $ended and says: $says $(cat "$work/said")"

# By no other name is it called to a system, in what it brings and where that lies.
says=$({ cat "$work/brought"; xargs -d '\n' grep -ahoE "$names" <"$work/brought"; } | grep -oE "$names" | sort -u) || true
grep -q "^$called" <<<"$says" || refuse "it does not say that it is called $called"
! grep -v "^$called" <<<"$says" >&2 || refuse "it is called $called, and by that name too"

for program in $programs; do
  needs=$(ldd "$program" 2>&1) || [ "${needs//[[:space:]]/}" = notadynamicexecutable ] || refuse "what $program needs could not be told: $needs"
  ! grep 'not found' <<<"$needs" || refuse "$program lacks a library"
done
grep -qaF -- "$trusts" /usr/bin/prism || refuse "the app trusts another key for its updates"
# What a software centre reads of it.
told=/usr/share/metainfo/$called.metainfo.xml
quietly appstreamcli validate --no-net "$told" || refuse "what it tells a software centre is not well said"
grep -qF "<release version=\"$version\"" "$told" || refuse "it tells a software centre of another version"
quietly desktop-file-validate "/usr/share/applications/$called.desktop" || refuse "its desktop entry is not well formed"
# A container runs no polkit to ask.
if [ -d /run/systemd/system ]; then
  quietly pkaction --action-id "$called.sign" || refuse "polkit does not know what it is to ask the person"
fi

# Opened by its link, on a display and a session bus of the person's own.
link="$called:/account/none?attempt=package-check"
cat >"$work/session" <<SESSION
#!/bin/sh
gio open '$link'
exec sleep 120
SESSION
chmod 755 "$work" "$work/session"
runuser -u "$person" -- env -i HOME="/home/$person" USER="$person" PATH=/usr/bin:/bin \
  xvfb-run --auto-servernum --server-args='-screen 0 1280x800x24' dbus-run-session -- "$work/session" >"$work/app" 2>&1 &
running=$!

fails() { cat "$work/app" >&2; refuse "$1"; }
# One process, the first of the person's whose program is named $1.
process() { pgrep -o -u "$person" -x "$1"; }
page=
for _ in {1..40}; do
  sleep 0.5
  page=$(process WebKitWebProces) && break
done
[ -n "$page" ] || fails "no page opened"
app=$(process prism) || fails "the app ended as it opened"
tr '\0' '\n' <"/proc/$app/cmdline" | grep -qxF "$link" || fails "the app was not given the link"
display=$(tr '\0' '\n' <"/proc/$app/environ" | sed -n 's/^DISPLAY=//p')
authority=$(tr '\0' '\n' <"/proc/$app/environ" | sed -n 's/^XAUTHORITY=//p')
DISPLAY=$display XAUTHORITY=$authority xwininfo -root -tree | grep -q '"CYFR"' || fails "the app has no window"

grep -qxF "MimeType=x-scheme-handler/$called;x-scheme-handler/cyfr;" "/usr/share/applications/$called.desktop" ||
  refuse "the app is not what opens a CYFR's links"

for space in user mnt pid net; do
  [ "$(readlink "/proc/$page/ns/$space")" != "$(readlink "/proc/$app/ns/$space")" ] || fails "the page has the app's own $space namespace"
done
grep -qx 'Seccomp:[[:space:]]*2' "/proc/$page/status" || fails "the page's system calls are not filtered"

sleep 10
kill -0 "$app" "$page" 2>/dev/null || fails "the app ended after it opened"
kill "$app"
for _ in {1..20}; do
  kill -0 "$app" 2>/dev/null || break
  sleep 0.5
done
! process prism >/dev/null || fails "the app does not end when it is asked to"

remove || refuse "it does not remove"
while IFS= read -r path; do
  [ ! -e "$path" ] || refuse "it leaves $path behind"
done <"$work/brought"
traces >"$work/after"
diff "$work/before" "$work/after" >&2 || refuse "it leaves that behind"
! grep -qsF "$called " /sys/kernel/security/apparmor/profiles || refuse "its AppArmor profile is still loaded"

echo "checked ${package##*/}: $version, and in the person's folder $(cd "/home/$person" && find . -iname '*cyfr*' -prune | sort | paste -sd ' ')"
