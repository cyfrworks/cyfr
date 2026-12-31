#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Makes a new home for the docker-compose.yml of this checkout:
#   scripts/prepare-home.sh --image IMAGE [--host NAME] [--directory URL]
#
# IMAGE is what Dockerfile built, NAME what a browser calls the home
# by (home.localhost), and URL the account directory's address
# (https://cyfr.run). It writes, beside that file:
#
#   data/home     user 10001's, 0700, with the home's description, 0400
#   data/teller   user 10002's, 0700
#   data/run      the machine's, 1770 and group 10001's
#   data/locus    root's: homes/, 0700, what its Locus knows the home by, and
#                 public/, where that Locus says who it is
#   .cyfr/tailscale-serve   what Tailscale forwards, from the name it has
#   .env          what the compose file reads, 0600: the image and the name
#
# The home and its Locus know each other by one secret, which is drawn here and
# is in the description and in data/locus/homes. CYFR_NET is as
# docker-compose.yml says.
#
# A home that is there already is left as it is, and that is exit 1; 64 on
# usage. It needs Docker, which gives the folders to their users, and python3.
set -euo pipefail

usage="usage: $0 --image IMAGE [--host NAME] [--directory URL]"
refuse() { echo "$2" >&2; exit "$1"; }

image='' host=home.localhost directory=https://cyfr.run
while [ "$#" -gt 0 ]; do
  [ "$#" -ge 2 ] && [ -n "$2" ] || refuse 64 "$usage"
  case $1 in
    --image | --host | --directory) printf -v "${1#--}" %s "$2" ;;
    *) refuse 64 "$usage" ;;
  esac
  shift 2
done
[ -n "$image" ] || refuse 64 "$usage"
[[ $image =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]] || refuse 64 "--image $image is no image's name"
[[ $host =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && $host != localhost ]] || refuse 64 "--host $host is no name for a home"
[[ $directory =~ ^https?://[A-Za-z0-9.:-]+$ ]] || refuse 64 "--directory $directory is no address"
net=${CYFR_NET:-172.16.241}
[[ $net =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || refuse 64 "CYFR_NET is three numbers of an address"

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
for made in data .cyfr .env; do
  [ ! -e "$here/$made" ] || refuse 1 "$here/$made is there: a home that was made is not made again"
done
apparmor=$(cat "$here/apps/codex/internal/apparmor/name")

umask 077
# On stdout the home's id, what its Locus knows it by and its description, one
# a line, and the settings in .env.
make() {
  python3 -I - "$here/.env" "$image" "$host" "$directory" "$net" "$apparmor" <<'PY'
import base64, json, os, secrets, sys

settings, image, host, directory, net, apparmor = sys.argv[1:]
secret, home = secrets.token_hex(32), base64.b32encode(os.urandom(10)).decode().lower()
with open(settings, "x") as file:
    file.write(f"CYFRD_IMAGE={image}\nCYFR_HOST={host}\nCYFR_NET={net}\n"
               f"CYFR_LOCUS_APPARMOR={apparmor}\n")
print(home)
print(json.dumps({"memory_bytes": None, "processors": None, "secret": secret, "v": 1}, separators=(",", ":")))
print(json.dumps({
    "version": 1,
    "home_id": home,
    "folder": "/srv/cyfr/home",
    "teller": "/run/cyfr/teller.sock",
    "directory": directory,
    "listeners": {
        "loopback": {"bind": "127.0.0.1:4000", "hosts": ["localhost", "127.0.0.1"]},
        "home": {"socket": "/run/cyfr-edge/http.sock", "hosts": [host]},
    },
    "prism": "/usr/share/cyfr/prism",
    "seed": "/usr/share/cyfr/seed",
    "locus": {
        "address": "locus:4200",
        "service": "wrk_locus",
        "identities": "/run/cyfr-locus/locus.json",
        "secret": secret,
        "builds": "locus:4100",
        "backends": "locus:4101",
    },
}))
PY
}

# Only root gives a folder to another user, and Docker has one. The parent is
# the machine's, and each program goes through it to its own.
told=$(make)
(
  umask 022
  mkdir -p "$here/.cyfr/tailscale-serve"
  printf %s '{"TCP":{"443":{"HTTPS":true}},"Web":{"${TS_CERT_DOMAIN}:443":{"Handlers":{"/":{"Proxy":"unix:/run/cyfr-edge/http.sock"}}}}}' >"$here/.cyfr/tailscale-serve/serve.json"
)
mkdir "$here/data"
docker run --rm --interactive --network none --user 0:0 --cap-drop ALL \
  --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add FSETID \
  --volume "$here/data:/data" \
  busybox:1.37-musl@sha256:ab3c17bffe320906cb217e1ef8d840a2c188a4a133b53216f6f10acb6360981d \
  sh -euc '
    umask 077
    install -d -m 0700 -o 10001 -g 10001 /data/home
    install -d -m 0700 -o 10002 -g 10001 /data/teller
    install -d -m 1770 -o 0 -g 10001 /data/run
    install -d -m 0711 -o 0 -g 0 /data/locus
    install -d -m 0700 -o 0 -g 0 /data/locus/homes
    install -d -m 0755 -o 0 -g 0 /data/locus/public
    # What the standard input has is there at its name, its owner alone to
    # read, whole and written down, or not at all. This sync is of every file.
    put() { # PATH OWNER
      cat >"$1.new"
      chown "$2" "$1.new"
      chmod 0400 "$1.new"
      sync
      mv -T "$1.new" "$1"
      sync
    }
    read -r home
    read -r known
    printf %s "$known" | put "/data/locus/homes/$home.json" 0:0
    put /data/home/home.json 10001:10001
    chown 0:0 /data
    chmod 0711 /data' <<<"$told"
echo "a home is made in $here/data; its settings are in $here/.env"
