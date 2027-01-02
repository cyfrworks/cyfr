#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The install proof: a CYFR set up from the command line on a server without a
# desktop, a clean Ubuntu 26.04 guest under QEMU/KVM, and its first person
# signed in for real. The QEMU is inside a container built from this
# directory's Dockerfile, so the verification host installs nothing and joins
# no group. What is typed is typed into the guest's own terminal, on its first
# console, as a person's typing does.
#
#   docker build --tag IMAGE --file Dockerfile .
#   RELEASE_BOOT_IMAGE=IMAGE tests/install-screen-proof/run.sh [--out DIR]
#
#   installs   the install script, as `curl ... | sh` pipes it, puts the
#              published release's cyfr down, verified, and says how it is found;
#              this tree's cyfr then takes its place (candidate.txt). While
#              no release is published yet there is nothing for it to install:
#              the step is not shown, which the run and its results.txt say,
#              and this tree's cyfr is put where the script puts one. A listing
#              of GitHub's that is not read, or that holds releases the install
#              line cannot take, ends the run.
#   refuses    `cyfr up` with a wrong password at sudo's prompt, and by an
#              account outside the sudo group: nothing is installed or made.
#   first run  `cyfr up` installs Docker and loads the AppArmor profile at one
#              prompt of sudo's, lays CYFR's folder down, asks its one
#              question, which is given no answer, and ends before anything
#              starts, since no registry has this tree's images.
#   starts     with the images loaded and the account service named in .env,
#              `cyfr up` starts CYFR at http://localhost:4000 and gives the
#              setup link, once: its token is in no file and no argument.
#   again      in that same terminal, older than the docker group the first
#              run joined, `cyfr down`, `cyfr up`, `cyfr backup` and `cyfr
#              access status` each reach Docker, through sg. No later start
#              gives a setup link, and the first one stays good.
#   person     an account at the guest's account service opens the setup link,
#              signed for with its passkey, and administers the home by the
#              cookie `cyfr_session`; without a session a call is answered 401,
#              the link opens nothing a second time, and the account signs in
#              again by itself (person.mjs).
#   reboots    the guest reboots: the AppArmor profile .env names is loaded
#              again, CYFR runs and answers with nobody running `cyfr up`, and
#              the first person signs in as the same person, at the same
#              athanor.
#   goes       `cyfr down` stops it all; `cyfr uninstall` takes the images, the
#              networks and the program, leaves CYFR's folder and its
#              volumes byte for byte, and names the command for each.
#
# The candidate is a stand-in for a signed one, which results.txt says: its
# cyfr reads its release, unsigned, from a folder on the guest, and its images
# are loaded and not pulled; candidate.txt records the tree's commit and each
# artifact. So the proof does not show a signed scaffold fetched and verified,
# nor the images it names pulled, which only a published release can. Nor does
# it show the install script going on into cyfr up, which
# tests/install-verify-test.sh holds with stand-ins. No packet reaches
# cyfr.run and none asks for tailcat.dev (lib.sh), and the account service is
# the stand-in at https://dir.test in the guest. The person's browser is this
# machine's Node, which finds the guest's loopback by a port the run's SSH
# connection forwards.
#
# The setup link's token is in this shell's memory and on its standard inputs
# alone: a transcript has it taken out (lib.sh, pane_save), no picture is
# taken while it is on the display, and the run ends by looking for it in its
# own evidence.
#
# Evidence goes under DIR (default a fresh
# ${TMPDIR:-/tmp}/<run prefix>cyfr-evidence.install-screen.XXXXXX, printed,
# which scripts/janitor.sh removes a week later, its rule 4), the guest's in
# clean/. The run's scratch directory, <run prefix>install-screen.XXXXXX under
# ${TMPDIR:-/tmp}, holds the guest's SSH key and password and its people's
# keys: the teardown removes it, and scripts/janitor.sh's rule 1 removes a
# killed run's. The base image is the host's cache and the proof image is
# shared, each made by tests/install-screen-proof/prepare.sh, and this tree's
# Locus image is shared too, made by scripts/image.sh --undated locus, all
# outside the queue before the run; without one the run exits 69, naming its
# command. The guest's overlay is in the Docker volume ${PROOF_RUN_PREFIX}disk.
#
# Every name the run gives Docker begins with PROOF_RUN_PREFIX, which
# scripts/heavy-check.sh sets; unset, it is scripts/lib/run-names.sh's prefix
# with this script's pid. It takes one quarter:
#   scripts/heavy-check.sh -t 3600 -- tests/install-screen-proof/run.sh
#
# Needs RELEASE_BOOT_IMAGE, docker on the image store that names a local image
# by its digest (scripts/ci/containerd-image-store.sh --check), the host's
# /dev/kvm, ssh, ssh-keygen, openssl, git, go, node, python3, timeout, flock,
# getent, and the guest's network: Ubuntu's archive and GitHub's releases.
# Stdout is framed `_START=<pid>` first and `_EXIT=<pid> <status>` last
# (scripts/await-task.sh). Exits 0 when every check passed; 1 when one
# failed or the run broke; 64 on usage or a refused prefix; 69 without a
# prerequisite; 130, 143 and 129 on INT, TERM and HUP.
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
proof_traps

