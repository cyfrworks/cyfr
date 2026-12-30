# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# Homes under one `cyfr-hostd`, as a hosting machine runs them, sourced after
# tests/release-boot/release.sh by the proofs of
# many homes: enterprise.sh and enterprise-image.sh beside release.sh, and this
# folder's run.sh. A run has one daemon.
#
# The daemon is a hosting machine's own, and each home it opens is `cyfrd` and
# `cyfr-teller` as that machine's image has them. It runs as root in a container
# with a cgroup of its own to share out, and gives every home two users. The
# container is on this machine's network: the daemon listens at a port of
# 127.0.0.1, as one behind a proxy does, and its homes ask the account
# directory's stand-in, plain HTTP on this machine's loopback. What the homes
# keep is on a volume that goes with the container. A home's program asks for
# what the engine's own seccomp profile denies (pidfd_getfd) and the daemon
# starts it in a cgroup (clone3), so that the container has none.
#
# A home here is a cell to the release's fixture (release.sh `server_fixture`):
# its folder has the `.env` that says where it is reached, the setup link its
# operator was given and who signed in. Nothing of the home itself is in it.
#
#   hosted_build            the image the daemon runs from, or its programs
#   hosted_start FLAG...    starts the directory and the daemon, FLAG... beside
#                           what `serve` needs
#   hosted WORD...          the operator's command `cyfr-hostd WORD...`
#   hosted_traces CELL      whatever the daemon's machine has by the id of the
#                           cell's home, a line each: folders, groups, processes
#   hosted_untraced TRACES  which of the three those lines have none of
#   hosted_home CELL HOST   has the operator make https://HOST, as the cell CELL
#   hosted_stop             has the operator end the daemon, and fails unless
#                           it ends well
#   hosted_clear            leaves nothing of the daemon or the directory, and
#                           fails if something of the daemon is left
#
# HOSTED_IMAGE names an image of a hosting machine (enterprise.Dockerfile), a
# release's own or one that scripts/release/hosting-image.sh made: it runs by its
# own entrypoint, and nothing is built. Without it one is made on the home's image
# that RELEASE_BOOT_IMAGE names, and removed after. Without either the programs
# are built from this tree, and run in a container that has nothing else.

HOSTED_IMAGE="${HOSTED_IMAGE:-}"
# The image this run made, and has to remove.
HOSTED_MADE=""
HOSTED_PROGRAM="$WORK/cyfr-hostd"
HOSTED_NAME="${PROOF_RUN_PREFIX:-}cyfr-hosted-$$"
# The daemon's own folder: its log, and the directory every home of it asks.
HOSTED="$WORK/hosted"
# Where the daemon keeps everything (operator.DefaultRoot).
HOSTED_ROOT=/var/lib/cyfr-hostd
HOSTED_PORT=""
HOSTED_LOG=""
# The one Strict-Transport-Security there is.
HOSTED_KEEPS_TO_TLS="$(field "$(cat "$ROOT/contracts/vectors/transport_security.json")" value)"
# What a container of the daemon's program is started with, last of all.
HOSTED_RUNS=()

# What a program with nothing else runs in, and what looks about beside an
# image that has no shell: asked for where it is run, since an image that was
# given needs none.
hosted_busybox() {
  docker image inspect "$RUNS_IN" >/dev/null 2>&1 ||
    "$ROOT/scripts/ci/retry.sh" docker pull --quiet "$RUNS_IN" >/dev/null || fail "could not pull $RUNS_IN"
}

hosted_build() {
  if [ -n "$HOSTED_IMAGE" ]; then
    docker image inspect "$HOSTED_IMAGE" >/dev/null 2>&1 || fail "no local image $HOSTED_IMAGE"
    return
  fi
  if [ -n "${RELEASE_BOOT_IMAGE:-}" ]; then
    step "the hosting machine's image, made on $RELEASE_BOOT_IMAGE as a release makes it"
    docker image inspect "$RELEASE_BOOT_IMAGE" >/dev/null 2>&1 || fail "no local image $RELEASE_BOOT_IMAGE"
    HOSTED_MADE="$HOSTED_NAME:made" HOSTED_IMAGE="$HOSTED_NAME:made"
    "$ROOT/scripts/release/hosting-image.sh" "$RELEASE_BOOT_IMAGE" "$HOSTED_IMAGE" || fail "there is no hosting machine's image to run"
    return
  fi
  hosted_busybox
  release_build
  step "building cyfr-hostd, as enterprise.Dockerfile builds it"
  (cd "$ROOT/enterprise" && CGO_ENABLED=0 go build -mod=readonly -trimpath -ldflags '-s -w' -o "$HOSTED_PROGRAM" ./cmd/cyfr-hostd) ||
    fail "cyfr-hostd did not build"
}

# A folder that release.sh's directory, accounts and redaction take for a
# cell's: it names the daemon's directory.
hosted_env() {
  mkdir -p "$1"
  (umask 077 && : >"$1/.env")
  cell_set "$1" CYFR_DIRECTORY_URL "$HOSTED_DIRECTORY"
  cell_set "$1" CYFR_STAND_IN_URL "$HOSTED_DIRECTORY"
}

