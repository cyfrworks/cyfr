#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Makes the two packages a person installs CYFR from on Linux, of the program
# that `tauri.sh build --no-bundle` compiled for this machine's processor:
#   apps/prism/package/linux/package.sh PROGRAM DIAL LICENCES DEB RPM
#
# DIAL is the folder that ../dial.py filled. Its cyfr-dial lies beside the app's
# own program, where the app looks for it and root alone may change it. LICENCES
# is the list that ../licences.py wrote, which the app opens from its menu.
#
# The systems' own tools make them, and not Tauri's bundler: into every package
# it lays a library, compiled elsewhere, for a scheme that this app has off.
# Neither package is signed: whoever fetches one holds it to the release's
# checksums.txt, and that to its signature.
#
# It needs appstream, desktop-file-utils, dpkg-dev, jq, libgdk-pixbuf2.0-bin,
# rpm and what apps/prism/webview-packages.txt names, on the oldest Ubuntu the
# app is for: what the program is linked with is asked for in the versions that
# are there.
# It compiles nothing, and packs no file that a desktop would not read. What has
# the app's name in it says @APP@ for that, or is called without it.
set -euo pipefail

[ "$#" -eq 5 ] || { echo "usage: $0 PROGRAM DIAL LICENCES DEB RPM" >&2; exit 64; }
program=$(realpath "$1") dial=$(realpath "$2")/cyfr-dial-$(uname -m)-unknown-linux-gnu licences=$(realpath "$3")
deb=$(realpath -m "$4") rpm=$(realpath -m "$5")
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
prism=$(cd "$here/../.." && pwd)
version=$("$prism/../../scripts/release/version.sh")
app=$(jq -er .identifier "$prism/shell/tauri.conf.json")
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

# A passkey that the proof has in the place of a system's own (tests/prism-app-proof/newcomer).
mark=$(sed -n 's/^const MARK: &str = "\(.*\)";$/\1/p' "$prism/../../tests/prism-app-proof/newcomer/passkeys.rs")
[ -n "$mark" ] || { echo "$0: nothing says by what a proof's program is known" >&2; exit 1; }
if [ "${FOR_RELEASE:-false}" = true ] && grep -aqF -- "$mark" "$program"; then
  echo "$0: $program has the proof's own passkey in it, and is packed for no release" >&2
  exit 1
fi

umask 022
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$(dirname "$deb")" "$(dirname "$rpm")"

tree=$work/tree
# names FILE PLACE [MODE]: lays FILE at PLACE, with the app's name in it
names() { sed "s/@APP@/$app/g" "$1" | install -D -m "${3:-644}" /dev/stdin "$2"; }
install -D -m 755 "$program" "$tree/usr/bin/prism"
install -D -m 755 "$dial" "$tree/usr/bin/cyfr-dial"
# Not where a system keeps what it has to read of a package: one that leaves that
# out would leave the app's own menu with nothing to open.
install -D -m 644 "$licences" "$tree/usr/share/cyfr/licences.txt"
entry=$tree/usr/share/applications/$app.desktop
names "$here/app.desktop" "$entry"
"$here/../links.sh" |
  jq -r '"MimeType=" + (.plugins["deep-link"].desktop.schemes | map("x-scheme-handler/" + . + ";") | add)' >>"$entry"
for size in 16 32 48 64 128 256 512; do
  icon=$tree/usr/share/icons/hicolor/${size}x$size/apps/$app.png
  mkdir -p "$(dirname "$icon")"
  gdk-pixbuf-thumbnailer --size "$size" "$prism/shell/icons/icon.png" "$icon"
done
# Which of the two it is, for the app, which shows its person how it is renewed:
# a system may have the tools of both.
says() { echo "$1" | install -D -m 644 /dev/stdin "$tree/usr/share/cyfr/package"; }
names "$prism/platform/src/linux/sign.policy" "$tree/usr/share/polkit-1/actions/$app.policy"

# What a software centre says of the app once it is installed. These lines alone
# are under CC0: whoever gathers them for a centre copies them.
[ "$ordered" = "$version" ] && kind=stable || kind=development
told=$tree/usr/share/metainfo/$app.metainfo.xml
mkdir -p "$(dirname "$told")"
cat >"$told" <<METAINFO
<?xml version="1.0" encoding="UTF-8"?>
<component type="desktop-application">
  <id>$app</id>
  <name>CYFR</name>
  <summary>$summary</summary>
  <metadata_license>CC0-1.0</metadata_license>
  <project_license>Apache-2.0</project_license>
  <developer id="${app%.*}">
    <name>CYFR Works Inc.</name>
  </developer>
  <description>
    <p>$description</p>
  </description>
  <categories>
$(sed -n 's/^Categories=//p' "$entry" | tr ';' '\n' | sed '/^$/d; s|.*|    <category>&</category>|')
  </categories>
  <launchable type="desktop-id">$app.desktop</launchable>
  <icon type="stock">$app</icon>
  <url type="homepage">https://cyfr.run</url>
  <url type="bugtracker">https://github.com/cyfrworks/cyfr/issues</url>
  <url type="vcs-browser">https://github.com/cyfrworks/cyfr</url>
  <content_rating type="oars-1.1"/>
  <releases>
    <release version="$ordered" date="$(date -u +%F)" type="$kind"/>
  </releases>
</component>
METAINFO
desktop-file-validate "$entry" >&2
appstreamcli validate --no-net "$told" >&2
for script in "$here/postinst" "$here/prerm"; do sh -n "$script"; done

says rpm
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
# The programs are packed as they are: neither stripped nor compressed again.
rpmbuild -bb --quiet --define "_topdir $work/rpm" --define "_rpmdir $work/made" --define '_rpmfilename made.rpm' \
  --define '__os_install_post %{nil}' --define 'debug_package %{nil}' --define '_build_id_links none' "$work/cyfr.spec" >&2

says deb
# Ubuntu keeps from a program without a profile what the sandbox needs.
names "$here/apparmor" "$tree/etc/apparmor.d/$app"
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
for script in postinst prerm; do names "$here/$script" "$tree/DEBIAN/$script" 755; done

dpkg-deb --root-owner-group --build "$tree" "$deb" >&2
mv "$work/made/made.rpm" "$rpm"