usage() { echo "usage: $0 [--out DIR]"; }
OUT=""
while [ "$#" -gt 0 ]; do
  case $1 in
    --out)
      [ "$#" -ge 2 ] || { usage >&2; exit 64; }
      OUT=$2
      shift 2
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
# The name of the containers tests/lib/candidate-release.sh starts.
# shellcheck disable=SC2034
RUN="${PROOF_PREFIX}install"

for tool in docker ssh ssh-keygen openssl git go node python3 timeout flock getent; do
  command -v "$tool" >/dev/null 2>&1 || { echo "install proof: $tool is required" >&2; exit 69; }
done
[ -c /dev/kvm ] || { echo "install proof: this host has no /dev/kvm" >&2; exit 69; }
docker version --format '{{.Server.Version}}' >/dev/null 2>&1 || { echo "install proof: no Docker daemon answers" >&2; exit 69; }
"$ROOT/scripts/ci/containerd-image-store.sh" --check >/dev/null || {
  echo "install proof: the Docker daemon is not on the containerd image store (scripts/ci/containerd-image-store.sh)" >&2
  exit 69
}
CYFRD_IMAGE=${RELEASE_BOOT_IMAGE:-}
if [ -z "$CYFRD_IMAGE" ] || ! docker image inspect "$CYFRD_IMAGE" >/dev/null 2>&1; then
  echo "install proof: RELEASE_BOOT_IMAGE names no image here ('$CYFRD_IMAGE'); build this tree's first, outside the queue: docker build --tag IMAGE --file Dockerfile ." >&2
  exit 69
fi

if [ -z "$OUT" ]; then
  OUT=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-evidence.install-screen.XXXXXX") || exit 1
else
  mkdir -p "$OUT" || exit 1
fi
OUT=$(cd "$OUT" && pwd)
PROOF_WORK=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_PREFIX}install-screen.XXXXXX") || exit 1
WORK=$PROOF_WORK
echo "install proof: prefix $PROOF_PREFIX, evidence in $OUT"

# The published release the guest installs, INSTALL_VERSION, is the one the bare
# install line takes, read by the installer's own resolve_version before
# anything starts; its cyfr is what the guest installs before this tree's takes
# its place. While there is none (PUBLISHED empty) it is this tree's version.
sed '$d' "$ROOT/scripts/install.sh" >"$WORK/install-functions.sh" || exit 1
mkdir "$WORK/listing" || exit 1
PUBLISHED=$(published_release "$WORK/install-functions.sh" "$WORK/listing") ||
  { echo "install proof: the release the install line takes could not be read from GitHub's listing" >&2; exit 69; }
if [ -n "$PUBLISHED" ]; then
  INSTALL_VERSION=$PUBLISHED
  echo "install proof: the install line takes release $INSTALL_VERSION"
else
  INSTALL_VERSION=$("$ROOT/scripts/release/version.sh") || exit 1
  echo "install proof: not shown: the install script, since no release is published yet for it to install" | tee -a "$OUT/results.txt"
fi

