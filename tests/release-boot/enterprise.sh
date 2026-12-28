#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The `cyfr_enterprise` release (root mix.exs), the hosting application's,
# assembled from the full tree as release.sh assembles `cyfr` (MIX_ENV=prod),
# in a build folder of its own, then booted bare. Two cases, in order:
#
#   assembled  of the umbrella's applications its .rel names exactly prima,
#              arca, sanctum, cyfr and enterprise; the config providers Mix
#              stores in its sys.config are config/runtime.exs's reader and
#              then `Enterprise.Hosting.ConfigProvider`; and LICENSE,
#              FAIR_SOURCE.md and LICENSES/, both licence texts, sit in its
#              root, each the checkout's.
#
#   bare       started naming no CYFR: no CYFR_INSTANCE_ID, keyring, link
#              key, setup token or storage setting, only the host's own (no
#              browser address, a key base, its listeners' ports, the pinned
#              validator) and a data path of its own (CYFR_DATA_PATH). Once
#              it answers `bin/cyfr_enterprise rpc`, its five applications are
#              started, the provider has set the hosting resolver and the data
#              root, CYFR_DATA_PATH, the host's index is ready
#              (`Enterprise.Hosting.Index.ready?/0`) on its file in the host's
#              state, the machine is ready with no CYFR open (its loopback
#              listener answers /api/health/ready 200, `{"status": "ready",
#              "checks": {}}`), the boot log holds no refusal and the release
#              still runs. Then it is stopped, and nothing of it runs.
#
# Usage:  tests/release-boot/enterprise.sh
#
# RELEASE_BOOT_READY_TIMEOUT bounds the seconds the boot has to answer
# (180), and RELEASE_BOOT_KEEP=1 keeps the scratch directory and its log.
#
# With RELEASE_BOOT_STACK=v2 the hosting release is `cyfr-hostd`, which runs
# many homes of `cyfrd` and `cyfr-teller` on one machine, and neither case above
# is run. What a node's operator and the people of its homes do is, by the
# operator's own commands and through the daemon's router
# (tests/multi-home-smoke/hosted.sh). Five cases, on two homes:
#
#   made     the operator makes each home and is given one link that sets it
#            up; a name that is taken makes none. Making one opens nothing.
#   set up   the first request opens a home. Its first person sets it up by
#            the link, signed in by their passkey, and administers it; the link
#            is good once. Whoever a home lets in is told, once in an answer, to
#            keep to TLS (contracts/vectors/transport_security.json).
#   sleeps   a home nobody asks for closes by itself, and one its operator
#            closes is closed; each is opened by the next request, and its
#            person is signed in still.
#   apart    after both have slept, the session of one home's person is none at
#            the other, whichever of the two is asked, and is good at its own.
#   removed  no home is removed by a command that does not say it is meant
#            (--yes, where no terminal asks). One that says so removes it, open
#            as it is and named by its hostname, with its folder, its groups
#            and its processes; its name is no home's and is told nothing of
#            TLS, and the other home is as it was. The daemon then ends well,
#            and has written down no credential and no home's name.
#
# It needs Docker Engine 28 or later on a cgroup v2 host, Go, Node, Python and
# what builds the release, which RELEASE_BOOT_IMAGE takes out of an image and
# RELEASE_BOOT_SKIP_BUILD=1 reuses. Built, it takes about a quarter
# of a minute.
set -euo pipefail

