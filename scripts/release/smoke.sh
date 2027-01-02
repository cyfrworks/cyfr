#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Sets a CYFR up from a release, looks after it by `cyfr` alone, and proves
# that what it holds is there after each step:
#   scripts/release/smoke.sh --locus IMAGE [--image IMAGE]
#
# IMAGE is Dockerfile's, built here and removed after when none is given, and
# --locus Dockerfile.locus's. Two releases are packed of them, as release.yml
# packs one: the scaffold, and a release.json that `cyfr`'s own verifier
# reads. Nothing signs them, so the `cyfr` used is this tree's, built to read
# releases from a folder (cmd/release_proof.go), which no release lets out.
# Then, as a person does it:
#
#   up            a first run, whose setup link is told once, and the home
#                 answers on this machine
#   setup-link    a new one, with the running home stopped and started again
#   access        what is reached, and by whom
#   backup        everything of the home, its keys among it
#   restore       over a home that has gone on, and over an empty folder
#   up            once more, over links that cyfrd's own user planted
#   update        to the second release, with its snapshot
#   down          and nothing of it runs
#
# It needs Docker with the containerd image store, which alone names a local
# image by its digest, the AppArmor profile loaded
# (scripts/ci/apparmor-profile.sh), Go, curl and python3. The stack has a name,
# a network and a port of its own, and is removed with its volumes and its
# folders however this ends. SMOKE_KEEP=1 keeps them, and says where.
#
# Exit 0 when all held, 1 at the first that did not, 64 on usage.
set -euo pipefail

usage="usage: $0 --locus IMAGE [--image IMAGE]"
refuse() { echo "$1" >&2; exit 64; }
image='' locus=''
while [ "$#" -gt 0 ]; do
  [ "$#" -ge 2 ] && [ -n "$2" ] || refuse "$usage"
  case $1 in
    --image | --locus) printf -v "${1#--}" %s "$2" ;;
    *) refuse "$usage" ;;
  esac
  shift 2