# transcript_has NAME REGEX: whether a line of the step NAME's transcript
# matches; says NAME LINE: whether it has LINE, whole.
transcript_has() { grep -qE -- "$2" "$GUEST_DIR/transcript-$1.txt"; }
says() { grep -qxF -- "$2" "$GUEST_DIR/transcript-$1.txt"; }
# lacks NAME WORDS...: whether the step NAME's transcript has none of WORDS, each
# of which this tree's cyfr can say (printed.sh, says_none).
lacks() {
  local name=$1
  shift
  says_none "$CANDIDATE_BIN" "$GUEST_DIR/transcript-$name.txt" "$@"
}
# Every question of cyfr's that takes yes or no, and the first start's.
asks_nothing() { lacks "$1" '(yes/no)' 'How do you want to open CYFR in a browser'; }
gives_no_link() { lacks "$1" '/setup#'; }

# The one line cyfr says just before sudo's own prompt.
PASSWORD_SENTENCE='Ubuntu will now ask for your password: the one you log in to this machine with.'
# The line it says after it, right before sudo's own prompt (rootStep).
STOP_SENTENCE='Ctrl-C at its prompt stops here, and nothing is changed.'

# says_stop_before_sudo NAME: in the step NAME's transcript, the line before
# each of sudo's prompts that follows the password sentence is STOP_SENTENCE,
# and the password sentence comes right before it.
says_stop_before_sudo() {
  local said
  said=$(grep -A2 -xF -- "$PASSWORD_SENTENCE" "$GUEST_DIR/transcript-$1.txt" | sed -n '2,3p')
  [ "$(sed -n 1p <<<"$said")" = "$STOP_SENTENCE" ] && sed -n 2p <<<"$said" | grep -qE -- "$SUDO_PROMPT"
}

# says_both_needed NAME: the step NAME's transcript says CYFR needs Docker,
# then that this machine has not loaded the AppArmor profile, then that it
# installs both with the commands it shows, Docker's first and the
# profile's last, each said once.
says_both_needed() {
  local said
  said=$(grep -A2 -xF "CYFR needs Docker on this machine." "$GUEST_DIR/transcript-$1.txt" | sed -n '2,3p')
  sed -n 1p <<<"$said" | grep -qxE "The part of CYFR that runs reagents and programs needs the AppArmor profile cyfr-locus-[0-9a-f]{12}, which is not loaded on this machine\." &&
    [ "$(sed -n 2p <<<"$said")" = "These commands install what is missing, as root. The last two read the profile from the cyfr command:" ] &&
    grep -qx "  apt-get update" "$GUEST_DIR/transcript-$1.txt" &&
    grep -qxE "  apparmor_parser -r -W /etc/apparmor.d/cyfr-locus-[0-9a-f]{12}" "$GUEST_DIR/transcript-$1.txt" &&
    [ "$(grep -c "which is not loaded on this machine" "$GUEST_DIR/transcript-$1.txt")" = 1 ]
}

# The install script, in tty1's terminal, ending on its line that names cyfr up.
installs_the_program() {
  step "the install script, typed into tty1's terminal, ending on its line naming cyfr up"
  guest_copy_in "$ROOT/scripts/install.sh" install.sh || fail "the install script was not copied into the guest"
  # With CYFR_FOLDER a name that is not a full path the installed release
  # cannot answer whether that folder holds a CYFR, so the script goes on into
  # no first run of its own, and this tree's cyfr meets the machine without
  # Docker below.
  pane_step script "cat install.sh | CYFR_FOLDER=cyfr-proof sh" 900 "$SUDO_PROMPT" @password '^Add cyfr to your PATH\? \[Y/n\]' y
  check "the install script exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it says it installs release $INSTALL_VERSION" transcript_has script "^Installing cyfr v${INSTALL_VERSION//./\\.}, the newest "
  check "sudo's own prompt asked once, for cosign (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 1
  check "the release's signature is verified" transcript_has script 'Signature verified'
  check "the archive's checksum is verified" says script 'Checksum verified.'
  check "it asks once whether to add cyfr to the PATH (asked ${PANE_ANSWERED[1]})" test "${PANE_ANSWERED[1]}" = 1
  check "it says where it added the line" says script 'Added to ~/.bashrc, for every new terminal.'
  check "a new terminal finds cyfr by its name" guest_ssh 'test "$(env PATH=/usr/bin:/bin bash -ic "command -v cyfr" 2>/dev/null)" = ~/.local/bin/cyfr'
  check "nothing is put where everybody would find it" guest_ssh '! ls -d /usr/local/bin/cyfr 2>/dev/null'
  check "it ends on the line to paste" says script '  export PATH="$HOME/.local/bin:$PATH" && cyfr up'
  check "no Docker installed, no docker group joined, no folder made" guest_ssh '! dpkg -s docker.io >/dev/null 2>&1 && ! id -nG proof | grep -qw docker && ! test -e ~/cyfr && ! test -e ~/cyfr-proof'
  pane_step_end script
  guest_copy_in "$CANDIDATE_BIN" .local/bin/cyfr || fail "the candidate was not copied into the guest"
  candidate_release_load
}

