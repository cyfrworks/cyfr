#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Has the try-out home run an image that main made:
#   scripts/v2/tryout.sh IMAGE
#   scripts/v2/tryout.sh --check
#
# IMAGE is this machine's own, cyfr-v2-tryout by the commit it is of, and no
# other: a release's image has another name, is signed and is `cyfr update`'s
# to install. It goes to the home's machine by the same SSH as the rest, and
# to no registry, and is run there only as the image it was here, by its id.
# Where the home is, is asked of the environment:
#
#   TRYOUT_HOST        user@host, by SSH
#   TRYOUT_FOLDER      the folder on it, a path from its root
#   TRYOUT_KEY         the private key that opens it, whole, with no passphrase
#   TRYOUT_HOST_KEYS   the host's own keys, as known_hosts has them: one that
#                      reads, at least, and is not revoked. No other host is
#                      believed
#
# --check holds those four to what they have to be and asks nobody anything,
# so that no image is built for a home that cannot be reached. The
# key is in a file of this script's own for as long as it runs.
#
# A person makes the folder a try-out home once: the files deploy/v2/files
# lists, deploy/v2/prepare.sh run there, and an empty file
# `cyfr-v2-tryout` in it. A folder without that file is refused before
# anything is written, so no other installation is ever what this changes.
# It then sends the files as this checkout has them, names the image in the
# home's own .env and starts what that file's COMPOSE_PROFILES asks for. The
# home's folders, its description and its keys are left as they are.
#
# Exit 0 once cyfrd runs the image and has stayed up for ten seconds, or the
# settings are whole, 64 on usage or for one that is not, and whatever failed
# otherwise.
set -euo pipefail

refuse() { echo "$1" >&2; exit 64; }
[ "$#" = 1 ] || refuse "usage: $0 IMAGE | --check"
image=$1
[ "$image" = --check ] || [[ $image =~ ^cyfr-v2-tryout:[0-9a-f]{40}$ ]] || refuse "$image is no try-out image by its commit"
[[ ${TRYOUT_HOST:-} =~ ^[a-z_][a-z0-9_-]*@[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || refuse 'TRYOUT_HOST is no user@host'
[[ ${TRYOUT_FOLDER:-} =~ ^(/[A-Za-z0-9._-]+)+$ && ! $TRYOUT_FOLDER =~ (^|/)\.\.?(/|$) ]] || refuse 'TRYOUT_FOLDER is no path from the root'
keys=$(mktemp -d)
trap 'rm -rf "$keys"' EXIT
(umask 077 && printf '%s\n' "${TRYOUT_KEY:-}" >"$keys/key" && printf '%s\n' "${TRYOUT_HOST_KEYS:-}" >"$keys/hosts")
ssh-keygen -y -P '' -f "$keys/key" >/dev/null 2>&1 </dev/null || refuse 'TRYOUT_KEY is no private key without a passphrase'
# Whether one line of the host's is a key ssh would take: it looks for the
# name alone and says nothing of what stands beside it.
host_has_key() {
  local lines marker kind key revoked=' '
  lines=$(ssh-keygen -F "${TRYOUT_HOST#*@}" -f "$keys/hosts" 2>/dev/null) || return 1
  while read -r marker _ _ key _; do
    [ "$marker" != @revoked ] || revoked+="$key "
  done <<<"$lines"
  while read -r marker kind key _; do
    case $marker in '' | '#'* | @*) continue ;; esac
    [[ $revoked != *" $key "* ]] || continue
    printf '%s %s\n' "$kind" "$key" >"$keys/one"
    ! ssh-keygen -l -f "$keys/one" >/dev/null 2>&1 || return 0
  done <<<"$lines"
  return 1
}
host_has_key || refuse 'TRYOUT_HOST_KEYS has no key of TRYOUT_HOST that reads and is not revoked'
if [ "$image" = --check ]; then
  echo 'the settings of the try-out home are whole'
  exit 0
fi

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
mapfile -t files < <(grep -v '^#' "$root/deploy/v2/files" | sed '/^$/d')
[ "${#files[@]}" -gt 0 ] || refuse 'deploy/v2/files lists nothing'

there() {
  ssh -i "$keys/key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=20 \
    -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$keys/hosts" -- "$TRYOUT_HOST" "$1"
}
# Everything put into a command below is held to a pattern above, none of
# which has a character a shell reads.
is_home="cd $TRYOUT_FOLDER && [ -f cyfr-v2-tryout ] && [ -f deploy/v2/.env ] && [ -d deploy/v2/data ]"
there "$is_home" || { echo "$TRYOUT_FOLDER on $TRYOUT_HOST is no try-out home, or does not answer" >&2; exit 1; }

# The image is there, and is this one, before anything of the home is
# changed. A Docker names an image by its configuration or, where containerd
# keeps them, by its manifest: the archive says both, each a digest of all
# that is in the image, and the id over there has to be one of them.
docker save --output "$keys/image" "$image"
ids=$(python3 -I - "$keys/image" "$image" <<'PY'
import json, re, sys, tarfile

path, image = sys.argv[1:]
with tarfile.open(path) as archive:
    [one] = json.load(archive.extractfile("manifest.json"))
    named = {re.search("[0-9a-f]{64}", one["Config"])[0]}
    if "index.json" in archive.getnames():
        named |= {each["digest"].removeprefix("sha256:") for each in json.load(archive.extractfile("index.json"))["manifests"]}
if one["RepoTags"] != [image]:
    sys.exit(f"the archive is of {one['RepoTags']}")
print(*(f"sha256:{digest}" for digest in sorted(named)))
PY
)
gzip -1 <"$keys/image" | there 'docker load --quiet >/dev/null'
id=$(there "docker image inspect --format '{{.Id}}' $image")
[[ $id =~ ^sha256:[0-9a-f]{64}$ && " $ids " == *" $id "* ]] || { echo "$TRYOUT_HOST has $id as $image, which is none of $ids" >&2; exit 1; }
tar --create --directory "$root" --owner 0 --group 0 -- "${files[@]}" |
  there "$is_home && tar --extract --no-same-owner"
# The settings hold the key of the home's Locus: the file they are written to
# is its owner's alone from the moment it is there, and one left from a run
# that was cut short is not written into.
there "$is_home && set -e
  rm -f deploy/v2/.env.next
  (umask 077 && sed 's|^CYFRD_IMAGE=.*|CYFRD_IMAGE=$image|' deploy/v2/.env >deploy/v2/.env.next)
  grep -qx 'CYFRD_IMAGE=$image' deploy/v2/.env.next
  mv deploy/v2/.env.next deploy/v2/.env
  docker compose --project-directory deploy/v2 up --detach --quiet-pull --remove-orphans
  sleep 10
  id=\$(docker compose --project-directory deploy/v2 ps --quiet cyfrd)
  [ \"\$(docker inspect --format '{{.State.Running}} {{.RestartCount}} {{.Image}}' \$id)\" = 'true 0 $id' ] || {
    docker compose --project-directory deploy/v2 ps --all >&2
    exit 1
  }"
# Those before it are nobody's any more.
there "docker image ls --format '{{.Repository}}:{{.Tag}}' --filter 'reference=cyfr-v2-tryout:*' | grep -vx '$image' | xargs -r docker image rm >/dev/null" ||
  echo 'an earlier try-out image was not removed' >&2
echo "the try-out home runs $image, $id"
