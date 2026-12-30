#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The update proof: a CYFR set up from an older release, as a person sets one
# up, is updated by `cyfr update` to a release of this tree, and has what its
# person had.
#
#   tests/update-proof/run.sh [--image IMAGE] [--locus IMAGE]
#                             [--old-image IMAGE] [--old-locus IMAGE]
#
# The old side is what choose.sh chooses: the newest published release whose
# schema is this tree's, or else the pinned base. Its first
# line names it and why. Either is built here, from a worktree of its commit,
# by that commit's own files, which its own tree-layout.sh says the places of:
# its image by its Dockerfile, its Locus by its Dockerfile.locus
# (scripts/image.sh, which makes one image of two trees whose Locus is the
# same), its scaffold and its release.json by its release scripts, and its
# `cyfr`. The new side is this tree, made the same way. --image and --locus are this tree's two images where they are built
# already; the old side has --locus too where its Locus is the same.
# --old-image and --old-locus are the old side's where they are, each tagged
# old-<commit> with the one chosen, which plan.sh says beforehand. The new
# release has this tree's images as they are, by the digests they have. The
# older one's are labelled with its version, so that each has another digest
# than the new one's even where they are made of the same. Nothing signs either release, and each
# `cyfr` is built to read releases from a folder (cmd/release_proof.go). A
# pull of their images, which are in no registry, is answered from Docker's
# own store. Before that a home of the last published release is opened on this
# tree, whatever its schema (archived.sh), and --record is given which release
# that was. Both releases must say, by `cyfrd admin schema`, that they are of
# one schema: `cyfr` updates between no others.
#
# The install is the shipped stack, but for its network: the shipped one is
# fixed, one machine has one, and others work on this one, so that both
# scaffolds have a free one in its place. The first run of `cyfr up` writes the
# folder and .env, and is refused by the run's docker before it writes or
# starts anything of the home. .env is then given what a person sets there: a
# port, the link off, which would ask the relays, an account service of this
# machine's own with who vouches for it, and a private host. The home asks no
# other service for anything; `cyfr update` pulls the images of Caddy and
# Tailscale, which every release names, from their registry. The account service is the stand-in
# (tests/registry-stand-in/standin.py), at the address Docker's own bridge has,
# which containers reach.
#
# `cyfr up` then starts it and tells its setup link. A person sets the home up
# by it, and has (person.mjs): their session, a note, a file, a message in a
# thread, what their Aqua remembers of it, one of their crew, a credential, a run
# of a reagent and the file that wrote, a reagent of theirs, built, and a program
# with a kept folder and a file in it. Then `cyfr update`, whose report is followed as a
# person follows it. What must hold after it:
#
#   - every service the new file declares runs, healthy where it has a health
#     check, on the new release's images by their digests, and none was started
#     again; no container, network or volume of the project is left that the
#     file does not declare; each folder of the home is still its program's
#     alone; and the home answers;
#   - the update says that it updated, tells of no failure, and what it says it
#     removed is what was there and is gone; .env has what its person set;
#   - the person is signed in by the same cookie, and the home answers each of
#     their things as it did before, whole; a run begun now does what they
#     allowed for good before it and asks nothing; the scroll that ships is in
#     use, and their Aqua is told what the release tells it; their reagent is
#     built at its next version; and the program finds its file in its folder, each
#     whose it was;
#   - the update's snapshot is whole (lib.sh snapshot_whole), with the keys
#     the home had, which it has still.
#
# Everything is the run's own and named by it: the project, by its folder
# /var/tmp/cyfr/<RUN>, its networks and volumes, and the images, by the
# releases' versions. It is all removed however the run ends, by lib.sh's
# teardown, but for the Locus image under scripts/image.sh's own name and what
# was pulled, which are every worktree's. A run that was killed is removed by the next one's start.
#
# What this cannot show: the step that replaces the program itself, the check of
# a signature, and an AppArmor profile this machine has not loaded.
#
# It needs Docker on the containerd image store, the AppArmor profile loaded
# (scripts/ci/apparmor-profile.sh), git with the whole history, gh (the
# published releases), Go, Node, curl, openssl and python3. Every name it gives
# Docker begins with PROOF_RUN_PREFIX, which scripts/heavy-check.sh sets.
#
# Exits 0 when all held, 1 when something did not, 64 on usage, 69 without a
# prerequisite or with its network taken meanwhile, 130 and 143 on INT and TERM.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
# shellcheck source=scripts/lib/run-names.sh
. "$ROOT/scripts/lib/run-names.sh"
# shellcheck source=tests/update-proof/choose.sh
. "$HERE/choose.sh"
# shellcheck source=tests/lib/candidate-release.sh
. "$ROOT/tests/lib/candidate-release.sh"
# shellcheck source=tests/update-proof/lib.sh
. "$HERE/lib.sh"

