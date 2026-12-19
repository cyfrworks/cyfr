#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The box's screen with two CYFRs that answer: the CYFR app from its
# package as the box's screen (`cyfr internal screen-app`, the launcher's command),
# under Ubuntu 26.04's own labwc on a headless output, as the box's
# account, with the screen's keyboard (wvkbd), its watches (swayidle on a
# stand-in logind, ../screen/login1.py) and a loop standing in for the
# screen's launcher. Its folder's CYFR, This box, runs on this machine's
# Docker, set up and started by the box's account through setup's own
# start, as the CYFR app's Set up and start runs it; the CYFR elsewhere, x.test, has a domain address behind a TLS front,
# a release of the same image. Both read their people's accounts at the
# account service dir.test, the cyfr.run stand-in
# (tests/registry-stand-in/standin.py) behind a TLS front. Every press is a person's,
# where the output shows what is pressed (screen.py: tesseract on grim's
# picture, tap.py's virtual pointer, wtype's virtual keyboard), and what
# each CYFR holds is read at that CYFR (fixture.exs). Before the rows the
# box's account is made on This box's own setup page, This box's first
# person, and This box is locked by Prism's Lock, which stands on Settings'
# first screen: Settings pressed at the strip's foot, then Lock. Then, each row a PASS
# or FAIL line, a wait that runs out failing its row by name:
#
#   1 locked, x.test pressed on the rail opens its lock page and nothing
#     else: x.test holds no client and no session of the box's account
#   2 the box's six words typed there open x.test's Prism, Tinctures read in
#     its strip, by x.test's own admission: it holds the box's
#     key as an active client and a session of that key
#   3 Prism's Lock there closes the window shown within the lock's bound
#     (2 s, labwc's own list of windows, as the screen step's rows), and
#     x.test holds no session of the box's account any more
#   4 the six words open x.test again, and x.test stopped while its Prism
#     shows: the end of its channel locks the box with no press, the
#     window shown closing and the page saying CYFR could not be reached
#     shown, which asks for the six words once x.test answers again
#   5 x.test stopped, This box pressed on the rail shows This box's lock
#     page, and the six words open This box's Prism there, Tinctures read in
#     its strip: This box holds a session of the box's key again
#   6 Prism's Lock at This box, the window it opens activated only once
#     its lock page shows: the six words typed with no press in the field
#     open This box's Prism again. On a box labwc activates that window a
#     few milliseconds before or after the page loads, by chance; the row
#     forces the later order, labwc mapping the window unfocused and
#     ignoring its own requests to be focused (a rule the row adds to its
#     own copy of the screen's rc.xml) and the row activating it (wlrctl),
#     as a person types at a keyboard
#
# No idle row: the idle lock reaches the same lock entry Prism's Lock does
# (internal/desktop.Service.lockStep; TestEveryLockOnABoxIsOneStep moves
# the epoch by either alike at a CYFR elsewhere), and the idle trigger
# itself is the screen step's (../screen/app.sh) and the installed box's.
# What stays the installed box's (tests/install-screen-proof) and a
# person's: sleep and wake, a reboot, a real touch panel, the chip (this
# client has none, so its key is under six words and not a PIN), the
# screen's real unit and logind.
#
# Stand-ins: x.test's people are made by admission alone, so the box's
# account is made x.test's first person by x.test's own setup token
# through its fixture (fixture.exs admit), a stand-in for an invitation;
# the box's device then reaches x.test by its own hello and the door's
# verdict. This box reaches dir.test as a cell does (tests/identity-
# proof/cells.sh): a resolver file naming dir.test's front, that address
# among its private egress targets, and the run's authority loaded into
# its node, the file and the authority mounted into its cyfr. dir.test's
# front stands on the address of Docker's default bridge on this machine,
# which This box's container reaches through its own network's gateway and
# everyone on this machine's network reaches directly; x.test's front
# stands on a loopback address of the run's own
# (tests/identity-proof/front.sh).
#
# Usage: bash tests/desktop-proof/box/box.sh DEB IMAGE
#   DEB    the cyfr-desktop package of this machine's architecture, which
#          this machine has installed, so its AppArmor profile is loaded
#   IMAGE  the app image, loaded, of the same architecture
# It runs on a disposable machine alone: the client is given this
# machine's Docker socket and This box's folder, and This box's stack
# holds the compose file's fixed container names and subnets. It needs
# Ubuntu 26.04 (the screen step's reasons, ../screen/app.sh), Docker, Go
# (the cells' command line), python3, openssl, node and Ubuntu's archive;
# it binds 127.0.0.1:7340 and This box's port. What it keeps (its rows and
# the app's output) lands in PROOF_OUT/box (default: the run's scratch
# directory); every container, front, stack and the scratch directory,
# with the run's authority key and the setup tokens, are removed as it
# ends, whether it passes or fails.
set -uo pipefail