# While no release is published: this tree's cyfr where the install script puts
# a release's.
puts_the_program() {
  step "this tree's cyfr where the install script puts one, since no release is published yet"
  guest_ssh 'mkdir -p ~/.local/bin && install -m 0755 /dev/null ~/.local/bin/cyfr' &&
    guest_copy_in "$CANDIDATE_BIN" .local/bin/cyfr || fail "the candidate was not put into the guest ($GUEST_DIR/root.txt)"
  candidate_release_load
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
  check "it asks no question" asks_nothing refused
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
  # cyfr is in the visitor's own home, which no administrator reaches by its name.
  check "it says the account is not in the sudo or admin group, and that the administrator it asks for needs a cyfr of their own" says visitor \
    'Your account, visitor, is not in the sudo or admin group, so cyfr cannot run commands as root. Ask an administrator of this machine to install the cyfr command for their own account, then run this:'
  check "it gives Docker's commands as one sudo line joining visitor to the docker group, then the profile's own load" sh -c 'grep -qx "  sudo sh -c '\''apt-get update &&" "$1" && grep -qx "    usermod -aG docker visitor'\'' &&" "$1" && grep -qE "^  cyfr apparmor-profile \| sudo sh -c '\''cat > /etc/apparmor.d/cyfr-locus-[0-9a-f]{12} && apparmor_parser -r -W /etc/apparmor.d/cyfr-locus-[0-9a-f]{12}'\''$" "$1"' sh "$GUEST_DIR/transcript-visitor.txt"
  check "it says nothing was changed, and when to run cyfr up again" grep -qxF 'Error: Nothing was changed. Run `cyfr up` again afterwards' "$GUEST_DIR/transcript-visitor.txt"
  check "it asks nothing" asks_nothing visitor
  check "sudo never asks" sh -c '! grep -qE -- "$2" "$1"' sh "$GUEST_DIR/transcript-visitor.txt" "$SUDO_PROMPT"
  check "nothing was installed, no group joined, and no folder made" guest_root '! dpkg -s docker.io >/dev/null 2>&1 && ! id -nG visitor | grep -qw docker && ! test -e /home/visitor/try'
  guest_root 'userdel -r visitor 2>/dev/null; rm -f /tmp/cyfr-visitor; ! id visitor' || fail "the second account was not removed ($GUEST_DIR/root.txt)"
}

# cyfr up on the machine without Docker. The images the scaffold names are on
# no registry, so it ends before anything starts, by warmPull's refusal
# (apps/codex/cmd/lifecycle.go). Its one question is how a browser on
# another device opens this CYFR (waysAsked, apps/codex/cmd/access_ask.go). Every
# answer turns the private link on, so it is given none, and nothing here asks
# for a relay.
first_run() {
  step "cyfr up's first run on a machine without Docker: it installs Docker at sudo's prompt, and its start is refused for images no registry holds"
  pane_step init 'cyfr up' 1500 "$SUDO_PROMPT" @password '^Choose \[1\]:' @end
  check "the first run exits 1, its start refused (it exited $PANE_STATUS)" test "$PANE_STATUS" = 1
  check "it asks its one question once (asked ${PANE_ANSWERED[1]})" test "${PANE_ANSWERED[1]}" = 1
  check "it says CYFR needs Docker and the AppArmor profile, and installs what it lacks" says_both_needed init
  check "sudo asks one password, for Docker and the AppArmor profile together (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 1
  check "cyfr says whose password, then that Ctrl-C stops, on the lines before sudo's first prompt" says_stop_before_sudo init
  check "its start is refused for an image that could not be pulled, saying what to do" transcript_has init \
    '^Error: CYFR did not start: the image ghcr\.io/cyfrworks/cyfr(-locus)?:.* could not be pulled \(.*\), and this computer does not have it\. The registry answered, so this is not the network. Check the image that docker-compose\.yml names, then run cyfr up again$'
  check "no setup link is made for a CYFR that did not start" gives_no_link init
  check "the profile it names in .env is loaded" profile_loaded
  check "Docker runs, and the account is in its group" guest_ssh 'systemctl is-active --quiet docker && id -nG proof | tr " " "\n" | grep -qx docker'
  check ".env is the person's alone, reached from this computer only, and names this CYFR" guest_ssh \
    '[ "$(stat -c "%U %a" ~/cyfr/.env)" = "proof 600" ] && grep -qx CYFR_BROWSER=none ~/cyfr/.env && grep -qxE "CYFR_INSTANCE_ID=[a-z2-7]{16}" ~/cyfr/.env'
  check "nothing started: no container runs, and no folder of a home is made" guest_root '[ -z "$(docker ps -aq)" ] && ! test -e /home/proof/cyfr/data'
  pane_step_end init
}

