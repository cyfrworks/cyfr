# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The V2 side of the install proof, sourced by run.sh under
# RELEASE_BOOT_STACK=v2 once everything of its own is defined: a CYFR of V2,
# `cyfrd` and `cyfr-teller`, set up from the command line on a server without
# a desktop, in the clean guest run.sh's header describes, and its first person
# signed in for real. No CYFR app, screen or browser is in it.
#
#   docker build --tag IMAGE --file Dockerfile.cyfrd .
#   RELEASE_BOOT_STACK=v2 RELEASE_BOOT_IMAGE=IMAGE \
#     tests/install-screen-proof/run.sh [--out DIR]
#
#   installs   the install script, as `curl ... | sh` pipes it, puts the
#              published release's cyfr down, verified, and links it onto PATH;
#              this tree's cyfr of V2 then takes its place (candidate.txt).
#   refuses    `cyfr up` with a wrong password at sudo's prompt, and by an
#              account outside the sudo group: nothing is installed or made.
#   first run  `cyfr up` installs Docker and loads the AppArmor profile at one
#              prompt of sudo's, asks nothing, lays CYFR's folder down and
#              ends before anything starts, since no registry has this tree's
#              images.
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
#              again by itself (person-v2.mjs).
#   reboots    the guest reboots: the AppArmor profile .env names is loaded
#              again, CYFR runs and answers with nobody running `cyfr up`, and
#              the first person signs in as the same person, at the same
#              athanor.
#   goes       `cyfr down` stops it all; `cyfr uninstall` takes the images, the
#              networks, the program and its link, leaves CYFR's folder and its
#              volumes byte for byte, and names the command for each.
#
# The candidate is a stand-in for a signed one, as in the V1 walk: its cyfr
# reads its release, unsigned, from a folder on the guest, and its images are
# loaded and not pulled. The guest's own part of the network is the V1 walk's:
# no packet reaches cyfr.run, the account directory is the stand-in at
# https://dir.test in the guest, and the link is off. The person's browser is
# this machine's Node, which finds the guest's loopback by a port the run's SSH
# connection forwards.
#
# The setup link's token is in this shell's memory and on its standard inputs
# alone: a transcript has it taken out (lib-v2.sh, pane_save), no picture is
# taken while it is on the display, and the run ends by looking for it in its
# own evidence.
#
# It needs what run.sh needs without npm, node, and the image store that names
# a local image by its digest (scripts/ci/containerd-image-store.sh --check).
# The proof image, the base image and the Locus image are made before the run
# as for V1's. Without RELEASE_BOOT_IMAGE, a tool or that image store it exits
# 69. It takes one quarter.

CYFRD_IMAGE=${RELEASE_BOOT_IMAGE:-}
if [ -z "$CYFRD_IMAGE" ] || ! docker image inspect "$CYFRD_IMAGE" >/dev/null 2>&1; then
  echo "install proof: RELEASE_BOOT_IMAGE names no image here ('$CYFRD_IMAGE'); build this tree's first, outside the queue: docker build --tag IMAGE --file Dockerfile.cyfrd ." >&2
  exit 69
fi
command -v node >/dev/null 2>&1 || { echo "install proof: node is required" >&2; exit 69; }
"$ROOT/scripts/ci/containerd-image-store.sh" --check >/dev/null || {
  echo "install proof: the Docker daemon is not on the containerd image store (scripts/ci/containerd-image-store.sh)" >&2
  exit 69
}
# The name of the containers tests/lib/candidate-release.sh starts.
# shellcheck disable=SC2034
RUN="${PROOF_PREFIX}install"
# A server's guest: nothing here asks for a chip.
GUEST_TPM=none
# shellcheck source=lib-v2.sh
. "$HERE/lib-v2.sh" || exit 69

# says NAME LINE: whether the step NAME's transcript has LINE, whole.
says() { grep -qxF -- "$2" "$GUEST_DIR/transcript-$1.txt"; }
asks_nothing() { ! grep -qE '\(yes/no\)|^Choose ' "$GUEST_DIR/transcript-$1.txt"; }
gives_no_link() { ! grep -qF '/setup#' "$GUEST_DIR/transcript-$1.txt"; }

