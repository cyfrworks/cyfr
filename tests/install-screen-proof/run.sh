#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The install proof: a clean Ubuntu 26.04 guest under QEMU/KVM, the QEMU
# inside a container built from this directory's Dockerfile, so the
# verification host installs nothing and joins no group. A person's terminal
# on the guest's own screen runs the install script as `curl ... | sh` pipes
# it, with production trust, under CYFR_FOLDER a name that is not a full
# path: the installed release cannot say whether that folder holds a CYFR,
# so the script ends on its line naming cyfr up, with no Docker installed,
# no docker group joined and no folder made. The proof therefore does not show the script going on into
# cyfr up, which tests/install-verify-test.sh holds with stand-ins. Then
# `cyfr up`, the first run, which asks nothing, says it installs Docker and
# loads the AppArmor profile and does both at one prompt of sudo's, writes CYFR's folder and is refused at its start, before anything starts, for images no registry holds; then `cyfr
# up` again starts CYFR on this computer, which answers on its port, and
# asks whether the person wants another way in, the guest's own screen
# among them, and its first answer adds none; then `cyfr access screen on`
# shows CYFR on the screen at the next boot. Before the first run, two of its
# refusals change nothing and make no folder: a wrong password at sudo's
# own prompt, and an account outside the sudo group. Before the second
# `cyfr up`, the same terminal, older than the docker group the first run
# joined, runs `cyfr setup` in a labwc of its own on tty1, which opens the
# installed CYFR app. Signed in there as a new account of the guest's account
# service, its setup screen, pressed on the display, sets up and starts a
# second CYFR beside it through sg, which opens signed in, taken down again.
# Before the first run, this tree's CYFR app's package is installed, so its
# `cyfr access screen on` finds the app of its release and fetches none. After a reboot labwc and the CYFR app run
# on tty1 as the screen and show the screen's own setup page
# (screen-setup.png), which asks the person's name and then, with the guest's
# isolated swtpm, a six-digit PIN, and seals the key in the chip; with
# --no-tpm it shows its six-word passphrase on the screen alone, never to a local
# read, refuses six digits and takes the passphrase drawn last.
#
# The setup page makes the person's account, the box its first device:
# typed on the guest's keyboard through QMP, a name, then the PIN (or
# passphrase) twice, make the box's key and show the account's recovery
# code before anything reaches the box's account service, to the page that
# typed the PIN alone, never to another local program reading it; "I saved
# it" makes the account there, lists the box's key in it, claims the name
# and opens Prism with the box's hello under the setup token. A local
# program naming the shell's Host and Origin gets no ticket. Then, reading
# what the box holds over SSH: the lock after five minutes without input,
# a wrong PIN, the unlock with the PIN, or without a chip the six words,
# tapped on the screen's keyboard; every renderer of the app under the
# native smoke's sandbox assertion; Prism's Lock, and again with CYFR
# silent, the screen hidden within 5 s of the press; an API key made in
# Prism, which asks a fresh confirmation, confirmed on this device by touch,
# its Cancel, a wrong PIN, the PIN and its Confirm tapped; the shell killed;
# its connection to CYFR severed past 60 s while a Prism page stays open;
# and the session open on the screen, which no cookie store of the
# screen's account holds, read by the cookie's name as SQLite holds it,
# its write-ahead log included, since the engine encrypts a stored
# cookie's value, so a search for the value proves nothing, and which a
# reboot ends. After each
# lock, kill, cut and reboot the session cookie the screen last sent CYFR
# (read from the request heads root observes on the guest's loopback,
# box.py) is sent to sign in. The video in the
# five minutes is a canvas written with the API key the screen made: the
# proof reads that key off the loopback wire as root, as CYFR sent it to
# the screen, since Prism shows a key once, to the person, and nothing else
# hands it over; it stays in root's file on the guest, is used for that
# canvas alone; the proof closes Prism's card that shows it with its Done
# before it goes on. The evidence holds credentials of the run's own
# guest, its session cookies, the API key, the six words and the setup
# token among them, and that guest no longer exists when the run ends;
# the evidence stays on this host and is read before it is attached
# anywhere. Every press and read
# of the screen is a person's: the display read by tesseract on QEMU's
# screendump and the guest's tablet pressed there (guest/screen.py). After
# `cyfr down` and another reboot CYFR stays down, the screen says why
# (screen-waiting.png), and Ctrl+Alt+F2 reaches a terminal:
#
#   tests/install-screen-proof/run.sh [--out DIR] [--no-tpm]
#
# After the script, this tree's cyfr takes the installed one's place, and
# the first run lays down this tree's scaffold (scripts/scaffold-tarball.sh),
# which that cyfr, built with the releaseproof tag as the update proofs
# build theirs, reads from a folder on the guest; after the first run this tree's
# server and Locus images (scripts/image.sh's) take the place of the ones
# that scaffold's docker-compose.yml names. These are stand-ins for a
# signed candidate, which results.txt says (lib.sh, candidate_build and
# candidate_server_use); candidate.txt records the tree's commit and each
# artifact. So a tree that has outgrown the last release's scaffold is
# still proved, and the proof no longer carries what only a published
# release shows: the first run fetching and verifying a signed scaffold,
# and pulling the images it names. The person's plain cyfr up is typed: its
# pulls of the :latest images this tree's docker-compose.yml names find
# none on ghcr.io, where no release that is not a pre-release has moved
# :latest; each only warns, and the start's own pull of them ends that
# start before anything starts. Then, in the terminal that predates the
# docker group, cyfr down, cyfr up again, cyfr backup and cyfr access
# status each reach Docker as cyfr up does. Nothing reaches cyfr.run: each guest drops every packet to its
# addresses, and the box reads its accounts at the cyfr.run stand-in the
# run stands in its guest at https://dir.test, the directory and registry
# it names (lib.sh, cyfr_run_guard, account_standin, account_settings,
# account_trust and account_service). Nor does the box reach tailcat.dev
# or Tailscale's relays, which its link would every night: once the first
# run has written .env the link is off, as the update and compose proofs turn it
# off (lib.sh, link_off); tests/link-proof proves the link. The box's
# second CYFR, ~/setup-here, set up through the app, has its link on, so
# each guest also drops every DNS question for tailcat.dev, and each
# guard read counts the ones dropped (lib.sh, cyfr_run_guard).
#
# Evidence goes under DIR (default a fresh
# ${TMPDIR:-/tmp}/<run prefix>cyfr-evidence.install-screen.XXXXXX, printed, which
# scripts/janitor.sh removes a week later, its rule 5), the guest's in clean/. The run's
# scratch directory, <run prefix>install-screen.XXXXXX under
# ${TMPDIR:-/tmp}, holds the guest's SSH key and password and the setup
# token: the teardown removes it, and scripts/janitor.sh's rule 1 removes
# a killed run's. The
# base image is the host's cache and the proof image is shared, each made
# by tests/install-screen-proof/prepare.sh, and this tree's server and
# Locus images are shared too, made by scripts/image.sh --undated app and
# locus, all outside the queue before the run; without one the run exits
# 69, naming its command.
# The guests' overlays are in the Docker volume ${PROOF_RUN_PREFIX}disk.
#
# Every name the run gives Docker begins with PROOF_RUN_PREFIX, which
# scripts/heavy-check.sh sets; unset, it is scripts/lib/run-names.sh's prefix
# with this script's pid. It takes one quarter:
#   scripts/heavy-check.sh -t 3600 -- tests/install-screen-proof/run.sh
#
# Needs docker with the host's /dev/kvm, ssh, ssh-keygen, git, go, python3,
# timeout, flock, getent, npm and npm's registry, which the run installs
# the CYFR app's build packages from (lib.sh candidate_app_build), and the
# guest's network: Ubuntu's archive, GitHub's releases and ghcr.io. Stdout
# is framed `_START=<pid>` first and `_EXIT=<pid> <status>` last
# (scripts/await-task.sh). Exits 0 when every check passed; 1 when one
# failed or the run broke; 64 on usage or a refused prefix; 69 without a
# prerequisite; 130, 143 and 129 on INT, TERM and HUP.
#
# With RELEASE_BOOT_STACK=v2 it is a server's install of a CYFR of V2, from
# the command line alone: run-v2.sh, whose header says what it shows.
set -uo pipefail

printf '_START=%s\n' "$$"
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
missing() {
  printf '_EXIT=%s 69\n' "$$"
  exit 69
}
# shellcheck source=../../scripts/lib/run-names.sh
. "$ROOT/scripts/lib/run-names.sh" || missing
# shellcheck source=cleanup.sh
. "$HERE/cleanup.sh" || missing
# shellcheck source=lib.sh
. "$HERE/lib.sh" || missing
# shellcheck source=removals.sh
. "$HERE/removals.sh" || missing
proof_traps

# The published release the guests install, INSTALL_VERSION, is the one
# the bare install line takes, read below by the installer's own
# resolve_version before anything starts; its install script and cyfr
# are what the guest installs before this tree's cyfr takes its place.

usage() { echo "usage: $0 [--out DIR] [--no-tpm]"; }
# The guest's TPM: an isolated swtpm of its own, or none (--no-tpm).
GUEST_TPM=swtpm
OUT=""
while [ "$#" -gt 0 ]; do
  case $1 in
    --out)
      [ "$#" -ge 2 ] || { usage >&2; exit 64; }
      OUT=$2
      shift 2
      ;;
    --no-tpm)
      GUEST_TPM=none
      shift
      ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
  esac
done

if [ -z "${PROOF_RUN_PREFIX+set}" ]; then
  PROOF_RUN_PREFIX=$(run_names_prefix "$HERE") || exit 69
fi
if ! proof_prefix_valid "$PROOF_RUN_PREFIX"; then
  echo "install proof: PROOF_RUN_PREFIX '$PROOF_RUN_PREFIX' is not a run prefix (cyfr-<seed>-<pid>-, scripts/lib/run-names.sh); run it through scripts/heavy-check.sh, or leave it unset" >&2
  exit 64
fi
PROOF_PREFIX=$PROOF_RUN_PREFIX
# Read by lib.sh's helpers.
# shellcheck disable=SC2034
VOLUME="${PROOF_PREFIX}disk"

for tool in docker ssh ssh-keygen git go python3 timeout flock getent; do
  command -v "$tool" >/dev/null 2>&1 || { echo "install proof: $tool is required" >&2; exit 69; }
done
[ -c /dev/kvm ] || { echo "install proof: this host has no /dev/kvm" >&2; exit 69; }
docker version --format '{{.Server.Version}}' >/dev/null 2>&1 || { echo "install proof: no Docker daemon answers" >&2; exit 69; }

if [ -z "$OUT" ]; then
  OUT=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-evidence.install-screen.XXXXXX") || exit 1
else
  mkdir -p "$OUT" || exit 1
fi
OUT=$(cd "$OUT" && pwd)
PROOF_WORK=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_PREFIX}install-screen.XXXXXX") || exit 1
WORK=$PROOF_WORK
echo "install proof: prefix $PROOF_PREFIX, evidence in $OUT"

sed '$d' "$ROOT/scripts/install.sh" >"$WORK/install-functions.sh" || exit 1
INSTALL_VERSION=$(sh -c '. "$1"; unset CYFR_VERSION; resolve_version' sh "$WORK/install-functions.sh") ||
  { echo "install proof: the release the install line takes could not be read from GitHub's listing" >&2; exit 69; }
echo "install proof: the install line takes release $INSTALL_VERSION"

# packages_left_none: whether no package file is left in the account's
# home, the project's folder among it, or anywhere under /tmp, mktemp's
# folders root stages in included, read as root into
# GUEST_DIR/left-packages.txt.
packages_left_none() {
  guest_root_out "find /tmp /home/proof -name '*.deb'" >"$GUEST_DIR/left-packages.txt" && [ ! -s "$GUEST_DIR/left-packages.txt" ]
}

transcript_has() { grep -qE -- "$2" "$GUEST_DIR/transcript-$1.txt"; }