# ---- inside the client, as root ----
if [ "${1:-}" = --inside ]; then
  set -e
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o Acquire::Retries=3 update -qq
  apt-get -o Acquire::Retries=3 install -y -qq --no-install-recommends \
    /deb/app.deb labwc wvkbd fonts-noto-mono swayidle wlrctl wlr-randr grim wtype tesseract-ocr python3-pil dbus procps python3 \
    python3-gi gir1.2-glib-2.0 fonts-dejavu-core docker.io docker-compose-v2 libnss3-tools ca-certificates >/dev/null
  cp "$FIX/authority.pem" /usr/local/share/ca-certificates/cyfr-proof.crt
  update-ca-certificates >/dev/null
  # The box's account is this machine's user by id, so This box's folder
  # is its own here and there, and in the docker group by the socket's.
  getent group docker >/dev/null || groupadd docker
  groupmod -o -g "$DOCKER_GID" docker
  other=$(getent passwd "$PROOF_UID" | cut -d: -f1) || other=""
  [ -z "$other" ] || userdel "$other" || true
  useradd -m -u "$PROOF_UID" proof
  usermod -aG docker proof
  su proof -c 'mkdir -p ~/.pki/nssdb && certutil -d sql:$HOME/.pki/nssdb -N --empty-password &&
    certutil -d sql:$HOME/.pki/nssdb -A -t "C,," -n "cyfr proof run" -i '"$FIX"'/authority.pem'
  # The list keeps x.test beside This box, whose entry the first start
  # makes, as a CYFR connected to before.
  install -d -o proof -m 700 /home/proof/.cyfr /home/proof/.cyfr/device
  printf '{"version":1,"homes":{"https://x.test":{"directory":"https://dir.test","generation":1}},"generations":1}\n' \
    >/home/proof/.cyfr/device/homes.json
  chown proof /home/proof/.cyfr/device/homes.json
  chmod 600 /home/proof/.cyfr/device/homes.json
  install -m 0644 "$FIX/login1.conf" /etc/dbus-1/system.d/cyfr-proof-login1.conf
  mkdir -p /run/dbus
  dbus-daemon --system --fork --nopidfile
  exit 0
fi

# ---- inside the client, as the box's account ----
if [ "${1:-}" = --case ]; then
  export OUT=/tmp/box-proof
  export XDG_RUNTIME_DIR=$OUT/run XDG_SESSION_TYPE=wayland
  export WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1
  mkdir -p -m 700 "$OUT" "$XDG_RUNTIME_DIR" "$OUT/labwc"
  cp "$FIX/rc.xml" "$FIX/menu.xml" "$OUT/labwc/"
  timeout 900 dbus-run-session labwc -C "$OUT/labwc" -s "bash $FIX/box.sh --session" >"$OUT/labwc.log" 2>&1
  cat "$FIX/verdict" 2>/dev/null || echo "FAIL the rows did not finish"
  grep -v drm_render_node "$OUT/app.log" 2>/dev/null | cut -c 1-400 >"$FIX/out/app.log"
  exit 0
fi