# The install script, in tty1's terminal, ending on its line that names cyfr up.
installs_the_program() {
  step "the install script, typed into tty1's terminal, ending on its line naming cyfr up"
  guest_copy_in "$ROOT/scripts/install.sh" install.sh || fail "the install script was not copied into the guest"
  # As in the V1 walk, a CYFR_FOLDER that is no full path keeps the published
  # release from a first run of its own.
  pane_step script "cat install.sh | CYFR_FOLDER=cyfr-proof sh" 900 "$SUDO_PROMPT" @password
  check "the install script exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it says it installs release $INSTALL_VERSION" transcript_has script "^Installing cyfr v${INSTALL_VERSION//./\\.}, the newest "
  check "sudo's own prompt asked once, for cosign and the link (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 1
  check "the release's signature is verified" transcript_has script 'Signature verified'
  check "it linked cyfr onto PATH" transcript_has script '^Linked /usr/local/bin/cyfr to /home/proof/\.local/bin/cyfr, so cyfr is on your PATH\.'
  check "it names cyfr up" says script "Next: at a terminal, run cyfr up to set CYFR up and start it."
  check "no Docker installed, no docker group joined, no folder made" guest_ssh '! dpkg -s docker.io >/dev/null 2>&1 && ! id -nG proof | grep -qw docker && ! test -e ~/cyfr && ! test -e ~/cyfr-proof'
  pane_step_end script
  guest_copy_in "$CANDIDATE_BIN" .local/bin/cyfr || fail "the candidate was not copied into the guest"
  candidate_release_load
}

# cyfr up on the machine without Docker. The images the scaffold names are on
# no registry, so it ends before anything starts, by warmPull's refusal
# (apps/codex/cmd/lifecycle.go).
first_run() {
  step "cyfr up's first run on a machine without Docker: it installs Docker at sudo's prompt, and its start is refused for images no registry holds"
  pane_step init 'cyfr up' 1500 "$SUDO_PROMPT" @password
  check "the first run exits 1, its start refused (it exited $PANE_STATUS)" test "$PANE_STATUS" = 1
  check "it asks no question" asks_nothing init
  check "it says CYFR needs Docker and the AppArmor profile, and installs what it lacks" says_both_needed init
  check "sudo asks one password, for Docker and the AppArmor profile together (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 1
  check "cyfr says whose password, then that Ctrl-C stops, on the lines before sudo's first prompt" says_stop_before_sudo init
  check "its start is refused for an image that could not be pulled, saying what to do" transcript_has init \
    '^Error: CYFR did not start: the image ghcr\.io/cyfrworks/cyfr(-locus)?:.* could not be pulled \(.*\), and this computer does not have it\. The registry answered, so this is not the network: check the image docker-compose\.yml names, then run cyfr up again$'
  check "no setup link is made for a CYFR that did not start" gives_no_link init
  check "the profile it names in .env is loaded" profile_loaded
  check "Docker runs, and the account is in its group" guest_ssh 'systemctl is-active --quiet docker && id -nG proof | tr " " "\n" | grep -qx docker'
  check ".env is the person's alone, reached from this computer only, and names this CYFR" guest_ssh \
    '[ "$(stat -c "%U %a" ~/cyfr/.env)" = "proof 600" ] && grep -qx CYFR_BROWSER=none ~/cyfr/.env && grep -qxE "CYFR_INSTANCE_ID=[a-z2-7]{16}" ~/cyfr/.env'
  check "nothing of V1 is laid down, and no key to its data is in .env" guest_ssh '! test -e ~/cyfr/aqua && ! grep -qE "^CYFR_(CRYPTO_KEYRING|SECRET_KEY_BASE|SETUP_TOKEN)=" ~/cyfr/.env'
  check "nothing started: no container runs, and no folder of a home is made" guest_root '[ -z "$(docker ps -aq)" ] && ! test -e /home/proof/cyfr/data'
  pane_step_end init
}

