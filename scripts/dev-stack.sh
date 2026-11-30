#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The source development stack (CONTRIBUTING.md, "Running from source"):
# CYFR run from this checkout with `mix phx.server`, beside the Locus of
# docker-compose.yml and its guard, run from this tree's Locus image
# (docker-compose.dev.yml), and a local cyfr.run as its registry and
# account service.
#
#   scripts/dev-stack.sh          provision .env on its first run, start the
#                                 local cyfr.run when it is not running,
#                                 build the image when this tree's is not on
#                                 the host, start the containers, then run
#                                 CYFR in the foreground until it stops or
#                                 is stopped, removing this worktree's
#                                 containers on every exit
#   scripts/dev-stack.sh check    run a reagent through the running server
#                                 as a signed-in person and assert its answer
#   scripts/dev-stack.sh down     stop the server a killed run left, and
#                                 remove this worktree's containers and
#                                 networks
#   scripts/dev-stack.sh slot K   print slot K's values, one NAME=value a line
#                                 (tests/dev-stack/compose-test.sh reads them)
#
# Each worktree runs a loop of its own. Its compose project, and the
# prefix of its containers' names, is cyfr-dev-<seed>, the worktree's seed
# (scripts/lib/run-names.sh), whatever the caller's COMPOSE_* say. Its
# ports and subnets are its slot's: slot K, from 0 to 19, puts Prism on
# 4000 + 10K and its proxy on 4001 + 10K, the runtime on 127.0.0.1:4700 +
# 10K, the host API on 4701 + 10K at the locus network's gateway, and the
# locus network on 172.16.(100 + K).0/24. A loop takes the slot
# data/dev-stack.slot remembers while it is free, else the first free one
# from 0, so a lone loop keeps port 4000, and it remembers the slot it
# takes. CYFR is at its private address on the slot's port, the name the
# tunnel key in .env gives it (`mix cyfr.locus.dev_stack` mints the key
# once, as `cyfr init` does), so a worktree keeps its name whatever slot it
# takes. A slot is free when no other loop holds its claim (a lock under
# XDG_RUNTIME_DIR, else TMPDIR, held for the loop's life), nothing listens
# on its ports and no Docker network overlaps its subnet; when none is, the
# loop refuses naming each slot's holder.
#
# The local cyfr.run is one per machine, shared by every worktree's loop:
# cyfr.run's own local stack (Caddy, the cyfrrun server, Zot and its
# PostgreSQL), its docker-compose.prod.yml and docker-compose.local.yml
# merged as that checkout's docker-compose.yml merges them, under the
# compose project cyfr-run-dev. It is built and run from the committed
# HEAD of the cyfr.run checkout DEV_STACK_CYFR_RUN names (default:
# cyfr.run beside this checkout), its tracked files exported into
# cyfr-run/<commit> under the machine's dev-stack directory,
# $XDG_STATE_HOME/cyfr-dev-stack (default ~/.local/state/cyfr-dev-stack,
# mode 0700), which is compose's project directory: nothing Docker makes
# lands in the checkout, and no untracked file of it, its .env among
# them, reaches an image. An uncommitted change there is not in the stack;
# a new commit rebuilds it at the next start. The server's image is built
# once for a commit, its id recorded in cyfr-run.image, and again only when
# that image is gone: every build is a new image, which compose would
# recreate the server for under every other worktree's loop. It serves https://cyfr.test
# and registry.cyfr.test on 127.0.0.1:443, and the server's registry, OCI
# registry and account service are those three whatever .env says (`mix
# cyfr.locus.dev_stack`). Every name its files interpolate comes from its
# env file alone, never the caller's environment: the env file, with the
# ADMIN_TOKEN that gates its first administrator, minted once, and the
# copy of its certificate authority live in the machine's dev-stack
# directory too. A loop starts it,
# under a machine-wide lock beside the claims, when it is not running,
# and leaves it running on every exit; `down` never stops it. The machine
# makes the two names resolve to 127.0.0.1 and trusts the authority once;
# the settings task refuses until it has, naming the command.
#
# Every genesis a dev database's people sign names the local cyfr.run's
# account service, so a database is bound to the local cyfr.run whose
# accounts it holds, whatever slot it runs at: data/dev-stack/cyfr-run.id
# records that cyfr.run's id, a random value the loop writes once into its
# PostgreSQL volume, which goes with the volume. A new database (the task
# says which) records the running one's; a database that is not new
# refuses when the record names another, or none, since its people's
# accounts are not here, and names the ways out.
#
# One run of a worktree's loop holds the project's lock (beside the
# claims) for its whole life, before anything of its checkout is written
# or built, and records its checkout and its server's process group there:
# a start or `down` in the same worktree refuses while it runs, and
# `down`, or the next start, finds a server whose run was killed. Either
# removes what a killed run of this worktree left, by its project's name,
# and never another worktree's. DEV_STACK_GRACE (seconds, default 30) is
# how long a server is given to stop before its process group is killed.
#
# The image is scripts/image.sh's for this tree (`--undated`, with this
# run's pid as its use, so scripts/janitor.sh keeps it while the loop
# runs): shared by every worktree at the same inputs, built only when the
# host does not hold it.
#
# Every setting comes from `mix cyfr.locus.dev_stack`, which derives
# CYFR's from docker-compose.dev.yml as compose resolves it with the
# slot's values, and reads .env and the environment as a mix boot does;
# this script reads neither file itself. The task's one edit of .env adds
# what a mix boot needs and nothing sets, after making the file mode 0600.
# The services' keys reach compose, and CYFR's settings the server, in
# their environments alone; nothing here prints a key or the check's
# bearer token. The one secret it prints is the setup link, on the run
# that writes CYFR_SETUP_TOKEN, as `cyfr init` prints it to the operator.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=lib/run-names.sh
. "$ROOT/scripts/lib/run-names.sh"