done
[ -n "$locus" ] || refuse "$usage"

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
name=${PROOF_RUN_PREFIX:-}cyfr-release-smoke-$$
work=$(mktemp -d "${TMPDIR:-/tmp}/$name.XXXXXX")
home=$work/$name
tools=busybox:1.37-musl@sha256:ab3c17bffe320906cb217e1ef8d840a2c188a4a133b53216f6f10acb6360981d
made=() # images named or built here
project_of() {
  local p
  p=$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$home/.env" 2>/dev/null || true)
  printf '%s\n' "${p:-$name}"
}
cleanup() {
  status=$?
  trap - EXIT
  local project
  project=$(project_of)
  if [ "$status" != 0 ]; then
    docker ps --all --filter "label=com.docker.compose.project=$project" --format '{{.Names}} {{.Status}}' >&2 || true
    for service in cyfrd teller; do docker logs --tail 15 "$project-$service-1" >&2 2>&1 || true; done
  fi
  if [ -n "${SMOKE_KEEP:-}" ]; then
    echo "kept: $work, and the containers of the project $project" >&2
    exit "$status"
  fi
  local ids
  ids=$(docker ps --all --quiet --filter "label=com.docker.compose.project=$project")
  # shellcheck disable=SC2086 # one word each
  [ -z "$ids" ] || docker rm --force --volumes $ids >/dev/null 2>&1 || true
  ids=$(docker volume ls --quiet --filter "label=com.docker.compose.project=$project")
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker volume rm --force $ids >/dev/null 2>&1 || true
  ids=$(docker network ls --quiet --filter "label=com.docker.compose.project=$project")
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker network rm $ids >/dev/null 2>&1 || true
  # What the home's users made is theirs to remove, or root's.
  docker run --rm --network none --volume "$work:/work" "$tools" rm -rf "/work/$name" >/dev/null 2>&1 || true
  rm -rf "$work"
  for one in "${made[@]}"; do docker image rm "$one" >/dev/null 2>&1 || true; done
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

began=$EPOCHSECONDS
ok() { printf 'ok  %3ss  %s\n' "$((EPOCHSECONDS - began))" "$*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# --- two releases of it ----------------------------------------------------

if [ -z "$image" ]; then
  image=$name made+=("$name")
  docker build --quiet --tag "$image" --file "$root/Dockerfile" "$root" >/dev/null
  ok 'the image is built'
fi
said=$(docker run --rm --network none "$image" admin schema)
schema=$(sed -n 's/^CYFR_SCHEMA=//p' <<<"$said") its=$(sed -n 's/^CYFR_RELEASE=//p' <<<"$said")
# Versions of this run's alone: the images are named by them, so that no other
# run's are taken for its own, and none that was here before is taken away. The
# second is later than the one the image's programs say they are of, since no
# home is updated to an earlier one.
IFS=. read -r major minor patch <<<"${its%%-*}"
old=0.0.0-smoke.$$ new=$major.$minor.$((patch + 1))-smoke.$$
# The older one's image, by another digest, of the same programs. The later
# one's is the image itself.
printf 'FROM %s\nLABEL run.cyfr.smoke=%s\n' "$image" "$old" | docker build --quiet --tag "$name-old" - >/dev/null
made+=("$name-old")
digest() { docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$1" | sed -n 's/^.*@//p' | head -n 1; }
# A port nobody has, and one of 200 networks nobody else is likely on.
port=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
net=172.16.$((RANDOM % 200 + 20))
releases=$work/releases
for version in "$old" "$new"; do
  if [ "$version" = "$old" ]; then from=$name-old; else from=$image; fi
  for one in "$from=ghcr.io/cyfrworks/cyfr:$version" "$locus=ghcr.io/cyfrworks/cyfr-locus:$version"; do
    ! docker image inspect "${one#*=}" >/dev/null 2>&1 || fail "${one#*=} is here already, and is not this run's"
    docker tag "${one%%=*}" "${one#*=}"
    made+=("${one#*=}")
  done
  cyfr=$(digest "ghcr.io/cyfrworks/cyfr:$version") runs=$(digest "ghcr.io/cyfrworks/cyfr-locus:$version")
  [ -n "$cyfr" ] && [ -n "$runs" ] || fail 'Docker names no local image by its digest: it needs the containerd image store'
  mkdir -p "$releases/$version"
  packed=$releases/$version/cyfr-scaffold.tar.gz
  "$root/scripts/release/scaffold.sh" "$packed" "$version" "$cyfr" "$runs" >/dev/null
  # On a machine others work on, this one has a port and a network of its own.
  python3 -I - "$packed" "$port" "$net" <<'PY'
import io, sys, tarfile

path, port, net = sys.argv[1:]
held = {}
with tarfile.open(path) as packed:
    for one in packed:
        held[one.name] = (one, packed.extractfile(one).read() if one.isfile() else None)
swaps = {".env.example": ("CYFR_PORT=4000", f"CYFR_PORT={port}"), "docker-compose.yml": ("172.16.241", net)}
with tarfile.open(path, "w:gz") as packed:
    for name, (one, data) in held.items():
        if name in swaps:
            old, new = (it.encode() for it in swaps[name])
            assert old in data, name
            data = data.replace(old, new)
            one.size = len(data)
        packed.addfile(one, None if data is None else io.BytesIO(data))
PY
  # Of the scaffold as it is served, so its digest is the one that is.
  "$root/scripts/release/manifest.sh" "$packed" "$version" "$cyfr" "$cyfr" "$runs" "$schema" >"$releases/$version/release.json"
  python3 -I "$root/tests/ci-release-graph.py" --manifest "$releases/$version/release.json" --version "$version" --scaffold "$packed" >"$work/said" 2>&1 ||
    fail "release $version: $(cat "$work/said")"
done
# A home that runs says of which release its programs are, which this run has
# under a name of its own.
ln -s "$old" "$releases/$its"
echo "$old" >"$releases/latest"
ok 'two releases are packed, and release.json has the shape of any'

# `cyfr`, as each release has it. A pull of an image that is here by its
# digest, and on no registry, is answered from here.
mkdir -p "$work/bin" "$work/account"
real=$(command -v docker)
printf '%s\n' '#!/bin/sh' 'for last in "$@"; do :; done' \
  'case "$1 $last" in' \
  "  'pull ghcr.io/cyfrworks/cyfr'*) exec $real image inspect --format '{{.Id}}' \"\$last\" ;;" \
  'esac' "exec $real \"\$@\"" >"$work/bin/docker"
chmod +x "$work/bin/docker"
builds=()
for version in "$old" "$new"; do
  (cd "$root/apps/codex" && CGO_ENABLED=0 go build -mod=readonly -tags releaseproof -o "$work/bin/cyfr-$version" \
    -ldflags "-X github.com/cyfr/codex/internal/version.Version=$version -X github.com/cyfr/codex/cmd.proofReleases=$releases" .) &
  builds+=("$!")
done
for build in "${builds[@]}"; do wait "$build"; done
by=$old
cyfr() {
  env HOME="$work/account" DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}" CYFR_FOLDER="$home" CYFR_NO_UPDATE_CHECK=1 CYFR_NO_INTERACTIVE=1 \
    PATH="$work/bin:$PATH" "$work/bin/cyfr-$by" "$@" </dev/null
}
# does WHAT COMMAND...: has it done, and tells what it said when it is not.
does() {
  local what=$1 got=0
  shift
  cyfr "$@" >"$work/said" 2>&1 || got=$?
  [ "$got" = 0 ] || { cat "$work/said" >&2; fail "$what: cyfr $1 ended with $got"; }
}
says() { grep -qF -- "$1" "$work/said" || { cat "$work/said" >&2; fail "it does not say: $1"; }; }
answers() { curl --silent --fail --max-time 5 "http://localhost:$port/" 2>/dev/null | grep -q '/_k/[0-9a-f]*\.js'; }
in_data() { docker run --rm --network none --volume "$home/data:/data" "$tools" sh -c "$1"; }
# holding: which files of CYFR's folder have one of the lines on standard input in
# them, read as root, since this account may not read what the two programs keep.
holding() {
  docker run --rm --interactive --network none --volume "$home:/cyfr:ro" "$tools" \
    sh -c 'cat >/tmp/lines && find /cyfr -type f -exec grep -lF -f /tmp/lines {} +' || true
}
of() { docker inspect --format "$2" "$(project_of)-$1-1"; }

# --- a first run -----------------------------------------------------------

does 'a first run' up
answers || fail "nothing answers at http://localhost:$port"
says "http://localhost:$port/setup#"
link=$(grep -oE 'setup#[0-9a-f]{64}' "$work/said" | sort -u)
[ "$(wc -l <<<"$link")" = 1 ] || fail 'a first run gives more than one setup link'
ok 'cyfr up sets a CYFR up, tells its setup link, and it answers on this machine'

[ "$(in_data 'stat -c "%a %u:%g %n" /data /data/home /data/teller /data/run /data/home/home.json /data/teller/policy.json /data/locus /data/locus/homes /data/locus/public /data/locus/homes/*')" = "711 0:0 /data
700 10001:10001 /data/home
700 10002:10001 /data/teller
1770 0:10001 /data/run
400 10001:10001 /data/home/home.json
400 10002:10001 /data/teller/policy.json
711 0:0 /data/locus
700 0:0 /data/locus/homes
755 0:0 /data/locus/public
400 0:0 /data/locus/homes/$(sed -n 's/^CYFR_INSTANCE_ID=//p' "$home/.env").json" ] || fail 'the folders are not their users alone'
[ "$(of cyfrd '{{.Config.User}} {{.HostConfig.ReadonlyRootfs}}') $(of teller '{{.Config.User}}')" = '10001:10001 true 10002:10001' ] || fail 'the two programs are not two users'
[ "$(of cyfrd '{{range .Config.Env}}{{println .}}{{end}}' | grep -c '^CYFR')" = 0 ] || fail 'cyfrd is told something by its environment'
# A key is 32 bytes in base64url. The teller's own file is found, so the look is one.
secrets=$(in_data 'cat /data/teller/keyring.json' | grep -oE '"[A-Za-z0-9_-]{43}"' | tr -d '"') || fail 'the teller has no key'
found=$(holding <<<"$secrets"$'\n'"${link#setup#}")
[ "$found" = /cyfr/data/teller/keyring.json ] || fail "the keys to the home's data, or the setup token, are in: $found"
in_data 'cat /data/home/home.json' >"$work/home.json"
python3 -I - "$work/home.json" "$home/.env" "$root/contracts/vectors/host_control.json" <<'PY'
import json, re, sys

home, settings, vector = (open(path).read() for path in sys.argv[1:])
home, vector = json.loads(home), json.loads(vector)
env = dict(line.split("=", 1) for line in settings.splitlines() if re.match(r"[A-Z_]+=", line))
assert not env.get("CYFR_LINK") and "tunnel" not in home["listeners"], "the tunnel is on, and nobody turned it on"
assert home["home_id"] == env["CYFR_INSTANCE_ID"], "the home's id"
known = set().union(*(one["description"] for one in vector["descriptions"]))
assert set(home) <= known, set(home) - known
PY
ok 'each program has its own folder, the keys are in the teller'\''s alone and the setup token in no file, and home.json opens no tunnel'
running() { docker ps --filter "label=com.docker.compose.project=$(project_of)" --format '{{.Label "com.docker.compose.service"}}' | sort | paste -sd ' '; }
[ "$(running)" = 'cyfrd locus locus-guard teller' ] || fail "what runs is $(running)"
does 'how it is reached' access status
says "http://localhost:$port"

# --- a new setup link ------------------------------------------------------

does 'a new setup link' setup-link --yes
again=$(grep -oE 'setup#[0-9a-f]{64}' "$work/said" | sort -u)
[ -n "$again" ] && [ "$again" != "$link" ] || fail 'the new setup link is no new one'
answers || fail 'the home does not answer after a new setup link'
ok 'cyfr setup-link makes another, and the home answers again'

# --- a snapshot, put back --------------------------------------------------

keys_of() { in_data 'sha256sum /data/teller/keyring.json' | cut -d ' ' -f 1; }
keys=$(keys_of)
# The home's own folder there, as its Locus makes it with the first disk in it.
kept=/var/lib/locus/kept/$(sed -n 's/^CYFR_INSTANCE_ID=//p' "$home/.env")
docker exec "$(project_of)-locus-1" sh -c "{ [ -d $kept ] || mkdir -m 1773 $kept; } && mkdir $kept/smoke && echo kept >$kept/smoke/file"
does 'a snapshot' backup
snapshot=$(find "$home/backups" -mindepth 1 -maxdepth 1 -type d)
parts=$(python3 -I -c 'import json, sys; print(*json.load(open(sys.argv[1]))["parts"])' "$snapshot/snapshot.json")
[ "$parts" = 'home teller homes scaffold .env compose Caddyfile' ] || fail "the snapshot holds $parts"
for held in home/home.db home/home.json teller/keyring.json teller/floor teller/policy.json; do
  [ -s "$snapshot/$held" ] || fail "the snapshot lacks $held"
done
[ "$(sha256sum <"$snapshot/teller/keyring.json" | cut -d ' ' -f 1)" = "$keys" ] || fail 'the snapshot has another keyring'
[ -z "$(find "$snapshot" \( ! -user "$(id -u)" -o -perm /077 \) ! -type l)" ] || fail 'the snapshot is open to others'
answers || fail 'the home does not answer after its snapshot'
ok 'cyfr backup takes the home whole, its keys among it, and starts it again'

docker exec "$(project_of)-locus-1" sh -c "rm -r $kept/smoke; mkdir $kept/later"
does 'putting it back' restore "$snapshot"
says 'Restored ('
answers || fail 'the restored home does not answer'
[ "$(docker exec "$(project_of)-locus-1" sh -c "cat $kept/smoke/file; ls $kept")" = "kept
smoke" ] || fail 'the folders programs keep are not the ones of the snapshot'
[ "$(keys_of)" = "$keys" ] || fail 'the restored home has other keys'
[ ! -e "$home/.cyfr/restore.env" ] || fail 'the bar stands after the restore'
ok 'cyfr restore puts it back over a home that went on, declares it and opens it'

# What stands in the way of one start stands in the way of every one.
echo "CYFR_RESTORE_INCOMPLETE=$snapshot" >"$home/.cyfr/restore.env"
! cyfr up >"$work/said" 2>&1 || fail 'a barred home starts'
says 'was cut short'
rm "$home/.cyfr/restore.env"
cp -p "$home/.env" "$work/env"
echo 'CYFR_CRYPTO_KEYRING={}' >>"$home/.env"
for refused in up backup restore; do
  with=()
  [ "$refused" != restore ] || with=("$snapshot")
  ! cyfr "$refused" "${with[@]}" >"$work/said" 2>&1 || fail "cyfr $refused takes a keyring from .env"
  says 'CYFR_CRYPTO_KEYRING is set in .env'
done
cp -p "$work/env" "$home/.env"
answers || fail 'the home does not answer after what was refused'
ok 'a restore that is not declared bars the home, and a keyring in .env is refused'

# Whoever is cyfrd's user has the home's folder to write in, and what the next
# start writes there as root lands in no other file.
sealed() { in_data 'cd /data/teller && stat -c "%a %u:%g %n" * && sha256sum keyring.json floor policy.json'; }
before=$(sealed)
docker run --rm --network none --user 10001:10001 --volume "$home/data/home:/home" "$tools" sh -c '
  cd /home && rm -f home.json && ln -s ../teller/keyring.json home.json &&
  ln -s ../teller/keyring.json home.json.next && ln -s ../teller/floor .placing'
does 'a start over what cyfrd left' up
answers || fail 'the home does not answer after its description was a link'
[ "$(sealed)" = "$before" ] || fail "the start wrote to the teller's files: $(sealed)"
[ "$(in_data 'stat -c "%F %a %u:%g" /data/home/home.json; ls -A /data')" = 'regular file 400 10001:10001
home
locus
run
teller' ] || fail 'the description is no file of its own, or the start left something'
in_data 'rm /data/home/home.json.next /data/home/.placing'
ok "a start writes through no link of the home's to its keys"

# Two homes of one folder have one address: what runs is known by its id.
[ "$(of cyfrd '{{index .Config.Labels "run.cyfr.home"}}')" = "$(sed -n 's/^CYFR_INSTANCE_ID=//p' "$home/.env")" ] || fail "cyfrd's container does not say whose it is"

# --- the next release ------------------------------------------------------

by=$new
echo "$new" >"$releases/latest"
does 'an update' update --yes --continue-as "$new"
grep -q "image: ghcr.io/cyfrworks/cyfr:$new@" "$home/docker-compose.yml" || fail 'the stack does not name the new release'
[ "$(of cyfrd '{{.Image}}')" = "$(docker image inspect --format '{{.Id}}' "$image")" ] || fail 'what runs is not the image of the new release'
answers || fail 'the updated home does not answer'
[ "$(keys_of)" = "$keys" ] || fail 'the updated home has other keys'
[ "$(find "$home/backups" -mindepth 2 -maxdepth 2 -name snapshot.json | wc -l)" = 2 ] || fail 'the update took no snapshot'
ok 'cyfr update goes on to the next release, with a snapshot of the one before'

does 'the end of it' down
[ -z "$(running)" ] || fail "after down there runs $(running)"
# On a machine that lost it all but the snapshot.
mv "$snapshot" "$work/snapshot"
docker run --rm --network none --volume "$work:/work" "$tools" rm -rf "/work/$name/data"
docker volume rm "$(project_of)_homes" >/dev/null
does 'putting it back over nothing' restore "$work/snapshot"
answers || fail 'the home restored over nothing does not answer'
[ "$(keys_of)" = "$keys" ] || fail 'the home restored over nothing has other keys'
[ "$(of cyfrd '{{index .Config.Labels "run.cyfr.smoke"}}')" = "$old" ] || fail 'the restored home runs another release than its snapshot'
ok 'and the first snapshot brings the release before back, over nothing'
does 'the end of it' down