if [ "${RELEASE_BOOT_STACK:-v1}" = v2 ]; then
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-release-hosting-XXXXXX")"
  # shellcheck source=release.sh
  source "$(cd "$(dirname "$0")" && pwd)/release.sh"
  # shellcheck source=../multi-home-smoke/hosted.sh
  source "$ROOT/tests/multi-home-smoke/hosted.sh"
  cd "$ROOT"

  BEGAN=$SECONDS
  ok() { printf 'ok %3ss  %s\n' "$((SECONDS - BEGAN))" "$*"; }
  cleanup() {
    local code=$?
    [ "$code" -eq 0 ] || hosted_said
    hosted_clear || [ "$code" -ne 0 ] || code=1
    if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then echo "kept $WORK"; else rm -rf "${WORK:?}"; fi
    exit "$code"
  }
  trap cleanup EXIT

  # sets_up CELL NAME: the session cookie of NAME, who sets the home up, in TOKEN.
  sets_up() {
    local answer
    answer="$(server_fixture "$1" sets-up "$2")"
    [ -n "$answer" ] || fail "$2 did not set https://$(cell_value "$1" CYFR_HOST) up"
    TOKEN="$(field "$answer" token)"
    LOG_SECRETS+=("$TOKEN")
    [ "$(field "$answer" administrator)" = true ] || fail "whoever set https://$(cell_value "$1" CYFR_HOST) up does not administer it"
  }
  # answers CELL COOKIE STATUS WHAT: a call at the home by the cookie. Whoever
  # asks at a home's name is told to keep to TLS, let in or not.
  answers() {
    local status
    status="$(hosted_call "$1" "$2")" || fail "$4: no answer"
    [ "$status" = "$3" ] || fail "$4: $status, not $3"
    [ "$(hosted_keeps_to_tls)" = "$HOSTED_KEEPS_TO_TLS" ] ||
      fail "$4: its Strict-Transport-Security is '$(hosted_keeps_to_tls)', not '$HOSTED_KEEPS_TO_TLS' once"
  }
  # traces CELL: whatever the daemon's machine has by the home's id: folders,
  # groups and processes.
  traces() {
    docker exec --interactive "$HOSTED_NAME" sh -c 'read -r id
      find "$0" /sys/fs/cgroup -name "*$id*"
      grep -l "$id" /proc/[0-9]*/cgroup 2>/dev/null || true' "$HOSTED_ROOT" <"$1/id"
  }

  hosted_build
  step "cyfr-hostd, which closes a home that nobody asked for within five seconds"
  hosted_start --quiet 5s

  # --- made ------------------------------------------------------------------

  ALPHA="$WORK/alpha" BETA="$WORK/beta"
  hosted_home "$ALPHA" alpha.test
  hosted_home "$BETA" beta.test
  if hosted home create --address https://alpha.test >"$WORK/again" 2>&1; then fail "a second home has the name alpha.test"; fi
  ! grep -q CYFR_ "$WORK/again" || fail "a home that was not made has an id or a link"
  hosted_is "$ALPHA" closed
  hosted_is "$BETA" closed
  ok "two homes are made, each with one setup link, and neither is open"

  # --- set up ----------------------------------------------------------------

  cp "$ALPHA/setup" "$WORK/used"
  sets_up "$ALPHA" alice
  alice="$TOKEN"
  hosted_is "$ALPHA" open
  hosted_is "$BETA" closed
  sets_up "$BETA" bob
  bob="$TOKEN"
  answers "$ALPHA" "$alice" 200 "whoever set alpha.test up calls it"
  answers "$BETA" "$bob" 200 "whoever set beta.test up calls it"
  mv "$WORK/used" "$ALPHA/setup"
  if [ -n "$(server_fixture "$ALPHA" sets-up mallory 2>"$WORK/refused")" ]; then fail "a setup link that was used sets the home up again"; fi
  grep -qE '^sets-up: /auth/setup: 4[0-9][0-9] ' "$WORK/refused" || fail "alpha.test did not refuse the setup link that was used"
  rm "$ALPHA/setup"
  ok "each home's first person sets it up by its link and administers it, and the link is good once"

  # --- sleeps ----------------------------------------------------------------

  hosted_is "$ALPHA" closed 60
  hosted_is "$BETA" closed 60
  answers "$ALPHA" "$alice" 200 "alpha.test, which closed by itself, is asked for by its person"
  hosted_is "$ALPHA" open
  hosted_is "$BETA" closed
  hosted home close "$(cat "$ALPHA/id")" || fail "the operator could not close alpha.test"
  hosted_is "$ALPHA" closed
  answers "$ALPHA" "$alice" 200 "alpha.test, which its operator closed, is asked for by its person"
  ok "a home that is quiet closes by itself or by its operator, and opens to its person as it is asked for"

  # --- apart -----------------------------------------------------------------

  answers "$BETA" "$bob" 200 "beta.test, which slept too, is asked for by its person"
  answers "$BETA" "$alice" 401 "beta.test is called by the session of alpha.test's person"
  answers "$ALPHA" "$bob" 401 "alpha.test is called by the session of beta.test's person"
  answers "$ALPHA" "$alice" 200 "alpha.test is called by its own person after that"
  answers "$BETA" "$bob" 200 "beta.test is called by its own person after that"
  ok "a session is its own home's alone, after both have slept"

  # --- removed ---------------------------------------------------------------

  hosted home open "$(cat "$ALPHA/id")" || fail "the operator could not open alpha.test"
  # No terminal asks here, so the word that it is meant is the command's own.
  if hosted home remove "$(cat "$ALPHA/id")" >"$WORK/unmeant" 2>&1; then fail "a home was removed by a command that did not say it is meant"; fi
  grep -qF -- '--yes' "$WORK/unmeant" || fail "a removal that is refused does not name --yes: $(cat "$WORK/unmeant")"
  answers "$ALPHA" "$alice" 200 "alpha.test, whose removal was refused, is asked for by its person"
  for kind in "$HOSTED_ROOT/homes/" /sys/fs/cgroup/ /proc/; do
    [[ "$(traces "$ALPHA")" == *"$kind"* ]] || fail "an open home has nothing below $kind, so that nothing is told of one that is gone"
  done
  # It is closed for that by the command itself, which names what it removed.
  removed="$(hosted home remove alpha.test --yes)" || fail "the operator could not remove alpha.test"
  [ "$removed" = "removed $(cat "$ALPHA/id") alpha.test" ] || fail "the removal of alpha.test printed '$removed'"
  left="$(traces "$ALPHA")"
  [ -z "$left" ] || fail "alpha.test is removed, and this is left of it: $(paste -sd ' ' - <<<"$left")"
  [ -z "$(hosted_listed "$ALPHA")" ] || fail "alpha.test is removed, and is listed"
  status="$(hosted_status alpha.test /)"
  [ "$status" = 421 ] || fail "a home that is removed answers $status at its name, not 421"
  [ -z "$(hosted_keeps_to_tls)" ] || fail "a name that is no home's is told Strict-Transport-Security: $(hosted_keeps_to_tls)"
  answers "$BETA" "$bob" 200 "beta.test is called by its person once alpha.test is gone"
  hosted_stop
  for secret in "${LOG_SECRETS[@]}" alpha.test beta.test; do
    ! grep -qF -- "$secret" "$HOSTED/boot.log" || fail "cyfr-hostd wrote down a credential or a home's name"
  done
  ok "a home is removed by who says it is meant alone, open as it is, with all it had; its name is no home's, and the other home is as it was"

  step "cyfr-hostd makes homes, opens them as they are asked for, keeps them apart and removes them"
  exit 0
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-release-enterprise-XXXXXX")"
# Spelled as the release expands CYFR_DATA_PATH, so the data root it
# answers compares as text.
WORK="$(cd "$WORK" && pwd)"
# shellcheck source=release.sh
source "$(cd "$(dirname "$0")" && pwd)/release.sh"
cd "$ROOT"

