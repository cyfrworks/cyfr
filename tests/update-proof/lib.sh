# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The update proof's readings and teardown (tests/update-proof/run.sh),
# sourced by it and by their stand-in cases (tests/update-proof/lib-test.sh).
# A reading takes what the run read as its arguments: it answers 0, or 1
# with the reason on stdout, which the run fails with. The teardown's
# functions call `docker`, which the stand-in cases define.

# The value at path `$2...` of the JSON `$1`: a string as itself, anything
# else as JSON, null for a step that is not there.
jget() {
  printf '%s' "${1:-null}" | python3 -I -c '
import json, sys
value = json.load(sys.stdin)
for step in sys.argv[1:]:
    if isinstance(value, list):
        value = value[int(step)] if -len(value) <= int(step) < len(value) else None
    else:
        value = value.get(step) if isinstance(value, dict) else None
print(value if isinstance(value, str) else json.dumps(value))' "${@:2}"
}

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
# The stack's fixed names and subnets
# ---------------------------------------------------------------------------

# Who holds what the stack fixes: `$1` holds its `name NAME` and `subnet
# CIDR` lines, `$2` the daemon's containers (`NAME PROJECT STATUS`, one a
# line) and `$3` its networks (`NAME CIDR...`). A container of the fixed
# name and a network whose subnet overlaps a fixed one hold it, as Docker
# refuses an overlapping pool; what the project `$4` holds is its own.
# Prints one sentence per holder.
holders() {
  python3 -I - "$1" "$2" "$3" "$4" <<'PY'
import ipaddress, sys
fixed, containers, networks, project = open(sys.argv[1]).read().split("\n"), sys.argv[2], sys.argv[3], sys.argv[4]
names = {l.split()[1] for l in fixed if l.startswith("name ")}
subnets = [ipaddress.ip_network(l.split()[1], strict=False) for l in fixed if l.startswith("subnet ")]
for line in containers.splitlines():
    parts = line.split(" ", 2)
    if len(parts) >= 2 and parts[0] in names and parts[1] != project:
        print(f"the container name {parts[0]}, which the stack fixes, is held by the container {line}")
for line in networks.splitlines():
    parts = line.split()
    if not parts or (project and parts[0].startswith(project + "_")):
        continue
    for cidr in parts[1:]:
        try:
            held = ipaddress.ip_network(cidr, strict=False)
        except ValueError:
            continue
        for subnet in subnets:
            if held.version == subnet.version and held.overlaps(subnet):
                print(f"the subnet {subnet}, which the stack fixes, is held by the network {parts[0]} ({cidr})")
PY
}

# ---------------------------------------------------------------------------
# The services after the update
# ---------------------------------------------------------------------------

# Every container of the project is of a declared service: `$1` the
# declared services, `$2` the project's containers as `SERVICE=STATE/STATUS`.
undeclared() {
  local line service
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    service=${line%%=*}
    grep -qxF -- "$service" <<<"$1" || { echo "the project holds a container of $service, a service the file does not declare: $line"; return 1; }
  done <<<"$2"
}

# Every declared service (`$1`) has a container (`$2`, as above) that runs,
# healthy where it has a health check.
all_running() {
  local service state
  while IFS= read -r service; do
    [ -n "$service" ] || continue
    state="$(grep -E "^$service=" <<<"$2" | head -n 1)"
    [ -n "$state" ] || { echo "the declared service $service has no container"; return 1; }
    grep -qE '=running/(.*\(healthy\)|Up [^()]*)$' <<<"$state" || { echo "the declared service $service is not running healthy: $state"; return 1; }
  done <<<"$1"
}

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

