#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/v2/tryout.sh against a home in a folder of this machine: `ssh` and
# `docker` are stand-ins, the first of which runs here what it is told to run
# there and the second notes what it is asked.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-v2-tryout-test.XXXXXX")
S=$(cd "$S" && pwd -P)
trap 'rm -rf "$S"' EXIT
case_name=
begin() { case_name=$1; echo "case $1"; }
fail() { echo "FAIL: $case_name: $*" >&2; exit 1; }

mkdir "$S/bin"
export CALLS=$S/calls
cat >"$S/bin/ssh" <<'STUB'
#!/usr/bin/env bash
echo "ssh $*" | head -n 1 >>"$CALLS"
exec bash -c "${*: -1}"
STUB
cat >"$S/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >>"$CALLS"
case $* in
  *' ps --quiet cyfrd') echo cyfrd-id ;;
  inspect*) echo "${RUNS:-true 0} $(sed -n 's/^CYFRD_IMAGE=//p' deploy/v2/.env)" ;;
  pull*) [ -z "${NO_IMAGE:-}" ] ;;
esac
STUB
printf '#!/bin/sh\n' >"$S/bin/sleep"
chmod +x "$S"/bin/*
ssh-keygen -q -t ed25519 -N '' -C test -f "$S/key"
ssh-keygen -q -t ed25519 -N secret -C test -f "$S/shut"
TRYOUT_KEY=$(cat "$S/key")
TRYOUT_HOST_KEYS="tryout.invalid $(cut -d' ' -f1,2 "$S/key.pub")"
export TRYOUT_HOST=cyfr@tryout.invalid TRYOUT_KEY TRYOUT_HOST_KEYS TRYOUT_FOLDER=$S/home

old=ghcr.io/cyfrworks/cyfr-v2-tryout@sha256:$(printf '0%.0s' {1..64})
new=ghcr.io/cyfrworks/cyfr-v2-tryout@sha256:$(printf 'a%.0s' {1..64})
home() {
  rm -rf "${S:?}/home"
  mkdir -p "$S/home/deploy/v2/data/home"
  touch "$S/home/cyfr-v2-tryout"
  echo mine >"$S/home/deploy/v2/data/home/home.json"
  printf 'CYFRD_IMAGE=%s\nCYFR_HOST=home.example\nLOCUS_RUNTIME_KEY=k|&\n' "$old" >"$S/home/deploy/v2/.env"
}
# deploys WANT [ARGS...]: a run of it, which exits WANT.
deploys() {
  local want=$1 got=0
  shift
  : >"$CALLS"
  PATH="$S/bin:$PATH" "$root/scripts/v2/tryout.sh" "$@" >"$S/out" 2>&1 || got=$?
  [ "$got" = "$want" ] || fail "exit $got, not $want: $(cat "$S/out")"
}
untouched() { [ "$(sed -n 's/^CYFRD_IMAGE=//p' "$S/home/deploy/v2/.env")" = "$old" ] && [ ! -e "$S/home/docker-compose.yml" ]; }

begin 'a try-out home gets the files, the image and nothing else'
home
deploys 0 "$new"
[ "$(cat "$S/home/deploy/v2/.env")" = "CYFRD_IMAGE=$new
CYFR_HOST=home.example
LOCUS_RUNTIME_KEY=k|&" ] || fail "its settings: $(cat "$S/home/deploy/v2/.env")"
[ "$(stat -c %a "$S/home/deploy/v2/.env")" = 600 ] || fail 'others can read its settings'
[ "$(cat "$S/home/deploy/v2/data/home/home.json")" = mine ] || fail 'its description was changed'
while IFS= read -r file; do
  case $file in '' | '#'*) continue ;; esac
  cmp -s "$root/$file" "$S/home/$file" || fail "$file was not sent"
done <"$root/deploy/v2/files"
[ "$(grep '^docker' "$CALLS" | head -n 1)" = "docker pull --quiet $new" ] || fail "$(cat "$CALLS")"
grep -q '^docker compose --project-directory deploy/v2 up --detach' "$CALLS" || fail "$(cat "$CALLS")"
[ "$(grep -c '^ssh ' "$CALLS")" = "$(grep -c -- "-o StrictHostKeyChecking=yes -o UserKnownHostsFile=[^ ]*/hosts -- cyfr@tryout.invalid" "$CALLS")" ] ||
  fail "a host nobody vouched for: $(cat "$CALLS")"