hosted_start() {
  local directory_port closes
  cell_pick_port HOSTED_PORT || fail "could not pick cyfr-hostd's port"
  cell_pick_port directory_port || fail "could not pick the directory's port"
  HOSTED_DIRECTORY="http://$CELL_DIRECTORY_ADDRESS:$directory_port"
  hosted_env "$HOSTED"
  mkdir -p "$HOSTED/directory"
  printf '%s\n' "$HOSTED_DIRECTORY" >"$HOSTED/directory/url"
  cell_directory_start "$HOSTED"
  if [ -n "$HOSTED_IMAGE" ]; then
    # By its own entrypoint, which is the daemon.
    HOSTED_RUNS=("$HOSTED_IMAGE")
  else
    HOSTED_RUNS=(--volume "$HOSTED_PROGRAM:/usr/local/bin/cyfr-hostd:ro" --volume "$REL/bin/cyfrd:/usr/local/bin/cyfrd:ro"
      --volume "$REL/bin/cyfr-teller:/usr/local/bin/cyfr-teller:ro" --volume "$REL/share/cyfr:/usr/share/cyfr:ro"
      "$RUNS_IN" /usr/local/bin/cyfr-hostd)
  fi
  docker run --detach --init --name "$HOSTED_NAME" --network host --read-only --volume "$HOSTED_ROOT" \
    --cgroupns private --memory 4g --memory-swap 4g --pids-limit 4096 --log-opt max-size=20m \
    --security-opt writable-cgroups=true --security-opt seccomp=unconfined --cap-add SYS_PTRACE \
    ${HEAVY_CHECK_CPUS:+--cpuset-cpus "$HEAVY_CHECK_CPUS"} "${HOSTED_RUNS[@]}" \
    serve --listen "127.0.0.1:$HOSTED_PORT" --directory "$HOSTED_DIRECTORY" \
    --prism /usr/share/cyfr/prism --seed /usr/share/cyfr/seed "$@" >/dev/null || fail "cyfr-hostd did not start"
  closes=$((SECONDS + READY_TIMEOUT))
  : >"$HOSTED/boot.log"
  docker logs --follow "$HOSTED_NAME" >>"$HOSTED/boot.log" 2>&1 &
  HOSTED_LOG=$!
  until grep -qF '"msg":"serving"' "$HOSTED/boot.log"; do
    [ "$(docker inspect --format '{{.State.Running}}' "$HOSTED_NAME" 2>/dev/null)" = true ] && [ "$SECONDS" -lt "$closes" ] ||
      fail "cyfr-hostd does not serve"
    sleep 0.1
  done
}

hosted() { docker exec "$HOSTED_NAME" /usr/local/bin/cyfr-hostd "$@"; }

# By root in a container of its own that sees the daemon's processes, and by
# /proc/1/root the files and the groups they have. What goes while it is looked
# for is no failure, and what cannot be looked through is one.
hosted_traces() {
  hosted_busybox
  docker run --rm --interactive --name "$HOSTED_NAME-beside" --network none --memory 256m --pid "container:$HOSTED_NAME" \
    --cap-add SYS_PTRACE "$RUNS_IN" sh -c 'read -r id
    for at in "$@"; do
      [ -d "/proc/1/root$at" ] || { echo "there is no $at to look through" >&2; exit 1; }
      find "/proc/1/root$at" -name "*$id*" 2>/tmp/said || ! grep -v ": No such file or directory\$" /tmp/said >&2 || exit 1
    done
    grep -l "$id" /proc/[0-9]*/cgroup 2>/dev/null || true' sh "$HOSTED_ROOT" /sys/fs/cgroup <"$1/id"
}
hosted_untraced() {
  grep -q "^/proc/1/root$HOSTED_ROOT/homes/" <<<"$1" || echo folder
  grep -q '^/proc/1/root/sys/fs/cgroup/' <<<"$1" || echo group
  grep -qE '^/proc/[0-9]+/cgroup$' <<<"$1" || echo process
}

# What the operator is told is two lines, the home's id and its setup link,
# which is a credential: it is kept in the cell alone, until its use.
hosted_home() {
  local cell="$1" host="$2" told
  told="$(hosted home create --address "https://$host")" || fail "the operator could not make https://$host"
  [[ "$told" =~ ^CYFR_HOME_ID=([a-z2-7]{16})$'\n'CYFR_SETUP_LINK=("https://$host/setup#"([0-9a-f]{64}))$ ]] ||
    fail "the operator who made https://$host was not told its id and one setup link"
  LOG_SECRETS+=("${BASH_REMATCH[3]}")
  hosted_env "$cell"
  cell_set "$cell" CYFR_HOST "$host"
  cell_set "$cell" CYFR_PROXY_PORT "$HOSTED_PORT"
  (umask 077 && printf '%s\n' "${BASH_REMATCH[2]}" >"$cell/setup")
  printf '%s\n' "${BASH_REMATCH[1]}" >"$cell/id"
}