# Compose reads no setting of the caller's: the project, the files and the
# profiles are this script's.
for name in $(compgen -e); do
  case "$name" in COMPOSE_*) unset "$name" ;; esac
done

GRACE="${DEV_STACK_GRACE:-30}"
case "$GRACE" in '' | *[!0-9]*) echo "dev-stack: DEV_STACK_GRACE is $GRACE, not a number of seconds." >&2; exit 1 ;; esac

SLOTS=20
REMEMBERED=data/dev-stack.slot
# The local cyfr.run: its apex, its compose project, its checkout and the
# machine's dev-stack directory.
DOMAIN=cyfr.test
STACK=cyfr-run-dev
CYFR_RUN="${DEV_STACK_CYFR_RUN:-$(dirname "$ROOT")/cyfr.run}"
MACHINE="${XDG_STATE_HOME:-$HOME/.local/state}/cyfr-dev-stack"
STACK_ENV="$MACHINE/cyfr-run.env"
STACK_ROOT="$MACHINE/cyfr-run-root.crt"
# The commit the server's image was last built from, and that image's id.
STACK_IMAGE="$MACHINE/cyfr-run.image"
BOUND=data/dev-stack/cyfr-run.id
STACK_DIR=""
# The marker the loop writes last into an export it finished, and the
# export it is making, which every exit removes.
EXPORTED=.cyfr-dev-stack-export
PARTIAL=""
STACK_ID=""
STACK_NAMES=""
LOCK=""
LOCK_FD=""
CLAIM_FD=""
PRIVATE=""
PROJECT=""
IMAGE=""
SLOT_ENV=()
SERVER=""
SERVER_ENDED=""
STARTED=""

die() {
  echo "dev-stack: $*" >&2
  exit 1
}