usage="usage: $0 [--image IMAGE] [--locus IMAGE] [--old-image IMAGE] [--old-locus IMAGE] [--record FILE]"
GIVEN_IMAGE="" GIVEN_LOCUS="" GIVEN_OLD_IMAGE="" GIVEN_OLD_LOCUS="" RECORD=""
while [ "$#" -gt 0 ]; do
  [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "$usage" >&2; exit 64; }
  case "$1" in
    --image) GIVEN_IMAGE="$2" ;;
    --locus) GIVEN_LOCUS="$2" ;;
    --old-image) GIVEN_OLD_IMAGE="$2" ;;
    --old-locus) GIVEN_OLD_LOCUS="$2" ;;
    --record) RECORD="$2" ;;
    *) echo "$usage" >&2; exit 64 ;;
  esac
  shift 2
done

for name in $(compgen -e); do
  case "$name" in COMPOSE_*) unset "$name" ;; esac
done
RUN="${PROOF_RUN_PREFIX:-$(run_names_prefix "$ROOT")}update-proof-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
TMP_ROOT="$(run_names_root)"
# CYFR's folder, and in it the run's own.
WORK="$TMP_ROOT/$RUN"
PROOF="$WORK/proof"
RELEASES="$PROOF/releases"
PERSON="$PROOF/person"
SECRETS="$PERSON/secrets"
OLD_TREE="$PROOF/old-tree"
OLD_CYFR="$PROOF/bin/cyfr-old"
NEW_CYFR="$PROOF/bin/cyfr-new"
REAL_DOCKER="$(command -v docker || true)"
RELEASE_IMAGES=()
PROJECT="" LOCUS="" NET="" PORT="" STAND_IN=""

BEGAN=$SECONDS
step() { echo; echo "==> $*"; }
ok() { printf 'ok %4ss  %s\n' "$((SECONDS - BEGAN))" "$*"; }
fail() {
  printf '::error::%s\n' "$*" | without_secrets "$SECRETS" >&2
  exit 1
}
missing() {
  echo "not run: $*" >&2
  exit 69
}

for tool in docker git gh go node curl openssl python3; do
  command -v "$tool" >/dev/null 2>&1 || missing "$tool is not on PATH"
done
"$ROOT/scripts/ci/containerd-image-store.sh" --check >/dev/null 2>&1 ||
  missing "the Docker daemon is not on the containerd image store (scripts/ci/containerd-image-store.sh)"

# ---------------------------------------------------------------------------
# The teardown, and the sweep of what a killed run left
# ---------------------------------------------------------------------------