# shell_page NAME [?QUERY]: the screen's own page as the guest's loopback serves it,
# in GUEST_DIR/shell-NAME.html. A GET opens a page and changes nothing.
shell_page() { guest_ssh "curl -s 'http://127.0.0.1:7340/${2:-}'" >"$GUEST_DIR/shell-$1.html" 2>&1; }

# shell_posts NAME PATH DATA: what the box's loopback answers DATA posted to
# PATH by a local program that names the shell's Host and Origin.
shell_posts() {
  guest_ssh "curl -s --max-time 30 -H 'Origin: http://127.0.0.1:7340' -d '$3' 'http://127.0.0.1:7340$2'" >"$GUEST_DIR/shell-$1.html" 2>&1
}

# drawn_passphrase NAME: the six words a local program's own draw answers,
# which replace the ones the display shows: no local reader, this proof
# included, is ever shown those.
drawn_passphrase() {
  shell_posts "$1" /passphrase x=y
  sed -n 's/.*<p class="code">\([a-z ]*\)<\/p>.*/\1/p' "$GUEST_DIR/shell-$1.html" | head -n 1
}

# shell_page_until NAME REGEX SECONDS: shell_page NAME, read each 3 s until
# it matches REGEX, within SECONDS; answers whether it did.
shell_page_until() {
  local closes
  budget "$3" || return 1
  closes=$((SECONDS + BUDGET))
  while :; do
    shell_page "$1"
    grep -qE -- "$2" "$GUEST_DIR/shell-$1.html" && return 0
    [ "$SECONDS" -lt "$closes" ] || return 1
    sleep 3
  done
}

# cookie_is in|out NAME: whether the home serves the cookie NAME (in) or
# sends it to sign in (out).
cookie_is() { case $(cookie_answer "$2") in "$1 "*) return 0 ;; esac; return 1; }

# Whether, within 60 s, the screen's display shows its lock page, read
# off the display: a lock gives the app's window a fresh lock page, and
# keys typed before it is drawn go nowhere.
screen_ready() { screen_shows "CYFR is locked" 60; }

# The PIN (or passphrase) the person types on the locked screen once its
# lock page shows, then the time the unlock and Prism's page take.
screen_unlock() {
  check "the screen shows its lock page to take the PIN" screen_ready
  printf '%s\n' "$SECRET" | guest_keys || fail "QMP did not type"
  sleep 15
}

# A tap types: on the locked screen the person taps on the on-screen
# keyboard's keys, read off the display (guest/screen.py tap): with a chip
# the PIN, without one the six words, letters and spaces, then Enter,
# which unlocks.
screen_tap_unlock() {
  step "a tap types: the $SECRET_NAME tapped on the screen's keyboard"
  check "the screen shows its lock page to take the PIN" screen_ready
  check "the $SECRET_NAME and Enter are tapped on the keyboard's keys" screen_tap "$SECRET"$'\n'
  sleep 15
}

# Whether labwc runs on tty1 and the CYFR app beside it as the screen,
# with its one screen shell, within two minutes; the record is
# GUEST_DIR/screen.txt.
APP_MAIN="^/opt/cyfr/CYFR --screen-project="
APP_SHELL="^/opt/cyfr/resources/cyfr internal screen-shell$"
# screen_sandboxed: the renderers of the screen's app, under the native
# smoke's one assertion of their sandbox (tests/desktop-proof/sandbox.sh),
# read as root in the guest, into GUEST_DIR/sandbox.txt.
screen_sandboxed() {
  guest_copy_in "$ROOT/tests/desktop-proof/sandbox.sh" sandbox.sh &&
    guest_root_out "bash -c '. /home/proof/sandbox.sh && renderers_sandboxed \$(python3 -I /root/box.py renderers)'" >"$GUEST_DIR/sandbox.txt"
}