# apparmor: every Locus container runs under this checkout's AppArmor
# profile, by the name its file name holds, which carries its content
# (cyfr's package apparmor) and which compose is given
# (CYFR_LOCUS_APPARMOR); Docker refuses to apply a profile the host has not
# loaded. Where AppArmor is on and the kernel's list of loaded policy does
# not hold that name, the loop refuses before anything starts, naming the
# one command that loads it.
APPARMOR_DIR="$ROOT/apps/codex/internal/apparmor"
APPARMOR_NAME="$(cat "$APPARMOR_DIR/name" 2>/dev/null)"
apparmor() {
  local policies=/sys/kernel/security/apparmor/policy/profiles
  [ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" = Y ] && [ -d "$policies" ] || return 0
  grep -qsx -- "$APPARMOR_NAME" "$policies"/*/name ||
    die "Locus runs under the AppArmor profile $APPARMOR_NAME, which this machine has not loaded, so nothing was started. Run \`sed 's/cyfr-locus-000000000000/$APPARMOR_NAME/g' $APPARMOR_DIR/cyfr-locus | sudo sh -c 'cat > /etc/apparmor.d/$APPARMOR_NAME && apparmor_parser -r -W /etc/apparmor.d/$APPARMOR_NAME'\`, then run scripts/dev-stack.sh again."
}

# slot_env K: slot K's values, as compose reads them.
slot_env() {
  local k="$1"
  printf '%s\n' "DEV_STACK_SLOT=$k" \
    "DEV_STACK_PRISM_PORT=$((4000 + 10 * k))" "DEV_STACK_PROXY_PORT=$((4001 + 10 * k))" \
    "DEV_STACK_RUNTIME_PORT=$((4700 + 10 * k))" "DEV_STACK_HOST_API_PORT=$((4701 + 10 * k))" \
    "DEV_STACK_LOCUS_NET=172.16.$((100 + k))"
}
# slot_value NAME: the slot in use's NAME.
slot_value() { printf '%s\n' "${SLOT_ENV[@]}" | sed -n "s/^$1=//p"; }
slot_ok() { case "${1:-}" in [0-9] | 1[0-9]) return 0 ;; *) return 1 ;; esac; }
use_slot() {
  mapfile -t SLOT_ENV < <(slot_env "$1")
}
# The slot this worktree remembers, else 0.
remembered() {
  local k=""
  [ ! -f "$REMEMBERED" ] || k="$(cat "$REMEMBERED")"
  if slot_ok "$k"; then echo "$k"; else echo 0; fi
}

# The stack, with nothing interpolated from .env: what Locus needs from it
# arrives from the task in the environment, and the project, the image and
# the slot's values from this script alone.
compose() {
  env "${SLOT_ENV[@]}" DEV_STACK_PROJECT="$PROJECT" DEV_STACK_IMAGE="$IMAGE" CYFR_LOCUS_APPARMOR="$APPARMOR_NAME" \
    docker compose --env-file /dev/null -p "$PROJECT" \
    -f docker-compose.yml -f docker-compose.dev.yml "$@"
}

# The loop's files under XDG_RUNTIME_DIR, else TMPDIR: the project's lock
# and the slots' claims.
runtime_dir() { printf '%s' "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}"; }
# lock_file PROJECT: the one lock of the project on this host.
lock_file() { printf '%s/%s.dev-stack.lock' "$(runtime_dir)" "$1"; }
claim_file() { printf '%s/cyfr-dev-slot.%s.lock' "$(runtime_dir)" "$1"; }

# lock: the project's lock for the rest of this process, or a refusal
# naming the run that holds it; the server never inherits it.
lock() {
  command -v flock >/dev/null || die "flock is not on PATH (util-linux; brew install flock)."
  LOCK="$(lock_file "$PROJECT")"
  exec {LOCK_FD}>>"$LOCK"
  if ! flock -n "$LOCK_FD"; then
    local holder checkout
    holder="$(sed -n 's/^pid //p' "$LOCK" 2>/dev/null | head -n 1)"
    checkout="$(sed -n 's/^checkout //p' "$LOCK" 2>/dev/null | head -n 1)"
    LOCK_FD=""
    die "another run of this worktree's dev stack (pid ${holder:-unknown}, checkout ${checkout:-unknown}) holds $LOCK; stop it, or wait for it to end."
  fi
  # This run's pid and checkout, beside the server a killed run recorded,
  # which `down` and a start still read; the file stays the one the lock
  # is on.
  local recorded
  recorded="$(sed -n '/^server /p' "$LOCK")"
  printf 'pid %s\ncheckout %s\n%s' "$$" "$ROOT" "${recorded:+$recorded$'\n'}" >"$LOCK"
}

# record: this run's lock record, its server with its start time, so a
# run killed outright leaves what `down` stops.
record() {
  {
    printf 'pid %s\ncheckout %s\n' "$$" "$ROOT"
    [ -z "$SERVER" ] || [ -n "$SERVER_ENDED" ] || printf 'server %s %s\n' "$SERVER" "$(started "$SERVER")"
  } >"$LOCK"
}

# The subnets of every Docker network on the host but this project's, one
# `NAME SUBNET` a line.
networks() {
  local ids
  ids="$(docker network ls -q)" || die "docker could not list the host's networks."
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086
  docker network inspect --format '{{.Name}}{{range .IPAM.Config}} {{.Subnet}}{{end}}' $ids |
    awk -v own="${PROJECT}_" 'index($1, own) != 1 { for (i = 2; i <= NF; i++) print $1, $i }'
}

# overlaps NETWORKS K: the first of NETWORKS (`NAME SUBNET` lines) that
# overlaps one of slot K's subnets, as `the network NAME (SUBNET)`;
# nothing when none does.
overlaps() {
  printf '%s\n' "$1" | python3 -I -c '
import ipaddress, sys
k = int(sys.argv[1])
mine = [ipaddress.ip_network("172.16.%d.0/24" % (100 + k))]
for line in sys.stdin:
    name, _, subnet = line.strip().partition(" ")
    try:
        other = ipaddress.ip_network(subnet, strict=False)
    except ValueError:
        continue
    if any(n.version == other.version and n.overlaps(other) for n in mine):
        print("the network %s (%s)" % (name, other))
        break' "$2"
}

# started PID: when PID started, as ps prints it; nothing when it has
# exited.
started() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//'; }

# holder FILE: the loop a held claim names, `the loop of CHECKOUT (pid
# PID)`, when the record's pid is a live process that started when the
# record says, so a pid reused since names no one. Its owner writes the
# record as soon as it takes the claim, which leaves a moment when the
# record is empty or a previous owner's, and empties it before it lets the
# claim go; so a record that is empty or does not verify is read again
# for up to a second, and then the holder is `a loop whose record cannot
# be verified`. The claim's lock, not its record, decides that the slot
# is taken.
holder() {
  local pid when checkout n=0
  while :; do
    pid="$(sed -n 's/^pid //p' "$1" 2>/dev/null | head -n 1)"
    when="$(sed -n 's/^started //p' "$1" 2>/dev/null | head -n 1)"
    checkout="$(sed -n 's/^checkout //p' "$1" 2>/dev/null | head -n 1)"
    if [ -n "$checkout" ] && [ -n "$pid" ] && [ -n "$when" ] && [ "$(started "$pid")" = "$when" ]; then
      printf 'the loop of %s (pid %s)' "$checkout" "$pid"
      return 0
    fi
    [ "$n" -lt 10 ] || break
    sleep 0.1
    n=$((n + 1))
  done
  printf 'a loop whose record cannot be verified (%s)' "$1"
}

# claim K NETWORKS: slot K's claim, kept in CLAIM_FD, when the slot is
# free; else nothing held and WHY saying what holds the slot. The claim's
# record names this run, with its start time, as soon as the claim is
# held, before the slot is looked at.
WHY=""
CLAIM_FILE=""
claim() {
  local k="$1" fd file port who
  file="$(claim_file "$k")"
  exec {fd}>>"$file"
  if ! flock -n "$fd"; then
    exec {fd}>&-
    WHY="$(holder "$file")"
    return 1
  fi
  printf 'pid %s\nstarted %s\ncheckout %s\n' "$$" "$(started "$$")" "$ROOT" >"$file"
  for listener in 127.0.0.1:$((4000 + 10 * k)) 127.0.0.1:$((4001 + 10 * k)) 127.0.0.1:$((4700 + 10 * k)) \
    127.0.0.1:$((4701 + 10 * k)); do
    if who="$(held "${listener%:*}" "${listener##*:}")"; then
      : >"$file"
      exec {fd}>&-
      WHY="$listener, held by $who"
      return 1
    fi
  done
  who="$(overlaps "$2" "$k")"
  if [ -n "$who" ]; then
    : >"$file"
    exec {fd}>&-
    WHY="$who"
    return 1
  fi
  CLAIM_FD="$fd" CLAIM_FILE="$file"
}

# take_slot: the slot this worktree remembers while it is free, else the
# first free one, remembered for the next run; or a refusal naming every
# slot's holder.
take_slot() {
  local first k nets taken=()
  first="$(remembered)"
  nets="$(networks)"
  for k in "$first" $(seq 0 $((SLOTS - 1))); do
    [ "$k" != "$first" ] || [ "${#taken[@]}" = 0 ] || continue
    if claim "$k" "$nets"; then
      use_slot "$k"
      mkdir -p "$(dirname "$REMEMBERED")" && printf '%s\n' "$k" >"$REMEMBERED"
      [ "$k" = "$first" ] ||
        echo "dev-stack: slot $first is taken (${taken[0]#"slot $first: "}), so this worktree's loop takes slot $k."
      return 0
    fi
    taken+=("slot $k: $WHY")
  done
  die "every slot is taken: $(printf '%s; ' "${taken[@]}" | sed 's/; $//')."
}

# orphan: the process group of the server a killed run recorded, when its
# leader is still the process the run started; nothing otherwise.
orphan() {
  local pgid started
  read -r pgid started < <(sed -n "s/^server //p" "$LOCK" 2>/dev/null) || return 0
  [ -n "${pgid:-}" ] && [ -n "${started:-}" ] || return 0
  [ "$(started "$pgid")" = "$started" ] && echo "$pgid"
  return 0
}

# gone GROUP: no process is left in GROUP, waited for up to 5 s.
gone() {
  local n=0
  while kill -0 -- "-$1" 2>/dev/null; do
    [ "$n" -lt 50 ] || return 1
    sleep 0.1
    n=$((n + 1))
  done
}

# stop GROUP: the server's process group, its leader given the grace to
# stop before the whole group is killed.
stop() {
  kill -TERM "$1" 2>/dev/null || true
  for _ in $(seq 1 $((GRACE * 10))); do
    kill -0 "$1" 2>/dev/null || break
    sleep 0.1
  done
  kill -KILL -- "-$1" 2>/dev/null || true
}

# Ends every run, a signal's included: the server first, then every
# container and network of this worktree's stack; the local cyfr.run,
# which other worktrees' loops share, keeps running. A second signal does
# not cut it short.
finish() {
  local status=$?
  trap '' INT TERM HUP
  # The server's whole process group, whether the server still runs or
  # has ended: what it started outlives it otherwise. An ended server's
  # pid is no longer its own, so only its group is signalled.
  if [ -n "$SERVER_ENDED" ]; then
    kill -KILL -- "-$SERVER" 2>/dev/null || true
  elif [ -n "$SERVER" ]; then
    stop "$SERVER"
    wait "$SERVER" 2>/dev/null || true
  fi
  if [ -n "$STARTED" ]; then
    echo "dev-stack: removing the containers." >&2
    compose down --remove-orphans >/dev/null 2>&1 ||
      echo "dev-stack: the containers could not be removed; \`scripts/dev-stack.sh down\` removes them." >&2
  fi
  # A server's record goes only once its group is gone: this run's own,
  # which it stopped above; a killed run's stays for `down`.
  if [ -n "$LOCK_FD" ]; then
    if [ -n "$SERVER" ] && gone "$SERVER"; then
      : >"$LOCK"
    else
      local left
      left="$(sed -n '/^server /p' "$LOCK")"
      printf '%s' "${left:+$left$'\n'}" >"$LOCK"
    fi
  fi
  # The claim's record emptied while the claim is still held: the exit lets
  # the claim go.
  [ -z "$CLAIM_FILE" ] || : >"$CLAIM_FILE"
  [ -z "$PRIVATE" ] || rm -rf "$PRIVATE"
  [ -z "$PARTIAL" ] || rm -rf "$PARTIAL"
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

private() {
  PRIVATE="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-dev-stack.XXXXXX")"
  chmod 700 "$PRIVATE"
}

# Compose reads the shipped cyfr service's env_file even when it starts
# none of it, so a checkout with no .env gets an empty one, mode 0600, for
# the task to write into.
env_file() {
  [ -e .env ] || (umask 077 && : >.env) || die ".env could not be created here; check the checkout's permissions."
}

# docker-compose.dev.yml resolved over docker-compose.yml, with the slot's
# values, into the private directory.
declarations() {
  env_file
  compose config --format json locus locus-guard >"$PRIVATE/stack.json" ||
    die "docker compose could not resolve docker-compose.dev.yml over docker-compose.yml."
}

# image: this tree's Locus image, built when the host does not hold it,
# with this run's pid as its use; `--tag-only` names it without a use or a
# build, for a command that starts nothing.
image() {
  IMAGE="$("$ROOT/scripts/image.sh" --undated "$@" locus)" ||
    die "scripts/image.sh gave no Locus image for this tree; its output ends above."
}

# The settings task, which Ctrl-C ends at once (`+Bd`: no break menu)
# while mix compiles the checkout.
task() { ELIXIR_ERL_OPTIONS="${ELIXIR_ERL_OPTIONS:-} +Bd" mix cyfr.locus.dev_stack "$@"; }

# The refusal in the task's output: its `** (Mix)` sentence, else its last
# lines.
refusal() {
  local said
  said="$(printf '%s\n' "$1" | sed -n 's/^\*\* (Mix) //p')"
  printf '%s' "${said:-$(printf '%s\n' "$1" | grep -v '^compose ' | tail -n 3)}"
}

# held ADDRESS PORT: who listens on ADDRESS:PORT, by any address that
# covers it; fails, printing nothing, when the port is free.
held() {
  python3 -I -c '
import socket, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind((sys.argv[1], int(sys.argv[2])))
except OSError:
    sys.exit(0)
sys.exit(1)' "$1" "$2" || return 1
  local who
  who="$(ss -Hltnp "sport = :$2" 2>/dev/null | sed -n 's/.*users:(("\([^"]*\)",pid=\([0-9]*\).*/\1 (pid \2)/p' | head -n 1)"
  [ -n "$who" ] || who="$(docker ps --filter "publish=$2" --format 'the container {{.Names}}' 2>/dev/null | head -n 1)"
  echo "${who:-a process this user cannot see}"
}

# bind_database: whether the dev database is new, from the task. A new one
# records the id of the local cyfr.run its people are made at; one that is
# not refuses when the record names another, whose accounts are not here.
bind_database() {
  local out new recorded delete
  out="$(task database 2>&1)" || die "$(refusal "$out")"
  new="$(value DEV_STACK_DATABASE_NEW "$out")"
  delete="delete the dev database and start again: rm -f data/cyfr.db* (or the file CYFR_DATABASE_PATH names; under PostgreSQL, drop the database CYFR_DATABASE_URL names)"
  case "$new" in
    1)
      mkdir -p "$(dirname "$BOUND")" && printf '%s\n' "$STACK_ID" >"$BOUND"
      ;;
    0)
      recorded="$(cat "$BOUND" 2>/dev/null || true)"
      [ -n "$recorded" ] ||
        die "This database's people were made before the loop recorded the local cyfr.run that holds their accounts ($BOUND is absent), beside the stand-in an earlier loop ran, and no local cyfr.run holds them: $delete."
      [ "$recorded" = "$STACK_ID" ] ||
        die "This database's people were made at another local cyfr.run than the running one ($BOUND records $recorded; the running one is $STACK_ID), and their accounts are there alone. If that one was reset (\`docker compose -p $STACK down -v\`), it is gone for good: $delete. If this database is the newer one and the running cyfr.run an older copy of the volume ${STACK}_postgres-data put back since, put back the copy this database was made at, or $delete."
      ;;
    *) die "mix cyfr.locus.dev_stack did not say whether the dev database is new." ;;
  esac
}

