#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The Compose proof: the shipped docker-compose.yml brought up as a project
# of its own by the `cyfr` command line built from this tree, with the app
# image built from this tree as the publication job builds it
# (Dockerfile), and what the shipped file and the command line promise
# held on the running stack. The project's tailscale service runs the
# Tailscale stand-in (tests/compose-proof/tailscale-standin/, which
# certifies no Tailscale binary; tests/tailnet-real/run.sh is the real
# tailnet's run). Its cases:
#
#   bind   in each browser address kind, switched with the stack stopped
#          (`cyfr down`, `cyfr access browser <kind>`, `cyfr up`): cyfr binds
#          its loopback listener to its fixed address on the default network
#          (CYFR_BIND_ADDRESS, the role table's endpoint_address) alone, its
#          proxy listener to its fixed address on the edge network alone in
#          tailnet and domain, to the loopback listener's address alone in
#          proxy and nowhere in none, and its host API to its fixed address
#          on the runtime's network. Docker publishes the host's loopback
#          port to the loopback listener alone, and in proxy the proxy
#          listener at CYFR_PROXY_PUBLISH too, which answers HTTP there,
#          while with every other kind nothing answers where proxy would
#          publish it (predicates.sh `proxy_publication_holds`). The
#          loopback listener answers readiness and liveness there, and
#          answers nothing to a container on the edge network, to one on
#          Docker's default bridge, or at the host's non-loopback address;
#          the proxy listener answers a container on the edge network in
#          tailnet and domain for the browser address's host and refuses
#          it 404 under the container's own name, and readiness answers through the kind's
#          proxy (Caddy; Serve at the node's name; with proxy, at the
#          publication, asked as a person's proxy forwards). The ports each kind
#          publishes are the shipped file's, as `docker compose config`
#          resolves it alone and as `docker port` reads the running
#          project. `cyfr access browser proxy` with neither
#          CYFR_TRUSTED_PROXY_HOPS nor CYFR_TRUSTED_PROXY_CIDRS in .env is
#          refused with access_proxy_trust_missing's sentence, .env as it
#          was. No Locus network reaches the loopback listener, while the
#          runtime's network reaches the host API. cyfr and the kind's
#          proxy (Caddy; the Tailscale stand-in, not tailscaled) run under
#          the stack's container seccomp profile as Docker reports it, and in a
#          container of each one's shape (`seccomp_holds`) an AF_VSOCK
#          socket is refused, its domain's high word set too, every 32-bit
#          call is killed, and the sockets a service makes are made.
#
#   modes  one project switched with `cyfr access browser`, running, through
#          every ordered pair of none, tailnet and domain: after each switch
#          the whole head is in .env and the running cyfr, a tailnet node id the one
#          the tailnet state holds, the head's proxy alone runs with the
#          shipped file's capabilities and options, the old one stopped
#          and removed, and cyfr is healthy at the head's address; in
#          tailnet Serve holds exactly the engine's configuration. In
#          domain and tailnet a forged X-Forwarded-For and
#          Tailscale-User-Login, on both listeners and through the kind's
#          proxy, change neither the answer nor the client address cyfr
#          resolves (Sanctum.ClientIp, read from a probe in the running
#          node), which is the peer on the loopback listener and on the
#          proxy listener from an untrusted peer, and the client the proxy
#          names through it, each listener's probes carrying the person's
#          API key; the private address's session cookie, which opens the
#          person's desktop at the private address on the loopback
#          listener (and / sends to /login there without it), sent to
#          /login at the proxy listener, with forged identity headers as
#          without; and
#          through the proxy an
#          anonymous MCP request is refused 401 with the auth error and a
#          page request
#          sent to /login, with every forged forwarding and identity
#          header as without. In tailnet the
#          endpoint's HSTS is on the proxy listener's success, error and
#          refusal answers for the node's name, a loopback Host is refused
#          404 there, through Serve and from the edge network alike, and the
#          loopback listener sends no HSTS for any host; in domain the endpoint sends
#          none on its proxy listener, and an answer through Caddy carries
#          the shipped site's one value. At the ts.net name the origin is
#          the home's, MCP admits that origin and refuses another, the
#          LiveView socket upgrades for it and not another, and the
#          session cookie is the fixture person's: / sends to /login
#          without it and is that person's desktop with it. Before the
#          switches: COMPOSE_PROFILES=domain,tailnet in the command line's
#          environment starts neither proxy with no browser address and
#          builds off; the same key in .env and an incoherent .env are each
#          refused by `cyfr up` with the sentence the vectors hold, nothing
#          started; and a .env with no kind, a first run not finished, is
#          finished by `cyfr up` with no terminal as none and starts. The predicates are
#          predicates.sh's, held to canned objects by predicates-test.sh.
#
#   interrupt
#          the real command line killed or failed mid-switch, each run
#          recovered by `cyfr access --resume` exactly as the sentence it
#          printed says, to one coherent head, a receipt, and no journal or
#          materialized configuration left: killed after acceptance, before
#          its stop ran; killed alone while a docker child of its start is
#          paused, the next command refused while the orphan holds the
#          lock; a stop that fails, leaving the operation uncertain and
#          resumable; a start that fails, then a stop that fails, leaving it
#          uncertain with the target's materialized configuration kept.
#          Then the tailnet join's two instructions followed as
#          printed: HTTPS off for the tailnet, then `cyfr access browser
#          tailnet` once it is on; tailnet_active, then `cyfr access browser
#          none` and `cyfr access browser tailnet --new-node`. A docker on
#          PATH before the real one (the run's own) pauses or fails the
#          calls the case names, and runs every other.
#
#   restore-identity
#          a home serving node A snapshotted by `cyfr backup`, which stops
#          the running home, takes cyfr update's snapshot and starts it
#          again; then switched to none and joined as node B; then
#          `cyfr restore` of
#          A: .env names A while the state volume holds B, so Serve stays
#          off (the node refuses 443 while it answers its PeerAPI), the
#          start answers tailnet_node_mismatch, the home answers on this
#          machine alone, and `cyfr access browser tailnet` previews exactly
#          A's head to B's. The restore keeps the state volume (B) and the
#          project's .cyfr/, and removes join.json. That a snapshot holds
#          neither the tailnet state nor the access state is
#          apps/codex/cmd/update_test.go's
#          TestSnapshotsHoldNeitherTheTailnetStateNorTheAccessState. Every
#          CYFR command runs as the person, the restore among them.
#
#   shutdown
#          `docker compose stop cyfr` ends within the stop_grace_period
#          the shipped file gives cyfr, and cyfr exits on its own, never by
#          the SIGKILL that ends the grace, while it holds an SSE stream and
#          a running task. The stream is a person's MCP
#          `subscriptions/listen` under their API key, held open through the
#          published loopback port. The task is a tool call the console makes
#          for that person through the gate (tests/release-boot/fixture.exs
#          `console`) to an HTTP MCP server the person created on the
#          console, its upstream round
#          trip a task under the tool servers' task supervisor. The run serves that
#          server from a container of the app image on the project's
#          default network, and it holds every `tools/call` unanswered, so
#          the call is still running when the stop begins.
#          The held call and the held stream are the running work this
#          case measures a stop under; no execution or thread turn runs
#          here: both need the Locus runtime, which this project does not
#          start, and a turn a provider key besides. The case prints the
#          stop's wall time, the grace, the container's exit and how the
#          stream and the call ended.
#
#   restore
#          The restore's bar on the built image, as `cyfr restore` raises
#          and lifts it (tests/fixtures/restore_barrier.json, the bar's one
#          definition): with the stack stopped, the cyfr container removed
#          and the bar in .env, a start of the cyfr service is refused at
#          the entrypoint with the fixture's exit, and the declaration the
#          restore runs, `docker compose run --rm --no-deps -T -e <bar>= cyfr
#          bin/cyfr eval <declaration>`, boots past the release's
#          configuration and answers the restore's id.
#
#   restore-person
#          `cyfr restore` run as the person, who is not root, once the
#          stack has run and the entrypoint has handed the storage root to
#          the image's user, and the storage has changed since the
#          snapshot: it puts the snapshot back through the stack, says no
#          sudo, and starts the home; what the snapshot held is back,
#          what was written since is gone, the
#          storage root is the image's user's again, and .env and
#          docker-compose.yml are the person's. From the first start, and
#          after the restore, the person, as any other account of the
#          machine, can list nothing in data/.
#
#   runtime
#          a reagent run on the shipped cyfr by the real runtime: the
#          project's locus service and its guard started from the Locus
#          image built from the tree, with every setting the shipped file
#          gives them and the keys the first run wrote (the root in cyfr's .env, the
#          key it derives for wrk_locus beside it), so cyfr dispatches to
#          the worker URL the shipped file names and the runtime calls back
#          at the host API address it names, each side checking the other's
#          signature. The worker URL and the host API URL resolve to the
#          shipped file's values. The devices of a person's own computer
#          are the first run's own reading of the runner (both its paths where
#          the runner has /dev/kvm and /dev/net/tun as a VM needs them,
#          both empty where it lacks either), read apart from cyfr's reader,
#          and the keeper's start line in the locus service's log says
#          what they give: a computer of each person's own, or their own
#          space for want of /dev/kvm (predicates.sh keeper_wall_holds). Locus runs under the keeper's seccomp
#          profile and its guard under the container profile, held as the
#          bind case holds cyfr. A signed-in person answers "Always" for
#          their own runs to the storage lines the seed's r:local.files
#          raises (`storage write data/`, `storage read data/`), through the
#          console's question.set, and calls it through the console twice,
#          writing a mark to their athanor's files with api#write-text and
#          reading it back with api#read-text, so both runs reach the host
#          API; each run completes with the reagent's ok result.
#          The app image's cosign, the one `Compendium.Cosign` finds on
#          PATH, run in the cyfr service as `docker compose run` runs it
#          (its entrypoint, its user, the shipped file's environment), is
#          the version scripts/cosign.sh pins and verifies a signed image
#          keyed and keyless (scripts/cosign.sh check). The runs wait for
#          the person's athanor to read filled, the product's own
#          readiness, before the first one. Last, a program's sign-in
#          written into a person's kept folder on the homes volume comes
#          back after `cyfr backup`, `cyfr down`, the volume's removal and
#          `cyfr restore`, its bytes, owner, group and mode as they were.
#
#   update, update-refused, update-fail, update-interrupt
#          `cyfr update` of a home on the previous release to the
#          candidate, both made from the tree and its Locus image as
#          release.yml makes a release, left unsigned (update_releases):
#          the old release the app image under the next patch's
#          pre-release <run>.1, the new one an image built from it under
#          <run>.2, <run> the run's own name (RUN, from
#          scripts/lib/run-names.sh's prefix), so no two runs on one
#          daemon share a tag; a run refuses a tag the daemon holds
#          already and removes only the tags and images it made. The tags
#          are under the shipped repositories, which no janitor rule
#          matches (scripts/janitor.sh's rule 1 reads a name from its
#          start), so a killed run's are left to the next run's refusal
#          to name. The project is the old release's scaffold, as its
#          first run lays it down, so its compose file names the old
#          images by digest and the overlay sets no app image; the update
#          is the tree's command line built with the releaseproof tag at
#          the new release, which reads both releases from the run's
#          folder alone, run with `--continue-as`, as the program step
#          hands over to it. Its pulls of the two candidate images by
#          digest are answered from the image store, which needs the
#          containerd store to name a local image by digest; Caddy's and
#          Tailscale's reach their registries, and each case that passes
#          the schema check holds that all four were pulled before the
#          stop. The person's data is a message the
#          release fixture writes in their thread, read back through the
#          running release's own storage.
#          update: the update ends 0, its snapshot complete, and the new
#          release runs its own image, named in the compose file by its
#          digest, and serves the person's message.
#          update-refused: the new release's manifest names a schema other
#          than the one the home's database was built from (the one
#          difference INS-3 needs, made without a published release); the
#          update refuses before the stop, with the sentence that says so,
#          and makes no stop, the home's cyfr is the container it was,
#          .env, every file of the old scaffold and backups/ are as they
#          were, and the old release serves the person's message.
#          update-fail: the new release's image refuses its own boot (a
#          keyring setting that is not its JSON, config/runtime.exs); the update
#          ends non-zero with the stack left stopped, the boot's
#          `[Cyfr] FATAL:` line and the one `cyfr restore SNAPSHOT` it
#          prints, its snapshot complete, and that command, run as the
#          person, brings the old release back serving the
#          person's message.
#          update-interrupt: SIGINT while the update reads the roster
#          offline, the last step of its stop, restarts the old release,
#          the project as it was; the command line killed there leaves the
#          stack stopped, and the next `cyfr up` starts the old release;
#          SIGINT while the new release starts is reported, and the update
#          runs to its end, the new release serving. No signal lands in the
#          snapshot: on SQLite it is the command line's own file copies,
#          with no call the proof can pause, so the cancellation check
#          after the snapshot is held not by these cases but by
#          apps/codex/cmd/update_test.go's TestUpdateOnASignal, its
#          link-volume row signalling the snapshot's listing of the link's
#          volume.
#          What these cases cannot show: the program step that downloads
#          and replaces the command line, the signature check of a real
#          release's manifest and scaffold (a candidate has none).
#          test.yml runs them on main's push run, the tag's and the
#          nightly, not on a pull request.
#
#   enterprise
#          a hosting machine on the enterprise image built from the tree
#          (Dockerfile, CYFR_RELEASE=cyfr_enterprise, the enterprise build
#          context), COMPOSE_PROOF_ENTERPRISE_IMAGE: `cyfr up --enterprise`
#          writes .env with CYFR_ENTERPRISE=on, the proxy head with no
#          browser address of its own (CYFR_HOST=localhost, no
#          CYFR_PUBLIC_URL), the link off (no CYFR_LINK), and none of one
#          CYFR's keys
#          (keyring, instance id, setup token, tunnel key), and ends on
#          the create command with no setup link; `cyfr up` starts it
#          healthy with no CYFR and prints no setup link. Two CYFRs made
#          by the operator's create inside the cyfr container each answer
#          their own host through the published proxy listener, a host
#          that is no CYFR's is refused 404 there, no create answer
#          the run prints holds a setup link, and the person can list
#          nothing in data/. `cyfr backup` takes the
#          machine, a third CYFR is made after it, and `cyfr restore`
#          puts the snapshot back and declares every CYFR it holds: the
#          two answer again, and the third is gone.
#
# The project is the run's own: its directory is named for the run, which
# makes the compose project the command line derives from it one no other
# stack on this host has; it holds a copy of docker-compose.yml, the
# overlay as its docker-compose.override.yml, and the .env `cyfr up`
# writes, with the run's own settings beside it, and the shipped Caddyfile
# as proof.Caddyfile with its site address made plain HTTP, so Caddy serves
# the proof's port 80 with no certificate to trust while its reverse_proxy
# block and the header handling under test are byte for byte the shipped
# ones (`proof_caddyfile`). With an http:// address Caddy obtains no
# certificate, so the global options' email stays as shipped. The run fails
# before any case when the copy differs from the shipped file other than
# by exactly this diff:
#
#   -{$CYFR_HOST:localhost} {
#   +http://{$CYFR_HOST:localhost} {
#
# The containers are named
# from the project, host ports are ones Docker picks on the loopback, and
# the project goes whole, its volumes, the engine's join network and join
# containers and the run's stand-in image with it, when the run ends,
# however it ends (tests/compose-proof/cleanup.sh: a removal that fails
# three times fails the run, naming the project). What an earlier run
# killed before its teardown left, its scratch directory and its update
# cases' release tags, goes at the start of the next (cleanup.sh
# `sweep_dead_runs`). Nothing of a deployed stack on the same host is
# touched.
#
# Usage: tests/compose-proof/run.sh --case bind|modes|interrupt|restore-identity|shutdown|restore|restore-person|enterprise
#        tests/compose-proof/run.sh --case runtime|update|update-refused|update-fail|update-interrupt --locus-image LOCUS_IMAGE
# LOCUS_IMAGE, the runtime and update cases' alone, is the Locus image built
# from the tree (Dockerfile.locus), which the run does not build.
# COMPOSE_PROOF_IMAGE names the app image (default cyfr:compose-proof), and
# COMPOSE_PROOF_ENTERPRISE_IMAGE the enterprise case's (default
# cyfr-enterprise:compose-proof);
# COMPOSE_PROOF_SKIP_BUILD=1 reuses that image as a previous run or build
# left it; COMPOSE_PROOF_KEEP=1 keeps the scratch directory, which a later
# run's start leaves alone. Needs docker,
# go (the command line and the stand-in are built here), python3 and
# curl. test.yml's app-image-suites and app-image-locus-suites jobs run
# every case, in groups, on the app image its app-image job builds,
# tagged cyfr:compose-proof, and the enterprise case on the enterprise
# image built beside it.
set -euo pipefail

case "${RELEASE_BOOT_STACK:-v1}" in
  v1) ;;
  v2) exec "$(cd "$(dirname "$0")" && pwd)/v2.sh" "$@" ;;
  *)
    echo "::error::RELEASE_BOOT_STACK must be unset, 'v1', or 'v2' (got '${RELEASE_BOOT_STACK}')" >&2
    exit 2
    ;;
esac

CASES="bind|modes|interrupt|restore-identity|shutdown|restore|restore-person|enterprise|runtime|update|update-refused|update-fail|update-interrupt"
usage() {
  echo "usage: $0 --case $CASES [--locus-image LOCUS_IMAGE]" >&2
  exit 2
}

CASE=""
LOCUS_IMAGE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --case)
      CASE="${2:-}"
      shift 2
      ;;
    --locus-image)
      LOCUS_IMAGE="${2:-}"
      shift 2
      ;;
    *) usage ;;
  esac
done
case "$CASE" in
  bind | modes | interrupt | restore-identity | shutdown | restore | restore-person | enterprise) [ -z "$LOCUS_IMAGE" ] || usage ;;
  runtime | update | update-refused | update-fail | update-interrupt) [ -n "$LOCUS_IMAGE" ] || usage ;;
  *) usage ;;
esac

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
if [ "$CASE" = enterprise ]; then
  IMAGE="${COMPOSE_PROOF_ENTERPRISE_IMAGE:-cyfr-enterprise:compose-proof}"
else
  IMAGE="${COMPOSE_PROOF_IMAGE:-cyfr:compose-proof}"
fi
# The proof's own compose calls read no COMPOSE_* setting of the caller's
# but its own knobs; the command line's environment is built apart
# (`cyfr_cli`).
for name in $(compgen -e); do
  case "$name" in COMPOSE_PROOF_*) ;; COMPOSE_*) unset "$name" ;; esac
done
RUN="${PROOF_RUN_PREFIX:-}cyfr-compose-proof-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
WORK="${TMPDIR:-/tmp}/$RUN"
mkdir -m 700 "$WORK"
STANDIN_IMAGE="${PROOF_RUN_PREFIX:-}cyfr-tailscale-standin:$RUN"
# The shutdown case's MCP upstream, a container of the run's own.
UPSTREAM=""
CYFR="$WORK/bin/cyfr"
# The command line's PATH: the interrupt case puts its docker first.
CLI_PATH="$PATH"
REAL_DOCKER="$(command -v docker)"
cyfr_id=""
# The signed-in person's athanor (sign_in).
SEGMENT=""
# The update cases' releases (update_releases): the tree's version, the
# two the update moves between, their images' digests, the folder the new
# command line reads them from, that command line, and every tag and image
# the run made for them, which the teardown removes.
TREE_VERSION="" OLD_VERSION="" NEW_VERSION=""
OLD_DIGEST="" NEW_DIGEST="" LOCUS_DIGEST=""
RELEASES="$WORK/releases"
NEW_CYFR="$WORK/bin/cyfr-new"
RELEASE_IMAGES=()
# The person's data the update cases check (person_data).
PERSON="" THREAD="" MARK=""

# The project's compose command: `compose` runs it, and COMPOSE_CMD spells
# it whole for a program that runs it (scripts/cosign.sh check run).
COMPOSE_CMD=(docker compose --project-name "$RUN" --project-directory "$WORK"
  -f "$WORK/docker-compose.yml" -f "$WORK/docker-compose.override.yml"
  --profile domain --profile tailnet)
compose() {
  "${COMPOSE_CMD[@]}" "$@"
}

# shellcheck source=tests/compose-proof/cleanup.sh
. "$HERE/cleanup.sh"
# shellcheck source=tests/compose-proof/predicates.sh
. "$HERE/predicates.sh"
# shellcheck source=tests/lib/candidate-release.sh
. "$ROOT/tests/lib/candidate-release.sh"
trap cleanup EXIT

step() { echo; echo "==> $*"; }
ok() { echo "ok: $*"; }
fail() {
  echo "::error::$*" >&2
  exit 1
}

# A field of the restore's bar (tests/fixtures/restore_barrier.json).
barrier() {
  python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' \
    "$ROOT/tests/fixtures/restore_barrier.json" "$1"
}

# A field of the role table's vector file (tests/fixtures/locus_roles.json).
table() {
  python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["release"][sys.argv[2]])' \
    "$ROOT/tests/fixtures/locus_roles.json" "$1"
}

# The value at path `$2...` of the JSON `$1`: a string as itself, anything
# else as JSON, null for a step that is not there.
jget() {
  printf '%s' "$1" | python3 -I -c '
import json, sys
value = json.load(sys.stdin)
for step in sys.argv[1:]:
    if isinstance(value, list):
        value = value[int(step)] if -len(value) <= int(step) < len(value) else None
    else:
        value = value.get(step) if isinstance(value, dict) else None
print(value if isinstance(value, str) else json.dumps(value))' "${@:2}"
}

# The addresses the listeners of container `$1` bound on port `$2`, from
# the container's own /proc/net/tcp: one per listening socket, dotted.
listening() {
  docker exec "$1" cat /proc/net/tcp | python3 -I -c '
import sys
port = int(sys.argv[1])
for line in sys.stdin.read().splitlines()[1:]:
    local, state = line.split()[1], line.split()[3]
    address, hex_port = local.split(":")
    if int(hex_port, 16) == port and state == "0A":
        print(".".join(str(int(address[i:i + 2], 16)) for i in (6, 4, 2, 0)))
' "$2"
}

# The value .env's last assignment of `$1` holds, or nothing.
env_value() {
  NAME="$1" awk 'index($0, ENVIRON["NAME"] "=") == 1 { value = substr($0, length(ENVIRON["NAME"]) + 2) } END { print value }' "$WORK/.env"
}

