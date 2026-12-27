# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The V2 side of choose.sh, sourced by it under RELEASE_BOOT_STACK=v2: it
# defines again what choose.sh defines, under the same names, for a home that
# is `cyfrd`'s.
#
#   schema_of REPO COMMIT
#       Which schema the tree of COMMIT gives a home: the SHA-256, in lowercase
#       hex, of every migration a home is opened with, its path, a newline and
#       its bytes, folder after folder as V2_MIGRATIONS has them and in name
#       order within one. Those are Arca's own and each domain's of
#       crates/cyfrd/src/opening.rs DOMAINS, which choose-v2-test.sh holds this
#       list to. It is read from the tree alone and is no fingerprint a program
#       answers: two trees share a schema exactly when these are equal, and
#       what a release runs on is what its image says (`cyfrd admin schema`),
#       which the proof compares between its two sides.
#   v2_base REPO
#       The commit tests/update-proof/v2-base pins: the floor, the first of
#       main that installs a home of this stack whole. Nothing older is ever
#       the old side.
#   v2_base_holds REPO HEAD MAIN
#       Fails, saying why, unless that commit is on the first-parent line of
#       MAIN, is before HEAD and is not HEAD, and has a tree with every folder
#       of a home's migrations. Its schema need not be HEAD's: a change that
#       adds a migration has a schema no commit of main has yet, and its base
#       is then the first commit after the floor that has it.
#   old_side REPO HEAD [TAG...]
#       The old side, given the published releases' tags newest first: the
#       newest of them that is of this stack and whose schema is HEAD's
#       (`release TAG`), else the base (`base COMMIT`): the pinned commit, or
#       the first after it on HEAD's first-parent line from which every commit
#       to HEAD has HEAD's schema. It chooses nothing where the pin does not
#       hold for HEAD and main, which is UPDATE_PROOF_MAIN or origin/main. A
#       release whose tree still has the other stack's migrations is that
#       stack's, and is passed over: no install of it becomes a home of this
#       one. The two lines printed are choose.sh's.

# Where a home's migrations are, in the order they are digested.
V2_MIGRATIONS=(
  crates/arca/src/schema
  crates/sanctum/migrations
  crates/compendium/migrations
  crates/opus/migrations
  crates/canvas/migrations
  crates/aqua/migrations
  crates/aqua-memory/migrations
  crates/emissary/migrations
)
# The domains every home of this stack has carried since the pinned floor
# (v2-base); domains added later are absent from the floor and skipped by
# schema_of until the merge that introduces them.
V2_FLOOR_MIGRATIONS=(
  crates/arca/src/schema
  crates/sanctum/migrations
  crates/compendium/migrations
  crates/opus/migrations
  crates/aqua/migrations
  crates/aqua-memory/migrations
  crates/emissary/migrations
)
# What only a tree of the other stack has.
V2_OTHER_STACK=apps/arca/priv/repo/migrations
V2_BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/v2-base"

schema_of() {
  python3 -I - "$1" "$2" "${V2_MIGRATIONS[@]}" <<'PY'
import hashlib, subprocess, sys
repo, commit, *folders = sys.argv[1:]
def git(*args, check=True):
    return subprocess.run(["git", "-C", repo, *args], check=check, capture_output=True)
digest = hashlib.sha256()
for folder in folders:
    # A tree from before a domain had any has no such folder.
    listed = git("ls-tree", "--name-only", f"{commit}:{folder}", check=False)
    if listed.returncode != 0:
        git("rev-parse", "--verify", "--quiet", f"{commit}^{{commit}}")
        continue
    for name in sorted(n for n in listed.stdout.decode().splitlines() if n.endswith(".sql")):
        path = f"{folder}/{name}"
        digest.update(path.encode() + b"\n" + git("cat-file", "blob", f"{commit}:{path}").stdout)
print(digest.hexdigest())
PY
}

v2_base() {
  local pin
  pin="$(cat "$V2_BASE" 2>/dev/null)" || { echo "there is no ${V2_BASE##*/}" >&2; return 1; }
  [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || { echo "${V2_BASE##*/} is to be one commit's whole name and nothing else" >&2; return 1; }
  git -C "$1" rev-parse -q --verify "$pin^{commit}" || { echo "${V2_BASE##*/} names $pin, which is no commit here" >&2; return 1; }
}

# Whether COMMIT is on the first-parent line of TIP in REPO. The whole line is
# read: one that stops at the first match ends git by a signal, which a caller
# that minds a pipe's every part takes for no match.
v2_on_line() {
  [ "$(git -C "$1" rev-list --first-parent "$3" 2>/dev/null | grep -cx "$2")" = 1 ]
}

v2_base_holds() {
  local repo="$1" head="$2" main="$3" pin folder
  pin="$(v2_base "$repo")" || return 1
  git -C "$repo" rev-parse -q --verify "$main^{commit}" >/dev/null || {
    echo "there is no $main to hold ${V2_BASE##*/} to"
    return 1
  }
  v2_on_line "$repo" "$pin" "$main" || {
    echo "${V2_BASE##*/} names ${pin:0:12}, which is not on the first-parent line of $main"
    return 1
  }
  [ "$pin" != "$(git -C "$repo" rev-parse -q --verify "$head^{commit}")" ] &&
    git -C "$repo" merge-base --is-ancestor "$pin" "$head" 2>/dev/null || {
    echo "${V2_BASE##*/} names ${pin:0:12}, which $head does not come after"
    return 1
  }
  for folder in "${V2_FLOOR_MIGRATIONS[@]}"; do
    git -C "$repo" cat-file -e "$pin:$folder" 2>/dev/null || {
      echo "${V2_BASE##*/} names ${pin:0:12}, whose tree has no $folder: it installs no home of this stack"
      return 1
    }
  done
}

old_side() {
  local repo="$1" head="$2" schema tag commit newest="" changed parent pin base
  shift 2
  schema="$(schema_of "$repo" "$head")" || return 1
  pin="$(v2_base "$repo")" || return 1
  v2_base_holds "$repo" "$head" "${UPDATE_PROOF_MAIN:-origin/main}" >&2 || return 1
  for tag in "$@"; do
    commit="$(git -C "$repo" rev-parse -q --verify "refs/tags/$tag^{commit}")" || continue
    ! git -C "$repo" cat-file -e "$commit:$V2_OTHER_STACK" 2>/dev/null || continue
    [ -n "$newest" ] || newest="$tag, whose schema is $(schema_of "$repo" "$commit" | cut -c1-12)"
    if [ "$(schema_of "$repo" "$commit")" = "$schema" ]; then
      echo "release $tag"
      echo "the old side is release $tag, the newest published release whose schema is head's (${schema:0:12})"
      return 0
    fi
  done
  base="$pin"
  while read -r changed; do
    [ -n "$changed" ] || continue
    parent="$(git -C "$repo" rev-parse -q --verify "$changed^1")" || break
    if [ "$(schema_of "$repo" "$parent")" != "$schema" ]; then
      base="$changed"
      break
    fi
  done < <(git -C "$repo" log --first-parent --format=%H "$pin..$head" -- "${V2_MIGRATIONS[@]}")
  echo "base $base"
  if [ "$base" = "$pin" ]; then
    echo "the old side is ${base:0:12}, the base ${V2_BASE##*/} pins, from which every commit to head has head's schema (${schema:0:12}), since no published release of this stack shares it (${newest:-none is published})"
  else
    echo "the old side is ${base:0:12}, the first commit after the pinned base with head's schema (${schema:0:12}), since no published release of this stack shares it (${newest:-none is published})"
  fi
}