screen_runs() {
  GUEST_SSH_TIMEOUT=130 guest_ssh "up() { pgrep -u proof -t tty1 -x labwc >/dev/null && pgrep -u proof -f -- '$APP_MAIN' >/dev/null &&
      [ \"\$(pgrep -u proof -c -f -- '$APP_SHELL')\" = 1 ]; }
    for n in \$(seq 1 120); do up && break; sleep 1; done
    systemctl is-active cyfr-screen; ps -o user=,tty=,args= -C labwc; pgrep -u proof -a -f -- '$APP_MAIN'; pgrep -u proof -a -f -- '$APP_SHELL'
    up" >"$GUEST_DIR/screen.txt" 2>&1
}

# After a boot with CYFR up: the screen, CYFR answering again and trusting
# the run's authority before anything reads an account, then the shell's
# next look at it.
screen_back() {
  screen_runs || fail "labwc and the CYFR app did not start on tty1 ($GUEST_DIR/screen.txt)"
  guest_ssh "for n in \$(seq 1 90); do curl -s -o /dev/null --max-time 2 http://localhost:4000/ && exit 0; sleep 2; done; exit 1" ||
    fail "CYFR did not come back after the reboot"
  account_trust "boot-$REBOOTS"
  sleep 25
}

# Reboots the guest and waits for its SSH on the next boot, its boot id
# another (an old boot still shutting down answers SSH too), the cyfr.run
# guard's counters read first, as a boot clears them.
REBOOTS=0
guest_reboot() {
  local closes boot now
  REBOOTS=$((REBOOTS + 1))
  cyfr_run_guarded "before-reboot-$REBOOTS" final
  boot=$(guest_ssh 'cat /proc/sys/kernel/random/boot_id') || fail "the guest's boot id was not read"
  guest_root 'systemd-run --on-active=2 systemctl reboot' || fail "the guest was not rebooted ($GUEST_DIR/root.txt)"
  sleep 15
  budget 300 || fail "the case's deadline came before the guest came back"
  closes=$((SECONDS + BUDGET))
  until now=$(guest_ssh 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null) && [ -n "$now" ] && [ "$now" != "$boot" ]; do
    [ "$SECONDS" -lt "$closes" ] || fail "the guest did not come back on a new boot within $BUDGET s"
    sleep 2
  done
  observe_start
}

# The app cyfr setup opens, as pgrep -f reads its main process: its path
# and nothing after it.
SETUP_APP="^/opt/cyfr/CYFR\$"

# Whether the account holds the docker group and the app's main process,
# read from its status file by root, does not (box.py lacks, which is no
# answer when that file or its Groups line was not read): the app's setup
# reaches Docker only through sg.
STALE_GROUP="gid=\$(getent group docker | cut -d: -f3) && pid=\$(pgrep -o -u proof -f -- '$SETUP_APP') &&
  id -nG proof | tr ' ' '\\n' | grep -qx docker && python3 -I /root/box.py lacks /proc/\$pid/status \"\$gid\""

# app_gets_a_name NAME: on the display, the CYFR app's sign-in given a new
# account called @NAME at the account service, as a person gets one: the name
# and the terms, then the PIN its chip keeps or, where the app's account may
# not use the chip, six words, then the recovery code said saved.
app_gets_a_name() {
  local secret
  screen_press "Get your" || fail "Get your @name was not on the display ($GUEST_DIR/screen-press.txt)"
  screen_shows "What should we call you" 30 || fail "the app did not ask the name"
  printf '%s\t \n' "$1" | guest_keys || fail "QMP did not type the name"
  screen_shows "each time it starts" 60 || { guest_screenshot setup-app-stuck.png || true; fail "the app asked nothing after the name (setup-app-stuck.png)"; }
  if screen_read shows "Choose a PIN"; then
    secret=$(printf '%06d' $((RANDOM % 1000000)))
  else
    screen_press "Show the passphrase" || fail "Show the passphrase was not on the display ($GUEST_DIR/screen-press.txt)"
    sleep 5
    secret=$(drawn_passphrase app-drawn)
  fi
  printf '%s\t%s\n' "$secret" "$secret" | guest_keys || fail "QMP did not type"
  screen_shows "I saved it" 60 || { guest_screenshot setup-app-stuck.png || true; fail "the app showed no recovery code (setup-app-stuck.png)"; }
  printf '\n' | guest_keys || fail "QMP did not press I saved it"
}

# setup_in_the_app_before_the_group: from tty1's terminal, which predates
# the account's docker group, cyfr setup with CYFR_FOLDER naming
# ~/setup-here opens the
# installed CYFR app, in a labwc that terminal starts on tty1 with a
# session bus of its own. Signed in there with a new account at the guest's
# account service (app_gets_a_name), the app's setup screen, pressed on the
# guest's display as a person presses it, sets up and starts a second
# CYFR there through the real sg and opens it, that person its first. Its
# docker-compose.yml and .env.example are ~/cyfr's, this tree's server reading accounts at the guest's
# account service, with its inetrc and authority in its own data folder,
# which the scaffold download keeps, so nothing reaches cyfr.run. The app
# keeps what it keeps under a home of its own, removed with labwc, so the
# power-on journey meets nothing of it; the CYFR is taken down, its
# networks with it, before ~/cyfr starts: both claim the compose file's
# fixed subnets and container names.
setup_in_the_app_before_the_group() {
  local status
  step "cyfr setup opens the CYFR app, from the terminal that started before the group"
  guest_ssh 'mkdir -p ~/setup-here/data ~/setup-home && cd ~/setup-here && cp ~/cyfr/docker-compose.yml . && cp -r ~/cyfr/data/proof data/ &&
    grep -vE "^(CYFR_REGISTRY_URL|CYFR_DIRECTORY_URL|CYFR_PRIVATE_EGRESS_TARGETS|ERL_INETRC|CYFR_GITHUB_CLIENT_ID|CYFR_GOOGLE_CLIENT_ID)=" ~/cyfr/.env.example >.env.example &&
    grep -E "^(CYFR_REGISTRY_URL|CYFR_DIRECTORY_URL|CYFR_PRIVATE_EGRESS_TARGETS|ERL_INETRC)=" ~/cyfr/.env >>.env.example' \
    >"$GUEST_DIR/setup-here-project.txt" 2>&1 || fail "the setup's project was not made ($GUEST_DIR/setup-here-project.txt)"
  # labwc stands in for a person's desktop here: the first run installs no
  # screen, and cyfr access screen on, later, installs it for the screen.
  guest_root 'apt-get -o Acquire::Retries=3 install -y -qq --no-install-recommends labwc' ||
    fail "labwc was not installed for the setup ($GUEST_DIR/root.txt)"
  # The guest's virtio display has no 3D, as for the screen's service.
  pane_type 'HOME=/home/proof/setup-home CYFR_FOLDER=/home/proof/setup-here CYFR_DIRECTORY_URL='"$ACCOUNT_SERVICE"' WLR_RENDERER=pixman WLR_NO_HARDWARE_CURSORS=1 dbus-run-session -- labwc -s "cyfr setup"; echo "setup exit status $?"' ||
    fail "setup: the line was not typed"
  screen_shows "Welcome to CYFR" 180 || { guest_screenshot setup-app-stuck.png || true; fail "the CYFR app did not show its first screen on tty1 within 180 s (setup-app-stuck.png)"; }
  check "cyfr setup says it is opening the CYFR app" pane_wait '^Opening the CYFR app\.$' 10
  check "the app's process lacks the docker group the account has" guest_root "$STALE_GROUP"
  app_gets_a_name mira
  screen_shows "Connect to CYFR Server" 60 || { guest_screenshot setup-app-stuck.png || true; fail "the account made did not sign the app in (setup-app-stuck.png)"; }
  screen_press "Set one up on this computer" || fail "Set one up on this computer was not on the display ($GUEST_DIR/screen-press.txt)"
  check "the setup screen names the folder CYFR_FOLDER names" screen_shows "/home/proof/setup-here" 30
  screen_shows "Set up and start" 120 || { guest_screenshot setup-app-stuck.png || true; fail "Set up and start was not offered within 120 s: Docker did not answer the app's setup (setup-app-stuck.png)"; }
  guest_screenshot setup-app-ready.png || fail "the setup screen was not captured"
  screen_press "Set up and start" || fail "Set up and start was not on the display ($GUEST_DIR/screen-press.txt)"
  # Done, the app opens the CYFR it set up, which cannot read the person's
  # account yet: its node trusts the run's authority only once told, after its
  # start (account_trust). The app says so beside Open CYFR, which then opens
  # it signed in, that person its first: Prism's Lock is on its Settings'
  # first screen, for a screen its shell unlocked alone.
  screen_shows "Open CYFR" 960 || { guest_screenshot setup-app-stuck.png || true; fail "the app's setup did not end within 960 s (setup-app-stuck.png)"; }
  account_trust setup
  screen_press "Open CYFR" || fail "Open CYFR was not on the display ($GUEST_DIR/screen-press.txt)"
  check "the CYFR the app set up opens in it, signed in, with nothing more asked" screen_reaches_lock 120
  guest_screenshot setup-app-done.png || fail "the setup's end was not captured"
  check "CYFR answers on port 4000, from ~/setup-here's stack" guest_root \
    "curl -s -o /dev/null --max-time 5 http://localhost:4000/ && [ \"\$(docker inspect -f '{{index .Config.Labels \"com.docker.compose.project.working_dir\"}}' cyfr)\" = /home/proof/setup-here ]"
  guest_ssh 'pkill -TERM -u proof -x labwc' || fail "labwc was not asked to end"
  pane_converse 60 '^setup exit status [0-9]+' || fail "labwc did not end within 60 s of its TERM ($GUEST_DIR/transcript-setup.txt)"
  status=$(grep -oE '^setup exit status [0-9]+' <<<"$PANE_SCREEN" | tail -n 1 | awk '{print $NF}')
  pane_save transcript-setup.txt
  check "labwc ends on its TERM with the app and its cyfr (it exited $status)" guest_ssh "[ '$status' = 0 ] && ! pgrep -u proof -f -- '^/opt/cyfr/'"
  pane_step_end setup
  guest_ssh 'rm -rf ~/setup-home' || fail "the app's home for the setup was not removed"
  # The harness's SSH connection, kept open since before the first run, predates
  # the group too.
  guest_ssh "sg docker -c 'CYFR_FOLDER=/home/proof/setup-here ~/.local/bin/cyfr down'" >"$GUEST_DIR/setup-here-down.txt" 2>&1 ||
    fail "cyfr down of ~/setup-here failed ($GUEST_DIR/setup-here-down.txt)"
  guest_root 'docker network prune -f' || fail "the setup's networks were not removed ($GUEST_DIR/root.txt)"
}

# The one line cyfr says just before sudo's own prompt.
PASSWORD_SENTENCE='Ubuntu will now ask for your password: the one you log in to this machine with.'
# The line a root step CYFR asks nothing for says after it, right before
# sudo's own prompt (rootStep).
STOP_SENTENCE='Ctrl-C at its prompt stops here, and nothing is changed.'

# says_stop_before_sudo NAME [SENTENCE]: in the step NAME's transcript, the
# line before each of sudo's prompts that follows the password sentence is
# SENTENCE, by default STOP_SENTENCE, and the password sentence comes right
# before it.
says_stop_before_sudo() {
  local said
  said=$(grep -A2 -xF -- "$PASSWORD_SENTENCE" "$GUEST_DIR/transcript-$1.txt" | sed -n '2,3p')
  [ "$(sed -n 1p <<<"$said")" = "${2:-$STOP_SENTENCE}" ] && sed -n 2p <<<"$said" | grep -qE -- "$SUDO_PROMPT"
}

# says_both_needed NAME: the step NAME's transcript says CYFR needs Docker,
# then that this machine has not loaded the AppArmor profile, then that it
# installs both with the commands it shows, Docker's first and the
# profile's last, each said once.
says_both_needed() {
  local said
  said=$(grep -A2 -xF "CYFR needs Docker on this machine." "$GUEST_DIR/transcript-$1.txt" | sed -n '2,3p')
  sed -n 1p <<<"$said" | grep -qxE "Locus runs under the AppArmor profile cyfr-locus-[0-9a-f]{12}, which this machine has not loaded\." &&
    [ "$(sed -n 2p <<<"$said")" = "Installing what it lacks with these commands, as root, the profile built into this cyfr as the input of the last two:" ] &&
    grep -qx "  apt-get update" "$GUEST_DIR/transcript-$1.txt" &&
    grep -qxE "  apparmor_parser -r -W /etc/apparmor.d/cyfr-locus-[0-9a-f]{12}" "$GUEST_DIR/transcript-$1.txt" &&
    [ "$(grep -c "which this machine has not loaded" "$GUEST_DIR/transcript-$1.txt")" = 1 ]
}

# requirements_refused: on the machine without Docker, before the first
# run that installs it, its two refusals. In tty1's terminal sudo's own
# prompt, after cyfr's notice, the commands and its lines saying whose
# password it asks and that Ctrl-C there stops, is answered three times
# with a wrong one. Then an account outside the sudo group, at
# a terminal of its own (script), is told it is not in the sudo or admin
# group, with the commands for whoever administers the machine, before
# anything is asked.
# Neither installs, joins a group or makes its folder; the second account
# and its copy of cyfr are removed after.
requirements_refused() {
  local status
  step "cyfr up's first run with a refused password: nothing changes"
  pane_step refused 'sudo -k; CYFR_FOLDER=/home/proof/refused cyfr up' 300 \
    "$SUDO_PROMPT" not-the-password
  check "cyfr up exits 1 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 1
  check "sudo's own prompt asked three times (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 3
  check "it asks no question" sh -c '! grep -q "(yes/no)" "$1"' sh "$GUEST_DIR/transcript-refused.txt"
  check "it says CYFR needs Docker and the AppArmor profile, and installs what it lacks with the commands it shows" says_both_needed refused
  check "cyfr says whose password, then that Ctrl-C stops, on the lines before sudo's first prompt" says_stop_before_sudo refused
  check "it says the refused password changed nothing" transcript_has refused '^Error: The password was not accepted, so nothing was changed\. Run `cyfr up` again to try again$'
  check "nothing was installed, no group joined, no folder made" guest_ssh '! dpkg -s docker.io >/dev/null 2>&1 && ! id -nG proof | grep -qw docker && ! test -e ~/refused'
  pane_step_end refused

  step "cyfr up's first run by an account outside the sudo and admin groups"
  guest_root 'useradd -m -s /bin/bash visitor && install -m 0755 /home/proof/.local/bin/cyfr /tmp/cyfr-visitor' ||
    fail "the second account was not made ($GUEST_DIR/root.txt)"
  status=0
  guest_root_out "runuser -l visitor -c 'printf \"yes\\n\" | CYFR_FOLDER=/home/visitor/try script -qec \"/tmp/cyfr-visitor up\" /dev/null'" \
    >"$GUEST_DIR/visitor.txt" || status=$?
  tr -d '\r' <"$GUEST_DIR/visitor.txt" >"$GUEST_DIR/transcript-visitor.txt"
  check "cyfr up exits 1 (it exited $status)" test "$status" = 1
  check "it says the account is not in the sudo or admin group" grep -qxF 'Your account, visitor, is not in the sudo or admin group, so CYFR does not run commands as root for it. Whoever administers this machine can run this for you:' "$GUEST_DIR/transcript-visitor.txt"
  check "it gives Docker's commands as one sudo line joining visitor to the docker group, then the profile's own load" sh -c 'grep -qx "  sudo sh -c '\''apt-get update &&" "$1" && grep -qx "    usermod -aG docker visitor'\'' &&" "$1" && grep -qE "^  cyfr apparmor-profile \| sudo sh -c '\''cat > /etc/apparmor.d/cyfr-locus-[0-9a-f]{12} && apparmor_parser -r -W /etc/apparmor.d/cyfr-locus-[0-9a-f]{12}'\''$" "$1"' sh "$GUEST_DIR/transcript-visitor.txt"
  check "it says nothing was changed, and when to run cyfr up again" grep -qxF 'Error: Nothing was changed. Run `cyfr up` again once they have' "$GUEST_DIR/transcript-visitor.txt"
  check "it asks nothing and sudo never runs" sh -c '! grep -qE -- "\(yes/no\)|$2" "$1"' sh "$GUEST_DIR/transcript-visitor.txt" "$SUDO_PROMPT"
  check "nothing was installed, no group joined, and no folder made" guest_root '! dpkg -s docker.io >/dev/null 2>&1 && ! id -nG visitor | grep -qw docker && ! test -e /home/visitor/try'
  guest_root 'userdel -r visitor 2>/dev/null; rm -f /tmp/cyfr-visitor; ! id visitor' || fail "the second account was not removed ($GUEST_DIR/root.txt)"
}

# docker_from_that_terminal: in the terminal cyfr up ran in, older than
# the account's docker group, each command a person runs next reaches
# Docker as cyfr up does: cyfr down stops the stack, cyfr up starts it
# again, cyfr backup makes its snapshot, and cyfr access status lists the
# containers that run, never that nothing does.
docker_from_that_terminal() {
  local name
  step "cyfr down, cyfr up, cyfr backup and cyfr access status, in the terminal that started before the group"
  check "that terminal's shell lacks the docker group the account has" guest_ssh \
    'pid=$(tmux display-message -p -t proof "#{pane_pid}") && gid=$(getent group docker | cut -d: -f3) &&
      id -nG proof | tr " " "\n" | grep -qx docker && ! sed -n "s/^Groups:[[:space:]]*//p" /proc/$pid/status | tr " " "\n" | grep -qx "$gid"'
  pane_step down 'cyfr down' 300
  check "cyfr down exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it stopped the stack: no container runs" guest_root '[ -z "$(docker ps -q)" ]'
  pane_step_end down
  pane_step up-again 'cyfr up' 900
  check "cyfr up again exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it says the reboot is next" transcript_has up-again '^Now run sudo reboot\. This screen opens setup at power-on\.$'
  pane_step_end up-again
  pane_step backup 'cyfr backup' 600
  check "cyfr backup exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  pane_step_end backup
  pane_step access-status 'cyfr access status' 120
  check "cyfr access status exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it lists the cyfr container running, and never says nothing runs" \
    sh -c '! grep -q "Nothing of the stack runs" "$1" && grep -qE "^  cyfr \(cyfr\): running$" "$1"' sh "$GUEST_DIR/transcript-access-status.txt"
  pane_step_end access-status
  for name in down up-again backup access-status; do
    check "none of them says the account may not use Docker or to log in again ($name)" \
      sh -c '! grep -qE "may not use the Docker daemon|log out and in again" "$1"' sh "$GUEST_DIR/transcript-$name.txt"
  done
}

# box_install: on the guest under way, the account service in the guest,
# the install script typed into tty1's terminal, ending on its line naming
# cyfr up, this tree's cyfr up's first run,
# refused at its start for images no registry holds, this tree's server in
# the release's place and the account service named in .env, cyfr up
# again, which starts CYFR, cyfr access screen on, then a reboot: the screen
# starts, locked to its own pages, and the account service answers.
box_install() {
  local code running
  REBOOTS=0
  printf '%s (%s)\n' "$STAND_IN" "$OUT/candidate.txt" | tee -a "$GUEST_DIR/results.txt"
  cyfr_run_guard
  account_standin
  box_helpers
  guest_copy_in "$ROOT/scripts/install.sh" install.sh || fail "the install script was not copied into the guest"

  step "the install script, typed into tty1's terminal with CYFR_FOLDER not a full path, ending on its line naming cyfr up"
  # With CYFR_FOLDER a name that is not a full path the installed release
  # cannot answer whether that folder holds a CYFR, so the script runs no
  # first run, and this tree's cyfr meets the machine without Docker below.
  pane_step script "cat install.sh | CYFR_FOLDER=cyfr-proof sh" 900 "$SUDO_PROMPT" @password
  check "the install script exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "the bare install line takes release $INSTALL_VERSION and says which it took" transcript_has script "^Installing cyfr v${INSTALL_VERSION//./\\.}, the newest (release|pre-release, since no release that is not a pre-release is published yet) \\(linux/amd64\\)"
  check "sudo's own prompt asked once, for cosign and the link (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 1
  check "it asks no question of its own" sh -c '! grep -qF "[y/N]" "$1"' sh "$GUEST_DIR/transcript-script.txt"
  check "it says it installs cosign, which verifies the release, with the commands it shows" sh -c 'grep -A2 -xF "cosign verifies this release, and this machine lacks it. Installing it with these commands, as root:" "$1" | sed -n "2,3p" | tr "\n" "|" | grep -qxF "  sudo apt-get update|  sudo apt-get install -y -o DPkg::Lock::Timeout=-1 cosign|"' sh "$GUEST_DIR/transcript-script.txt"
  check "it says whose password, then that Ctrl-C stops with nothing installed, on the lines before sudo's prompt" says_stop_before_sudo script 'Ctrl-C at its prompt stops here, and nothing is installed.'
  check "the release's signature is verified" transcript_has script 'Signature verified'
  guest_ssh 'stat -c "%U %a" ~/.local/bin/cyfr' >"$GUEST_DIR/cyfr.txt" 2>&1
  check "cyfr is in ~/.local/bin, the person's" grep -qE '^proof 7[0-9]{2}$' "$GUEST_DIR/cyfr.txt"
  check "the install script linked cyfr onto PATH" transcript_has script 'sudo ln -sf /home/proof/.local/bin/cyfr /usr/local/bin/cyfr'
  check "it says it linked cyfr" transcript_has script '^Linked /usr/local/bin/cyfr to /home/proof/\.local/bin/cyfr, so cyfr is on your PATH\.'
  check "its last line names cyfr up" sh -c '[ "$(awk "/^script exit status [0-9]+/ { print last; exit } NF { last = \$0 }" "$1")" = "Next: at a terminal, run cyfr up to set CYFR up and start it." ]' sh "$GUEST_DIR/transcript-script.txt"
  check "no Docker installed, no docker group joined, no folder made" guest_ssh '! dpkg -s docker.io >/dev/null 2>&1 && ! id -nG proof | grep -qw docker && ! test -e ~/cyfr && ! test -e ~/cyfr-proof'
  pane_step_end script

  guest_copy_in "$CANDIDATE_BIN" .local/bin/cyfr || fail "the candidate was not copied into the guest"
  candidate_scaffold_load
  guest_copy_in "$CANDIDATE_DEB" cyfr-desktop.deb || fail "the candidate app was not copied into the guest"
  guest_root 'apt-get -o Acquire::Retries=3 install -y -qq /home/proof/cyfr-desktop.deb && rm /home/proof/cyfr-desktop.deb' ||
    fail "the candidate app was not installed ($GUEST_DIR/root.txt)"
  requirements_refused

  step "cyfr up's first run on a machine without Docker: it asks nothing, installs Docker at sudo's prompt, and its start is refused for the scaffold's images, which no registry holds"
  # The guest's virtio display has no 3D; the product sets no renderer.
  guest_root 'mkdir -p /etc/systemd/system/cyfr-screen.service.d && printf "[Service]\nEnvironment=WLR_RENDERER=pixman WLR_NO_HARDWARE_CURSORS=1\n" >/etc/systemd/system/cyfr-screen.service.d/proof.conf' ||
    fail "the guest's renderer was not set ($GUEST_DIR/root.txt)"
  # A release whose cyfr carries the Locus services' AppArmor profile has
  # the first run load it with Docker's install, through the same sudo and
  # no question, before it writes anything. The :latest images this tree's docker-compose.yml
  # names are on no registry, so the start ends before anything starts,
  # and this tree's images and the run's settings are in place before the
  # first start.
  pane_step init 'cyfr up' 1500 "$SUDO_PROMPT" @password
  check "the first run exits 1, its start refused (it exited $PANE_STATUS)" test "$PANE_STATUS" = 1
  check "it asks no question" sh -c '! grep -q "(yes/no)" "$1" && ! grep -q "^Choose " "$1"' sh "$GUEST_DIR/transcript-init.txt"
  check "it says CYFR needs Docker and the AppArmor profile, and installs what it lacks" says_both_needed init
  check "sudo asks one password, for Docker and the AppArmor profile together (asked ${PANE_ANSWERED[0]})" \
    test "${PANE_ANSWERED[0]}" = 1
  check "cyfr says whose password, then that Ctrl-C stops, on the lines before sudo's first prompt" says_stop_before_sudo init
  check "the first run goes on through the docker group and writes .env, reached from this computer only" guest_ssh 'grep -qx CYFR_BROWSER=none ~/cyfr/.env'
  check "its start is refused before anything starts, saying so" transcript_has init '^Error: CYFR did not start: '
  check "nothing started: no container runs" guest_root '[ -z "$(docker ps -q)" ]'
  check "nothing took the terminal: tty1's getty runs and the screen does not" guest_ssh 'systemctl is-active --quiet getty@tty1 && ! systemctl is-active --quiet cyfr-screen'
  pane_step_end init

  step "this tree's server and Locus images in the scaffold's place, the guest's account service in .env, and the link off"
  candidate_server_load
  account_settings
  link_off

  setup_in_the_app_before_the_group

  step "cyfr up in the terminal that started before the group: CYFR starts on this computer, then asks for another way in, and its first answer adds none"
  pane_step up 'cyfr up' 900 '^Choose \[1\]:' 1
  check "cyfr up exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it asks its one question once (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 1
  check "it asks no other question" sh -c '! grep -q "(yes/no)" "$1"' sh "$GUEST_DIR/transcript-up.txt"
  check "it says CYFR is running" transcript_has up '^CYFR is running\.$'
  # On the machine's own terminal, not over SSH, its private address and
  # the setup link there are said.
  check "it starts CYFR at its private address" transcript_has up '^  Prism on this computer: http://h-[a-z2-7]{16}\.localhost:4000/$'
  check "it gives the setup link on this computer" transcript_has up '^Open http://h-[a-z2-7]{16}\.localhost:4000/setup#[0-9a-f]{64} to set up its first person\.$'
  check "it offers this computer's own screen, whose monitor is connected" grep -qxF -- "  5. This computer's own screen" "$GUEST_DIR/transcript-up.txt"
  check "its first answer ends on the CYFR app" transcript_has up '^Your journey awaits in the CYFR app\.$'
  check "it names no optional next steps" sh -c '! grep -q "Optional next steps" "$1"' sh "$GUEST_DIR/transcript-up.txt"
  pane_step_end up
  running=$(guest_root_out "docker inspect -f '{{.Image}}' cyfr")
  check "the cyfr container runs this tree's image ($running)" test "$running" = "$APP_IMAGE_ID"

  step "cyfr access screen on, in the same terminal: CYFR on this machine's screen from the next boot"
  pane_step screen-on 'cyfr access screen on' 900 "$SUDO_PROMPT" @password
  check "cyfr access screen on exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it asks no question" sh -c '! grep -q "(yes/no)" "$1"' sh "$GUEST_DIR/transcript-screen-on.txt"
  check "sudo asks once (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 1
  check "it says what it does and shows the screen's commands" sh -c 'grep -qxF "These commands show CYFR on this machine'"'"'s own screen from its next power-on, as root:" "$1" && grep -qx "  systemctl enable cyfr-screen" "$1"' sh "$GUEST_DIR/transcript-screen-on.txt"
  check "cyfr says whose password, then that Ctrl-C stops, on the lines before sudo's prompt" says_stop_before_sudo screen-on
  check "it downloads no CYFR app: this release's is installed already" sh -c '! grep -q "^Downloading" "$1"' sh "$GUEST_DIR/transcript-screen-on.txt"
  check "it says the screen starts at the next boot" transcript_has screen-on '^The screen starts at the next boot\. Where CYFR does not run, start it with `cyfr up`; then run `sudo reboot`\.$'
  check "nothing took the terminal: tty1's getty runs and the screen does not" guest_ssh 'systemctl is-active --quiet getty@tty1 && ! systemctl is-active --quiet cyfr-screen'
  check "no package is left behind, in the account's home or anywhere under /tmp, where root stages ($GUEST_DIR/left-packages.txt)" packages_left_none
  pane_step_end screen-on
  docker_from_that_terminal
  code=$(guest_ssh "curl -s -o /dev/null -w '%{http_code}' http://localhost:4000/" 2>&1)
  check "CYFR answers on its port (HTTP $code)" sh -c '[ "$1" -ge 200 ] && [ "$1" -lt 400 ]' sh "$code"
  check "screenshot ready.png" guest_screenshot ready.png

  step "a reboot: the screen starts, locked to its own pages"
  guest_reboot
  screen_back
  cyfr_run_guarded boot
  account_service boot
  if [ "$GUEST_TPM" = swtpm ]; then
    check "the guest has a TPM, its resource manager the tss group's" guest_ssh 'test -c /dev/tpmrm0 && [ "$(stat -c %G /dev/tpmrm0)" = tss ]'
    check "cyfr access screen on joined the screen's account to tss" guest_ssh 'id -nG proof | tr " " "\n" | grep -qx tss'
  else
    check "the guest has no TPM" guest_ssh '! test -e /dev/tpmrm0'
  fi
  check "the screen runs the CYFR app of this release, its own cyfr answering it, for this machine, and no Chrome is installed" \
    guest_ssh "[ \"\$(dpkg-query -W -f '\${db:Status-Status} \${Architecture}' cyfr-desktop)\" = 'installed amd64' ] &&
      [ \"\$(/opt/cyfr/resources/cyfr --version | head -n 1)\" = 'cyfr version $INSTALL_VERSION' ] && ! dpkg -s google-chrome-stable >/dev/null 2>&1"
  check "every renderer of the screen's app runs under seccomp mode 2 in a user namespace other than the app's ($GUEST_DIR/sandbox.txt)" screen_sandboxed
}

# The account made on the screen: its recovery code shown before anything
# reached the box's account service, then "I saved it", which makes the
# account there with the box's key its first and the name its own, and
# opens Prism; then each way the screen locks and what a lock leaves of
# the session, a change confirmed on the screen, and the session kept on
# no disk. The account service is read
# as the screen reads it, from the guest.
screen_signed_in() {
  local id
  check "a local program reading the page is shown neither the recovery code nor its QR, only the form the screen's page asks for it with" \
    sh -c '! grep -qE "CYFR-|<svg" "$1" && grep -qF "<form id=\"reveal\" method=\"post\" action=\"/recovery\">" "$1"' sh "$GUEST_DIR/shell-recovery.html"
  # A local program naming the shell's Host and Origin asks the recovery
  # page's "I saved it", without the proof: the check below holds after it.
  guest_ssh "curl -s -o /dev/null --max-time 30 -H 'Origin: http://127.0.0.1:7340' -d x=y http://127.0.0.1:7340/saved" >/dev/null 2>&1
  guest_ssh "curl -s --max-time 5 $ACCOUNT_SERVICE/v1/handles/alice" >"$GUEST_DIR/handle-shown.json" 2>&1
  guest_ssh 'cat ~/.cyfr/device/holder.json' >"$GUEST_DIR/holder-shown.json" 2>&1
  check "nothing reached the account service while the code is shown, a local program's I saved it included: no one holds alice, and the box's key names no account" \
    python3 -I -c '
import json, sys
handle, holder = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
sys.exit(0 if handle["errors"][0]["code"] == "HANDLE_NOT_FOUND" and not holder.get("identifier") else 1)' \
    "$GUEST_DIR/handle-shown.json" "$GUEST_DIR/holder-shown.json"
  check "screenshot screen-recovery.png" guest_screenshot screen-recovery.png
  printf '\n' | guest_keys || fail "QMP did not press I saved it"
  sleep 15
  check "screenshot screen-prism.png" guest_screenshot screen-prism.png
  athanors_filled
  check "the sign-in filled the person's athanor, which is what grants them what the seed ships (the home holds $(tr -d '\n' <"$GUEST_DIR/athanors.json"))" \
    python3 -I -c '
import json, sys
rows = json.load(open(sys.argv[1]))
sys.exit(0 if rows and all(r["provisioned_at"] and not r["provisioning_failure"] for r in rows) else 1)' "$GUEST_DIR/athanors.json"
  shell_page saved
  check "the recovery code is gone from the screen once saved" sh -c '! grep -q "Your recovery code" "$1"' sh "$GUEST_DIR/shell-saved.html"
  guest_ssh "curl -s --max-time 5 $ACCOUNT_SERVICE/v1/handles/alice" >"$GUEST_DIR/handle-saved.json" 2>&1
  guest_ssh 'cat ~/.cyfr/device/holder.json' >"$GUEST_DIR/holder-saved.json" 2>&1
  id=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1])).get("identifier", ""))' "$GUEST_DIR/handle-saved.json" 2>/dev/null)
  guest_ssh "curl -s --max-time 5 '$ACCOUNT_SERVICE/directory/v1/$id?after=-1'" >"$GUEST_DIR/log-saved.json" 2>&1
  check "the account service holds the account named alice, its log listing the box's key, and the box's record names it" \
    python3 -I -c '
