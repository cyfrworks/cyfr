#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/janitor.sh against planted state: a stand-in docker
# (tests/image-stub.sh) holding containers, networks, volumes and images
# named for live and finished runs, heavy-check holder records, image
# locks and uses, run, log and evidence directories, the install-screen
# proof's scratch directories and its base-image cache, under a toy
# repository with three worktrees and a clone; then the janitor and the
# proof's prepare.sh each waiting for the cache's lock. Each janitor run's
# output is printed, indented. It needs git, python3, flock, pgrep, setsid
# and Linux's /proc, and no Docker, database or build; prepare.sh's case
# needs Ubuntu's cloud image keyring (/usr/share/keyrings, ubuntu-keyring)
# and says it is skipped without it.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-janitor-test.XXXXXX")
S=$(cd "$S" && pwd -P)
export ROOT S

cleanup() {
  local p
  if [ -s "$S/pids" ]; then
    while read -r p; do kill "$p" 2>/dev/null || :; done <"$S/pids"
  fi
  # The cache's sets are read-only, as prepare.sh leaves them.
  chmod -R u+w "$S" 2>/dev/null
  rm -rf "$S"
}
trap 'cleanup 2>/dev/null || :' EXIT

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR DOCKER_DEFAULT_PLATFORM STUB_PLATFORM PROOF_RUN_PREFIX
export GIT_CEILING_DIRECTORIES="$S" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$S/run" "$S/tmp"
export XDG_RUNTIME_DIR="$S/run" HEAVY_CHECK_LOCK="$S/hc.lock" JANITOR_TMP="$S/tmp" CYFR_PROOF_CACHE="$S/cache"
STATE="$S/run/cyfr-image"
mkdir -p -m 700 "$STATE"

# shellcheck source=image-stub.sh
. "$ROOT/tests/image-stub.sh"
stub_docker

case_name=
fail() { echo "FAIL: $case_name: $*" >&2; exit 1; }
begin() { case_name=$1; echo "case $case_name"; }

# A bounded wait on an observable condition: `until_true 10 test -e file`.
until_true() {
  local limit=$(( $1 * 10 )) n=0
  shift
  until "$@" 2>/dev/null; do
    n=$((n + 1)); [ "$n" -lt "$limit" ] || return 1
    sleep 0.1
  done
}

