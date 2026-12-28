# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# What the update proof's V2 side (tests/update-proof/run-v2.sh) reads beside
# what lib.sh reads for both, sourced by it and by their stand-in cases
# (tests/update-proof/lib-v2-test.sh). A reading takes what the run read as its
# arguments: it answers 0, or 1 with the reason on stdout, which the run fails
# with.

# shellcheck source=tests/update-proof/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# What the run prints of a log, from stdin: with no setup link's token, and
# with none of the words of the file `$1`, one a line, where there is one.
without_secrets() {
  python3 -I -c '
import os, re, sys
text = sys.stdin.read()
words = open(sys.argv[1]).read().split() if os.path.exists(sys.argv[1]) else []
for word in words:
    text = text.replace(word, "[redacted]")
sys.stdout.write(re.sub("setup#[0-9a-f]{64}", "setup#[redacted]", text))' "$1"
}

# The token of the one setup link the log `$1` tells.
setup_token() {
  local links
  links="$(grep -oE 'https?://[^[:space:]]+/setup#[0-9a-f]{64}' "$1" | sort -u)"
  [ "$(grep -c . <<<"$links")" = 1 ] || { echo "the first run tells $(grep -c . <<<"$links") setup links, not one"; return 1; }
  printf '%s\n' "${links##*#}"
}

# ---------------------------------------------------------------------------
# A network of the run's own
# ---------------------------------------------------------------------------

# The one the shipped stack is on, which fixes its two subnets.
SHIPPED_NET=172.16.241

# The first three numbers of a network that overlaps none of `$1`, one
# `NAME CIDR...` a line, as Docker has them: of 172.16.20 to 172.16.219, from
# a random one on.
free_net() {
  python3 -I - "$1" <<'PY'
import ipaddress, random, sys
held = []
for word in sys.argv[1].split():
    try:
        held.append(ipaddress.ip_network(word, strict=False))
    except ValueError:
        pass
first = random.randrange(200)
for at in range(200):
    net = f"172.16.{20 + (first + at) % 200}"
    own = ipaddress.ip_network(f"{net}.0/24")
    if not any(it.version == 4 and it.overlaps(own) for it in held):
        print(net)
        sys.exit(0)
print("every network the run could have is held")
sys.exit(1)
PY
}

# The scaffold `$1` on the network `$2` in place of the shipped one, and
# otherwise as it was packed.
on_net() {
  python3 -I - "$1" "$SHIPPED_NET" "$2" <<'PY'
import io, sys, tarfile
path, shipped, net = sys.argv[1:]
with tarfile.open(path) as packed:
    held = [(it, packed.extractfile(it).read() if it.isfile() else None) for it in packed]
moved = 0
with tarfile.open(path, "w:gz") as packed:
    for it, data in held:
        if it.name == "docker-compose.yml":
            moved = data.count(shipped.encode())
            data = data.replace(shipped.encode(), net.encode())
            it.size = len(data)
        packed.addfile(it, None if data is None else io.BytesIO(data))
if not moved:
    print(f"the scaffold's stack is not on {shipped}")
    sys.exit(1)
PY
}

# ---------------------------------------------------------------------------
# What runs after the update
# ---------------------------------------------------------------------------

# None of the project's containers was started again by Docker: `$1` has each
# as `SERVICE COUNT SECONDS`, how often it was and for how long it is there.
# The teller alone ends by itself, with what it held in memory, once it was
# asked for nothing for a minute (docker-compose.yml), so it may have been
# once a minute.
none_restarted() {
  local service count seconds most
  while read -r service count seconds; do
    [ -n "$service" ] || continue
    most=0
    [ "$service" != teller ] || most=$((seconds / 60))
    [ "$count" -le "$most" ] || { echo "$service was started again $count times in ${seconds}s"; return 1; }
  done <<<"$1"
}

# Every service (`$1`, `SERVICE IMAGE` a line, as its container has it) runs
# one of the release's images `$2...`, each by its digest, and each of those
# is run.
on_release() {
  local service image known run=" "
  local containers="$1"
  shift
  while read -r service image; do
    [ -n "$service" ] || continue
    for known in "$@"; do [ "$known" != "$image" ] || continue 2; done
    echo "$service runs $image, which is none of the release's"
    return 1
  done <<<"$containers"
  run=" $(tr '\n' ' ' <<<"$containers") "
  for known in "$@"; do
    [[ $run == *" $known "* ]] || { echo "nothing runs $known"; return 1; }
  done
}

# The project holds no `$1` (networks, volumes) but those the file declares:
# `$2` has the declared ones and `$3` the project's, one a line.
none_left() {
  local left
  left="$(comm -13 <(grep . <<<"$2" | sort -u) <(grep . <<<"$3" | sort -u))"
  [ -z "$left" ] || { echo "the project still has the $1 $(tr '\n' ' ' <<<"$left")which the file does not declare"; return 1; }
}

# The log `$1` says that CYFR was updated to release `$2`, once, and of
# nothing that it failed.
updated() {
  local failed
  [ "$(grep -cxF "Updated to release $2." "$1")" = 1 ] || { echo "the update does not say once that it updated to release $2"; return 1; }
  failed="$(grep -iE 'FATAL|(^|[^a-z])(error|failed|refused|could not|cannot be)([^a-z]|$)|^(cyfrd|cyfr-teller|cyfr-link): ' "$1" | head -n 3)"
  [ -z "$failed" ] || { echo "the update tells of a failure: $failed"; return 1; }
}

