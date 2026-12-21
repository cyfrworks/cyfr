#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The setup proof in the installed app: the candidate DEB in a client
# container of Ubuntu 26.04 on this host's network, with this host's Docker
# behind its socket, run as an account in the docker group whose app
# process lacks that group (a stale group: setup's work goes through the
# real sg), sets CYFR up in a folder seeded as a release's download would
# leave it, with the loaded app image, and opens it. Its CYFR reads its
# people's accounts at the account service dir.test, the cyfr.run
# stand-in serving this tree's account pages (tests/identity-proof/
# front.sh `identity_standin`), behind a TLS front on Docker's default
# bridge gateway, which the folder's CYFR container reaches through its own
# network's gateway and the client, on this host's network, directly, as
# tests/desktop-proof/box/box.sh's. Each side trusts the run's authority:
# the folder's CYFR by its node's store, loaded once it answers, and the
# client by its system store (the sign-in's pages, in cyfr) and its NSS
# store (the app's engine). app/proof.js drives
# the app from inside its main process; this script does what the host
# does between its steps. Five launches:
#
#   first   signed_in         an account made in the app signs it in, with
#                             no CYFR in it
#           missing_to_ready  with no Docker socket the setup screen says
#                             Docker does not answer and shows the commands;
#                             the socket given, Check again in the same
#                             window answers again
#           stale             that answer: Docker answers and Set up and
#                             start is offered, though the app's process
#                             lacks the docker group
#           downloading       Set up and start shows each of its steps as
#                             it begins, in order, up to the download, which
#                             this script holds
#           quit (here)       the person quits during the download: 15 s
#                             after the app's end, counted once from its
#                             exit as observed here, nothing of setup's work
#                             runs or holds the app's output, nothing of the
#                             stack is there, and .env is written; the held
#                             pull then released, no docker call follows it
#                             and nothing starts.
#                             The work is counted from /proc, zombies aside,
#                             by a shell that skips itself: its own command
#                             line names setup-project, which once counted
#                             it as setup's work
#   again   reshown           the chooser's renderer lost mid-run: the page
#                             shown in its place shows the progress while
#                             the start is held, and once it is released
#                             and done offers Open CYFR, opening nothing by
#                             itself
#           partial           the folder's setup goes on from what is
#                             there: its one step is the start, .env as it
#                             was
#           ways_in           Ways in reads the folder's CYFR through setup's
#                             work: its private address, no browser
#                             address, the kind none and the engine's
#                             kinds; a tailnet change shown before this
#                             machine joined is the engine's refusal, word
#                             for word, and nothing starts or is written
#           first_person      Open CYFR opens it in Prism, live, with the
#                             account signed in to the app as its first
#                             person and nothing more asked
#   second  second_folder     in a second folder (the first CYFR taken
#                             down), Set up and start, pressed once, ends in
#                             Prism there, live, the same account its first
#                             person. The setup token spends itself when the
#                             first person is made, and reaches that CYFR
#                             over cyfr's own connection: it is in no
#                             address the app sent and no header, the one
#                             scrub met it nowhere in all the run kept
#                             (every line the app, cyfr and the proof
#                             printed among it), and no file of the app's
#                             holds it after it quit
#   stopped stopped_reopen    the second launch's folder, its CYFR stopped by
#                             cyfr down there, is the one selected last: as
#                             the app starts its CYFR does not open; the app
#                             says why, naming the folder, and that it keeps
#                             trying, the rail lists it, and nothing of its
#                             stack starts
#           opened_again      after cyfr up in its folder it opens by
#                             itself, with nothing pressed or asked
#   pressed stopped_press     stopped by cyfr down again, its row pressed on
#                             the rail says why, naming the folder, and
#                             nothing of its stack starts
#
# No lock is a row: on a desktop nothing locks while no CYFR is open, so a
# lock during a setup is held by the app's Go and JS tests, and the chooser
# shown anew mid-run is the renderer lost. Each launch names its folder to
# the app by CYFR_FOLDER in its environment, CYFR's one folder, and the
# account's own cyfr folder is never made.
#
# Usage: tests/setup-proof/app.sh DEB IMAGE
#   DEB    the candidate cyfr-desktop package for this host's architecture
#   IMAGE  the app image, loaded
# It needs Docker, node and npm's install of apps/codex/desktop (pack.mjs
# bundles with its esbuild), and python3. What the run keeps, its rows
# among them, lands in SETUP_PROOF_OUT (default: the run's scratch
# directory), built there once, at the end, by one step (build_upload):
# nothing writes to it during the run. It removes only
# what it made: the client by the id its own create returned, the stack of
# its own Compose project, its scratch directory; each Docker call there has
# a bound, and a removal that fails fails the run, naming what is left and
# keeping the scratch directory a retry needs. Everything it starts carries
# the run's prefixed name. Locally it binds 127.0.0.1:7340 on the host's
# network: run it inside flock /var/tmp/cyfr/port-7340.lock.
set -euo pipefail
DEB=$(realpath "${1:?usage: app.sh DEB IMAGE}")
IMAGE=${2:?usage: app.sh DEB IMAGE}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
W=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-desktop-proof-setup-XXXXXX")
OUT=${SETUP_PROOF_OUT:-$W/out}
RUN="${PROOF_RUN_PREFIX:-}cyfr-setup-app-$$"; D="$W/$RUN"; CLIENT="$RUN-client"
# KEPT and fixture/out (the proof's own records) hold what the run keeps
# until build_upload makes OUT of them.
KEPT="$W/fixture/kept"
mkdir -p "$W/fixture/out" "$KEPT" "$D" "$OUT"
: >"$W/fixture/withheld"
# compose_in NAME DIR ARGS: the Compose project NAME in DIR, bounded.
compose_in() { (cd "$2" && timeout 300 docker compose --project-name "$1" --project-directory "$2" -f docker-compose.yml -f docker-compose.override.yml "${@:3}"); }
compose() { compose_in "$RUN" "$D" "$@"; }
# The run's Compose projects, NAME:DIR each, the second launch's
# among them once it is made.
PROJECTS="$RUN:$D"
CLIENT_ID=
# The secrets of each folder set up so far, its setup token among them,
# which the one scrub withholds from all that is uploaded: read from each
# folder's .env as build_upload begins, so a line written before any was
# known is cut all the same.
withhold() {
  local e
  for e in "$W"/*/.env; do
    [ ! -f "$e" ] || sed -nE 's/^[A-Z0-9_]*(KEY|SECRET|TOKEN|ROOT|PASSWORD)[A-Z0-9_]*=//p' "$e"
  done >>"$W/fixture/withheld"
}
# What CI uploads, built once by one step on every exit (cleanup) and for
# second_folder's verdict: OUT emptied, then every file the run kept (the
# app's scrubbed output, the proof's records, the docker calls) through the
# one scrub (tests/desktop-proof/scrub-kept.mjs), every secret collected
# known to it before its first line is read. MET is how often it met one.
# A step that cannot run or finish leaves OUT empty, and the run says so.
build_upload() {
  local said files
  [ -z "$CLIENT_ID" ] || timeout 30 docker exec "$CLIENT_ID" cat /tmp/docker-times >"$KEPT/docker-calls.txt" 2>/dev/null || true
  withhold
  find "$OUT" -mindepth 1 -delete 2>/dev/null || true
  shopt -s nullglob; files=("$KEPT"/* "$W"/fixture/out/*); shopt -u nullglob
  if said=$(node "$ROOT/tests/desktop-proof/scrub-kept.mjs" "$W/fixture/withheld" "$OUT" "${files[@]}" 2>&1); then
    MET=$(sed -n 's/^met //p' <<<"$said")
    echo "upload: $(sed -n 's/^built //p' <<<"$said")"
  else
    find "$OUT" -mindepth 1 -delete 2>/dev/null || true
    MET=
    echo "FAIL upload: what the run kept could not be scrubbed into $OUT, which is left empty: ${said##*$'\n'}"
    return 1
  fi
}
# Of a run that failed, what each folder's CYFR refused, beside what it keeps.
keep_refusals() {
  local folder cid
  for folder in $PROJECTS; do
    cid=$(timeout 30 docker ps -q --filter "label=com.docker.compose.project.working_dir=${folder#*:}" --filter label=com.docker.compose.service=cyfr | head -n 1)
    [ -z "$cid" ] || refused_by timeout -k 5 60 docker exec -u app "$cid" /app/bin/cyfr >"$KEPT/refused-${folder%%:*}.txt"
  done
}
cleanup() {
  code=$?; trap - EXIT
  local left=""
  # The answerer holds this script's output open: a run that fails before
  # it is stopped would otherwise never end for whoever reads that output.
  [ -z "${ANSWERER:-}" ] || kill "$ANSWERER" 2>/dev/null || true
  for s in ${SCRUBS:-}; do kill "$s" 2>/dev/null || true; done
  identity_front_stop
  # Apart from this shell, so that nothing of it, an exit among it, ends the cleanup.
  [ "$code" = 0 ] || ( keep_refusals ) || echo "what the CYFR refused could not be kept" >&2
  if build_upload; then
    [ "${MET:-0}" = 0 ] || { echo "FAIL upload: the one scrub met a value the run withholds $MET times in what it kept, and cut it"; [ "$code" != 0 ] || code=1; }
  else
    [ "$code" != 0 ] || code=1
  fi
  if [ -n "$CLIENT_ID" ]; then
    timeout 60 docker rm -f "$CLIENT_ID" >/dev/null 2>&1 || left="$left the client container $CLIENT_ID;"
  fi
  local p
  for p in $PROJECTS; do
    [ ! -f "${p#*:}/.env" ] || compose_in "${p%%:*}" "${p#*:}" down -v --remove-orphans >/dev/null 2>&1 ||
      left="$left the Compose project ${p%%:*}, whose files are in ${p#*:};"
  done
  # The stack's own files are root's: they are removed as root.
  if [ -z "$left" ]; then
    timeout 120 docker run --rm --name "$RUN-clean" --network none -v "$W:/w" ubuntu:24.04 find /w -mindepth 1 -not -path "/w/out*" -delete >/dev/null 2>&1 ||
      left="$left the scratch directory's files;"
  fi
  if [ -n "$left" ]; then
    echo "FAIL cleanup: could not remove$left $W is kept for a retry"
    [ "$code" != 0 ] || code=1
  elif [ -n "${SETUP_PROOF_OUT:-}" ]; then
    rm -rf "$W"
  fi
  echo "setup app proof: exit $code"
  exit "$code"
}
# shellcheck source=../desktop-proof/refused.sh
source "$ROOT/tests/desktop-proof/refused.sh"
# The account service's harness (dir.test, below), sourced before the trap
# whose cleanup stops its front; no cell of release.sh runs here.
WORK="$W/harness"
mkdir -p "$WORK"
# shellcheck source=../release-boot/release.sh
source "$ROOT/tests/release-boot/release.sh"
# shellcheck source=../browser/harness.sh
source "$ROOT/tests/browser/harness.sh"
# shellcheck source=../identity-proof/front.sh
source "$ROOT/tests/identity-proof/front.sh"
trap cleanup EXIT
trap 'exit 130' INT TERM
failed() { echo "FAIL $1"; exit 1; }

# The account service, dir.test: the run's authority, its front's address
# and the names the folders' CYFRs resolve it by.
GATEWAY="$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}')"
[[ "$GATEWAY" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || failed "Docker's default bridge has no IPv4 gateway"
browser_authority
identity_directory dir.test 9443 "$GATEWAY"
cp "$BROWSER_AUTHORITY/authority.pem" "$W/fixture/authority.pem"
printf '{host, {%s}, ["dir.test"]}.\n{lookup, [file, native]}.\n' "${GATEWAY//./,}" >"$W/fixture/inetrc"
chmod a+r "$W/fixture/authority.pem" "$W/fixture/inetrc"
SEED_MOUNTS="$W/fixture/authority.pem:/run/cyfr-proof/authority.pem:ro $W/fixture/inetrc:/run/cyfr-proof/inetrc:ro"
ACCOUNTS=(CYFR_DIRECTORY_URL=https://dir.test CYFR_REGISTRY_URL=dir.test ERL_INETRC=/run/cyfr-proof/inetrc
  "CYFR_PRIVATE_EGRESS_TARGETS=locus,$GATEWAY")
# The folder as a release's download leaves it, for a CYFR that reads its
# people's accounts at dir.test (folder.sh, seed).
# shellcheck source=folder.sh
source "$ROOT/tests/setup-proof/folder.sh"
# The proof's inputs for a launch: the CYFR at ADDR in folder DIR.
inputs() { printf '{"home": "%s", "directory": "https://dir.test", "fronts": {"dir.test": "%s"}, "folder": "%s", "docker_gid": %s}\n' \
  "$1" "$(identity_front_control dir.test)" "$2" "$GID" >"$W/fixture/inputs.json"; }
PORT=$(free_port)
seed "$D" "$PORT" "${ACCOUNTS[@]}"
ADDR=$SEED_ADDRESS
GID=$(stat -c %g /var/run/docker.sock)
inputs "$ADDR" "$D"
node "$ROOT/tests/desktop-proof/pack.mjs" "$ROOT/tests/setup-proof/app/proof.js" "$W/fixture/proof.asar"

# The socket is mounted beside its place, which is empty until the proof
# asks for Docker. The docker the app finds holds a pull until released,
# and a start until the proof releases it (its reshown row), or its end
# while the proof holds it (its second launch).
cat >"$W/fixture/wrap-docker" <<'WRAP'
#!/bin/bash
# Each call is logged; a pull is held until /tmp/pull-go, and says so if it
# is released rather than ended, or once /tmp/pull-done is there ends at
# once; a start is held until /tmp/up-go, and does not end while
# /tmp/up-hold is there. Each call is also timed in
# /tmp/docker-times, which the run keeps, with its exit status and, for a
# call that failed, the last 40 lines of its standard error: its arguments
# are paths and names alone, and its standard error names files,
# services, containers and variables, and can quote what compose read,
# so the copy the run keeps drops a line that carries a value of a
# folder's .env (a resolved compose file and the services' logs are
# standard output, passed on and never kept). Docker runs as this
# script's child, in the process group cyfr kills to end a call.
echo "$*" >>/tmp/docker-calls
echo "$(date -u +%H:%M:%S.%3N) $*" >>/tmp/docker-times
ended() { printf '%s\n' "$(date -u +%H:%M:%S.%3N) exit $1 $2" >>/tmp/docker-times; }
case " $* " in
  *" pull "*) [ ! -e /tmp/pull-done ] || { ended 0 "$*"; exit 0; } # the second launch's: every image is here, from the first folder's start
    while [ ! -e /tmp/pull-go ]; do sleep 0.2; done; echo "released $*" >>/tmp/docker-calls; ended 1 "$*"; exit 1;;
  *" up "*) while [ ! -e /tmp/up-go ]; do sleep 0.2; done;;
esac
err=$(mktemp /tmp/docker-err.XXXXXX)
{ /usr/bin/docker "$@" 2>&1 1>&3 3>&- | tee "$err" >&2 3>&-; } 3>&1
rc=${PIPESTATUS[0]}
case " $* " in *" up "*) while [ -e /tmp/up-hold ]; do sleep 0.2; done;; esac
if [ "$rc" = 0 ]; then
  ended 0 "$*"
else
  printf '%s\n%s\n' "$(date -u +%H:%M:%S.%3N) exit $rc $*" "$(tail -n 40 "$err" | sed 's/^/    /')" >>/tmp/docker-times
fi
rm -f "$err"
exit "$rc"
WRAP
# --init: a process that ends in the client is reaped, so what is left of
# setup's work is what still runs.
# The client is removed by the id its create returned: a create that failed,
# a name taken by another among them, made nothing of this run's.
CLIENT_ID=$(docker run -d --init --name "$CLIENT" --network host --security-opt seccomp=unconfined -v "$W:$W" \
  --add-host "dir.test:$GATEWAY" \
  -v "$DEB:/deb/app.deb:ro" -v /var/run/docker.sock:/hostrun/docker.sock ubuntu:26.04 sleep infinity) ||
  failed "the client $CLIENT could not be made (docker run failed): nothing of this run's was made in its name"
docker exec "$CLIENT_ID" bash -c "set -e; export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq --no-install-recommends /deb/app.deb xvfb xauth dbus-x11 docker.io docker-compose-v2 util-linux-extra ca-certificates libnss3-tools >/dev/null 2>&1
cp $W/fixture/authority.pem /usr/local/share/ca-certificates/cyfr-proof.crt
update-ca-certificates >/dev/null
getent group docker >/dev/null || groupadd docker
groupmod -o -g $GID docker
other=\$(getent passwd $(id -u) | cut -d: -f1); [ -z \"\$other\" ] || userdel \"\$other\"
useradd -m -u $(id -u) proof; usermod -aG docker proof
su proof -c 'mkdir -p ~/.pki/nssdb && certutil -d sql:\$HOME/.pki/nssdb -N --empty-password &&
  certutil -d sql:\$HOME/.pki/nssdb -A -t C,, -n \"cyfr proof run\" -i $W/fixture/authority.pem'
install -m 0644 $W/fixture/proof.asar /opt/cyfr/resources/app.asar
mkdir -p /opt/wrap
install -m 755 $W/fixture/wrap-docker /opt/wrap/docker
: >/tmp/docker-calls; : >/tmp/docker-times; chmod 666 /tmp/docker-calls /tmp/docker-times"
PG=$(docker exec "$CLIENT_ID" id -g proof)
echo "client: $(docker exec "$CLIENT_ID" sh -c '. /etc/os-release; echo $PRETTY_NAME'), the app's account in the docker group ($GID), its process launched without it"
identity_standin dir.test
echo "the account service dir.test: its front at $GATEWAY"

mkfifo "$W/fixture/app-output"
# cyfr for the CYFR in the folder DIR (CYFR_FOLDER), as the app's account
# runs it at a terminal (its docker group among its groups), its docker
# calls logged as the app's.
person() { timeout 300 docker exec -u proof -e CYFR_FOLDER="$1" -e HOME=/home/proof -e PATH=/opt/wrap:/usr/bin:/bin "$CLIENT_ID" cyfr "${@:2}"; }
# The run's authority loaded into the node of the CYFR in the folder `$1`,
# as an operator adds a certificate authority to a node's store, tried
# until the node answers or two minutes pass: `ok`, its store read back and
# holding it, or what answered.
# It is loaded only once that CYFR answers readiness. While a node starts,
# tls_certificate_check reads the system's certificates and then saves them
# over whatever the store holds, so an authority loaded meanwhile is lost,
# and one read back at once is still there. Readiness comes after that save
# by the order a node starts in: an application starts once those it
# depends on have, tls_certificate_check has only once it has saved, and
# cyfr, which answers readiness, depends on it through
# opentelemetry_exporter. A store that holds certificates is not read in
# again.
trust() {
  local cid port said="no container of the folder's stack serves it" closes=$((SECONDS + 120))
  while [ "$SECONDS" -lt "$closes" ]; do
    cid=$(docker ps -q --filter "label=com.docker.compose.project.working_dir=$1" --filter label=com.docker.compose.service=cyfr | head -n 1)
    if [ -n "$cid" ]; then
      port=$(sed -n 's/^CYFR_PORT=//p' "$1/.env" | tail -n 1)
      if curl -fsS -m 5 -o /dev/null "http://127.0.0.1:$port/api/health/ready" 2>/dev/null; then
        said=$(timeout 60 docker exec -u app "$cid" /app/bin/cyfr rpc \
          'path = "/run/cyfr-proof/authority.pem"; :ok = :public_key.cacerts_load(path)
          [{:Certificate, der, _}] = :public_key.pem_decode(File.read!(path))
          true = Enum.any?(:public_key.cacerts_get(), &(elem(&1, 1) == der)); IO.puts("TRUST=ok")' 2>&1 | sed -n 's/^TRUST=//p' | tail -n 1) || true
        [ "$said" != ok ] || { echo ok; return; }
        said=${said:-"its node did not take it"}
      else
        said="its CYFR does not answer readiness"
      fi
    fi
    sleep 2 # sleep-ok: polls the folder's CYFR until it answers, bounded
  done
  echo "refused: $said"
}
# The proof's asks, answered as the host: the socket given; cyfr up in the
# launch's folder, answered with its exit status, and its node then
# trusting the run's authority (or what refused it); the authority loaded
# into the launch's folder's CYFR (trust-NAME), answered as `trust` does.
answer() {
  local folder asked name trusted
  while :; do
    if [ -e "$W/fixture/asked-give-docker" ] && [ ! -e "$W/fixture/done-give-docker" ]; then
      docker exec "$CLIENT_ID" ln -sf /hostrun/docker.sock /var/run/docker.sock
      : >"$W/fixture/done-give-docker"
    fi
    if [ -e "$W/fixture/asked-up" ] && [ ! -e "$W/fixture/done-up" ]; then
      folder=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["folder"])' "$W/fixture/inputs.json")
      if person "$folder" up >"$KEPT/cyfr-up.log" 2>&1; then
        trusted=$(trust "$folder")
        if [ "$trusted" = ok ]; then echo 0; else echo "trust $trusted"; fi >"$W/fixture/up-status"
      else
        echo $? >"$W/fixture/up-status"
      fi
      mv "$W/fixture/up-status" "$W/fixture/done-up"
    fi
    for asked in "$W"/fixture/asked-trust-*; do
      [ -e "$asked" ] || continue
      name=${asked##*/asked-}
      [ ! -e "$W/fixture/done-$name" ] || continue
      folder=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["folder"])' "$W/fixture/inputs.json")
      trust "$folder" >"$W/fixture/$name-status"
      mv "$W/fixture/$name-status" "$W/fixture/done-$name"
    done
    sleep 0.2 # sleep-ok: polls the proof's asks
  done
}
answer & ANSWERER=$!
# What is left of setup's work, read within $1 seconds: the client's
# processes whose command line names setup-project and that still run (not
# a zombie), counted from /proc; the counting shell skips itself, since its
# own command line names what it counts.
work_left() { timeout "$1" docker exec "$CLIENT_ID" sh -c 'n=0; for p in /proc/[0-9]*; do [ "${p#/proc/}" = "$$" ] && continue
  read -r s <$p/stat 2>/dev/null || continue; s=${s##*) }; [ "${s%% *}" = Z ] && continue
  case "$(tr "\0" " " <$p/cmdline 2>/dev/null)" in *setup-project*) n=$((n+1));; esac; done; echo $n'; }
# The stack's containers there, read within $1 seconds.
stack_left() { (cd "$D" && timeout "$1" docker compose --project-name "$RUN" --project-directory "$D" -f docker-compose.yml -f docker-compose.override.yml ps -aq) | wc -l; }
# One launch, one verdict: it failed if the app's exit status is not 0, past
# its 600 s limit among them, if its output is still open 15 s after it
# ended, if its log's scrub failed, or if it did not write that it passed,
# whatever it printed first. The 15 s are counted once, from the app's
# exit as observed here; for the first launch they are the quit row's, in
# which setup's work and the stack must be gone too. An observation counts
# only if it was finished before that deadline: OPEN, LEFT and RUNNING start
# unread, each pass bounds its readings by the time left, and a pass that
# ends past the deadline changes nothing.
launch() {
  node "$ROOT/tests/desktop-proof/scrub-lines.mjs" <"$W/fixture/app-output" >"$KEPT/app-$1.log" &
  local scrub=$! status=0 folder
  folder=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["folder"])' "$W/fixture/inputs.json")
  SCRUBS="${SCRUBS:-} $scrub"
  timeout 600 docker exec -u "$(id -u):$PG" -w /home/proof -e HOME=/home/proof "$CLIENT_ID" bash -c "
    exec 9>$W/fixture/app-output
    dbus-run-session -- xvfb-run -a -s '-screen 0 1400x1000x24' bash -c 'exec env -i HOME=/home/proof USER=proof LOGNAME=proof PATH=/opt/wrap:/usr/bin:/bin LANG=C.UTF-8 DISPLAY=\$DISPLAY XAUTHORITY=\$XAUTHORITY DBUS_SESSION_BUS_ADDRESS=\$DBUS_SESSION_BUS_ADDRESS CYFR_FOLDER=$folder CYFR_DIRECTORY_URL=https://dir.test CYFR_DESKTOP_PROOF_FIXTURE=$W/fixture CYFR_DESKTOP_PROOF_PHASE=$1 /opt/cyfr/CYFR' >&9 2>&1" || status=$?
  local deadline=$(( $(date +%s%N) + 15000000000 ))
  grep -E "^(PASS|FAIL)" "$W/fixture/out/setup.txt" 2>/dev/null | sed -n "$(( ${2:-0} + 1 )),\$p" || true
  [ "$status" = 0 ] || failed "$1: the app ended with status $status$( [ "$status" != 124 ] || echo ", at its 600 s limit")"
  # A process the app left running holds its output's write end.
  OPEN=unread LEFT=unread RUNNING=unread
  local now bound o l r
  while now=$(date +%s%N); [ "$now" -lt "$deadline" ]; do
    # In ms, at least 1: timeout reads a bound of 0 as none.
    bound=$(( (deadline - now) / 1000000 )); [ "$bound" -ge 1 ] || bound=1
    bound=$(printf '%d.%03d' $(( bound / 1000 )) $(( bound % 1000 )))
    o=0; kill -0 "$scrub" 2>/dev/null && o=1
    l=0 r=0
    if [ "$1" = first ]; then
      l=$(work_left "$bound" 2>/dev/null) || l=
      r=$(stack_left "$bound" 2>/dev/null) || r=
    fi
    [ "$(date +%s%N)" -lt "$deadline" ] || break
    OPEN=$o; [ -z "$l" ] || LEFT=$l; [ -z "$r" ] || RUNNING=$r
    [ "$OPEN$LEFT$RUNNING" = 000 ] && break
    sleep 0.2 # sleep-ok: polls up to the one deadline, 15 s from the app's exit
  done
  if [ "$OPEN" = 0 ]; then
    wait "$scrub" || failed "$1: the app's log could not be scrubbed clean (scrub-lines ended $?)"
  elif [ "$1" != first ]; then
    failed "$1: 15 s after the app ended, its output was still held open"
  fi
  grep -qx "RESULT $1 passed" "$W/fixture/out/setup.txt" || failed "$1: the launch did not pass"
  timeout 30 docker exec "$CLIENT_ID" test ! -e /home/proof/cyfr || failed "$1: the account's own cyfr folder was made"
}
launch first
kill "$ANSWERER" 2>/dev/null || true
[ "$LEFT" = 0 ] && [ "$OPEN" = 0 ] && [ "$RUNNING" = 0 ] && [ -f "$D/.env" ] ||
  failed "quit: 15 s after the app's end, as last read in time: setup's work's processes $LEFT, the app's output $(case $OPEN in 0) echo closed;; 1) echo "still held open";; *) echo unread;; esac), the stack's containers $RUNNING, .env $( [ -f "$D/.env" ] && echo written || echo missing) (unread: not read within the 15 s)"
