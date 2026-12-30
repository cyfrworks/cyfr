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
# domain yet, and each that must be refused; and a release whose run failed and is
# tried again (scripts/ci/proved-against.sh). Needs Docker, Go and jq, and takes
# about half a minute. Exits 0 when every check passed, 1 otherwise, 64 on usage.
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
[ "$1 $2" = 'api --paginate' ] && [ -e "$RELEASE/published" ] && jq -r "$5" "$RELEASE/published"
GH
# What the real one takes is signed for its tag: apps/codex/internal/release has
# the tests of that. Here a release has VERSION.tar.gz and VERSION.checksums, or
# none that are.
cat >"$scratch/bin/go" <<'GO'
#!/usr/bin/env bash
set -euo pipefail
case "$1 $2 $4" in
  'run ./internal/release/fetch cyfr-schema.tar.gz') cp "$RELEASE/$3.tar.gz" "$5" ;;
  'run ./internal/release/fetch checksums.txt') cp "$RELEASE/$3.checksums" "$5" ;;
  *) echo "go: stand-in does not run $*" >&2; exit 1 ;;
esac
GO
# retry.sh's gaps are not waited.
printf '#!/bin/sh\n' >"$scratch/bin/sleep"
chmod +x "$scratch/bin/gh" "$scratch/bin/go" "$scratch/bin/sleep"
export RELEASE=$scratch/release
# published [VERSION...]: these are, one after the other.
published() {
  jq -n '[$ARGS.positional | to_entries[] | {draft: false, published_at: "2026-12-\(10 + .key)T00:00:00Z", tag_name: .value}]' --args "$@" >"$RELEASE/published"
}
# archives VERSION FILE: FILE is the archive of that release.
archives() { cp "$2" "$RELEASE/$1.tar.gz"; }
reads() { PATH="$scratch/bin:$PATH" "$root/tests/update-proof/archived.sh" "$image" "$@" >"$scratch/said" 2>&1; }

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

python3 -I "$archive" read "$tree" "$version" "$made" "$image" >"$scratch/said" 2>&1
check 'a tree that changed a migration that shipped is refused' "$?" 1 "$last is not as $version shipped it"
rm "$tree/$last"
python3 -I "$archive" read "$tree" "$version" "$made" "$image" >"$scratch/said" 2>&1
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

planted next 'said["version"] = "99.0.0"; db.execute("UPDATE migrations SET release = ?", (said["version"],))'

# --- read of a published release --------------------------------------------

reads
check 'published releases that cannot be read are not none' "$?" 1 'the published releases could not be read'
published
reads
check 'where no release is published there is nothing to open, and it is said' "$?" 0 'no release is published'
published 0.0.1 "$version"
archives "$version" "$made"
reads
check 'a home of the last release opens on the tree it was made of' "$?" 0 ', 0 came after, and it is whole'
archives "$version" "$scratch/planted/earlier.tar.gz"
reads
came=$(tar -xzOf "$made" schema.json | jq '.migrations | .[-1].domain as $last | map(select(.domain == $last)) | length')
check 'and one of an earlier release, which had not the last domain yet, has it then' "$?" 0 ", $came came after, and it is whole"
archives "$version" "$scratch/planted/unmade.tar.gz"
reads
check 'a database that lacks a table its migrations made is not opened' "$?" 1 'docker start ended with'
archives "$version" "$scratch/planted/unsaid.tar.gz"
reads
check 'nor one that had a migration the archive does not say' "$?" 1 'had other migrations than its schema.json says'
archives "$version" "$scratch/planted/damaged.tar.gz"
reads
check 'nor one that is not whole' "$?" 1 'the database'
archives "$version" "$scratch/planted/next.tar.gz"
reads "$scratch/none"
check 'an archive of another release than the last is not read' "$?" 1 "is of the release 99.0.0, not of $version"
[ ! -e "$scratch/none" ] || { echo 'FAIL: what was refused is written down as proved'; failures=$((failures + 1)); }
rm "$RELEASE/$version.tar.gz"
reads
check 'a release without an archive that is signed for it is refused, and not passed over' "$?" 1 "release $version has no archive of its schema that is signed for it"
(cd "$root/apps/codex" && go run ./internal/release/fetch 0.9 cyfr-schema.tar.gz "$scratch/none") >"$scratch/said" 2>&1
check 'the program that fetches one takes these words, and no version that is none' "$?" 1 '"0.9" is not a release version'

