#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# `cyfr-hostd`, which runs many homes of `cyfrd` and `cyfr-teller` on one
# machine: what a node's operator and the people of its homes do, by the
# operator's own commands and through the daemon's router
# (tests/multi-home-smoke/hosted.sh).
#
#   tests/release-boot/enterprise.sh
#
# Five cases, on two homes:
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
# It needs Docker Engine 28 or later on a cgroup v2 host, Node and Python, and
# an image of a hosting machine (HOSTED_IMAGE) or of a home (RELEASE_BOOT_IMAGE),
# or else Go and what builds the release, which RELEASE_BOOT_SKIP_BUILD=1 reuses.
# Given an image, it takes about a quarter of a minute. RELEASE_BOOT_READY_TIMEOUT
# bounds the seconds the daemon has to serve (180), and RELEASE_BOOT_KEEP=1 keeps
# the scratch directory and its log.
set -euo pipefail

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
  hosted_beside 'read -r id
    find "/proc/1/root$0" /proc/1/root/sys/fs/cgroup -name "*$id*"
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
for kind in "/proc/1/root$HOSTED_ROOT/homes/" /proc/1/root/sys/fs/cgroup/ /cgroup; do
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