import base64, hashlib, json, sys
handle, holder, log = (json.load(open(f)) for f in sys.argv[1:4])
pub = base64.urlsafe_b64decode(holder["public_key"] + "=" * (-len(holder["public_key"]) % 4))
kid = "sha256:" + hashlib.sha256(pub).hexdigest()
added = [e["key"]["kid"] for e in log["entries"] if e["kind"] == "add_key"]
sys.exit(0 if handle["identifier"] == holder.get("identifier") == log["identifier"] and kid in added else 1)' \
    "$GUEST_DIR/handle-saved.json" "$GUEST_DIR/holder-saved.json" "$GUEST_DIR/log-saved.json"
  check "the box keeps its client at CYFR beside its key" guest_ssh 'grep -q "\"client_id\": *\"pcl_" ~/.cyfr/device/homes.json'
  # The box's CYFR read the account's log at the stand-in from its own
  # container, at the guest's Docker bridge gateway: a request from an
  # address other than the guest's loopback, where the screen and this
  # proof ask.
  account_seen signed-in
  check "the box's CYFR read the account's log at the guest's account service from its container (standin-signed-in.txt)" \
    sh -c 'grep -E "^standin: [0-9.]+ \"GET /directory/v1/$2" "$1" | grep -qvE "^standin: 127\.0\.0\.1 "' sh "$GUEST_DIR/standin-signed-in.txt" "$id"
  check "the screen sends CYFR the session cookie Prism opened with" screen_cookie prism
  check "the home serves that cookie on a page that needs a session$(uncaptured prism)" cookie_is in prism

  screen_confirms
  guest_ssh "curl -s -o /dev/null --max-time 10 -w '%{http_code} %{redirect_url}' -H 'Origin: http://127.0.0.1:7340' -d x=y http://127.0.0.1:7340/open" >"$GUEST_DIR/open-forged.txt" 2>&1
  check "a local program naming the shell's Host and Origin is sent back to the page, with no ticket" grep -qx '303 http://127.0.0.1:7340/' "$GUEST_DIR/open-forged.txt"
  screen_video

  step "five minutes without input lock the screen, a video started by a tap playing"
  sleep 280
  check "the video still plays 280 s after its tap" screen_shows Playing 15
  sleep 40
  shell_page idle
  check "the screen locked itself after five minutes without input, the video playing" grep -q 'CYFR is locked' "$GUEST_DIR/shell-idle.html"
  check "screenshot screen-locked.png" guest_screenshot screen-locked.png
  check "after the idle lock the home sends that unlock's cookie to sign in$(uncaptured prism)" cookie_is out prism
  if [ "$GUEST_TPM" = swtpm ]; then
    printf '000000\n' | guest_keys || fail "QMP did not type"
    sleep 5
    check "screenshot screen-wrong-pin.png" guest_screenshot screen-wrong-pin.png
  fi
  screen_tap_unlock
  check "screenshot screen-unlocked.png" guest_screenshot screen-unlocked.png
  check "the unlock reached Prism, the shell's page no longer shown" sh -c '! cmp -s "$1" "$2"' sh "$GUEST_DIR/screen-unlocked.png" "$GUEST_DIR/screen-locked.png"
  check "the screen sends CYFR the new unlock's session cookie" screen_cookie unlocked
  check "the home serves it$(uncaptured unlocked)" cookie_is in unlocked

  step "Prism's Lock"
  screen_to_lock 30 || fail "Prism's Settings did not show its Lock ($GUEST_DIR/screen-press.txt)"
  screen_press Lock || fail "the screen did not press Prism's Lock ($GUEST_DIR/screen-press.txt)"
  shell_page_until lock-prism 'CYFR is locked' 20
  check "Prism's Lock locked the screen, which says so" grep -q 'Locked\.' "$GUEST_DIR/shell-lock-prism.html"
  screen_ready
  check "screenshot screen-locked-prism.png" guest_screenshot screen-locked-prism.png
  check "after Prism's Lock the home sends that unlock's cookie to sign in$(uncaptured unlocked)" cookie_is out unlocked
  screen_unlock
  check "the screen sends CYFR the next unlock's session cookie" screen_cookie relocked
  check "the home serves it$(uncaptured relocked)" cookie_is in relocked

  screen_hides_first
  screen_killed
  screen_severed
  screen_keeps_no_session
}