cleanup() {
  local code=$? id torn=0
  trap '' INT TERM
  if [ "$code" -ne 0 ] && [ -n "$PROJECT" ]; then
    echo "----- the project's containers -----" >&2
    docker ps -a --filter "label=com.docker.compose.project=$PROJECT" --format '{{.Names}} {{.Status}}' >&2 || true
    for id in $(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT" 2>/dev/null); do
      echo "----- the last lines of $(docker inspect --format '{{.Name}}' "$id" 2>/dev/null) -----" >&2
      docker logs --tail 40 "$id" 2>&1 | cut -c1-400 | without_secrets "$SECRETS" >&2 || true
    done
  fi
  if [ -n "$STAND_IN" ]; then
    kill "$STAND_IN" 2>/dev/null || true
    wait "$STAND_IN" 2>/dev/null || true
  fi
  teardown "$PROJECT" "$WORK" "$LOCUS" "$OLD_TREE" ${RELEASE_IMAGES[@]+"${RELEASE_IMAGES[@]}"} || torn=$?
  exit "$(exit_status "$code" "$torn")"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# The compose project of a folder of the name `$1`.
project_name() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-'
}

# What a run that was killed left: each folder named for one whose pid is
# gone, with its project, its images and its stand-in.
sweep_dead_runs() {
  local dir run base tags
  for dir in "$TMP_ROOT"/*update-proof-*; do
    [ -d "$dir" ] && [ -O "$dir" ] && [ "$dir" != "$WORK" ] || continue
    run=${dir##*/} base=${dir##*/}
    if [[ $base =~ $RUN_NAMES_PATTERN ]]; then base=${base:${#BASH_REMATCH[0]}}; fi
    [[ $base =~ ^update-proof-([0-9]+)-[0-9a-f]{8}$ ]] || continue
    ! ps -p "${BASH_REMATCH[1]}" >/dev/null 2>&1 || continue
    pkill -u "$(id -u)" -f -- "--state $dir/proof/" || true
    tags="$(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep -E -- "(^$run:|:.*-$run\.[12]\$)" || true)"
    local dead_project
    dead_project="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$dir/.env" 2>/dev/null || true)"
    [ -n "$dead_project" ] || dead_project="$(project_name "$run")"
    # shellcheck disable=SC2086 # one word each
    if teardown "$dead_project" "$dir" "$LOCUS" "" $tags; then
      echo "removed $dir, left by a run that is gone"
    else
      echo "::warning::update proof: could not remove what a run that is gone left in $dir" >&2
    fi
  done
  git -C "$ROOT" worktree prune
}

# ---------------------------------------------------------------------------
# A release of a tree
# ---------------------------------------------------------------------------

# makes_release SIDE TREE VERSION IMAGE LOCUS CYFR: the release VERSION of the
# checkout TREE, in RELEASES/VERSION, from its two images, and its `cyfr`. The
# side `new` is of the very images it is given, and `old` of ones made on them.
# SIDE_IMAGES has the references of the two by their digests, SIDE_SCHEMA the
# schema it answers and SIDE_SAYS the version its programs say they are.
SIDE_IMAGES=() SIDE_SCHEMA="" SIDE_SAYS=""
makes_release() {
  local side="$1" tree="$2" version="$3" image="$4" locus="$5" cyfr="$6"
  local folder="$RELEASES/$version" its="ghcr.io/cyfrworks/cyfr:$version" its_locus="ghcr.io/cyfrworks/cyfr-locus:$version" digest locus_digest
  if [ "$side" = new ]; then
    release_tag "$its" "$image"
    release_tag "$its_locus" "$locus"
  else
    release_build "$its" <<<"FROM $image
LABEL org.opencontainers.image.version=$version"
    release_build "$its_locus" <<<"FROM $locus
LABEL org.opencontainers.image.version=$version"
  fi
  tree_layout "$tree"
  digest="$(store_digest "$its")" || exit 1
  locus_digest="$(store_digest "$its_locus")" || exit 1
  if [ "$side" = new ]; then
    [ "$digest $locus_digest" = "$(image_digest "$image") $(image_digest "$locus")" ] ||
      fail "release $version is of $digest and $locus_digest, which are not the images it was given"
  fi
  SIDE_SAYS="$("$tree/$TREE_RELEASE/version.sh")" || fail "$side's tree has no version"
  SIDE_SCHEMA="$("$tree/$TREE_RELEASE/schema.sh" "$SIDE_SAYS" "$its")" || fail "$side's image does not say its schema"
  mkdir -p "$folder"
  "$tree/$TREE_RELEASE/scaffold.sh" "$folder/cyfr-scaffold.tar.gz" "$version" "$digest" "$locus_digest" >"$PROOF/logs/scaffold-$side.log" 2>&1 ||
    fail "$side's scaffold was not packed: $(tail -n 20 "$PROOF/logs/scaffold-$side.log")"
  on_net "$folder/cyfr-scaffold.tar.gz" "$NET" || fail "$side's scaffold is on no network of the run's"
  tar -xzOf "$folder/cyfr-scaffold.tar.gz" docker-compose.yml >"$PROOF/$side-compose.yml" || fail "$side's scaffold has no docker-compose.yml"
  "$tree/$TREE_RELEASE/manifest.sh" "$folder/cyfr-scaffold.tar.gz" "$version" "$digest" "$NO_ENTERPRISE_IMAGE" "$locus_digest" "$SIDE_SCHEMA" \
    >"$folder/release.json" || fail "$side's release.json was not written"
  release_cli "$tree/apps/codex" "$version" "$RELEASES" "$cyfr"
  SIDE_IMAGES=("$its@$digest" "$its_locus@$locus_digest")
  printf '%s\n' "ghcr.io/cyfrworks/cyfr@$digest" "ghcr.io/cyfrworks/cyfr-locus@$locus_digest" "${SIDE_IMAGES[@]}" >>"$PROOF/own-pulls"
}

# image_of SIDE TREE: the home's image of the checkout TREE, by its own file,
# as $RUN:SIDE.
image_of() {
  local began=$SECONDS
  RELEASE_IMAGES+=("$RUN:$1")
  tree_layout "$2"
  docker build --quiet --tag "$RUN:$1" --file "$2/$TREE_DOCKERFILE" "$2" >"$PROOF/logs/image-$1.log" 2>&1 ||
    fail "the image of $1's tree did not build: $(tail -n 30 "$PROOF/logs/image-$1.log")"
  ok "the image of $1's tree is built, in $((SECONDS - began))s"
}

# ---------------------------------------------------------------------------
# The install
# ---------------------------------------------------------------------------

# `cyfr` at `$1` as a person runs it: with no more of the caller's environment
# than PATH and how Docker is reached. What it says is in $PROOF/logs/$2.log.
cli() {
  local cyfr="$1" log="$PROOF/logs/$2.log"
  shift 2
  (
    cd "$WORK" || exit 1
    umask 022
    exec env -i CYFR_FOLDER="$WORK" HOME="$PROOF/home" PATH="$PROOF/shim:$PATH" LANG=C.UTF-8 TERM=dumb \
      DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}" \
      ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} ${DOCKER_CONTEXT:+DOCKER_CONTEXT="$DOCKER_CONTEXT"} \
      "$cyfr" "$@"
  ) </dev/null >"$log" 2>&1
}

# The run's docker, before the real one on `cyfr`'s PATH. A pull of an image
# this run made is answered from the store. While $PROOF/refuse-start is there,
# no container is run and nothing is started, which $PROOF/start-refused tells.
shim_install() {
  mkdir -p "$PROOF/shim"
  cat >"$PROOF/shim/docker" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = pull ] && grep -qxF -- "\${!#}" "$PROOF/own-pulls"; then
  exec "$REAL_DOCKER" image inspect --format '{{.Id}}' "\${!#}"
fi
if [ -e "$PROOF/refuse-start" ]; then
  for arg in "\$@"; do
    case "\$arg" in
      run | up)
        : >"$PROOF/start-refused"
        echo "the proof's docker starts nothing yet" >&2
        exit 1
        ;;
    esac
  done