# What the update says it removed, the names of the sentence starting
# `$1` in the log `$2`, is exactly what `$3` (before) held and `$4`
# (after) does not, as sorted names one a line; `$5` names the kind.
removed_as_said() {
  local said gone
  said="$(sed -nE "s/^$1 release [^ ]+ does not (run|use): (.*)\.$/\2/p" "$2" | tr ',' '\n' | sed 's/^ *//' | grep . | sort -u)"
  gone="$(comm -23 <(grep . <<<"$3" | sort -u) <(grep . <<<"$4" | sort -u))"
  [ "$said" = "$gone" ] || { echo "the update says it removed the $5 '$(tr '\n' ' ' <<<"$said")', and what was there before and is gone after is '$(tr '\n' ' ' <<<"$gone")'"; return 1; }
}

# ---------------------------------------------------------------------------
# The report's .env advice
# ---------------------------------------------------------------------------

# The advice the log `$1` gives for .env lines, one `LINE KEY HOST PUT` a
# line, each in the one form a person can follow: the host named, what
# to put in its place, and the rest of the line kept.
report_edits() {
  sed -nE 's/^  ([A-Z0-9_]+), line ([0-9]+), names ([a-z0-9-]+): put ([a-z0-9.-]+) in place of \3 in (its URL, keeping the rest of the line as it is|that line, keeping the rest of it as it is)$/\2 \1 \3 \4/p' "$1"
}

# The report in the log `$1` is sane: every line it names comes with an
# edit a person can follow, and it says what cannot work until they are
# made exactly when it names one; and for the egress setting, whose value
# before the update was `$2` and must become `$3`, the advice is there and
# names each retired host and its replacement when they differ, and is
# not when they are the same.
report_sane() {
  local named edits closing egress want
  named="$(grep -E '^  [A-Z0-9_]+, line [0-9]+, names [a-z0-9-]+: ' "$1" || true)"
  edits="$(report_edits "$1")"
  if [ "$(grep -c . <<<"$named")" != "$(grep -c . <<<"$edits")" ]; then
    echo "the update names .env lines whose advice is no edit a person can follow: $(grep -vE ': put [a-z0-9.-]+ in place of [a-z0-9-]+ in (its URL, keeping the rest of the line as it is|that line, keeping the rest of it as it is)$' <<<"$named" | head -n 3)"
    return 1
  fi
  closing="$(grep -c -E "^Until each of these lines is changed so and 'cyfr up' is run, CYFR cannot reach " "$1" || true)"
  if [ -n "$edits" ] && [ "$closing" != 1 ]; then echo "the update names .env lines to change and does not say what cannot work until they are"; return 1; fi
  if [ -z "$edits" ] && [ "$closing" != 0 ]; then echo "the update says CYFR cannot reach a host until lines are changed, and names no line to change"; return 1; fi
  egress="$(awk '$2 == "CYFR_PRIVATE_EGRESS_TARGETS" { print $3 " " $4 }' <<<"$edits" | sort -u)"
  want="$(python3 -I -c '
import sys
before, after = sys.argv[1].split(","), sys.argv[2].split(",")
print("\n".join(sorted({b + " " + a for b, a in zip(before, after) if b != a})))' "$2" "$3")"
  [ "$egress" = "$want" ] || { echo "for CYFR_PRIVATE_EGRESS_TARGETS ($2, to become $3) the update advises '$(tr '\n' ';' <<<"$egress")', not '$(tr '\n' ';' <<<"$want")'"; return 1; }
  if [ -n "$want" ]; then
    grep -E "^Until each of these lines is changed so and 'cyfr up' is run, CYFR cannot reach " "$1" | grep -qwF -- "$(cut -d ' ' -f 2 <<<"$want" | head -n 1)" ||
      { echo "the update's closing sentence does not name $(cut -d ' ' -f 2 <<<"$want" | head -n 1), which CYFR cannot reach until the egress line is changed"; return 1; }
  fi
}