# The held pull released: the work, gone, takes nothing further.
calls=$(docker exec "$CLIENT_ID" cat /tmp/docker-calls | wc -l)
docker exec "$CLIENT_ID" touch /tmp/pull-go
sleep 10 # sleep-ok: the window in which a work still there would go on past its pull
log=$(docker exec "$CLIENT_ID" cat /tmp/docker-calls)
after=$(printf '%s\n' "$log" | tail -n +"$((calls + 1))" | grep -c . || true)
last=$(printf '%s\n' "$log" | grep -v '^released ' | tail -1)
running=$(compose ps -aq 2>/dev/null | wc -l)
case "$last" in *" pull "*|"pull "*) ;; *) failed "quit: setup's last docker call was not its pull: $last" ;; esac
[ "$after" = 0 ] && [ "$running" = 0 ] ||
  failed "quit: once the held pull was released, $after docker calls followed and $running containers of the stack were there"
echo "PASS quit: the person quit during the download: 15 s after the app's end nothing of setup's work runs and nothing of the stack, .env is written, and the held pull, released, is taken by nothing"
# The again and second launches ask for their folder's CYFR's trust.
answer & ANSWERER=$!
launch again "$(grep -cE "^(PASS|FAIL)" "$W/fixture/out/setup.txt")"
# A second folder seeded as the first: the first CYFR taken down, its own
# port and Compose project.
compose down -v --remove-orphans >/dev/null 2>&1 || failed "second_folder: the first folder's CYFR could not be taken down"
PORT2=$(free_port); RUN2="$RUN-2"; D2="$W/$RUN2"
mkdir -p "$D2"; PROJECTS="$PROJECTS $RUN2:$D2"
seed "$D2" "$PORT2" "${ACCOUNTS[@]}"
ADDR2=$SEED_ADDRESS
inputs "$ADDR2" "$D2"
docker exec "$CLIENT_ID" touch /tmp/pull-done
launch second "$(grep -cE "^(PASS|FAIL)" "$W/fixture/out/setup.txt")"
kill "$ANSWERER" 2>/dev/null || true
# second_folder, once the app has quit: what the person saw (the launch's
# part), then the setup token nowhere it must not be. It spends itself when
# the first person is made; until then it is in the folder's .env and in
# cyfr's own connection to that CYFR: in no request line or header the app
# sent, a referrer among them (the record names the app's own request of the
# page that signs it in there); met by the one scrub nowhere in all the run
# kept, which every line the app, cyfr and the proof printed passes through
# (build_upload: MET, of every secret withheld, this token among them); and
# in no file of the app's account here, its profile and its list of CYFRs
# included, nor of /tmp but this run's own scratch, wherever TMPDIR puts it.
TOKEN=$(cat "$W/fixture/setup-token" 2>/dev/null) || failed "second_folder: the second launch read no setup token"
part=$(cat "$W/fixture/second.json" 2>/dev/null || echo '{"ok": false, "threw": "no part written"}')
# What the engine sent: each request line and its headers, as the network
# service's record has them; the app's first request to that CYFR among them.
read -r requests recorded < <(python3 -I - "$TOKEN" "$W/fixture/netlog.json" <<'PY' || echo "unread unread"
import json, sys
token, carrying, opening = sys.argv[1], 0, 0
d = json.load(open(sys.argv[2]))
types = {v: k for k, v in d["constants"]["logEventTypes"].items()}
for ev in d["events"]:
    t = types.get(ev["type"], "")
    if "SEND" in t and "HEADERS" in t:
        sent = json.dumps(ev.get("params", {}))
        carrying += token in sent
        opening += '"GET /auth/device/complete HTTP/1.1' in sent
print(carrying, opening)
PY
)
build_upload || failed "second_folder: what the run kept could not be built for upload"
files=$(timeout 120 docker exec "$CLIENT_ID" sh -c "find /home/proof /tmp -path '$W' -prune -o -type f -print0 2>/dev/null |
  xargs -0 -r grep -laF -- '$TOKEN' 2>/dev/null; true")
listed=$(timeout 60 docker exec "$CLIENT_ID" sh -c 'cat /home/proof/.cyfr/app/accounts/*/homes.json 2>/dev/null' | grep -cF "$ADDR2" || true)
if python3 -I -c 'import json,sys; sys.exit(0 if json.loads(sys.argv[1]).get("ok") is True else 1)' "$part" &&
  [ "$requests" = 0 ] && [ "$recorded" -gt 0 ] && [ "$MET" = 0 ] && [ -z "$files" ] && [ "$listed" -gt 0 ]; then
  echo "PASS second_folder: Set up and start, pressed once, ends in Prism, live, the account signed in to the app that CYFR's first person; its setup token is in no address or header sent, met by the one scrub nowhere in all the run kept, and in no file of the app's"
else
  failed "second_folder: $part; requests sent carrying the token $requests (of them, $recorded the app's first of that CYFR), times the one scrub met a withheld secret in all the run kept $MET, files of the app's account or /tmp: ${files:-none} (its list names that CYFR on $listed lines)"
fi
# The one folder a person has on this computer: the second launch's,
# its CYFR selected last. The person stops it with cyfr down in its folder
# and starts it with cyfr up there, which the proof asks for mid-launch
# (stopped); stopped again, its row is pressed (pressed).
person "$D2" down >"$KEPT/cyfr-down-1.log" 2>&1 || failed "stopped_reopen: cyfr down in the folder failed (its output is kept)"
answer & ANSWERER=$!
launch stopped "$(grep -cE "^(PASS|FAIL)" "$W/fixture/out/setup.txt")"
kill "$ANSWERER" 2>/dev/null || true
person "$D2" down >"$KEPT/cyfr-down-2.log" 2>&1 || failed "stopped_press: cyfr down in the folder failed (its output is kept)"
launch pressed "$(grep -cE "^(PASS|FAIL)" "$W/fixture/out/setup.txt")"