# stack_compose [--env-file FILE] ARGS: the local cyfr.run's compose, under
# its fixed project, from the export's production and local files merged
# as its docker-compose.yml merges them, with the export as its project
# directory, every name they interpolate from STACK_ENV (or FILE) alone:
# the caller's environment sets none of them.
stack_compose() {
  local unset=() name env_file="$STACK_ENV"
  if [ "$1" = --env-file ]; then env_file="$2" && shift 2; fi
  for name in $STACK_NAMES; do unset+=(-u "$name"); done
  env "${unset[@]}" docker compose --env-file "$env_file" -p "$STACK" --project-directory "$STACK_DIR" \
    -f "$STACK_DIR/docker-compose.prod.yml" -f "$STACK_DIR/docker-compose.local.yml" "$@"
}

# export_cyfr_run COMMIT: the checkout's tracked files at COMMIT, exported
# once into the machine's dev-stack directory (STACK_DIR), the directory
# compose builds and runs the local cyfr.run from: nothing Docker creates
# lands in the checkout, and none of its untracked files, its .env among
# them, reaches a build context or an image. Nothing in the export reaches
# outside it: a commit holding a symbolic link whose real path leaves the
# export is refused, naming the link. The export appears whole, with the
# loop's marker (EXPORTED) written last, or not at all; a directory at the
# commit's name without the marker is not the loop's, and is refused.
export_cyfr_run() {
  [[ "$1" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || die "$CYFR_RUN's HEAD, $1, is not a full commit id."
  STACK_DIR="$MACHINE/cyfr-run/$1"
  if [ -e "$STACK_DIR" ] || [ -L "$STACK_DIR" ]; then
    [ -d "$STACK_DIR" ] && [ ! -L "$STACK_DIR" ] && [ -f "$STACK_DIR/$EXPORTED" ] && return 0
    die "$STACK_DIR is not an export the loop made (it holds no $EXPORTED); move it away, and the next start exports the commit there."
  fi
  local leaves
  PARTIAL="$MACHINE/cyfr-run/.partial.$1.$$"
  rm -rf "$PARTIAL" && mkdir -p "$PARTIAL" &&
    git -C "$CYFR_RUN" archive --format=tar "$1" | tar -x -C "$PARTIAL" ||
    die "$CYFR_RUN's commit $1 could not be exported into $MACHINE/cyfr-run."
  leaves="$(python3 -I -c '
import os, sys
root = os.path.realpath(sys.argv[1])
for parent, dirs, files in sorted(os.walk(root)):
    for name in sorted(dirs + files):
        path = os.path.join(parent, name)
        if os.path.islink(path):
            real = os.path.realpath(path)
            if real != root and not real.startswith(root + os.sep):
                print("%s -> %s" % (os.path.relpath(path, root), os.readlink(path)))
                sys.exit(1)' "$PARTIAL")" ||
    die "$CYFR_RUN's commit $1 holds a symbolic link that leaves it, $leaves; the local cyfr.run runs the commit's own files alone."
  : >"$PARTIAL/$EXPORTED" && mv "$PARTIAL" "$STACK_DIR" ||
    die "$CYFR_RUN's commit $1 could not be exported into $MACHINE/cyfr-run."
  PARTIAL=""
}

# drop_exports COMMIT: the exports the loop made of other commits, which
# the running stack no longer reads, removed by their validated names;
# anything else under cyfr-run is left alone, and named.
drop_exports() {
  local entry name others=()
  for entry in "$MACHINE/cyfr-run"/* "$MACHINE/cyfr-run"/.[!.]*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    name="${entry##*/}"
    [ "$name" != "$1" ] || continue
    if [[ "$name" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] && [ -d "$MACHINE/cyfr-run/$name" ] &&
      [ ! -L "$MACHINE/cyfr-run/$name" ] && [ -f "$MACHINE/cyfr-run/$name/$EXPORTED" ]; then
      rm -rf "${MACHINE:?}/cyfr-run/${BASH_REMATCH[1]}"
    else
      others+=("$name")
    fi
  done
  [ "${#others[@]}" = 0 ] ||
    echo "dev-stack: left alone in $MACHINE/cyfr-run, since the loop did not make them: ${others[*]}."
}

# stack_env: the local cyfr.run's env file, mode 0600 in the machine's
# dev-stack directory: its apex, its loopback port and the ADMIN_TOKEN
# that gates its first administrator, minted once and kept, since compose
# recreates a service whose environment changed.
stack_env() {
  local token=""
  (umask 077 && mkdir -p "$MACHINE") && chmod 700 "$MACHINE" ||
    die "$MACHINE could not be made this user's alone (mode 0700)."
  [ ! -f "$STACK_ENV" ] || token="$(sed -n 's/^ADMIN_TOKEN=//p' "$STACK_ENV")"
  [[ "$token" =~ ^[0-9a-f]{64}$ ]] || token="$(openssl rand -hex 32)"
  (umask 077 && printf 'DOMAIN=%s\nCYFR_LOCAL_HTTPS_PORT=443\nADMIN_TOKEN=%s\n' "$DOMAIN" "$token" >"$STACK_ENV") ||
    die "$STACK_ENV could not be written."
}

# up_refusal OUTPUT: the refusal for a start of the local cyfr.run whose
# compose OUTPUT ends in its failure.
up_refusal() {
  case "$1" in
    *"privileged port 443"* | *"443"*"ermission denied"*)
      echo "Docker cannot publish the local cyfr.run on 127.0.0.1:443 without privileges here (rootless Docker). Allow it once on this machine: echo net.ipv4.ip_unprivileged_port_start=443 | sudo tee /etc/sysctl.d/90-cyfr-dev.conf && sudo sysctl --system"
      ;;
    *"443"*"already allocated"* | *"443"*"already in use"*)
      echo "Something else holds 127.0.0.1:443, where the local cyfr.run answers; stop it, then start again. \`ss -ltnp 'sport = :443'\` (\`lsof -nP -iTCP:443 -sTCP:LISTEN\` on macOS) names it."
      ;;
    *) echo "the local cyfr.run did not start; docker's output ends above." ;;
  esac
}