# Every setting of the file `$2`, a .env as its person left it, stands in the
# file `$1`, its last assignment as Compose reads it, except for settings
# the update report (`$3`) says it removes and the names given after it.
settings_stand() {
  python3 -I - "$@" <<'PY'
import re, sys
def read(path):
    return dict(line.rstrip("\n").split("=", 1) for line in open(path) if re.match(r"[A-Za-z_][A-Za-z0-9_]*=", line))
now, left, but = read(sys.argv[1]), read(sys.argv[2]), set(sys.argv[4:])
key = r"[A-Za-z_][A-Za-z0-9_]*"
removal = re.compile(
    r"Removed from \.env the settings release [0-9][A-Za-z0-9.+-]* shipped and release "
    + r"[0-9][A-Za-z0-9.+-]* no longer reads: (" + key + r"(?:, " + key + r")*)\."
)
with open(sys.argv[3]) as report:
    retired = {
        name for line in report if (match := removal.fullmatch(line.rstrip("\n")))
        for name in match[1].split(", ")
    }
def stands(name, value):
    if name not in now:
        return name in retired
    return name in but or now[name] == value
other = sorted(name for name, value in left.items() if not stands(name, value))
if other:
    print(f".env no longer has what its person left in {', '.join(other)}")
    sys.exit(1)
PY
}

# ---------------------------------------------------------------------------
# The person's things
# ---------------------------------------------------------------------------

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

# The program's answer `$1` (its uid, home, the owners of its home and of
# the marker as the filesystem gives them, and the marker's bytes) holds
# the home `$2`, the marker `$3` and the uid `$4` throughout. A red names
# the whole answer beside what it found.
kept_home() {
  local field said="the program answered $1"
  [ "$(jget "$1" home)" = "$2" ] || { echo "the program's home is $(jget "$1" home), not $2; $said"; return 1; }
  [ "$(jget "$1" mark)" = "$3" ] || { echo "the program's home holds '$(jget "$1" mark)', not $3; $said"; return 1; }
  for field in uid home_owner mark_owner; do
    [ "$(jget "$1" "$field")" = "$4" ] || { echo "the program's $field is $(jget "$1" "$field"), not $4; $said"; return 1; }
  done
}

# ---------------------------------------------------------------------------
# The update's snapshot
# ---------------------------------------------------------------------------

# The snapshot folder `$1` holds every part its manifest lists, each there
# and not empty: a file of some bytes, a folder holding something.
snapshot_parts() {
  local part path
  for part in $(python3 -I -c 'import json, sys; print("\n".join(json.load(open(sys.argv[1]))["parts"]))' "$1/snapshot.json"); do
    path="$1/$part"
    if [ -d "$path" ]; then
      [ -n "$(ls -A "$path")" ] || { echo "the snapshot's part $part is an empty folder"; return 1; }
    else
      [ -s "$path" ] || { echo "the snapshot's part $part, which its manifest lists, is missing or empty"; return 1; }
    fi
  done
}

# The parts of a snapshot of a home whose link is off and whose .env names a
# file of certificates, as snapshot.json names them: one whose link runs has its
# relay region beside them.
SNAPSHOT_PARTS='home teller certificate-roots homes scaffold .env compose Caddyfile'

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

# ---------------------------------------------------------------------------
# A start of the command line's
# ---------------------------------------------------------------------------

# A start, the command line's run `cli $@`, that fails is looked at once
# more: a holder of a name or subnet the stack fixes there now
# (fixed_holders) ends the run with 69 (missing), naming it; otherwise the
# failure is red (fail). The caller defines the four.
start() {
  local status=0 held
  cli "$@" || status=$?
  [ "$status" -ne 0 ] || return 0
  held="$(fixed_holders)" || held=""
  [ -z "$held" ] || missing "cyfr ${*:3} failed while $(head -n 1 <<<"$held")"
  fail "cyfr ${*:3} exited $status: $(tail -n 30 "$PROOF/logs/$2.log" 2>/dev/null)"
}

# ---------------------------------------------------------------------------
# The teardown
# ---------------------------------------------------------------------------