NAME=cyfr_enterprise
BUILD_PATH="$ROOT/_build/prod_release_enterprise"
REL="$BUILD_PATH/rel/$NAME"
# The umbrella's applications this release carries.
PRODUCT="arca cyfr enterprise prima sanctum"

HOST="$WORK/host"
DATA="$HOST/data"
LOG="$HOST/boot.log"
HOST_PID=""
# A key base of the run's own, in hexadecimal so a printed log is masked
# by a plain substitution.
KEY_BASE="$(od -An -N48 -tx1 /dev/urandom | tr -d ' \n')"
# What a boot that refused or died prints.
REFUSALS='FATAL|Kernel pid terminated|application_start_failure|Application [a-z_]+ exited'

# The scratch directory goes even when a stop fails, so the stop runs in a
# subshell, whose exit ends only that subshell; its failure still fails
# the run.
cleanup() {
  local code=$?
  if [ "$code" -ne 0 ] && [ -f "$LOG" ]; then
    echo "----- the last 200 lines of the boot log -----" >&2
    tail -n 200 "$LOG" | sed "s/$KEY_BASE/[secret]/g" >&2
  fi
  ( host_stop ) || [ "$code" -ne 0 ] || code=1
  if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then
    echo "kept $WORK"
  else
    rm -rf "$WORK"
  fi
  exit "$code"
}
trap cleanup EXIT

