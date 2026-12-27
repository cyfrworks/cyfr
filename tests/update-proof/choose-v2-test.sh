#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The update proof's choice of what a home of V2 is updated from
# (tests/update-proof/choose-v2.sh), on a scratch repository: a published
# release of this stack that shares head's schema, the pinned base when none
# does, the first commit after it when a migration came since, and no old side
# by a pin that does not hold. This checkout itself comes first: the migrations
# it digests are those `cyfrd` opens a home with, and the pin it carries holds
# for its head.
#
# Usage: bash tests/update-proof/choose-v2-test.sh
# UPDATE_PROOF_MAIN names main where it is not origin/main. It needs the
# whole of the history, and exits 0 when every check passed, 1 otherwise.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
RELEASE_BOOT_STACK=v2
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

# Arca's own, which every home has, and each domain a home is opened with, as
# the crate of that name has them.
opened=$(sed -n '/^pub(crate) const DOMAINS/,/^];/s/^ *\([a-z_]*\)::DOMAIN,$/\1/p' "$ROOT/crates/cyfrd/src/opening.rs" | tr _ -)
want=crates/arca/src/schema
for domain in $opened; do want+=" crates/$domain/migrations"; done
check "the migrations digested are Arca's and those of each domain cyfrd opens a home with" "${V2_MIGRATIONS[*]}" "$want"
for folder in "${V2_MIGRATIONS[@]}"; do
  check "$folder has migrations" "$(find "$ROOT/$folder" -maxdepth 1 -name '*.sql' | head -n 1 | wc -l)" 1
done

main=${UPDATE_PROOF_MAIN:-origin/main}
if git -C "$ROOT" rev-parse -q --verify "$main^{commit}" >/dev/null; then
  check "the pinned base is on main's first-parent line, before this head, and of a tree that installs a home" "$(v2_base_holds "$ROOT" HEAD "$main" 2>&1)" ""
else
  check "main is here to hold the pinned base to" "no $main" "$main"
fi

# ---------------------------------------------------------------------------
# A scratch repository
# ---------------------------------------------------------------------------

repo=$scratch/repo
V2_BASE=$scratch/v2-base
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
pin() { printf '%s\n' "$1" >"$V2_BASE"; }
first() { head -n 1 <<<"$1"; }
# What old_side says of a head it chooses nothing for, and that it chose none.
refused() { local said; said=$(old_side "$repo" "$1" 2>&1) && said="it chose: $said"; head -n 1 <<<"$said"; }

c_root=$(commit root crates/sanctum/migrations/0001_authority.sql 'schema A')
c_arca=$(commit arca crates/arca/src/schema/0001_arca.sql 'arca A')
want=$(printf 'crates/arca/src/schema/0001_arca.sql\narca A\ncrates/sanctum/migrations/0001_authority.sql\nschema A\n' | sha256sum | cut -c1-64)
check "the schema digests each migration's path and bytes, Arca's first" "$(schema_of "$repo" "$c_arca")" "$want"
commit 'what no home has' crates/arca/migrations/0001_notes.sql 'for tests alone' >/dev/null
commit 'no migration' crates/sanctum/migrations/README.md 'not a migration' >/dev/null
check "a file that is no home's migration leaves the schema" "$(schema_of "$repo" HEAD)" "$want"
check "a tree from before a folder was there has a schema too" "$(schema_of "$repo" "$c_root")" \
  "$(printf 'crates/sanctum/migrations/0001_authority.sql\nschema A\n' | sha256sum | cut -c1-64)"
check "a commit that is none has no schema" "$(schema_of "$repo" 0000000000000000000000000000000000000000 2>/dev/null)" ""
for folder in "${V2_MIGRATIONS[@]:2}"; do
  mkdir -p "$repo/$folder"
  printf 'of %s\n' "$folder" >"$repo/$folder/0001_first.sql"
done
g add -A
c_whole=$(commit 'every domain has its first')
want=$(schema_of "$repo" "$c_whole")