live_pid() { sleep 600 >/dev/null 2>&1 & echo $! >>"$S/pids"; echo $!; }
# Sets the modification time of each path to DAYS ago: age DAYS PATH...
age() { python3 -I -c 'import os, sys, time
t = time.time() - float(sys.argv[1]) * 86400
for p in sys.argv[2:]:
    os.utime(p, (t, t))' "$@"; }
inode() { ls -id "$1" | awk '{print $1}'; }
dead_pid() { ( exit 0 ) & local p=$!; wait "$p"; echo "$p"; }
OLD=2026-01-01T00:00:00Z
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
plant_image() { printf 'tag=%s\nlabel=%s\ncreated=%s\n' "$1" "$2" "$3" >"$(image_file "$1")"; }
plant_container() { printf 'image=%s\n' "${2:-busybox}" >"$DOCKER_STUB/containers/$1"; }
record() { printf 'pid=%s quarter=1 cpus=0,1,8,9 since=2026-10-29T00:00:00+0000 hold=2700s %s checkout=/x command=run pid=1 group=1\n' "$1" "$2" >"$3"; }
# Runs the janitor from the toy repository: janitor RUN-NAME ARGS...
janitor() {
  local name=$1 status=0
  shift
  (cd "$S/repo" && scripts/janitor.sh "$@") >"$S/$name.out" 2>&1 || status=$?
  sed 's/^/    /' "$S/$name.out"
  return "$status"
}
has() { grep -qxF -- "$2" "$S/$1.out" || fail "the $1 run did not say: $2"; }
lacks() { if grep -qF -- "$2" "$S/$1.out"; then fail "the $1 run named: $2"; fi; }
gone() { [ ! -e "$1" ] || fail "${1#"$S"/} is still there"; }
there() { [ -e "$1" ] || fail "${1#"$S"/} went"; }

toy_repo "$S/repo"
# The install-screen proof's files the janitor reads: prepare.sh with its
# inputs, and base-image.sh, whose pin each worktree varies below.
proof="tests/install-screen-proof"
mkdir -p "$S/repo/$proof/guest"
cp "$ROOT/$proof/prepare.sh" "$ROOT/$proof/base-image.sh" "$S/repo/$proof/"
printf 'FROM scratch\nCOPY guest/ /proof/\n' >"$S/repo/$proof/Dockerfile"
printf '#!/bin/sh\n' >"$S/repo/$proof/guest/boot.sh"
git -C "$S/repo" add -A
git -C "$S/repo" -c user.name=test -c user.email=test@invalid commit -q -m proof
git -C "$S/repo" worktree add -q --detach "$S/wt2"
git -C "$S/repo" worktree add -q --detach "$S/wt3"
git clone -q "$S/repo" "$S/clone"

# Rule 1: run objects. seed is any ten hex digits.
seed=aaaaaaaaaa
d1=$(dead_pid); d2=$(dead_pid); d3=$(dead_pid); d4=$(dead_pid); d5=$(dead_pid); d6=$(dead_pid)
l1=$(live_pid)
setsid sleep 600 >/dev/null 2>&1 & group=$!; echo "$group" >>"$S/pids"
until_true 10 eval '[ "$(ps -o pgid= -p "$group" | tr -d " ")" = "$group" ]' || fail "setsid did not make $group a group leader"
watchdog=$(live_pid)
for pid in "$d1" "$d2"; do
  plant_container "cyfr-$seed-$pid-compose-proof-cyfr-1"
  touch "$DOCKER_STUB/networks/cyfr-$seed-$pid-net" "$DOCKER_STUB/volumes/cyfr-$seed-$pid-data"
  plant_image "cyfr-$seed-$pid-cyfr-tailscale-standin:run1" '' "$OLD"
done
l2=$(live_pid)
for pid in "$l1" "$l2" "$d3" "$d4" "$d5" "$d6"; do plant_container "cyfr-$seed-$pid-proof"; done
# A record at a path outside the four quarters, the whole-machine record of
# a worktree on an earlier heavy-check, whose group lives.
record "$d6" "group=$group watchdog=$(dead_pid)" "$HEAVY_CHECK_LOCK.holder"
record "$d3" "group=$group watchdog=$(dead_pid)" "$HEAVY_CHECK_LOCK.quarter1.holder"
record "$d4" "group=$(dead_pid) watchdog=$watchdog" "$HEAVY_CHECK_LOCK.quarter2.holder"
record "$d5" '' "$HEAVY_CHECK_LOCK.quarter3.holder"
# A stale record, its group and watchdog gone, for a pid that still lives.
record "$l2" "group=$(dead_pid) watchdog=$(dead_pid)" "$HEAVY_CHECK_LOCK.quarter4.holder"
plant_container other-project-db
# Rule 1: the install-screen proof's scratch directories, one of a finished
# run and one of a live run, beside another directory named under the
# finished run's prefix, which that run may keep, and one under no prefix.
scratch_done="$S/tmp/cyfr-$seed-$d1-install-screen.Ab12Cd"
scratch_live="$S/tmp/cyfr-$seed-$l1-install-screen.Ef34Gh"
mkdir -p "$scratch_done/seed" "$scratch_live" "$S/tmp/cyfr-$seed-$d1-cyfr-browser-Ij56Kl" "$S/tmp/cyfr-install-screen.Mn78Op"
echo key >"$scratch_done/key"
echo password >"$scratch_done/seed/password"

# Rule 2: labelled images, each kept for one reason alone or removable.
base=$(cd "$S/repo" && scripts/image.sh --tag-only locus)
t0=cyfr-locus:in-00000000000000000000
t2=cyfr-locus:in-22222222222222222222
t3=cyfr:in-33333333333333333333
t4=cyfr-locus:in-44444444444444444444
t5=cyfr-locus:in-55555555555555555555
plant_image "$base" "${base##*:in-}" "$OLD"
plant_image "$t0" "${t0##*:in-}" "$OLD"
plant_image "$t2" "${t2##*:in-}" "$OLD"
user=$(live_pid)
printf '%s\n' "$(dead_pid)" "$user" >"$STATE/${t2##*:in-}.uses"
plant_image "$t3" "${t3##*:in-}" "$OLD"
plant_container uses-t3 "$t3"
plant_image "$t4" "${t4##*:in-}" "$NOW"
plant_image "$t5" 'another-label' "$OLD"
plant_image cyfr-locus:c2c6 '' "$OLD"
# Tags made by hand: one a container uses, one made today, and another
# project's, beside the old unused cyfr-locus:c2c6.
plant_image cyfr:hand-used '' "$OLD"
plant_container uses-hand cyfr:hand-used
plant_image cyfr:hand-young '' "$NOW"
# Six and a half days old: inside the week by half a day.
plant_image cyfr:hand-sixdays '' "$(date -u -d '156 hours ago' +%Y-%m-%dT%H:%M:%SZ)"
plant_image other-project:old '' "$OLD"
# A worktree whose tag could be read before, and no longer can.
printf '# wt3\n' >>"$S/wt3/deny.toml"
t6=$(cd "$S/wt3" && scripts/image.sh --tag-only locus)
plant_image "$t6" "${t6##*:in-}" "$OLD"
printf 'ADD deny.toml /x\n' >>"$S/wt3/Dockerfile.locus"

# Rule 2: the install-screen proof's images, one a worktree produces and
# one none does; wt3's prepare.sh cannot read a symlink among its inputs.
tp=$(cd "$S/repo" && "$proof/prepare.sh" --tag-only)
[[ $tp =~ ^cyfr-install-screen:in-[0-9a-f]{20}$ ]] || fail "prepare.sh --tag-only printed $tp"
tq=cyfr-install-screen:in-77777777777777777777
plant_image "$tp" "${tp##*:in-}" "$OLD"
plant_image "$tq" "${tq##*:in-}" "$OLD"
ln -s boot.sh "$S/wt3/$proof/guest/link.sh"

# Rule 7: the base-image cache. The repository pins the real sum; wt2, by
# an uncommitted edit, another; wt3's file has no readable pin; the clone,
# which is no worktree, pins one that therefore goes.
sum0=$(sed -n 's/^CLOUD_IMAGE_SHA256=//p' "$S/repo/$proof/base-image.sh")
sum2=2222222222222222222222222222222222222222222222222222222222222222
sum3=3333333333333333333333333333333333333333333333333333333333333333
sum4=4444444444444444444444444444444444444444444444444444444444444444
sum5=5555555555555555555555555555555555555555555555555555555555555555
sed -i "s/^CLOUD_IMAGE_SHA256=.*/CLOUD_IMAGE_SHA256=$sum2/" "$S/wt2/$proof/base-image.sh"
sed -i 's/^CLOUD_IMAGE_SHA256=\(.*\)$/CLOUD_IMAGE_SHA256="\1"/' "$S/wt3/$proof/base-image.sh"
sed -i "s/^CLOUD_IMAGE_SHA256=.*/CLOUD_IMAGE_SHA256=$sum5/" "$S/clone/$proof/base-image.sh"
for sum in "$sum0" "$sum2" "$sum3" "$sum4" "$sum5"; do
  mkdir -p "$S/cache/$sum"
  echo image >"$S/cache/$sum/ubuntu-26.04-server-cloudimg-amd64.img"
  chmod 0444 "$S/cache/$sum"/*
  chmod 0555 "$S/cache/$sum"
done
mkdir -p "$S/cache/.fetch-123" "$S/cache/notasum"
echo partial >"$S/cache/.fetch-123/part"
echo other >"$S/cache/notasum/file"
age 30 "$S/cache/$sum0" "$S/cache/$sum2" "$S/cache/$sum3" "$S/cache/$sum5" "$S/cache/.fetch-123" "$S/cache/notasum"
age 0.5 "$S/cache/$sum4"

# Rules 4 and 5: run, log and evidence directories.
run_dir() { # NAME RUNNER-PID: a runner directory with its pid
  mkdir -p "$S/tmp/$1"
  echo "$2" >"$S/tmp/$1/runner-pid"
}
run_dir cyfr-t.r1 "$(dead_pid)"; mkdir -p "$S/tmp/cyfr-t.r1/p1"; echo "export CYFR_TEST_CORES='1'" >"$S/tmp/cyfr-t.r1/p1.env"
run_dir cyfr-t.r4 "$(live_pid)"; mkdir -p "$S/tmp/cyfr-t.r4/p1"
run_dir cyfr-t.r5 "$(dead_pid)"; mkdir -p "$S/tmp/cyfr-t.r5/p1"
run_dir cyfr-t.r7 "$(dead_pid)"; mkdir -p "$S/tmp/cyfr-t.r7/p1"
mkdir -p "$S/tmp/cyfr-stage.nightly.a" "$S/tmp/cyfr-stage.save.c" \
  "$S/tmp/cyfr-evidence.install-screen-case2.d" "$S/tmp/cyfr-evidence.install-screen-case3.e"
# Rule 5: what a check left in the folder, old and young, beside what a
# person keeps there and the record of the host's load.
mkdir -p "$S/tmp/go-build123/x"
# What a Go test left with folders its owner cannot write (a pack's
# read-only parts), which rm -rf alone cannot empty.
mkdir -p "$S/tmp/TestPacks1234/001/part/p0"; echo pack >"$S/tmp/TestPacks1234/001/part/p0/f0"
chmod 0444 "$S/tmp/TestPacks1234/001/part/p0/f0"
chmod 0555 "$S/tmp/TestPacks1234/001/part/p0" "$S/tmp/TestPacks1234/001/part"
echo leak >"$S/tmp/cyfr-opus-teller-12345-1"; echo young >"$S/tmp/cyfr-seed-12345-1"
# Old at its top, and written in since.
mkdir -p "$S/tmp/cyfr-written.Ab12Cd/logs"
echo now >"$S/tmp/cyfr-written.Ab12Cd/logs/today"
# What somebody keeps there, each older than any run's.
mkdir -p "$S/tmp/for-the-user/day" "$S/tmp/cyfr-notes-20261225"
echo theirs >"$S/tmp/for-the-user/day/picture"; echo theirs >"$S/tmp/review-1849.md"; echo theirs >"$S/tmp/tmp.Ab12Cd"
echo line >"$S/tmp/heavy-check.log"; echo line >"$S/tmp/heavy-check.log.1"
# An old entry that is a symlink to a folder outside, which is not the
# janitor's to empty.
mkdir -p "$S/outside"; echo theirs >"$S/outside/kept"
ln -s "$S/outside" "$S/tmp/go-build99"
touch -h -d '8 days ago' "$S/tmp/go-build99"
age 8 "$S/outside" "$S/outside/kept"
age 4 "$S"/tmp/cyfr-t.r1 "$S"/tmp/cyfr-t.r7
age 1 "$S/tmp/cyfr-t.r5" "$S/tmp/cyfr-stage.save.c" "$S/tmp/cyfr-evidence.install-screen-case3.e" "$S/tmp/cyfr-seed-12345-1"
# A run directory and an install-screen scratch directory are rule 4's and
# rule 1's, however old.
age 8 "$S/tmp/cyfr-stage.nightly.a" "$S/tmp/cyfr-evidence.install-screen-case2.d" "$S/tmp/cyfr-t.r4" "$scratch_live" \
  "$S/tmp/go-build123/x" "$S/tmp/go-build123" "$S/tmp/TestPacks1234/001/part/p0/f0" "$S/tmp/TestPacks1234/001/part/p0" \
  "$S/tmp/TestPacks1234/001/part" "$S/tmp/TestPacks1234/001" "$S/tmp/TestPacks1234" "$S/tmp/cyfr-opus-teller-12345-1" \
  "$S/tmp/cyfr-written.Ab12Cd" "$S/tmp/for-the-user/day/picture" \
  "$S/tmp/for-the-user/day" "$S/tmp/for-the-user" "$S/tmp/cyfr-notes-20261225" "$S/tmp/review-1849.md" "$S/tmp/tmp.Ab12Cd" \
  "$S/tmp/heavy-check.log" "$S/tmp/heavy-check.log.1"

# Rule 6: uses with dead and live pids.
h6=66666666666666666666
printf '%s\n' "$(dead_pid)" "$user" "$(dead_pid)" >"$STATE/$h6.uses"
touch "$STATE/$h6.lock"

snapshot() {
  (cd "$S" && find docker/images docker/containers docker/networks docker/volumes tmp run cache -type f -print0 |
    LC_ALL=C sort -z | xargs -0 cksum)
}

begin '--dry-run names what it would remove and removes nothing'
snapshot >"$S/before"
: >"$DOCKER_STUB/calls"
janitor dry --dry-run || fail "the dry run exited $?"
snapshot >"$S/after"
diff "$S/before" "$S/after" >/dev/null || fail "the dry run changed: $(diff "$S/before" "$S/after" | head -5 | tr '\n' ' ')"
if grep -E '^(rm|network rm|volume rm|image rm|image prune|builder|run) ' "$DOCKER_STUB/calls"; then fail 'the dry run called a removal'; fi
has dry "would remove container cyfr-$seed-$d1-compose-proof-cyfr-1"
has dry "would remove image $t0"
has dry "would remove directory $S/tmp/cyfr-t.r1"
has dry "would remove 2 dead uses of $h6"
has dry "would remove image $tq"
has dry "would remove directory $S/tmp/cyfr-evidence.install-screen-case2.d"
has dry "would remove base-image $S/cache/$sum3"
has dry "would remove directory $scratch_done"
has dry "would remove image cyfr-locus:c2c6"
has dry "would remove file $S/tmp/cyfr-opus-teller-12345-1"

lock_inode=$(inode "$STATE/$h6.lock")
# Old, and not to be read to its end.
mkdir -p "$S/tmp/cyfr-closed.Ab12Cd/shut"; age 8 "$S/tmp/cyfr-closed.Ab12Cd/shut" "$S/tmp/cyfr-closed.Ab12Cd"
chmod 0000 "$S/tmp/cyfr-closed.Ab12Cd/shut"
begin 'rule 1: a finished run, by its record or by no record and no process, loses its objects'
: >"$DOCKER_STUB/calls"
janitor main || fail "the janitor exited $?"
for pid in "$d1" "$d2"; do
  gone "$DOCKER_STUB/containers/cyfr-$seed-$pid-compose-proof-cyfr-1"
  gone "$DOCKER_STUB/networks/cyfr-$seed-$pid-net"
  gone "$DOCKER_STUB/volumes/cyfr-$seed-$pid-data"
  gone "$(image_file "cyfr-$seed-$pid-cyfr-tailscale-standin:run1")"
  has main "removed container cyfr-$seed-$pid-compose-proof-cyfr-1"
  has main "removed network cyfr-$seed-$pid-net"
  has main "removed volume cyfr-$seed-$pid-data"
  has main "removed image cyfr-$seed-$pid-cyfr-tailscale-standin:run1"
  grep -qxF "rm -f -v cyfr-$seed-$pid-compose-proof-cyfr-1" "$DOCKER_STUB/calls" || fail 'a container went without rm -f -v'
done

begin 'rule 1: a run is kept while its pid, its group or its watchdog lives, or its record names no group'
has main "kept container cyfr-$seed-$l1-proof: its pid $l1 is alive"
has main "kept container cyfr-$seed-$d3-proof: a process of its group $group is alive"
has main "kept container cyfr-$seed-$d4-proof: its watchdog $watchdog is alive"
has main "kept container cyfr-$seed-$d5-proof: its holder record names no group"
has main "kept container cyfr-$seed-$d6-proof: a process of its group $group is alive"
has main "kept container cyfr-$seed-$l2-proof: its pid $l2 is alive"
for pid in "$l1" "$l2" "$d3" "$d4" "$d5" "$d6"; do there "$DOCKER_STUB/containers/cyfr-$seed-$pid-proof"; done
there "$DOCKER_STUB/containers/other-project-db"; lacks main other-project-db

begin "rule 1: the install-screen proof's scratch directory, holding a guest's key, goes once its run is finished"
gone "$scratch_done"; has main "removed directory $scratch_done"
there "$scratch_live"; has main "kept directory $scratch_live: its pid $l1 is alive"
there "$S/tmp/cyfr-$seed-$d1-cyfr-browser-Ij56Kl"; lacks main cyfr-browser-Ij56Kl
there "$S/tmp/cyfr-install-screen.Mn78Op"; lacks main cyfr-install-screen.Mn78Op

begin 'rule 2: an old image no worktree produces, no live use names and no container uses goes; each reason alone keeps one'
gone "$(image_file "$t0")"; has main "removed image $t0"
has main "kept image $base: a worktree produces it"
has main "kept image $t2: a live use names it (pid $user)"
has main "kept image $t3: a container uses it"
has main "kept image $t4: it is younger than 24 hours"
for t in "$base" "$t2" "$t3" "$t4" "$t5"; do there "$(image_file "$t")"; done
lacks main "$t5"

begin "rule 2: a tag made by hand of cyfr or cyfr-locus goes once a week old and unused; another project's is not touched"
gone "$(image_file cyfr-locus:c2c6)"; has main 'removed image cyfr-locus:c2c6'
grep -qxF 'image rm cyfr-locus:c2c6' "$DOCKER_STUB/calls" || fail 'the hand tag went other than by image rm without force'
has main 'kept image cyfr:hand-used: a container uses it'; there "$(image_file cyfr:hand-used)"
has main 'kept image cyfr:hand-young: it is younger than seven days'; there "$(image_file cyfr:hand-young)"
has main 'kept image cyfr:hand-sixdays: it is younger than seven days'; there "$(image_file cyfr:hand-sixdays)"
there "$(image_file other-project:old)"; lacks main other-project
grep -qxF "image rm $t0" "$DOCKER_STUB/calls" || fail 'the old image went other than by image rm without force'
grep -qxF 'image prune -f --filter label=works.cyfr.image-inputs' "$DOCKER_STUB/calls" || fail 'no labelled dangling prune'

begin 'rule 2: a worktree whose tag cannot be read is named and keeps nothing'
has main "worktree $S/wt3: no tag (65)"
gone "$(image_file "$t6")"; has main "removed image $t6"

begin "rule 2: the install-screen proof's image goes when no worktree's prepare.sh produces its tag"
has main "kept image $tp: a worktree produces it"; there "$(image_file "$tp")"
has main "removed image $tq"; gone "$(image_file "$tq")"
has main "worktree $S/wt3: no proof tag (1)"

begin 'rule 3: build cache unused for seven days is pruned'
grep -qxF 'builder prune -f --filter until=168h' "$DOCKER_STUB/calls" || fail 'no build-cache prune'
has main 'removed build-cache unused for 168h'

begin "rule 4: an old run directory of a dead runner goes; a live runner's and a young one stay"
gone "$S/tmp/cyfr-t.r1"; has main "removed directory $S/tmp/cyfr-t.r1"
gone "$S/tmp/cyfr-t.r7"; has main "removed directory $S/tmp/cyfr-t.r7"
has main "kept directory $S/tmp/cyfr-t.r4: its runner $(cat "$S/tmp/cyfr-t.r4/runner-pid") is alive"
for d in r4 r5; do there "$S/tmp/cyfr-t.$d"; done
lacks main cyfr-t.r5

begin 'rule 5: what a run left goes once nothing in it changed for seven days'
gone "$S/tmp/cyfr-stage.nightly.a"; there "$S/tmp/cyfr-stage.save.c"
has main "removed directory $S/tmp/cyfr-stage.nightly.a"
gone "$S/tmp/cyfr-evidence.install-screen-case2.d"; has main "removed directory $S/tmp/cyfr-evidence.install-screen-case2.d"
there "$S/tmp/cyfr-evidence.install-screen-case3.e"; lacks main cyfr-evidence.install-screen-case3.e
gone "$S/tmp/go-build123"; has main "removed directory $S/tmp/go-build123"
gone "$S/tmp/TestPacks1234"; has main "removed directory $S/tmp/TestPacks1234"
gone "$S/tmp/cyfr-opus-teller-12345-1"; has main "removed file $S/tmp/cyfr-opus-teller-12345-1"
there "$S/tmp/cyfr-seed-12345-1"; lacks main cyfr-seed-12345-1
there "$S/tmp/cyfr-t.r4"; there "$scratch_live"
there "$S/tmp/heavy-check.log"; there "$S/tmp/heavy-check.log.1"; lacks main heavy-check.log
[ ! -e "$S/tmp/go-build99" ] && [ ! -L "$S/tmp/go-build99" ] || fail 'an old symlink stayed'
has main "removed file $S/tmp/go-build99"
there "$S/outside/kept"

begin 'rule 5: a directory in which something changed since stays, whatever its own date, and one that cannot be read'
there "$S/tmp/cyfr-written.Ab12Cd/logs/today"
has main "kept directory $S/tmp/cyfr-written.Ab12Cd: $S/tmp/cyfr-written.Ab12Cd/logs changed within seven days"
there "$S/tmp/cyfr-closed.Ab12Cd/shut"; has main "kept directory $S/tmp/cyfr-closed.Ab12Cd: what is in it cannot all be read"

begin "rule 5: what no run named is somebody's own, and is not touched however old"
for own in for-the-user/day/picture cyfr-notes-20261225 review-1849.md tmp.Ab12Cd; do there "$S/tmp/$own"; lacks main "${own%%/*}"; done

begin "rule 5: an old entry that is not this user's stays"
# The janitor is told it is another user, so nothing in the folder is its
# own: the stand-in for an entry another user left there.
mkdir -p "$S/other-user"
printf '#!/bin/sh\nif [ "$1" = -u ]; then echo %s; else exec /usr/bin/id "$@"; fi\n' "$(( $(id -u) + 1 ))" >"$S/other-user/id"
chmod +x "$S/other-user/id"
echo theirs >"$S/tmp/go-build77"; age 8 "$S/tmp/go-build77"
PATH="$S/other-user:$PATH" janitor foreign || fail "the janitor exited $?"
there "$S/tmp/go-build77"; lacks foreign go-build77
rm -f "$S/tmp/go-build77"

begin 'nothing goes of an old entry that a folder is mounted in, neither of that folder nor beside it'
# A user and mount namespace mounts a tmpfs holding one old file below an old
# entry, for this user to write in; a namespace nested in it runs the
# janitor as this user again, without the namespace's root. Where unshare is
# refused (Ubuntu's AppArmor restricts unprivileged user namespaces) the case
# is skipped and says so.
if ! unshare -U -r -m true 2>/dev/null; then
  echo "    skipped: unshare refuses an unprivileged user and mount namespace here"
else
  mounted="$S/tmp/TestMounted1234"
  mkdir -p "$mounted/m"; echo beside >"$mounted/beside"; age 8 "$mounted/beside" "$mounted/m" "$mounted"
  status=0
  # shellcheck disable=SC2016
  unshare -U -r -m bash -c '
    mount -t tmpfs mounted "$1/m" && echo theirs >"$1/m/sentinel" && touch -d "8 days ago" "$1/m/sentinel" "$1/m" || exit 70
    status=0
    unshare -U --map-user="$2" --map-group="$3" bash -c "cd \"\$1/repo\" && scripts/janitor.sh" _ "$4" >"$4/mounted.out" 2>&1 || status=$?
    if [ -e "$1/m/sentinel" ]; then echo "sentinel stands" >>"$4/mounted.out"; fi
    exit "$status"' _ "$mounted" "$(id -u)" "$(id -g)" "$S" || status=$?
  sed 's/^/    /' "$S/mounted.out"
  [ "$status" = 1 ] || fail "the janitor exited $status, not 1"
  has mounted "failed directory $mounted: something is mounted in it, or that cannot be told"
  has mounted 'sentinel stands'
  there "$mounted/beside"
  rm -rf "$mounted"
fi

begin 'rule 2: a tag whose containers cannot be listed is kept, and the run says so and fails'
for unlisted in cyfr:hand-unlisted cyfr:in-99999999999999999999; do
  label=${unlisted##*:in-}; [ "$label" != "$unlisted" ] || label=
  plant_image "$unlisted" "$label" "$OLD"
  echo "ancestor=$unlisted" >"$DOCKER_STUB/ps-fail"
  status=0; janitor unlisted || status=$?
  rm -f "$DOCKER_STUB/ps-fail"
  [ "$status" != 0 ] || fail 'a failed listing left the run green'
  has unlisted "failed image $unlisted: its containers could not be listed: stub: the listing failed"
  there "$(image_file "$unlisted")"
  ! grep -qxF "image rm $unlisted" "$DOCKER_STUB/calls" || fail 'a tag whose containers could not be listed was removed'
  rm -f "$(image_file "$unlisted")"
done

begin 'rule 7: a base-image set no worktree pins goes once a day old; pinned, young and other entries stay'
has main "kept base-image $S/cache/$sum0: a worktree pins it"; there "$S/cache/$sum0/ubuntu-26.04-server-cloudimg-amd64.img"
has main "kept base-image $S/cache/$sum2: a worktree pins it"; there "$S/cache/$sum2"
has main "removed base-image $S/cache/$sum3"; gone "$S/cache/$sum3"
has main "removed base-image $S/cache/$sum5"; gone "$S/cache/$sum5"
has main "kept base-image $S/cache/$sum4: it changed within 24 hours"; there "$S/cache/$sum4"
has main "worktree $S/wt3: no base-image pin"
there "$S/cache/.fetch-123/part"; there "$S/cache/notasum/file"
lacks main .fetch-123; lacks main notasum

begin 'rule 6: dead uses go under the lock, and no lock file is ever removed'
[ "$(cat "$STATE/$h6.uses")" = "$user" ] || fail "the uses left: $(cat "$STATE/$h6.uses" | tr '\n' ' ')"
has main "removed 2 dead uses of $h6"
[ "$(inode "$STATE/$h6.lock")" = "$lock_inode" ] || fail 'the lock file was replaced'
[ -e "$STATE/${t0##*:in-}.lock" ] || fail "the removed image's lock file went"

begin '--keep-build-cache strikes rule 3'
: >"$DOCKER_STUB/calls"
janitor keep --keep-build-cache || fail "the janitor exited $?"
if grep -q '^builder ' "$DOCKER_STUB/calls"; then fail 'the build cache was pruned'; fi
has keep 'kept build-cache unused for 168h: --keep-build-cache strikes the rule'

begin 'a removal that fails exits 1 naming it, and keeps what it names'
plant_image "$t0" "${t0##*:in-}" "$OLD"
touch "$DOCKER_STUB/rm-fail"
status=0; janitor failing || status=$?
rm "$DOCKER_STUB/rm-fail"
[ "$status" = 1 ] || fail "exited $status, not 1"
grep -qF "failed image $t0: Error response from daemon: stub refuses $t0" "$S/failing.out" || fail 'the failed image removal is not named'
there "$(image_file "$t0")"

begin "a listing that fails fails the run; without the worktrees' list no image or base-image set goes"
# docker ps and git worktree list fail; everything else answers as before.
mkdir -p "$S/list-bin"
cat >"$S/list-bin/docker" <<EOF
#!/usr/bin/env bash
if [ "\$1" = ps ]; then echo 'stub: ps fails' >&2; exit 1; fi
exec $(command -v docker) "\$@"
EOF
cat >"$S/list-bin/git" <<EOF
#!/usr/bin/env bash
case " \$* " in *' worktree list '*) echo 'stub: worktree list fails' >&2; exit 128 ;; esac
exec $(command -v git) "\$@"
EOF
chmod +x "$S/list-bin/docker" "$S/list-bin/git"
dl=$(dead_pid)
plant_container "cyfr-$seed-$dl-listing"
# A gone run's network and scratch directory, which a container of the
# run the failed listing did not show could still hold.
gl=$(dead_pid)
touch "$DOCKER_STUB/networks/cyfr-$seed-$gl-net"
mkdir -p "$S/tmp/cyfr-$seed-$gl-install-screen.Qr90St"
sum8=8888888888888888888888888888888888888888888888888888888888888888
mkdir -p "$S/cache/$sum8"; age 30 "$S/cache/$sum8"
there "$(image_file "$t0")"
status=0; PATH="$S/list-bin:$PATH" janitor listing --keep-build-cache || status=$?
[ "$status" = 1 ] || fail "exited $status, not 1"
has listing 'failed listing containers: stub: ps fails'
has listing 'failed listing worktrees: stub: worktree list fails'
there "$DOCKER_STUB/containers/cyfr-$seed-$dl-listing"
there "$DOCKER_STUB/networks/cyfr-$seed-$gl-net"; lacks listing "network cyfr-$seed-$gl-net"
there "$S/tmp/cyfr-$seed-$gl-install-screen.Qr90St"
has listing "kept directory $S/tmp/cyfr-$seed-$gl-install-screen.Qr90St: the Docker objects could not all be listed"
there "$(image_file "$t0")"; lacks listing "$t0"
there "$S/cache/$sum8"; lacks listing "$sum8"
janitor listing-after --keep-build-cache || fail "the next run exited $?"
gone "$DOCKER_STUB/networks/cyfr-$seed-$gl-net"; gone "$S/tmp/cyfr-$seed-$gl-install-screen.Qr90St"

begin "a gone run whose container cannot be removed keeps its network, image and scratch directory"
mkdir -p "$S/rm-container-bin"
cat >"$S/rm-container-bin/docker" <<EOF
#!/usr/bin/env bash
if [ "\$1" = rm ]; then echo 'stub: rm fails' >&2; exit 1; fi
exec $(command -v docker) "\$@"
EOF
chmod +x "$S/rm-container-bin/docker"
gr=$(dead_pid)
plant_container "cyfr-$seed-$gr-proof"
touch "$DOCKER_STUB/networks/cyfr-$seed-$gr-net"
plant_image "cyfr-$seed-$gr-cyfr-tailscale-standin:run1" '' "$OLD"
mkdir -p "$S/tmp/cyfr-$seed-$gr-install-screen.Uv12Wx"
status=0; PATH="$S/rm-container-bin:$PATH" janitor rm-container --keep-build-cache || status=$?
[ "$status" = 1 ] || fail "exited $status, not 1"
has rm-container "failed container cyfr-$seed-$gr-proof: stub: rm fails"
there "$DOCKER_STUB/containers/cyfr-$seed-$gr-proof"
there "$DOCKER_STUB/networks/cyfr-$seed-$gr-net"
has rm-container "kept network cyfr-$seed-$gr-net: an object of its run before it could not be removed"
there "$(image_file "cyfr-$seed-$gr-cyfr-tailscale-standin:run1")"
there "$S/tmp/cyfr-$seed-$gr-install-screen.Uv12Wx"
has rm-container "kept directory $S/tmp/cyfr-$seed-$gr-install-screen.Uv12Wx: its run's Docker objects could not all be removed"
janitor rm-container-after --keep-build-cache || fail "the next run exited $?"
gone "$DOCKER_STUB/containers/cyfr-$seed-$gr-proof"; gone "$S/tmp/cyfr-$seed-$gr-install-screen.Uv12Wx"

# The interleavings of a janitor and an image.sh call for one tag, from a
# clone, which no worktree of the repository speaks for.
printf '# clone\n' >>"$S/clone/deny.toml"
tc=$(cd "$S/clone" && scripts/image.sh --tag-only locus)
hc=${tc##*:in-}

begin 'the janitor first: it removes the old image, and image.sh then builds it again'
rm -f "$(image_file "$t0")"
plant_image "$tc" "$hc" "$OLD"
: >"$DOCKER_STUB/calls"
janitor first || fail "the janitor exited $?"
has first "removed image $tc"
consumer=$(live_pid)
out=$(cd "$S/clone" && scripts/image.sh --for "$consumer" locus 2>"$S/err")
[ "$out" = "$tc" ] && grep -qxF "image: built $tc" "$S/err" || fail "image.sh said $out $(cat "$S/err")"
there "$(image_file "$tc")"

begin 'image.sh first: its use keeps the image from the janitor'
plant_image "$tc" "$hc" "$OLD"
out=$(cd "$S/clone" && scripts/image.sh --for "$consumer" locus 2>"$S/err")
grep -qxF "image: reused $tc" "$S/err" || fail "image.sh said $(cat "$S/err")"
janitor second || fail "the janitor exited $?"
has second "kept image $tc: a live use names it (pid $consumer)"
there "$(image_file "$tc")"

begin 'both waiting on the lock: never removed after image.sh printed its tag'
kill "$consumer"; until_true 10 eval '! ps -p "$consumer" >/dev/null'
plant_image "$tc" "$hc" "$OLD"
lock_inode=$(inode "$STATE/$hc.lock")
: >"$DOCKER_STUB/calls"
( exec 7>>"$STATE/$hc.lock"; flock 7; touch "$S/held"; until_true 60 test -e "$S/release" ) & holder=$!
until_true 10 test -e "$S/held" || fail 'the test could not take the lock'
janitor racing >/dev/null & racing=$!
until_true 60 grep -qF "image inspect -f {{index .Config.Labels \"works.cyfr.image-inputs\"}} $tc" "$DOCKER_STUB/calls" ||
  fail 'the janitor never reached the image'
consumer=$(live_pid)
(cd "$S/clone" && scripts/image.sh --for "$consumer" locus >"$S/racing-image.out" 2>&1) & imaging=$!
sleep 1
ps -p "$racing" >/dev/null || fail 'the janitor did not wait for the lock'
if grep -qxF "image rm $tc" "$DOCKER_STUB/calls"; then fail 'the janitor removed the image under a lock it did not hold'; fi
[ ! -s "$S/racing-image.out" ] || fail "image.sh did not wait for the lock: $(cat "$S/racing-image.out")"
touch "$S/release"; wait "$holder"
wait "$racing" || fail "the janitor exited $?"
wait "$imaging" || fail "image.sh exited $?"
grep -qxF "$tc" "$S/racing-image.out" || fail "image.sh printed: $(cat "$S/racing-image.out")"
there "$(image_file "$tc")"
grep -qxF "$consumer" "$STATE/$hc.uses" || fail 'the use is not recorded'
removal=$(grep -nxF "image rm $tc" "$DOCKER_STUB/calls" | cut -d: -f1 | head -1)
if [ -n "$removal" ]; then
  build=$(grep -n "^build .*--tag $tc -\$" "$DOCKER_STUB/calls" | cut -d: -f1 | tail -1)
  [ -n "$build" ] && [ "$build" -gt "$removal" ] || fail 'the image was removed and image.sh did not build it again'
  echo '    the janitor took the lock first; image.sh built the tag again'
else
  echo "    image.sh took the lock first; the janitor kept the tag"
fi
[ "$(inode "$STATE/$hc.lock")" = "$lock_inode" ] || fail 'the lock file was replaced'

# Whether a process whose command line matches the extended regex $1 has
# the file $2 open.
holds_open() {
  local pid fd
  for pid in $(pgrep -f -- "$1"); do
    for fd in /proc/"$pid"/fd/*; do
      [ "$(readlink "$fd" 2>/dev/null)" != "$2" ] || return 0
    done
  done
  return 1
}

begin "rule 8: the record of the host's load past 64 MiB becomes its .1, replacing the one there; a dry run only says so"
truncate -s 65M "$S/tmp/heavy-check.log"
echo older >"$S/tmp/heavy-check.log.1"
janitor rotate-dry --dry-run || fail "the dry run exited $?"
has rotate-dry "would rotate record $S/tmp/heavy-check.log"
[ "$(stat -c %s "$S/tmp/heavy-check.log")" = $((65 * 1024 * 1024)) ] || fail 'the dry run rotated the record'
# A check that opened the record before the rotation appends after it.
record_inode=$(inode "$S/tmp/heavy-check.log")
exec {writer}>>"$S/tmp/heavy-check.log"
janitor rotate || fail "the janitor exited $?"
echo 'end=late' >&"$writer"; exec {writer}>&-
has rotate "rotated record $S/tmp/heavy-check.log"
[ "$(inode "$S/tmp/heavy-check.log.1")" = "$record_inode" ] && [ "$(tail -c 9 "$S/tmp/heavy-check.log.1")" = 'end=late' ] ||
  fail "a line appended across the rotation is not in the .1, which is not the file renamed"
[ ! -e "$S/tmp/heavy-check.log" ] && [ "$(stat -c %s "$S/tmp/heavy-check.log.1")" = $((65 * 1024 * 1024 + 9)) ] ||
  fail "after the rotation: $(ls -l "$S/tmp"/heavy-check.log* 2>&1)"
echo line >"$S/tmp/heavy-check.log"
janitor small || fail "the janitor exited $?"
lacks small 'rotated record'; there "$S/tmp/heavy-check.log"

begin "rule 7: a set goes only under the cache's lock"
sum6=6666666666666666666666666666666666666666666666666666666666666666
mkdir -p "$S/cache/$sum6"
echo image >"$S/cache/$sum6/ubuntu-26.04-server-cloudimg-amd64.img"
age 30 "$S/cache/$sum6"
( exec 7>>"$S/cache/.lock"; flock 7; touch "$S/base-held"; until_true 60 test -e "$S/base-release" ) & holder=$!
until_true 10 test -e "$S/base-held" || fail "the test could not take the cache's lock"
janitor base-racing --keep-build-cache >/dev/null & racing=$!
until_true 60 holds_open 'scripts/janitor\.sh' "$S/cache/.lock" || fail "the janitor never took the cache's lock: $(cat "$S/base-racing.out")"
sleep 1
ps -p "$racing" >/dev/null || fail 'the janitor did not wait for the lock'
there "$S/cache/$sum6/ubuntu-26.04-server-cloudimg-amd64.img"
touch "$S/base-release"; wait "$holder"
wait "$racing" || fail "the janitor exited $?"
has base-racing "removed base-image $S/cache/$sum6"; gone "$S/cache/$sum6"

begin "prepare.sh replaces a set only under the cache's lock"
keyring=/usr/share/keyrings/ubuntu-cloudimage-keyring.gpg
if [ ! -r "$keyring" ]; then
  echo "    skipped: prepare.sh refuses to run without $keyring (package ubuntu-keyring)"
else
  # prepare.sh from a copy of the proof pinned to a stand-in image, which
  # stand-ins for curl and gpgv serve and accept; stat answers that the
  # cache is on disk, since prepare.sh refuses a tmpfs.
  mkdir -p "$S/prep" "$S/stand-in-release" "$S/prep-bin"
  cp -R "$S/repo/scripts" "$S/repo/tests" "$S/prep/"
  image=ubuntu-26.04-server-cloudimg-amd64.img
  echo 'the stand-in image' >"$S/stand-in-release/$image"
  sum7=$(sha256sum "$S/stand-in-release/$image" | cut -d ' ' -f 1)
  printf '%s *%s\n' "$sum7" "$image" >"$S/stand-in-release/SHA256SUMS"
  echo signature >"$S/stand-in-release/SHA256SUMS.gpg"
  sed -i "s/^CLOUD_IMAGE_SHA256=.*/CLOUD_IMAGE_SHA256=$sum7/" "$S/prep/$proof/base-image.sh"
  cat >"$S/prep-bin/curl" <<'EOF'
#!/usr/bin/env bash
out=
while [ "$#" -gt 1 ]; do
  if [ "$1" = -o ]; then out=$2; shift; fi
  shift
done
cp "$STAND_IN_RELEASE/${1##*/}" "$out"
EOF
  printf '#!/bin/sh\nexit 0\n' >"$S/prep-bin/gpgv"
  cat >"$S/prep-bin/stat" <<EOF
#!/usr/bin/env bash
if [ "\$*" = "-f -c %T $S/cache" ]; then echo ext2/ext3; exit 0; fi
exec $(command -v stat) "\$@"
EOF
  chmod +x "$S/prep-bin/curl" "$S/prep-bin/gpgv" "$S/prep-bin/stat"
  # What the cache held at that sum, which no longer verifies.
  mkdir -p "$S/cache/$sum7"
  echo stale >"$S/cache/$sum7/$image"
  ( exec 7>>"$S/cache/.lock"; flock 7; touch "$S/prep-held"; until_true 60 test -e "$S/prep-release" ) & holder=$!
  until_true 10 test -e "$S/prep-held" || fail "the test could not take the cache's lock"
  (PATH="$S/prep-bin:$PATH" STAND_IN_RELEASE="$S/stand-in-release" "$S/prep/$proof/prepare.sh" >"$S/prep.out" 2>&1) & preparing=$!
  until_true 60 holds_open 'install-screen-proof/prepare\.sh' "$S/cache/.lock" ||
    fail "prepare.sh never took the cache's lock: $(cat "$S/prep.out")"
  sleep 1
  ps -p "$preparing" >/dev/null || fail "prepare.sh did not wait for the lock: $(cat "$S/prep.out")"
  [ "$(cat "$S/cache/$sum7/$image")" = stale ] || fail 'prepare.sh replaced the set under a lock it did not hold'
  touch "$S/prep-release"; wait "$holder"
  wait "$preparing" || fail "prepare.sh exited $?: $(cat "$S/prep.out")"
  [ "$(cat "$S/cache/$sum7/$image")" = 'the stand-in image' ] || fail "prepare.sh did not replace the set: $(cat "$S/prep.out")"
  sed 's/^/    /' "$S/prep.out"
fi

echo 'janitor tests passed'