# Run a command with the bare host's environment and nothing else of the
# caller's, from the host's directory, so whatever the release writes
# beside itself lands there, with crash dumps off, as release.sh's cells
# run.
host_env() {
  (
    cd "$HOST" || exit 1
    env -i \
      HOME="$HOST/home" PATH="$PATH" LANG="${LANG:-en_US.UTF-8}" TERM="${TERM:-dumb}" \
      ERL_CRASH_DUMP_SECONDS=0 \
      RELEASE_NODE="$NODE" \
      CYFR_BROWSER=none \
      CYFR_SECRET_KEY_BASE="$KEY_BASE" \
      CYFR_PORT="$PORT" \
      CYFR_HOST_API_PORT="$HOST_API_PORT" \
      CYFR_WASM_TOOLS="$ROOT/_tools/wasm-tools" \
      CYFR_DATA_PATH="$DATA" \
      "$@"
  )
}

# The Elixir expression `$1` evaluated in the running host
# (`bin/cyfr_enterprise rpc`), bounded, its output on stdout.
host_rpc() {
  host_env timeout -k 5 30 "$REL/bin/$NAME" rpc "$1"
}

# Whether the release's `start` is still running.
host_running() {
  [ -n "$HOST_PID" ] || return 1
  case "$(ps -o stat= -p "$HOST_PID" 2>/dev/null)" in '' | Z*) return 1 ;; esac
}

# Stop the host, if started: the release's own stop, then, for a VM that
# did not take it, the signal by its VM's name (RELEASE_NODE). `start` runs
# the VM as a child of its shell, so signalling that shell would leave it
# running.
host_stop() {
  [ -n "$HOST_PID" ] || return 0
  host_env "$REL/bin/$NAME" stop >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do
    host_running || break
    sleep 1
  done
  # The name ends there: another run's name may begin with this one.
  pkill -f "sname $NODE( |\$)" 2>/dev/null || true
  wait "$HOST_PID" 2>/dev/null || true
  HOST_PID=""
  for _ in $(seq 1 30); do
    pgrep -f "sname $NODE( |\$)" >/dev/null || return 0
    sleep 1
  done
  fail "the host's VM ($NODE) outlived its stop"
}

# Erlang's own reader (`file:consult/1`) of the term file `$2`, answering
# per `$1`: `applications`, each application a .rel names, or `providers`,
# each config provider a sys.config stores, one a line.
erlang_read() {
  erl -noshell -eval '
    [What, File] = init:get_plain_arguments(),
    case {What, file:consult(File)} of
      {"applications", {ok, [{release, _, _, Apps}]}} ->
        [io:format("~s~n", [element(1, App)]) || App <- Apps];
      {"providers", {ok, [Config]}} ->
        Elixir = proplists:get_value(elixir, Config, []),
        #{providers := Providers} = proplists:get_value(config_provider_init, Elixir),
        [io:format("~s~n", [element(1, Provider)]) || Provider <- Providers]
    end,
    halt().' -extra "$1" "$2"
}