# Prism's Lock while CYFR accepts and answers nothing (the shell's
# connection silenced, as screen_severed silences it): the screen is
# hidden first, within 5 s of the press, though telling CYFR and closing
# the connection take 10 s; the session still ends, within a minute, at
# the home. Timed from the press of the tablet on Prism's Lock to the
# first screendump on which less than half of what the display showed
# above the keyboard is still there (guest/screen.py hides, a dump's time
# aside); a press that found no Lock, or no hide within 30 s, fails the row.
screen_hides_first() {
  local ports took
  step "Prism's Lock with CYFR silent: the screen is hidden first"
  # Prism is open on the session the step before unlocked (relocked). Its
  # Settings is opened while CYFR answers: the Lock there is the shell's own
  # address.
  screen_to_lock 30 || fail "Prism's Settings did not show its Lock ($GUEST_DIR/screen-press.txt)"
  ports=$(guest_root_out "ss -tnpH state established '( dport = :4000 )' | grep '\"cyfr\",' | awk '{print \$3}' | sed 's/.*://'" | tr '\n' ' ')
  check "the shell holds its connection to CYFR (local ports $ports)" test -n "${ports// /}"
  guest_root "for p in $ports; do for c in INPUT OUTPUT; do for d in sport dport; do
      iptables -w -I \$c -p tcp --\$d \$p -m comment --comment cyfr-proof-silent -j DROP || exit 1
    done; done; done" || fail "the shell's connection was not silenced ($GUEST_DIR/root.txt)"
  took=$(screen_read hides Lock 30 2>>"$GUEST_DIR/screen-press.txt")
  echo "the app's screen hid ${took:-never} ms after the press, CYFR silent" >>"$GUEST_DIR/timing.txt"
  check "with CYFR silent, Prism's Lock hid the screen ${took:-never} ms after the press, within 5 s" \
    sh -c '[ -n "$1" ] && [ "$1" -lt 5000 ]' sh "$took"
  guest_root "for p in $ports; do for c in INPUT OUTPUT; do for d in sport dport; do
      iptables -w -D \$c -p tcp --\$d \$p -m comment --comment cyfr-proof-silent -j DROP
    done; done; done" || fail "the silence was not undone ($GUEST_DIR/root.txt)"
  shell_page_until lock-silent 'CYFR is locked' 30
  check "the silent CYFR's lock page says it locked" grep -q 'Locked\.' "$GUEST_DIR/shell-lock-silent.html"
  took=$(cookie_out_within relocked 150)
  check "that session ended at the home within 60 s, a poll's 5 s aside ($(took_said relocked "$took" 150))" \
    sh -c '[ -n "$1" ] && [ "$1" -le 65 ]' sh "$took"
  screen_unlock
  check "the screen sends CYFR the next unlock's session cookie" screen_cookie unsilenced
  check "the home serves it$(uncaptured unsilenced)" cookie_is in unsilenced
}

# A video in the five minutes: the API key the screen just made, read as
# root off the loopback wire as CYFR sent it to the screen (box.py), since
# Prism shows a key once, to the person, writes the canvas proof-video
# (video/) and names it the canvas of the person's daily thread, and is
# used for nothing else; Prism shows it, and a tap of its Play starts a
# video made on the page, which takes the engine's idle notification as
# playback does. The five minutes that follow lock the screen all the
# same.
screen_video() {
  local framed
  step "a video canvas written with that key, started by a tap"
  framed=$(guest_root_out "python3 -I /root/box.py framed $OBSERVED")
  check "CYFR's WebSocket frames to the screen are plain, so its key is read on the wire (${framed:-unread})" test "$framed" = plain
  check "the key CYFR sent the screen is read off the wire, into root's file alone" \
    guest_root "python3 -I /root/box.py key $OBSERVED /root/proof-key >/dev/null"
  guest_copy_in "$HERE/video/index.html" video-index.html && guest_copy_in "$HERE/video/app.js" video-app.js ||
    fail "the video canvas's files were not copied into the guest"
  guest_root 'install -d -m 700 /root/proof-video && install -m 600 /home/proof/video-index.html /root/proof-video/index.html &&
    install -m 600 /home/proof/video-app.js /root/proof-video/app.js && rm /home/proof/video-index.html /home/proof/video-app.js' ||
    fail "the video canvas's files were not given to root ($GUEST_DIR/root.txt)"
  check "that key writes the canvas and names it the canvas of the person's daily thread" \
    guest_root "python3 -I /root/box.py canvas /root/proof-key /root/proof-video >/root/proof-video/reference"
  # The daily thread is the one shown, under the API Keys page the key was
  # made on, which holds back the canvas's prompts while it stands over it.
  # That page is in Settings' window, which covers Prism's strip too:
  # Escape closes it, as its own close does.
  guest_chord esc || fail "QMP did not send the key"
  sleep 8
  check "screenshot screen-video.png" guest_screenshot screen-video.png
  check "Prism shows the canvas, its Play to tap" screen_shows Play 30
  screen_press Play || fail "the screen did not press Play ($GUEST_DIR/screen-press.txt)"
  check "the tap started the video" screen_shows Playing 15
  check "screenshot screen-video-playing.png" guest_screenshot screen-video-playing.png
}