# ---- inside labwc ----
if [ "${1:-}" = --session ]; then
  # This box's private address, which its folder's tunnel key names
  # (tests/setup-proof/folder.sh, seed).
  : "${BOX_HOME:?the address of This box is not given}"
  X_HOME=https://x.test
  verdict() { echo "$1 $2" >>"$FIX/verdict"; }
  app=^/opt/cyfr/CYFR\ --screen-project=
  finish() {
    touch "$OUT/stop"
    pkill -f -- "$app" 2>/dev/null
    echo DONE >>"$FIX/verdict"
    pkill -x labwc
    exit 0
  }
  # A step before the rows that fails ends the run, naming the step. The
  # output is kept as a picture only once the setup page, which shows the
  # six words and the recovery code, is gone (SHOWN).
  SHOWN=""
  broke() {
    verdict FAIL "$1: $(tail -n 5 "$OUT/app.log" | tr '\n' ' ')"
    [ -z "$SHOWN" ] || grim -t png "$FIX/out/failed.png" 2>/dev/null
    finish
  }
  # A row's failure names the row and what it waited for.
  failed() {
    verdict FAIL "row $1: $2: $(tail -n 3 "$OUT/app.log" | tr '\n' ' ')"
    grim -t png "$FIX/out/row-$1.png" 2>/dev/null
    return 1
  }
  within() {
    local closes=$((SECONDS + $1))
    shift
    until "$@"; do
      [ "$SECONDS" -lt "$closes" ] || return 1
      sleep 0.5 # sleep-ok: polls a condition, bounded
    done
  }
  starts() { local n; n=$(grep -c '^CYFR: ready$' "$OUT/app.log" 2>/dev/null); echo "${n:-0}"; }
  started() { [ "$(starts)" -ge "$1" ]; }
  window() { wlrctl toplevel find title:CYFR; }
  proposals() { local n; n=$(grep -c -x -F "CYFR: home: $1" "$OUT/app.log" 2>/dev/null); echo "${n:-0}"; }
  proposed() { [ "$(proposals "$1")" -gt "$2" ]; }
  shown() { awk '$1 == "open" { w[$2] = 1 } $1 == "closed" { delete w[$2] } END { for (h in w) print h }' "$OUT/toplevels"; }
  closedAt() { awk -v h="$1" '$1 == "closed" && $2 == h { print $3; exit }' "$OUT/toplevels"; }
  closed() { [ -n "$(closedAt "$1")" ]; }
  ms() { python3 -I -c 'import sys; print(round((float(sys.argv[1]) - float(sys.argv[2])) * 1000))' "$1" "$2"; }
  screen() { python3 -I "$FIX/screen.py" "$@" 2>>"$OUT/screen.err"; }
  sees() { screen shows "$1"; }
  # Prism shown: Tinctures read at its strip's foot, which names its doors on
  # an output this wide and which no page of the device's says. The tabs at
  # its top are not read for it: a newcomer's first walkthrough card rings
  # Aqua's, and tesseract then loses the word beside the ring. A read that
  # fails is no reading of it.
  prism() { sees "Tinctures"; }
  # Prism's Lock is on Settings' first screen: Settings pressed at the
  # strip's foot, and Lock read there.
  to_lock() { within 60 prism && push "Settings" && within 30 sees "Lock"; }
  # A press of what the output shows, or of the rail at X Y of the output
  # (1600x900; tap.py takes 1280x720), its time kept in $OUT/pressed.
  push() { TAP_AT="$OUT/pressed" screen press "$1" >>"$OUT/presses"; }
  rail() { TAP_AT="$OUT/pressed" python3 -I "$FIX/tap.py" $(($1 * 1280 / 1600)) $(($2 * 720 / 900)) 2>>"$OUT/tap.log"; }
  # Each wtype is a keyboard of its own, whose first key the engine loses
  # while it takes that keyboard's keymap: each waits 300 ms first.
  typed() { wtype -s 300 -- "$1"; }
  key() { wtype -s 300 -k "$1"; }
  # What the run's host answers (box.sh's dispatch): one ask written
  # whole, its answer read once within 120 s.
  ASKS=0
  ask() {
    ASKS=$((ASKS + 1))
    printf '%s\n' "$1" >"$FIX/ask-$ASKS.part" && mv "$FIX/ask-$ASKS.part" "$FIX/ask-$ASKS.json"
    local closes=$((SECONDS + 120))
    until [ -s "$FIX/answer-$ASKS.json" ]; do
      [ "$SECONDS" -lt "$closes" ] || return 1
      sleep 0.2 # sleep-ok: polls the host's answer, bounded
    done
    cat "$FIX/answer-$ASKS.json"
    rm -f "$FIX/answer-$ASKS.json"
  }
  # py JSON EXPRESSION [WORD...]: EXPRESSION of the JSON document d, the
  # words after it in sys.argv from 3 on.
  py() { python3 -I -c 'import json, sys; d = json.loads(sys.argv[1]); print(eval(sys.argv[2]))' "$@" 2>/dev/null; }
  # What the CYFR at $1 (x or box) holds of the box's account, kept in
  # $OUT/held-$1.
  held() { ask "{\"ask\": \"sessions-$1\", \"identifier\": \"$ID\"}" >"$OUT/held-$1"; }
  live() { held "$1" && [ "$(py "$(cat "$OUT/held-$1")" 'len(d["live"])')" "$2" "$3" ]; }

  # An output larger than the app's own window, as the screen step's.
  wlr-randr --output HEADLESS-1 --custom-mode 1600x900 >>"$OUT/randr.log" 2>&1 || broke "the output's size was not set"
  python3 -I "$FIX/toplevels.py" >"$OUT/toplevels" 2>"$OUT/toplevels.err" &
  (while [ ! -e "$OUT/stop" ]; do
    /opt/cyfr/resources/cyfr internal screen-app "$BOXDIR" >>"$OUT/app.log" 2>&1
    echo "ended $?" >>"$OUT/launches"
    sleep 1 # sleep-ok: the launcher's pause between starts
  done) &

  # ---- before the rows: the box's account, This box's first person ----
  within 90 started 1 && within 30 window || broke "the app never showed the box's screen"
  within 90 sees "Get your" || broke "This box's setup page did not offer an @name"
  push "Get your" || broke "Get your @name could not be pressed"
  within 30 sees "What should we call you" || broke "Get your @name did not ask the name"
  push "yours for life" || broke "the name's field could not be pressed"
  # The terms box follows the name: the account service names a policy, so no
  # name is taken until it is ticked. Its line is drawn below the field, where
  # the screen's keyboard may cover it, so the screen is not read for it; a
  # refusal is drawn at the page's top, and an account not made says which.
  typed boxperson && key Tab && key space && key Return || broke "wtype did not type"
  within 60 sees "Show the passphrase" || broke "the page after the name did not offer this box's passphrase"
  push "Show the passphrase" || broke "Show the passphrase could not be pressed"
  within 30 sh -c "python3 -I '$FIX/screen.py' words '$FIX/bip39.txt' >'$OUT/six' 2>>'$OUT/screen.err'" ||
    broke "no six words of the passphrase list were shown"
  WORDS=$(cat "$OUT/six")
  rm -f "$OUT/six"
  # Nothing on that page takes the keyboard by itself, which would cover the
  # words; its first field is one Tab away.
  key Tab && typed "$WORDS" && key Tab && typed "$WORDS" && key Return || broke "wtype did not type"
  # The box's key names the account the setup page made.
  named() { python3 -I -c 'import json, sys; sys.exit(0 if json.load(open(sys.argv[1])).get("identifier") else 1)' ~/.cyfr/device/holder.json 2>/dev/null; }
  if ! within 60 sees "saved it"; then
    # What it shows instead, by the shell's own words: the setup page's that
    # this proof reads and every heading of the shell's pages (headings.txt,
    # read from its pages as this proof starts), never what the screen read
    # (screen.py seen); whether the box's key names an account, so whether
    # the setup was made and only its page not read; and how many windows
    # labwc shows. Read before any reason is given, so each carries it.
    mapfile -t headings <"$FIX/headings.txt"
    showed="of its own words it showed: $(screen seen "Show the passphrase" "Get your" "saved it" "accept the terms" "could not be reached" "${headings[@]}" |
      paste -sd / -); the box's key names an account: $(named && echo yes || echo no); windows shown: $(shown | wc -l)"
    ! sees "accept the terms" || broke "the setup page made no account: the account service's terms were not accepted; $showed"
    ! sees "could not be reached" || broke "the setup page made no account: the account service could not be reached; $showed"
    broke "the setup page did not show the recovery code; $showed"
  fi
  push "saved it" || broke "I saved it could not be pressed"
  within 60 named || broke "the box's key names no account"
  ID=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["identifier"])' ~/.cyfr/device/holder.json)
  within 90 live box -ge 1 || broke "This box holds no session of its first person: $(cat "$OUT/held-box" 2>/dev/null)"
  SHOWN=yes
  verdict PASS "before the rows: the box's account made on This box's setup page, This box's first person, its Prism open"
  said=$(ask "{\"ask\": \"admit\", \"identifier\": \"$ID\"}")
  [ -n "$(py "$said" 'd.get("admitted") or ""')" ] || broke "x.test did not make the box's account its first person: $said"
  to_lock || broke "This box's Settings shows no Lock"
  push "Lock" || broke "This box's Lock could not be pressed"
  within 30 sees "CYFR is locked" || broke "Prism's Lock did not lock This box"
  within 30 live box -eq 0 || broke "This box still holds a session after its Lock: $(cat "$OUT/held-box")"
  verdict PASS "before the rows: x.test made the box's account its first person (the stand-in for an invitation), and This box locked by its Prism's Lock"

  # ---- 1: x.test pressed while locked opens nothing ----
  row1() {
    local before
    before=$(proposals "$X_HOME")
    rail 36 142
    within 30 proposed "$X_HOME" "$before" || { failed 1 "x.test was not proposed after its row was pressed"; return; }
    within 60 sees "CYFR is locked" || { failed 1 "x.test's lock page did not show"; return; }
    # Whatever the press would open has had its time.
    sleep 5 # sleep-ok: the window in which a session x.test admitted would be there
    held x || { failed 1 "x.test did not answer what it holds"; return; }
    if [ "$(py "$(cat "$OUT/held-x")" 'd["person"] and not d["clients"] and not d["live"] and d["reserved"] == 0')" = True ]; then
      verdict PASS "row 1: locked, x.test pressed on the rail shows its lock page and opens nothing: x.test holds no client and no session of the box's account"
    else
      failed 1 "x.test holds something of the box's account: $(cat "$OUT/held-x")"
    fi
  }
  # ---- 2: the six words open x.test by its own admission ----
  row2() {
    push "Passphrase" || { failed 2 "x.test's lock page offers no passphrase"; return; }
    typed "$WORDS" && key Return || { failed 2 "wtype did not type"; return; }
    within 60 live x -ge 1 || { failed 2 "x.test holds no session of the box's account: $(cat "$OUT/held-x" 2>/dev/null)"; return; }
    within 60 prism || { failed 2 "x.test's Prism did not show: Tinctures was not read in its strip"; return; }
    if [ "$(py "$(cat "$OUT/held-x")" 'len(d["clients"]) == 1 and d["clients"][0]["standing"] == "active" and all(s["kid"] == d["clients"][0]["kid"] for s in d["live"])')" = True ]; then
      KID=$(py "$(cat "$OUT/held-x")" 'd["clients"][0]["kid"]')
      verdict PASS "row 2: the six words open x.test's Prism, Tinctures read in its strip, by x.test's own admission: it holds the box's key ($KID) as its one active client and $(py "$(cat "$OUT/held-x")" 'len(d["live"])') session(s) of it"
    else
      failed 2 "x.test's admission is not the box's key alone: $(cat "$OUT/held-x")"
    fi
  }
  # ---- 3: Prism's Lock there hides within the bound and ends its sessions ----
  HIDE_MS=2000
  row3() {
    local was took
    to_lock || { failed 3 "x.test's Settings shows no Lock"; return; }
    was=$(shown | head -n 1)
    push "Lock" || { failed 3 "x.test's Lock could not be pressed"; return; }
    within 20 closed "$was" || { failed 3 "the window shown ($was) did not close"; return; }
    took=$(ms "$(closedAt "$was")" "$(cat "$OUT/pressed")")
    [ "$took" -lt "$HIDE_MS" ] || { failed 3 "the window shown closed $took ms after the press, past the bound of $HIDE_MS ms"; return; }
    within 20 live x -eq 0 || { failed 3 "x.test still holds a session of the box's account: $(cat "$OUT/held-x")"; return; }
    within 30 sees "CYFR is locked" || { failed 3 "no lock page showed again"; return; }
    verdict PASS "row 3: Prism's Lock at x.test closed the window shown $took ms after the press, confirmed by labwc's list, and x.test holds no session of the box's account"
  }
  # ---- 4: x.test stopped while open there: its channel's end locks ----
  STOPPED=""
  stop_x() {
    local said
    said=$(ask '{"ask": "stop-x"}')
    [ "$(py "$said" 'd.get("stopped")')" = True ] && STOPPED=yes
  }
  row4() {
    local was since took
    push "Passphrase" || { failed 4 "x.test's lock page offers no passphrase"; return; }
    typed "$WORDS" && key Return || { failed 4 "wtype did not type"; return; }
    within 60 live x -ge 1 || { failed 4 "x.test holds no session of the box's account again: $(cat "$OUT/held-x" 2>/dev/null)"; return; }
    within 60 prism || { failed 4 "x.test's Prism did not show again"; return; }
    was=$(shown | head -n 1)
    since=$(date +%s.%N)
    stop_x || { failed 4 "x.test could not be stopped"; return; }
    within 30 closed "$was" || { failed 4 "the window shown ($was) did not close once x.test stopped"; return; }
    took=$(ms "$(closedAt "$was")" "$since")
    within 30 sees "CYFR could not be reached" || { failed 4 "no page said CYFR could not be reached after x.test stopped"; return; }
    verdict PASS "row 4: x.test stopped while its Prism showed: the end of its channel locked the box with no press, the window shown closing $took ms after the stop was asked, and the page says CYFR could not be reached"
  }
  # ---- 5: x.test stopped, This box opens and unlocks ----
  row5() {
    local before took
    [ -n "$STOPPED" ] || stop_x || { failed 5 "x.test could not be stopped"; return; }
    before=$(proposals "$BOX_HOME")
    rail 36 66
    within 30 proposed "$BOX_HOME" "$before" || { failed 5 "This box was not proposed after its row was pressed"; return; }
    within 60 sees "CYFR is locked" || { failed 5 "This box's lock page did not show"; return; }
    took=$(ms "$(date +%s.%N)" "$(cat "$OUT/pressed")")
    push "Passphrase" || { failed 5 "This box's lock page offers no passphrase"; return; }
    typed "$WORDS" && key Return || { failed 5 "wtype did not type"; return; }
    within 60 live box -ge 1 || { failed 5 "This box holds no session of the box's account: $(cat "$OUT/held-box" 2>/dev/null)"; return; }
    within 60 prism || { failed 5 "This box's Prism did not show: Tinctures was not read in its strip"; return; }
    if [ "$(py "$(cat "$OUT/held-box")" 'bool(d["live"]) and (not sys.argv[3] or all(s["kid"] == sys.argv[3] for s in d["live"]))' "${KID:-}")" = True ]; then
      verdict PASS "row 5: x.test stopped, This box pressed on the rail showed its lock page within $took ms of the press, and the six words opened This box's Prism there, Tinctures read in its strip: it holds $(py "$(cat "$OUT/held-box")" 'len(d["live"])') session(s) of the box's key"
    else
      failed 5 "This box's sessions are not of the box's key: $(cat "$OUT/held-box")"
    fi
  }
  # ---- 6: a lock page activated after it loaded takes the words typed ----
  row6() {
    # The window maps unfocused and its own requests to be focused
    # (xdg-activation) are ignored: only the row's wlrctl activates it.
    sed -i -e 's#<action name="Maximize"/>#<action name="Maximize"/><action name="Unfocus"/>#' \
      -e 's#<windowRule identifier="\*" serverDecoration="no">#<windowRule identifier="*" serverDecoration="no" ignoreFocusRequest="yes">#' "$OUT/labwc/rc.xml" &&
      grep -q 'name="Unfocus"' "$OUT/labwc/rc.xml" && grep -q 'ignoreFocusRequest="yes"' "$OUT/labwc/rc.xml" && labwc --reconfigure ||
      { failed 6 "labwc did not take the rule that maps a window unfocused"; return; }
    to_lock || { failed 6 "This box's Settings shows no Lock"; return; }
    push "Lock" || { failed 6 "This box's Lock could not be pressed"; return; }
    within 30 live box -eq 0 || { failed 6 "This box still holds a session after its Lock: $(cat "$OUT/held-box")"; return; }
    within 30 sees "CYFR is locked" || { failed 6 "no lock page showed after This box's Lock"; return; }
    ! wlrctl toplevel find title:CYFR state:focused ||
      { failed 6 "the lock page's window was activated before the row did: the later order was not forced"; return; }
    wlrctl toplevel focus title:CYFR || { failed 6 "the lock page's window could not be activated"; return; }
    within 10 wlrctl toplevel find title:CYFR state:focused || { failed 6 "the lock page's window was not activated"; return; }
    typed "$WORDS" && key Return || { failed 6 "wtype did not type"; return; }
    within 60 live box -ge 1 || { failed 6 "the six words typed to the lock page with no press opened nothing: This box holds no session: $(cat "$OUT/held-box" 2>/dev/null)"; return; }
    within 60 prism || { failed 6 "This box's Prism did not show: Tinctures was not read in its strip"; return; }
    verdict PASS "row 6: This box locked by its Prism's Lock, the window it opened activated only once its lock page showed, and the six words typed there with no press opened This box's Prism: it holds $(py "$(cat "$OUT/held-box")" 'len(d["live"])') session(s) of the box's key"
  }
  row1
  row2
  row3
  row4
  row5
  row6
  finish