# Sets `$1` to `$2` in .env as a person edits it: the first assignment
# rewritten in place and any later one removed, or the line added at the
# end; with no `$2`, every assignment of `$1` removed.
env_set() {
  if [ $# -ge 2 ]; then
    NAME="$1" VALUE="$2" awk '
      BEGIN { name = ENVIRON["NAME"]; line = name "=" ENVIRON["VALUE"] }
      index($0, name "=") == 1 { if (!done) print line; done = 1; next }
      { print }
      END { if (!done) print line }
    ' "$WORK/.env" >"$WORK/.env.part"
  else
    NAME="$1" awk 'index($0, ENVIRON["NAME"] "=") != 1' "$WORK/.env" >"$WORK/.env.part"
  fi
  # Written over the file, not renamed onto it, so .env keeps its mode.
  cat "$WORK/.env.part" >"$WORK/.env"
  rm -f "$WORK/.env.part"
}

# The command line as a person runs it, CYFR's folder the project's
# (CYFR_FOLDER): HOME the run's own, nothing of the caller's environment
# but PATH (CLI_PATH) and how Docker is reached, then `$@`'s leading
# NAME=value words. Its process writes its pid to CLI_PIDFILE, when set,
# and execs the command line, so that pid is the command line's own.
CLI_PIDFILE=""
cyfr_cli() {
  local -a words=()
  while [ $# -gt 0 ] && [[ "$1" == [A-Z]*=* ]]; do
    words+=("$1")
    shift
  done
  (
    [ -z "$CLI_PIDFILE" ] || echo "$BASHPID" >"$CLI_PIDFILE"
    # A person's usual umask, where the host runner's is 077: what the
    # command line makes, data/ among it, has the modes a person's
    # install has, and the entrypoint gives data/ to the image's user.
    umask 022
    exec env -i CYFR_FOLDER="$WORK" HOME="$WORK/home" PATH="$CLI_PATH" LANG=C.UTF-8 TERM=dumb \
      DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}" \
      ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} ${DOCKER_CONTEXT:+DOCKER_CONTEXT="$DOCKER_CONTEXT"} \
      ${words[@]+"${words[@]}"} "$CYFR" "$@"
  )
}

# The command line's run `$2...` with its output in `$WORK/$1.log` and its
# pid in `$WORK/$1.pid`; its status is the run's.
cli_run() {
  local log="$WORK/$1.log"
  local CLI_PIDFILE="$WORK/$1.pid"
  shift
  rm -f "$CLI_PIDFILE"
  printf '$ cyfr %s\n' "$*" >"$log"
  cyfr_cli "$@" </dev/null >>"$log" 2>&1
}

# The pid of the command line run `$1` started, once it is written,
# within 30 s.
cli_pid() {
  local closes=$((SECONDS + 30))
  until [ -s "$WORK/$1.pid" ]; do
    [ "$SECONDS" -lt "$closes" ] || fail "the command line run $1 wrote no pid"
    sleep 0.1
  done
  cat "$WORK/$1.pid"
}

# As cli_run, failing the case, with the output's last lines, unless the
# command line exits 0.
cli_ok() {
  local name="$1" status=0
  cli_run "$@" || status=$?
  [ "$status" -eq 0 ] || fail "cyfr ${*:2} exited $status: $(tail -n 30 "$WORK/$name.log")"
}

# The refusal `$1`'s sentence (the refusals or boot vectors, the one
# definition the command line renders from) is in the file `$2`, its slots
# filled by `$3...`'s name=value words where given and anything elsewhere,
# space runs read as one. Prints the slots it read and each `cyfr ...`
# command the sentence's own words name, in order, as JSON; fails when no
# variant is there.
# shellcheck disable=SC2016
SENTENCE_PY='
import json, re, sys
vectors, code, path = json.load(open(sys.argv[1])), sys.argv[2], sys.argv[3]
given = dict(a.split("=", 1) for a in sys.argv[4:])
text = re.sub(r"\s+", " ", open(path, errors="replace").read())
templates = [v["template"] for r in vectors["refusals"] if r["code"] == code for v in r["variants"]]
templates += [v["refusal"]["sentence"] for v in vectors["boot"] if "refusal" in v and v["refusal"]["code"] == code]
for template in templates:
    template = re.sub(r"\s+", " ", template)
    pattern, slots = "", []
    for part in re.split(r"(\{[a-z_]+\})", template):
        if re.fullmatch(r"\{[a-z_]+\}", part):
            slot = part[1:-1]
            if slot in given:
                pattern += re.escape(given[slot])
            elif slot in slots:
                pattern += "(?P=%s)" % slot
            else:
                slots.append(slot)
                pattern += "(?P<%s>.+?)" % slot
        else:
            pattern += re.escape(part)
    match = re.search(pattern, text)
    if match:
        commands = re.findall(r"`(cyfr [^`{}]*)`", template)
        print(json.dumps({"slots": match.groupdict(), "commands": commands}))
        sys.exit(0)
sys.exit(1)'
sentence() {
  python3 -I -c "$SENTENCE_PY" "$ROOT/tests/fixtures/access.json" "$@"
}

# The sentence of refusal `$1` rendered from its one variant whose fixed
# fields and slots `$2...` (name=value) name exactly, as the command line
# renders it.
render() {
  python3 -I -c '
import json, re, sys
vectors, code = json.load(open(sys.argv[1])), sys.argv[2]
given = dict(a.split("=", 1) for a in sys.argv[3:])
for r in vectors["refusals"]:
    if r["code"] != code:
        continue
    for v in r["variants"]:
        rest = {k: x for k, x in given.items() if k not in v["fixed"]}
        if sorted(v["slots"]) == sorted(rest) and all(given.get(k) == x for k, x in v["fixed"].items()):
            print(re.sub(r"\{([a-z_]+)\}", lambda m: given[m.group(1)], v["template"]))
            sys.exit(0)
sys.exit(1)' "$ROOT/tests/fixtures/access.json" "$@" || fail "no variant of $1 is filled by $*"
}

# The value `$2...` answers, as an expected value: the run fails, naming
# `$1`, when the command fails or answers nothing, since an empty pattern
# or operand matches anything.
expected() {
  local what="$1" value
  shift
  value="$("$@")" || fail "no $what: $* failed"
  [ -n "$value" ] || fail "no $what: $* answered nothing"
  printf '%s\n' "$value"
}

# The vectors' boot sentence of the vector named `$1`.
boot_sentence() {
  python3 -I -c '
import json, sys
for v in json.load(open(sys.argv[1]))["boot"]:
    if v["name"] == sys.argv[2]:
        print(v["refusal"]["sentence"]); break
else:
    sys.exit(1)' "$ROOT/tests/fixtures/access.json" "$1"
}

# Where this run publishes a proxy head's proxy listener: a port of the
# host's loopback free when the run starts, read once, so that neither a
# concurrent run nor a stack of this machine's own on the default
# publication meets it. Every kind's check probes it: only proxy may answer
# there.
PROXY_PUBLISH="127.0.0.1:$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
proxy_publish() { printf '%s\n' "$PROXY_PUBLISH"; }

# The project's services with a running container, sorted, one line.
# A docker ps that fails answers that, never the empty list.
running() {
  local out
  out="$(docker ps --filter "label=com.docker.compose.project=$RUN" --format '{{.Label "com.docker.compose.service"}}')" ||
    { echo "(docker ps failed)"; return 1; }
  printf '%s\n' "$out" | sort | tr '\n' ' ' | sed 's/ $//'
}

# Whether the project has a container of service `$1`, running or not.
has_container() {
  local ids
  ids="$(docker ps -aq --filter "label=com.docker.compose.project=$RUN" --filter "label=com.docker.compose.service=$1")" ||
    fail "docker ps failed, so whether the project has a $1 container is unknown"
  [ -n "$ids" ]
}

# cyfr's container once Docker reports it healthy, within 180 s, in
# cyfr_id.
await_healthy() {
  local id="" health="" closes=$((SECONDS + 180))
  while [ "$SECONDS" -lt "$closes" ]; do
    id="$(compose ps -q cyfr 2>/dev/null || true)"
    if [ -n "$id" ]; then
      health="$(docker inspect --format '{{.State.Health.Status}}' "$id" 2>/dev/null || true)"
      if [ "$health" = healthy ]; then
        cyfr_id="$id"
        return 0
      fi
    fi
    sleep 1
  done
  fail "cyfr is ${health:-not running} after 180 s"
}

# `bin/cyfr rpc` of `$1` inside the running cyfr, as the image's user.
cyfr_rpc() {
  docker exec -u app "$cyfr_id" /app/bin/cyfr rpc "$1"
}

# One command of the release proofs' fixture (tests/release-boot/fixture.exs)
# in the running cyfr, each argument an Elixir string with `\`, `"` and `#`
# escaped: its one JSON answer, or nothing when it raised.
cyfr_fixture() {
  local args="" arg
  docker cp "$ROOT/tests/release-boot/fixture.exs" "$cyfr_id:/tmp/fixture.exs" >/dev/null
  for arg in "$@"; do
    args="$args\"$(printf '%s' "$arg" | sed 's/[\\"#]/\\&/g')\","
  done
  cyfr_rpc "{answer, _} = Code.eval_file(\"/tmp/fixture.exs\"); IO.puts(answer.([${args%,}]))" |
    sed -n 's/^FIXTURE=//p' | tail -1
}

# A JSON-RPC request's body as a person's MCP client sends it to /mcp:
# method `$1`, params `$2` with the request metadata the protocol version
# `$3` asks for.
mcp_body() {
  python3 -I -c '
import json, sys
method, params, version = sys.argv[1], json.loads(sys.argv[2]), sys.argv[3]
params["_meta"] = {
    "io.modelcontextprotocol/protocolVersion": version,
    "io.modelcontextprotocol/clientInfo": {"name": "compose-proof", "version": "0"},
    "io.modelcontextprotocol/clientCapabilities": {},
}
print(json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}))' "$@"
}

# POST the body `$3` to /mcp at `$1` as the method `$2` (and, for a
# tools/call, the tool `$4`), with the person's API key from the run's
# header file, so the key rides no command line; further arguments go to
# curl.
mcp_post() {
  local base="$1" method="$2" body="$3" name="${4:-}"
  shift 4
  local headers=(-H @"$WORK/key.headers" -H 'content-type: application/json'
    -H 'accept: application/json, text/event-stream'
    -H "mcp-protocol-version: $MCP_VERSION" -H "mcp-method: $method")
  [ -z "$name" ] || headers+=(-H "mcp-name: $name")
  curl -sS "${headers[@]}" --data-binary "$body" "$@" "$base/mcp"
}

# Seconds from the instant `$1` to `$2` (`date +%s.%N`), to the millisecond.
seconds() { python3 -I -c 'import sys; print(f"{float(sys.argv[2]) - float(sys.argv[1]):.3f}")' "$1" "$2"; }

# ---------------------------------------------------------------------------
# Clients on the stack's networks
# ---------------------------------------------------------------------------

# `curl` `$2...` from a container of the app image on the network `$1`
# (`bridge` is Docker's default bridge; anything else is the project's
# network of that name), outside cyfr. Prints `IP=<its address>`, then
# what it was asked, then the status line `STATUS=` and the status, or
# `refused` where the connection failed at once (curl's exit 7: nothing
# listens at that address), or `error <exit>` for anything else, a timeout
# among them. The container goes when it ends, so no network it is on
# outlives the request.
from_network() {
  local network="$1"
  shift
  [ "$network" = bridge ] || network="${RUN}_${network}"
  docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-address-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} --network "$network" --entrypoint sh "$IMAGE" -c '
    echo "IP=$(hostname -i | cut -d" " -f1)"
    out="$(curl -sS -o /tmp/body -D /tmp/head -w "%{http_code}" --max-time 5 "$@" 2>&1)"; code=$?
    cat /tmp/head 2>/dev/null; echo; cat /tmp/body 2>/dev/null; echo
    case $code in 0) echo "STATUS=$out" ;; 7) echo "STATUS=refused" ;; *) echo "STATUS=error $code" ;; esac' sh "$@"
}

# The STATUS= of a from_network answer `$1`.
status_of() { printf '%s\n' "$1" | sed -n 's/^STATUS=//p' | tail -1; }
ip_of() { printf '%s\n' "$1" | sed -n 's/^IP=//p' | head -1; }

# The stand-in's authority, which a tailnet client trusts in place of the
# public one a real tailnet's certificates chain to.
standin_ca() {
  local ts
  ts="$(compose ps -q tailscale)"
  [ -n "$ts" ] || fail "no tailscale container runs"
  docker exec "$ts" standin ca >"$WORK/standin-ca.pem" || fail "the stand-in has no authority"
}

# One request from a device on the tailnet, through Serve: `standin fetch`
# `$@` from a container of the stand-in's image on proof-tailnet, trusting
# the stand-in's authority, to the tailscale service's port 443. Prints
# `IP=<its address>`, then fetch's JSON line.
tailnet_fetch() {
  docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-fetch-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} \
    --network "${RUN}_proof-tailnet" -v "$WORK/standin-ca.pem:/ca.pem:ro" "$STANDIN_IMAGE" \
    sh -c 'echo "IP=$(hostname -i | cut -d" " -f1)"; exec standin fetch --ca /ca.pem --connect tailscale:443 "$@"' sh "$@" || true
}
fetched() { printf '%s\n' "$1" | sed -n '/^{/p' | tail -1; }

# The address cyfr's loopback listener is published on.
published() { compose port cyfr "$(env_value CYFR_PORT)"; }

# What a request from the host, curl `$@`, answers, as
# predicates.sh `proxy_publication_holds` reads it: `{"status": <code>}`
# for an HTTP answer, `{"refused": true}` when nothing accepts the
# connection (curl's exit 7), `{"error": <exit>}` for anything else, a
# timeout among them. -g takes an IPv6 publication's brackets literally.
publication_answer() {
  local code status=0
  code="$(curl -gsS -o /dev/null -w '%{http_code}' -m 10 "$@" 2>/dev/null)" || status=$?
  case "$status" in
    0) printf '{"status": %s}\n' "$code" ;;
    7) printf '{"refused": true}\n' ;;
    *) printf '{"error": %d}\n' "$status" ;;
  esac
}

# proof.Caddyfile: the shipped Caddyfile with its one site address given
# the http:// scheme, then held to differ from the shipped file by exactly
# the diff this file's header shows, line for line, before any case runs.
proof_caddyfile() {
  local diff
  python3 -I - "$ROOT/Caddyfile" "$WORK/proof.Caddyfile" <<'PY' || fail "the shipped Caddyfile has no one site address to serve over plain HTTP"
import re, sys
lines = open(sys.argv[1]).read().splitlines(keepends=True)
sites = [i for i, line in enumerate(lines) if re.fullmatch(r"(?!#)\S.* \{\n", line)]
if len(sites) != 1 or lines[sites[0]].startswith("http://"):
    sys.exit(1)
lines[sites[0]] = "http://" + lines[sites[0]]
open(sys.argv[2], "w").write("".join(lines))
PY
  # Readable by caddy's root, which holds no capability to read past a
  # file's mode, as a checkout's Caddyfile is.
  chmod 644 "$WORK/proof.Caddyfile"
  diff="$(python3 -I - "$HERE/run.sh" "$ROOT/Caddyfile" "$WORK/proof.Caddyfile" <<'PY'
import difflib, re, sys
header = []
for line in open(sys.argv[1]).read().splitlines()[1:]:
    if not line.startswith("#"):
        break
    header.append(line)
shown = [l[4:] for l in header if re.match(r"#   [-+](?![-+]{2} )", l)]
shipped = open(sys.argv[2]).read().splitlines()
made = open(sys.argv[3]).read().splitlines()
actual = [l for l in difflib.unified_diff(shipped, made, lineterm="", n=0)
          if l[:1] in "-+" and not l.startswith(("---", "+++"))]
print("\n".join(actual))
sys.exit(0 if shown and actual == shown else 1)
PY
)" || fail "proof.Caddyfile differs from the shipped Caddyfile other than by the diff this file's header shows: $(printf '%s' "$diff" | tr '\n' ';')"
  ok "proof.Caddyfile is the shipped Caddyfile but for: $(printf '%s' "$diff" | tr '\n' ';')"
}

# The proxy listener's port: what compose passes caddy as CYFR_PROXY_PORT,
# .env's or the default, which cyfr reads the same way.
proxy_port() {
  compose config --format json | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["services"]["caddy"]["environment"]["CYFR_PROXY_PORT"])'
}

# ---------------------------------------------------------------------------
# The client address cyfr resolves
# ---------------------------------------------------------------------------

# A probe in the running node: for each request carrying x-proof-mark,
# the address Sanctum.ClientIp resolves for it, recorded as the endpoint's
# telemetry reports the request. Attached again after every start of
# cyfr, whose node it lives in.
probe_attach() {
  local answer
  answer="$(cyfr_rpc '
    if :ets.whereis(:compose_proof_client_ips) == :undefined do
      parent = self()
      spawn(fn ->
        :ets.new(:compose_proof_client_ips, [:named_table, :public, :bag])
        send(parent, :ready)
        Process.sleep(:infinity)
      end)
      receive do
        :ready -> :ok
      after
        5_000 -> raise "the probe table was not made"
      end
    end
    :telemetry.detach("compose-proof-client-ip")
    :ok = :telemetry.attach("compose-proof-client-ip", [:phoenix, :endpoint, :stop], fn _event, _measure, %{conn: conn}, _ ->
      case Plug.Conn.get_req_header(conn, "x-proof-mark") do
        [mark | _] -> :ets.insert(:compose_proof_client_ips, {mark, Sanctum.ClientIp.resolve(conn)})
        [] -> :ok
      end
    end, nil)
    IO.puts("PROBE=ok")' | sed -n 's/^PROBE=//p')"
  [ "$answer" = ok ] || fail "the client-address probe could not be attached to the running node"
}

# The addresses cyfr resolved for the requests marked `$1`, comma-separated.
resolved() {
  cyfr_rpc "IO.puts(\"IPS=\" <> Enum.join(for({_, ip} <- :ets.lookup(:compose_proof_client_ips, \"$1\"), do: ip), \",\"))" |
    sed -n 's/^IPS=//p' | tail -1
}

# A fresh mark for one request, unique without a counter, as each mark is
# taken in a command substitution, a subshell whose count would not last.
mark() { printf 'm%s' "$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"; }

# The value the endpoint sends as Strict-Transport-Security, from its one
# spelling, as tests/proxy-hsts/run.sh reads it.
HSTS="$(sed -n 's/.*"strict-transport-security", "\([^"]*\)".*/\1/p' "$ROOT/apps/cyfr/lib/cyfr_web/plugs/api_security_headers.ex")"
[ -n "$HSTS" ] && [ "$(printf '%s\n' "$HSTS" | wc -l)" -eq 1 ] || fail "no single strict-transport-security value in api_security_headers.ex"

# The Strict-Transport-Security values a response carries, one per line:
# of fetch's JSON answer `$1` (hsts_of), or of the header lines in the
# text `$1` (hsts_in, as curl dumps them).
hsts_of() {
  printf '%s' "$1" | python3 -I -c '
import json, sys
for value in json.load(sys.stdin).get("headers", {}).get("Strict-Transport-Security", []):
    print(value)'
}
hsts_in() {
  printf '%s\n' "$1" | python3 -I -c '
import sys
for line in sys.stdin.read().replace("\r", "").splitlines():
    name, _, value = line.partition(":")
    if name.strip().lower() == "strict-transport-security":
        print(value.strip())'
}

# ---------------------------------------------------------------------------
# The stack's browser addresses
# ---------------------------------------------------------------------------

# The tailnet's auth key the command line reads from a file: the
# stand-in logs a fresh volume in with any key (tests/tailnet-real/run.sh
# is a real tailnet's).
AUTH_KEY_FILE="$WORK/tailnet-auth-key"

# The join container the engine started for this project, once it waits
# for approval (NeedsLogin with a link), within 120 s.
await_join() {
  local join="" closes=$((SECONDS + 120)) state=""
  while [ "$SECONDS" -lt "$closes" ]; do
    join="$(docker ps -q --filter "label=com.cyfr.access.project=$RUN" | head -1)"
    if [ -n "$join" ]; then
      state="$(docker exec "$join" tailscale status --json 2>/dev/null || true)"
      if [ -n "$state" ] && [ "$(jget "$state" BackendState)" = NeedsLogin ] &&
        [[ "$(jget "$state" AuthURL)" == https://* ]]; then
        printf '%s\n' "$join"
        return 0
      fi
    fi
    sleep 0.5
  done
  fail "no join container of the project waited for approval within 120 s"
}

# `cyfr access browser tailnet` with `$1`'s arguments, approved by a person in the
# stand-in as `$2...` (`standin approve`'s and, before it, `standin
# tailnet --https off` when `$2` is `https-off`), its output in
# `$WORK/<log>.log`; the command line's status is the answer's.
tailnet_join() {
  local log="$1" args="$2" https="" join status=0
  shift 2
  if [ "${1:-}" = https-off ]; then
    https=off
    shift
  fi
  # shellcheck disable=SC2086
  cli_run "$log" access browser tailnet $args &
  local pid=$!
  join="$(await_join)"
  # The approval link the command line printed is the one the machine waits at.
  local link
  link="$(jget "$(docker exec "$join" tailscale status --json)" AuthURL)"
  [ -z "$https" ] || docker exec "$join" standin tailnet --https off
  docker exec "$join" standin approve "$@" >/dev/null
  wait "$pid" || status=$?
  grep -qF -- "$link" "$WORK/$log.log" || fail "cyfr access browser tailnet did not print the approval link $link: $(tail -n 20 "$WORK/$log.log")"
  return "$status"
}

# The tailnet machine's name, read from the tailnet state apart from
# .env: its Self.DNSName without the trailing dot. A case that does not
# fix the name a join gives expects the head at this one.
node_name() {
  local name
  name="$(jget "$(docker exec "$(compose ps -q tailscale)" tailscale status --json)" Self DNSName)"
  [[ "$name" == ?*. ]] || fail "the tailnet state names no machine: ${name:-nothing}"
  printf '%s\n' "${name%.}"
}

# The project's whole head, checked (predicates.sh `head_holds`): kind
# `$1` at host `$2` (a fixed fixture's name, or the state's, never .env's),
# every access setting in .env and the running cyfr the head's, a tailnet
# head's node id and name the ones the tailnet state holds, a proxy head's
# publication the default one (no case passes --publish), the head's
# proxy alone running beside cyfr with the shipped file's capabilities and
# options (`capabilities_hold`), the other proxy without a container, and
# cyfr healthy.
expect_head() {
  local kind="$1" host="$2" want profiles node="" dns_name="" public_url="" publish="" head why proxy id state
  [ -n "$host" ] || fail "no host to expect the $kind head at"
  case "$kind" in
    none) want=cyfr profiles='[]' ;;
    domain) want="caddy cyfr" profiles='["domain"]' public_url="https://$host" ;;
    proxy)
      want=cyfr profiles='[]' public_url="https://$host"
      publish="$(proxy_publish)"
      ;;
    tailnet)
      want="cyfr tailscale" profiles='["tailnet"]' public_url="https://$host"
      # The node id and name the tailnet state holds, read apart from .env.
      state="$(docker exec "$(compose ps -q tailscale)" tailscale status --json)"
      node="$(jget "$state" Self ID)"
      dns_name="$(jget "$state" Self DNSName)"
      [ -n "$node" ] && [ "$node" != null ] || fail "the tailnet state names no node"
      ;;
    *) fail "no head of a kind '$kind'" ;;
  esac
  await_healthy
  # The whole head: no case changes the port the first run writes (the shipped
  # default), gives an email, or turns builds on.
  head="$(python3 -I -c '
import json, sys
browser, host, url, node, profiles, publish = sys.argv[1:7]
head = {"browser": browser, "host": host, "port": 4000, "profiles": json.loads(profiles)}
if url:
    head["public_url"] = url
if node:
    head["node_id"] = node
if publish:
    head["publish"] = publish
print(json.dumps(head))' "$kind" "$host" "$public_url" "$node" "$profiles" "$publish")"
  why="$(head_holds "$head" "$WORK/.env" "$(docker inspect -f '{{json .Config.Env}}' "$cyfr_id")" "$(running)" "$node" "$dns_name")" ||
    fail "the project does not run the $kind head at $host: $why"
  for proxy in caddy tailscale; do
    case " $want " in
      *" $proxy "*)
        id="$(compose ps -q "$proxy")"
        why="$(capabilities_hold "$proxy" "$(docker inspect -f '{{json .HostConfig}}' "$id")" "$(docker exec "$id" cat /proc/1/status)" "$CONTAINER_PROFILE")" ||
          fail "the $proxy proxy runs with other privileges than the shipped file's: $why"
        ;;
      *) ! has_container "$proxy" || fail "in $kind the project still has a $proxy container: stopped, but not removed" ;;
    esac
  done
  ok "CYFR runs the $kind head at $host: the whole head in .env and the running cyfr, '$want' runs$([ "$want" = cyfr ] || echo ", its proxy with the shipped file's capabilities"), cyfr is healthy, and no other proxy has a container"
}

# The tailscale container's serve configuration, compact.
serving() { docker exec "$(compose ps -q tailscale)" standin serving; }

# Serve is open for the node `$1`, forwarding to cyfr's proxy listener,
# within 60 s: the engine opens it once the node is validated.
expect_serve_open() {
  local name="$1" port closes=$((SECONDS + 60)) config="" why=""
  port="$(proxy_port)"
  while [ "$SECONDS" -lt "$closes" ]; do
    config="$(serving 2>/dev/null || true)"
    if why="$(serve_config_holds "$config" "$name" "$port")"; then
      ok "Serve holds exactly the engine's configuration for $name, forwarding to cyfr:$port"
      return 0
    fi
    sleep 0.5
  done
  fail "Serve does not hold the engine's configuration for $name within 60 s: $why"
}