# A sensitive change confirmed on this screen: an API key made in Prism,
# which asks a fresh confirmation. The screen confirms itself, so Prism
# draws no card and opens the shell's own page at once, which asks the
# change CYFR holds in its operation's words ("Make the API key
# proof-key?"); its
# Cancel signs nothing, a wrong PIN confirms nothing, and the PIN again
# confirms it, after which the key is made. The home's record of the
# confirmation (its database, read as root) says which client gave it.
screen_confirms() {
  local ref client
  step "a sensitive change confirmed on this screen: an API key made in Prism"
  # The person's way there from the desktop, which lists no page: its
  # search, which does.
  guest_chord ctrl shift k || fail "QMP did not send the keys"
  sleep 3
  # Its search, typed into, lists the page below what was typed, and a
  # press of that result opens it.
  printf 'API keys' | guest_keys || fail "QMP did not type"
  sleep 3
  screen_press 'API Keys' last || fail "the search listed no API Keys result to press ($GUEST_DIR/screen-press.txt)"
  sleep 8
  check "the search's API Keys result opens the API Keys page, its Create key shown" screen_shows 'Create key' 10
  check "screenshot screen-api-keys.png" guest_screenshot screen-api-keys.png
  # Create key opens the form, and the header's button goes; Tab reaches
  # the form's name, and Enter there submits it, which asks the fresh
  # confirmation.
  screen_press 'Create key' || fail "the screen did not press Create key ($GUEST_DIR/screen-press.txt)"
  sleep 3
  since=$(guest_ssh 'date +%s')
  printf '\tproof-key\n' | guest_keys || fail "QMP did not type the key's name"
  sleep 6
  check "screenshot screen-confirm-asked.png" guest_screenshot screen-confirm-asked.png
  confirm_page_until confirm-drawn "$since" 60
  check "Create key opened the screen's own page by itself, which asks for the key CYFR is asked to make in its words" \
    sh -c 'grep -q "action=\"/confirm/decide\"" "$1" && grep -qF "Make the API key proof-key?" "$1"' sh "$GUEST_DIR/shell-confirm-drawn.html"
  check "screenshot screen-confirm-drawn.png" guest_screenshot screen-confirm-drawn.png
  ref=$CONFIRM_REF
  [ -n "$ref" ] || return 0
  shell_page confirm-plain
  check "a local program's plain read of the page is shown neither the change nor its reference" \
    sh -c '! grep -qF "Make the API key" "$1" && ! grep -q key.create "$1" && ! grep -qF "$2" "$1" && grep -q "A confirmation is open" "$1"' sh "$GUEST_DIR/shell-confirm-plain.html" "$ref"

  step "Cancel signs nothing"
  check "the confirmation's Cancel is tapped" screen_press Cancel
  sleep 5
  shell_page confirm-cancelled
  check "the screen says nothing was confirmed" grep -q 'Nothing was confirmed' "$GUEST_DIR/shell-confirm-cancelled.html"
  confirmation_state cancelled "$ref"
  check "the home holds the change still pending, confirmed by no client" \
    json_is "$GUEST_DIR/confirmation-cancelled.json" '{"state": "pending", "confirmed_client_id": null, "proof": null}'
  # The answered window closes by itself, and Prism, which still asks,
  # is on the screen again, its key's form as it was: pressing what asked
  # once more opens the screen's own page again for the request that
  # waits (the system layer's on_outcome :waiting).
  sleep 6
  check "screenshot screen-confirm-cancelled.png" guest_screenshot screen-confirm-cancelled.png

  step "a wrong PIN, then the PIN again, confirm it on this screen"
  since=$(guest_ssh 'date +%s')
  # The one Create key on the screen now is the form's own.
  screen_press 'Create key' || fail "the screen did not press the form's Create key again ($GUEST_DIR/screen-press.txt)"
  confirm_page_until confirm-again "$since" 60
  check "Create key pressed again opens the screen's own page for the same request" \
    sh -c 'grep -qF "Make the API key proof-key?" "$1" && grep -qF "$2" "$1"' sh "$GUEST_DIR/shell-confirm-again.html" "$ref"
  check "a wrong PIN, 000000, is tapped into the confirmation and its Confirm tapped" confirm_tapped 000000
  sleep 6
  confirm_page confirm-wrong
  check "a wrong PIN confirms nothing: the screen says so and still asks" \
    sh -c 'grep -q "That is not this device" "$1" && grep -q "action=\"/confirm/decide\"" "$1"' sh "$GUEST_DIR/shell-confirm-wrong.html"
  confirmation_state wrong "$ref"
  check "the home still holds it pending" json_is "$GUEST_DIR/confirmation-wrong.json" '{"state": "pending", "confirmed_client_id": null}'
  # The PIN makes the key, which Prism shows once, in a card the person
  # closes with its Done.
  check "the $SECRET_NAME is tapped into the confirmation and its Confirm tapped" confirm_tapped "$SECRET"
  sleep 8
  shell_page confirmed
  check "the screen confirmed it with the PIN again" grep -q 'Confirmed on this device' "$GUEST_DIR/shell-confirmed.html"
  check "Prism shows the key it made" screen_shows 'Copy this key now' 30
  screen_press Done last || fail "the screen did not press the key's Done ($GUEST_DIR/screen-press.txt)"
  check "the key's card is closed" screen_shows_not 'Copy this key now' 15
  check "screenshot screen-key-made.png" guest_screenshot screen-key-made.png
  confirmation_state confirmed "$ref"
  client=$(guest_ssh "python3 -I -c 'import json, sys; l = json.load(open(sys.argv[1])); print(l[\"homes\"][l[\"last\"]][\"client_id\"])' ~/.cyfr/device/homes.json")
  check "the home records it confirmed by this screen's own client ($client) and consumed by the key's making" \
    json_is "$GUEST_DIR/confirmation-confirmed.json" "{\"state\": \"consumed\", \"confirmed_client_id\": \"$client\"}"
}

# confirm_tapped SECRET: as a person at the box confirms, by touch: the
# confirmation's field tapped by its label, which holds it, SECRET tapped
# on the on-screen keyboard's keys, then the confirmation's Confirm, the
# lower of the two the page shows (its heading is the other).
confirm_tapped() {
  screen_press "$SECRET_NAME again" && screen_tap "$1" && screen_press Confirm last
}

# confirm_page_until NAME SINCE SECONDS: the confirmation as the window
# Prism opened shows it, in GUEST_DIR/shell-NAME.html: the reference that
# window's address names, read from the requests the box observed the
# screen make after SINCE (the guest's Unix seconds) into CONFIRM_REF, asked of the shell's
# page, which shows a drawn confirmation only to a request naming it; read
# each 3 s until the page draws it, within SECONDS.
CONFIRM_REF=""
confirm_page_until() {
  local closes
  budget "$3" || return 1
  closes=$((SECONDS + BUDGET))
  while :; do
    CONFIRM_REF=$(guest_root_out "python3 -I /root/box.py visits $OBSERVED $2 7340 '/confirm?ref='" 2>/dev/null |
      sed -n 's/.*[?&]ref=\([A-Za-z0-9_-]*\).*/\1/p' | tail -n 1)
    if [ -n "$CONFIRM_REF" ]; then
      confirm_page "$1"
      grep -q 'action="/confirm/decide"' "$GUEST_DIR/shell-$1.html" && return 0
    fi
    [ "$SECONDS" -lt "$closes" ] || return 1
    sleep 3
  done
}

# confirm_page NAME: the shell's page asked for the confirmation
# CONFIRM_REF names, in GUEST_DIR/shell-NAME.html.
confirm_page() { guest_ssh "curl -s 'http://127.0.0.1:7340/confirm?ref=$CONFIRM_REF'" >"$GUEST_DIR/shell-$1.html" 2>&1; }

# athanors_filled: the home's athanors, read from its SQLite database as
# root into GUEST_DIR/athanors.json each 5 s until every fill has ended,
# provisioned or failed, and there is one; the last read after 90 s
# without that.
athanors_filled() {
  local closes
  budget 90 || return 0
  closes=$((SECONDS + BUDGET))
  while :; do
    guest_root_out "python3 -I /home/proof/box.py athanors /home/proof/cyfr/data/cyfr.db" >"$GUEST_DIR/athanors.json"
    python3 -I -c '
import json, sys
rows = json.load(open(sys.argv[1]))
sys.exit(0 if rows and all(r["provisioned_at"] or r["provisioning_failure"] for r in rows) else 1)' "$GUEST_DIR/athanors.json" 2>/dev/null && return 0
    [ "$SECONDS" -lt "$closes" ] || return 0
    sleep 5
  done
}

# confirmation_state NAME REF: the home's record of the confirmation REF,
# read from its SQLite database as root, in GUEST_DIR/confirmation-NAME.json.
confirmation_state() {
  guest_root_out "python3 -I /home/proof/box.py confirmation /home/proof/cyfr/data/cyfr.db $2" >"$GUEST_DIR/confirmation-$1.json"
}

# json_is FILE EXPECTED: whether the JSON object in FILE holds every field
# of the JSON object EXPECTED with its value.
json_is() {
  python3 -I -c '
import json, sys
got, want = json.load(open(sys.argv[1])), json.loads(sys.argv[2])
sys.exit(0 if all(got.get(k) == v for k, v in want.items()) else 1)' "$1" "$2" 2>/dev/null
}

# The shell killed: the launcher starts it again, locked, and the session
# it held ends at the home within 60 s.
screen_killed() {
  local old new took
  step "the shell killed: the launcher starts it again, locked, and its session ends"
  old=$(guest_ssh 'pgrep -f "cyfr internal [s]creen-shell"')
  guest_ssh 'pkill -KILL -f "cyfr internal [s]creen-shell"' || fail "the shell was not killed"
  took=$(cookie_out_within unsilenced 75)
  check "the killed shell's session ended within 60 s ($(took_said unsilenced "$took" 75))" sh -c '[ -n "$1" ] && [ "$1" -le 60 ]' sh "$took"
  shell_page_until killed 'CYFR is locked' 30
  new=$(guest_ssh 'pgrep -f "cyfr internal [s]creen-shell"')
  check "the launcher started the shell again (pid $old, then ${new:-none})" sh -c '[ -n "$2" ] && [ "$1" != "$2" ]' sh "$old" "$new"
  check "the shell started again locked" grep -q 'CYFR is locked' "$GUEST_DIR/shell-killed.html"
  screen_ready
  guest_ssh 'ps -u proof -o pid=,ppid=,args= | grep -E "[w]vkbd|[s]wayidle"' >"$GUEST_DIR/screen-children-killed.txt" 2>&1
  check "the killed shell left no keyboard or idle watch behind: one of each runs" \
    sh -c '[ "$(grep -c wvkbd "$1")" = 1 ] && [ "$(grep -c swayidle "$1")" = 1 ]' sh "$GUEST_DIR/screen-children-killed.txt"
  check "screenshot screen-killed.png" guest_screenshot screen-killed.png
}

# The shell's connection to CYFR severed: its packets, on the ports of its
# own connections alone, dropped both ways, while Prism's page in the app
# keeps its own. The session ends within 60 s; the shell, its ping
# unanswered, locks the screen as unreachable at its next report, which
# replaces the page held open, unless the home's end came first and sent
# that page to the sign-in page; and once the connection is back the
# screen is still locked, for the lost connection and not for idleness.
screen_severed() {
  local ports cut took seen closes
  step "the shell's connection to CYFR severed past 60 s while Prism's page stays open"
  screen_unlock
  check "the screen sends CYFR the next unlock's session cookie" screen_cookie severed
  check "the home serves it$(uncaptured severed)" cookie_is in severed
  ports=$(guest_root_out "ss -tnpH state established '( dport = :4000 )' | grep '\"cyfr\",' | awk '{print \$3}' | sed 's/.*://'" | tr '\n' ' ')
  check "the shell holds its connection to CYFR (local ports $ports)" test -n "${ports// /}"
  cut=$(guest_ssh 'date +%s')
  guest_root "for p in $ports; do for c in INPUT OUTPUT; do for d in sport dport; do
      iptables -w -I \$c -p tcp --\$d \$p -m comment --comment cyfr-proof-sever -j DROP || exit 1
    done; done; done" || fail "the shell's connection was not severed ($GUEST_DIR/root.txt)"
  # A key that types nothing restarts the five minutes without input, so
  # no idle lock comes inside this case's waits.
  guest_chord shift || fail "QMP did not send the key"
  check "screenshot screen-severed.png" guest_screenshot screen-severed.png
  took=$(cookie_out_within severed 150)
  check "the severed shell's session ended within 60 s, a poll's 5 s aside ($(took_said severed "$took" 150))" \
    sh -c '[ -n "$1" ] && [ "$1" -le 65 ]' sh "$took"
  budget 90 || BUDGET=0
  closes=$((SECONDS + BUDGET))
  until seen=$(guest_root_out "python3 -I /root/box.py visits $OBSERVED $cut 4000 /login" 2>/dev/null) && [ -n "$seen" ] ||
    { shell_page severed-locked && grep -q "CYFR is locked" "$GUEST_DIR/shell-severed-locked.html"; } ||
    [ "$SECONDS" -ge "$closes" ]; do sleep 10; done
  check "Prism's page, held open past the session's end, went to the sign-in page or was replaced by the lock page (${seen:-locked})" \
    sh -c '[ -n "$1" ] || grep -q "CYFR is locked" "$2"' sh "$seen" "$GUEST_DIR/shell-severed-locked.html"
  check "screenshot screen-severed-after.png" guest_screenshot screen-severed-after.png
  guest_root_out 'iptables -w -L -v -n -x' >"$GUEST_DIR/severed-counters.txt"
  check "the cut dropped the shell's packets" \
    sh -c 'awk "/cyfr-proof-sever/ { n += \$1 } END { exit !(n > 0) }" "$1"' sh "$GUEST_DIR/severed-counters.txt"
  guest_root "for p in $ports; do for c in INPUT OUTPUT; do for d in sport dport; do
      iptables -w -D \$c -p tcp --\$d \$p -m comment --comment cyfr-proof-sever -j DROP
    done; done; done" || fail "the cut was not undone ($GUEST_DIR/root.txt)"

  step "the connection back: the shell finds its channel gone and locks"
  guest_chord shift || fail "QMP did not send the key"
  shell_page_until severed-back 'CYFR is locked' 180
  check "once the connection is back the shell locks, its channel gone, not for idleness" \
    sh -c 'grep -q "CYFR is locked" "$1" && ! grep -q "five minutes without use" "$1"' sh "$GUEST_DIR/shell-severed-back.html"
  screen_ready
  check "screenshot screen-severed-back.png" guest_screenshot screen-severed-back.png
}