fi
exec "$REAL_DOCKER" "\$@"
SH
  chmod +x "$PROOF/shim/docker"
}

env_value() { sed -n "s/^$1=//p" "$WORK/.env" | tail -n 1; }

# Sets `$1` to `$2` in .env as a person edits it: in its line, or in a line at
# the end where it has none. The file keeps its mode.
env_set() {
  local text
  text="$(NAME="$1" VALUE="$2" awk '
    BEGIN { name = ENVIRON["NAME"]; line = name "=" ENVIRON["VALUE"] }
    index($0, name "=") == 1 { if (!done) print line; done = 1; next }
    { print }
    END { if (!done) print line }
  ' "$WORK/.env")"
  printf '%s\n' "$text" >"$WORK/.env"
}

compose() { docker compose --project-directory "$WORK" "$@"; }

# Each network on the daemon and its subnets, one a line; one that is removed
# meanwhile is passed over.
network_subnets() {
  local id
  for id in $(docker network ls -q); do
    docker network inspect --format '{{.Name}}{{range .IPAM.Config}} {{.Subnet}}{{end}}' "$id" 2>/dev/null || true
  done
}

# Who has the run's network, or a part of it, that is not the project.
fixed_holders() { holders <(echo "subnet $NET.0/24") "" "$(network_subnets)" "$PROJECT"; }

# The profiles of the compose file `$1` that this install runs: all but those
# of an address for browsers, of which it has none, and the link's, which is
# off.
profiles_of() {
  local profile
  for profile in $(docker compose -f "$1" --project-directory "$WORK" config --profiles); do
    case "$profile" in
      domain | tailnet | link) ;;
      *) printf -- '--profile\n%s\n' "$profile" ;;
    esac
  done
}

# The project's containers, `SERVICE=STATE/STATUS` a line.
states() {
  docker ps -a --filter "label=com.docker.compose.project=$PROJECT" \
    --format '{{.Label "com.docker.compose.service"}}={{.State}}/{{.Status}}' | sort
}
# Its networks or its volumes, `$1`, by the names the file gives them: the one
# volume that says whose folder the project is of has none.
project_has() {
  docker "$1" ls --filter "label=com.docker.compose.project=$PROJECT" --format "{{.Label \"com.docker.compose.$1\"}}" | sed '/^$/d' | sort
}