# start_cyfr_run: the local cyfr.run running, started under the machine's
# lock when it is not, from the export of the checkout's HEAD, with what it
# declares checked, its authority copied out and its id read (STACK_ID).
# Nothing stops it here: every worktree's loop shares it.
start_cyfr_run() {
  local commit fd status
  commit="$(git -C "$CYFR_RUN" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" &&
    git -C "$CYFR_RUN" cat-file -e "$commit:docker-compose.prod.yml" 2>/dev/null &&
    git -C "$CYFR_RUN" cat-file -e "$commit:docker-compose.local.yml" 2>/dev/null ||
    die "the local cyfr.run is built from a cyfr.run checkout's committed HEAD, and $CYFR_RUN holds none (no commit with docker-compose.prod.yml and docker-compose.local.yml); clone https://github.com/cyfrworks/cyfr.run.git there, or name another checkout with DEV_STACK_CYFR_RUN=<path>."
  CYFR_RUN="$(cd "$CYFR_RUN" && pwd)"
  exec {fd}>>"$(runtime_dir)/$STACK.lock"
  if ! flock -n "$fd"; then
    echo "dev-stack: another loop is starting the local cyfr.run; waiting for it."
    flock "$fd"
  fi
  stack_env
  export_cyfr_run "$commit"
  STACK_NAMES="$(stack_compose --env-file /dev/null config --variables 2>/dev/null | awk 'NR > 1 { print $1 }')" ||
    die "docker compose could not read the docker-compose.prod.yml and docker-compose.local.yml of $CYFR_RUN's commit $commit."
  stack_compose config --format json >"$PRIVATE/cyfr-run.json" 2>"$PRIVATE/cyfr-run.err" ||
    die "docker compose could not resolve the local stack of $CYFR_RUN's commit $commit: $(tail -n 1 "$PRIVATE/cyfr-run.err")"
  # What the local cyfr.run declares, as compose resolved it: Caddy on
  # 127.0.0.1:443 alone, the server's apex DOMAIN, PostgreSQL's volume, and
  # every file it binds held by the export, by its real path, since Docker
  # would make a directory for one that is missing.
  local why
  why="$(python3 -I -c '
import json, os, sys
c, domain, root = json.load(open(sys.argv[1])), sys.argv[2], sys.argv[3]
s = c.get("services", {})
ports = [(p.get("host_ip"), str(p.get("published")), p.get("target")) for p in s.get("caddy", {}).get("ports", [])]
if ports != [("127.0.0.1", "443", 443)]:
    sys.exit("its caddy service publishes %s, not 127.0.0.1:443 alone" % ports)
for name in ("caddy", "cyfrrun"):
    if s.get(name, {}).get("environment", {}).get("DOMAIN") != domain:
        sys.exit("its %s service is not for %s" % (name, domain))
for name, service in sorted(s.items()):
    for v in service.get("volumes", []):
        if v.get("type") != "bind":
            continue
        source = v.get("source", "")
        if not os.path.exists(source):
            sys.exit("its %s service binds %s, which the commit does not hold" % (name, os.path.relpath(source, root)))
        real, inside = os.path.realpath(source), os.path.realpath(root)
        if real != inside and not real.startswith(inside + os.sep):
            sys.exit("its %s service binds %s, which is outside the export" % (name, source))
if not any(v.get("type") == "volume" and v.get("source") == "postgres-data" and v.get("target") == "/var/lib/postgresql/data"
           for v in s.get("postgres", {}).get("volumes", [])):
    sys.exit("its postgres service keeps no volume postgres-data at /var/lib/postgresql/data")
print(s["cyfrrun"].get("image") or "%s-cyfrrun" % c["name"])' "$PRIVATE/cyfr-run.json" "$DOMAIN" "$STACK_DIR" 2>&1)" ||
    die "the local stack of $CYFR_RUN's commit $commit is not the one the loop runs: $why."
  # The server's image is built when this commit has none recorded, or the
  # one recorded is gone: every build of it is a new image, which compose
  # would recreate the server for, under every other worktree's loop.
  local image="$why" up=(up --detach --wait) built=""
  [ "$(cat "$STACK_IMAGE" 2>/dev/null)" = "$commit $(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null)" ] ||
    up=(up --detach --build --wait) built=1
  echo "dev-stack: starting the local cyfr.run from $CYFR_RUN's commit $commit, its committed HEAD (an uncommitted change there is not in it, and a new commit rebuilds it at the next start), unless it runs already; its first start builds it."
  set +e
  stack_compose "${up[@]}" 2>&1 | tee "$PRIVATE/cyfr-run.up" >&2
  status="${PIPESTATUS[0]}"
  set -e
  [ "$status" = 0 ] || die "$(up_refusal "$(cat "$PRIVATE/cyfr-run.up")")"
  [ -z "$built" ] || printf '%s %s\n' "$commit" "$(docker image inspect --format '{{.Id}}' "$image")" >"$STACK_IMAGE" ||
    die "$STACK_IMAGE could not be written."
  drop_exports "$commit"
  stack_compose cp caddy:/data/caddy/pki/authorities/local/root.crt "$STACK_ROOT" >/dev/null 2>&1 &&
    [ -s "$STACK_ROOT" ] || die "the local cyfr.run's certificate authority could not be copied out of its caddy service."
  # The stack's id: random, written once into its PostgreSQL volume and
  # read at every start, so it goes with the volume and no other volume
  # has it.
  STACK_ID="$(stack_compose exec -T -u postgres postgres sh -c '
f=/var/lib/postgresql/data/cyfr-dev-stack.id
[ -s "$f" ] || { umask 077 && od -An -tx1 -N16 /dev/urandom | tr -d " \n" >"$f.new" && mv "$f.new" "$f"; }
cat "$f"' 2>/dev/null)" || STACK_ID=""
  [[ "$STACK_ID" =~ ^[0-9a-f]{32}$ ]] || die "the local cyfr.run's id could not be read from, or written into, its PostgreSQL volume."
  exec {fd}>&-
  printf '%s\n' \
    "dev-stack: the local cyfr.run serves https://$DOMAIN and registry.$DOMAIN on 127.0.0.1:443 (compose project $STACK); every worktree's loop shares it, and it keeps running when this loop stops." \
    "dev-stack: its admin pages are at https://$DOMAIN/admin; its first administrator is made once at https://$DOMAIN/admin/bootstrap?token=<ADMIN_TOKEN>, the token in $STACK_ENV."
}