step "building the $NAME release from the full tree (MIX_ENV=prod)"
[ -d "$ROOT/apps/enterprise" ] || fail "the tree holds no apps/enterprise, which the $NAME release carries"
"$ROOT/scripts/wasm-tools.sh" install "$ROOT/_tools" >/dev/null ||
  fail "the pinned wasm-tools could not be installed"
release_assemble "$NAME"

# ---------------------------------------------------------------------------
# Case 1: what the release was assembled from
# ---------------------------------------------------------------------------

vsn="$(cut -d' ' -f2 "$REL/releases/start_erl.data")"
[ -n "$vsn" ] && [ -d "$REL/releases/$vsn" ] || fail "the release names no version of its own in releases/start_erl.data"

step "its .rel names, of the umbrella's applications, the core's four and the hosting application"
applications="$(erlang_read applications "$REL/releases/$vsn/$NAME.rel")" ||
  fail "the release's .rel could not be read"
umbrella="$(for mix in "$ROOT"/apps/*/mix.exs; do basename "$(dirname "$mix")"; done)"
carried="$(grep -Fxf <(printf '%s\n' "$umbrella") <<<"$applications" | sort | paste -sd ' ' -)" || true
[ "$carried" = "$PRODUCT" ] ||
  fail "the release carries the umbrella's applications '$carried', not '$PRODUCT'"
echo "the umbrella's applications in $NAME.rel: $carried"

step "its config providers are config/runtime.exs's reader, then the hosting application's"
providers="$(erlang_read providers "$REL/releases/$vsn/sys.config" | paste -sd ' ' -)" ||
  fail "the release's sys.config could not be read"
[ "$providers" = "Elixir.Config.Reader Elixir.Enterprise.Hosting.ConfigProvider" ] ||
  fail "the release's config providers are '$providers'"
echo "config providers: $providers"

step "both licences' notices sit in the release's root, each the checkout's"
for file in LICENSE FAIR_SOURCE.md LICENSES/Apache-2.0.txt LICENSES/FSL-1.1-Apache-2.0.txt; do
  [ -f "$REL/$file" ] || fail "the release's root holds no $file"
done
for file in LICENSE FAIR_SOURCE.md; do
  cmp -s "$ROOT/$file" "$REL/$file" || fail "the release's $file is not the checkout's"
done
diff -r "$ROOT/LICENSES" "$REL/LICENSES" >/dev/null || fail "the release's LICENSES/ is not the checkout's"
echo "LICENSE, FAIR_SOURCE.md and LICENSES/ ($(cd "$REL/LICENSES" && echo *)) are the checkout's"

# ---------------------------------------------------------------------------
# Case 2: booted bare
# ---------------------------------------------------------------------------

step "booting the release bare: no CYFR named, a data path of its own"
mkdir -p "$DATA" "$HOST/home"
host_env "$REL/bin/$NAME" start >>"$LOG" 2>&1 &
HOST_PID=$!

# The host's applications, the provider's settings and the index's
# readiness, as one JSON line.
probe='apps = for {app, _, _} <- Application.started_applications(), do: Atom.to_string(app)
IO.puts("HOST=" <> Jason.encode!(%{
  started: apps,
  ready: Enterprise.Hosting.Index.ready?(),
  resolver: inspect(Application.get_env(:cyfr, :instance_resolver)),
  data_root: Application.get_env(:enterprise, :data_root)
}))'