# cyfr up once more, in the terminal that started before the docker group. The
# lines are runUp's (apps/codex/cmd/lifecycle.go), said to whoever sits at
# this machine: its private address, and the setup link there. CYFR never
# started, so it asks again how a browser opens it.
SETUP_TOKEN=""
starts() {
  step "cyfr up in the terminal that started before the group: CYFR starts, gives its setup link once, and is reached from this computer alone, as its question is given no answer"
  LINK_SHOWN=1
  pane_step up 'cyfr up' 900 '^Choose \[1\]:' @end
  check "cyfr up exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it asks its one question once (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 1
  check "it says CYFR is running, and where" sh -c 'grep -qxF "CYFR is running." "$1" && grep -qxF "  Open on this computer: $2/" "$1"' sh "$GUEST_DIR/transcript-up.txt" "$HOME_AT"
  SETUP_TOKEN=$(printf '%s\n' "$PANE_SCREEN" | setup_token "$HOME_AT") || SETUP_TOKEN=""
  check "it gives one setup link, at $HOME_AT" test -n "$SETUP_TOKEN"
  check "and nothing that opens there comes before that link" link_first "$HOME_AT" <<<"$PANE_SCREEN"
  check "once it starts it speaks of no app and of no link but that one" says_none "$CANDIDATE_BIN" <(sed '1,/^Choose /d' "$GUEST_DIR/transcript-up.txt") 'CYFR app' 'cyfr://'
  pane_step_end up || fail "the terminal was not cleared"
  LINK_SHOWN=""
  [ -n "$SETUP_TOKEN" ] || fail "cyfr up gave no setup link, so nobody can set this CYFR up ($GUEST_DIR/transcript-up.txt)"
  HOME_CONTAINER=$(home_container) || fail "the guest's .env gives its stack no name"
  check "what runs is cyfrd, its teller and Locus ($GUEST_DIR/runs.txt)" home_runs
  check "cyfrd's container runs this tree's image" test "$(guest_root_out "docker inspect -f '{{.Image}}' $HOME_CONTAINER")" = "$CYFRD_DIGEST"
  check "CYFR serves its screen at $HOME_AT" home_answers
  check "it is published on this machine's loopback alone" test "$(guest_root_out "docker port $HOME_CONTAINER")" = "4000/tcp -> 127.0.0.1:4000"
  check "the setup link's token is in no process's arguments and in no file of CYFR's folder ($GUEST_DIR/token-found.txt)" token_in_no_file token-found.txt <<<"$SETUP_TOKEN"
  # The same look finds a key of the same form that .env does hold.
  check "that look finds what a file there holds" finds_a_held_key
  check "the keys to the home's data are in its teller's folder, and in no other file of CYFR's folder ($GUEST_DIR/keys-found.txt)" keys_with_the_teller_alone keys-found.txt
  check "the home's folder, its teller's and its description are their users' own" test \
    "$(guest_root_out 'cd /home/proof/cyfr/data && stat -c "%a %u:%g %n" home teller home/home.json')" = "700 10001:10001 home
700 10002:10001 teller
400 10001:10001 home/home.json"
}