run() {
  command -v docker >/dev/null || die "docker is not on PATH."
  command -v python3 >/dev/null || die "python3 is not on PATH."
  apparmor
  lock
  private
  local left
  left="$(orphan)"
  [ -z "$left" ] ||
    die "the server a killed run of this worktree left still runs (process group $left); \`scripts/dev-stack.sh down\` stops it."
  start_cyfr_run
  # The image's tag names it in the declarations; the image itself is
  # built, when the host lacks it, once the settings are agreed.
  image --tag-only
  env_file
  # What a killed run of this worktree left, removed by its project's name
  # before a slot is chosen: its networks and published ports would hold
  # its own slot.
  use_slot "$(remembered)"
  compose down --remove-orphans >/dev/null 2>&1 || true
  echo "dev-stack: reading the settings; mix compiles the checkout first when it has changed."
  bind_database
  take_slot
  declarations

  local out status line wrote="" setup="" address="" server=() keys=() port="" registry="" oci="" directory=""
  out="$(task settings "$PRIVATE/stack.json" "$DOMAIN" "$STACK_ROOT" 2>&1)" &&
    status=0 || status=$?
  [ "$status" = 0 ] || die "$(refusal "$out")"
  while IFS= read -r line; do
    case "$line" in
      "wrote "*) wrote="${line#wrote }" ;;
      "setup "*) setup="${line#setup }" ;;
      "address "*) address="${line#address }" ;;
      "server "*) server+=("${line#server }") ;;
      "compose "*) keys+=("${line#compose }") ;;
    esac
  done <<<"$out"
  for line in "${server[@]}"; do
    case "$line" in
      CYFR_PORT=*) port="${line#*=}" ;;
      CYFR_REGISTRY_URL=*) registry="${line#*=}" ;;
      CYFR_OCI_REGISTRY_URL=*) oci="${line#*=}" ;;
      CYFR_DIRECTORY_URL=*) directory="${line#*=}" ;;
    esac
  done
  [ -n "$port" ] && [ -n "$address" ] && [ -n "$registry" ] && [ -n "$oci" ] && [ -n "$directory" ] && [ "${#keys[@]}" = 3 ] ||
    die "mix cyfr.locus.dev_stack printed no settings."
  [ -z "$wrote" ] || echo "dev-stack: .env is mode 0600 and now sets ${wrote// /, }."

  # This tree's image, with this run as its use; built only when the host
  # lacks it, so an unchanged tree starts without a build.
  image --for "$$"
  STARTED=1
  if ! (export "${keys[@]}" && compose up --detach --no-build --wait locus locus-guard); then
    compose logs --tail 30 >&2 || true
    die "the containers did not start; their logs end above."
  fi

  printf '\n%s\n%s\n%s\n' \
    "dev-stack: Locus's runtime, backends and builds roles run from this tree." \
    "dev-stack: CYFR starts at $address and reloads as its files change." \
    "dev-stack: its registry is $registry, its OCI registry $oci and its account service $directory: the local cyfr.run."
  [ -z "$setup" ] || echo "dev-stack: set up its first person, who administers it, at $setup"
  printf '%s\n\n' "dev-stack: Ctrl-C stops it and removes this worktree's containers."
  # The server in a process group of its own, so the whole of it stops
  # with the run, and its settings in its environment alone. The run, not
  # the terminal, stops it: Ctrl-C reaches the script, whose exit stops
  # the server and then the containers.
  (exec {LOCK_FD}>&- {CLAIM_FD}>&- && export "${server[@]}" &&
    exec python3 -I -c 'import os, sys; os.setpgid(0, 0); os.execvp(sys.argv[1], sys.argv[1:])' mix phx.server </dev/null) &
  SERVER=$!
  record
  wait "$SERVER" && status=0 || status=$?
  SERVER_ENDED=1
  echo "dev-stack: CYFR exited with status $status." >&2
  exit "$status"
}