# --- a release that fails, and is tried again -------------------------------

# The release 98.0.0: its suites, and then what it asks right before it signs.
record=$scratch/proved-against
signs() { PATH="$scratch/bin:$PATH" "$root/scripts/ci/proved-against.sh" 98.0.0 "$record" >"$scratch/said" 2>&1; }
published
reads "$record" && signs
check 'the first release there is follows none' "$?" 0 'ran: none'
published "$version"
archives "$version" "$made"
signs
check 'and is not signed once another was published' "$?" 1 "was none when the suites of 98.0.0 ran, and is $version "
reads "$record" && signs
check 'a release whose suites opened a home of the last one is signed' "$?" 0 "ran: $version "
# It failed there. Its failed jobs are run again, and the suites are not.
signs
check 'it is when it is tried again and nothing came between' "$?" 0 "ran: $version "
published "$version" 99.0.0
archives 99.0.0 "$scratch/planted/next.tar.gz"
signs
check 'it is not when another was published between' "$?" 1 'run every job of this run again (gh run rerun), and not the failed ones alone'
reads "$record" && signs
check 'and it is again once the suites opened a home of that one' "$?" 0 'ran: 99.0.0 '
archives 99.0.0 "$scratch/planted/earlier.tar.gz"
signs
check 'the same release with another archive is another' "$?" 1 'run every job of this run again'
rm "$RELEASE/99.0.0.tar.gz"
signs
check 'and one that cannot be read is none that is the same' "$?" 1 'has no archive of its schema that is signed for it'
# It is published this time, and what comes after fails: its attestation.
attests() { PATH="$scratch/bin:$PATH" "$root/scripts/ci/published-checksums.sh" 98.0.0 "$scratch/checksums" >"$scratch/said" 2>&1; }
published "$version" 99.0.0
archives 99.0.0 "$scratch/planted/next.tar.gz"
reads "$record" && signs
check 'it is signed at last' "$?" 0 'ran: 99.0.0 '
attests
check 'before it is published there is nothing to attest' "$?" 1 'release 98.0.0 is not published, or its checksums.txt is not signed for it'
[ ! -e "$scratch/checksums" ] || { echo 'FAIL: checksums were written of no release'; failures=$((failures + 1)); }
published "$version" 99.0.0 98.0.0
planted own 'said["version"] = "98.0.0"; db.execute("UPDATE migrations SET release = ?", (said["version"],))'
archives 98.0.0 "$scratch/planted/own.tar.gz"
echo 'what 98.0.0 published' >"$RELEASE/98.0.0.checksums"
# The failed jobs alone: the attestation, from what is published.
attests
check 'its attestation is tried again alone, by the checksums it published' "$?" 0 'is signed for it, and names this many files: 1'
cmp -s "$RELEASE/98.0.0.checksums" "$scratch/checksums" || { echo 'FAIL: what is attested is not what was published'; failures=$((failures + 1)); }
signs
check 'and its publication, which another record would let through, is not' "$?" 1 '98.0.0 is published already and is not made again'
# Every job again: the suites open a home of the release itself, the last there is.
reads "$record"
check 'its suites, run again, are proved against itself' "$?" 0 'a home of 98.0.0 opens on this tree'
signs
check 'and it is no less published for that' "$?" 1 'run the failed jobs of its run alone (gh run rerun --failed)'
published 98.0.0 "$version" 99.0.0
reads "$record" && ! signs
check 'nor once a later one is the last, and its suites opened a home of that' "$?" 0 '98.0.0 is published already and is not made again'

[ "$failures" = 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo 'every check passed'