finds_a_held_key() {
  ! guest_ssh "sed -n 's/^CYFR_LOCUS_RUNTIME_ROOT=//p' ~/cyfr/.env" | token_in_no_file held-key-found.txt &&
    grep -qx /home/proof/cyfr/.env "$GUEST_DIR/held-key-found.txt"
}

# In the terminal cyfr up ran in, older than the account's docker group, each
# command a person runs next reaches Docker as cyfr up does.
again_in_that_terminal() {
  local name
  step "cyfr down, cyfr up, cyfr backup and cyfr access status, in the terminal that started before the group"
  check "that terminal's shell lacks the docker group the account has" guest_ssh \
    'pid=$(tmux display-message -p -t proof "#{pane_pid}") && gid=$(getent group docker | cut -d: -f3) &&
      id -nG proof | tr " " "\n" | grep -qx docker && ! sed -n "s/^Groups:[[:space:]]*//p" /proc/$pid/status | tr " " "\n" | grep -qx "$gid"'
  pane_step down 'cyfr down' 300
  check "cyfr down exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it says it stopped CYFR" says down "CYFR is stopped."
  check "it stopped the stack: no container runs" guest_root '[ -z "$(docker ps -q)" ]'
  pane_step_end down
  pane_step up-again 'cyfr up' 900
  check "cyfr up again exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it says CYFR is running" says up-again "CYFR is running."
  check "it asks nothing" asks_nothing up-again
  check "it gives no setup link: one is told once" gives_no_link up-again
  check "CYFR serves its screen again" home_answers
  pane_step_end up-again
  pane_step backup 'cyfr backup' 600
  check "cyfr backup exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it says CYFR runs again" says backup "CYFR runs again."
  check "the snapshot is whole, the person's alone, with the home's database and its keys" guest_ssh \
    'cd ~/cyfr/backups/* && [ -s snapshot.json ] && [ -s home/home.db ] && [ -s teller/keyring.json ] && [ -z "$(find . \( ! -user proof -o -perm /077 \) ! -type l)" ]'
  check "CYFR serves its screen after its snapshot" home_answers
  pane_step_end backup
  pane_step access-status 'cyfr access status' 120
  check "cyfr access status exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it says CYFR's address on this computer" says access-status "  Address on this computer: $HOME_AT"
  check "it lists cyfrd's container running" says access-status "  cyfrd ($HOME_CONTAINER): running"
  pane_step_end access-status
  for name in down up-again backup access-status; do
    check "none of them says that Docker does not answer the account, or to log in again ($name)" \
      lacks "$name" 'Docker does not answer this account' "Docker's daemon refused this account" 'no permission to use the Docker daemon' 'log out and in again'
  done
}

# The CYFR's first person, by the setup link. What the home answered is in
# person.json, which has no key, cookie or token in it.
first_person() {
  local home stand_in said
  step "the first person: an account at the account service opens the setup link"
  account_service up
  check "a call with no session is answered 401, asked from the guest" test \
    "$(guest_ssh "curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H 'Origin: $HOME_AT' -H 'Content-Type: application/json' -H 'Idempotency-Key: proof-0001' -d '{}' $HOME_AT/api/v2/call/athanor.get")" = 401
  guest_forward 4000
  home=$FORWARDED
  guest_forward "$STANDIN_PLAIN_PORT"
  stand_in=$FORWARDED
  said=$(printf '{"accounts":"%s","name":"alice","directory":"%s","stand_in":"http://127.0.0.1:%s","origin":"%s","at":"http://127.0.0.1:%s","token":"%s"}\n' \
    "$WORK/accounts.json" "$ACCOUNT_SERVICE" "$stand_in" "$HOME_AT" "$home" "$SETUP_TOKEN" |
    node "$HERE/person.mjs" 2>"$GUEST_DIR/person.err") || said="{}"
  printf '%s\n' "$said" >"$GUEST_DIR/person.json"
  person_is() { [ "$(json_at "$said" "$1")" = "$2" ]; }
  check "before the link is used, the account alone is let in nowhere" person_is before '"503 not_set_up"'
  check "the setup link and the account's signature open a session, by the cookie cyfr_session" person_is cookie '"cyfr_session"'
  check "the home answers that session as an administrator's" person_is administrator true
  check "the link opens nothing for anybody a second time" person_is spent '"403 setup_closed"'
  check "the account signs in again by itself, and is the same person" person_is same true
  check "a call whose cookie is empty is answered 401" person_is without '"401 not_signed_in"'
  check "and so is one with a cookie the home never set" person_is forged '"401 not_signed_in"'
  [ "$said" != "{}" ] || fail "the first person was not set up: $(cat "$GUEST_DIR/person.err")"
  account_seen person
  check "the home read the account at its account service, from its own container" \
    sh -c 'grep -E "\"GET /directory/v1/per_[0-9a-f]+\?after=-1 " "$1" | grep -qvE "^standin: 127\."' sh "$GUEST_DIR/standin-person.txt"
}