# What a person had, as the home answered it before the update (`$1`, JSON),
# is what it answers after it (`$2`), whole. Names what differs.
as_before() {
  python3 -I - "$1" "$2" <<'PY'
import json, sys
try:
    before, after = (json.loads(it) for it in sys.argv[1:])
except ValueError:
    sys.exit(print("the home did not answer what the person has") or 1)
if not isinstance(before, dict) or not before:
    sys.exit(print("nothing was read before the update") or 1)
missing = object()
other = [name for name in sorted({*before, *after}) if before.get(name, missing) != after.get(name, missing)]
for name in other[:1]:
    print(f"their {name} was {json.dumps(before.get(name))[:300]} and is {json.dumps(after.get(name))[:300]}")
sys.exit(1 if other else 0)
PY
}

# Every setting of the file `$2`, a .env as its person left it, stands in the
# file `$1`, its last assignment as Compose reads it, but those named after.
settings_stand() {
  python3 -I - "$@" <<'PY'
import re, sys
def read(path):
    return dict(line.rstrip("\n").split("=", 1) for line in open(path) if re.match(r"[A-Za-z_][A-Za-z0-9_]*=", line))
now, left, but = read(sys.argv[1]), read(sys.argv[2]), sys.argv[3:]
other = sorted(name for name in left if name not in but and now.get(name) != left[name])
if other:
    print(f".env no longer has what its person left in {', '.join(other)}")
    sys.exit(1)
PY
}

# ---------------------------------------------------------------------------
# The update's snapshot
# ---------------------------------------------------------------------------

# The parts of a snapshot of a home whose link is off and whose .env names a
# file of certificates, as snapshot.json names them: one whose link runs has its
# relay region beside them.
SNAPSHOT_PARTS='home teller certificate-roots homes scaffold .env compose'

# The snapshot folder `$1` is whole: complete, taken by the update of a home
# of release `$2`, with each part, and each file without which the home would
# not open; nobody else may read any of it; the teller's keys are those whose
# digest is `$3`; .env, the compose file and the file of certificates are the
# files `$4`, `$5` and `$6`, as they were before; the description is of the home
# .env names; the folders programs keep are an archive that holds something; and
# the database is whole and has the person `$7`. The database is read as a copy
# in the folder `$8`, so that a snapshot is left as it was taken.
snapshot_whole() {
  local at="$1" manifest file open said
  [ -f "$at/snapshot.json" ] || { echo "the snapshot $at has no snapshot.json"; return 1; }
  manifest="$(cat "$at/snapshot.json")"
  [ "$(jget "$manifest" complete)" = true ] || { echo "the snapshot does not say that it is complete"; return 1; }
  [ "$(jget "$manifest" taken_by)" = update ] || { echo "the snapshot was taken by $(jget "$manifest" taken_by), not by the update"; return 1; }
  [ "$(jget "$manifest" version)" = "$2" ] || { echo "the snapshot is of release $(jget "$manifest" version), not of $2"; return 1; }
  said="$(python3 -I -c 'import json, sys; print(*json.loads(sys.argv[1])["parts"])' "$manifest")"
  [ "$said" = "$SNAPSHOT_PARTS" ] || { echo "the snapshot holds $said, not $SNAPSHOT_PARTS"; return 1; }
  snapshot_parts "$at" || return 1
  for file in home/home.db home/home.json teller/keyring.json teller/floor teller/policy.json; do
    [ -f "$at/$file" ] && [ -s "$at/$file" ] || { echo "the snapshot lacks $file"; return 1; }
  done
  open="$(find "$at" \( ! -user "$(id -u)" -o ! -type l -perm /077 \) -print | head -n 3 | tr '\n' ' ')"
  [ -z "$open" ] || { echo "the snapshot is open to others: $open"; return 1; }
  [ "$(sha256sum <"$at/teller/keyring.json" | cut -d ' ' -f 1)" = "$3" ] || { echo "the snapshot has another keyring than the home had"; return 1; }
  cmp -s "$at/.env" "$4" || { echo "the snapshot's .env is not the one the home had"; return 1; }
  cmp -s "$at/compose" "$5" || { echo "the snapshot's compose file is not the one the home had"; return 1; }
  cmp -s "$at/certificate-roots" "$6" || { echo "the snapshot's certificates are not the ones the home had"; return 1; }
  [ "$(jget "$(cat "$at/home/home.json")" home_id)" = "$(sed -n 's/^CYFR_INSTANCE_ID=//p' "$4" | tail -n 1)" ] || { echo "the snapshot's home is not the one its .env names"; return 1; }
  mkdir -p "$8"
  cp "$at"/home/home.db* "$8/"
  python3 -I - "$at/homes" "$8/home.db" "$7" <<'PY'
import sqlite3, sys, tarfile
homes, database, person = sys.argv[1:]
def fails(why):
    print(why)
    sys.exit(1)
try:
    with tarfile.open(homes) as kept:
        if not any(it.isfile() and it.size for it in kept):
            fails("the snapshot's folders programs keep hold no file")
except tarfile.TarError:
    fails("the snapshot's folders programs keep are no archive")
try:
    db = sqlite3.connect(database)
    whole = db.execute("PRAGMA integrity_check").fetchone()[0]
    people = db.execute("SELECT count(*) FROM sanctum_people WHERE person_id = ?", (person,)).fetchone()[0]
except sqlite3.Error as why:
    fails(f"the snapshot's database does not read ({why})")
if whole != "ok":
    fails(f"the snapshot's database is not whole: {whole}")
if people != 1:
    fails(f"the snapshot's database has the person {people} times")
PY
}
