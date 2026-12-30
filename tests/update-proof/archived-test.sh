#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The archive of a release's schema (scripts/release/schema-archive.py), made of
# an image, and read of a published release by the update proof (archived.sh):
#   tests/update-proof/archived-test.sh IMAGE
#
# IMAGE is this tree's home. A stand-in gh has the release. Beside the archive
# that IMAGE makes there is one of an earlier release, which had not the last
# domain yet, and each that must be refused. Needs Docker, and takes about half a
# minute. Exits 0 when every check passed, 1 otherwise, 64 on usage.
set -uo pipefail

[ "$#" -eq 1 ] && [ -n "$1" ] || { echo "usage: $0 IMAGE" >&2; exit 64; }
image=$1
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
archive=$root/scripts/release/schema-archive.py
scratch=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-archived-test.XXXXXX") || exit 1
trap 'rm -rf "$scratch"' EXIT
failures=0
# check WHAT STATUS WANTED SAYS: how the last command ended and what it said.
check() {
  if [ "$2" = "$3" ] && grep -qF -- "$4" "$scratch/said"; then
    echo "ok: $1"
  else
    echo "FAIL: $1: exit $2, not $3, or it does not say '$4': $(tail -n 5 "$scratch/said")"
    failures=$((failures + 1))
  fi
}

mkdir -p "$scratch/bin" "$scratch/release" "$scratch/planted"
cat >"$scratch/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
  'api --paginate') [ -e "$RELEASE/published" ] && jq -r "$5" "$RELEASE/published" ;;
  'release download')
    [ "$3 $4 $5 $6 $8" = '7.7.7 --repo cyfrworks/cyfr --pattern --dir' ] && cp "$RELEASE/$7" "$9/" ;;
  *) echo "gh: stand-in does not answer $*" >&2; exit 1 ;;
esac
GH
# retry.sh's gaps are not waited.
printf '#!/bin/sh\n' >"$scratch/bin/sleep"
chmod +x "$scratch/bin/gh" "$scratch/bin/sleep"
export RELEASE=$scratch/release
published() { jq -n '[$ARGS.positional[] | {draft: false, published_at: "2026-12-01T00:00:00Z", tag_name: .}]' --args "$@" >"$RELEASE/published"; }
# archives FILE: FILE is the archive of the release, in its checksums.txt.
archives() {
  cp "$1" "$RELEASE/cyfr-schema.tar.gz"
  (cd "$RELEASE" && sha256sum cyfr-schema.tar.gz >checksums.txt && printf '%064d  cyfr-scaffold.tar.gz\n' 0 >>checksums.txt)
}
reads() { PATH="$scratch/bin:$PATH" "$root/tests/update-proof/archived.sh" "$image" >"$scratch/said" 2>&1; }

# --- made -------------------------------------------------------------------