# Whether the answer `$1` has the product's applications started and the
# index ready.
answered() {
  python3 -I -c '
import json, sys
answer = json.loads(sys.argv[1])
sys.exit(0 if set(sys.argv[2].split()) <= set(answer["started"]) and answer["ready"] is True else 1)' \
    "$1" "$PRODUCT" 2>/dev/null
}

answer="" closes=$((SECONDS + READY_TIMEOUT))
while :; do
  if grep -Eq "$REFUSALS" "$LOG"; then fail "the release refused its boot or died: $(grep -Em1 "$REFUSALS" "$LOG")"; fi
  host_running || fail "the release exited while booting"
  answer="$(host_rpc "$probe" 2>/dev/null | sed -n 's/^HOST=//p' | tail -1)" || answer=""
  if [ -n "$answer" ] && answered "$answer"; then break; fi
  [ "$SECONDS" -lt "$closes" ] || fail "the release did not answer with its applications started and its index ready within ${READY_TIMEOUT}s${answer:+ (its last answer: $answer)}"
  sleep 1
done

step "its five applications are started, and the provider set the resolver and the data root"
started="$(field "$answer" started | python3 -I -c '
import json, sys
print(" ".join(sorted(set(json.load(sys.stdin)) & set(sys.argv[1].split()))))' "$umbrella")"
[ "$started" = "$PRODUCT" ] || fail "the umbrella's applications started are '$started', not '$PRODUCT'"
[ "$(field "$answer" resolver)" = Enterprise.Hosting.Resolver ] ||
  fail "the host's resolver is $(field "$answer" resolver), not Enterprise.Hosting.Resolver"
[ "$(field "$answer" data_root)" = "$DATA" ] ||
  fail "the hosting application's data root is $(field "$answer" data_root), not CYFR_DATA_PATH ($DATA)"
echo "started: $started; resolver: $(field "$answer" resolver); data root: $(field "$answer" data_root)"

step "the index is ready on its file in the host's state"
[ -f "$DATA/host/index.db" ] || fail "the host's state holds no index.db under $DATA/host"
echo "ready: $(field "$answer" ready), on $DATA/host/index.db"

step "the machine is ready with no CYFR open: its loopback listener answers readiness"
ready_status="$(curl -sS -m 10 -o "$HOST/ready.json" -w '%{http_code}' "http://127.0.0.1:$PORT/api/health/ready")" ||
  fail "GET /api/health/ready on 127.0.0.1:$PORT did not answer"
python3 -I -c '
import json, sys
sys.exit(0 if json.load(open(sys.argv[1])) == {"status": "ready", "checks": {}} else 1)' "$HOST/ready.json" 2>/dev/null &&
  [ "$ready_status" = 200 ] ||
  fail "GET /api/health/ready on 127.0.0.1:$PORT answered $ready_status $(head -c 300 "$HOST/ready.json"), not 200 {\"status\": \"ready\", \"checks\": {}}"
echo "GET /api/health/ready -> $ready_status $(cat "$HOST/ready.json")"

step "the boot refused nothing, and the release still runs"
if grep -Eq "$REFUSALS" "$LOG"; then fail "the boot log holds a refusal: $(grep -Em1 "$REFUSALS" "$LOG")"; fi
host_running || fail "the release exited after it answered"
[ "$(host_rpc 'IO.puts("HOST=running")' 2>/dev/null | sed -n 's/^HOST=//p' | tail -1)" = running ] ||
  fail "the release no longer answers rpc"
echo "no refusal in $(wc -l <"$LOG") lines of boot log; the release answers"

step "stopping the release leaves nothing of it running"
host_stop
if pgrep -f "sname $NODE( |\$)" >/dev/null; then fail "a VM named $NODE still runs"; fi
# Any answer, an error status included, is a listener still there.
if curl -s -m 2 -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; then fail "something still answers on 127.0.0.1:$PORT"; fi
echo "no VM named $NODE, nothing on 127.0.0.1:$PORT"

step "the $NAME release is assembled with its five applications and both licences, and boots bare"