# The value of NAME=value in the task's output.
value() { printf '%s\n' "$2" | sed -n "s/^$1=//p"; }

# files FUNCTION ARGUMENTS_JSON: one call of the shipped files reagent's
# api#FUNCTION through the server's /mcp as the person CYFR_TOKEN signs
# in. Prints the function's ok value as JSON, or else the refusal, the
# failure or the reagent's err result, and fails.
files() {
  local body answer
  body="$(printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"execution","arguments":{"action":"run","reference":"r:local.files","function":"api#%s","args":{%s}},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"dev-stack","version":"0"},"io.modelcontextprotocol/clientCapabilities":{}}}}' "$1" "$2")"
  answer="$(curl -sS -m 120 -X POST "$MCP" \
    -H @"$PRIVATE/authorization" -H 'content-type: application/json' \
    -H 'accept: application/json, text/event-stream' -H 'mcp-protocol-version: 2026-07-28' \
    -H 'mcp-method: tools/call' -H 'mcp-name: execution' -d "$body" 2>&1)" || {
    echo "$1: $MCP did not answer ($answer): is scripts/dev-stack.sh running?"
    return 1
  }
  printf '%s' "$answer" | python3 -I -c '
import json, sys
action, raw = sys.argv[1], sys.stdin.read()
def fail(message):
    print("%s: %s" % (action, message))
    sys.exit(1)
try:
    reply = json.loads(raw)
except ValueError:
    fail("the server answered %r" % raw[:300])
if "error" in reply:
    fail("refused: %s" % reply["error"].get("message"))
result = reply["result"]
text = result["content"][0]["text"]
if result.get("isError"):
    fail("the run failed: %s" % text)
run = json.loads(text)
print("%s: execution %s %s" % (action, run.get("execution_id"), run.get("status")), file=sys.stderr)
if run.get("status") != "completed":
    fail("the run ended %s: %s" % (run.get("status"), text))
result = run.get("result")
if not isinstance(result, dict) or "ok" not in result:
    fail("the reagent answered %s" % json.dumps(result))
print(json.dumps(result["ok"]))' "$1"
}