# Serve closed for the node `$1`: through the tailnet's path, the node
# answers the control, its PeerAPI at the port its status names, and
# itself refuses 443; a probe that failed otherwise is no closed Serve.
expect_serve_closed() {
  local name="$1" status port control target
  status="$(docker exec "$(compose ps -q tailscale)" tailscale status --json)"
  port="$(jget "$status" Self PeerAPIURL 0)"
  port="${port##*:}"
  [[ "$port" =~ ^[0-9]+$ ]] || fail "the node's status names no PeerAPI URL: $status"
  control="$(fetched "$(docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-peerapi-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} --network "${RUN}_proof-tailnet" "$STANDIN_IMAGE" \
    standin fetch --connect "tailscale:$port" "http://$name/" || true)")"
  [[ "$(jget "$control" status)" =~ ^[0-9]{3}$ ]] || fail "the node's PeerAPI did not answer through the tailnet: ${control:-nothing}"
  target="$(fetched "$(tailnet_fetch "https://$name/api/health")")"
  [ "$(jget "$target" error)" = refused ] || fail "through Serve, https://$name/ was not refused by the node: ${target:-nothing}"
}

# ---------------------------------------------------------------------------
# The project
# ---------------------------------------------------------------------------

project_new() {
  step "the command line and the Tailscale stand-in, built from this tree"
  mkdir -p "$WORK/bin" "$WORK/home"
  # -mod=readonly: the build reads go.mod and go.sum as they are.
  (cd "$ROOT/apps/codex" && CGO_ENABLED=0 go build -mod=readonly -o "$CYFR" .) || fail "the command line did not build"
  "$HERE/tailscale-standin/build.sh" image "$STANDIN_IMAGE"
  ok "built $CYFR and $STANDIN_IMAGE"

  # The first run runs before the compose file is in the folder: this
  # development build then writes the files and keys and starts nothing,
  # so the run's settings are in .env before the first start.
  if update_case; then
    update_releases
    step "the project's directory: the old release's scaffold, as its first run lays it down, the overlay, and the .env cyfr up's first run writes"
    tar -xzf "$RELEASES/$TREE_VERSION/cyfr-scaffold.tar.gz" -C "$WORK" || fail "the old release's scaffold did not extract"
    mv "$WORK/docker-compose.yml" "$WORK/docker-compose.yml.held"
  else
    step "the project's directory: the shipped file, the overlay, the shipped aqua/ as an install lays it down, and the .env cyfr up's first run writes"
    # The person's, as the scaffold's: a folder the compose file binds that
    # is not there is made by Docker as root at the first start.
    cp -R "$ROOT/seed/aqua" "$WORK/aqua"
    cp "$ROOT/apps/locus/keeper/seccomp/keeper.json" "$WORK/keeper.seccomp.json"
    cp "$ROOT/apps/locus/keeper/seccomp/container.json" "$WORK/container.seccomp.json"
    cp "$ROOT/.env.example" "$WORK/.env.example"
  fi
  if [ "$CASE" = enterprise ]; then
    cli_ok init up --enterprise --no-interactive --no-pull
  else
    cli_ok init up --no-interactive --no-pull
  fi
  [ -f "$WORK/.env" ] || fail "cyfr up's first run wrote no .env"
  if update_case; then
    mv "$WORK/docker-compose.yml.held" "$WORK/docker-compose.yml"
    cp "$HERE/compose.yml" "$WORK/docker-compose.override.yml"
    update_overlay
  else
    cp "$ROOT/docker-compose.yml" "$WORK/docker-compose.yml"
    cp "$HERE/compose.yml" "$WORK/docker-compose.override.yml"
  fi
  # The run's own settings: its images, the private host the
  # shutdown case's upstream is, builds off as an operator turns them
  # off, its key empty, and the link off, as `cyfr access link off` leaves
  # it, so nothing of the run reaches a relay (tests/link-proof proves the
  # link against one of its own). A registry, its OCI host and a directory
  # at an address this deployment's egress refuses (loopback, which no
  # private egress target lists), so nothing of the run reaches cyfr.run:
  # the fixture's people are cached here alone and have no name
  # (tests/release-boot/fixture.exs `person`).
  env_set CYFR_REGISTRY_URL 127.0.0.1:9
  env_set CYFR_OCI_REGISTRY_URL 127.0.0.1:9
  env_set CYFR_DIRECTORY_URL http://127.0.0.1:9
  env_set CYFR_LOCUS_BUILDS_KEY ""
  env_set CYFR_LINK
  if [ "$CASE" = shutdown ]; then
    env_set CYFR_PRIVATE_EGRESS_TARGETS "locus,$UPSTREAM_HOST"
  fi
  # The hosting machine's proxy listener at the run's own publication.
  [ "$CASE" != enterprise ] || env_set CYFR_PROXY_PUBLISH "$PROXY_PUBLISH"
  env_set PROOF_APP_IMAGE "$IMAGE"
  env_set PROOF_TAILSCALE_IMAGE "$STANDIN_IMAGE"
  if [ "$CASE" = runtime ]; then
    env_set PROOF_LOCUS_IMAGE "$LOCUS_IMAGE"
    runtime_overlay
  fi
  (umask 077 && printf 'tskey-auth-proof%s\n' "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" >"$AUTH_KEY_FILE")
  ok "wrote $WORK/.env: CYFR_BROWSER=$(env_value CYFR_BROWSER), builds off"
  # Once the project resolves, so a refused copy leaves a project its
  # teardown can take down.
  proof_caddyfile
}

# The runtime case's overlay: the profile of Locus and its guard, which
# keeps them from every other case, replaced by the Locus image the run
# names, so `cyfr up` starts them with every other setting the shipped
# file gives them.
runtime_overlay() {
  python3 -I - "$WORK/docker-compose.override.yml" "$(table service)" "$(table guard)" <<'PY' || fail "the overlay holds no Locus block to lift"
import sys
path = sys.argv[1]
text = open(path).read()
for service in sys.argv[2:]:
    block = f'  {service}:\n    profiles: ["proof-never"]\n'
    assert text.count(block) == 1
    text = text.replace(block, f'  {service}:\n    image: ${{PROOF_LOCUS_IMAGE:?set PROOF_LOCUS_IMAGE}}\n    pull_policy: never\n')
open(path, "w").write(text)
PY
}

# Locus's network exists before cyfr joins it, with IPv6 and the subnet
# the shipped file fixes, as it does in a deployment whose Locus started
# first, or whose cyfr was recreated beside a running Locus, and with IPv6
# on, as the image suites' overlays and a dual-stack deployment have it:
# Docker's port mapping must still land on the default network's address.
# Docker maps a published port to the container's address on an
# IPv6-enabled network ahead of an IPv4-only one, whatever the gateway
# priority, so the shipped default network is dual-stack and cyfr's
# gw_priority on it decides; without both, the port answers nothing here.
islands_first() {
  local network subnet range
  while read -r network subnet range; do
    [ -n "$network" ] || continue
    docker network inspect "${RUN}_${network}" >/dev/null 2>&1 && continue
    docker network create --ipv6 --subnet "$subnet" --ip-range "$range" \
      --label "com.docker.compose.project=$RUN" --label "com.docker.compose.network=$network" \
      --label "com.docker.compose.version=$(docker compose version --short)" "${RUN}_${network}" >/dev/null
    ok "created ${RUN}_${network} first, with IPv6"
  done <<<"$(compose config --format json | python3 -I -c '
import json, sys
project = json.load(sys.stdin)
config = project["networks"][sys.argv[1]]["ipam"]["config"][0]
print(sys.argv[1], config["subnet"], config["ip_range"])' "$(table network)")"
}

# ---------------------------------------------------------------------------
# Seccomp profiles
# ---------------------------------------------------------------------------

# The tracked profiles the scaffold ships beside docker-compose.yml.
KEEPER_PROFILE="$ROOT/apps/locus/keeper/seccomp/keeper.json"
CONTAINER_PROFILE="$ROOT/apps/locus/keeper/seccomp/container.json"

# The probes a container of a service's shape runs (`seccomp_probe`), each
# a static program of its own, laid down once in $WORK/seccomp-probes:
# x86-64 programs that call socket or socketpair with a domain and exit
# with the call's negated return (253 for the descriptor 3 it made, 0 for
# a pair, 1 for EPERM), and 32-bit x86 programs that call
# socketcall(SYS_SOCKET, {domain, SOCK_STREAM, 0}), the way into the
# kernel's socket code whose domain lies behind a pointer no filter reads.
# A domain of 0x100000028 is AF_VSOCK to the kernel, which reads its low
# 32 bits; Docker's own profile compares it whole and lets it by.
seccomp_probes() {
  [ -d "$WORK/seccomp-probes" ] && return
  mkdir -m 755 "$WORK/seccomp-probes"
  python3 -I - "$WORK/seccomp-probes" <<'PY' || fail "the seccomp probes could not be written"
import os, struct, sys

out = sys.argv[1]
SOCK_STREAM, SOCK_RAW = 1, 3


def elf64(code):
    base = 0x400000
    size = 64 + 56 + len(code)
    header = b"\x7fELF\x02\x01\x01\x00" + b"\x00" * 8 + struct.pack(
        "<HHIQQQIHHHHHH", 2, 0x3E, 1, base + 120, 64, 0, 0, 64, 56, 1, 0, 0, 0)
    program = struct.pack("<IIQQQQQQ", 1, 5, 0, base, base, size, size, 0x1000)
    return header + program + code


def socket64(nr, domain, kind):
    # sub rsp, 16; mov r10, rsp (socketpair's sv); mov rdi, domain;
    # mov esi, kind; xor edx, edx; mov eax, nr; syscall; exit(-rax)
    return elf64(b"\x48\x83\xec\x10" b"\x49\x89\xe2" b"\x48\xbf" + struct.pack("<Q", domain) +
                 b"\xbe" + struct.pack("<I", kind) + b"\x31\xd2" b"\xb8" + struct.pack("<I", nr) + b"\x0f\x05" +
                 b"\x48\x89\xc7" b"\x48\xf7\xdf" b"\xb8\x3c\x00\x00\x00" b"\x0f\x05")


def socketcall32(domain):
    base = 0x08048000
    code = (b"\x6a\x00" b"\x6a\x01" b"\x68" + struct.pack("<I", domain) +
            b"\x89\xe1" b"\xbb\x01\x00\x00\x00" b"\xb8\x66\x00\x00\x00" b"\xcd\x80" +
            b"\x89\xc3" b"\xf7\xdb" b"\xb8\x01\x00\x00\x00" b"\xcd\x80")
    size = 52 + 32 + len(code)
    header = b"\x7fELF\x01\x01\x01\x00" + b"\x00" * 8 + struct.pack(
        "<HHIIIIIHHHHHH", 2, 3, 1, base + 84, 52, 0, 0, 52, 32, 1, 40, 0, 0)
    program = struct.pack("<IIIIIIII", 1, 0, base, base, size, size, 5, 0x1000)
    return header + program + code


probes = {
    "socket_unix": socket64(41, 1, SOCK_STREAM),
    "socket_inet": socket64(41, 2, SOCK_STREAM),
    "socket_inet6": socket64(41, 10, SOCK_STREAM),
    "socket_netlink": socket64(41, 16, SOCK_RAW),
    "socket_vsock": socket64(41, 40, SOCK_STREAM),
    "socket_vsock_widened": socket64(41, 0x100000028, SOCK_STREAM),
    "socketpair_unix": socket64(53, 1, SOCK_STREAM),
    "socketpair_vsock_widened": socket64(53, 0x100000028, SOCK_STREAM),
    "socketcall_inet": socketcall32(2),
    "socketcall_vsock": socketcall32(40),
}
for name, program in probes.items():
    path = os.path.join(out, name)
    with open(path, "wb") as f:
        f.write(program)
    os.chmod(path, 0o755)
PY
}

# Holds the running service `$1` to the seccomp profile `$2`, as Docker
# reports it inline, and, when `$3` is `probe`, runs every probe in a
# container of the service's shape: its image, user, capabilities,
# read-only root and security options, that profile among them, with no
# network. Under the container profile a socket of AF_UNIX, AF_INET,
# AF_INET6 and AF_NETLINK and an AF_UNIX pair are made; AF_VSOCK, by its
# number and with the high word set, is refused EPERM, for a socket and a
# pair; and every 32-bit call is killed (SIGSYS, exit 159), so socketcall
# makes no socket of any family. Under Docker's default the widened
# socket is made and the 32-bit socketcall makes an AF_INET socket.
seccomp_holds() {
  local service="$1" profile="$2" probe="${3:-}" id args=() got arch
  id="$(compose ps -q "$service")"
  [ -n "$id" ] || fail "no $service container runs to hold to its seccomp profile"
  docker inspect "$id" >"$WORK/seccomp-$service.inspect" || fail "docker inspect $service failed"
  python3 -I - "$WORK/seccomp-$service.inspect" "$profile" "$WORK/seccomp-$service.json" >"$WORK/seccomp-$service.args" 2>"$WORK/seccomp-$service.why" <<'PY' ||
import json, sys
inspect, profile_path, out = sys.argv[1:]
info = json.load(open(inspect))[0]
host, config = info["HostConfig"], info["Config"]
seccomp = [o.removeprefix("seccomp=") for o in host.get("SecurityOpt") or [] if o.startswith("seccomp=")]
if len(seccomp) != 1:
    sys.exit(f"it runs under Docker's default seccomp profile, not {profile_path}")
if json.loads(seccomp[0]) != json.load(open(profile_path)):
    sys.exit(f"it runs under another seccomp profile than {profile_path}")
open(out, "w").write(seccomp[0])
args = ["--network", "none", "--entrypoint", "sh"]
if config.get("User"):
    args += ["--user", config["User"]]
if host.get("ReadonlyRootfs"):
    args.append("--read-only")
for cap in host.get("CapDrop") or []:
    args += ["--cap-drop", cap]
for cap in host.get("CapAdd") or []:
    args += ["--cap-add", cap]
for option in host.get("SecurityOpt") or []:
    args += ["--security-opt", f"seccomp={out}" if option.startswith("seccomp=") else option]
args.append(config["Image"])
sys.stdout.write("".join(a + "\0" for a in args))
PY
    fail "$service: $(cat "$WORK/seccomp-$service.why")"
  mapfile -d '' -t args <"$WORK/seccomp-$service.args"
  [ "${#args[@]}" -gt 0 ] || fail "$service: no container shape was read"
  ok "$service runs under $profile, as Docker reports it"
  [ "$probe" = probe ] || return 0
  arch="$(docker version --format '{{.Server.Arch}}')"
  if [ "$arch" != amd64 ]; then
    ok "$service: the seccomp probes are x86-64 programs, and this Docker host is $arch: none ran"
    return 0
  fi
  seccomp_probes
  got="$(docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-seccomp-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} \
    --volume "$WORK/seccomp-probes:/cyfr-seccomp-probes:ro" "${args[@]}" \
    -c 'for p in /cyfr-seccomp-probes/*; do "$p"; echo "${p##*/}=$?"; done' 2>&1)" ||
    fail "$service: the probe container did not run: $got"
  python3 -I - "$service" "$got" <<'PY' || fail "$service: the seccomp probes answered otherwise than its profile decides:
$got"
import sys
service, text = sys.argv[1:]
got = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
MADE, PAIR, EPERM, KILLED = "253", "0", "1", "159"
want = {
    "socket_unix": MADE, "socket_inet": MADE, "socket_inet6": MADE, "socket_netlink": MADE,
    "socket_vsock": EPERM, "socket_vsock_widened": EPERM,
    "socketpair_unix": PAIR, "socketpair_vsock_widened": EPERM,
    "socketcall_inet": KILLED, "socketcall_vsock": KILLED,
}
wrong = [f"{name}: exit {got.get(name)}, want {code}" for name, code in want.items() if got.get(name) != code]
for w in wrong:
    print(w)
sys.exit(1 if wrong else 0)
PY
  ok "$service: AF_UNIX, AF_INET, AF_INET6 and AF_NETLINK sockets and an AF_UNIX pair made; AF_VSOCK refused EPERM, with the high word set too; a 32-bit socketcall killed"
}

# ---------------------------------------------------------------------------
# bind
# ---------------------------------------------------------------------------

# The host's own non-loopback IPv4 address, on an interface that is no
# Docker bridge, or nothing.
host_address() {
  ip -4 -o addr show scope global 2>/dev/null |
    awk '$2 !~ /^(docker|br-|veth)/ { split($4, a, "/"); print a[1]; exit }'
}

# The ports the shipped file publishes with kind `$1`, as `docker compose
# config` resolves docker-compose.yml alone with the kind's profile:
# `service host_ip:published:target/protocol` lines, sorted. The proxy
# listener's publication with proxy is the engine's overlay
# (apps/codex/internal/access/compose.go proxyOverlay), never the file's.
shipped_ports() {
  local profile=()
  case "$1" in domain | tailnet) profile=(--profile "$1") ;; esac
  (cd "$WORK" && docker compose --project-name "$RUN-shipped" -f "$WORK/docker-compose.yml" ${profile[@]+"${profile[@]}"} config --format json) |
    python3 -I -c '
import json, sys
for name, s in sorted(json.load(sys.stdin)["services"].items()):
    for p in s.get("ports", []):
        print("%s %s:%s:%s/%s" % (name, p.get("host_ip", ""), p.get("published", ""), p["target"], p.get("protocol", "tcp")))' | sort
}

bind_checks() {
  local kind="$1" config endpoint_address endpoint_network proxy_address host_api_address host_api_port runtime_network
  local port pport publish publication bound answer network gateway address front hostip why
  config="$(compose config --format json)"
  endpoint_address="$(expected "endpoint address in the role table" table endpoint_address)" || exit 1
  endpoint_network="$(expected "endpoint network in the role table" table endpoint_network)" || exit 1
  read -r proxy_address host_api_address host_api_port runtime_network <<<"$(printf '%s' "$config" | python3 -I -c '
import json, sys
cyfr = json.load(sys.stdin)["services"]["cyfr"]
env = cyfr["environment"]
fixed = [(name, net["ipv4_address"]) for name, net in cyfr["networks"].items() if net and net.get("ipv4_address")]
runtime = [name for name, address in fixed if address == env["CYFR_HOST_API_BIND"]]
edge = [address for name, address in fixed if name == "edge"]
assert edge and edge[0] == env["CYFR_PROXY_BIND_ADDRESS"], (edge, env["CYFR_PROXY_BIND_ADDRESS"])
print(env["CYFR_PROXY_BIND_ADDRESS"], env["CYFR_HOST_API_BIND"], env["CYFR_HOST_API_PORT"], runtime[0])
')" || fail "compose does not bind cyfr's proxy listener to its edge address"
  [ "$(printf '%s' "$config" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["services"]["cyfr"]["environment"]["CYFR_BIND_ADDRESS"])')" = "$endpoint_address" ] ||
    fail "compose binds the loopback listener elsewhere than the table's $endpoint_address"
  port="$(env_value CYFR_PORT)"
  pport="$(proxy_port)"
  # The head's publication, which .env names with proxy alone.
  publish="$(env_value CYFR_PROXY_PUBLISH)"

  step "$kind: cyfr holds its fixed addresses"
  for pair in "$endpoint_network=$endpoint_address" "edge=$proxy_address" "$runtime_network=$host_api_address"; do
    address="$(docker inspect "$cyfr_id" --format "{{(index .NetworkSettings.Networks \"${RUN}_${pair%%=*}\").IPAddress}}")"
    [ "$address" = "${pair#*=}" ] || fail "cyfr's ${pair%%=*} address is $address, not ${pair#*=}"
  done
  ok "cyfr is $endpoint_address on $endpoint_network, $proxy_address on edge and $host_api_address on $runtime_network"

  step "$kind: each listener binds its fixed address alone"
  bound="$(listening "$cyfr_id" "$port")"
  [ "$bound" = "$endpoint_address" ] || fail "the loopback listener listens on '$bound', not on $endpoint_address alone"
  ok "the loopback listener listens on $bound:$port alone"
  bound="$(listening "$cyfr_id" "$pport")"
  case "$kind" in
    none)
      [ -z "$bound" ] || fail "in none a proxy listener listens on $bound:$pport"
      ok "in none no proxy listener listens on port $pport"
      ;;
    proxy)
      # The engine's overlay binds it to the loopback listener's address
      # on the default network, where Docker's publication arrives, and
      # not to the edge address, which Caddy and Serve reach.
      [ "$bound" = "$endpoint_address" ] || fail "in proxy the proxy listener listens on '$bound', not on $endpoint_address alone"
      ok "in proxy the proxy listener listens on $bound:$pport alone, the default network's address"
      ;;
    *)
      [ "$bound" = "$proxy_address" ] || fail "the proxy listener listens on '$bound', not on $proxy_address alone"
      ok "the proxy listener listens on $bound:$pport alone"
      ;;
  esac
  bound="$(listening "$cyfr_id" "$host_api_port")"
  [ "$bound" = "$host_api_address" ] || fail "the host API listens on '$bound', not on $host_api_address alone"
  ok "the host API listens on $bound alone"

  step "$kind: the ports published, by docker port, and the shipped file's"
  # The proxy listener's publication (predicates.sh
  # `proxy_publication_holds`): with proxy, a request at the head's
  # publication as a person's proxy forwards one; with any other kind, a
  # connection where this run's proxy head publishes.
  if [ "$kind" = proxy ]; then
    publication="$(publication_answer -H 'host: proof-home.example' -H 'x-forwarded-proto: https' "http://$publish/")"
  else
    publication="$(publication_answer "http://$(proxy_publish)/")"
  fi
  why="$(proxy_publication_holds "$kind" "$publish" "$(docker inspect "$cyfr_id" --format '{{json .NetworkSettings.Ports}}')" \
    "$port" "$pport" "$publication" "$(published | sed 's/.*://')" "$(proxy_publish)")" || fail "in $kind: $why (docker port: $(docker port "$cyfr_id" | tr '\n' ';'))"
  for id in $(docker ps -q --no-trunc --filter "label=com.docker.compose.project=$RUN"); do
    [ "$id" = "$cyfr_id" ] && continue
    service="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$id")"
    answer="$(docker port "$id" || true)"
    case "$service" in
      caddy)
        [ "$(printf '%s\n' "$answer" | sed 's/:[0-9]*$//')" = "80/tcp -> 127.0.0.1" ] ||
          fail "caddy publishes '$answer', not the overlay's loopback port 80 alone"
        ;;
      tailscale)
        [ "$(printf '%s\n' "$answer" | sed 's/:[0-9]*$//')" = "1055/tcp -> 127.0.0.1" ] ||
          fail "tailscale publishes '$answer', not its SOCKS5 port 1055 on loopback alone"
        ;;
      *) [ -z "$answer" ] || fail "$service publishes $answer" ;;
    esac
  done
  ok "docker port: cyfr publishes $port on 127.0.0.1$([ "$kind" = proxy ] && echo " and its proxy listener at $publish, which answered $publication" || echo " alone, nothing answering 127.0.0.1:$pport")$([ "$kind" = domain ] && echo ", caddy port 80 on 127.0.0.1")$([ "$kind" = tailnet ] && echo ", tailscale SOCKS5 port 1055 on 127.0.0.1")"
  answer="$(shipped_ports "$kind")"
  case "$kind" in
    domain) expected="$(printf '%s\n' "caddy :443:443/tcp" "caddy :443:443/udp" "caddy :80:80/tcp" "cyfr 127.0.0.1:$port:$port/tcp" | sort)" ;;
    tailnet) expected="$(printf '%s\n' "cyfr 127.0.0.1:$port:$port/tcp" "tailscale 127.0.0.1:1055:1055/tcp" | sort)" ;;
    *) expected="cyfr 127.0.0.1:$port:$port/tcp" ;;
  esac
  why="$(published_ports_hold "$answer" "$expected")" || fail "in $kind: $why"
  ok "the shipped file publishes in $kind: $(printf '%s' "$answer" | tr '\n' ';')"

  step "$kind: cyfr and the kind's proxy run under the stack's container seccomp profile"
  seccomp_holds cyfr "$CONTAINER_PROFILE" probe
  case "$kind" in
    domain) seccomp_holds caddy "$CONTAINER_PROFILE" probe ;;
    tailnet) seccomp_holds tailscale "$CONTAINER_PROFILE" probe ;;
  esac

  step "$kind: the loopback listener answers the host's loopback, and nothing else"
  curl -fsS -m 10 "http://$(published)/api/health/ready" >"$WORK/ready.json" || fail "GET http://$(published)/api/health/ready did not answer 200"
  ok "GET http://$(published)/api/health/ready -> 200 $(cat "$WORK/ready.json")"
  curl -fsS -m 10 "http://$(published)/api/health" >"$WORK/health.json" || fail "GET http://$(published)/api/health did not answer 200"
  ok "GET http://$(published)/api/health -> 200 $(cat "$WORK/health.json")"
  answer="$(from_network edge "http://$endpoint_address:$port/api/health")"
  case "$(status_of "$answer")" in refused | "error 28") ;; *) fail "the loopback listener answered '$(status_of "$answer")' to a container on the edge network" ;; esac
  answer="$(from_network edge "http://cyfr:$port/api/health")"
  [ "$(status_of "$answer")" = refused ] || fail "cyfr's edge address answered '$(status_of "$answer")' on the loopback listener's port"
  ok "a container on the edge network reaches no loopback listener, at its address or at cyfr's edge address"
  gateway="$(docker network inspect bridge --format '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | awk '{print $1}')"
  answer="$(from_network bridge "http://$endpoint_address:$port/api/health")"
  case "$(status_of "$answer")" in refused | "error 28") ;; *) fail "the loopback listener answered '$(status_of "$answer")' to a container on Docker's default bridge" ;; esac
  answer="$(from_network bridge "http://$gateway:$(published | sed 's/.*://')/api/health")"
  case "$(status_of "$answer")" in refused | "error 28") ;; *) fail "the published port answered '$(status_of "$answer")' at the bridge's gateway $gateway" ;; esac
  ok "a container on Docker's default bridge reaches it neither at its address nor at the published port"
  hostip="$(host_address)"
  if [ -n "$hostip" ]; then
    answer="$(curl -sS -o /dev/null -w '%{http_code}' -m 5 "http://$hostip:$(published | sed 's/.*://')/api/health" 2>&1)" && status=0 || status=$?
    [ "$status" -eq 7 ] || fail "the published port answered '$answer' (curl $status) at the host's address $hostip"
    ok "the host's address $hostip refuses the published port"
  else
    fail "this host has no non-loopback IPv4 address outside Docker's bridges to ask"
  fi

  step "$kind: the proxy listener, from the edge network, and through the proxy"
  # Asked as the proxy forwards a request, for the browser address's host:
  # the proxy listener serves that host alone (CyfrWeb.Ingress).
  answer="$(from_network edge -H "host: $(env_value CYFR_HOST)" "http://cyfr:$pport/api/health")"
  case "$kind" in
    none | proxy)
      [ "$(status_of "$answer")" = refused ] || fail "in $kind the proxy listener's port answered '$(status_of "$answer")' from the edge network"
      ok "in $kind nothing answers the edge network on port $pport"
      ;;
    *)
      [ "$(status_of "$answer")" = 200 ] || fail "the proxy listener answered '$(status_of "$answer")' to the edge network as $(env_value CYFR_HOST), not 200"
      ok "the proxy listener answers the edge network as $(env_value CYFR_HOST): 200"
      # The same request under the container's own name, which is no
      # CYFR's address: refused before anything reads it.
      answer="$(from_network edge "http://cyfr:$pport/api/health")"
      [ "$(status_of "$answer")" = 404 ] || fail "the proxy listener answered '$(status_of "$answer")' to the edge network as cyfr:$pport, not 404"
      ok "the proxy listener refuses the edge network as cyfr:$pport, no CYFR's address: 404"
      ;;
  esac
  case "$kind" in
    domain)
      # The shipped site answers its host's name alone.
      front="$(compose port caddy 80)"
      curl -fsS -m 10 -H "host: $(env_value CYFR_HOST)" "http://$front/api/health/ready" >"$WORK/caddy-ready.json" ||
        fail "GET http://$front/api/health/ready as $(env_value CYFR_HOST) through Caddy did not answer 200"
      ok "GET http://$front/api/health/ready as $(env_value CYFR_HOST) through Caddy -> 200 $(cat "$WORK/caddy-ready.json")"
      ;;
    tailnet)
      standin_ca
      answer="$(fetched "$(tailnet_fetch "https://$(env_value CYFR_HOST)/api/health/ready")")"
      [ "$(jget "$answer" status)" = 200 ] || fail "readiness through Serve at $(env_value CYFR_HOST) answered: $answer"
      ok "GET https://$(env_value CYFR_HOST)/api/health/ready through Serve -> 200"
      ;;
    proxy)
      # The person's own proxy stands outside the stack: readiness at the
      # publication, asked as that proxy forwards.
      curl -fsS -m 10 -H "host: $(env_value CYFR_HOST)" -H 'x-forwarded-proto: https' "http://$publish/api/health/ready" >"$WORK/publish-ready.json" ||
        fail "GET http://$publish/api/health/ready as $(env_value CYFR_HOST) did not answer 200"
      ok "GET http://$publish/api/health/ready as $(env_value CYFR_HOST), at the publication -> 200 $(cat "$WORK/publish-ready.json")"
      ;;
  esac

  step "$kind: no Locus network reaches the loopback listener; the runtime's network reaches the host API"
  for network in $(printf '%s' "$config" | python3 -I -c '
import json, sys
cyfr = json.load(sys.stdin)["services"]["cyfr"]
print(" ".join(name for name in cyfr["networks"] if name not in (sys.argv[1], "edge")))' "$endpoint_network"); do
    answer="$(from_network "$network" "http://cyfr:$port/api/health")"
    [ "$(status_of "$answer")" = refused ] || fail "the loopback listener answered '$(status_of "$answer")' to a container on the $network network"
    ok "the loopback listener refuses a container on the $network network"
  done
  answer="$(from_network "$runtime_network" "http://$host_api_address:$host_api_port/")"
  case "$(status_of "$answer")" in
    [0-9][0-9][0-9]) ok "the host API answers $(status_of "$answer") to a container on the $runtime_network network" ;;
    *) fail "the host API answered '$(status_of "$answer")' to a container on the $runtime_network network" ;;
  esac
}