fi

# ---- on this machine ----
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
[ "$#" -eq 2 ] || { echo "usage: bash tests/desktop-proof/box/box.sh DEB IMAGE" >&2; exit 64; }
DEB="$(realpath -e "$1")"
IMAGE="$2"
CLIENT_IMAGE=ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd
WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-box-proof-XXXXXX")"
# shellcheck source=../../release-boot/release.sh
source "$HERE/../../release-boot/release.sh"
# shellcheck source=../../browser/harness.sh
source "$ROOT/tests/browser/harness.sh"
# shellcheck source=../../identity-proof/front.sh
source "$ROOT/tests/identity-proof/front.sh"
# shellcheck source=../../identity-proof/cells.sh
source "$ROOT/tests/identity-proof/cells.sh"
# shellcheck source=../image-release.sh
source "$ROOT/tests/desktop-proof/image-release.sh"
# shellcheck source=../../setup-proof/folder.sh
source "$ROOT/tests/setup-proof/folder.sh"
KEEP="${PROOF_OUT:-$WORK/out}/box"
FIX="$WORK/fixture"
RUN="${PROOF_RUN_PREFIX:-}cyfr-box-$$"
CLIENT="$RUN-client"
CELLS="$RUN-cell"
BOXDIR="$WORK/$RUN"
# Docker's default bridge on this machine, where dir.test's front stands.
GATEWAY="$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}')"
[[ "$GATEWAY" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "::error::Docker's default bridge has no IPv4 gateway" >&2; exit 1; }
mkdir -p "$FIX/out" "$KEEP" "$BOXDIR"

compose_box() { (cd "$BOXDIR" && timeout 300 docker compose --project-name "$(basename "$BOXDIR")" --project-directory "$BOXDIR" \
  -f docker-compose.yml -f docker-compose.override.yml "$@"); }
box_cyfr() { docker ps -q --filter "label=com.docker.compose.project.working_dir=$BOXDIR" --filter label=com.docker.compose.service=cyfr | head -n 1; }
cleanup() {
  local code=$? left=""
  trap - EXIT
  [ -z "${PROOF_PID:-}" ] || kill "$PROOF_PID" 2>/dev/null || true
  docker rm -f "$CLIENT" >/dev/null 2>&1 || true
  if [ -f "$BOXDIR/.env" ]; then compose_box down -v --remove-orphans >/dev/null 2>&1 || left="$left This box's stack;"; fi
  identity_front_stop
  ( server_stop ) || [ "$code" -ne 0 ] || code=1
  docker ps -aq --filter "name=^$CELLS-" | xargs -r docker rm -f >/dev/null 2>&1 || true
  cp -R "$FIX/out/." "$KEEP/" 2>/dev/null || true
  # This box's files are its container's as well as this user's.
  if [ -z "$left" ]; then
    timeout 120 docker run --rm --network none -v "$WORK:/w" ubuntu:24.04 find /w -mindepth 1 -not -path "/w/out*" -delete >/dev/null 2>&1 ||
      left="$left the scratch directory's files;"
  fi
  if [ -n "$left" ]; then
    echo "::error::could not remove$left $WORK is kept"
    [ "$code" -ne 0 ] || code=1
  elif [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then
    echo "kept $WORK"
  else
    rm -rf "$WORK"
  fi
  exit "$code"
}
trap cleanup EXIT

step "the package's AppArmor profile and the image"
dpkg-deb --fsys-tarfile "$DEB" | tar -xO ./opt/cyfr/resources/apparmor-profile >"$WORK/apparmor-profile" ||
  fail "the package holds no AppArmor profile"
profile=$(sed -n 's/^profile "\([^"]*\)".*/\1/p' "$WORK/apparmor-profile")
cat /sys/kernel/security/apparmor/policy/profiles/*/name 2>/dev/null | grep -xF -- "$profile" >/dev/null ||
  fail "the package's AppArmor profile $profile is not loaded on this machine: install the package here first"
[ "$(dpkg-deb -f "$DEB" Architecture)" = "$(docker image inspect -f '{{.Architecture}}' "$IMAGE")" ] ||
  fail "the package and the image $IMAGE are of other architectures"
image_release "$IMAGE" "$CELLS"

step "the account service dir.test and the CYFR elsewhere x.test, from $IMAGE"
browser_authority
identity_directory x.test
identity_directory dir.test 9443 "$GATEWAY"
X="$WORK/x"
browser_home "$X" x.test
identity_reaches_directory "$X" dir.test
identity_env "$X" CYFR_REGISTRY_URL dir.test
X_TOKEN="$(openssl rand -hex 32)"
LOG_SECRETS+=("$X_TOKEN")
identity_env "$X" CYFR_SETUP_TOKEN "$X_TOKEN"
identity_start "$X"
identity_front_start x.test "$(cell_proxy_port "$X")"

step "This box's folder, and the client"
cp "$BROWSER_AUTHORITY/authority.pem" "$FIX/authority.pem"
printf '{host, {%s}, ["dir.test"]}.\n{lookup, [file, native]}.\n' "${GATEWAY//./,}" >"$FIX/inetrc"
cp "$HERE/box.sh" "$HERE/screen.py" "$ROOT/tests/install-screen-proof/guest/boxes.py" "$HERE/../screen/tap.py" "$HERE/../screen/toplevels.py" "$HERE/../screen/login1.py" \
  "$HERE/../screen/login1.conf" "$ROOT/apps/codex/cmd/screen/rc.xml" "$ROOT/apps/codex/cmd/screen/menu.xml" "$FIX/"
cp "$ROOT/apps/codex/internal/holder/bip39_english.txt" "$FIX/bip39.txt"
# Every heading of the shell's pages, from the pages themselves, which the
# shell's own tests read: a missed recovery code names the page shown.
grep -o '<h1>[^<]*</h1>' "$ROOT/apps/codex/internal/shell/pages.go" | sed 's/<\/\{0,1\}h1>//g' | sort -u >"$FIX/headings.txt"
chmod -R a+rX "$FIX"
BOX_PORT="$(free_port)"
SEED_MOUNTS="$FIX/authority.pem:/run/cyfr-proof/authority.pem:ro $FIX/inetrc:/run/cyfr-proof/inetrc:ro" \
  seed "$BOXDIR" "$BOX_PORT" CYFR_DIRECTORY_URL=https://dir.test CYFR_REGISTRY_URL=dir.test \
  ERL_INETRC=/run/cyfr-proof/inetrc "CYFR_PRIVATE_EGRESS_TARGETS=locus,$GATEWAY"
BOX_HOME=$SEED_ADDRESS
docker rm -f "$CLIENT" >/dev/null 2>&1 || true
# The engine's sandbox and glycin's bwrap make namespaces of their own, so
# the client runs unconfined and the app under its package's profile, as
# the screen step's (../screen/app.sh).
docker run -d --init --name "$CLIENT" --network host ${HEAVY_CHECK_CPUS:+--cpuset-cpus "$HEAVY_CHECK_CPUS"} \
  --security-opt seccomp=unconfined --security-opt apparmor=unconfined --shm-size 512m \
  --add-host "x.test:${IDENTITY_FRONTS[x.test]}" --add-host "dir.test:$GATEWAY" \
  -v "$DEB:/deb/app.deb:ro" -v "$WORK:$WORK" -v /var/run/docker.sock:/var/run/docker.sock \
  "$CLIENT_IMAGE" sleep infinity >/dev/null
docker exec -e FIX="$FIX" -e PROOF_UID="$(id -u)" -e DOCKER_GID="$(stat -c %g /var/run/docker.sock)" "$CLIENT" \
  bash "$FIX/box.sh" --inside >"$WORK/prepare.log" 2>&1 || { tail -n 30 "$WORK/prepare.log" >&2; fail "the client could not be prepared"; }

step "This box set up and started by the box's account through setup's start"
as_box() { docker exec -u proof -e HOME=/home/proof -e CYFR_FOLDER="$BOXDIR" "$CLIENT" "$@"; }
# setup's work ends at the end of its stdin, which a pipe held open here keeps.
as_box timeout 600 bash -c 'mkfifo /tmp/held && exec 3<>/tmp/held && exec /opt/cyfr/resources/cyfr internal setup-project run "$CYFR_FOLDER" <&3' \
  >"$WORK/setup.log" 2>&1 || true
grep -q '"type":"done"' "$WORK/setup.log" || { tail -n 30 "$WORK/setup.log" >&2; fail "setup's start of This box did not finish"; }
closes=$((SECONDS + 180))
until curl -fsS -m 5 -o /dev/null "http://127.0.0.1:$BOX_PORT/api/health/ready"; do
  [ "$SECONDS" -lt "$closes" ] || fail "This box did not answer on 127.0.0.1:$BOX_PORT"
  sleep 2
done
CID="$(box_cyfr)"
[ -n "$CID" ] || fail "no container of This box's stack serves it"
trusted="$(docker exec -u app "$CID" /app/bin/cyfr rpc ':public_key.cacerts_load("/run/cyfr-proof/authority.pem"); IO.puts("TRUST=ok")' | sed -n 's/^TRUST=//p' | tail -1)"
[ "$trusted" = ok ] || fail "This box did not take the run's authority"
identity_standin dir.test
echo "This box answers at $BOX_HOME; dir.test's front at $GATEWAY, x.test's at ${IDENTITY_FRONTS[x.test]}"

# What This box holds, asked inside its container (fixture.exs).
box_fixture() {
  local code args="" arg
  code="$(base64 -w0 "$HERE/fixture.exs")"
  for arg in "$@"; do args="$args\"$arg\","; done
  docker exec -u app "$CID" /app/bin/cyfr rpc \
    "{answer, _} = Code.eval_string(Base.decode64!(\"$code\")); IO.puts(answer.([${args%,}]))" | sed -n 's/^FIXTURE=//p' | tail -1
}
# The rows' asks (box.sh --session's ask), answered here.
dispatch() {
  local ask="$1" what id
  what="$(asked "$ask" ask)"
  id="$(asked "$ask" identifier 2>/dev/null || true)"
  [[ "$id" =~ ^[A-Za-z0-9_.:-]*$ ]] || { ANSWER='{"error":"no identifier this fixture reads"}'; return; }
  case "$what" in
    admit) ANSWER="$(cell_fixture "$X" "$HERE/fixture.exs" FIXTURE admit "$id")" ;;
    sessions-x) ANSWER="$(cell_fixture "$X" "$HERE/fixture.exs" FIXTURE sessions "$id")" ;;
    sessions-box) ANSWER="$(box_fixture sessions "$id")" ;;
    stop-x)
      # A server that outlives its stop fails the run (server_stop).
      server_stop "$X" >>"$WORK/stop.log" 2>&1
      ANSWER='{"stopped": true}'
      ;;
  esac
}

step "the rows"
docker exec -d "$CLIENT" python3 -I -c 'import os, socket
s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
s.bind("/dev/log")
os.chmod("/dev/log", 0o666)
with open("/run/syslog.txt", "ab", 0) as f:
    while True:
        f.write(s.recv(65536) + b"\n")'
docker exec -d -u proof "$CLIENT" python3 -s "$FIX/login1.py"
docker exec -u proof -e HOME=/home/proof -e FIX="$FIX" -e BOXDIR="$BOXDIR" -e BOX_PORT="$BOX_PORT" -e BOX_HOME="$BOX_HOME" "$CLIENT" \
  bash "$FIX/box.sh" --case >"$WORK/said" 2>&1 &
PROOF_PID=$!
OUT="$FIX" proof_await dispatch
cat "$WORK/said"
echo "==== the app's output"
cat "$FIX/out/app.log" 2>/dev/null || true
cp "$WORK/said" "$FIX/out/rows.txt"
grep -qx DONE "$WORK/said" && ! grep -q '^FAIL ' "$WORK/said"
