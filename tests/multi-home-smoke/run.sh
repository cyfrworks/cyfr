#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The multi-home smoke on V2: two homes of `cyfrd`, alpha.test and beta.test,
# under one real `cyfr-hostd` (hosted.sh), whose router is all that is before
# them behind the harness's HTTPS front.
#
#   RELEASE_BOOT_STACK=v2 tests/multi-home-smoke/run.sh
#
# One person sets both homes up, so that whatever keeps their two sessions
# apart is the homes and not who they are. Then every browser of the harness's
# matrix finds (smoke.mjs):
#
#   home        each home's own page answers over HTTPS under the run's
#               authority, is a secure context whose `crypto.subtle`
#               digests, is framed by nothing, and tells the browser once to
#               keep to TLS (contracts/vectors/transport_security.json)
#   unsigned    two names the run's authority did not sign, one signed by
#               a stranger and one presenting a home's certificate, are
#               refused
#   unknown     a name the authority signed and the daemon has no home of is
#               misdirected (421), sets no cookie and says nothing of TLS
#   passkey     each home lets its person in by their passkey and calls them
#               by the cookie it then set; what the passkey signed for the
#               other home is refused, and sets none
#   cookies     a home's session cookie is `__Host-`, its own host's alone
#               and read by no script; it, a cookie a home's script sets and
#               one set for all of `.test` never reach the other home; and
#               taken there all the same, a session is none (401)
#   framed      a framed request to either home, from either, is refused
#               (403) and sets no cookie
#   fragment    the harness's fragment fixture carries 16 KiB from one home
#               to the other and back by top-level navigations, intact, and
#               never sends it
#
# Last, with both homes closed, a name that is no home's is misdirected and
# opens neither; and the daemon ends well and has written down no credential.
#
# It writes multi-home-smoke.json and multi-home-smoke.md into PROOF_OUT, and
# MULTI_HOME_SMOKE_FAULT breaks it on purpose, as run.sh says: `unsigned` has
# the stranger sign beta.test, and `silent` has the daemon's operator hold beta
# closed before the browsers start.
#
# It needs what enterprise.sh beside release.sh needs, and OpenSSL. Built, it
# takes about a quarter of a minute.
set -euo pipefail

export RELEASE_BOOT_STACK=v2
FAULT="${MULTI_HOME_SMOKE_FAULT:-}"
case "$FAULT" in
  "" | unsigned | silent) ;;
  *)
    echo "MULTI_HOME_SMOKE_FAULT is unsigned or silent, not '$FAULT'" >&2
    exit 64
    ;;
esac

WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-multi-home-smoke-v2-XXXXXX")"
# shellcheck source=../release-boot/release.sh
source "$(cd "$(dirname "$0")" && pwd)/../release-boot/release.sh"
# shellcheck source=../browser/harness.sh
source "$ROOT/tests/browser/harness.sh"
# shellcheck source=hosted.sh
source "$ROOT/tests/multi-home-smoke/hosted.sh"
OUT="${PROOF_OUT:-$WORK/out}"

BEGAN=$SECONDS
ok() { printf 'ok %3ss  %s\n' "$((SECONDS - BEGAN))" "$*"; }
cleanup() {
  local code=$?
  # It has the keys of the run's person.
  rm -f "$OUT/accounts.json"
  stop_proof_container
  [ "$code" -eq 0 ] || hosted_said
  hosted_clear || [ "$code" -ne 0 ] || code=1
  if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then echo "kept $WORK"; else rm -rf "${WORK:?}"; fi
  exit "$code"
}
trap cleanup EXIT

hosted_build

step "https://alpha.test and https://beta.test under one cyfr-hostd"
ALPHA="$WORK/alpha" BETA="$WORK/beta"
hosted_start
browser_authority
for cell in "$ALPHA" "$BETA"; do
  host="${cell##*/}.test"
  hosted_home "$cell" "$host"
  token="$(field "$(server_fixture "$cell" sets-up owner)" token)" || fail "nobody set https://$host up"
  LOG_SECRETS+=("$token")
  browser_certificate "$host"
  BROWSER_HOMES+=("${cell##*/} $host $HOSTED_PORT $host")
done
browser_unsigned stranger.test "$ALPHA" stranger
browser_unsigned misnamed.test "$ALPHA" misnamed
browser_routed nobody nobody.test "$HOSTED_PORT"
ok "two homes, which one person set up"
if [ "$FAULT" = unsigned ]; then
  step "the fault: the stranger, not the run's authority, signs beta.test"
  browser_certificate beta.test stranger
elif [ "$FAULT" = silent ]; then
  step "the fault: beta is held closed before the browsers start"
  hosted node bar "$(cat "$BETA/id")"
fi

step "the multi-home smoke in $PLAYWRIGHT_IMAGE"
mkdir -p "$OUT"
(umask 077 && cp "$(cell_accounts_file "$ALPHA")" "$OUT/accounts.json")
playwright_run multi-home-smoke smoke.mjs /authority/homes.json /out/accounts.json owner /out "$HOSTED_KEEPS_TO_TLS" ||
  fail "the multi-home smoke failed: the lines above name each check, browser and home"
ok "every browser is let in at each home by its own cookie, and at neither by the other's"

step "a name that is no home's, with both homes closed"
for cell in "$ALPHA" "$BETA"; do
  hosted home close "$(cat "$cell/id")" || fail "the operator could not close ${cell##*/}"
done
for host in nobody.test www.alpha.test; do
  status="$(hosted_status "$host" /)"
  [ "$status" = 421 ] || fail "$host is no home's name, and answers $status, not 421"
done
hosted_is "$ALPHA" closed
hosted_is "$BETA" closed
hosted_stop
for secret in "${LOG_SECRETS[@]}"; do
  ! grep -qF -- "$secret" "$HOSTED/boot.log" || fail "cyfr-hostd wrote down a credential"
done
ok "it is misdirected and opens neither, and the daemon ends well"

echo "the record: $OUT/multi-home-smoke.json and $OUT/multi-home-smoke.md"