# `cyfr access browser proxy` with neither CYFR_TRUSTED_PROXY_HOPS nor
# CYFR_TRUSTED_PROXY_CIDRS assigned in .env: it exits 1 with
# access_proxy_trust_missing's sentence, leaves .env as it was and starts
# nothing.
proxy_trust_refused() {
  local status=0
  ! grep -qE '^CYFR_TRUSTED_PROXY_(HOPS|CIDRS)=' "$WORK/.env" ||
    fail "the project's .env states a proxy trust before the refusal it is to show: $(grep -E '^CYFR_TRUSTED_PROXY_' "$WORK/.env" | tr '\n' ' ')"
  cp "$WORK/.env" "$WORK/.env.untrusted"
  cli_run proxy-untrusted access browser proxy --domain proof-home.example --yes || status=$?
  [ "$status" -eq 1 ] || fail "cyfr access browser proxy with no stated trust exited $status, not 1: $(tail -n 10 "$WORK/proxy-untrusted.log")"
  sentence access_proxy_trust_missing "$WORK/proxy-untrusted.log" >/dev/null ||
    fail "cyfr access browser proxy with no stated trust did not say access_proxy_trust_missing's sentence: $(tail -n 10 "$WORK/proxy-untrusted.log")"
  cmp -s "$WORK/.env" "$WORK/.env.untrusted" || fail "the refused switch to proxy changed .env"
  [ -z "$(running)" ] || fail "the refused switch to proxy left '$(running)' running"
  ok "with no stated trust, cyfr access browser proxy exits 1 with access_proxy_trust_missing's sentence, .env unchanged, nothing running"
}

bind_case() {
  local kind name
  for kind in none tailnet domain proxy; do
    step "bind: $kind, switched with the stack stopped, then cyfr up"
    case "$kind" in
      none) ;;
      tailnet)
        cli_ok down down
        cli_ok access-tailnet access browser tailnet --tailscale-auth-key-file "$AUTH_KEY_FILE" --yes
        ;;
      domain)
        cli_ok down down
        cli_ok access-domain access browser domain --domain proof-home.example --yes
        ;;
      proxy)
        cli_ok down down
        proxy_trust_refused
        env_set CYFR_TRUSTED_PROXY_HOPS 1
        cli_ok access-proxy access browser proxy --domain proof-home.example --publish "$(proxy_publish)" --yes
        ;;
    esac
    islands_first
    cli_ok "up-$kind" up
    case "$kind" in
      none) expect_head none localhost ;;
      tailnet)
        name="$(node_name)"
        [[ "$name" == *.proof.ts.net ]] || fail "the joined node's name is ${name:-none}"
        expect_head tailnet "$name"
        expect_serve_open "$name"
        ;;
      domain) expect_head domain proof-home.example ;;
      proxy) expect_head proxy proof-home.example ;;
    esac
    bind_checks "$kind"
  done
}

# ---------------------------------------------------------------------------
# modes
# ---------------------------------------------------------------------------

# The person modes signs in, the API key they make on the API Keys page's
# path for /mcp, and the MCP protocol version /mcp speaks.
sign_in() {
  local signed_in token key
  signed_in="$(cyfr_fixture person compose-proof-modes)"
  token="$(jget "$signed_in" token)"
  [ -n "$token" ] && [ "$token" != null ] || fail "the release fixture signed nobody in: '$signed_in'"
  # The person's athanor, by the route segment its pages are under.
  SEGMENT="$(jget "$signed_in" segment)"
  [ -n "$SEGMENT" ] && [ "$SEGMENT" != null ] || fail "the release fixture named no athanor for the person: '$signed_in'"
  key="$(jget "$(cyfr_fixture key "$token" compose-proof-modes)" key)"
  [ -n "$key" ] && [ "$key" != null ] || fail "the release fixture made no API key for the person"
  (umask 077 && printf '%s\n' "$key" >"$WORK/key" && printf 'authorization: Bearer %s\n' "$key" >"$WORK/key.headers")
  MCP_VERSION="$(cyfr_rpc 'IO.puts("VERSION=" <> Prima.MCP.Protocol.version())' | sed -n 's/^VERSION=//p')"
  [ -n "$MCP_VERSION" ] || fail "cyfr named no MCP protocol version"
  docker cp "$ROOT/tests/browser/session.exs" "$cyfr_id:/tmp/session.exs" >/dev/null
  COOKIE="$(cyfr_rpc "{answer, _} = Code.eval_file(\"/tmp/session.exs\"); IO.puts(answer.([\"$token\"]))" | sed -n 's/^COOKIE=//p' | tail -1)"
  [ -n "$COOKIE" ] || fail "the release minted no session cookie"
  (umask 077 && printf 'cookie: _cyfr_key=%s\n' "$COOKIE" >"$WORK/cookie.headers")
  ok "compose-proof-modes is signed in; /mcp speaks $MCP_VERSION"
}

# The person modes signs in again at the browser address the last switch
# gave: the session cookie the browser address's page checks carry, as
# sign_in's is the private address's.
browser_sign_in() {
  local signed_in token
  signed_in="$(cyfr_fixture person compose-proof-modes proxy)"
  token="$(jget "$signed_in" token)"
  [ -n "$token" ] && [ "$token" != null ] || fail "the release fixture signed nobody in at the browser address: '$signed_in'"
  docker cp "$ROOT/tests/browser/session.exs" "$cyfr_id:/tmp/session.exs" >/dev/null
  BROWSER_COOKIE="$(cyfr_rpc "{answer, _} = Code.eval_file(\"/tmp/session.exs\"); IO.puts(answer.([\"$token\"]))" | sed -n 's/^COOKIE=//p' | tail -1)"
  [ -n "$BROWSER_COOKIE" ] || fail "the release minted no session cookie at the browser address"
}

# Forged forwarding and identity headers change neither the answer nor
# the address cyfr resolves, for the probe `$2` (a request that takes a
# mark and extra headers) on the path named `$1`: the address is not the
# forged one, and the same with the forged headers as without.
FORGED_FOR=203.0.113.9
forged() {
  local what="$1" ask="$2" plain forged_answer m1 m2 got
  m1="$(mark)" m2="$(mark)"
  plain="$("$ask" "$m1")"
  forged_answer="$("$ask" "$m2" "X-Forwarded-For: $FORGED_FOR" "Tailscale-User-Login: admin@evil.example" "Tailscale-User-Name: Forged")"
  same_answer "$what" "$plain" "$forged_answer"
  got="$(resolved "$m2")"
  [ -n "$got" ] || fail "$what: cyfr recorded no client address for the request"
  [ "$got" != "$FORGED_FOR" ] || fail "$what: cyfr resolved the forged X-Forwarded-For $FORGED_FOR"
  [ "$(resolved "$m1")" = "$got" ] || fail "$what: the address cyfr resolved changed with forged headers: $(resolved "$m1") and $got"
  ok "$what: forged X-Forwarded-For and Tailscale-User-* change nothing; cyfr resolves the peer, $got"
}

# The probe answers `$2` and `$3` of `$1` are both the person's tools/list
# answered (200), and the same: a probe that failed is no answer.
same_answer() {
  local what="$1" a b
  a="$(answer_of "$2")" || fail "$what: the plain probe got no answer: $(printf '%s' "$2" | tail -n 5)"
  b="$(answer_of "$3")" || fail "$what: the forged probe got no answer: $(printf '%s' "$3" | tail -n 5)"
  [ "${a%% *}" = 200 ] || fail "$what: the plain request answered ${a%% *}, not 200"
  [ "$a" = "$b" ] || fail "$what: forged headers changed the answer from $a to $b"
}

# A request's answer as the authority it got: the status and a digest of
# the body.
answer_of() {
  printf '%s\n' "$1" | python3 -I -c '
import hashlib, json, sys
text = sys.stdin.read().replace("\r", "")
lines = text.splitlines()
status = [l[len("STATUS="):] for l in lines if l.startswith("STATUS=")]
if not status:
    answer = json.loads([l for l in lines if l.startswith("{")][-1])
    print(answer.get("status", answer.get("error")), hashlib.sha256(answer.get("body", "").encode()).hexdigest()[:16])
    sys.exit(0)
body = text.split("\n\n", 1)[1].rsplit("STATUS=", 1)[0] if "\n\n" in text else ""
print(status[-1], hashlib.sha256(body.strip().encode()).hexdigest()[:16])'
}

# The MCP request every authority probe sends: the person's tools/list.
mcp_list_body() { mcp_body tools/list '{}' "$MCP_VERSION"; }

# Probes, each `$1` the mark and `$2...` extra headers.
probe_loopback() {
  local m="$1" args=() h
  shift
  for h in "$@"; do args+=(-H "$h"); done
  curl -sS -o "$WORK/probe.body" -D "$WORK/probe.head" -w 'STATUS=%{http_code}' -m 10 \
    -H "x-proof-mark: $m" -H @"$WORK/key.headers" -H 'content-type: application/json' \
    -H 'accept: application/json, text/event-stream' -H "mcp-protocol-version: $MCP_VERSION" -H 'mcp-method: tools/list' \
    ${args[@]+"${args[@]}"} --data-binary "$(mcp_list_body)" "http://$(published)/mcp" >"$WORK/probe.status" || true
  printf '%s\n\n%s\n%s\n' "$(cat "$WORK/probe.head")" "$(cat "$WORK/probe.body")" "$(cat "$WORK/probe.status")"
}
probe_edge() {
  local m="$1" args=() h
  shift
  for h in "$@"; do args+=(-H "$h"); done
  from_network edge -H "x-proof-mark: $m" -H "host: $(env_value CYFR_HOST)" -H "authorization: Bearer $(cat "$WORK/key")" -H 'content-type: application/json' \
    -H 'accept: application/json, text/event-stream' -H "mcp-protocol-version: $MCP_VERSION" -H 'mcp-method: tools/list' \
    ${args[@]+"${args[@]}"} --data-binary "$(mcp_list_body)" "http://cyfr:$PROBE_PORT/mcp"
}
probe_caddy() {
  local m="$1" args=() h
  shift
  for h in "$@"; do args+=(-H "$h"); done
  from_network edge -H "x-proof-mark: $m" -H "host: $(env_value CYFR_HOST)" -H "authorization: Bearer $(cat "$WORK/key")" \
    -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' -H "mcp-protocol-version: $MCP_VERSION" \
    -H 'mcp-method: tools/list' ${args[@]+"${args[@]}"} --data-binary "$(mcp_list_body)" "http://caddy:80/mcp"
}
probe_serve() {
  local m="$1" args=() h
  shift
  for h in "$@"; do args+=(--header "$h"); done
  tailnet_fetch --method POST --header "x-proof-mark: $m" --header "authorization: Bearer $(cat "$WORK/key")" \
    --header 'content-type: application/json' --header 'accept: application/json, text/event-stream' \
    --header "mcp-protocol-version: $MCP_VERSION" --header 'mcp-method: tools/list' --body "$(mcp_list_body)" \
    ${args[@]+"${args[@]}"} "https://$(env_value CYFR_HOST)/mcp"
}

# The forged-header checks of kind `$1`, on both listeners and through its
# proxy.
forged_checks() {
  local kind="$1" private unsigned signed plain forged_answer why
  probe_attach
  PROBE_PORT="$(proxy_port)"
  browser_sign_in
  # A session is good only at the address it was made at: at the loopback
  # listener under the private address, / is the person's desktop with the
  # private address's cookie and sends to /login without it, so the cookie
  # is live; at the proxy listener it opens no page.
  private="$(cyfr_rpc '[instance] = Cyfr.Instances.open_instances(); IO.puts("PRIVATE=" <> Sanctum.private_address(instance))' | sed -n 's/^PRIVATE=//p' | tail -1)"
  [ -n "$private" ] || fail "$kind: cyfr named no private address (Sanctum.private_address/1)"
  unsigned="$(private_page "$private")"
  signed="$(private_page "$private" -H @"$WORK/cookie.headers")"
  why="$(cookie_holds "$unsigned" "$signed" "$SEGMENT")" ||
    fail "$kind, the private address's session cookie at the loopback listener, at $private: $why"
  plain="$(private_cookie_at_proxy page "")"
  forged_answer="$(private_cookie_at_proxy page "" "${FORGED_IDENTITY[@]}")"
  why="$(anonymous_refused page "$plain" "$forged_answer")" ||
    fail "$kind, the private address's session cookie at the proxy listener: $why"
  ok "$kind: the private address's session cookie opens $SEGMENT's desktop at $private on the loopback listener and is sent to /login at the proxy listener"
  forged "$kind, the loopback listener" probe_loopback
  # Each probe from a container runs a container of its own, whose address
  # its answer names (IP=).
  forged_peer "$kind, the proxy listener from an untrusted peer on edge" probe_edge
  case "$kind" in
    domain)
      forged_peer "$kind, through Caddy" probe_caddy
      anonymous_pairs "$kind, through Caddy" anonymous_caddy
      ;;
    tailnet)
      forged_peer "$kind, through Serve" probe_serve
      anonymous_pairs "$kind, through Serve" anonymous_serve
      ;;
  esac
}

# Every forwarding and identity header a client could squat, each with an
# attacker's value: the identity headers the pinned serve.go deletes or
# sets, and the forwarding headers a proxy replaces.
FORGED_IDENTITY=(
  "X-Forwarded-For: 203.0.113.9" "X-Forwarded-Proto: https" "X-Forwarded-Host: evil.example"
  "Forwarded: for=198.51.100.1" "Tailscale-User-Login: operator@example.com" "Tailscale-User-Name: Operator"
  "Tailscale-User-Profile-Pic: https://evil.example/p.png" "Tailscale-Funnel-Request: ?1"
  "Tailscale-Headers-Info: https://evil.example/info" 'Tailscale-App-Capabilities: {"evil.example/cap":[{}]}'
)

# Anonymous requests through kind `$1`'s proxy, the probe `$2` (`$2 mcp|page
# REQUEST [header...]`, REQUEST the JSON-RPC body of an mcp request):
# MCP's subscriptions/listen, which opens a stream to an authenticated
# caller alone (tools/list is discovery, which an anonymous caller is
# answered), and the home's root page, each with no credential, and each
# again with every header FORGED_IDENTITY names, the person's own login
# among them; each, with the headers and without, must be refused exactly
# as the home refuses an anonymous request of its kind (predicates.sh
# `anonymous_refused`: the page to /login, MCP's 401 with the auth error
# for that request), so no forged identity header authenticates anyone.
anonymous_pairs() {
  local what="$1" ask="$2" kind request plain forged_answer why
  for kind in mcp page; do
    request=""
    [ "$kind" != mcp ] || request="$(mcp_body subscriptions/listen '{}' "$MCP_VERSION")"
    plain="$("$ask" "$kind" "$request")"
    forged_answer="$("$ask" "$kind" "$request" "${FORGED_IDENTITY[@]}")"
    why="$(anonymous_refused "$kind" "$plain" "$forged_answer" "$request")" || fail "$what, an anonymous $kind request: $why"
  done
  ok "$what: an anonymous MCP request is refused 401 with the auth error and a page request sent to /login, with forged identity headers as without"
}
# The home's root page at the loopback listener from the host, asked for
# at the private address `$1` (a page asked for under any other name is
# sent there first, CyfrWeb.Plugs.PrivateName), with curl options
# `$2...`, as predicates.sh `cookie_holds` reads an answer: `standin
# fetch` JSON of its status, Location and body.
private_page() {
  local private="$1" authority
  shift
  authority="${private#http://}"
  case "$authority" in *:*) ;; *) authority="$authority:80" ;; esac
  curl -sS -m 10 -o "$WORK/page.body" -D "$WORK/page.head" -w '%{http_code}' \
    --connect-to "$authority:$(published)" "$@" "$private/" >"$WORK/page.status" 2>/dev/null || true
  python3 -I - "$WORK/page.status" "$WORK/page.head" "$WORK/page.body" <<'PY'
import json, sys
status, head, body = (open(path, errors="replace").read() for path in sys.argv[1:4])
if not status.isdigit() or status == "000":
    sys.exit(print(json.dumps({"error": status})))
location = [l.split(":", 1)[1].strip() for l in head.splitlines() if l.lower().startswith("location:")]
print(json.dumps({"status": int(status), "headers": {"Location": location} if location else {}, "body": body}))
PY
}
# The home's root page at the proxy listener from the edge network, with
# the private address's session cookie (sign_in's) and headers `$3...`,
# in anonymous_pairs' probe form.
private_cookie_at_proxy() {
  local args=() h
  shift 2
  for h in "$@"; do args+=(-H "$h"); done
  from_network edge -H "host: $(env_value CYFR_HOST)" -H "cookie: _cyfr_key=$COOKIE" \
    ${args[@]+"${args[@]}"} "http://cyfr:$PROBE_PORT/"
}
anonymous_caddy() {
  local kind="$1" request="$2" args=() h
  shift 2
  for h in "$@"; do args+=(-H "$h"); done
  case "$kind" in
    mcp)
      from_network edge -H "host: $(env_value CYFR_HOST)" -H 'content-type: application/json' \
        -H 'accept: application/json, text/event-stream' -H "mcp-protocol-version: $MCP_VERSION" -H 'mcp-method: subscriptions/listen' \
        ${args[@]+"${args[@]}"} --data-binary "$request" "http://caddy:80/mcp"
      ;;
    page) from_network edge -H "host: $(env_value CYFR_HOST)" ${args[@]+"${args[@]}"} "http://caddy:80/" ;;
  esac
}
anonymous_serve() {
  local kind="$1" request="$2" args=() h
  shift 2
  for h in "$@"; do args+=(--header "$h"); done
  case "$kind" in
    mcp)
      tailnet_fetch --method POST --header 'content-type: application/json' --header 'accept: application/json, text/event-stream' \
        --header "mcp-protocol-version: $MCP_VERSION" --header 'mcp-method: subscriptions/listen' --body "$request" \
        ${args[@]+"${args[@]}"} "https://$(env_value CYFR_HOST)/mcp"
      ;;
    page) tailnet_fetch ${args[@]+"${args[@]}"} "https://$(env_value CYFR_HOST)/" ;;
  esac
}

