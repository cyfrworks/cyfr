# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# What the update proof (run.sh) updates a home from, sourced by it, by
# plan.sh and by choose-test.sh.
#
#   schema_of REPO COMMIT
#       Which schema the tree of COMMIT gives a home: the SHA-256, in lowercase
#       hex, of every migration a home is opened with, its path, a newline and
#       its bytes, folder after folder and in name order within one. The folders
#       are Arca's own and then each domain's that the tree opens a home with
#       (`migrations_of`). It is read from the tree alone and is no fingerprint a
#       program answers: two trees share a schema exactly when these are equal,
#       and what a release runs on is what its image says (`cyfrd admin
#       schema`), which the proof compares between its two sides. A tree that
#       installs no home has none, and it fails.
#   migrations_of REPO COMMIT
#       Those folders, one a line, by the tree's own DOMAINS in
#       crates/cyfrd/src/opening.rs.
#   pinned_base REPO
#       The commit tests/update-proof/base pins, which installs a home whole.
#       Nothing older is ever the old side.
#   base_holds REPO HEAD MAIN
#       Fails, saying why, unless that commit is on the first-parent line of
#       MAIN, is before HEAD and is not HEAD, and installs a home. Its schema
#       need not be HEAD's: a change that adds a migration has a schema no
#       commit of main has yet, and its base is then the first commit after the
#       pinned one that has it.
#   old_side REPO HEAD [TAG...]
#       The old side, given the published releases' tags newest first, in two
#       lines, which it is and why: the newest of them whose schema is HEAD's
#       (`release TAG`), else the base (`base COMMIT`): the pinned commit, or
#       the first after it on HEAD's first-parent line from which every commit
#       to HEAD has HEAD's schema. It chooses nothing where the pin does not
#       hold for HEAD and main, which is UPDATE_PROOF_MAIN or origin/main.
#   published_releases
#       Their tags, newest first, as GitHub lists them (gh).
#   locus_name TREE
#       The name scripts/image.sh of the checkout TREE has for its Locus image,
#       which is one name for two trees whose Locus is made of the same.
#   given_is_chosen IMAGE COMMIT
#       Fails, saying why, unless IMAGE's tag is `old-` and COMMIT, the one the
#       old side is: an image that is given for it names what it was built from.

BASE_PIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/base"
OPENING=crates/cyfrd/src/opening.rs

published_releases() {
  gh release list --repo cyfrworks/cyfr --exclude-drafts --limit 50 --json tagName,publishedAt \
    -q 'sort_by(.publishedAt) | reverse | .[].tagName'
}

locus_name() { (cd "$1" && scripts/image.sh --undated --tag-only locus); }

given_is_chosen() {
  [ "${1##*:}" = "old-$2" ] || { echo "$1 is not tagged old-$2, the commit the old side is"; return 1; }
}

migrations_of() {
  local domains
  domains="$(git -C "$1" show "$2:$OPENING" 2>/dev/null | sed -n '/^pub(crate) const DOMAINS/,/^];/s/^ *\([a-z_]*\)::DOMAIN,$/\1/p' | tr _ -)"
  [ -n "$domains" ] || { echo "the tree of $2 opens no home: $OPENING names no domain" >&2; return 1; }
  echo crates/arca/src/schema
  sed 's|.*|crates/&/migrations|' <<<"$domains"
}

schema_of() {
  local folders
  folders="$(migrations_of "$1" "$2")" || return 1
  python3 -I - "$1" "$2" $folders <<'PY'
import hashlib, subprocess, sys
repo, commit, *folders = sys.argv[1:]
def git(*args):
    return subprocess.run(["git", "-C", repo, *args], capture_output=True)
digest = hashlib.sha256()
for folder in folders:
    listed = git("ls-tree", "--name-only", f"{commit}:{folder}")
    if listed.returncode != 0:
        sys.exit(f"the tree of {commit} opens a home with {folder}, which it does not have")
    for name in sorted(n for n in listed.stdout.decode().splitlines() if n.endswith(".sql")):
        path = f"{folder}/{name}"
        digest.update(path.encode() + b"\n" + git("cat-file", "blob", f"{commit}:{path}").stdout)
print(digest.hexdigest())
PY
}

pinned_base() {
  local pin
  pin="$(cat "$BASE_PIN" 2>/dev/null)" || { echo "there is no tests/update-proof/base" >&2; return 1; }
  [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || { echo "tests/update-proof/base is to be one commit's whole name and nothing else" >&2; return 1; }
  git -C "$1" rev-parse -q --verify "$pin^{commit}" || { echo "tests/update-proof/base names $pin, which is no commit here" >&2; return 1; }
}

# Whether COMMIT is on the first-parent line of TIP in REPO. The whole line is
# read: one that stops at the first match ends git by a signal, which a caller
# that minds a pipe's every part takes for no match.
on_line() {
  [ "$(git -C "$1" rev-list --first-parent "$3" 2>/dev/null | grep -cx "$2")" = 1 ]
}

base_holds() {
  local repo="$1" head="$2" main="$3" pin why
  pin="$(pinned_base "$repo")" || return 1
  git -C "$repo" rev-parse -q --verify "$main^{commit}" >/dev/null || {
    echo "there is no $main to hold tests/update-proof/base to"
    return 1
  }
  on_line "$repo" "$pin" "$main" || {
    echo "tests/update-proof/base names ${pin:0:12}, which is not on the first-parent line of $main"
    return 1
  }
  [ "$pin" != "$(git -C "$repo" rev-parse -q --verify "$head^{commit}")" ] &&
    git -C "$repo" merge-base --is-ancestor "$pin" "$head" 2>/dev/null || {
    echo "tests/update-proof/base names ${pin:0:12}, which $head does not come after"
    return 1
  }
  why="$(schema_of "$repo" "$pin" 2>&1 >/dev/null)" || {
    echo "tests/update-proof/base names ${pin:0:12}, which installs no home: $why"
    return 1
  }
}

old_side() {
  local repo="$1" head="$2" folders schema tag newest="" changed parent pin base its
  shift 2
  folders="$(migrations_of "$repo" "$head")" || return 1
  schema="$(schema_of "$repo" "$head")" || return 1
  pin="$(pinned_base "$repo")" || return 1
  base_holds "$repo" "$head" "${UPDATE_PROOF_MAIN:-origin/main}" >&2 || return 1
  for tag in "$@"; do
    its="$(schema_of "$repo" "refs/tags/$tag" 2>/dev/null)" || continue
    [ -n "$newest" ] || newest="$tag, whose schema is ${its:0:12}"
    if [ "$its" = "$schema" ]; then
      echo "release $tag"
      echo "the old side is release $tag, the newest published release whose schema is head's (${schema:0:12})"
      return 0
    fi
  done
  base="$pin"
  while read -r changed; do
    [ -n "$changed" ] || continue
    parent="$(git -C "$repo" rev-parse -q --verify "$changed^1")" || break
    if [ "$(schema_of "$repo" "$parent" 2>/dev/null)" != "$schema" ]; then
      base="$changed"
      break
    fi
    # shellcheck disable=SC2086 # one word each
  done < <(git -C "$repo" log --first-parent --format=%H "$pin..$head" -- "$OPENING" $folders)
  echo "base $base"
  if [ "$base" = "$pin" ]; then
    echo "the old side is ${base:0:12}, the base tests/update-proof/base pins, from which every commit to head has head's schema (${schema:0:12}), since no published release shares it (${newest:-none is published})"
  else
    echo "the old side is ${base:0:12}, the first commit after the pinned base with head's schema (${schema:0:12}), since no published release shares it (${newest:-none is published})"
  fi
}
