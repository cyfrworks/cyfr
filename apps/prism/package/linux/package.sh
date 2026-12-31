#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Makes the two packages a person installs CYFR from on Linux, of the program
# that `tauri.sh build --no-bundle` compiled for this machine's processor:
#   apps/prism/package/linux/package.sh PROGRAM DEB RPM
#
# The systems' own tools make them, and not Tauri's bundler: into every package
# it lays a library, compiled elsewhere, for a scheme that this app has off.
# Neither package is signed: whoever fetches one holds it to the release's
# checksums.txt.
#
# It needs dpkg-dev, jq, rpm and what apps/prism/webview-packages.txt names, on
# the oldest Ubuntu the app is for: what the program is linked with is asked for
# in the versions that are there. It compiles nothing.
set -euo pipefail

[ "$#" -eq 3 ] || { echo "usage: $0 PROGRAM DEB RPM" >&2; exit 64; }
program=$(realpath "$1") deb=$(realpath -m "$2") rpm=$(realpath -m "$3")
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
prism=$(cd "$here/../.." && pwd)
version=$("$prism/../../scripts/release/version.sh")
# To both systems what follows a hyphen is later than nothing, and what follows
# a tilde earlier: 0.5.0~alpha.1 comes before 0.5.0.
ordered=${version/-/\~}
summary='A workspace for working with AI'
description='CYFR is a workspace for working with AI, on a machine of your own.
This app opens the CYFRs you belong to.'
# What the program does not ask for by being linked with it: what the engine
# makes its sandbox with, what tells the system which links the app opens, and
# polkit, which asks whether the person is there and by which the login manager
# lets the app put off a sleep until its key is shut. Debian has another name
# for that one than Fedora.
beside=(bubblewrap desktop-file-utils xdg-dbus-proxy)

umask 022
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$(dirname "$deb")" "$(dirname "$rpm")"

tree=$work/tree
install -D -m 755 "$program" "$tree/usr/bin/prism"
install -D -m 644 "$here/run.cyfr.app.desktop" "$tree/usr/share/applications/run.cyfr.app.desktop"
jq -r '"MimeType=" + (.plugins["deep-link"].desktop.schemes | map("x-scheme-handler/" + . + ";") | add)' \
  "$here/../links.json" >>"$tree/usr/share/applications/run.cyfr.app.desktop"
install -D -m 644 "$prism/shell/icons/icon.png" "$tree/usr/share/icons/hicolor/512x512/apps/run.cyfr.app.png"
install -D -m 644 "$prism/platform/src/linux/run.cyfr.app.policy" "$tree/usr/share/polkit-1/actions/run.cyfr.app.policy"

cat >"$work/cyfr.spec" <<SPEC
Name: cyfr
Version: $ordered
Release: 1
Summary: $summary
License: Apache-2.0
URL: https://cyfr.run
Vendor: CYFR Works Inc.
$(printf 'Requires: %s\n' "${beside[@]}" polkit)

%description
$description

%install
cp -a $tree/. %{buildroot}

%files
$(cd "$tree" && find . -type f -printf '/%P\n')
SPEC
# The program is packed as it is: neither stripped nor compressed again.
rpmbuild -bb --quiet --define "_topdir $work/rpm" --define "_rpmdir $work/made" --define '_rpmfilename made.rpm' \
  --define '__os_install_post %{nil}' --define 'debug_package %{nil}' --define '_build_id_links none' "$work/cyfr.spec" >&2

# Ubuntu keeps from a program without a profile what the sandbox needs.
install -D -m 644 "$here/apparmor" "$tree/etc/apparmor.d/run.cyfr.app"
mkdir -p "$work/source/debian" "$tree/DEBIAN"
printf 'Source: cyfr\n\nPackage: cyfr\nArchitecture: any\n' >"$work/source/debian/control"
links=$(cd "$work/source" && dpkg-shlibdeps -O "$tree/usr/bin/prism")
cat >"$tree/DEBIAN/control" <<CONTROL
Package: cyfr
Version: $ordered
Architecture: $(dpkg --print-architecture)
Maintainer: CYFR Works Inc.
Section: net
Priority: optional
Homepage: https://cyfr.run
Installed-Size: $(du --apparent-size -sk --exclude DEBIAN "$tree" | cut -f 1)
Depends: ${links#shlibs:Depends=}$(printf ', %s' "${beside[@]}" polkitd)
Description: $summary
$(sed 's/^/ /' <<<"$description")
CONTROL
install -m 755 "$here/postinst" "$here/prerm" "$tree/DEBIAN/"

dpkg-deb --root-owner-group --build "$tree" "$deb" >&2
mv "$work/made/made.rpm" "$rpm"