# As forged, the address cyfr must resolve the client's own, which the
# probe's answer names (IP=).
forged_peer() {
  local what="$1" ask="$2" m1 m2 plain forged_answer got client plain_client
  m1="$(mark)" m2="$(mark)"
  plain="$("$ask" "$m1")"
  forged_answer="$("$ask" "$m2" "X-Forwarded-For: $FORGED_FOR" "Tailscale-User-Login: admin@evil.example" "Tailscale-User-Name: Forged")"
  client="$(expected "client address of the forged probe" ip_of "$forged_answer")" || exit 1
  plain_client="$(expected "client address of the plain probe" ip_of "$plain")" || exit 1
  same_answer "$what" "$plain" "$forged_answer"
  got="$(resolved "$m2")"
  [ "$got" = "$client" ] || fail "$what: cyfr resolved '${got:-nothing}', not the client's $client"
  [ "$(resolved "$m1")" = "$plain_client" ] || fail "$what: cyfr resolved '$(resolved "$m1")' for the plain request, not its client $plain_client"
  ok "$what: forged X-Forwarded-For and Tailscale-User-* change nothing; cyfr resolves the client, $got"
}

# Tailnet's HSTS: the endpoint's value on the proxy listener's answers for
# the node's name, success, error and refusal alike; a loopback Host there
# is no CYFR's and is refused 404; and none on the loopback listener.
hsts_checks() {
  local name answer values
  name="$(env_value CYFR_HOST)"
  for path in /api/health /proof-no-such-route; do
    answer="$(fetched "$(tailnet_fetch "https://$name$path")")"
    values="$(hsts_of "$answer")"
    [ "$values" = "$HSTS" ] || fail "through Serve, $name$path ($(jget "$answer" status)) carries Strict-Transport-Security '${values:-none}', not the endpoint's '$HSTS' once"
    ok "through Serve, $path answers $(jget "$answer" status) with the endpoint's HSTS"
  done
  # A credential cyfr refuses before it reads the request: 401, with its
  # challenge.
  answer="$(fetched "$(tailnet_fetch --method POST --header 'content-type: application/json' \
    --header 'accept: application/json, text/event-stream' --header "mcp-protocol-version: $MCP_VERSION" \
    --header 'authorization: Bearer proof-refused-credential' \
    --header 'mcp-method: tools/list' --body "$(mcp_list_body)" "https://$name/mcp")")"
  [ "$(jget "$answer" status)" = 401 ] || fail "a POST /mcp with a refused credential through Serve answered $(jget "$answer" status), not 401"
  [ "$(hsts_of "$answer")" = "$HSTS" ] || fail "the refusal through Serve carries Strict-Transport-Security '$(hsts_of "$answer")'"
  ok "through Serve, a refused POST /mcp answers 401 with the endpoint's HSTS"
  # A host that is not the browser address's is no CYFR's on the proxy
  # listener, the loopback names among them: refused before anything
  # reads the request (CyfrWeb.Ingress).
  for host in localhost 127.0.0.1 LocalHost; do
    answer="$(fetched "$(tailnet_fetch --host "$host" "https://$name/api/health")")"
    [ "$(jget "$answer" status)" = 404 ] || fail "through Serve with Host $host, /api/health answered '${answer:-nothing}', not 404"
  done
  ok "through Serve with a loopback Host (localhost, 127.0.0.1, LocalHost), 404"
  answer="$(from_network edge -H "host: $name" "http://cyfr:$(proxy_port)/api/health")"
  [ "$(hsts_in "$answer")" = "$HSTS" ] || fail "the proxy listener from edge, as $name, carries Strict-Transport-Security '$(hsts_in "$answer")'"
  answer="$(from_network edge -H "host: localhost" "http://cyfr:$(proxy_port)/api/health")"
  [ "$(status_of "$answer")" = 404 ] || fail "the proxy listener from edge, as localhost, answered '$(status_of "$answer")', not 404"
  ok "the proxy listener itself: HSTS for $name, 404 for localhost"
  local code
  for host in "$name" localhost; do
    rm -f "$WORK/lo.head"
    code="$(curl -sS -o /dev/null -D "$WORK/lo.head" -w '%{http_code}' -m 10 -H "host: $host" "http://$(published)/api/health")" ||
      fail "the loopback listener, as $host, gave no answer"
    [ "$code" = 200 ] || fail "the loopback listener, as $host, answered $code, not 200"
    [ -z "$(hsts_in "$(cat "$WORK/lo.head")")" ] || fail "the loopback listener, as $host, carries Strict-Transport-Security"
  done
  ok "the loopback listener answers 200 with no HSTS, as $name or localhost"
}

# The home at its ts.net name: the origin, MCP, the LiveView socket and
# the session cookie.
tsnet_checks() {
  local name origin answer signed unsigned key why
  name="$(env_value CYFR_HOST)"
  origin="$(cyfr_rpc '[instance] = Cyfr.Instances.open_instances(); IO.puts("ORIGIN=" <> Sanctum.address(instance, :proxy))' | sed -n 's/^ORIGIN=//p' | tail -1)"
  [ "$origin" = "https://$name" ] || fail "the proxy listener's address (Sanctum.address(instance, :proxy)) is '$origin', not https://$name"
  ok "the home's browser address is https://$name"
  answer="$(fetched "$(probe_serve "$(mark)" "origin: https://$name")")"
  [ "$(jget "$answer" status)" = 200 ] || fail "MCP at https://$name refused its own origin: $answer"
  answer="$(fetched "$(probe_serve "$(mark)" "origin: https://evil.example")")"
  [ "$(jget "$answer" status)" = 403 ] || fail "MCP at https://$name admitted the origin https://evil.example: $(jget "$answer" status)"
  ok "MCP at https://$name admits its own origin (200) and refuses another (403)"
  key="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n' | python3 -I -c 'import base64, sys; print(base64.b64encode(bytes.fromhex(sys.stdin.read().strip())).decode())')"
  for o in "https://$name=101" "https://evil.example=403"; do
    answer="$(fetched "$(tailnet_fetch --header "origin: ${o%=*}" --header 'connection: Upgrade' --header 'upgrade: websocket' \
      --header 'sec-websocket-version: 13' --header "sec-websocket-key: $key" "https://$name/live/websocket?vsn=2.0.0")")"
    [ "$(jget "$answer" status)" = "${o##*=}" ] || fail "the LiveView socket at https://$name with Origin ${o%=*} answered $(jget "$answer" status), not ${o##*=}"
  done
  ok "the LiveView socket at https://$name upgrades for its own origin (101) and refuses another (403)"
  unsigned="$(fetched "$(tailnet_fetch "https://$name/")")"
  signed="$(fetched "$(tailnet_fetch --header "cookie: _cyfr_key=$BROWSER_COOKIE" "https://$name/")")"
  why="$(cookie_holds "$unsigned" "$signed" "$SEGMENT")" || fail "at https://$name the session cookie is not the fixture person's: $why"
  ok "the session cookie is honoured at https://$name: without it / sends to /login, with it / is $SEGMENT's shell"
}

# `cyfr up` refused before anything starts: the stack is down, the
# command line answers non-zero with refusal `$2` (its slots `$3...`),
# and still nothing of the project runs. `$1` names the case.
refused_before_start() {
  local what="$1" code="$2" status=0
  shift 2
  cli_run "refused-up" up || status=$?
  [ "$status" -ne 0 ] || fail "$what: cyfr up started the stack"
  sentence "$code" "$WORK/refused-up.log" "$@" >/dev/null ||
    fail "$what: cyfr up did not say $code's sentence: $(tail -n 10 "$WORK/refused-up.log")"
  [ -z "$(running)" ] || fail "$what: the project runs '$(running)' after the refusal"
  ok "$what: cyfr up refuses with $code's sentence, and nothing runs"
}

modes_case() {
  local m sentence_text name
  step "modes: no browser address, builds off, up"
  cli_ok up-none up
  expect_head none localhost
  sign_in

  step "modes: COMPOSE_PROFILES=domain,tailnet in the command line's environment starts neither proxy"
  cli_ok down down
  [ -z "$(running)" ] || fail "cyfr down left '$(running)' running"
  cli_ok up-profiles COMPOSE_PROFILES=domain,tailnet up
  expect_head none localhost
  ok "with COMPOSE_PROFILES=domain,tailnet in its environment, cyfr up started cyfr alone"

  step "modes: what cyfr up refuses before anything starts"
  cli_ok down down
  env_set COMPOSE_PROFILES domain,tailnet
  refused_before_start "COMPOSE_PROFILES in .env" compose_env_refused key=COMPOSE_PROFILES
  env_set COMPOSE_PROFILES
  env_set CYFR_HOST cyfr.example.com
  refused_before_start "a .env with no browser address naming another host" access_none_mismatch key=CYFR_HOST value=cyfr.example.com
  sentence_text="$(expected "boot sentence 'none with a host'" boot_sentence 'none with a host')" || exit 1
  grep -qF -- "$sentence_text" "$WORK/refused-up.log" || fail "cyfr up's sentence is not the boot's own"
  env_set CYFR_HOST localhost

  step "modes: a .env with no kind is a first run not finished: cyfr up records none and starts"
  env_set CYFR_BROWSER
  cli_ok up-no-kind up
  expect_head none localhost

  step "modes: every ordered pair of none, tailnet and domain, running"
  # none -> domain -> tailnet -> none -> tailnet -> domain -> none
  for m in domain tailnet none tailnet domain none; do
    step "modes: switch to $m"
    case "$m" in
      none) cli_ok "to-$m" access browser none --yes ;;
      domain) cli_ok "to-$m" access browser domain --domain proof-home.example --yes ;;
      tailnet)
        if [ -z "${JOINED:-}" ]; then
          tailnet_join "to-$m" "--yes" || fail "cyfr access browser tailnet, approved, exited non-zero: $(tail -n 20 "$WORK/to-$m.log")"
          JOINED="$(env_value CYFR_TAILNET_NODE_ID)"
        else
          cli_ok "to-$m" access browser tailnet --yes
          [ "$(env_value CYFR_TAILNET_NODE_ID)" = "$JOINED" ] ||
            fail "the second switch to tailnet named the node $(env_value CYFR_TAILNET_NODE_ID), not the machine already joined, $JOINED"
        fi
        ;;
    esac
    case "$m" in
      none)
        expect_head none localhost
        ;;
      domain)
        expect_head domain proof-home.example
        forged_checks domain
        answer="$(from_network edge -H "host: proof-home.example" "http://cyfr:$(proxy_port)/api/health")"
        [ "$(status_of "$answer")" = 200 ] && [ -z "$(hsts_in "$answer")" ] ||
          fail "in domain the proxy listener as proof-home.example answered '$(status_of "$answer")' with Strict-Transport-Security '$(hsts_in "$answer")'"
        answer="$(from_network edge -H "host: proof-home.example" "http://caddy:80/api/health")"
        [ "$(hsts_in "$answer")" = "$HSTS" ] || fail "through Caddy the answer carries Strict-Transport-Security '$(hsts_in "$answer" | tr '\n' ';')', not the shipped site's '$HSTS' once"
        ok "in domain the endpoint sends no HSTS of its own, and through Caddy the answer carries the shipped site's one value"
        ;;
      tailnet)
        name="$(node_name)"
        expect_head tailnet "$name"
        expect_serve_open "$name"
        standin_ca
        forged_checks tailnet
        hsts_checks
        tsnet_checks
        ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# interrupt
# ---------------------------------------------------------------------------

FAULTS="$WORK/faults"

# A docker on the command line's PATH ahead of the real one: it runs every
# call as the real one does, except that while $FAULTS/pause-up exists the
# first compose call that starts services (`up`) stops itself before it
# runs, writing its pid to $FAULTS/paused, and $FAULTS/pause-stop does the
# same for the first call that stops or removes them (`stop`, `rm`,
# `down`, `kill`, through compose or not); while $FAULTS/fail-stop
# exists every such call fails without running; $FAULTS/fail-up makes
# the first such `up` fail once it has run, every stop after it failing;
# $FAULTS/pause-slots stops the first call that reads the live slots
# offline (cyfr update's re-read after its stop). While
# $FAULTS/release-pulls exists, every call is recorded in $FAULTS/calls,
# one line of its arguments each, and a `docker pull REF` whose REF is a
# line of that file, one of the update cases' two candidate images by
# digest (on no registry), answers from the image store; every other pull
# reaches its registry.
shim_install() {
  mkdir -p "$WORK/shim" "$FAULTS"
  cat >"$WORK/shim/docker" <<SH
#!/usr/bin/env bash
stops() { printf '%s\n' "\$@" | grep -qxE 'stop|rm|down|kill'; }
pause() {
  mv "$FAULTS/pause-\$1" "$FAULTS/pausing.\$\$" 2>/dev/null || return 0
  echo "\$\$" >"$FAULTS/paused"
  kill -STOP "\$\$"
}
if [ "\${1:-}" = compose ] && printf '%s\n' "\$@" | grep -qx up; then
  pause up
  if mv "$FAULTS/fail-up" "$FAULTS/failing.\$\$" 2>/dev/null; then
    "$REAL_DOCKER" "\$@"
    : >"$FAULTS/fail-stop"
    echo "docker (the proof's): this up fails once it has run, as the run asked" >&2
    exit 1
  fi
fi
if [ -e "$FAULTS/release-pulls" ]; then
  printf '%s\n' "\$*" >>"$FAULTS/calls"
  if [ "\$#" -eq 2 ] && [ "\$1" = pull ] && grep -qxF -- "\$2" "$FAULTS/release-pulls"; then
    "$REAL_DOCKER" image inspect "\$2" >/dev/null || exit 1
    echo "docker (the proof's): \$2 is in the image store by that digest"
    exit 0
  fi
fi
if printf '%s\n' "\$@" | grep -q CYFR_LIVE_SLOTS; then
  pause slots
fi
if stops "\$@"; then
  pause stop
  if [ -e "$FAULTS/fail-stop" ]; then
    echo "docker (the proof's): this call fails, as the run asked" >&2
    exit 1
  fi
fi
exec "$REAL_DOCKER" "\$@"
SH
  chmod +x "$WORK/shim/docker"
  CLI_PATH="$WORK/shim:$PATH"
}

# The paused docker call's pid, once it has stopped itself, within 120 s.
await_paused() {
  local closes=$((SECONDS + 120)) pid
  while [ "$SECONDS" -lt "$closes" ]; do
    pid="$(cat "$FAULTS/paused" 2>/dev/null || true)"
    if [ -n "$pid" ] && [ "$(ps -o stat= -p "$pid" 2>/dev/null | cut -c1)" = T ]; then
      printf '%s\n' "$pid"
      return 0
    fi
    sleep 0.2
  done
  fail "no docker call paused within 120 s"
}

# The journal's field `$1`, or nothing when no operation is unfinished.
journal() {
  [ -f "$WORK/.cyfr/journal.json" ] || return 0
  jget "$(cat "$WORK/.cyfr/journal.json")" "$1"
}

# An uncertain operation's journal holds both its heads, and every
# materialized file it names is in the project: `$1` `some` when it must
# name one, `any` when it may name none (a stop that failed before
# anything was started from a materialized file).
uncertain_kept() {
  python3 -I - "$WORK" "$1" <<'PY' || fail "the uncertain journal does not keep what recovery reads: $(cat "$WORK/.cyfr/journal.json")"
import json, os, sys
work, need = sys.argv[1], sys.argv[2]
j = json.load(open(os.path.join(work, ".cyfr", "journal.json")))
files = j.get("files") or []
assert j.get("old_head") and j.get("new_head"), "heads"
assert need == "any" or files, "no file named"
assert all(os.path.isfile(os.path.join(work, f)) for f in files), files
PY
}

# Converged: no journal, no materialized configuration, the receipt of
# request `$1`, and one coherent head running, `$2` or `$3`'s.
converged() {
  local id="$1" kind
  [ ! -e "$WORK/.cyfr/journal.json" ] || fail "an operation is still unfinished: $(cat "$WORK/.cyfr/journal.json")"
  ! compgen -G "$WORK/.cyfr/compose.resolved.*" >/dev/null || fail "materialized configurations are left: $(ls "$WORK/.cyfr")"
  [ -f "$WORK/.cyfr/receipts/$id.json" ] || fail "no receipt of the request $id"
  [ "$(jget "$(cat "$WORK/.cyfr/receipts/$id.json")" state)" = completed ] ||
    fail "the request $id's receipt is $(cat "$WORK/.cyfr/receipts/$id.json")"
  kind="$(env_value CYFR_BROWSER)"
  case "$kind" in
    "$2" | "$3") ;;
    *) fail ".env's head is $kind, neither $2 nor $3" ;;
  esac
  case "$kind" in
    none) expect_head none localhost ;;
    domain) expect_head domain proof-home.example ;;
    tailnet) expect_head tailnet "$(node_name)" ;;
  esac
  ok "converged on $kind: a receipt ($(jget "$(cat "$WORK/.cyfr/receipts/$id.json")" outcome)), no journal and no materialized configuration"
}

# Runs, as the sentence `$1` (a refusal code) printed in `$2` says, the
# first `$3` `cyfr ...` commands it names, in turn: the steps it gives, where
# what follows is for another outcome ("if it reports the same, ..."). A
# command that switches gets `--yes`, standing for the person's confirming
# its preview; a join is approved in the stand-in as a new node,
# cyfr-1.proof.ts.net. Each must exit 0.
as_printed() {
  local code="$1" file="$2" count="$3" found cmd n=0
  found="$(sentence "$code" "$file")" || fail "$file holds no $code sentence: $(tail -n 10 "$file")"
  while IFS= read -r cmd; do
    [ "$n" -lt "$count" ] || break
    n=$((n + 1))
    # shellcheck disable=SC2086
    set -- ${cmd#cyfr }
    case "$1 ${2:-} ${3:-}" in "access browser none" | "access browser tailnet" | "access browser domain" | "access browser proxy") set -- "$@" --yes ;; esac
    step "as the $code sentence says: cyfr $*"
    if [ "$1 ${2:-} ${3:-}" = "access browser tailnet" ] && printf '%s\n' "$@" | grep -qx -- --new-node; then
      shift 3
      tailnet_join "printed-$n" "$*" --name cyfr-1.proof.ts.net || fail "cyfr $cmd, approved, exited non-zero: $(tail -n 20 "$WORK/printed-$n.log")"
    else
      cli_ok "printed-$n" "$@"
    fi
  done < <(jget "$found" commands | python3 -I -c 'import json, sys; print("\n".join(json.load(sys.stdin)))')
  [ "$n" -eq "$count" ] || fail "the $code sentence names $n commands, not the $count it gives as steps"
}

interrupt_case() {
  local cli job pid id status
  shim_install
  cli_ok up-none up
  expect_head none localhost

  step "interrupt: the command line killed after acceptance, before its stop runs"
  : >"$FAULTS/pause-stop"
  cli_run kill-accepted access browser domain --domain proof-home.example --yes &
  job=$!
  cli="$(cli_pid kill-accepted)"
  pid="$(await_paused)"
  [ "$(journal phase)" = accepted ] || fail "the paused stop's operation is in phase '$(journal phase)', not accepted"
  id="$(journal request_id)"
  # The command line, then the stop it started, so the stop never runs.
  kill -KILL "$cli"
  kill -KILL "$pid"
  wait "$job" 2>/dev/null || true
  rm -f "$FAULTS/paused"
  cli_run status-killed access status || fail "cyfr access status failed: $(tail -n 10 "$WORK/status-killed.log")"
  # shellcheck disable=SC2016
  grep -qF -- '`cyfr access --resume`' "$WORK/status-killed.log" ||
    fail "cyfr access status names no \`cyfr access --resume\` for the interrupted change: $(tail -n 20 "$WORK/status-killed.log")"
  step "interrupt: cyfr access --resume, as cyfr access status says"
  cli_ok resume-killed access --resume
  converged "$id" none domain

  step "interrupt: the command line killed alone while a docker child of its start is paused"
  [ "$(env_value CYFR_BROWSER)" = none ] || cli_ok back-none access browser none --yes
  : >"$FAULTS/pause-up"
  cli_run kill-start access browser domain --domain proof-home.example --yes &
  job=$!
  cli="$(cli_pid kill-start)"
  pid="$(await_paused)"
  id="$(journal request_id)"
  [ -n "$id" ] || fail "no operation is unfinished while its start is paused"
  [ "$(env_value CYFR_BROWSER)" = domain ] || fail "the start paused before .env was committed to domain"
  # The command line alone: the paused docker call and the watchdog that
  # started it hold the lock on.
  kill -KILL "$cli"
  wait "$job" 2>/dev/null || true
  status=0
  cli_run busy access --resume || status=$?
  [ "$status" -ne 0 ] || fail "cyfr access --resume took the lock while the orphaned docker call held it"
  sentence access_busy "$WORK/busy.log" >/dev/null || fail "the next command did not say access_busy: $(tail -n 10 "$WORK/busy.log")"
  ok "while the orphan holds the lock, the next command is refused with access_busy"
  kill -CONT "$pid"
  local closes=$((SECONDS + 180))
  while kill -0 "$pid" 2>/dev/null; do
    [ "$SECONDS" -lt "$closes" ] || fail "the released docker call did not end within 180 s"
    sleep 0.5
  done
  rm -f "$FAULTS/paused"
  as_printed access_busy "$WORK/busy.log" 1
  converged "$id" none domain

  step "interrupt: a stop that fails leaves the change uncertain and resumable"
  [ "$(env_value CYFR_BROWSER)" = domain ] || cli_ok to-domain access browser domain --domain proof-home.example --yes
  : >"$FAULTS/fail-stop"
  status=0
  cli_run uncertain access browser none --yes || status=$?
  [ "$status" -ne 0 ] || fail "a switch whose stop failed exited 0"
  sentence access_uncertain "$WORK/uncertain.log" >/dev/null || fail "the failed stop did not say access_uncertain: $(tail -n 10 "$WORK/uncertain.log")"
  [ "$(journal phase)" = uncertain ] || fail "the failed stop's operation is in phase '$(journal phase)', not uncertain"
  id="$(journal request_id)"
  [ ! -e "$WORK/.cyfr/receipts/$id.json" ] || fail "an uncertain operation wrote its receipt"
  uncertain_kept any
  ok "uncertain: the journal stays unfinished, with its two heads and every materialized file it names, and no receipt"
  rm -f "$FAULTS/fail-stop"
  as_printed access_uncertain "$WORK/uncertain.log" 1
  converged "$id" domain none

  step "interrupt: a start that fails, then a rollback whose stop fails, leaves the change uncertain with its configuration"
  [ "$(env_value CYFR_BROWSER)" = domain ] || cli_ok to-domain-again access browser domain --domain proof-home.example --yes
  : >"$FAULTS/fail-up"
  status=0
  cli_run rollback-uncertain access browser none --yes || status=$?
  [ "$status" -ne 0 ] || fail "a switch whose start and rollback stop failed exited 0"
  [ ! -e "$FAULTS/fail-up" ] || fail "the switch ran no compose up"
  sentence access_uncertain "$WORK/rollback-uncertain.log" >/dev/null ||
    fail "the rollback's failed stop did not say access_uncertain: $(tail -n 10 "$WORK/rollback-uncertain.log")"
  [ "$(journal phase)" = uncertain ] || fail "the rollback's operation is in phase '$(journal phase)', not uncertain"
  id="$(journal request_id)"
  [ ! -e "$WORK/.cyfr/receipts/$id.json" ] || fail "an uncertain rollback wrote its receipt"
  uncertain_kept some
  ok "uncertain rollback: the journal stays unfinished, with its two heads and the target's materialized configuration, and no receipt"
  rm -f "$FAULTS/fail-stop"
  as_printed access_uncertain "$WORK/rollback-uncertain.log" 1
  converged "$id" domain none

  step "interrupt: a join with HTTPS off for the tailnet, then its instruction"
  [ "$(env_value CYFR_BROWSER)" = none ] || cli_ok to-none access browser none --yes
  status=0
  tailnet_join https-off "--new-node --yes" https-off || status=$?
  [ "$status" -ne 0 ] || fail "a join with HTTPS off switched the home"
  sentence tailnet_https_off "$WORK/https-off.log" name=cyfr.proof.ts.net >/dev/null ||
    fail "the join did not say tailnet_https_off for cyfr.proof.ts.net: $(tail -n 10 "$WORK/https-off.log")"
  expect_head none localhost
  # The console's HTTPS switch, in the tailnet the stand-in keeps on the
  # machine's volume.
  local enrolled first_id
  enrolled="$(jget "$(docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-state-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} \
    -v "${RUN}_tailscale_state:/var/lib/tailscale" "$STANDIN_IMAGE" standin state)" id)"
  [ -n "$enrolled" ] && [ "$enrolled" != null ] || fail "the stand-in's state names no machine"
  docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-https-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} \
    -v "${RUN}_tailscale_state:/var/lib/tailscale" "$STANDIN_IMAGE" standin tailnet --https on
  as_printed tailnet_https_off "$WORK/https-off.log" 1
  expect_head tailnet cyfr.proof.ts.net
  [ "$(env_value CYFR_TAILNET_NODE_ID)" = "$enrolled" ] ||
    fail "following tailnet_https_off enrolled another machine ($(env_value CYFR_TAILNET_NODE_ID)), where it says it uses this one ($enrolled) as it is"
  expect_serve_open cyfr.proof.ts.net
  first_id="$enrolled"

  step "interrupt: tailnet_active, then its instruction"
  status=0
  cli_run active access browser tailnet --new-node --yes || status=$?
  [ "$status" -ne 0 ] || fail "a join while the tailnet is active ran"
  sentence tailnet_active "$WORK/active.log" name=cyfr.proof.ts.net >/dev/null ||
    fail "the join did not say tailnet_active: $(tail -n 10 "$WORK/active.log")"
  as_printed tailnet_active "$WORK/active.log" 2
  expect_head tailnet cyfr-1.proof.ts.net
  [ "$(env_value CYFR_TAILNET_NODE_ID)" != "$first_id" ] || fail "the new node kept the old node's id $first_id"
  expect_serve_open cyfr-1.proof.ts.net
  ok "the home moved to a new node, cyfr-1.proof.ts.net, as tailnet_active's instructions say"
}