said=$(docker run --rm --network none "$image" admin schema)
schema=$(sed -n 's/^CYFR_SCHEMA=//p' <<<"$said") version=$(sed -n 's/^CYFR_RELEASE=//p' <<<"$said")
made=$scratch/planted/made.tar.gz
python3 -I "$archive" make "$root" "$version" "$image" "$schema" "$made" >"$scratch/said" 2>&1
check 'an image makes the archive of its schema' "$?" 0 "has the schema ${schema:0:12} of $version"
python3 -I "$archive" make "$root" 9.9.9 "$image" "$schema" "$scratch/none" >"$scratch/said" 2>&1
check 'an image of another release makes none' "$?" 1 "is of $version, not of 9.9.9"
python3 -I "$archive" make "$root" "$version" "$image" "$(printf '%064d' 0)" "$scratch/none" >"$scratch/said" 2>&1
check "nor one of another schema than release.json has" "$?" 1 "come to the schema $schema, not to 0000"
# Every migration of the tree's, without its last file and then with that changed.
cp -R --parents "$root"/crates/*/migrations "$root/crates/arca/src/schema" "$scratch/planted/"
tree=$scratch/planted$root
last=$(tar -xzOf "$made" schema.json | jq -r '.migrations[-1].path')
echo '-- another word' >>"$tree/$last"
python3 -I "$archive" make "$tree" "$version" "$image" "$schema" "$scratch/none" >"$scratch/said" 2>&1
check 'nor one whose migrations are not the checkout'"'"'s' "$?" 1 "that is not the checkout's"

echo 'one more' >"$tree/${last%/*}/0099_more.sql"
cp "$root/$last" "$tree/$last"
python3 -I "$archive" make "$tree" "$version" "$image" "$schema" "$scratch/none" >"$scratch/said" 2>&1
check 'nor one that is made without a migration of the checkout'"'"'s' "$?" 1 'is made without'
[ ! -e "$scratch/none" ] || { echo 'FAIL: an archive was written of what was refused'; failures=$((failures + 1)); }
rm "$tree/${last%/*}/0099_more.sql"
echo '-- another word' >>"$tree/$last"

# --- read of a tree ---------------------------------------------------------

python3 -I "$archive" read "$tree" "$made" "$image" >"$scratch/said" 2>&1
check 'a tree that changed a migration that shipped is refused' "$?" 1 "$last is not as $version shipped it"
rm "$tree/$last"
python3 -I "$archive" read "$tree" "$made" "$image" >"$scratch/said" 2>&1
check 'and one that took it away' "$?" 1 "$last is not as $version shipped it"

# planted NAME CHANGE: an archive NAME of the made one, once CHANGE, Python, was
# done to its database `db` and to what it says of itself, `said`.
planted() {
  python3 -I - "$archive" "$made" "$scratch/planted/$1.tar.gz" "$2" <<'PY'
import contextlib, importlib.util, json, pathlib, sqlite3, sys, tarfile, tempfile
script, made, to, change = sys.argv[1:]
spec = importlib.util.spec_from_file_location("archive", script)
archive = importlib.util.module_from_spec(spec)
spec.loader.exec_module(archive)
with tarfile.open(made) as tar, tempfile.TemporaryDirectory() as work:
    file = pathlib.Path(work) / "home.db"
    file.write_bytes(tar.extractfile("home.db").read())
    said = json.load(tar.extractfile("schema.json"))
    with contextlib.closing(sqlite3.connect(file)) as db:
        exec(change)
        db.commit()
        db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    said["schema_fingerprint"] = archive.fingerprint(said["migrations"])
    archive.pack(to, said, file.read_bytes())
PY
}
drops='
last = said["migrations"][-1]["domain"]
for (name,) in db.execute("SELECT name FROM sqlite_schema WHERE type = '"'table'"' AND name LIKE ?", (last + "%",)).fetchall():
    db.execute(f"DROP TABLE \"{name}\"")
'
planted earlier "$drops"'
db.execute("DELETE FROM migrations WHERE domain = ?", (last,))
said["migrations"] = [it for it in said["migrations"] if it["domain"] != last]
'
planted unmade "$drops"
planted unsaid 'said["migrations"].pop()'
planted damaged 'db.execute("PRAGMA writable_schema = ON"); db.execute("UPDATE sqlite_schema SET rootpage = 1 WHERE name = '"'server_meta'"'")'

# --- read of a published release --------------------------------------------

reads
check 'published releases that cannot be read are not none' "$?" 1 'the published releases could not be read'
published
reads
check 'where no release is published there is nothing to open, and it is said' "$?" 0 'no release is published'
published 7.7.7
archives "$made"
reads
check 'a home of the last release opens on the tree it was made of' "$?" 0 ', 0 came after, and it is whole'
archives "$scratch/planted/earlier.tar.gz"
reads
check 'and one of an earlier release, which had a migration less, has it then' "$?" 0 ', 1 came after, and it is whole'
archives "$scratch/planted/unmade.tar.gz"
reads
check 'a database that lacks a table its migrations made is not opened' "$?" 1 'docker start ended with'
archives "$scratch/planted/unsaid.tar.gz"
reads
check 'nor one that had a migration the archive does not say' "$?" 1 'had other migrations than its schema.json says'
archives "$scratch/planted/damaged.tar.gz"
reads
check 'nor one that is not whole' "$?" 1 'the database'
archives "$made"
printf 'more\n' >>"$RELEASE/cyfr-schema.tar.gz"
reads
check 'an archive that is not the one in checksums.txt is not read' "$?" 1 'is not the one its checksums.txt names'
archives "$made"
sed -i '/cyfr-schema/d' "$RELEASE/checksums.txt"
reads
check 'nor one that checksums.txt does not name' "$?" 1 'is not the one its checksums.txt names'
rm "$RELEASE/cyfr-schema.tar.gz"
reads
check 'a release without an archive is refused, and not passed over' "$?" 1 'has no cyfr-schema.tar.gz to be had'

[ "$failures" = 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo 'every check passed'