# screen_stays_stopped STOP FILE: STOP run as root on the guest, then a
# watch that kills nothing: the screen's processes have 20 seconds to end
# by themselves, and then for five seconds in a row none of the account's
# labwc, the D-Bus daemon dbus-run-session started, launcher, screen
# shell, keyboard, idle watch or CYFR app, any process of its own among
# them, may run. Every process
# it sees is kept in FILE with its parent: pid, parent pid, start time
# and command line, so a process left over or come back names what
# started it (the brackets keep each pattern from matching the shells
# that carry it). 1 when the 20 seconds pass with one still running, or
# one runs during the five.
screen_stays_stopped() {
  guest_root_out "$1; "'
    seen() {
      { pgrep -u proof -x labwc
        pgrep -u proof -f "^dbus-daemon --nofork --print-addres[s]"
        pgrep -u proof -f "/\.cyfr/screen/launcher\.s[h]"
        pgrep -u proof -f "cyfr internal screen-shel[l]"
        pgrep -u proof -x wvkbd-mobintl
        pgrep -u proof -x swayidle
        pgrep -u proof -f "^/opt/cyfr/CYF[R]"
      } | sort -un | paste -sd, -
    }
    record() {
      echo "== $(date -u +%FT%T.%NZ)"
      ps -o pid=,ppid=,lstart=,args= -p "$1"
      parents=$(ps -o ppid= -p "$1" | tr -d " " | sort -u | paste -sd, -)
      [ -z "$parents" ] || ps -o pid=,ppid=,lstart=,args= -p "$parents" | sed "s/^/parent /"
    }
    ended=no
    for i in $(seq 20); do
      pids=$(seen)
      if [ -z "$pids" ]; then ended=yes; break; fi
      record "$pids"
      sleep 1
    done
    [ "$ended" = yes ] || { echo "== still running 20 seconds after the stop"; exit 1; }
    for i in 1 2 3 4 5; do
      sleep 1
      pids=$(seen)
      [ -z "$pids" ] || { record "$pids"; echo "== running again within five seconds"; exit 1; }
    done
    exit 0' >"$GUEST_DIR/$2" 2>&1
}

# screen_stop_watched WHAT STOP FILE: screen_stays_stopped STOP FILE as a
# check named by WHAT; once a failure is recorded, what the watch saw is
# killed, the launcher first, so the rest of the run can go on.
screen_stop_watched() {
  local status=0
  screen_stays_stopped "$2" "$3" || status=$?
  check "$1: the screen's processes end by themselves within 20 s and none runs for five seconds in a row ($GUEST_DIR/$3)" test "$status" = 0
  [ "$status" = 0 ] || guest_root '
    pkill -KILL -u proof -f "/\.cyfr/screen/launcher\.s[h]"; pkill -KILL -u proof -f "cyfr internal screen-shel[l]"
    pkill -KILL -u proof -f "^/opt/cyfr/CYF[R]"
    pkill -KILL -u proof -x labwc; pkill -KILL -u proof -x wvkbd-mobintl; pkill -KILL -u proof -x swayidle
    pkill -KILL -u proof -f "^dbus-daemon --nofork --print-addres[s]"; true'
}

# screen_session_record WHEN: the guest's login sessions, whether logind
# ends a session's processes when it logs out (KillUserProcesses), the
# screen account's processes with their cgroups, and what logind and
# polkit said in the last two minutes, kept in screen-session.txt under
# WHEN.
screen_session_record() {
  { echo "== $1"
    guest_root_out 'date -u +%FT%T.%NZ
      loginctl list-sessions --no-legend
      busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager KillUserProcesses
      ps -u proof -o pid=,ppid=,lstart=,cgroup=,args= | cut -c1-240
      journalctl -b -o short-iso --no-pager --since -2min | grep -E "systemd-logind|polkitd|cyfr-screen"'
  } >>"$GUEST_DIR/screen-session.txt" 2>&1
}

# No login session is on tty1, where the screen's was.
screen_session_gone() {
  guest_root '! loginctl list-sessions --no-legend | grep -qw tty1'
}

# The session open on the screen is on no disk: no cookie store of the
# screen's account holds its cookie while Prism is open, and after a
# reboot the screen boots locked and that cookie opens nothing.
screen_keeps_no_session() {
  local stored closes
  step "the session open on the screen is on no disk, and a reboot ends it"
  screen_unlock
  check "the screen sends CYFR that unlock's session cookie" screen_cookie kept
  check "the home serves it$(uncaptured kept)" cookie_is in kept
  # The stores are read by the cookie's name (box.py stored), each 5 s
  # for 45 s: a cookie store takes its writes in batches, seconds after
  # the page was sent the cookie.
  closes=$((SECONDS + 45))
  while stored=$(guest_root_out "python3 -I /root/box.py stored /home/proof/.config") && [ "$stored" = 0 ] &&
    [ "$SECONDS" -lt "$closes" ]; do sleep 5; done
  check "no cookie store of the screen's account holds CYFR's session cookie, read for 45 s (it holds ${stored:-unread})" test "$stored" = 0
  guest_reboot
  screen_back
  shell_page rebooted
  check "after the reboot the screen boots locked" grep -q 'CYFR is locked' "$GUEST_DIR/shell-rebooted.html"
  check "screenshot screen-rebooted.png" guest_screenshot screen-rebooted.png
  check "the session it had open opens nothing$(uncaptured kept)" cookie_is out kept
}