# Every service of the compose file `$1` that this install runs has a
# container, that runs, within 180 s, and nothing else has one.
stack_runs() {
  local closes=$((SECONDS + 180)) declared now why
  local -a profiles
  mapfile -t profiles < <(profiles_of "$1")
  declared="$(compose ${profiles[@]+"${profiles[@]}"} config --services | sort)"
  [ -n "$declared" ] || fail "the compose file $1 declares no service"
  while :; do
    now="$(states)" || fail "the project's containers could not be listed"
    why="$(undeclared "$declared" "$now")" || fail "$why"
    if why="$(all_running "$declared" "$now")"; then break; fi
    [ "$SECONDS" -lt "$closes" ] || fail "after 180 s $why: $(tr '\n' ' ' <<<"$now")"
    sleep 1
  done
}

answers() { curl --silent --fail --max-time 5 "http://localhost:$PORT/" 2>/dev/null | grep '/_k/[0-9a-f]*\.js' >/dev/null; }

# A command in the home's folders, which are its programs' users' alone,
# through Locus's image: cyfrd's own has no program for it.
in_data() {
  docker run --rm --name "$RUN-reads-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')" --network none --user 0 --memory 256m \
    --volume "$WORK/data:/data:ro" --entrypoint sh "$LOCUS" -c "$1"
}
keyring() { in_data 'sha256sum /data/teller/keyring.json' | cut -d ' ' -f 1; }

# What the person does (person.mjs): the command `$1` with what comes after.
person() {
  local command="$1" said status=0
  shift
  said="$(node "$HERE/person.mjs" "$command" "$PERSON" "$@" 2>"$PROOF/logs/person.log")" || status=$?
  [ "$status" = 0 ] || fail "the person could not: $(tail -n 5 "$PROOF/logs/person.log")"
  [ -z "$said" ] || printf '%s\n' "$said"
}

# ---------------------------------------------------------------------------
# The account service
# ---------------------------------------------------------------------------

# The stand-in, for whoever writes an account at this machine's loopback, and
# for the home over TLS at the address of Docker's bridge, with a certificate
# of an authority of the run's own.
stand_in_starts() {
  local address port closes=$((SECONDS + 15)) at="$PROOF/directory"
  address="$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}')"
  [[ "$address" =~ ^[0-9.]+$ ]] || fail "Docker's bridge has no address"
  port="$(run_names_free_port)" || fail "no free port for the account service"
  mkdir -m 700 "$at"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=the update proof's authority" \
    -keyout "$at/authority.key" -out "$at/authority.pem" 2>/dev/null || fail "the run has no authority"
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$address" -keyout "$at/key.pem" -out "$at/asked.pem" 2>/dev/null &&
    openssl x509 -req -in "$at/asked.pem" -CA "$at/authority.pem" -CAkey "$at/authority.key" -days 2 \
      -extfile <(printf 'subjectAltName=IP:%s\nbasicConstraints=CA:FALSE\n' "$address") -out "$at/cert.pem" 2>/dev/null ||
    fail "the account service has no certificate"
  DIRECTORY="https://$address:$port"
  python3 -I "$ROOT/tests/registry-stand-in/standin.py" --address 127.0.0.1 --port 0 --origin "$DIRECTORY" \
    --also-tls "$address:$port" "$at/cert.pem" "$at/key.pem" --state "$at/state.json" --ready-file "$at/ready" </dev/null >"$PROOF/logs/directory.log" 2>&1 &
  STAND_IN=$!
  until [ -s "$at/ready" ]; do
    kill -0 "$STAND_IN" 2>/dev/null && [ "$SECONDS" -lt "$closes" ] || fail "the account service does not serve: $(tail -n 5 "$PROOF/logs/directory.log")"
    sleep 0.1
  done
  person account "$DIRECTORY" "http://127.0.0.1:$(cat "$at/ready")"
}

# ---------------------------------------------------------------------------
# After the update
# ---------------------------------------------------------------------------

