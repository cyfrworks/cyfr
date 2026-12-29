#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The update proof's choice of what a home is updated from
# (tests/update-proof/choose.sh), on a scratch repository: a published
# release that shares head's schema, the pinned base when none does, the first
# commit after it when a migration came since, and no old side by a pin that
# does not hold. This checkout itself comes first: every folder of migrations it
# opens a home with is there and digested, the pin it carries holds for its
# head, and plan.sh says of it what run.sh takes images by.
#
# Usage: bash tests/update-proof/choose-test.sh
# UPDATE_PROOF_MAIN names main where it is not origin/main. It needs the
# whole of the history, and exits 0 when every check passed, 1 otherwise.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
# shellcheck source=tests/update-proof/choose.sh
. "$HERE/choose.sh"

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
failures=0
check() {
  if [ "$2" = "$3" ]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: '$2', not '$3'"
    failures=$((failures + 1))
  fi
}

# ---------------------------------------------------------------------------
# This checkout
# ---------------------------------------------------------------------------

# Every crate that has migrations a home is opened with, but for Arca's, whose
# schema is its own, and those of its tests, is one the opening names.
want=$({ echo crates/arca/src/schema; cd "$ROOT" && ls -d crates/*/migrations | grep -v '^crates/arca/'; } | sort)
check "the migrations digested are Arca's and those of each domain" "$(migrations_of "$ROOT" HEAD | sort)" "$want"
for folder in $(migrations_of "$ROOT" HEAD); do
  check "$folder has migrations" "$(find "$ROOT/$folder" -maxdepth 1 -name '*.sql' | head -n 1 | wc -l)" 1
done

main=${UPDATE_PROOF_MAIN:-origin/main}
if git -C "$ROOT" rev-parse -q --verify "$main^{commit}" >/dev/null; then
  check "the pinned base is on main's first-parent line, before this head, and of a tree that installs a home" "$(base_holds "$ROOT" HEAD "$main" 2>&1)" ""
else
  check "main is here to hold the pinned base to" "no $main" "$main"
fi

# plan.sh on this checkout, with no release published and a Docker that says its
# platform alone: the old side is what old_side says it is.
mkdir -p "$scratch/bin"
printf '#!/bin/sh\n' >"$scratch/bin/gh"
printf '#!/bin/sh\n[ "$1" = version ] && echo linux/amd64\n' >"$scratch/bin/docker"
chmod +x "$scratch/bin/gh" "$scratch/bin/docker"
planned=$(PATH="$scratch/bin:$PATH" bash "$HERE/plan.sh" 2>"$scratch/why")
old=$(git -C "$ROOT" rev-parse "$(old_side "$ROOT" HEAD | sed -n 's/^base //p')^{commit}")
check "the plan names the old side's commit" "$(sed -n 1p <<<"$planned")" "old=$old"
check "and whether its Locus is this tree's" "$(sed -n 2p <<<"$planned" | grep -cxE 'same_locus=(true|false)')" 1
check "and nothing else" "$(wc -l <<<"$planned")" 2
check "and says why" "$(cut -d, -f1 "$scratch/why")" "the old side is ${old:0:12}"
check "it leaves no worktree" "$(git -C "$ROOT" worktree list | grep -c cyfr-update-plan)" 0
printf '#!/bin/sh\nexit 1\n' >"$scratch/bin/gh"
check "without the published releases there is no plan" "$(PATH="$scratch/bin:$PATH" bash "$HERE/plan.sh" 2>/dev/null || echo "exit $?")" "exit 1"

check "images of the commit chosen are the old side's" "$(given_is_chosen "$old" "$old")" ""
check "and those of another are not" "$(given_is_chosen "$main" "$old" || echo refused)" \
  "the old side's images were built from $main, and the old side is $old"$'\n'refused
for given in --old-image --old-locus; do
  check "$given says of which commit it is" "$(bash "$HERE/run.sh" "$given" an-image 2>/dev/null; echo $?)" 64
done

# ---------------------------------------------------------------------------
# A scratch repository
# ---------------------------------------------------------------------------

repo=$scratch/repo
BASE_PIN=$scratch/base
UPDATE_PROOF_MAIN=main
git init -q -b main "$repo"
g() { git -C "$repo" -c user.name=proof -c user.email=proof@example.invalid "$@"; }
# commit MESSAGE [PATH CONTENT]: a commit on the checked-out branch, writing
# PATH first when given.
commit() {
  if [ $# -ge 3 ]; then
    mkdir -p "$repo/$(dirname "$2")"
    printf '%s\n' "$3" >"$repo/$2"
    g add -A
  fi
  g commit -q --allow-empty -m "$1"
  g rev-parse HEAD
}
pin() { printf '%s\n' "$1" >"$BASE_PIN"; }
first() { head -n 1 <<<"$1"; }
# What old_side says of a head it chooses nothing for, and that it chose none.
refused() { local said; said=$(old_side "$repo" "$1" 2>&1) && said="it chose: $said"; head -n 1 <<<"$said"; }

# opens DOMAIN...: opening.rs as a home of those domains is opened by.
opens() {
  mkdir -p "$repo/crates/cyfrd/src"
  { echo 'pub(crate) const DOMAINS: [Domain; 9] = ['; printf '    %s::DOMAIN,\n' "$@"; echo '];'; } >"$repo/crates/cyfrd/src/opening.rs"
}

c_none=$(commit root crates/sanctum/migrations/0001_authority.sql 'schema A')
opens sanctum
c_arca=$(commit arca crates/arca/src/schema/0001_arca.sql 'arca A')
want=$(printf 'crates/arca/src/schema/0001_arca.sql\narca A\ncrates/sanctum/migrations/0001_authority.sql\nschema A\n' | sha256sum | cut -c1-64)
check "the schema digests each migration's path and bytes, Arca's first" "$(schema_of "$repo" "$c_arca")" "$want"
commit 'what no home has' crates/arca/migrations/0001_notes.sql 'for tests alone' >/dev/null
commit 'no migration' crates/sanctum/migrations/README.md 'not a migration' >/dev/null
check "a file that is no home's migration leaves the schema" "$(schema_of "$repo" HEAD)" "$want"
check "a tree that opens no home has no schema" "$(schema_of "$repo" "$c_none" 2>&1)" \
  "the tree of $c_none opens no home: crates/cyfrd/src/opening.rs names no domain"
check "a commit that is none has no schema" "$(schema_of "$repo" 0000000000000000000000000000000000000000 2>/dev/null)" ""
opens sanctum opus aqua_memory
g add -A
c_lacks=$(commit 'two domains with no migrations yet')
check "a tree that opens a home with a folder it does not have has no schema" "$(schema_of "$repo" "$c_lacks" 2>&1)" \
  "the tree of $c_lacks opens a home with crates/opus/migrations, which it does not have"
for folder in opus aqua-memory; do
  mkdir -p "$repo/crates/$folder/migrations"
  printf 'of %s\n' "$folder" >"$repo/crates/$folder/migrations/0001_first.sql"
done
g add -A
c_pin=$(commit 'every domain has its first')
want=$(schema_of "$repo" "$c_pin")
pin "$c_pin"
commit 'main moves on' >/dev/null
g tag r-1 HEAD
c_head=$(commit head)

out=$(old_side "$repo" "$c_head")
check "with no release published the pinned base is the old side" "$(first "$out")" "base $c_pin"
check "the log's first line names the pinned base and why" "$(sed -n 2p <<<"$out")" \
  "the old side is ${c_pin:0:12}, the base tests/update-proof/base pins, from which every commit to head has head's schema (${want:0:12}), since no published release shares it (none is published)"
g tag r-0 "$c_none"
out=$(old_side "$repo" "$c_head" r-1 r-0)
check "a published release that shares head's schema is the old side" "$(first "$out")" "release r-1"
out=$(old_side "$repo" "$c_head" gone r-0)
check "a tag that names no commit here, or a tree that opens no home, is passed over" "$(first "$out")" "base $c_pin"
check "a pin that holds says nothing" "$(base_holds "$repo" "$c_head" main 2>&1)" ""

# A migration comes on a side branch: its merge is the first commit of main's
# first-parent line with the new schema, which no commit of main had before.
g checkout -q -b side
c_side=$(commit 'a migration on a side branch' crates/opus/migrations/0002_runs.sql 'opus B')
g checkout -q main
commit 'main moves on again' >/dev/null
check "a change that adds a migration, before main has it, holds the pin as it is" "$(base_holds "$repo" "$c_side" main 2>&1)" ""
check "and its own head is its base, whose schema no commit of main has" "$(first "$(old_side "$repo" "$c_side" r-1)")" "base $c_side"
g merge -q --no-ff -m 'merge side' side
c_merge=$(g rev-parse HEAD)
c_head2=$(commit 'head again')
check "once it is merged the pin holds still, on another schema than head's" "$(base_holds "$repo" "$c_head2" main 2>&1)" ""
out=$(old_side "$repo" "$c_head2" r-1)
check "and the base is the merge that brought the migration" "$(first "$out")" "base $c_merge"
check "which the log says is not the pinned one" "$(sed -n 2p <<<"$out" | cut -d, -f2)" " the first commit after the pinned base with head's schema ($(schema_of "$repo" "$c_head2" | cut -c1-12))"

opens sanctum opus aqua_memory emissary
mkdir -p "$repo/crates/emissary/migrations"
c_domain=$(commit 'a new domain' crates/emissary/migrations/0001_first.sql 'of emissary')
check "the commit that opens a home with one domain more is the base of what comes after" "$(first "$(old_side "$repo" "$(commit 'and on')" r-1)")" "base $c_domain"

pin "$c_merge"
check "a pin moved to that merge holds, and is the old side" "$(base_holds "$repo" "$c_head2" main 2>&1)$(first "$(old_side "$repo" "$c_head2" r-1)")" "base $c_merge"

pin "$c_side"
off="tests/update-proof/base names ${c_side:0:12}, which is not on the first-parent line of main"
check "a pin that is on a side branch is not on main's first-parent line" "$(base_holds "$repo" "$c_head2" main)" "$off"
check "and nothing is chosen by it" "$(refused "$c_head2")" "$off"
pin "$c_head2"
check "a pin that is the head itself chooses nothing" "$(refused "$c_head2")" "tests/update-proof/base names ${c_head2:0:12}, which $c_head2 does not come after"
check "nor one that is later than the head" "$(refused "$c_head")" "tests/update-proof/base names ${c_head2:0:12}, which $c_head does not come after"
pin "$c_lacks"
check "a pin whose tree lacks a domain's migrations installs no home" "$(refused "$c_head")" \
  "tests/update-proof/base names ${c_lacks:0:12}, which installs no home: the tree of $c_lacks opens a home with crates/opus/migrations, which it does not have"
pin "$c_none"
check "nor does one that opens none" "$(refused "$c_head")" \
  "tests/update-proof/base names ${c_none:0:12}, which installs no home: the tree of $c_none opens no home: crates/cyfrd/src/opening.rs names no domain"
pin "$c_pin"
check "without main there is nothing to hold the pin to" "$(UPDATE_PROOF_MAIN=nowhere refused "$c_head")" "there is no nowhere to hold tests/update-proof/base to"
pin "${c_pin:0:12}"
check "a pin is a commit's whole name" "$(refused "$c_head")" "tests/update-proof/base is to be one commit's whole name and nothing else"
pin 0000000000000000000000000000000000000000
check "and of a commit that is here" "$(refused "$c_head")" "tests/update-proof/base names 0000000000000000000000000000000000000000, which is no commit here"
rm "$BASE_PIN"
check "without one nothing is chosen" "$(refused "$c_head")" "there is no tests/update-proof/base"

[ "$failures" = 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "every check passed"