# The guest reboots (lib.sh, guest_reboot). Docker starts at boot and brings
# back what `restart` in the compose file has it bring back; nothing here runs
# `cyfr up`. A boot ends the SSH connection and tty1's session, so the person's
# port is forwarded again and the account signs in on tty1 again for the steps
# after this one.
reboots() {
  local boot now _look answers=""
  step "a reboot: CYFR comes back by itself, and its first person is who they were"
  first_person_again before-the-reboot || fail "the first person did not sign in before the reboot ($GUEST_DIR/person.err)"
  boot=$(guest_ssh 'cat /proc/sys/kernel/random/boot_id') || fail "the guest's boot id was not read"
  guest_reboot
  now=$(guest_ssh 'cat /proc/sys/kernel/random/boot_id') || now=""
  check "the guest is on another boot ($boot, then ${now:-none})" test -n "$now" -a "$now" != "$boot"
  check "the profile .env names is loaded again" profile_loaded
  check "cyfrd, its teller and Locus run again, with nobody running cyfr up ($GUEST_DIR/runs-after-the-reboot.txt)" home_runs runs-after-the-reboot.txt
  for _look in $(seq 1 30); do
    home_answers && answers=1 && break
    sleep 2
  done
  check "CYFR serves its screen again" test -n "$answers"
  guest_root_out 'docker ps -a; journalctl -b -u docker --no-pager -o short-iso' >"$GUEST_DIR/docker-after-the-reboot.txt"
  [ -n "$answers" ] || fail "CYFR did not come back by itself after the reboot ($GUEST_DIR/docker-after-the-reboot.txt)"
  account_service rebooted
  check "the first person signs in again" first_person_again after-the-reboot
  check "they are the same person, at the same athanor, and still administer the home ($GUEST_DIR/person-after-the-reboot.json)" \
    cmp -s "$GUEST_DIR/person-before-the-reboot.json" "$GUEST_DIR/person-after-the-reboot.json"
  # The boot is over, and with it tty1's login prompt is up, before anything is
  # typed at it. Its exit status says how the boot went, which is not asked.
  guest_ssh 'systemctl is-system-running --wait' >"$GUEST_DIR/boot.txt" 2>&1
  tty1_login
}

# first_person_again WHEN: whether the first person's account signs in, by
# itself, and the home says who it is, in GUEST_DIR/person-WHEN.json.
first_person_again() {
  guest_forward 4000
  printf '{"accounts":"%s","name":"alice","origin":"%s","at":"http://127.0.0.1:%s"}\n' "$WORK/accounts.json" "$HOME_AT" "$FORWARDED" |
    node "$HERE/person.mjs" again >"$GUEST_DIR/person-$1.json" 2>"$GUEST_DIR/person.err"
}