# Cell `$1`'s home as `home list` has it, one JSON object, or nothing for one
# that is not there.
hosted_listed() {
  hosted home list --json | python3 -I -c '
import json, sys
for home in json.load(sys.stdin):
    if home["id"] == sys.argv[1]: print(json.dumps(home))' "$(cat "$1/id")"
}

# Fails unless cell `$1`'s home is `$2`, open or closed, within `${3:-0}` seconds.
# Asking for it wakes no home.
hosted_is() {
  local closes=$((SECONDS + ${3:-0})) state
  until state="$(field "$(hosted_listed "$1")" state)" && [ "$state" = "$2" ]; do
    [ "$SECONDS" -lt "$closes" ] || fail "the home of ${1##*/} is ${state:-not listed}, not $2"
    sleep 0.2
  done
}

# The status that the daemon's own port answers for `$2` at the name `$1`, with
# curl's `$3...` beside it. The answer's head is kept until the next.
hosted_status() {
  local host="$1" path="$2"
  shift 2
  curl -sS -m 30 -o "$WORK/answer" --dump-header "$WORK/answer.head" -w '%{http_code}' --header "Host: $host" "$@" "http://127.0.0.1:$HOSTED_PORT$path"
}

# What the last answer has as Strict-Transport-Security, each value on a line.
hosted_keeps_to_tls() { tr -d '\r' <"$WORK/answer.head" | sed -n 's/^strict-transport-security: *//Ip'; }

# The status of a call of a person's at cell `$1`'s home by the session cookie
# `$2`, whoever's it is, as their own page there makes it. The cookie is on no
# command line.
hosted_call() {
  local host
  host="$(cell_value "$1" CYFR_HOST)"
  printf 'header = "Cookie: __Host-cyfr_session=%s"\n' "$2" |
    hosted_status "$host" /api/v2/call/athanor.get --config - --header "Origin: https://$host" \
      --header 'Content-Type: application/json' --header "Idempotency-Key: hosted-$RANDOM$RANDOM$RANDOM" --data '{}'
}

# The command answers once the daemon has ended, and with it whatever is in its
# container: it is run in one of its own, which has the daemon's socket.
hosted_stop() {
  local exit
  docker run --rm --name "$HOSTED_NAME-stop" --network none --memory 256m --volumes-from "$HOSTED_NAME" "${HOSTED_RUNS[@]}" node stop || fail "the operator could not end cyfr-hostd"
  exit="$(docker wait "$HOSTED_NAME")"
  [ "$exit" = 0 ] || fail "cyfr-hostd ended with $exit, not 0"
  wait "$HOSTED_LOG" 2>/dev/null || true
  HOSTED_LOG=""
}

# The last of what the daemon wrote, for a run that failed, without the
# requests that a home answered.
hosted_said() {
  [ -f "$HOSTED/boot.log" ] || return 0
  echo "----- the last lines of cyfr-hostd's log -----" >&2
  grep -v '"status":"[1-4]xx"' "$HOSTED/boot.log" | tail -n 60 | redact_log "$HOSTED" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
}

# Docker removes a container whose volume it could not remove, and does not say
# so: the volume is looked for.
hosted_clear() {
  local containers volumes="" left cleared=0
  containers="$(docker ps --all --quiet --filter "name=^$HOSTED_NAME(-stop|-beside)?\$")" || cleared=1
  if [ -n "$containers" ]; then
    # shellcheck disable=SC2086
    volumes="$(docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{println .Name}}{{end}}{{end}}' $containers | sed '/^$/d')" || cleared=1
    # shellcheck disable=SC2086
    docker rm --force --volumes $containers >/dev/null || cleared=1
  fi
  [ "$cleared" -eq 0 ] || echo "::error::cyfr-hostd's container $HOSTED_NAME could not be removed" >&2
  if [ -n "$volumes" ]; then
    if ! left="$(docker volume ls --quiet)"; then
      echo "::error::whether cyfr-hostd's volume is removed could not be read" >&2
      cleared=1
    elif left="$(grep -Fx -- "$volumes" <<<"$left")"; then
      echo "::error::cyfr-hostd's volume is left: $(paste -sd ' ' - <<<"$left")" >&2
      cleared=1
    fi
  fi
  if [ -n "$HOSTED_MADE" ] && docker image inspect "$HOSTED_MADE" >/dev/null 2>&1 && ! docker image rm "$HOSTED_MADE" >/dev/null; then
    echo "::error::the hosting machine's image this run made, $HOSTED_MADE, could not be removed" >&2
    cleared=1
  fi
  if [ -n "$HOSTED_LOG" ]; then
    # The log of a container that is left does not end by itself.
    [ "$cleared" -eq 0 ] || kill "$HOSTED_LOG" 2>/dev/null || true
    wait "$HOSTED_LOG" 2>/dev/null || true
  fi
  cell_directory_stop "$HOSTED"
  return "$cleared"
}