# ---------------------------------------------------------------------------
# restore-identity
# ---------------------------------------------------------------------------

# backup_take NAME: `cyfr backup` of the running home, logged as NAME,
# which must find it running again; SNAPSHOT is the snapshot's directory
# and RESTORE the restore command, as the backup names them.
backup_take() {
  cli_ok "$1" backup
  grep -qxF "The stack runs again." "$WORK/$1.log" || fail "cyfr backup did not start the home again: $(tail -n 20 "$WORK/$1.log")"
  SNAPSHOT="$(sed -n "s/^The snapshot of release .* is in \(.*\); 'cyfr restore .*' puts it back\.\$/\1/p" "$WORK/$1.log")"
  RESTORE="$(sed -n "s/^The snapshot of release .* is in .*; '\(.*\)' puts it back\.\$/\1/p" "$WORK/$1.log")"
  [ -f "$SNAPSHOT/snapshot.json" ] || fail "cyfr backup named no snapshot with its snapshot.json: $(tail -n 20 "$WORK/$1.log")"
  await_healthy
}

restore_identity_case() {
  local snapshot a_id b_id status answer mismatch
  step "restore-identity: a home serving node A"
  cli_ok down-first down
  cli_ok join-a access browser tailnet --tailscale-auth-key-file "$AUTH_KEY_FILE" --yes
  cli_ok up-a up
  expect_head tailnet cyfr.proof.ts.net
  expect_serve_open cyfr.proof.ts.net
  a_id="$(env_value CYFR_TAILNET_NODE_ID)"

  step "restore-identity: cyfr backup of A, which runs again after it"
  backup_take backup-a
  snapshot="$SNAPSHOT"
  expect_head tailnet cyfr.proof.ts.net
  expect_serve_open cyfr.proof.ts.net
  ok "snapshot $snapshot: $(python3 -I -c 'import json, sys; print(",".join(json.load(open(sys.argv[1]))["parts"]))' "$snapshot/snapshot.json")"

  step "restore-identity: switched to none, then joined as node B"
  cli_ok to-none access browser none --yes
  tailnet_join join-b "--new-node --yes" --name cyfr-1.proof.ts.net || fail "joining B failed: $(tail -n 20 "$WORK/join-b.log")"
  cli_ok up-b up
  expect_head tailnet cyfr-1.proof.ts.net
  b_id="$(env_value CYFR_TAILNET_NODE_ID)"
  [ "$b_id" != "$a_id" ] || fail "node B has A's id"
  local receipts
  receipts="$(find "$WORK/.cyfr/receipts" -maxdepth 1 -name '*.json' -printf '%f\n' 2>/dev/null | sort | tr '\n' ' ')"
  [ -n "$receipts" ] || fail "the switches to B left no receipt"

  step "restore-identity: cyfr restore of A"
  status=0
  cli_run restore restore "$snapshot" || status=$?
  # Exit 3: the home started, on this machine only.
  [ "$status" -eq 3 ] || fail "cyfr restore exited $status, not 3, the start that leaves the home on this machine only: $(tail -n 20 "$WORK/restore.log")"
  mismatch="$(expected "tailnet_node_mismatch sentence" render tailnet_node_mismatch node=cyfr-1.proof.ts.net env=cyfr.proof.ts.net)" || exit 1
  grep -qF -- "$mismatch" "$WORK/restore.log" ||
    fail "the restore's start did not say tailnet_node_mismatch's sentence for B and A: $(tail -n 20 "$WORK/restore.log")"
  [ "$(env_value CYFR_HOST)" = cyfr.proof.ts.net ] && [ "$(env_value CYFR_TAILNET_NODE_ID)" = "$a_id" ] ||
    fail "after the restore .env names $(env_value CYFR_HOST) ($(env_value CYFR_TAILNET_NODE_ID)), not A"
  await_healthy
  [ "$(serving)" = "{}" ] || fail "Serve is open after the mismatch: $(serving)"
  standin_ca
  expect_serve_closed cyfr-1.proof.ts.net
  curl -fsS -m 10 "http://$(published)/api/health/ready" >/dev/null || fail "the mismatched home does not answer on this machine"
  ok "tailnet_node_mismatch: Serve stays closed (the node refuses 443 and answers its PeerAPI), and the home answers on this machine alone"
  [ "$(jget "$(docker exec "$(compose ps -q tailscale)" tailscale status --json)" Self ID)" = "$b_id" ] ||
    fail "the state volume no longer holds node B"
  [ ! -e "$WORK/.cyfr/join.json" ] || fail "the restore left join.json: $(cat "$WORK/.cyfr/join.json")"
  for receipt in $receipts; do
    [ -f "$WORK/.cyfr/receipts/$receipt" ] || fail "the restore took the project's .cyfr/receipts/$receipt with it"
  done
  ok "the restore kept the state volume (B) and the project's .cyfr/ (its receipts), and no join.json is left"

  step "restore-identity: cyfr access browser tailnet previews A's address to B's"
  cp "$WORK/.env" "$WORK/.env.restored"
  # With no terminal and no --yes, it shows the preview and changes nothing.
  status=0
  cli_run preview access browser tailnet || status=$?
  [ "$status" -ne 0 ] || fail "cyfr access browser tailnet with no terminal and no --yes made the change: $(tail -n 20 "$WORK/preview.log")"
  # The whole preview: A's head as .env holds it, the transition, and B's
  # head, the node the state holds (predicates.sh `preview_holds`).
  local old_head new_head why
  old_head="{\"browser\":\"tailnet\",\"host\":\"cyfr.proof.ts.net\",\"port\":4000,\"public_url\":\"https://cyfr.proof.ts.net\",\"node_id\":\"$a_id\",\"profiles\":[\"tailnet\"]}"
  new_head="{\"browser\":\"tailnet\",\"host\":\"cyfr-1.proof.ts.net\",\"port\":4000,\"public_url\":\"https://cyfr-1.proof.ts.net\",\"node_id\":\"$b_id\",\"profiles\":[\"tailnet\"]}"
  # The state holds B by design, as the mismatch above showed.
  why="$(head_holds "$old_head" "$WORK/.env" "$(docker inspect -f '{{json .Config.Env}}' "$cyfr_id")" "$(running)" -)" ||
    fail "before the preview the home does not hold A's head: $why"
  why="$(preview_holds "$WORK/preview.log" "$old_head" "$new_head")" || fail "cyfr access browser tailnet's preview is not A's head to B's: $why"
  cmp -s "$WORK/.env" "$WORK/.env.restored" || fail "the declined preview changed .env"
  ok "cyfr access browser tailnet previews exactly A's head to B's (https://cyfr.proof.ts.net -> https://cyfr-1.proof.ts.net), and, unconfirmed, changes nothing"
}

# ---------------------------------------------------------------------------
# shutdown
# ---------------------------------------------------------------------------

# The shutdown case's MCP upstream, the alias it answers at on the
# project's default network, and the server name the person gives it.
UPSTREAM_HOST="shutdown-upstream"
UPSTREAM_SERVER="upstream"

# The upstream itself, Erlang evaluated by the app image's own runtime
# (`erl` with the release's clean boot), so the run needs no other image:
# a plain HTTP/1.1 listener on 8080 that answers `tools/list` with one tool,
# `hold`, and `initialize` for a client that speaks the older revision,
# accepts notifications, and takes a `tools/call` without ever answering
# it, printing `held tools/call` once it has the whole request.
read -r -d '' UPSTREAM_ERL <<'ERL' || true
{ok, L} = gen_tcp:listen(8080, [binary, {packet, http_bin}, {active, false}, {reuseaddr, true}]),
io:format("listening~n"),
Reply = fun(S, Status, Body) ->
  gen_tcp:send(S, [<<"HTTP/1.1 ">>, Status, <<"\r\ncontent-type: application/json\r\ncontent-length: ">>,
                   integer_to_binary(iolist_size(Body)), <<"\r\n\r\n">>, Body])
end,
Answer = fun(S, Id, Result) ->
  Reply(S, <<"200 OK">>, json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => Result}))