# cyfr down, then the uninstall, in tty1's terminal: what is removed, what is
# left and what is said of it (apps/codex/cmd/uninstall.go).
goes() {
  local own=""
  step "cyfr down: nothing of CYFR runs"
  pane_step last-down 'cyfr down' 300
  check "cyfr down exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "no container runs" guest_root '[ -z "$(docker ps -q)" ]'
  check "CYFR does not answer" guest_ssh "! curl -s -o /dev/null --max-time 2 $HOME_AT/"
  pane_step_end last-down

  step "cyfr uninstall --yes takes CYFR and its program off the machine, and leaves the folder and the volumes as they are"
  left_as_it_is >"$GUEST_DIR/left-before.txt" || fail "what the uninstall leaves could not be read ($GUEST_DIR/root.txt)"
  guest_root_out 'project=$(sed -n "s/^COMPOSE_PROJECT_NAME=//p" /home/proof/cyfr/.env 2>/dev/null || true); docker volume ls -q --filter "label=com.docker.compose.project=${project:-cyfr}" | sort' >"$GUEST_DIR/stack-volumes.txt" ||
    fail "the stack's volumes could not be listed ($GUEST_DIR/root.txt)"
  pane_step uninstall 'cyfr uninstall --yes' 600 "$SUDO_PROMPT" @password
  check "cyfr uninstall exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  # The boot is new, so sudo has no login that it would go by.
  check "it needs no root: sudo asks nothing (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 0
  check "it names no CYFR app, since this machine has none" lacks uninstall 'the CYFR app'
  guest_ssh 'test -e ~/.cyfr' && own=/home/proof/.cyfr
  check "it prints the removal of CYFR's folder, of the stack's volumes and of the AppArmor profile .env names, and of nothing else" \
    printed_removals "$GUEST_DIR/transcript-uninstall.txt" "$(guest_ssh "sed -n 's/^CYFR_LOCUS_APPARMOR=//p' ~/cyfr/.env")" /home/proof/cyfr "$own"
  check "the volumes it names are the stack's, each of them" test \
    "$(sed -n 's/^    docker volume rm //p' "$GUEST_DIR/transcript-uninstall.txt" | tr -d "'" | tr ' ' '\n' | sort)" = "$(cat "$GUEST_DIR/stack-volumes.txt")"
  pane_step_end uninstall
  left_as_it_is >"$GUEST_DIR/left-after.txt" || fail "what the uninstall left could not be read ($GUEST_DIR/root.txt)"
  check "the folder and the volumes are as cyfr down left them" cmp -s "$GUEST_DIR/left-before.txt" "$GUEST_DIR/left-after.txt"
  check "no container and no network of CYFR is left" guest_root '[ -z "$(docker ps -aq)$(docker network ls -q --filter type=custom)" ]'
  guest_root_out 'docker image ls --digests' >"$GUEST_DIR/images-after.txt"
  check "no image of CYFR is left ($GUEST_DIR/images-after.txt)" sh -c '[ -s "$1" ] && ! grep -q cyfr "$1"' sh "$GUEST_DIR/images-after.txt"
  check "the program is gone" guest_ssh '! ls -d ~/.local/bin/cyfr 2>/dev/null'
  # cosign is the install script's.
  check "Docker and the packages stay" guest_root "docker info >/dev/null && for package in docker.io ${PUBLISHED:+cosign}; do
    [ \"\$(dpkg-query -W -f '\${db:Status-Status}' \$package)\" = installed ] || exit 1; done"
}

server_install() {
  guest_boot clean 8192 40G
  tty1_login
  printf '%s (%s)\n' "$STAND_IN" "$OUT/candidate.txt" | tee -a "$GUEST_DIR/results.txt"
  cyfr_run_guard
  account_standin
  if [ -n "$PUBLISHED" ]; then installs_the_program; else puts_the_program; fi
  # As the install script says it: the terminal is older than the folder.
  pane_step by-name 'export PATH="$HOME/.local/bin:$PATH" && command -v cyfr' 60
  check "cyfr is found by its name then" transcript_has by-name '^/home/proof/\.local/bin/cyfr$'
  pane_step_end by-name
  requirements_refused
  first_run
  step "this tree's images in the guest, and its account service in .env"
  candidate_images_load
  home_settings
  starts
  again_in_that_terminal
  first_person
  reboots
  goes
  cyfr_run_guarded end final
  guest_journal
  proof_guest_stop "$GUEST" "$GUEST_DIR"
  check "nothing the run keeps has the setup link's token" sh -c '! grep -rqF -f - "$1"' sh "$OUT" <<<"$SETUP_TOKEN"
  part_verdict clean
}

status=0
proof_image_use
proof_kvm_preflight
proof_base_verify
proof_seed
candidate_images_use
candidate_build
server_install || status=$?
echo
echo "install proof: $(tr '\n' ';' <"$OUT/results.txt" 2>/dev/null) evidence in $OUT, $SECONDS s"
exit "$status"