clean_install() {
  guest_boot clean 8192 40G
  tty1_login
  box_install
  check "screenshot screen-setup.png" guest_screenshot screen-setup.png
  shell_page setup
  check "the screen shows the shell's own setup page" grep -q 'Set up CYFR' "$GUEST_DIR/shell-setup.html"
  guest_ssh "sed -n 's/^CYFR_SETUP_TOKEN=//p' ~/cyfr/.env" >"$WORK/token" 2>&1
  guest_ssh 'ps -eo args' >"$GUEST_DIR/processes.txt" 2>&1
  check "the setup token is in no process's arguments" sh -c '[ -s "$1" ] && ! grep -qF "$(cat "$1")" "$2"' sh "$WORK/token" "$GUEST_DIR/processes.txt"
  check "no screen file holds the setup token" guest_ssh "! grep -rqF \"\$(sed -n 's/^CYFR_SETUP_TOKEN=//p' ~/cyfr/.env)\" ~/cyfr/.cyfr/screen ~/.cyfr/device ~/.config/CYFR"

  # The account service names a policy: the page that asks the name offers its
  # terms after the field, read here from the page as the guest's loopback
  # serves it, never off the display, where the screen's keyboard may cover
  # that line. The line typed ticks it (Tab, Space) before Enter.
  shell_page terms '?way=new'
  check "the page that asks the name offers the account service's terms, $ACCOUNT_SERVICE/v1/legal/version" \
    sh -c 'grep -qF "I accept the terms</label>" "$2" && grep -qF "<p>The terms are at <span class=\"code\">$1</span></p>" "$2"' \
    sh "$ACCOUNT_SERVICE/v1/legal/version" "$GUEST_DIR/shell-terms.html"

  step "setup on the screen, typed: a name, then the PIN (or passphrase) twice"
  printf '\n' | guest_keys || fail "QMP did not press Get your @name"
  sleep 3
  check "screenshot screen-name.png" guest_screenshot screen-name.png
  printf 'alice\t \n' | guest_keys || fail "QMP did not type"
  sleep 5
  # What follows the name, as the shell answers a local program the same
  # name: asked before the person typed it, it would stand in their field.
  shell_posts asked /setup 'way=new&name=alice&accept=yes'
  if [ "$GUEST_TPM" = swtpm ]; then
    check "with a chip it asks for a six-digit PIN once a name is given" grep -q 'Choose a PIN' "$GUEST_DIR/shell-asked.html"
  else
    check "without a chip it asks for the passphrase it shows once a name is given" grep -q '>Show the passphrase</button>' "$GUEST_DIR/shell-asked.html"
  fi
  if [ "$GUEST_TPM" = none ]; then
    check "a local program asking the page after the name is shown no passphrase, only Show the passphrase" \
      sh -c '! grep -q "<p class=\"code\">" "$1" && grep -qF ">Show the passphrase</button>" "$1"' sh "$GUEST_DIR/shell-asked.html"
    printf '\n' | guest_keys || fail "QMP did not press Show the passphrase"
    sleep 5
    check "screenshot screen-passphrase.png" guest_screenshot screen-passphrase.png
    shell_page shown
    shell_posts shown-asked /setup 'way=new&name=alice&accept=yes'
    check "once the screen shows it, a local program still is shown no passphrase" \
      sh -c '! grep -q "<p class=\"code\">" "$1" "$2" && grep -qF ">Show a new passphrase</button>" "$2"' sh "$GUEST_DIR/shell-shown.html" "$GUEST_DIR/shell-shown-asked.html"
    SECRET=$(drawn_passphrase drawn)
    check "a draw answers its own request a six-word passphrase" sh -c '[ "$(printf %s "$1" | wc -w)" = 6 ]' sh "$SECRET"
    # The page that shows the passphrase keeps the screen's keyboard off it:
    # its first field is one Tab away.
    printf '\t123456\t123456\n' | guest_keys || fail "QMP did not type"
    sleep 5
    shell_page six-digits
    check "without a chip six digits are refused" grep -q 'needs the six-word passphrase' "$GUEST_DIR/shell-six-digits.html"
    check "a refused PIN made no key" guest_ssh '! test -e ~/.cyfr/device/holder.json'
    KIND=software SECRET_NAME=Passphrase
  else
    SECRET=$(printf '%06d' $((RANDOM % 1000000)))
    KIND=chip SECRET_NAME=PIN
  fi
  printf '%s\t%s\n' "$SECRET" "$SECRET" | guest_keys || fail "QMP did not type"
  sleep 15
  guest_ssh 'stat -c %a ~/.cyfr/device/holder.json && cat ~/.cyfr/device/holder.json' >"$GUEST_DIR/holder.txt" 2>&1
  check "the key record is the box's alone, mode 600" sh -c '[ "$(head -n 1 "$1")" = 600 ]' sh "$GUEST_DIR/holder.txt"
  check "the key is held by the $KIND holder" grep -qE "\"kind\": *\"$KIND\"" "$GUEST_DIR/holder.txt"
  check "the key record holds neither the PIN nor the passphrase" sh -c '! grep -qF -- "$1" "$2"' sh "$SECRET" "$GUEST_DIR/holder.txt"
  check "screenshot screen-account.png" guest_screenshot screen-account.png
  shell_page recovery
  if grep -q 'Your recovery code' "$GUEST_DIR/shell-recovery.html"; then
    screen_signed_in
  elif grep -q 'accept the terms' "$GUEST_DIR/shell-recovery.html"; then
    check "the setup page made the account: it says the account service's terms were not accepted (shell-recovery.html)" false
  elif grep -q 'account service could not be reached' "$GUEST_DIR/shell-recovery.html"; then
    check "the setup page made the account: it says the account service could not be reached (shell-recovery.html)" false
  else
    check "the setup page shows the account's recovery code (it shows shell-recovery.html)" false
  fi

  # volumes_seen AT: the docker volumes with their labels, and the docker
  # context, as the test account and as root, with root's view of the
  # daemon's root directory and every container's mounts, in
  # GUEST_DIR/volumes-AT.txt and printed: an observation, never a check.
  volumes_seen() {
    {
      echo "volumes $1, as proof:"
      guest_ssh 'docker context show; docker volume ls --format "{{.Name}} {{.Labels}}"' 2>&1 || echo "(the read failed)"
      echo "volumes $1, as root:"
      guest_root_out 'docker context show; docker info --format "root {{.DockerRootDir}} driver {{.Driver}}"; docker volume ls --format "{{.Name}} {{.Labels}}"; echo containers:; docker ps -a --format "{{.Names}} {{.Status}} {{.Mounts}}"' 2>&1 || echo "(the read failed)"
    } | tee "$GUEST_DIR/volumes-$1.txt" | sed 's/^/observed: /'
  }

  step "cyfr down, then a reboot: CYFR stays down and the screen says why"
  volumes_seen stack-up
  guest_ssh '~/.local/bin/cyfr down' >"$GUEST_DIR/down.txt" 2>&1 || fail "cyfr down failed ($GUEST_DIR/down.txt)"
  volumes_seen after-cyfr-down
  guest_reboot
  screen_runs || fail "labwc and the CYFR app did not come back on tty1 ($GUEST_DIR/screen.txt)"
  sleep 20
  check "screenshot screen-waiting.png" guest_screenshot screen-waiting.png
  check "the waiting page is on the screen, not the setup page" sh -c '! cmp -s "$1" "$2"' sh "$GUEST_DIR/screen-waiting.png" "$GUEST_DIR/screen-setup.png"
  check "cyfr down stayed effective: no container runs" guest_ssh '[ -z "$(docker ps -q)" ]'
  check "CYFR does not answer" guest_ssh '! curl -s -o /dev/null --max-time 2 http://localhost:4000/'
  guest_ssh 'cat /sys/class/tty/tty0/active' >"$GUEST_DIR/vt-before.txt" 2>&1
  check "the screen is on tty1" grep -qx tty1 "$GUEST_DIR/vt-before.txt"
  guest_qmp send-key '{"keys": [{"type": "qcode", "data": "ctrl"}, {"type": "qcode", "data": "alt"}, {"type": "qcode", "data": "f2"}]}' >/dev/null || fail "QMP did not send the keys"
  sleep 5
  guest_ssh 'cat /sys/class/tty/tty0/active; systemctl is-active getty@tty2' >"$GUEST_DIR/vt-after.txt" 2>&1
  check "Ctrl+Alt+F2 reaches a terminal on tty2" sh -c '[ "$(cat "$1")" = "tty2
active" ]' sh "$GUEST_DIR/vt-after.txt"
  check "screenshot screen-terminal.png" guest_screenshot screen-terminal.png

  step "cyfr uninstall --yes stops CYFR as cyfr down does, removes the CYFR app, and removes nothing else from the folder: the folder, the volumes, the settings and the device key as cyfr down left them"
  # Read as root after cyfr down and again after the uninstall, and
  # compared whole: the folder, each volume's files and the account's
  # ~/.cyfr (its settings and device key), each entry's kind, size, mode,
  # owner and link target and each file's digest. Any read that fails
  # fails the step; ~/.cyfr is recorded absent only when there is none.
  left_as_it_was() {
    guest_root_out '
      set -eu
      t=$(mktemp -d)
      tree() {
        (cd "$1" && find . -printf "%p %y %s %m %U:%G %l\n" >"$t/entries" && find . -type f -print0 >"$t/files")
        sort "$t/entries"
        sort -z "$t/files" | (cd "$1" && xargs -0 -r sha256sum)
      }
      echo folder:
      tree /home/proof/cyfr
      volumes=$(docker volume ls -q)
      for v in $(printf "%s\n" $volumes | sort); do
        echo "volume $v:"
        m=$(docker volume inspect -f "{{.Mountpoint}}" "$v")
        tree "$m"
      done
      echo settings and device key:
      if [ -e /home/proof/.cyfr ]; then tree /home/proof/.cyfr; else echo absent; fi
      rm -r "$t"'
  }
  # The names the uninstall's volume command gives, one a line, sorted;
  # none when it prints no such command.
  uninstall_volume_names() {
    local line
    line=$(grep '^    docker volume rm ' "$GUEST_DIR/transcript-uninstall.txt" || true)
    # shellcheck disable=SC2086 # the line's quoted names, split into words
    printf '%s\n' ${line#    docker volume rm } | tr -d "'" | sed '/^$/d' | sort
  }
  # The volume command names exactly the volumes of the stack it
  # uninstalls, those labelled with its compose project (cyfr, the
  # folder's name, every engine call's -p), and is absent when that stack
  # has none. The CYFR the app set up, taken down with cyfr down earlier,
  # keeps volumes of its own project on the guest.
  volume_command_names_the_volumes() {
    [ "$(uninstall_volume_names)" = "$(sort "$GUEST_DIR/stack-volumes.txt")" ]
  }
  # No volume the first listing found outside that project is named.
  volume_command_names_no_other_project() {
    local others
    others=$(sed -n 's/^volume \(.*\):$/\1/p' "$GUEST_DIR/left-before.txt" | sort | comm -23 - <(sort "$GUEST_DIR/stack-volumes.txt"))
    [ -z "$(comm -12 <(uninstall_volume_names) <(printf '%s\n' "$others" | sed '/^$/d'))" ]
  }
  # The commands uninstall prints are its removal of the stack's volumes
  # and of the AppArmor profile .env names, and no other (removals.sh).
  # ~/.cyfr's removal and the CYFR app's own folder's are each printed where
  # it is still there, as both are in the guest, whose screen's app ran.
  printed_removals_are_the_product_s() {
    local own='' data=''
    guest_ssh 'test -e /home/proof/.cyfr' && own=/home/proof/.cyfr
    guest_ssh 'test -e /home/proof/.config/CYFR' && data=/home/proof/.config/CYFR
    printed_removals "$GUEST_DIR/transcript-uninstall.txt" "$(guest_ssh "sed -n 's/^CYFR_LOCUS_APPARMOR=//p' ~/cyfr/.env | tail -n 1")" /home/proof/cyfr "$own" "$data"
  }
  check "cyfr down stops the stack first" guest_ssh 'cyfr down'
  # The screen's browser writes its profile in the folder until the screen
  # stops, which cyfr down leaves running: it is stopped before the first
  # listing, so the two listings compare cyfr down's stop with the
  # uninstall's.
  screen_session_record before-the-stop
  screen_stop_watched "systemctl stop cyfr-screen" 'systemctl stop cyfr-screen' screen-holders.txt
  screen_session_record after-the-stop
  check "the screen's stop ends its login session" screen_session_gone
  check "the guest has logger, which the screen's session.sh says a refused end with, installing nothing" guest_ssh 'command -v logger'
  volumes_seen after-the-reboot-and-cyfr-down
  left_as_it_was >"$GUEST_DIR/left-before.txt" 2>&1 || fail "what the uninstall leaves could not be read after cyfr down ($GUEST_DIR/left-before.txt)"
  guest_ssh 'docker volume ls -q --filter label=com.docker.compose.project=cyfr' >"$GUEST_DIR/stack-volumes.txt" 2>&1 ||
    fail "the stack's volumes could not be listed ($GUEST_DIR/stack-volumes.txt)"
  # The screen holds tty1 since the reboot, which ended tty1's tmux
  # session: the step types into a detached one, which gives sudo its
  # terminal all the same.
  guest_ssh 'tmux has-session -t proof 2>/dev/null || tmux new-session -d -s proof -x 200 -y 50' ||
    fail "no tmux session for the uninstall"
  pane_wait '\$ *$' 30 || fail "the uninstall's shell drew no prompt within $PANE_BUDGET s"
  pane_step uninstall 'cyfr uninstall --yes' 600 "$SUDO_PROMPT" @password
  check "cyfr uninstall exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "sudo asks once (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 1
  check "cyfr says whose password on the line before sudo's prompt" sh -c 'grep -A1 -xF -- "$1" "$2" | sed -n 2p | grep -qE -- "$3"' sh \
    "$PASSWORD_SENTENCE" "$GUEST_DIR/transcript-uninstall.txt" "$SUDO_PROMPT"
  check "it names the folder by its path" transcript_has uninstall "^  every file in /home/proof/cyfr, CYFR's data among them, which this command removes:\$"
  check "the volumes' command it prints removes exactly the stack's volumes" volume_command_names_the_volumes
  check "it names no volume of another project" volume_command_names_no_other_project
  check "no printed command removes anything else of the person's: it prints the folder's removal as root, ~/.cyfr's and the CYFR app's own folder's where each is still there, the stack's volumes' and that of the AppArmor profile .env names, of the product's shape, each once" \
    printed_removals_are_the_product_s
  check "it names the CYFR app among what it removes, and says it removed it" \
    sh -c 'grep -qx "  the CYFR app, the package cyfr-desktop" "$1" && grep -qx "Removed the CYFR app." "$1"' sh "$GUEST_DIR/transcript-uninstall.txt"
  pane_step_end uninstall
  screen_stop_watched "after the uninstall" : screen-holders-uninstall.txt
  screen_session_record after-the-uninstall
  check "after the uninstall no login session is on tty1" screen_session_gone
  left_as_it_was >"$GUEST_DIR/left-after.txt" 2>&1 || fail "what the uninstall left could not be read ($GUEST_DIR/left-after.txt)"
  volumes_seen after-the-uninstall
  check "the folder, the volumes, the settings and the device key are as cyfr down left them" cmp -s "$GUEST_DIR/left-before.txt" "$GUEST_DIR/left-after.txt"
  check "no container and no custom network of CYFR is left" guest_ssh '[ -z "$(docker ps -aq)$(docker network ls -q --filter type=custom)" ]'
  check "no CYFR image is left" guest_ssh "! docker image inspect $APP_IMAGE >/dev/null 2>&1 && ! docker image inspect $LOCUS_IMAGE >/dev/null 2>&1"
  check "the program and its link onto PATH are gone" guest_ssh '! ls -d ~/.local/bin/cyfr /usr/local/bin/cyfr 2>/dev/null'
  check "the screen is given back to tty1's login prompt" guest_ssh 'systemctl is-active --quiet getty@tty1 && ! systemctl is-enabled --quiet cyfr-screen && [ ! -e /etc/systemd/system/cyfr-screen.service ]'
  check "the CYFR app's package is removed, its program with it" guest_ssh '[ "$(dpkg-query -W -f "\${db:Status-Status}" cyfr-desktop 2>/dev/null)" != installed ] && [ ! -e /opt/cyfr/CYFR ]'
  check "Docker and the packages stay" guest_ssh 'docker info >/dev/null && dpkg-query -W -f "\${db:Status-Status}" docker.io cosign | grep -qx installedinstalled'
  cyfr_run_guarded end final
  # Whether the box's screen loaded a page of the account service: any of
  # its pages asked from the guest's loopback, where the screen asks (the
  # shell asks its configuration and the logs, this proof the names and
  # the logs). An observation, never a check.
  account_seen end
  echo "observed: the account service answered $(grep -cE '^standin: 127\.0\.0\.1 "GET /account/(new|sign|add|recover|devices|sw\.js|account\.js|account\.css)[ ?#]' "$GUEST_DIR/standin-end.txt") requests for its pages from the guest's loopback (standin-end.txt)" |
    tee -a "$GUEST_DIR/results.txt"
  guest_journal
  proof_guest_stop "$GUEST" "$GUEST_DIR"
  part_verdict clean
}

if [ "${RELEASE_BOOT_STACK:-v1}" = v2 ]; then
  # shellcheck source=run-v2.sh
  . "$HERE/run-v2.sh"
  exit 1
fi

status=0
proof_image_use
proof_kvm_preflight
proof_base_verify
proof_seed
candidate_build
candidate_app_build
candidate_server_use
clean_install || status=$?
echo
echo "install proof: $(tr '\n' ';' <"$OUT/results.txt" 2>/dev/null) evidence in $OUT"
exit "$status"