# verify PATH NONCE: the runtime reads NONCE back from PATH. Prints the
# failure and fails otherwise, every way it can, so its caller's one
# cleanup path follows each; errexit does not apply inside it.
verify() {
  local read content
  read="$(files read-text "\"path\":\"$1\"")" || { printf '%s' "$read"; return 1; }
  content="$(printf '%s' "$read" | python3 -I -c '
import json, sys
result = json.load(sys.stdin)
if not isinstance(result, dict) or not isinstance(result.get("content"), str):
    sys.exit(1)
print(result["content"])' 2>/dev/null)" || { printf 'read-text: the run answered no content: %s' "$read"; return 1; }
  [ "$content" = "$2" ] || { printf 'the runtime read back %s from %s, not %s.' "${content@Q}" "$1" "${2@Q}"; return 1; }
}

# discard PATH: the check's file deleted once after a failure; saying so
# when that fails too.
discard() {
  local out
  out="$(files delete "\"path\":\"$1\"")" ||
    echo "dev-stack: $1 is left in the athanor's storage, since its delete failed too: $out" >&2
}

check() {
  [ -n "${CYFR_TOKEN:-}" ] ||
    die "CYFR_TOKEN is not set: the check runs a reagent as a signed-in person. Create an API key on Prism's API Keys page and pass it as CYFR_TOKEN."
  local out port nonce path failure
  private
  [ -f "$REMEMBERED" ] && slot_ok "$(cat "$REMEMBERED")" ||
    die "no loop has started in this worktree, so it has no slot; scripts/dev-stack.sh starts one."
  use_slot "$(cat "$REMEMBERED")"
  image --tag-only
  declarations
  out="$(task endpoint "$PRIVATE/stack.json" "$DOMAIN" 2>&1)" ||
    die "$(refusal "$out")"
  port="$(value CYFR_PORT "$out")"
  [ -n "$port" ] || die "mix cyfr.locus.dev_stack printed no port."
  MCP="http://127.0.0.1:$port/mcp"

  (umask 077 && printf 'authorization: Bearer %s\n' "$CYFR_TOKEN" >"$PRIVATE/authorization")

  nonce="dev-stack-$(openssl rand -hex 8)"
  path="data/dev-stack-check-$nonce.txt"

  out="$(files write-text "\"path\":\"$path\",\"content\":\"$nonce\"")" || die "$out"
  # The write landed: every failure from here deletes the file once and
  # ends with its own sentence.
  if ! failure="$(verify "$path" "$nonce")"; then
    discard "$path"
    die "$failure"
  fi
  out="$(files delete "\"path\":\"$path\"")" ||
    die "$path is left in the athanor's storage, since its delete failed: $out"
  echo "dev-stack: r:local.files wrote, read back and deleted $nonce through $MCP and the runtime container."
}

# down: this worktree's server a killed run left, then its containers and
# networks; never the local cyfr.run, which other worktrees' loops share.
down() {
  lock
  # The server first, whatever fails after: its record goes only once its
  # group is gone.
  local left
  left="$(orphan)"
  if [ -n "$left" ]; then
    echo "dev-stack: stopping the server a killed run left (process group $left)."
    stop "$left"
    gone "$left" || die "the server a killed run left (process group $left) outlived KILL; its record stays for the next \`scripts/dev-stack.sh down\`."
    printf 'pid %s\ncheckout %s\n' "$$" "$ROOT" >"$LOCK"
  fi
  use_slot "$(remembered)"
  image --tag-only
  env_file
  compose down --remove-orphans
}

PROJECT="cyfr-dev-$(run_names_seed "$ROOT")" ||
  die "$ROOT is in no git worktree, so the loop has no seed to name its project by."

case "${1:-}" in
  "") run ;;
  check) check ;;
  down) down ;;
  slot)
    slot_ok "${2:-}" || { echo "usage: scripts/dev-stack.sh slot K, K from 0 to $((SLOTS - 1))" >&2; exit 2; }
    slot_env "$2"
    ;;
  *)
    echo "usage: scripts/dev-stack.sh [check | down | slot K]" >&2
    exit 2
    ;;
esac
