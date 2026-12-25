#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Makes a new home for docker-compose.yml beside this script:
#   deploy/v2/prepare.sh --image IMAGE [--host NAME] [--directory URL]
#
# IMAGE is what Dockerfile.cyfrd built, NAME what a browser calls the home
# by (home.localhost), and URL the account directory's address
# (https://cyfr.run). It writes, beside this script:
#
#   data/home     user 10001's, 0700, with the home's description, 0400
#   data/teller   user 10002's, 0700
#   data/run      the machine's, 1770 and group 10001's
#   data/tailscale-serve   what Tailscale forwards, from the name it has
#   .env          what the compose file reads, 0600: the image, the name and
#                 the key its Locus is known by
#
# The description has the secret that key is made of, so that both are drawn
# here, together. CYFR_NET is as docker-compose.yml says.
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

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
for made in data .env; do
  [ ! -e "$here/$made" ] || refuse 1 "$here/$made is there: a home that was made is not made again"
done
apparmor=$(cat "$here/../../apps/codex/internal/apparmor/name")

umask 077
# The description on stdout, and the settings beside this script.
make() {
  python3 -I - "$here/.env" "$image" "$host" "$directory" "$net" "$apparmor" <<'PY'
import base64, hashlib, hmac, json, os, secrets, sys

settings, image, host, directory, net, apparmor = sys.argv[1:]
service = "wrk_locus"
secret = secrets.token_bytes(32)
key = hmac.new(secret, f"cyfr-locus/v1/runtime\n{service}".encode(), hashlib.sha256).hexdigest()
with open(settings, "x") as file:
    file.write(f"CYFRD_IMAGE={image}\nCYFR_HOST={host}\nCYFR_NET={net}\n"
               f"CYFR_LOCUS_APPARMOR={apparmor}\nLOCUS_RUNTIME_KEY={key}\n")
json.dump({
    "version": 1,
    "home_id": base64.b32encode(os.urandom(10)).decode().lower(),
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
        "worker": "http://locus:4200",
        "service": service,
        "host_api": f"http://{net}.2:4300",
        "host_bind": f"{net}.2:4300",
        "secret": secret.hex(),
    },
}, sys.stdout)
PY
}

# Only root gives a folder to another user, and Docker has one. The parent is
# the machine's, and each program goes through it to its own.
description=$(make)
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
    install -d -m 0755 -o 0 -g 0 /data/tailscale-serve
    cat >/data/home/home.json
    chown 10001:10001 /data/home/home.json
    chmod 0400 /data/home/home.json
    printf %s "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"\${TS_CERT_DOMAIN}:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"unix:/run/cyfr-edge/http.sock\"}}}}}" >/data/tailscale-serve/serve.json
    chmod 0644 /data/tailscale-serve/serve.json
    chown 0:0 /data
    chmod 0711 /data' <<<"$description"
echo "a home is made in $here/data; its settings are in $here/.env"