# The other stack's release, from when the tree had both.
commit 'the other stack' apps/arca/priv/repo/migrations/0001_baseline.exs 'schema of the other' >/dev/null
g tag other-1 HEAD
c_pin=$(commit 'the first that installs')
pin "$c_pin"
c_next=$(commit 'main moves on')
g tag other-2 HEAD
g rm -q -r apps
c_cut=$(commit 'the other stack is gone')
g tag v2-1 "$c_cut"
c_head=$(commit head)

out=$(old_side "$repo" "$c_next" other-2 other-1)
check "a release of the other stack is never the old side, whatever its schema" "$(first "$out")" "base $c_pin"
check "the log's first line names the pinned base and why" "$(sed -n 2p <<<"$out")" \
  "the old side is ${c_pin:0:12}, the base v2-base pins, from which every commit to head has head's schema (${want:0:12}), since no published release of this stack shares it (none is published)"
out=$(old_side "$repo" "$c_head" v2-1 other-2 other-1)
check "a published release of this stack that shares head's schema is the old side" "$(first "$out")" "release v2-1"
out=$(old_side "$repo" "$c_head" gone other-2)
check "a tag that names no commit here is passed over" "$(first "$out")" "base $c_pin"
check "a pin that holds says nothing" "$(v2_base_holds "$repo" "$c_head" main 2>&1)" ""

# A migration comes on a side branch: its merge is the first commit of main's
# first-parent line with the new schema, which no commit of main had before.
g checkout -q -b side
c_side=$(commit 'a migration on a side branch' crates/opus/migrations/0002_runs.sql 'opus B')
g checkout -q main
commit 'main moves on again' >/dev/null
check "a change that adds a migration, before main has it, holds the pin as it is" "$(v2_base_holds "$repo" "$c_side" main 2>&1)" ""
check "and its own head is its base, whose schema no commit of main has" "$(first "$(old_side "$repo" "$c_side" v2-1)")" "base $c_side"
g merge -q --no-ff -m 'merge side' side
c_merge=$(g rev-parse HEAD)
c_head2=$(commit 'head again')
check "once it is merged the pin holds still, on another schema than head's" "$(v2_base_holds "$repo" "$c_head2" main 2>&1)" ""
out=$(old_side "$repo" "$c_head2" v2-1)
check "and the base is the merge that brought the migration" "$(first "$out")" "base $c_merge"
check "which the log says is not the pinned one" "$(sed -n 2p <<<"$out" | cut -d, -f2)" " the first commit after the pinned base with head's schema ($(schema_of "$repo" "$c_head2" | cut -c1-12))"

pin "$c_merge"
check "a pin moved to that merge holds, and is the old side" "$(v2_base_holds "$repo" "$c_head2" main 2>&1)$(first "$(old_side "$repo" "$c_head2" v2-1)")" "base $c_merge"

pin "$c_side"
off="v2-base names ${c_side:0:12}, which is not on the first-parent line of main"
check "a pin that is on a side branch is not on main's first-parent line" "$(v2_base_holds "$repo" "$c_head2" main)" "$off"
check "and nothing is chosen by it" "$(refused "$c_head2")" "$off"
pin "$c_head2"
check "a pin that is the head itself chooses nothing" "$(refused "$c_head2")" "v2-base names ${c_head2:0:12}, which $c_head2 does not come after"
check "nor one that is later than the head" "$(refused "$c_head")" "v2-base names ${c_head2:0:12}, which $c_head does not come after"
pin "$c_arca"
check "a pin whose tree lacks a domain's migrations installs no home" "$(refused "$c_head")" \
  "v2-base names ${c_arca:0:12}, whose tree has no crates/compendium/migrations: it installs no home of this stack"
pin "$c_pin"
check "without main there is nothing to hold the pin to" "$(UPDATE_PROOF_MAIN=nowhere refused "$c_head")" "there is no nowhere to hold v2-base to"
pin "${c_pin:0:12}"
check "a pin is a commit's whole name" "$(refused "$c_head")" "v2-base is to be one commit's whole name and nothing else"
pin 0000000000000000000000000000000000000000
check "and of a commit that is here" "$(refused "$c_head")" "v2-base names 0000000000000000000000000000000000000000, which is no commit here"
rm "$V2_BASE"
check "without one nothing is chosen" "$(refused "$c_head")" "there is no v2-base"

[ "$failures" = 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "every check passed"