# The run's exit status once its teardown is done: the run's own `$1`, but
# a teardown that failed (`$2` not 0) is red, never passed or not run.
exit_status() {
  if [ "$2" -ne 0 ] && { [ "$1" -eq 0 ] || [ "$1" -eq 69 ]; }; then echo 1; else echo "$1"; fi
}

# Runs the command after `$1`, its description, until it succeeds, at most
# three times, 3 s apart (UPDATE_PROOF_PAUSE); a third failure is named.
removal() {
  local what="$1" attempt err=""
  shift
  for attempt in 1 2 3; do
    if err="$("$@" 2>&1 >/dev/null)"; then return 0; fi
    [ "$attempt" = 3 ] || sleep "${UPDATE_PROOF_PAUSE:-3}"
  done
  echo "::error::update proof teardown: $what failed three times: ${err:0:600}" >&2
  return 1
}

# What the project `$1` holds on the daemon, by its label: containers,
# then networks, then volumes, each removed. A listing that fails is
# nothing known gone.
project_gone() {
  local project="$1" id ids kind failed=""
  for kind in container network volume; do
    case "$kind" in
      container) ids="$(docker ps -aq --filter "label=com.docker.compose.project=$project")" ;;
      network) ids="$(docker network ls -q --filter "label=com.docker.compose.project=$project")" ;;
      volume) ids="$(docker volume ls -q --filter "label=com.docker.compose.project=$project")" ;;
    esac || { echo "::error::update proof teardown: the project $project's ${kind}s could not be listed" >&2; return 1; }
    for id in $ids; do
      case "$kind" in
        container) removal "docker rm --force $id" docker rm --force --volumes "$id" || failed=1 ;;
        network) removal "docker network rm $id" docker network rm "$id" || failed=1 ;;
        volume) removal "docker volume rm $id" docker volume rm "$id" || failed=1 ;;
      esac
    done
  done
  [ -z "$failed" ]
}

# The release tags `$@` removed; one not there is gone already.
tags_gone() {
  local made failed=""
  for made in "$@"; do
    docker image inspect "$made" >/dev/null 2>&1 || continue
    removal "docker image rm $made" docker image rm "$made" || failed=1
  done
  [ -z "$failed" ]
}

# The folder `$1` given back to this user through a container of the image
# `$2` (data/ is the home's programs'), then removed.
folder_gone() {
  [ -d "$1" ] || return 0
  if [ -e "$1/data" ]; then
    removal "taking $1 back from the image's user" docker run --rm --name "${RUN:-update-proof}-chown-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')" \
      --network none --user 0 --volume "$1:/work" --entrypoint chown "$2" -R "$(id -u):$(id -g)" /work || return 1
  fi
  removal "removing $1" rm -rf "$1"
}

# The run's teardown, in the order of what depends on what: the project
# (`$1`, when set), then the release tags (`$5...`), then the run's
# worktree `$4` (of the checkout ROOT), and only once all of those are
# known gone, the run folder `$2`, given back through the image `$3`. A step
# that fails keeps the folder, which names the run for the next run's sweep, and
# says so.
# Answers 1 when anything is left.
teardown() {
  local project="$1" folder="$2" image="$3" tree="$4" failed=""
  shift 4
  if [ -n "$project" ]; then project_gone "$project" || failed=1; fi
  tags_gone "$@" || failed=1
  if [ -n "$tree" ] && [ -d "$tree" ]; then
    git -C "$ROOT" worktree remove --force "$tree" >/dev/null 2>&1 || removal "removing the worktree $tree" rm -rf "$tree" || failed=1
    git -C "$ROOT" worktree prune || true
  fi
  if [ -n "$failed" ]; then
    echo "::error::update proof teardown: $folder is kept, since what the run made is not known gone; the next run's start sweeps it" >&2
    return 1
  fi
  folder_gone "$folder" "$image"
}