begin 'an installation that is no try-out home is left as it is'
home
rm "$S/home/cyfr-v2-tryout"
deploys 1 "$new"
untouched && ! grep -q '^docker' "$CALLS" || fail "$(cat "$CALLS")"

begin 'an image that cannot be had changes nothing'
home
NO_IMAGE=1 deploys 1 "$new"
untouched && ! grep -q ' up ' "$CALLS" || fail "$(cat "$CALLS")"

begin 'a home that does not stay up is a failure'
home
RUNS='true 3' deploys 1 "$new"
RUNS='false 0' deploys 1 "$new"

begin 'a release, a tag, and a place that is none are refused before anything is asked'
home
digest=${new#*@}
for image in "ghcr.io/cyfrworks/cyfr@$digest" ghcr.io/cyfrworks/cyfr-v2-tryout:latest "ghcr.io/other/cyfr-v2-tryout@$digest" "$new;id" ''; do
  deploys 64 "$image"
  [ ! -s "$CALLS" ] || fail "$image: $(cat "$CALLS")"
done
deploys 64
TRYOUT_HOST='-oProxyCommand=id' deploys 64 "$new"
TRYOUT_FOLDER='/srv/$(id)' deploys 64 "$new"
TRYOUT_FOLDER=/srv/../etc deploys 64 "$new"
untouched || fail 'it was changed'

begin 'settings that are not whole are refused, before an image and before a home is asked'
deploys 0 --check
[ ! -s "$CALLS" ] || fail "the check asked: $(cat "$CALLS")"
for asked in --check "$new"; do
  for wrong in TRYOUT_HOST= TRYOUT_FOLDER= TRYOUT_KEY= TRYOUT_KEY=$'\n' 'TRYOUT_KEY= ' TRYOUT_KEY=key "TRYOUT_KEY=$(cat "$S/shut")" \
    TRYOUT_HOST_KEYS= TRYOUT_HOST_KEYS=$'\n' "TRYOUT_HOST_KEYS=other.invalid ${TRYOUT_HOST_KEYS#* }"; do
    (export "${wrong?}"; deploys 64 "$asked") || fail "${wrong%%=*} was taken: ${wrong#*=}"
    [ ! -s "$CALLS" ] || fail "$wrong: $(cat "$CALLS")"
  done
done
untouched || fail 'it was changed'

begin 'a key of the host that does not read, or is revoked, is none, and one good key beside it is enough'
one=${TRYOUT_HOST_KEYS#* }
ssh-keygen -q -t ed25519 -N '' -C test -f "$S/other"
other=$(cut -d' ' -f1,2 "$S/other.pub")
keys() { # WANT LINE...
  local want=$1
  shift
  (TRYOUT_HOST_KEYS=$(printf '%s\n' "$@"); export TRYOUT_HOST_KEYS; deploys "$want" --check) || fail "exit is not $want for: $*"
}
keys 64 "tryout.invalid ssh-ed25519 AAAAnot-a-key"
keys 64 "tryout.invalid ssh-ed25519 ${one:12:40}"
keys 64 "tryout.invalid ssh-rsa ${one#* }"
keys 64 "tryout.invalid ssh-ed25519"
keys 64 "@revoked tryout.invalid $one"
keys 64 "@revoked * $one" "tryout.invalid $one"
keys 64 "tryout.invalid $one" "@revoked tryout.invalid $one"
keys 64 "@cert-authority tryout.invalid $one"
keys 0 "tryout.invalid ssh-ed25519 AAAAnot-a-key" "tryout.invalid $one"
keys 0 "@revoked tryout.invalid $other" "# said" "tryout.invalid,other.invalid $one a comment"
keys 0 "$(printf 'tryout.invalid %s\n' "$one" >"$S/hashed" && ssh-keygen -q -H -f "$S/hashed" >/dev/null 2>&1 && cat "$S/hashed")"

begin 'the workflow asks for its settings before it builds, and builds before it pushes'
order=$(grep -oE 'tryout\.sh --check|docker build|stack-smoke\.sh|docker push|tryout\.sh "\$DIGEST"' "$root/.github/workflows/v2-tryout.yml" | paste -sd ,)
[ "$order" = 'tryout.sh --check,docker build,stack-smoke.sh,docker push,tryout.sh "$DIGEST"' ] || fail "$order"

echo 'every case passed'
