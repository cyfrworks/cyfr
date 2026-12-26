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
  'save --output '*) cp "$ARCHIVE" "$3" ;;
  load*) gzip -dc >"$LOADED" && [ -z "${NO_ROOM:-}" ] ;;
  'image inspect'*) echo "${THERE:-$BY_CONFIG}" ;;
  'image ls'*) printf 'cyfr-v2-tryout:%s\n' "$OLD" "$NEW" ;;
  *' ps --quiet cyfrd') echo cyfrd-id ;;
  inspect*) echo "${RUNS:-true 0} ${RUNS_IMAGE:-${THERE:-$BY_CONFIG}}" ;;
esac
STUB
# What `sed` writes to is there by the time it runs: who may read the next
# settings at that moment is noted, and then it is the machine's own `sed`.
export MODES=$S/modes
cat >"$S/bin/sed" <<'STUB'
#!/usr/bin/env bash
[ ! -e deploy/v2/.env.next ] || stat -c %a deploy/v2/.env.next >>"$MODES"
PATH=${PATH#"${0%/*}":} exec sed "$@"
STUB
printf '#!/bin/sh\n' >"$S/bin/sleep"
chmod +x "$S"/bin/*
ssh-keygen -q -t ed25519 -N '' -C test -f "$S/key"
ssh-keygen -q -t ed25519 -N secret -C test -f "$S/shut"
TRYOUT_KEY=$(cat "$S/key")
TRYOUT_HOST_KEYS="tryout.invalid $(cut -d' ' -f1,2 "$S/key.pub")"
export TRYOUT_HOST=cyfr@tryout.invalid TRYOUT_KEY TRYOUT_HOST_KEYS TRYOUT_FOLDER=$S/home

OLD=$(printf '0%.0s' {1..40}) NEW=$(printf 'a%.0s' {1..40})
BY_CONFIG=sha256:$(printf 'c%.0s' {1..64}) BY_MANIFEST=sha256:$(printf 'd%.0s' {1..64}) LAYER=sha256:$(printf 'e%.0s' {1..64})
export OLD NEW BY_CONFIG ARCHIVE=$S/archive LOADED=$S/loaded
old=cyfr-v2-tryout:$OLD new=cyfr-v2-tryout:$NEW
# archive TAG: an image as Docker saves one, whose id is one of the two.
archive() {
  mkdir -p "$S/image"
  printf '[{"Config":"blobs/sha256/%s","RepoTags":["%s"],"Layers":["blobs/sha256/%s"]}]' "${BY_CONFIG#*:}" "$1" "${LAYER#*:}" >"$S/image/manifest.json"
  printf '{"manifests":[{"digest":"%s"}]}' "$BY_MANIFEST" >"$S/image/index.json"
  tar -cf "$ARCHIVE" -C "$S/image" "${@:2}"
}
archive "$new" manifest.json index.json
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
# Whatever the account there lets others read, and whatever a run that was
# cut short left behind.
umask 022
echo left >"$S/home/deploy/v2/.env.next"
chmod 644 "$S/home/deploy/v2/.env.next"
: >"$MODES"
deploys 0 "$new"
[ "$(cat "$MODES")" = 600 ] || fail "others could read its next settings as they were written: $(cat "$MODES")"
[ ! -e "$S/home/deploy/v2/.env.next" ] || fail 'its next settings were left behind'
[ "$(cat "$S/home/deploy/v2/.env")" = "CYFRD_IMAGE=$new
CYFR_HOST=home.example
LOCUS_RUNTIME_KEY=k|&" ] || fail "its settings: $(cat "$S/home/deploy/v2/.env")"
[ "$(stat -c %a "$S/home/deploy/v2/.env")" = 600 ] || fail 'others can read its settings'
[ "$(cat "$S/home/deploy/v2/data/home/home.json")" = mine ] || fail 'its description was changed'
while IFS= read -r file; do
  case $file in '' | '#'*) continue ;; esac
  cmp -s "$root/$file" "$S/home/$file" || fail "$file was not sent"
done <"$root/deploy/v2/files"
cmp -s "$ARCHIVE" "$LOADED" || fail 'what was loaded there is not what was saved here'
if grep -E 'docker (pull|push|login)|ghcr\.io' "$CALLS"; then fail 'a registry was asked'; fi
grep -qx "docker image rm $old" "$CALLS" || fail "the image before it is still there: $(cat "$CALLS")"
grep -q '^docker compose --project-directory deploy/v2 up --detach' "$CALLS" || fail "$(cat "$CALLS")"
[ "$(grep -c '^ssh ' "$CALLS")" = "$(grep -c -- "-o StrictHostKeyChecking=yes -o UserKnownHostsFile=[^ ]*/hosts -- cyfr@tryout.invalid" "$CALLS")" ] ||
  fail "a host nobody vouched for: $(cat "$CALLS")"