# cyfr up once more, in the terminal that started before the docker group. The
# lines are upWith's (apps/codex/cmd/lifecycle.go), said to whoever sits at
# this machine: its private address, and the setup link there.
SETUP_TOKEN=""
starts() {
  step "cyfr up in the terminal that started before the group: CYFR starts, gives its setup link once, and its question's first answer adds no other way in"
  LINK_SHOWN=1
  pane_step up 'cyfr up' 900 '^Choose \[1\]:' 1
  check "cyfr up exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "it asks its one question once (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 1
  check "it says CYFR is running, and where" sh -c 'grep -qxF "CYFR is running." "$1" && grep -qxF "  Prism on this computer: $2/" "$1"' sh "$GUEST_DIR/transcript-up.txt" "$HOME_AT"
  SETUP_TOKEN=$(printf '%s\n' "$PANE_SCREEN" | setup_token "$HOME_AT") || SETUP_TOKEN=""
  check "it gives one setup link, at $HOME_AT" test -n "$SETUP_TOKEN"
  check "its first answer ends on the CYFR app" says up "Your journey awaits in the CYFR app."
  pane_step_end up || fail "the terminal was not cleared"
  LINK_SHOWN=""
  [ -n "$SETUP_TOKEN" ] || fail "cyfr up gave no setup link, so nobody can set this CYFR up ($GUEST_DIR/transcript-up.txt)"
  check "what runs is cyfrd, its teller and Locus ($GUEST_DIR/runs.txt)" home_runs
  check "cyfrd's container runs this tree's image" test "$(guest_root_out "docker inspect -f '{{.Image}}' $HOME_CONTAINER")" = "$CYFRD_DIGEST"
  check "CYFR serves its screen at $HOME_AT" home_answers
  check "it is published on this machine's loopback alone" test "$(guest_root_out "docker port $HOME_CONTAINER")" = "4000/tcp -> 127.0.0.1:4000"
  check "the setup link's token is in no process's arguments and in no file of CYFR's folder ($GUEST_DIR/token-found.txt)" token_in_no_file token-found.txt <<<"$SETUP_TOKEN"
  # The same look finds a key of the same form that .env does hold.
  check "that look finds what a file there holds" finds_a_held_key
  check "the home's folder, its teller's and its description are their users' own" test \
    "$(guest_root_out 'cd /home/proof/cyfr/data && stat -c "%a %u:%g %n" home teller home/home.json')" = "700 10001:10001 home
700 10002:10001 teller
400 10001:10001 home/home.json"
}

finds_a_held_key() {
  ! guest_ssh "sed -n 's/^CYFR_LOCUS_BUILDS_KEY=//p' ~/cyfr/.env" | token_in_no_file held-key-found.txt &&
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
  check "it says it stopped CYFR" says down "CYFR server stopped."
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
  check "it says the stack runs again" says backup "The stack runs again."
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
    check "none of them says the account may not use Docker or to log in again ($name)" \
      sh -c '! grep -qE "may not use the Docker daemon|log out and in again" "$1"' sh "$GUEST_DIR/transcript-$name.txt"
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
    node "$HERE/person-v2.mjs" 2>"$GUEST_DIR/person.err") || said="{}"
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

# The guest reboots (run.sh, guest_reboot). Docker starts at boot and brings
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
    node "$HERE/person-v2.mjs" again >"$GUEST_DIR/person-$1.json" 2>"$GUEST_DIR/person.err"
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
  guest_root_out 'docker volume ls -q --filter label=com.docker.compose.project=cyfr | sort' >"$GUEST_DIR/stack-volumes.txt" ||
    fail "the stack's volumes could not be listed ($GUEST_DIR/root.txt)"
  pane_step uninstall 'cyfr uninstall --yes' 600 "$SUDO_PROMPT" @password
  check "cyfr uninstall exits 0 (it exited $PANE_STATUS)" test "$PANE_STATUS" = 0
  check "sudo asks once, for the program's link (asked ${PANE_ANSWERED[0]})" test "${PANE_ANSWERED[0]}" = 1
  check "it names no CYFR app and no screen, since this machine has neither" sh -c '! grep -qE "the CYFR app|screen service" "$1"' sh "$GUEST_DIR/transcript-uninstall.txt"
  guest_ssh 'test -e ~/.cyfr' && own=/home/proof/.cyfr
  check "it prints the removal of CYFR's folder, of the stack's volumes and of the AppArmor profile .env names, and of nothing else" \
    printed_removals "$GUEST_DIR/transcript-uninstall.txt" "$(guest_ssh "sed -n 's/^CYFR_LOCUS_APPARMOR=//p' ~/cyfr/.env")" /home/proof/cyfr "$own" ""
  check "the volumes it names are the stack's, each of them" test \
    "$(sed -n 's/^    docker volume rm //p' "$GUEST_DIR/transcript-uninstall.txt" | tr -d "'" | tr ' ' '\n' | sort)" = "$(cat "$GUEST_DIR/stack-volumes.txt")"
  pane_step_end uninstall
  left_as_it_is >"$GUEST_DIR/left-after.txt" || fail "what the uninstall left could not be read ($GUEST_DIR/root.txt)"
  check "the folder and the volumes are as cyfr down left them" cmp -s "$GUEST_DIR/left-before.txt" "$GUEST_DIR/left-after.txt"
  check "no container and no network of CYFR is left" guest_root '[ -z "$(docker ps -aq)$(docker network ls -q --filter type=custom)" ]'
  guest_root_out 'docker image ls --digests' >"$GUEST_DIR/images-after.txt"
  check "no image of CYFR is left ($GUEST_DIR/images-after.txt)" sh -c '[ -s "$1" ] && ! grep -q cyfr "$1"' sh "$GUEST_DIR/images-after.txt"
  check "the program and its link onto PATH are gone" guest_ssh '! ls -d ~/.local/bin/cyfr /usr/local/bin/cyfr 2>/dev/null'
  check "Docker and the packages stay" guest_root 'docker info >/dev/null && dpkg-query -W -f "\${db:Status-Status}" docker.io cosign | grep -qx installedinstalled'
}

server_install() {
  guest_boot clean 8192 40G
  tty1_login
  printf '%s (%s)\n' "$STAND_IN" "$OUT/candidate.txt" | tee -a "$GUEST_DIR/results.txt"
  cyfr_run_guard
  account_standin
  standin_plain
  installs_the_program
  requirements_refused
  first_run
  step "this tree's images in the guest, its account service in .env, and the link off"
  candidate_images_load
  home_settings
  link_off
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
