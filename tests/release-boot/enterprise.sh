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
set -euo pipefail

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