# The report followed as a person follows it: each line of .env it names gets
# the edit it says, and `cyfr up` after them. The private host this person set
# is no service of any release's, so nothing is said of that line.
follow_report() {
  local edits why at key host put line
  FOLLOWED=()
  why="$(report_sane "$PROOF/logs/update.log" "$PRIVATE" "$PRIVATE")" || fail "$why"
  edits="$(report_edits "$PROOF/logs/update.log")"
  [ -n "$edits" ] || { ok "the update names no line of .env to change"; return; }
  while read -r at key host put; do
    line="$(sed -n "${at}p" "$WORK/.env")"
    [[ $line == "$key="* ]] || fail "the update names line $at of .env as $key, and that line is ${line%%=*}"
    grep -qE "(^|[^a-z0-9-])$host([^a-z0-9-]|$)" <<<"${line#*=}" || fail "the update says that line $at ($key) names $host, and it does not"
    env_set "$key" "$(sed -E "s/(^|[^a-z0-9-])$host([^a-z0-9-]|$)/\1$put\2/g" <<<"${line#*=}")"
    FOLLOWED+=("$key")
  done <<<"$edits"
  start "$NEW_CYFR" up-after-edits up
  ok "the report is followed: ${FOLLOWED[*]}"
}

update_readings() {
  local now id why declared kind restarts="" images="" service count created image runs
  local -a profiles
  stack_runs "$PROOF/new-compose.yml"
  now="$(states | cut -d= -f1)"
  for id in $(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT"); do
    read -r service count created image runs <<<"$(docker inspect \
      --format '{{index .Config.Labels "com.docker.compose.service"}} {{.RestartCount}} {{.Created}} {{.Config.Image}} {{.Image}}' "$id")"
    restarts+="$service $count $(($(date +%s) - $(date -d "$created" +%s)))"$'\n'
    images+="$service $image"$'\n'
    [ "$runs" = "$(docker image inspect --format '{{.Id}}' "$image")" ] || fail "$service runs $runs, which is not $image"
  done
  why="$(none_restarted "$restarts")" || fail "after the update $why"
  why="$(on_release "$images" "${NEW_IMAGES[@]}")" || fail "after the update $why"
  ok "what release $NEW_VERSION declares runs, on its images by their digests, none started again: $(paste -sd ' ' <<<"$now")"

  mapfile -t profiles < <(profiles_of "$PROOF/new-compose.yml")
  declared="$(compose ${profiles[@]+"${profiles[@]}"} config --format json)"
  for kind in network volume; do
    why="$(none_left "${kind}s" "$(python3 -I -c '
import json, sys
kind, stack = sys.argv[1], json.load(sys.stdin)
if kind == "network":
    print("\n".join({name for it in stack["services"].values() for name in it.get("networks") or {}}))
else:
    print("\n".join(stack.get("volumes") or {}))' "$kind" <<<"$declared")" "$(project_has "$kind")")" || fail "after the update $why"
  done
  ok "and nothing of the project is left that it does not declare"

  why="$(updated "$PROOF/logs/update.log" "$NEW_VERSION")" || fail "$why"
  why="$(removed_as_said "Removed this project's containers of services" "$PROOF/logs/update.log" "$BEFORE_SERVICES" "$now" "containers of")" || fail "$why"
  why="$(removed_as_said "Removed this project's networks" "$PROOF/logs/update.log" "$BEFORE_NETWORKS" "$(project_has network)" networks)" || fail "$why"
  why="$(settings_stand "$WORK/.env" "$PROOF/env-before" "$PROOF/logs/update.log" ${FOLLOWED[@]+"${FOLLOWED[@]}"})" || fail "$why"
  ok "the update says that it updated and of no failure, what it removed was there and is gone, and .env has what its person set"

  answers || fail "nothing answers at http://localhost:$PORT after the update"
  [ "$(in_data "$STANDS")" = "$STOOD" ] || fail "the home's folders are not whose they were: $(in_data "$STANDS")"
  [ "$(keyring)" = "$KEYS" ] || fail "the updated home has other keys"
  [ "$(in_data 'ls /data/locus/homes')" = "$(sed -n 's/^CYFR_INSTANCE_ID=//p' "$WORK/.env").json" ] || fail "the updated home's Locus knows $(in_data 'ls /data/locus/homes')"
  ok "the home answers, each of its folders is its program's alone, and it has the keys it had"
}

# Whose the home's folders are, and what in them is written as root.
STANDS='stat -c "%a %u:%g %n" /data /data/home /data/teller /data/run /data/home/home.json /data/teller/policy.json'
STOOD='711 0:0 /data
700 10001:10001 /data/home
700 10002:10001 /data/teller
1770 0:10001 /data/run
400 10001:10001 /data/home/home.json
400 10002:10001 /data/teller/policy.json'

# ---------------------------------------------------------------------------
# The run
# ---------------------------------------------------------------------------

mkdir -m 700 "$WORK"
# A person's usual one, where the queue's is 077.
umask 022
mkdir -p "$PROOF/logs" "$PROOF/home" "$PROOF/bin" "$RELEASES"
mkdir -m 700 "$PERSON"
(umask 077 && : >"$SECRETS")
: >"$PROOF/own-pulls"

published="$("$ROOT/scripts/ci/published-releases.sh")" || missing "gh cannot list the published releases"
# shellcheck disable=SC2086 # one word each
choice="$(old_side "$ROOT" HEAD $published)" || fail "the old side could not be chosen"
read -r OLD_KIND OLD_REF <<<"$(head -n 1 <<<"$choice")"
echo "update proof: $(sed -n 2p <<<"$choice")"
[ "$OLD_KIND" = base ] || OLD_REF="refs/tags/$OLD_REF"
old_commit="$(git -C "$ROOT" rev-parse "$OLD_REF^{commit}")" || fail "$OLD_REF is no commit here"
for given in "$GIVEN_OLD_IMAGE" "$GIVEN_OLD_LOCUS"; do
  [ -z "$given" ] || why="$(given_is_chosen "$given" "$old_commit")" || fail "$why"
done
git -C "$ROOT" worktree add -q --detach "$OLD_TREE" "$OLD_REF" || fail "no worktree of $OLD_REF"

tree_layout "$OLD_TREE"
old_version="$("$OLD_TREE/$TREE_RELEASE/version.sh")" || fail "the old side's tree has no version"
tree_layout "$ROOT"
versions="$(candidate_versions "$RUN" "$old_version" "$("$ROOT/$TREE_RELEASE/version.sh")")" || exit 1
read -r OLD_VERSION NEW_VERSION <<<"$versions"

step "two releases, $OLD_VERSION of ${OLD_REF:0:12} and $NEW_VERSION of this tree"
began=$SECONDS
new_locus="$GIVEN_LOCUS"
[ -n "$new_locus" ] || new_locus="$(cd "$ROOT" && scripts/image.sh --undated locus)" || fail "this tree's Locus image did not build"
LOCUS="$new_locus"
if [ "$(locus_name "$OLD_TREE")" = "$(locus_name "$ROOT")" ]; then
  old_locus="$new_locus"
  ok "one Locus image for both, whose trees have the same, in $((SECONDS - began))s"
else
  old_locus="$GIVEN_OLD_LOCUS"
  [ -n "$old_locus" ] || old_locus="$(cd "$OLD_TREE" && scripts/image.sh --undated locus)" || fail "the old side's Locus image did not build"
  ok "each side's Locus image, in $((SECONDS - began))s"
fi
sweep_dead_runs
if [ -z "$GIVEN_IMAGE" ]; then
  image_of new "$ROOT"
  GIVEN_IMAGE="$RUN:new"
fi
if [ -z "$GIVEN_OLD_IMAGE" ]; then
  image_of old "$OLD_TREE"
  GIVEN_OLD_IMAGE="$RUN:old"
fi
step "a home of the last published release, by the schema it archived"
"$HERE/archived.sh" "$GIVEN_IMAGE" ${RECORD:+"$RECORD"} || fail "a home of the last release does not open on this tree"
NET="$(free_net "$(network_subnets) $(ip -4 route 2>/dev/null || true)")" || missing "$NET"
makes_release old "$OLD_TREE" "$OLD_VERSION" "$GIVEN_OLD_IMAGE" "$old_locus" "$OLD_CYFR"
old_schema="$SIDE_SCHEMA" old_says="$SIDE_SAYS"
makes_release new "$ROOT" "$NEW_VERSION" "$GIVEN_IMAGE" "$new_locus" "$NEW_CYFR"
NEW_IMAGES=("${SIDE_IMAGES[@]}")
[ "$SIDE_SCHEMA" = "$old_schema" ] || fail "the old side's image is of the schema $old_schema, and the new one's of $SIDE_SCHEMA"
# A home that runs says of which release its programs are, by the version of
# their tree, and the update reads that release's scaffold.
ln -s "$OLD_VERSION" "$RELEASES/$old_says"
echo "$OLD_VERSION" >"$RELEASES/latest"
ok "both are packed, and both images answer the schema ${old_schema:0:12}"

step "the old release, set up as a person sets it up"
PROJECT="$(project_name "$RUN")"
held="$(fixed_holders)"
[ -z "$held" ] || missing "$(head -n 1 <<<"$held")"
shim_install
stand_in_starts
: >"$PROOF/refuse-start"
status=0
cli "$OLD_CYFR" up-first up --no-interactive || status=$?
rm -f "$PROOF/refuse-start"
[ "$status" -ne 0 ] && [ -e "$PROOF/start-refused" ] && [ -f "$WORK/.env" ] && [ ! -e "$WORK/data/home" ] ||
  fail "the first run did not end where its start is refused, and ended with $status: $(tail -n 20 "$PROOF/logs/up-first.log")"
if env_project="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$WORK/.env" 2>/dev/null || true)" && [ -n "$env_project" ]; then
  PROJECT="$env_project"
fi
PORT="$(run_names_free_port)" || fail "no free port for the home"
PRIVATE=fixture.test
cp "$PROOF/directory/authority.pem" "$WORK/roots.pem"
env_set CYFR_PORT "$PORT"
env_set CYFR_LINK ""
env_set CYFR_DIRECTORY_URL "$DIRECTORY"
env_set CYFR_CERTIFICATE_ROOTS roots.pem
env_set CYFR_PRIVATE_EGRESS_TARGETS "$PRIVATE"
start "$OLD_CYFR" up-old up
token="$(setup_token "$PROOF/logs/up-old.log")" || fail "$token"
printf '%s\n' "$token" >>"$SECRETS"
rm "$PROOF/logs/up-old.log"
stack_runs "$PROOF/old-compose.yml"
answers || fail "nothing answers at http://localhost:$PORT"
ok "cyfr up starts $(states | cut -d= -f1 | paste -sd ' '), tells one setup link, and the home answers on this machine"

who="$(person sets-up "$PORT" <<<"$token")" || exit 1
cat "$PERSON/cookie" >>"$SECRETS"
echo >>"$SECRETS"
WHO="$(jget "$who" person)"
mark="update-proof-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
person makes "$PORT" "$mark"
kept="$(person program "$PORT" "$mark")" || exit 1
uid="$(jget "$kept" uid)" folder="$(jget "$kept" home)"
[[ $uid =~ ^[0-9]+$ ]] && [ "$uid" -ne 0 ] || fail "the program runs under no user of its own: $kept"
why="$(kept_home "$kept" "$folder" "$mark" "$uid")" || fail "before the update, $why"
had="$(person reads "$PORT")" || exit 1
ok "the person $WHO set it up and has a note, a file, a thread, a memory of it, one of their crew, a credential, a run, a reagent of their own and a program with $mark in its folder"

step "cyfr update to $NEW_VERSION, as that person"
KEYS="$(keyring)"
[[ "$KEYS" =~ ^[0-9a-f]{64}$ ]] || fail "the home has no keyring"
[ "$(in_data "$STANDS")" = "$STOOD" ] || fail "the home's folders are not their programs' alone before the update: $(in_data "$STANDS")"
cp -p "$WORK/.env" "$PROOF/env-before"
cp -p "$WORK/docker-compose.yml" "$PROOF/compose-before"
BEFORE_SERVICES="$(states | cut -d= -f1)" BEFORE_NETWORKS="$(project_has network)"
echo "$NEW_VERSION" >"$RELEASES/latest"
began=$SECONDS
start "$NEW_CYFR" update update --continue-as "$NEW_VERSION" --yes
without_secrets "$SECRETS" <"$PROOF/logs/update.log"
ok "cyfr update ended with 0, in $((SECONDS - began))s"
follow_report
update_readings
[ "$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$WORK/.env" | tail -n 1)" = "$PROJECT" ] ||
  fail "after update, .env does not record COMPOSE_PROJECT_NAME=$PROJECT"

has="$(person reads "$PORT")" || exit 1
why="$(as_before "$had" "$has")" || fail "after the update $why"
ok "the person is signed in by the cookie from before the update, and has each thing whole as it was"
person runs "$PORT" "$mark"
person follows "$PORT"
person builds "$PORT" 1.0.1
kept="$(person program "$PORT")" || exit 1
why="$(kept_home "$kept" "$folder" "$mark" "$uid")" || fail "after the update, $why"
ok "a run begun now does what they allowed for good before it, unasked, the scroll that ships is in use, their reagent is built again, and the program finds its file in $folder, both the user $uid's as before"

snapshots="$(find "$WORK/backups" -mindepth 1 -maxdepth 1 -type d)"
[ "$(grep -c . <<<"$snapshots")" = 1 ] || fail "the update left $(grep -c . <<<"$snapshots") snapshots, not one"
why="$(snapshot_whole "$snapshots" "$old_says" "$KEYS" "$PROOF/env-before" "$PROOF/compose-before" "$PROOF/directory/authority.pem" "$WHO" "$PROOF/snapshot-database")" || fail "$why"
ok "the update's snapshot is whole, nobody else's to read, with the keys, the certificates and the settings the home had"
step "what a person had on ${OLD_REF:0:12} is there after cyfr update to this tree"
