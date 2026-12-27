# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The V2 side of the browser harness, sourced by harness.sh under
# RELEASE_BOOT_STACK=v2, over release-v2.sh. The proxy, the run's authority, the
# homes on names of their own, a proof's asks and Playwright's image are
# harness.sh's own; what differs is whom a home asks of accounts and how a
# browser comes to be signed in.
#
# Every home of a run asks one account directory, https://dir.test, which is
# the stand-in serving this tree's account pages (tests/registry-stand-in/).
# Browsers reach it by that name through the harness's proxy, and the homes over
# TLS themselves, believing the run's authority. Both are sent to one port,
# which is part of its address and so of every account's.
#
# No cookie is made here. A browser is signed in by its person, on the account's
# own page with their passkey (`browser_sign_in`, session.mjs), or its person
# signed in as that page would have (`server_fixture CELL person`). Either way
# the cookie is the one the home answered with.

BROWSER_DIRECTORY=dir.test

# The run's directory, declared as its first home is made.
browser_directory() {
  [ -z "$V2_SHARED_DIRECTORY" ] || return 0
  browser_certificate "$BROWSER_DIRECTORY"
  directory_shared "$BROWSER_DIRECTORY" "$BROWSER_AUTHORITY/$BROWSER_DIRECTORY.pem" "$BROWSER_AUTHORITY/$BROWSER_DIRECTORY.key"
  browser_routed directory "$BROWSER_DIRECTORY" "$DIRECTORY_PORT"
}

# A home at `$1` for the hostname `$2`, as harness.sh makes one, that asks the
# run's directory.
browser_home() {
  local cell="$1" host="$2" name
  name="$(basename "$cell")"
  [ -n "$BROWSER_AUTHORITY" ] || fail "no authority: browser_authority comes first"
  [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] ||
    fail "a home's cell is named in lowercase letters, digits and dashes, not '$name'"
  [[ "$host" == *.test ]] || fail "a home's hostname is a .test name, not '$host'"
  browser_directory
  cell_new "$cell"
  cell_hostname "$cell" "$host"
  cell_directory "$cell" "$DIRECTORY_URL" "http://127.0.0.1:$DIRECTORY_PORT" "$CELL_DIRECTORY_ADDRESS" "$BROWSER_AUTHORITY/authority.pem"
  browser_certificate "$host"
  BROWSER_HOMES+=("$name $host $(cell_proxy_port "$cell") $host")
  browser_homes_file
}

# Signs the person of the account `$2` in at cell `$1` in a browser: by the
# home's own page, the account's sign page of the directory and their passkey,
# which a virtual authenticator of Chromium's holds. They come in by their
# account alone, or by the door `$3`: `setup`, with the link the home's operator
# was given, or `invite`, with an invitation of the administrator whose token is
# `$4`. It answers what `server_fixture CELL person` does, whose `token` is the
# cookie the home set.
#
# Their passkey and that cookie go through the proof's output folder, which a
# run may keep, and are gone from it however this ends.
browser_sign_in() (
  cell="$1" name="$2" door="${3:-sign_in}" token="${4:-}"
  host="$(cell_value "$cell" CYFR_HOST)"
  mkdir -p "$OUT"
  trap 'rm -f "$OUT/sign-in.json" "$OUT/session.cookie"' EXIT
  (umask 077 && server_fixture "$cell" account "$name" "$door" ${token:+"$token"} >"$OUT/sign-in.json")
  [ -s "$OUT/sign-in.json" ] || fail "there is no way in for $name"
  playwright_run browser session.mjs "$host" /out/sign-in.json /out/session.cookie >&2 ||
    fail "$name was not signed in at https://$host in a browser"
  # The link was good once, and is used now.
  [ "$door" != setup ] || rm -f "$cell/setup"
  server_fixture "$cell" signed "$name" "$(cat "$OUT/session.cookie")"
)

# The cookie of the session `$2` is of: the same, since that is what a session
# is told by.
browser_cookie() {
  printf '%s' "$2"
}

# Who the cookie in the file `$2` is a session of on cell `$1`, where they are
# known by the account's name `$3`.
browser_session() {
  local cookie session
  cookie="$(tr -d '\n' <"$2")"
  [[ "$cookie" =~ ^[A-Za-z0-9_-]{43}$ ]] || fail "the browser's cookie is no session's"
  session="$(server_fixture "$1" signed "${3:?whose the cookie is, by their account}" "$cookie")"
  [ -n "$session" ] || fail "the browser's cookie holds no session the home knows"
  printf '%s' "$session"
}

# The account service's operator's part of a proof's step, for the ask `$1`
# (account.mjs `whileUnreachable`, `closeAccount`), with its answer in ANSWER:
#   directory   the run's directory answers nobody, for the mode `down`, or
#               answers again with all it held, for `none`
#   tombstone   the account `identifier` is closed for good, by the stand-in's
#               own route: cyfr.run's is an administrator's act
# It answers 1, with nothing done, for any other, which is the proof's own.
browser_account_service() {
  local op mode
  op="$(asked "$1" op)"
  case "$op" in
    directory)
      mode="$(asked "$1" mode)"
      case "$mode" in
        down) directory_shared_stop ;;
        none) directory_shared_start ;;
        *) fail "the account service has no mode '$mode'" ;;
      esac
      ANSWER="{\"mode\": \"$mode\"}"
      ;;
    tombstone)
      ANSWER="$(curl -sS -m 10 -X POST "http://127.0.0.1:$DIRECTORY_PORT/stand-in/tombstone/$(asked "$1" identifier)")" ||
        fail "the account service closed no account"
      ;;
    *) return 1 ;;
  esac
}

# Publishes the layout document `$3` for the person whose session token is `$2`
# on cell `$1`, over the revision `${4:-0}`.
browser_layout() {
  local answer
  answer="$(server_fixture "$1" console "$2" layout.put "{\"document\":$3,\"at\":${4:-0}}")"
  [[ "$answer" == '{"ok"'* ]] || fail "the layout was not published: $answer"
}

# The V2 application lists a person's tinctures itself, and no layout of
# another canvas stands in the way of it.
browser_picker_layout() { :; }