end,
Serve = fun Serve(S, Len) ->
  case gen_tcp:recv(S, 0) of
    {ok, {http_request, _, _, _}} -> Serve(S, 0);
    {ok, {http_header, _, 'Content-Length', _, V}} -> Serve(S, binary_to_integer(V));
    {ok, {http_header, _, _, _, _}} -> Serve(S, Len);
    {ok, http_eoh} when Len =:= 0 -> Reply(S, <<"405 Method Not Allowed">>, <<>>), Serve(S, 0);
    {ok, http_eoh} ->
      ok = inet:setopts(S, [{packet, raw}]),
      {ok, Raw} = gen_tcp:recv(S, Len),
      ok = inet:setopts(S, [{packet, http_bin}]),
      Msg = json:decode(Raw),
      Id = maps:get(<<"id">>, Msg, null),
      case maps:get(<<"method">>, Msg, null) of
        <<"tools/call">> ->
          io:format("held tools/call~n"),
          receive after infinity -> ok end;
        _ when Id =:= null ->
          Reply(S, <<"202 Accepted">>, <<>>), Serve(S, 0);
        <<"tools/list">> ->
          Answer(S, Id, #{<<"tools">> => [#{<<"name">> => <<"hold">>,
                                            <<"description">> => <<"Never answers">>,
                                            <<"inputSchema">> => #{<<"type">> => <<"object">>}}]}),
          Serve(S, 0);
        <<"initialize">> ->
          Params = maps:get(<<"params">>, Msg, #{}),
          Answer(S, Id, #{<<"protocolVersion">> => maps:get(<<"protocolVersion">>, Params, null),
                          <<"capabilities">> => #{<<"tools">> => #{}},
                          <<"serverInfo">> => #{<<"name">> => <<"hold">>, <<"version">> => <<"1">>}}),
          Serve(S, 0);
        _ ->
          Reply(S, <<"200 OK">>, json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id,
                                              <<"error">> => #{<<"code">> => -32601, <<"message">> => <<"Method not found">>}})),
          Serve(S, 0)
      end;
    _ -> gen_tcp:close(S)
  end
end,
Accept = fun Accept() ->
  {ok, S} = gen_tcp:accept(L),
  P = spawn(fun() -> receive go -> Serve(S, 0) end end),
  ok = gen_tcp:controlling_process(S, P),
  P ! go,
  Accept()
end,
Accept().
ERL

shutdown_case() {
  local base config grace signed_in token answer stream_ready task_held
  local started stopped stop_s exit_code oom stream_end stream_code task_end task_code tasks
  base="http://$(published)"
  config="$(compose config --format json)"

  step "the grace the shipped file gives cyfr"
  # Compose writes the period as a Go duration ("40s", "1m30s").
  grace="$(printf '%s' "$config" | python3 -I -c '
import json, re, sys
period = json.load(sys.stdin)["services"]["cyfr"].get("stop_grace_period") or "10s"
units = {"h": 3600, "m": 60, "s": 1, "ms": 1e-3, "us": 1e-6, "ns": 1e-9}
parts = re.findall(r"(\d+(?:\.\d+)?)(ms|us|ns|h|m|s)", period)
assert parts and "".join(n + u for n, u in parts) == period, period
print(f"{sum(float(n) * units[u] for n, u in parts):g}")')"
  ok "cyfr's stop_grace_period is ${grace} s"

  step "a person signed in on cyfr, as the release proofs sign one in, with an API key for /mcp"
  signed_in="$(cyfr_fixture person compose-proof-shutdown)"
  token="$(printf '%s' "$signed_in" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["token"])')" ||
    fail "the release fixture signed nobody in: '$signed_in'"
  key="$(jget "$(cyfr_fixture key "$token" compose-proof-shutdown)" key)"
  [ -n "$key" ] && [ "$key" != null ] || fail "the release fixture made no API key for the person"
  (umask 077 && printf 'authorization: Bearer %s\n' "$key" >"$WORK/key.headers")
  MCP_VERSION="$(cyfr_rpc 'IO.puts("VERSION=" <> Prima.MCP.Protocol.version())' | sed -n 's/^VERSION=//p')"
  [ -n "$MCP_VERSION" ] || fail "cyfr named no MCP protocol version"
  ok "compose-proof-modes is signed in; /mcp speaks $MCP_VERSION"

  step "the MCP upstream, on the project's default network"
  UPSTREAM="${RUN}-upstream"
  docker run --detach --name "$UPSTREAM" --user app \
    --network "${RUN}_$(table endpoint_network)" --network-alias "$UPSTREAM_HOST" --entrypoint sh "$IMAGE" -c '
      erts=$(ls -d /app/erts-*) release=$(ls -d /app/releases/*/ | head -1)
      exec "$erts/bin/erl" -boot "${release}start_clean" -boot_var RELEASE_LIB /app/lib -noshell -eval "$0"' \
    "$UPSTREAM_ERL" >/dev/null
  for _ in $(seq 1 30); do
    docker logs "$UPSTREAM" 2>/dev/null | grep -qx listening && break
    sleep 1
  done
  docker logs "$UPSTREAM" 2>/dev/null | grep -qx listening || fail "the upstream never listened: $(docker logs "$UPSTREAM" 2>&1 | tail -5)"
  ok "$UPSTREAM listens at http://$UPSTREAM_HOST:8080"

  step "an SSE stream held open: the person's subscriptions/listen, through the published port"
  (
    code=0
    mcp_post "$base" subscriptions/listen \
      "$(mcp_body subscriptions/listen '{"notifications": {"toolsListChanged": true}}' "$MCP_VERSION")" "" \
      -N --max-time 600 -o "$WORK/stream.out" 2>"$WORK/stream.err" || code=$?
    echo "$code $(date +%s.%N)" >"$WORK/stream.end"
  ) &
  stream_ready=""
  for _ in $(seq 1 30); do
    grep -q 'notifications/subscriptions/acknowledged' "$WORK/stream.out" 2>/dev/null && stream_ready=1 && break
    [ ! -e "$WORK/stream.end" ] || break
    sleep 1
  done
  [ -n "$stream_ready" ] ||
    fail "the stream was not acknowledged: $(head -c 600 "$WORK/stream.out" 2>/dev/null) $(cat "$WORK/stream.err" 2>/dev/null)"
  ok "the stream is open and acknowledged"

  step "the person adds the upstream as a connection, on the console"
  answer="$(cyfr_fixture console "$token" connections.create "{\"name\": \"$UPSTREAM_SERVER\", \"config\": {
      \"url\": \"http://$UPSTREAM_HOST:8080/mcp\", \"console\": true, \"timeout_ms\": 110000}}")"
  [ "$(jget "$answer" ok status)" = ready ] && [ "$(jget "$answer" ok tool_names)" = '["hold"]' ] ||
    fail "connections create did not answer a ready connection with the tool hold: ${answer:0:600}"
  ok "the server $UPSTREAM_SERVER is ready with its one tool, hold"

  step "a running task: the console's call of $UPSTREAM_SERVER:hold, which the upstream holds"
  (
    code=0
    cyfr_rpc "{answer, _} = Code.eval_file(\"/tmp/fixture.exs\"); IO.puts(answer.([\"console\", \"$token\", \"$UPSTREAM_SERVER:hold\", \"{}\"]))" \
      >"$WORK/task.out" 2>&1 || code=$?
    echo "$code $(date +%s.%N)" >"$WORK/task.end"
  ) &
  task_held=""
  for _ in $(seq 1 60); do
    docker logs "$UPSTREAM" 2>/dev/null | grep -qx 'held tools/call' && task_held=1 && break
    [ ! -e "$WORK/task.end" ] || break
    sleep 1
  done
  [ -n "$task_held" ] || fail "the call never reached the upstream: $(head -c 600 "$WORK/task.out" 2>/dev/null)"
  # A proxied server's call runs under the tool servers' task supervisor,
  # not the gate's (Sanctum.Gate.TaskSupervisor).
  tasks="$(cyfr_rpc 'IO.puts("TASKS=#{length(Task.Supervisor.children(Opus.ToolServers.TaskSupervisor))}")' |
    sed -n 's/^TASKS=//p')"
  [ "${tasks:-0}" -ge 1 ] || fail "cyfr runs no call: the tool servers' task supervisor holds '${tasks:-}'"
  ok "the upstream holds the call; cyfr runs it as $tasks task(s) under the tool servers' task supervisor"

  step "docker compose stop cyfr, timed"
  [ ! -e "$WORK/stream.end" ] || fail "the stream ended before the stop: $(cat "$WORK/stream.end")"
  [ ! -e "$WORK/task.end" ] || fail "the call ended before the stop: $(head -c 600 "$WORK/task.out")"
  started="$(date +%s.%N)"
  compose stop cyfr >"$WORK/stop.log" 2>&1 || fail "docker compose stop cyfr failed: $(cat "$WORK/stop.log")"
  stopped="$(date +%s.%N)"
  stop_s="$(seconds "$started" "$stopped")"
  read -r exit_code oom <<<"$(docker inspect --format '{{.State.ExitCode}} {{.State.OOMKilled}}' "$cyfr_id")"
  for _ in $(seq 1 30); do
    [ -e "$WORK/stream.end" ] && [ -e "$WORK/task.end" ] && break
    sleep 1
  done
  read -r stream_code stream_end <<<"$(cat "$WORK/stream.end" 2>/dev/null || echo "- $stopped")"
  read -r task_code task_end <<<"$(cat "$WORK/task.end" 2>/dev/null || echo "- $stopped")"

  echo "stop: ${stop_s} s against a grace of ${grace} s; cyfr exited ${exit_code}, OOMKilled ${oom}"
  if python3 -I -c 'import sys; sys.exit(0 if float(sys.argv[1]) <= float(sys.argv[2]) else 1)' "$stream_end" "$stopped"; then
    echo "stream: ended $(seconds "$started" "$stream_end") s into the stop, before the stop returned (curl exit $stream_code)"
  else
    echo "stream: still open when the stop returned; ended $(seconds "$started" "$stream_end") s into it (curl exit $stream_code)"
  fi
  # The rpc's last line, whatever ended it, with the session taken out.
  answer="$(tail -n 1 "$WORK/task.out" | head -c 300)"
  echo "call: ended $(seconds "$started" "$task_end") s into the stop (rpc exit $task_code): ${answer//$token/[session]}"

  [ "$oom" = false ] || fail "cyfr was killed for memory during the stop"
  [ "$exit_code" != 137 ] || fail "cyfr exited 137: the grace's SIGKILL ended it after ${stop_s} s"
  python3 -I -c 'import sys; sys.exit(0 if float(sys.argv[1]) <= float(sys.argv[2]) else 1)' "$stop_s" "$grace" ||
    fail "the stop took ${stop_s} s, past cyfr's grace of ${grace} s"
  ok "cyfr stopped in ${stop_s} s of its ${grace} s grace and exited ${exit_code} on its own"
}

# ---------------------------------------------------------------------------
# restore
# ---------------------------------------------------------------------------

restore_case() {
  local name barred_exit expr prefix count snapshot container exit_code logs out restore_id
  name="$(barrier name)"
  barred_exit="$(barrier barred_exit)"
  expr="$(barrier declare_expr)"
  prefix="$(barrier declared_prefix)"
  count="$(barrier count_prefix)"
  snapshot="/srv/cyfr/backups/20261018T000000Z"

  step "the stack stopped and its cyfr container removed, as cyfr restore leaves it before a part lands"
  compose stop cyfr >"$WORK/stop.log" 2>&1 || fail "docker compose stop failed: $(cat "$WORK/stop.log")"
  compose rm --force cyfr >"$WORK/rm.log" 2>&1 || fail "docker compose rm cyfr failed: $(cat "$WORK/rm.log")"
  ok "stopped; no cyfr container is left to start with its old environment"

  step "the bar in .env: $name"
  printf "%s='%s'\n" "$name" "$snapshot" >>"$WORK/.env"
  ok "$name='$snapshot'"

  step "a start of the cyfr service while barred is refused at the entrypoint"
  # The container compose creates from .env as it now stands, started
  # once: its restart policy is set to none first, so the exit read is the
  # refusal's, not a restart's.
  compose up --no-start --no-deps cyfr >"$WORK/up.log" 2>&1 || fail "docker compose up --no-start cyfr failed: $(cat "$WORK/up.log")"
  container="$(compose ps --all --quiet cyfr)"
  [ -n "$container" ] || fail "compose created no cyfr container"
  docker update --restart no "$container" >/dev/null
  docker start "$container" >/dev/null
  exit_code="$(timeout 60 docker wait "$container")" || exit_code="none within 60 s"
  logs="$(docker logs "$container" 2>&1 | tail -n 20)"
  compose rm --stop --force cyfr >"$WORK/rm.log" 2>&1 || fail "docker compose rm cyfr failed: $(cat "$WORK/rm.log")"
  [ "$exit_code" = "$barred_exit" ] || fail "the barred cyfr container exited $exit_code, not $barred_exit: $logs"
  case "$logs" in
    *"has not been declared"*"cyfr restore $snapshot"*) ;;
    *) fail "the barred cyfr container's refusal does not name the restore: $logs" ;;
  esac
  ok "exit $barred_exit: $(printf '%s\n' "$logs" | grep -m1 'has not been declared')"

  step "the declaration, as cyfr restore runs it: the bar set empty in a one-off cyfr container"
  out="$(compose run --rm --no-deps -T -e "$name=" cyfr bin/cyfr eval "$expr" 2>&1)" ||
    fail "the declaration failed: $(printf '%s\n' "$out" | tail -n 20)"
  restore_id="$(printf '%s\n' "$out" | sed -n "s/^$prefix[A-Za-z0-9_-]*://p" | tail -n 1)"
  case "$restore_id" in
    rst_?*) ;;
    *) fail "the declaration printed no restore id: $(printf '%s\n' "$out" | tail -n 20)" ;;
  esac
  printf '%s\n' "$out" | grep -qx "${count}1" || fail "the declaration did not count its one CYFR: $(printf '%s\n' "$out" | tail -n 20)"
  ok "declared: $prefix$restore_id"
}

# ---------------------------------------------------------------------------
# enterprise
# ---------------------------------------------------------------------------

# Makes a CYFR at https://`$1` with the operator's create inside the
# running cyfr and prints its id. The answer's setup link is a credential:
# the expression prints the id alone, or the refusal, never the link.
enterprise_create() {
  local out id
  out="$(cyfr_rpc "case Enterprise.Hosting.Operator.create(%{address: \"https://$1\"}) do
      {:ok, %{id: id}} -> IO.puts(\"CREATED=\" <> id)
      {:error, reason} -> IO.puts(\"REFUSED=\" <> inspect(reason))
    end" 2>&1)" || fail "the create of $1 failed: $(printf '%s\n' "$out" | grep -v '/setup#' | tail -n 5)"
  ! printf '%s\n' "$out" | grep -q '/setup#' || fail "the create of $1 printed a setup link"
  id="$(printf '%s\n' "$out" | sed -n 's/^CREATED=//p' | tail -n 1)"
  [ -n "$id" ] || fail "the create of $1 made no CYFR: $(printf '%s\n' "$out" | tail -n 5)"
  printf '%s\n' "$id"
}

# What readiness answers through the published proxy listener for host
# `$1`, asked as the operator's proxy forwards it.
enterprise_ask() {
  publication_answer -H "host: $1" -H 'x-forwarded-proto: https' -H 'x-forwarded-for: 203.0.113.7' \
    "http://$PROXY_PUBLISH/api/health/ready"
}

enterprise_case() {
  local key host a b c snapshot status answer
  step "enterprise: cyfr up --enterprise's first run wrote a hosting machine's .env"
  [ "$(env_value CYFR_ENTERPRISE)" = on ] || fail ".env sets CYFR_ENTERPRISE to '$(env_value CYFR_ENTERPRISE)', not on"
  [ "$(env_value CYFR_BROWSER)" = proxy ] && [ "$(env_value CYFR_HOST)" = localhost ] && [ -z "$(env_value CYFR_PUBLIC_URL)" ] ||
    fail ".env's head is $(env_value CYFR_BROWSER) $(env_value CYFR_HOST) $(env_value CYFR_PUBLIC_URL), not proxy at localhost with no browser address"
  ! grep -q '^CYFR_LINK=' "$WORK/.env" && [ "$(env_value CYFR_TRUSTED_PROXY_HOPS)" = 1 ] ||
    fail ".env's link is '$(env_value CYFR_LINK)' and its hops '$(env_value CYFR_TRUSTED_PROXY_HOPS)', not off (no line) and 1"
  for key in CYFR_CRYPTO_KEYRING CYFR_INSTANCE_ID CYFR_SETUP_TOKEN CYFR_LINK_KEY CYFR_LINK_PUBLIC CYFR_LINK_SECRET; do
    ! grep -q "^$key=" "$WORK/.env" || fail "a hosting machine's .env holds $key, one CYFR's key"
  done
  [ -n "$(env_value CYFR_SECRET_KEY_BASE)" ] || fail "a hosting machine's .env holds no CYFR_SECRET_KEY_BASE"
  ! grep -q '/setup#' "$WORK/init.log" || fail "cyfr up --enterprise printed a setup link"
  ok "CYFR_ENTERPRISE=on, proxy at localhost with no browser address, link off, one hop, no CYFR's key, no setup link"

  step "enterprise: cyfr up starts the machine healthy with no CYFR, printing no setup link and ending on the create command"
  cli_ok up-enterprise up
  ! grep -q '/setup#' "$WORK/up-enterprise.log" || fail "cyfr up printed a setup link on a hosting machine"
  grep -qF 'Enterprise.Hosting.Operator.create' "$WORK/up-enterprise.log" || fail "cyfr up on a hosting machine does not name the create command: $(tail -n 10 "$WORK/up-enterprise.log")"
  await_healthy
  [ "$(running)" = cyfr ] || fail "the hosting machine runs $(running), not cyfr alone"
  answer="$(enterprise_ask nobody.proof.example)"
  [ "$answer" = '{"status": 404}' ] || fail "a host that is no CYFR's answers $answer through the proxy listener, not 404"
  ok "healthy, cyfr alone; a host that is no CYFR's is refused 404 through the proxy listener"

  step "enterprise: two CYFRs made by the operator's create, each at its own host"
  a="$(enterprise_create a.proof.example)" || exit 1
  b="$(enterprise_create b.proof.example)" || exit 1
  [ "$a" != "$b" ] || fail "the two CYFRs have one id"
  data_closed "with two CYFRs made"
  for host in a.proof.example b.proof.example; do
    answer="$(enterprise_ask "$host")"
    [ "$answer" = '{"status": 200}' ] || fail "$host answers $answer through the proxy listener, not 200"
  done
  ok "$a at a.proof.example and $b at b.proof.example answer through the proxy listener"

  step "enterprise: cyfr backup of the machine, then a third CYFR made after it"
  backup_take backup-enterprise
  snapshot="$SNAPSHOT"
  c="$(enterprise_create c.proof.example)" || exit 1
  [ "$(enterprise_ask c.proof.example)" = '{"status": 200}' ] || fail "the third CYFR does not answer"
  ok "snapshot $snapshot; $c made since"

  step "enterprise: cyfr restore puts the machine back and declares every CYFR it holds"
  status=0
  cli_run restore-enterprise restore "$snapshot" || status=$?
  [ "$status" -eq 0 ] || fail "cyfr restore exited $status: $(tail -n 20 "$WORK/restore-enterprise.log")"
  ! grep -q '/setup#' "$WORK/restore-enterprise.log" || fail "cyfr restore printed a setup link"
  [ -z "$(env_value "$(barrier name)")" ] || fail "the restore left $(barrier name) in .env"
  await_healthy
  for host in a.proof.example b.proof.example; do
    answer="$(enterprise_ask "$host")"
    [ "$answer" = '{"status": 200}' ] || fail "after the restore $host answers $answer, not 200"
  done
  answer="$(enterprise_ask c.proof.example)"
  [ "$answer" = '{"status": 404}' ] || fail "after the restore the CYFR made since the snapshot answers $answer, not 404"
  ok "declared: the snapshot's two CYFRs answer, and the one made since is gone"
}

# ---------------------------------------------------------------------------
# restore-person
# ---------------------------------------------------------------------------

# data/ as another account of the machine meets it: this run's user, who is
# neither root nor the image's, can list nothing in it.
data_closed() {
  local listed
  [ -d "$WORK/data" ] || fail "$1 there is no data/"
  ! listed="$(ls -A "$WORK/data" 2>/dev/null)" ||
    fail "$1 another account of the machine lists data/ ($(stat -c %A "$WORK/data")): $(echo "$listed" | tr '\n' ' ')"
}

restore_person_case() {
  local snapshot status owners
  [ "$(id -u)" != 0 ] || fail "the restore-person case is a person's who is not root; this run is root's"

  step "restore-person: cyfr backup of the running home, which runs again after it"
  cli_ok up-first up
  data_closed "after the first start"
  # In the storage before the snapshot, as the server writes, the image's
  # user's.
  docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-write-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} --network none --user 0 \
    -v "$WORK/data:/d" --entrypoint sh "$IMAGE" -c 'mkdir -p /d/proof && printf kept > /d/proof/in-snapshot && chown -R 999:999 /d/proof && chmod -R go-rwx /d/proof' ||
    fail "the storage could not be written before the snapshot"
  backup_take backup-person
  snapshot="$SNAPSHOT"
  [ "$RESTORE" = "cyfr restore $snapshot" ] || fail "cyfr backup names the restore as '$RESTORE'"
  expect_head none localhost
  # Written after the snapshot as the server writes, the image's user's.
  docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-write-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} --network none --user 0 \
    -v "$WORK/data:/d" --entrypoint sh "$IMAGE" -c 'printf since > /d/written-since && chown 999:999 /d/written-since && chmod 600 /d/written-since' ||
    fail "the storage could not be written after the snapshot"
  owners="$(docker run --rm --network none --user 0 -v "$WORK/data:/d:ro" --entrypoint sh "$IMAGE" -c 'stat -c %u /d')"
  [ "$owners" = 999 ] && [ ! -r "$WORK/data/written-since" ] ||
    fail "data/ is not the image's user's alone after the stack ran (owner $owners)"
  ok "snapshot $snapshot; data/ is the image's user's, and a file was written since"

  step "restore-person: cyfr restore as the person puts the snapshot back and starts the home"
  status=0
  cli_run restore-person restore "$snapshot" || status=$?
  [ "$status" -eq 0 ] || fail "cyfr restore as the person exited $status: $(tail -n 20 "$WORK/restore-person.log")"
  ! grep -q sudo "$WORK/restore-person.log" || fail "the restore spoke of sudo: $(grep sudo "$WORK/restore-person.log")"
  grep -q "^Declared restore " "$WORK/restore-person.log" || fail "the restore was not declared: $(tail -n 20 "$WORK/restore-person.log")"
  expect_head none localhost
  owners="$(docker run --rm --network none --user 0 -v "$WORK/data:/d:ro" --entrypoint sh "$IMAGE" -c '[ ! -e /d/written-since ] && [ "$(cat /d/proof/in-snapshot)" = kept ] && find /d -printf "%U\n" | sort -u')" ||
    fail "the file written since the snapshot is still there, or the snapshot's proof/in-snapshot did not come back"
  [ "$owners" = 999 ] || fail "after the restore data/ is owned by $(echo "$owners" | tr '\n' ' '), not the image's user alone"
  data_closed "after the restore"
  for f in .env docker-compose.yml; do
    [ "$(stat -c %u "$WORK/$f")" = "$(id -u)" ] || fail "$f is not the person's after the restore"
  done
  [ -z "$(env_value "$(barrier name)")" ] || fail "the restore left $(barrier name) in .env"
  ok "exit 0: the snapshot is back, data/ is the image's user's, .env and docker-compose.yml are the person's"
}

# ---------------------------------------------------------------------------
# update, update-refused, update-fail, update-interrupt
# ---------------------------------------------------------------------------

# Whether the run's case is one of the update cases.
update_case() {
  case "$CASE" in update | update-refused | update-fail | update-interrupt) return 0 ;; esac
  return 1
}

# The two releases the update cases move between, both the candidate: the
# old one its app image tagged under the old version, the new one an image
# of its own built from it (another digest, so the update has a switch to
# make), or, in update-fail, built from it to refuse its boot. Each release
# is what release.yml publishes, made as it makes it and left unsigned in
# RELEASES: the scaffold pinned to its digests (scripts/scaffold-tarball.sh)
# and, for the new one, release.json with the schema fingerprint its image
# answers. The scaffold of the release the old image answers it is
# (Prima.Version, the tree's) is the old scaffold, which the update reads
# for the settings the old .env.example shipped. The new command line is
# the tree's built with the releaseproof tag (apps/codex/cmd/release_proof.go),
# which reads its releases from RELEASES alone.
update_releases() {
  local versions schema caddy tailscale v
  TREE_VERSION="$(sed -n 's/^ *version: "\([^"]*\)",$/\1/p' "$ROOT/apps/prima/mix.exs" | head -n 1)"
  versions="$(candidate_versions "$TREE_VERSION" "$RUN")" || exit 1
  read -r OLD_VERSION NEW_VERSION <<<"$versions"
  step "the releases the update moves between, made from the candidate $TREE_VERSION: $OLD_VERSION and $NEW_VERSION"
  release_tag "ghcr.io/cyfrworks/cyfr:$OLD_VERSION" "$IMAGE"
  if [ "$CASE" = update-fail ]; then
    # The candidate's own boot refuses a keyring that is not its JSON with
    # its FATAL line (config/runtime.exs). .env holds the installation's
    # keyring, which an image's ENV would not override, so the image's
    # entrypoint sets it over .env's for the server's start alone: every
    # `bin/cyfr eval` of the image (the manifest's schema read, the
    # update's offline reads) runs on .env's and answers.
    release_build "ghcr.io/cyfrworks/cyfr:$NEW_VERSION" <<DOCKERFILE
FROM $IMAGE
RUN printf '%s\\n' '#!/bin/sh' 'if [ "\$2" = start ]; then export CYFR_CRYPTO_KEYRING=not-a-keyring; fi' 'exec /app/docker-entrypoint.sh "\$@"' >/app/start-refuses.sh && chmod 0755 /app/start-refuses.sh
ENTRYPOINT ["/app/start-refuses.sh"]
CMD ["/app/bin/cyfr", "start"]
DOCKERFILE
  else
    release_build "ghcr.io/cyfrworks/cyfr:$NEW_VERSION" <<DOCKERFILE
FROM $IMAGE
LABEL org.opencontainers.image.version=$NEW_VERSION
DOCKERFILE
  fi
  for v in "$OLD_VERSION" "$NEW_VERSION"; do
    release_tag "ghcr.io/cyfrworks/cyfr-locus:$v" "$LOCUS_IMAGE"
  done
  OLD_DIGEST="$(store_digest "ghcr.io/cyfrworks/cyfr:$OLD_VERSION")" || exit 1
  NEW_DIGEST="$(store_digest "ghcr.io/cyfrworks/cyfr:$NEW_VERSION")" || exit 1
  LOCUS_DIGEST="$(store_digest "ghcr.io/cyfrworks/cyfr-locus:$NEW_VERSION")" || exit 1
  [ "$OLD_DIGEST" != "$NEW_DIGEST" ] || fail "the new release's image is the old one's, $OLD_DIGEST"

  mkdir -p "$RELEASES/$TREE_VERSION" "$RELEASES/$NEW_VERSION"
  "$ROOT/scripts/scaffold-tarball.sh" "$RELEASES/$TREE_VERSION/cyfr-scaffold.tar.gz" "$OLD_VERSION" "$OLD_DIGEST" "$LOCUS_DIGEST" >"$WORK/scaffold.log" 2>&1 ||
    fail "the old release's scaffold did not build: $(tail -n 20 "$WORK/scaffold.log")"
  "$ROOT/scripts/scaffold-tarball.sh" "$RELEASES/$NEW_VERSION/cyfr-scaffold.tar.gz" "$NEW_VERSION" "$NEW_DIGEST" "$LOCUS_DIGEST" >"$WORK/scaffold.log" 2>&1 ||
    fail "the new release's scaffold did not build: $(tail -n 20 "$WORK/scaffold.log")"

  schema="$(release_schema "ghcr.io/cyfrworks/cyfr:$NEW_VERSION")" || exit 1
  if [ "$CASE" = update-refused ]; then
    # The one difference INS-3 needs, made without a published release: the
    # new release's schema is not the one the old home's database was built
    # from, whose fingerprint cyfr update reads from the running home.
    schema="$(printf 'not %s' "$schema" | sha256sum | cut -c1-64)"
  fi
  caddy="$(pinned_digest caddy "$ROOT/docker-compose.yml")"
  tailscale="$(pinned_digest tailscale/tailscale "$ROOT/docker-compose.yml")"
  release_manifest "$RELEASES/$NEW_VERSION" "$NEW_VERSION" "$NEW_DIGEST" "$NO_ENTERPRISE_IMAGE" "$LOCUS_DIGEST" "$caddy" "$tailscale" "$schema"
  ok "old $OLD_VERSION (${OLD_DIGEST:7:12}), new $NEW_VERSION (${NEW_DIGEST:7:12}), Locus ${LOCUS_DIGEST:7:12}, schema ${schema:0:12}"

  release_cli "$ROOT/apps/codex" "$NEW_VERSION" "$RELEASES" "$NEW_CYFR"
  ok "built $NEW_CYFR, release $NEW_VERSION, reading its releases from $RELEASES"
}

# The update cases' overlay: the cyfr image is the compose file's own, so
# the image cyfr update switches is the one that runs.
update_overlay() {
  python3 -I - "$WORK/docker-compose.override.yml" <<'PY' || fail "the overlay holds no app image line to drop"
import sys
path = sys.argv[1]
text = open(path).read()
lines = "    image: ${PROOF_APP_IMAGE:?set PROOF_APP_IMAGE}\n    pull_policy: never\n"
assert text.count(lines) == 1
open(path, "w").write(text.replace(lines, "", 1))
PY
}

# The person and one message of theirs in their athanor (PERSON, THREAD,
# MARK), made in the running release.
person_data() {
  local signed_in written
  signed_in="$(cyfr_fixture person compose-proof-update)"
  PERSON="$(jget "$signed_in" user_id)"
  [ -n "$PERSON" ] && [ "$PERSON" != null ] || fail "the release fixture made nobody: '$signed_in'"
  MARK="$(mark)"
  written="$(cyfr_fixture thread "$PERSON" "$MARK")"
  THREAD="$(jget "$written" thread_id)"
  [ -n "$THREAD" ] && [ "$THREAD" != null ] || fail "the person's message was not written: '$written'"
  ok "the person $PERSON wrote $MARK in the thread $THREAD"
}

# Release `$1` serves the person's data: cyfr healthy, the compose file
# naming release `$1`'s image by its digest (`$2`), that image running, and
# its own read of the person's thread holding MARK.
data_served() {
  local image running_image want read
  await_healthy
  image="$(compose config --format json | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["services"]["cyfr"]["image"])')"
  [ "$image" = "ghcr.io/cyfrworks/cyfr:$1@$2" ] || fail "docker-compose.yml names $image for cyfr, not release $1's ghcr.io/cyfrworks/cyfr:$1@$2"
  want="$(docker image inspect --format '{{.Id}}' "ghcr.io/cyfrworks/cyfr:$1")"
  running_image="$(docker inspect --format '{{.Image}}' "$cyfr_id")"
  [ "$running_image" = "$want" ] || fail "cyfr runs the image $running_image, not release $1's $want"
  read="$(cyfr_fixture thread_read "$PERSON" "$THREAD")"
  [ "$(jget "$read" contents)" = "[\"$MARK\"]" ] || fail "release $1 does not serve the person's message $MARK: '$read'"
  ok "release $1 runs its own image and serves the person's message $MARK"
}

# The old release up as a project of the run's own, holding the person's
# data, then the new command line in place of the old, as the update's
# program step leaves it.
update_old_home() {
  step "the old release $OLD_VERSION, up, with the person's data"
  shim_install
  printf '%s\n' "ghcr.io/cyfrworks/cyfr@$NEW_DIGEST" "ghcr.io/cyfrworks/cyfr-locus@$LOCUS_DIGEST" >"$FAULTS/release-pulls"
  cli_ok up-old up
  await_healthy
  person_data
  data_served "$OLD_VERSION" "$OLD_DIGEST"
  CYFR="$NEW_CYFR"
  calls_reset
  ok "the command line is release $NEW_VERSION's now"
}

# What the project holds that an update writes, hashed: .env, every file
# of the old release's scaffold (the compose file and each managed file
# among them) as the project holds it now, and the backups folder's
# entries.
project_state() {
  (cd "$WORK" && {
    printf '%s\n' .env
    tar -tzf "$RELEASES/$TREE_VERSION/cyfr-scaffold.tar.gz" | sed 's|^\./||' | grep -v '/$'
  } | sort -u | while IFS= read -r f; do
    if [ -f "$f" ]; then sha256sum "$f"; else echo "missing $f"; fi
  done
   [ ! -e backups ] || echo "backups: $(ls -A backups)")
}

# The snapshot SNAPSHOT is complete.
snapshot_complete() {
  [ -f "$SNAPSHOT/snapshot.json" ] || fail "the update left no snapshot with its snapshot.json: '$SNAPSHOT'"
  [ "$(jget "$(cat "$SNAPSHOT/snapshot.json")" complete)" = true ] || fail "the snapshot $SNAPSHOT does not say complete: $(cat "$SNAPSHOT/snapshot.json")"
}

# The project's one snapshot, in SNAPSHOT.
only_snapshot() {
  local found
  found="$(find "$WORK/backups" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)"
  [ "$(printf '%s\n' "$found" | grep -c .)" = 1 ] || fail "the project holds not one snapshot but: '$found'"
  SNAPSHOT="$found"
  snapshot_complete
}

# The restore command the log `$1` printed, the one a person runs, for the
# folder CYFR_FOLDER names, which is not the account's own: its snapshot in
# SNAPSHOT, and in RESTORE_ARGS that setting and the command's words, as
# cyfr_cli takes them.
printed_restore() {
  local line
  line="$(sed -n 's/^  \(CYFR_FOLDER=.* \)cyfr \(restore .*\)$/\1\2/p' "$WORK/$1.log")"
  [ "$(printf '%s\n' "$line" | grep -c .)" = 1 ] || fail "the failed update printed not one cyfr restore command: $(tail -n 20 "$WORK/$1.log")"
  read -r -a RESTORE_ARGS <<<"$line"
  [ "${#RESTORE_ARGS[@]}" = 3 ] && [ "${RESTORE_ARGS[0]}" = "CYFR_FOLDER=$WORK" ] ||
    fail "the printed restore is not 'CYFR_FOLDER=$WORK cyfr restore SNAPSHOT': $line"
  SNAPSHOT="${RESTORE_ARGS[2]}"
  snapshot_complete
}

# The pulls cyfr update must make were made, through docker pull, before
# its first stop: both release images by the new manifest's digests, and
# Caddy and Tailscale by the digests the compose file pins, as written
# (apps/codex/cmd/update_test.go lists the same four).
pulled_before_stop() {
  python3 -I - "$FAULTS/calls" "ghcr.io/cyfrworks/cyfr@$NEW_DIGEST" "ghcr.io/cyfrworks/cyfr-locus@$LOCUS_DIGEST" \
    "$(pinned_ref caddy)" "$(pinned_ref tailscale/tailscale)" <<'PY' || fail "cyfr update did not pull what its release names before its stop: $(cat "$FAULTS/calls")"
import sys
calls = open(sys.argv[1]).read().splitlines()
stops = [i for i, c in enumerate(calls) if "stop" in c.split()]
assert stops, "no stop"
for ref in sys.argv[2:]:
    at = [i for i, c in enumerate(calls) if c == "pull " + ref]
    assert at and at[0] < stops[0], ref
PY
  ok "the four images were pulled before the stop"
}

# `$1` (caddy or tailscale/tailscale) as the old release's compose file
# names it for a pull: its repository and pinned digest.
pinned_ref() {
  printf '%s@%s\n' "$1" "$(pinned_digest "$1" "$WORK/docker-compose.yml")"
}

# The calls recorded so far are forgotten, for the next update's.
calls_reset() { : >"$FAULTS/calls"; }

update_success_case() {
  update_old_home
  step "update: cyfr update to $NEW_VERSION, confirmed"
  cli_ok update update --continue-as "$NEW_VERSION" --yes
  pulled_before_stop
  only_snapshot
  ok "snapshot $SNAPSHOT: $(python3 -I -c 'import json, sys; print(",".join(json.load(open(sys.argv[1]))["parts"]))' "$SNAPSHOT/snapshot.json")"
  data_served "$NEW_VERSION" "$NEW_DIGEST"
}

update_refused_case() {
  local before container started status
  update_old_home
  before="$(project_state)"
  container="$cyfr_id"
  started="$(docker inspect --format '{{.State.StartedAt}}' "$cyfr_id")"
  step "update-refused: cyfr update to $NEW_VERSION, whose schema is not the one this home's database was built from"
  status=0
  cli_run refused update --continue-as "$NEW_VERSION" --yes || status=$?
  [ "$status" -ne 0 ] || fail "cyfr update to another schema exited 0: $(tail -n 20 "$WORK/refused.log")"
  # The way back names the release the server that runs reports: the tree's,
  # since $OLD_VERSION is only the name this run gave its image.
  for said in "This CYFR's database was built from schema" \
    "there is no upgrade path between them, so nothing was stopped, and nothing else was changed (cyfr itself is now release $NEW_VERSION)." \
    "To keep it, put its own cyfr back: run 'cyfr update --version $TREE_VERSION', then 'cyfr up --force'."; do
    grep -qF -- "$said" "$WORK/refused.log" || fail "the refusal does not say \"$said\": $(tail -n 20 "$WORK/refused.log")"
  done
  ok "exit $status: $(grep -m1 -F "was built from schema" "$WORK/refused.log")"
  ! grep -qw stop "$FAULTS/calls" || fail "the refused update made a stop: $(grep -w stop "$FAULTS/calls")"
  [ "$(project_state)" = "$before" ] || fail "the refused update changed the project: $(diff <(printf '%s\n' "$before") <(project_state))"
  [ "$(compose ps -q cyfr)" = "$container" ] && [ "$(docker inspect --format '{{.State.StartedAt}}' "$container")" = "$started" ] ||
    fail "the refused update stopped or replaced cyfr"
  ok "the home was not stopped: cyfr is the container started at $started"
  data_served "$OLD_VERSION" "$OLD_DIGEST"
}

update_fail_case() {
  local status
  update_old_home
  step "update-fail: cyfr update to $NEW_VERSION, whose boot refuses"
  status=0
  cli_run fail update --continue-as "$NEW_VERSION" --yes || status=$?
  [ "$status" -ne 0 ] || fail "an update whose release refuses to boot exited 0: $(tail -n 20 "$WORK/fail.log")"
  for said in "Release $NEW_VERSION did not start" "the stack is left stopped." \
    "A service refused to boot, and its log says why:" '[Cyfr] FATAL: CYFR_CRYPTO_KEYRING must be JSON'; do
    grep -qF -- "$said" "$WORK/fail.log" || fail "the failed update does not say \"$said\": $(tail -n 20 "$WORK/fail.log")"
  done
  pulled_before_stop
  printed_restore fail
  [ -z "$(running)" ] || fail "the failed update left running: $(running)"
  ok "exit $status: left stopped, the FATAL line shown, ${RESTORE_ARGS[0]} cyfr ${RESTORE_ARGS[*]:1} printed, its snapshot complete"
  step "update-fail: ${RESTORE_ARGS[0]} cyfr ${RESTORE_ARGS[*]:1}, as the failure prints it, as the person"
  cli_run restore-fail "${RESTORE_ARGS[@]}" || fail "${RESTORE_ARGS[0]} cyfr ${RESTORE_ARGS[*]:1} exited non-zero: $(tail -n 20 "$WORK/restore-fail.log")"
  data_served "$OLD_VERSION" "$OLD_DIGEST"
}

update_interrupt_case() {
  local before cli job pid status
  update_old_home
  before="$(project_state)"

  step "update-interrupt: SIGINT while the update reads the roster offline, the stack stopped"
  : >"$FAULTS/pause-slots"
  cli_run int-stopped update --continue-as "$NEW_VERSION" --yes &
  job=$!
  cli="$(cli_pid int-stopped)"
  pid="$(await_paused)"
  [ -z "$(running)" ] || fail "the stack still runs while the update reads the roster offline: $(running)"
  pulled_before_stop
  kill -INT "$cli"
  kill -CONT "$pid"
  status=0
  wait "$job" || status=$?
  rm -f "$FAULTS/paused"
  [ "$status" -ne 0 ] || fail "the interrupted update exited 0: $(tail -n 20 "$WORK/int-stopped.log")"
  for said in "cyfr update was interrupted during the offline roster read" "The old stack was started again"; do
    grep -qF -- "$said" "$WORK/int-stopped.log" || fail "the interrupted update does not say \"$said\": $(tail -n 20 "$WORK/int-stopped.log")"
  done
  [ "$(project_state)" = "$before" ] || fail "the interrupted update changed the project: $(project_state)"
  data_served "$OLD_VERSION" "$OLD_DIGEST"

  step "update-interrupt: the command line killed while the update reads the roster offline"
  : >"$FAULTS/pause-slots"
  cli_run kill-stopped update --continue-as "$NEW_VERSION" --yes &
  job=$!
  cli="$(cli_pid kill-stopped)"
  pid="$(await_paused)"
  kill -KILL "$cli"
  kill -KILL "$pid"
  wait "$job" 2>/dev/null || true
  rm -f "$FAULTS/paused"
  [ -z "$(running)" ] || fail "the killed update's stack runs: $(running)"
  [ "$(project_state)" = "$before" ] || fail "the killed update changed the project: $(project_state)"
  ok "killed: the stack is stopped and the project as it was"
  cli_ok up-after-kill up
  ok "the next cyfr command started the old stack: $(grep -m1 -i update "$WORK/up-after-kill.log" || tail -n 1 "$WORK/up-after-kill.log")"
  data_served "$OLD_VERSION" "$OLD_DIGEST"

  step "update-interrupt: SIGINT while the new release starts"
  : >"$FAULTS/pause-up"
  cli_run int-start update --continue-as "$NEW_VERSION" --yes &
  job=$!
  cli="$(cli_pid int-start)"
  pid="$(await_paused)"
  grep -qF "ghcr.io/cyfrworks/cyfr:$NEW_VERSION@$NEW_DIGEST" "$WORK/docker-compose.yml" ||
    fail "the start paused before the compose file was switched"
  kill -INT "$cli"
  kill -CONT "$pid"
  status=0
  wait "$job" || status=$?
  rm -f "$FAULTS/paused"
  [ "$status" -eq 0 ] || fail "the update interrupted during its start exited $status: $(tail -n 20 "$WORK/int-start.log")"
  grep -qF "An interrupt arrived during the switch; the switch and the start ran to their end" "$WORK/int-start.log" ||
    fail "the update does not report the interrupt it ran past: $(tail -n 20 "$WORK/int-start.log")"
  data_served "$NEW_VERSION" "$NEW_DIGEST"
}

# ---------------------------------------------------------------------------
# runtime
# ---------------------------------------------------------------------------

# The environment value `$2` of service `$3` in the resolved project `$1`
# (compose config's JSON), or nothing.
service_env() {
  printf '%s' "$1" | python3 -I -c '
import json, sys
env = json.load(sys.stdin)["services"][sys.argv[2]].get("environment") or {}
print(env.get(sys.argv[1]) or "")' "$2" "$3"
}

# The console's call of r:local.files's function api#`$2` with the
# arguments `$3` (JSON), for the person whose session is `$1`: the session
# established as a request establishes it, with the interactive origin the
# console's admission path gives it (`CyfrWeb.ContextGuard`), then the
# console's adapter onto the operation catalog. Answers the function's ok
# value as JSON, or the case fails, an err result included.
files_run() {
  local answer
  answer="$(cyfr_rpc "[instance] = Cyfr.Instances.open_instances()
    answer =
      Arca.Instance.bind(instance, fn ->
        {:ok, console} = Sanctum.Caller.establish(instance, {:session, \"$1\"}, entry: :loopback, via: :screen)
        args = Jason.decode!(~S($3))

        case PrismWeb.Ops.call_tool(%{console | origin: :interactive}, \"execution.run\",
               %{\"reference\" => \"r:local.files:1.0.3\", \"function\" => \"api#$2\", \"args\" => args}) do
          {:ok, ran} -> %{ok: ran}
          {:error, reason} -> %{error: inspect(reason)}
        end
      end)
    IO.puts(\"RAN=\" <> Jason.encode!(answer))" | sed -n 's/^RAN=//p' | tail -1)"
  printf '%s' "$answer" | python3 -I -c '
import json, sys
ran = json.load(sys.stdin)["ok"]
assert ran["status"] == "completed", ran
result = ran["result"]
result = json.loads(result) if isinstance(result, str) else result
assert isinstance(result, dict) and "ok" in result, result
print(json.dumps(result["ok"]))' ||
    fail "the call of r:local.files api#$2 did not complete with an ok result: ${answer:0:800}"
}

runtime_case() {
  local shipped project workers host_api runtime_id health signed_in token cosign fill allowed mark written read_back why kvm_node tun_node
  step "the runtime's wiring is the shipped file's"
  shipped="$(cd "$WORK" && docker compose --project-name "$RUN-shipped" -f "$WORK/docker-compose.yml" config --format json)"
  project="$(compose config --format json)"
  workers="$(service_env "$project" CYFR_LOCUS_RUNTIME_WORKERS cyfr)"
  host_api="$(service_env "$project" LOCUS_RUNTIME_HOST_API_URL "$(table service)")"
  [ -n "$workers" ] && [ "$workers" = "$(service_env "$shipped" CYFR_LOCUS_RUNTIME_WORKERS cyfr)" ] ||
    fail "cyfr's worker URL '$workers' is not the shipped file's"
  [ -n "$host_api" ] && [ "$host_api" = "$(service_env "$shipped" LOCUS_RUNTIME_HOST_API_URL "$(table service)")" ] ||
    fail "the runtime's host API URL '$host_api' is not the shipped file's"
  [ -n "$(env_value CYFR_LOCUS_RUNTIME_ROOT)" ] && [ -n "$(env_value LOCUS_RUNTIME_KEY)" ] ||
    fail "the first run wrote no runtime root or derived key"
  ok "cyfr dispatches to $workers; the runtime calls $host_api; the root and its derived key are the first run's"

  step "the runtime is up and healthy"
  health="" runtime_id=""
  for _ in $(seq 1 120); do
    runtime_id="$(compose ps -q "$(table service)" 2>/dev/null || true)"
    [ -z "$runtime_id" ] || health="$(docker inspect --format '{{.State.Health.Status}}' "$runtime_id" 2>/dev/null || true)"
    [ "$health" = healthy ] && break
    sleep 1
  done
  [ "$health" = healthy ] ||
    fail "Locus is ${health:-not running} after 120 s: $(docker logs --tail 30 "$runtime_id" 2>&1 || true)"
  ok "Locus runs $LOCUS_IMAGE and is healthy, its runtime among its roles"

  step "the first run named the devices this runner has for a person's own computer, and the keeper gives what they make possible"
  kvm_node="$(stat -L -c '%F %t %T %g %a' /dev/kvm 2>/dev/null || true)"
  tun_node="$(stat -L -c '%F %t %T %g %a' /dev/net/tun 2>/dev/null || true)"
  why="$(keeper_wall_holds "$kvm_node" "$tun_node" "$(env_value CYFR_LOCUS_KVM)" "$(env_value CYFR_LOCUS_TUN)" "$(docker logs "$runtime_id" 2>&1)")" ||
    fail "$why"
  ok "CYFR_LOCUS_KVM='$(env_value CYFR_LOCUS_KVM)' and CYFR_LOCUS_TUN='$(env_value CYFR_LOCUS_TUN)' for /dev/kvm '${kvm_node:-none}' and /dev/net/tun '${tun_node:-none}'; the keeper's start line agrees"

  step "Locus runs under the keeper's seccomp profile, its guard under the stack's container profile"
  seccomp_holds "$(table service)" "$KEEPER_PROFILE"
  seccomp_holds "$(table guard)" "$CONTAINER_PROFILE" probe

  step "a person signed in on cyfr, as the release proofs sign one in"
  signed_in="$(cyfr_fixture person compose-proof-runtime)"
  token="$(jget "$signed_in" token)"
  [ -n "$token" ] && [ "$token" != null ] || fail "the release fixture signed nobody in: '$signed_in'"
  ok "operator@example.com is signed in"

  step "the person's athanor reads filled, as the sign-in's fill leaves it"
  # Polled through the product's own reading (Sanctum.Provisioning.status/1)
  # under one deadline; nothing but :ready lets the runs start.
  fill="$(cyfr_rpc "[instance] = Cyfr.Instances.open_instances()
    Arca.Instance.bind(instance, fn ->
      {:ok, ctx} = Sanctum.Caller.establish(instance, {:session, \"$token\"}, entry: :loopback, via: :screen)
      deadline = System.monotonic_time(:millisecond) + 120_000
      settle = fn settle ->
        case Sanctum.Provisioning.status(ctx) do
          :filling ->
            if System.monotonic_time(:millisecond) < deadline,
              do: (Process.sleep(250); settle.(settle)),
              else: :filling
          other -> other
        end
      end
      IO.puts(\"FILL=#{settle.(settle)}\")
    end)" | sed -n 's/^FILL=//p')"
  [ "$fill" = ready ] || fail "the person's athanor reads '${fill:-nothing}', not ready, within 120 s of the sign-in"
  ok "the athanor reads ready"

  step "the person answers Always to r:local.files's two storage lines, as the line card leaves it"
  # A run of the reagent stops at each guarded call no answer covers and
  # waits on the person's card; the person's standing allow of each
  # storage line the two runs raise, for their own runs, through the
  # console's question.set, covers both.
  allowed="$(cyfr_rpc "[instance] = Cyfr.Instances.open_instances()
    Arca.Instance.bind(instance, fn ->
      {:ok, console} = Sanctum.Caller.establish(instance, {:session, \"$token\"}, entry: :loopback, via: :screen)
      ctx = %{console | origin: :interactive}
      set = fn line ->
        {:ok, _} = PrismWeb.Ops.call_tool(ctx, \"question.set\", %{\"publisher\" => \"local\",
          \"name\" => \"files\", \"line\" => line, \"declaration_digest\" => Prima.Question.Line.digest(line),
          \"standing\" => %{\"effect\" => \"allow\", \"until\" => nil, \"caller\" => \"person\"}})
        line
      end
      IO.puts(\"ALLOWED=\" <> Enum.map_join([\"storage write data/\", \"storage read data/\"], \",\", set))
    end)" | sed -n 's/^ALLOWED=//p')"
  [ "$allowed" = "storage write data/,storage read data/" ] ||
    fail "the person's answers to r:local.files's storage lines were not written: ${allowed:-none}"
  ok "r:local.files may write and read data/ in the person's own runs"

  step "the person calls r:local.files on the runtime: a mark written, then read back"
  mark="$(mark)"
  written="$(files_run "$token" write-text "{\"path\": \"data/compose-proof.txt\", \"content\": \"$mark\"}")"
  [ "$(jget "$written" bytes)" = "${#mark}" ] || fail "the write answered $written"
  read_back="$(files_run "$token" read-text '{"path": "data/compose-proof.txt"}')"
  [ "$(jget "$read_back" content)" = "$mark" ] || fail "the read answered $read_back, not the mark $mark"
  ok "the runtime ran both: wrote ${#mark} bytes and read $mark back"

  step "the app image's cosign, as Compendium.Cosign finds it and as the cyfr service runs it"
  cosign="$(cyfr_rpc 'IO.puts("COSIGN=" <> (System.find_executable("cosign") || "none"))' | sed -n 's/^COSIGN=//p')"
  [ -n "$cosign" ] && [ "$cosign" != none ] || fail "the running cyfr finds no cosign on its PATH"
  # A one-off container of the cyfr service takes the service's fixed
  # addresses, which the running cyfr holds: the service stops first.
  compose stop cyfr >"$WORK/stop-cyfr.log" 2>&1 || fail "docker compose stop cyfr failed: $(cat "$WORK/stop-cyfr.log")"
  "$ROOT/scripts/cosign.sh" check run cyfr "${COMPOSE_CMD[@]}" run --rm --no-deps -T || fail "the cyfr service's cosign does not verify"
  ok "cyfr finds $cosign, which verifies keyed and keyless as the service runs it"

  kept_folder_round_trip
}

# A program's sign-in in a person's kept folder, on the Locus service's
# homes volume, comes back whole after `cyfr backup`, the volume's loss and
# `cyfr restore`: its bytes, its owner and group as numbers and its mode.
# The folder lies where the keeper lays a person's folder out
# (apps/locus/keeper/internal/home/disk.go), under a uid of the kept range,
# with no record of the keeper's, which leaves an unrecorded folder alone.
# Beside it lies a name of the longest the restore writes back, 4,095
# bytes as the archive names it from the kept root (keptNameMax in
# apps/codex/cmd/snapshot_homes.go), which comes back too; then one byte
# longer refuses the next backup before it stops anything. Every file
# here is empty but the sign-in: nothing written is large.
kept_folder_round_trip() {
  local volume file sign_in before after status long shapes
  step "a program's sign-in in a person's kept folder comes back whole after cyfr backup, the homes volume's loss and cyfr restore"
  cli_ok homes-up up
  await_healthy
  volume="$(jget "$(compose config --format json)" volumes homes name)"
  [ -n "$volume" ] && [ "$volume" != null ] || fail "the project's configuration names no homes volume"
  file=/k/0a1b/programs/mcp_proof/.config/sign-in
  sign_in="$(mark)"
  docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-kept-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} --network none --user 0 \
    -v "$volume:/k" --entrypoint sh "$IMAGE" -c "set -e; mkdir -p ${file%/*}; printf %s '$sign_in' > $file; chown -R 40001:40001 /k/0a1b; chmod -R 700 /k/0a1b; chmod 600 $file" ||
    fail "the person's kept folder could not be written"
  kept_file() {
    docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-kept-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} --network none --user 0 \
      -v "$volume:/k:ro" --entrypoint sh "$IMAGE" -c "stat -c '%u %g %a %s' $file && cat $file"
  }
  # kept_long LEAF_BYTES: an empty file under 20 folders of 200 bytes in
  # the person's /work, its name from the kept root ./0a1b/work/... of
  # 4,032 + LEAF_BYTES bytes.
  kept_long() {
    docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-kept-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} --network none --user 0 \
      -v "$volume:/k" --entrypoint sh "$IMAGE" -c 'set -e; mkdir -p /k/0a1b/work; cd /k/0a1b/work; d=$(printf "d%.0s" $(seq 200)); i=0
        while [ $i -lt 20 ]; do mkdir -p $d; cd $d; i=$((i+1)); done
        : > "$(printf "l%.0s" $(seq '"$1"'))"; chown -R 40001:40001 /k/0a1b'
  }
  # kept_longest: the length of the longest name under the kept root, as
  # the archive names it.
  kept_longest() {
    docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-kept-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} --network none --user 0 \
      -e LC_ALL=C -v "$volume:/k:ro" --entrypoint sh "$IMAGE" -c 'cd /k && find . -printf "%p\n" | awk "{ if (length(\$0) > n) n = length(\$0) } END { print n }"'
  }
  # kept_shapes: folders whose own modes close them to root without
  # DAC_OVERRIDE once tar has made or handed them over: a 0555 folder
  # with a 0444 file, as a Go module cache keeps them; a 0000 folder with
  # a file; a link inside a 0555 folder; one file under two names in two
  # 0700 folders. kept_shapes_read lists them whole: every entry's owner,
  # group, mode, type, link target and link count, each file's bytes, and
  # whether the two names are one file.
  kept_shapes() {
    docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-kept-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} --network none --user 0 \
      -v "$volume:/k" --entrypoint sh "$IMAGE" -c 'set -e; s=/k/0a1b/work/shapes; mkdir -p $s/gomod/mod $s/closed $s/ro $s/a $s/b
        printf module > $s/gomod/mod/go.mod; printf closed > $s/closed/file; ln -s go.mod $s/ro/link; printf one > $s/a/one; ln $s/a/one $s/b/two
        chown -R 40001:40001 /k/0a1b; chmod 0444 $s/gomod/mod/go.mod; chmod 0555 $s/gomod/mod $s/gomod $s/ro; chmod 0000 $s/closed; chmod 0700 $s/a $s/b'
  }
  kept_shapes_read() {
    docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-kept-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} --network none --user 0 \
      -v "$volume:/k:ro" --entrypoint sh "$IMAGE" -c 'set -e; cd /k/0a1b/work/shapes; find . -printf "%p %U %G %m %y %l %n\n" | sort
        find . -type f -exec md5sum {} + | sort; [ a/one -ef b/two ] && echo "a/one and b/two are one file"'
  }
  kept_shapes || fail "the folders of closed modes could not be written"
  shapes="$(kept_shapes_read)" || fail "the folders of closed modes could not be read before the backup"
  kept_long 63 || fail "the name at the limit could not be written"
  [ "$(kept_longest)" = 4095 ] || fail "the longest name under the kept root is $(kept_longest) bytes, not 4095"
  before="$(kept_file)" || fail "the sign-in could not be read before the backup"
  backup_take homes-backup
  python3 -I -c 'import json, sys; sys.exit("homes" not in json.load(open(sys.argv[1]))["parts"])' "$SNAPSHOT/snapshot.json" ||
    fail "the snapshot $SNAPSHOT lists no part homes: $(cat "$SNAPSHOT/snapshot.json")"
  cli_ok homes-down down
  docker volume rm "$volume" >"$WORK/homes-rm.log" 2>&1 || fail "the homes volume could not be removed: $(cat "$WORK/homes-rm.log")"
  status=0
  cli_run homes-restore restore "$SNAPSHOT" || status=$?
  [ "$status" -eq 0 ] || fail "cyfr restore exited $status: $(tail -n 20 "$WORK/homes-restore.log")"
  after="$(kept_file)" || fail "the sign-in is not there after the restore: $(tail -n 20 "$WORK/homes-restore.log")"
  [ "$after" = "$before" ] || fail "the sign-in reads '$after' after the restore, '$before' before the backup"
  long="$(kept_longest)"
  [ "$long" = 4095 ] || fail "the name of 4,095 bytes did not come back: the longest is $long"
  [ "$(kept_shapes_read)" = "$shapes" ] || fail "the folders of closed modes did not come back as they were: $(diff <(printf '%s\n' "$shapes") <(kept_shapes_read) | head -n 20)"
  ok "a 0555 folder with a 0444 file, a 0000 folder with a file, a link in a 0555 folder and one file under two names in two 0700 folders are back, each entry's owner, group, mode, link and bytes as they were"
  ok "the sign-in is back: $(printf '%s' "$after" | head -n 1) (uid, gid, mode, bytes), its bytes the same, and the name of 4,095 bytes with it"

  step "a name of 4,096 bytes in a person's kept folder refuses cyfr backup before it stops anything"
  await_healthy
  kept_long 64 || fail "the name past the limit could not be written"
  status=0
  cli_run homes-long backup || status=$?
  [ "$status" -ne 0 ] || fail "cyfr backup took a snapshot of a name no restore can write back: $(tail -n 20 "$WORK/homes-long.log")"
  grep -qF "the folders programs keep hold a path too long for a restore to put back, in a folder the keeper has no record of" "$WORK/homes-long.log" &&
    grep -qF "; nothing was stopped or changed" "$WORK/homes-long.log" ||
    fail "cyfr backup refused otherwise: $(tail -n 20 "$WORK/homes-long.log")"
  ! grep -q 'llllllll\|dddddddd' "$WORK/homes-long.log" || fail "the refusal says a name from the person's folder"
  await_healthy
  ok "cyfr backup refused it in its own words before it stopped anything, and the stack runs"
}

# ---------------------------------------------------------------------------
# The run
# ---------------------------------------------------------------------------

if [ "${COMPOSE_PROOF_SKIP_BUILD:-}" != 1 ]; then
  step "building the app image from this tree as the publication job does"
  apt_key=$("$ROOT/scripts/apt-key.sh") || fail "Debian's archive could not be read for the build's key"
  build_args=(--build-arg "APT_REFRESH=$apt_key")
  if [ "$CASE" = enterprise ]; then
    build_args+=(--build-arg CYFR_RELEASE=cyfr_enterprise --build-context "enterprise=$ROOT/apps/enterprise")
  fi
  docker build -f "$ROOT/Dockerfile" "${build_args[@]}" -t "$IMAGE" "$ROOT" \
    >"$WORK/build.log" 2>&1 || {
    tail -n 60 "$WORK/build.log" >&2
    fail "the app image did not build"
  }
  ok "built $IMAGE"
fi
docker image inspect "$IMAGE" >/dev/null 2>&1 || fail "the image $IMAGE is not built"
[ -z "$LOCUS_IMAGE" ] || docker image inspect "$LOCUS_IMAGE" >/dev/null 2>&1 ||
  fail "the Locus image $LOCUS_IMAGE is not built"

sweep_dead_runs
project_new

case "$CASE" in
  bind)
    bind_case
    ;;
  modes)
    modes_case
    ;;
  interrupt)
    interrupt_case
    ;;
  restore-identity)
    restore_identity_case
    ;;
  shutdown | restore | restore-person)
    step "up: no browser address, as a project of this run's own"
    cli_ok up-none up
    expect_head none localhost
    case "$CASE" in
      shutdown) shutdown_case ;;
      restore) restore_case ;;
      restore-person) restore_person_case ;;
    esac
    ;;
  enterprise) enterprise_case ;;
  update) update_success_case ;;
  update-refused) update_refused_case ;;
  update-fail) update_fail_case ;;
  update-interrupt) update_interrupt_case ;;
  runtime)
    # The head's predicate holds the project to cyfr and its proxy alone;
    # this case runs the runtime beside them, and its subject is the
    # runtime's wiring, not the access head.
    step "up: no browser address, with the runtime, as a project of this run's own"
    cli_ok up-none up
    await_healthy
    runtime_case
    ;;
esac

echo
echo "compose proof: $CASE passed"