begin 'an installation that is no try-out home is left as it is'
home
rm "$S/home/cyfr-v2-tryout"
deploys 1 "$new"
untouched && ! grep -q '^docker' "$CALLS" || fail "$(cat "$CALLS")"

begin 'an image is taken by either of its own ids and by no other, before anything is changed'
home
THERE=$BY_MANIFEST deploys 0 "$new"
for there in "$LAYER" "sha256:$(printf 'f%.0s' {1..64})" "${BY_CONFIG%?}" "${BY_CONFIG#*:}" "$BY_CONFIG $BY_MANIFEST" 'none'; do
  home
  THERE=$there deploys 1 "$new"
  untouched && ! grep -q ' up ' "$CALLS" || fail "$there was taken: $(cat "$CALLS")"
done

begin 'an image that does not arrive, or is saved as another, changes nothing'
home
NO_ROOM=1 deploys 1 "$new"
untouched && ! grep -q ' up ' "$CALLS" || fail "$(cat "$CALLS")"
archive "$old" manifest.json index.json
deploys 1 "$new"
untouched && ! grep -q 'docker load' "$CALLS" || fail "$(cat "$CALLS")"
# Of a Docker that writes no index the configuration alone is known.
archive "$new" manifest.json
THERE=$BY_MANIFEST deploys 1 "$new"
untouched || fail 'an id nobody vouched for was taken'
deploys 0 "$new"
archive "$new" manifest.json index.json

begin 'a home that does not stay up is a failure'
home
RUNS='true 3' deploys 1 "$new"
RUNS='false 0' deploys 1 "$new"
RUNS_IMAGE=$LAYER deploys 1 "$new"

begin 'a release, a tag, and a place that is none are refused before anything is asked'
home
for image in "ghcr.io/cyfrworks/cyfr:$NEW" "ghcr.io/cyfrworks/$new" cyfr-v2-tryout:latest cyfr-v2-tryout cyfrd:ci "$BY_CONFIG" "$new;id" ''; do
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

begin 'the workflow asks for its settings before it builds, proves what it sends, and may write no package'
workflow=$root/.github/workflows/v2-tryout.yml
order=$(grep -oE 'tryout\.sh --check|image-build|docker tag cyfrd:ci "\$IMAGE"|stack-smoke\.sh --image "\$IMAGE"|tryout\.sh "\$IMAGE"' "$workflow" | paste -sd ,)
[ "$order" = 'tryout.sh --check,image-build,docker tag cyfrd:ci "$IMAGE",stack-smoke.sh --image "$IMAGE",tryout.sh "$IMAGE"' ] || fail "$order"
if grep -nE 'packages:|docker (login|push)|ghcr\.io' "$workflow"; then fail 'it can publish'; fi
if grep -nE 'packages: *write|write-all' "$root"/.github/workflows/v2-*.yml; then fail 'a workflow of V2 may write a package'; fi

echo 'every case passed'
