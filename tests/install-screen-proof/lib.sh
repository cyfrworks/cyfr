# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The install proof's helpers, sourced by run.sh after cleanup.sh. The
# case is one function made of them: proof_image_use, proof_kvm_preflight,
# proof_base_verify, proof_seed, candidate_images_use and candidate_build
# once, before the guest; guest_boot, which starts a fresh guest and records
# that it runs under KVM and reached its login prompt; tty1_login, which
# signs the test account in on the guest's own display and starts the tmux
# session `proof` there; the pane_ helpers, which type into that terminal and
# read it back over SSH, so what the case types reaches the program under
# test through the guest's terminal as a person's typing does; guest_ssh,
# guest_root and guest_copy_in for evidence and files apart from the
# terminal; guest_screenshot; guest_reboot; and proof_guest_stop
# (cleanup.sh). check records each verdict. Around the stack: cyfr_run_guard,
# which keeps the guest from cyfr.run and tailcat.dev, candidate_release_load
# and candidate_images_load, this tree's release and its images in the guest,
# account_standin and account_service, the account service in the guest,
# home_settings, which has the guest's home read accounts there, and
# guest_forward, a port of this machine's that is the guest's.
#
# No setup link's token is kept: pane_save takes it out of every transcript,
# and guest_screenshot takes no picture while one is on the display.
#
# They read PROOF_PREFIX, VOLUME, WORK, OUT, HERE and ROOT, which run.sh
# sets, INSTALL_VERSION, the release the guest's own is stamped as, PUBLISHED,
# that release where it is a published one and empty where none is, and
# CYFRD_IMAGE, an image of this tree's Dockerfile, and set IMAGE, and GUEST
# and GUEST_DIR for the guest under way. A guest's evidence goes under
# GUEST_DIR.

# The guests' base and the host's cache of it (CLOUD_*, BASE_DIR).
# shellcheck source=base-image.sh
. "$HERE/base-image.sh"
# shellcheck source=../lib/candidate-release.sh
. "$ROOT/tests/lib/candidate-release.sh"
# shellcheck source=printed.sh
. "$HERE/printed.sh"
# shellcheck source=published.sh
. "$HERE/published.sh"

PROOF_USER=proof
# A password prompt of sudo-rs or of sudo, which run.sh's cases read.
# shellcheck disable=SC2034
SUDO_PROMPT='\[sudo[^]]*\] [Pp]assword'

# Every case ends itself within CASE_SECONDS of its start, with its own
# evidence, before heavy-check stops it: the proof rows' hold
# (scripts/stages.tsv, 3600 s) less 180 s for the teardown (each guest
# stopped within 60 s, then each removal tried three times 3 s apart).
# Each wait of a pane or a guest's boot is cut at that deadline (budget),
# so the sum of the steps' own budgets never outlasts the hold.
CASE_SECONDS=3420
CASE_DEADLINE=$((SECONDS + CASE_SECONDS))

GUEST="" GUEST_PART="" GUEST_DIR="" IMAGE="" STAND_IN=""
CHECK_FAILURES=0
PANE_ANSWERED=() PANE_SCREEN="" PANE_BUDGET=0
# Set while the display may show a setup link.
LINK_SHOWN=""

# The home's address on the guest (apps/codex/internal/access, privateAddress).
HOME_AT=http://localhost:4000

step() { printf '\n==> %s\n' "$*"; }
ok() { printf 'ok: %s\n' "$*"; }
fail() {
  printf '::error::%s\n' "$*" >&2
  exit 1
}

# Sets BUDGET to $1 seconds, or to what is left before the case's
# deadline when that is less; answers 1 when nothing is left.
budget() {
  BUDGET=$((CASE_DEADLINE - SECONDS))
  [ "$BUDGET" -le "$1" ] || BUDGET=$1
  [ "$BUDGET" -gt 0 ]
}

# Records a verdict line in the guest's results.txt and on stdout.
record() {
  printf '%s: %s\n' "$1" "$2" | tee -a "$GUEST_DIR/results.txt"
}

# check DESCRIPTION COMMAND...: PASS when COMMAND succeeds, else FAIL,
# counted in CHECK_FAILURES. A failed check does not end the run.
check() {
  local what=$1
  shift
  if "$@"; then
    record PASS "$what"
  else
    record FAIL "$what"
    CHECK_FAILURES=$((CHECK_FAILURES + 1))
  fi
}

# The value at the key path $2... of the JSON $1, as JSON.
json_at() {
  python3 -I -c '
import json, sys
value = json.loads(sys.argv[1])
for key in sys.argv[2:]:
    value = value.get(key) if isinstance(value, dict) else None
print(json.dumps(value))' "$@"
}

# The shared proof image this worktree's inputs name, which prepare.sh
# built outside the queue, its use by this run recorded so the janitor
# keeps it while the run lives. The run never builds or removes it.
proof_image_use() {
  local status=0
  step "the proof image, built by tests/install-screen-proof/prepare.sh"
  IMAGE=$("$HERE/prepare.sh" --use "$$") || status=$?
  case $status in
    0) ok "using $IMAGE" ;;
    69) exit 69 ;;
    *) fail "tests/install-screen-proof/prepare.sh --use exited $status" ;;
  esac
}

# The gid of the host's /dev/kvm, which the containers' unprivileged user
# joins to open it.
kvm_gid() {
  stat -c %g /dev/kvm
}

# QEMU in the container creates a KVM machine before any guest is booted.
# Without it nothing later can run, and the host is left as it is.
proof_kvm_preflight() {
  step "KVM inside the container"
  proof_own container "${PROOF_PREFIX}kvm" || fail "the container ${PROOF_PREFIX}kvm cannot be the run's"
  {
    echo "host /dev/kvm: $(stat -c '%A %U:%G' /dev/kvm)"
    echo "host /dev/kvm gid: $(kvm_gid)"
    echo "host account: $(id)"
    echo "host kvm modules: $(cd /sys/module 2>/dev/null && ls -d kvm kvm_intel kvm_amd 2>/dev/null | tr '\n' ' ')"
    echo "docker context: $(docker context show 2>&1), DOCKER_HOST=${DOCKER_HOST:-unset}"
    echo "docker security options: $(docker info --format '{{json .SecurityOptions}}' 2>&1)"
  } >"$OUT/kvm-preflight.txt"
  if ! proof_fg timeout 120 docker run --rm --init --name "${PROOF_PREFIX}kvm" ${HEAVY_CHECK_CPUS:+--cpuset-cpus "$HEAVY_CHECK_CPUS"} \
    --network none --device /dev/kvm --group-add "$(kvm_gid)" "$IMAGE" \
    /proof/kvm-check.sh >>"$OUT/kvm-preflight.txt" 2>&1; then
    cat "$OUT/kvm-preflight.txt" >&2
    fail "KVM did not start inside the container: /dev/kvm must be usable by Docker's containers. Nothing on the host was changed ($OUT/kvm-preflight.txt)"
  fi
  qmp_says_kvm "$OUT/kvm-preflight.txt" || fail "QEMU in the container started without KVM ($OUT/kvm-preflight.txt)"
  ok "QEMU in the container runs with KVM: $(grep -m 1 '^QEMU emulator' "$OUT/kvm-preflight.txt")"
}

# Whether a QMP reply line of the file $1 says KVM is present and enabled.
qmp_says_kvm() {
  python3 -I -c '
import json, sys
for line in open(sys.argv[1], errors="replace"):
    try:
        reply = json.loads(line)
    except ValueError:
        continue
    value = reply.get("return") if isinstance(reply, dict) else None
    if isinstance(value, dict) and value.get("enabled") is True and value.get("present") is True:
        sys.exit(0)
sys.exit(1)' "$1"
}

# The base the host's cache holds, verified inside the container with no
# network, read-only. The run downloads nothing itself: prepare.sh fills
# the cache outside the queue, so a held quarter never waits on the network.
proof_base_verify() {
  step "the pinned Ubuntu 26.04 cloud image, from the host's cache $BASE_DIR, verified"
  if [ ! -f "$BASE_DIR/$CLOUD_IMAGE" ]; then
    echo "install proof: the base image is not in $BASE_DIR; run tests/install-screen-proof/prepare.sh first, outside the queue" >&2
    exit 69
  fi
  proof_own volume "$VOLUME" || fail "the volume $VOLUME cannot be the run's"
  docker volume create "$VOLUME" >/dev/null || fail "the volume $VOLUME was not made"
  proof_own container "${PROOF_PREFIX}verify" || fail "the container ${PROOF_PREFIX}verify cannot be the run's"
  proof_fg timeout 300 docker run --rm --init --name "${PROOF_PREFIX}verify" ${HEAVY_CHECK_CPUS:+--cpuset-cpus "$HEAVY_CHECK_CPUS"} \
    --network none --volume "$BASE_DIR:/base:ro" "$IMAGE" \
    /proof/verify-base.sh "$CLOUD_IMAGE" "$CLOUD_IMAGE_SHA256" >"$OUT/base-image.txt" 2>&1 || {
    tail -n 20 "$OUT/base-image.txt" >&2
    fail "the cached base image did not verify ($OUT/base-image.txt); run tests/install-screen-proof/prepare.sh again"
  }
  ok "$CLOUD_IMAGE: signature good, sum $CLOUD_IMAGE_SHA256"
}

# The test account's SSH key and password, made for this run. The password
# is hexadecimal, so QMP types it one key per character.
proof_seed() {
  mkdir -m 700 "$WORK/seed" || fail "no seed directory"
  ssh-keygen -q -t ed25519 -N '' -C install-screen-proof -f "$WORK/key" || fail "no SSH key"
  cp "$WORK/key.pub" "$WORK/seed/authorized_key" || fail "no SSH key"
  od -An -N12 -tx1 /dev/urandom | tr -d ' \n' >"$WORK/password" || fail "no password"
  cp "$WORK/password" "$WORK/seed/password" || fail "no password"
  # Readable by the container's user, whatever the queue's umask; the
  # directory holding them on this host stays private.
  chmod 644 "$WORK/seed/authorized_key" "$WORK/seed/password" || fail "no seed"
}

guest_running() {
  [ "$(docker container inspect --format '{{.State.Running}}' "$GUEST" 2>/dev/null)" = true ]
}

# guest_qmp COMMAND [ARGUMENTS-JSON]: the command's return value as JSON.
guest_qmp() {
  proof_fg timeout 90 docker exec --env "QMP_WAIT=${QMP_WAIT:-30}" "$GUEST" python3 /proof/qmp.py "$PROOF_QMP_SOCKET" "$@"
}

# Types standard input's text on the guest's keyboard.
guest_keys() {
  proof_fg timeout 120 docker exec -i "$GUEST" python3 /proof/qmp.py "$PROOF_QMP_SOCKET" type
}

# guest_ssh_in COMMAND: COMMAND in the test account's shell over SSH,
# without a terminal, standard input passed on; guest_ssh gives it none.
# Every call shares one SSH connection to the guest (ControlMaster), so a
# step's reads each second open no new connection through QEMU's user
# networking; the teardown ends it (PROOF_SSH_CONTROLS).
# The connection reaches the guest through its container: QEMU forwards
# the container's loopback port 2222 to the guest's SSH, and a connection
# from loopback reaches the guest from QEMU's own 10.0.2.2. One from any
# other address would keep that address, the host's Docker bridge's, which
# the guest routes into its own docker0 once Docker is installed there.
guest_ssh_in() {
  proof_fg timeout "${GUEST_SSH_TIMEOUT:-120}" ssh -F /dev/null -T -i "$WORK/key" \
    -o "ProxyCommand=docker exec -i $GUEST nc 127.0.0.1 2222" \
    -o ControlMaster=auto -o "ControlPath=$WORK/ssh-$GUEST_PART" -o ControlPersist=yes \
    -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o GlobalKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
    "$PROOF_USER@guest" "$1"
}
guest_ssh() { guest_ssh_in "$1" </dev/null; }

# guest_copy_in SOURCE DEST: the host file SOURCE as DEST in the guest,
# relative to the test account's home.
guest_copy_in() {
  guest_ssh_in "cat >$(printf '%q' "$2")" <"$1"
}

# guest_screenshot NAME: the guest's display as the PNG GUEST_DIR/NAME; none
# while a setup link is on it.
guest_screenshot() {
  local name=$1
  [ -z "$LINK_SHOWN" ] || { echo "no picture $name: a setup link is on the display" >&2; return 1; }
  guest_qmp screendump "{\"filename\": \"/case/$name\", \"format\": \"png\"}" >/dev/null &&
    docker cp "$GUEST:/case/$name" "$GUEST_DIR/$name" >/dev/null 2>&1 &&
    [ "$(od -An -N8 -tx1 "$GUEST_DIR/$name" | tr -d ' \n')" = 89504e470d0a1a0a ]
}

# guest_boot PART MEMORY_MIB DISK_SIZE: a fresh guest named for PART, its
# evidence in OUT/PART, up until its tty1 waits at the login prompt.
guest_boot() {
  local part=$1 memory=$2 disk=$3 closes
  GUEST="${PROOF_PREFIX}qemu-$part"
  GUEST_PART=$part
  GUEST_DIR="$OUT/$part"
  CHECK_FAILURES=0
  mkdir "$GUEST_DIR" || fail "the evidence directory $GUEST_DIR exists already"
  step "$part: a fresh guest under KVM ($memory MiB, a $disk disk, 4 vCPUs)"
  proof_own container "$GUEST" "$GUEST_DIR" || fail "the container $GUEST cannot be the run's"
  # On the processors the check holds (HEAVY_CHECK_CPUS) when it is given
  # them, as every container this proof starts.
  docker create --init --name "$GUEST" ${HEAVY_CHECK_CPUS:+--cpuset-cpus "$HEAVY_CHECK_CPUS"} --device /dev/kvm --group-add "$(kvm_gid)" \
    --volume "$VOLUME:/disk" --volume "$BASE_DIR:/base:ro" "$IMAGE" \
    /proof/guest-boot.sh "$part" "$memory" "$disk" 4 "$CLOUD_IMAGE" >/dev/null ||
    fail "the QEMU container $GUEST was not made"
  # docker cp makes them root's and keeps their mode, and names each so
  # that /seed itself stays the container user's.
  docker cp "$WORK/seed/authorized_key" "$GUEST:/seed/authorized_key" >/dev/null &&
    docker cp "$WORK/seed/password" "$GUEST:/seed/password" >/dev/null ||
    fail "the guest's seed was not copied into $GUEST"
  docker start "$GUEST" >/dev/null || fail "the QEMU container $GUEST did not start"

  # A QEMU that cannot open /dev/kvm exits rather than answer QMP.
  budget 60 || fail "the case's deadline came before $part booted"
  closes=$((SECONDS + BUDGET))
  until QMP_WAIT=2 guest_qmp query-status >"$GUEST_DIR/qmp-status.json" 2>/dev/null; do
    if ! guest_running; then
      docker logs "$GUEST" >"$GUEST_DIR/qemu.log" 2>&1
      fail "QEMU stopped in $GUEST before it answered QMP: $(tail -n 20 "$GUEST_DIR/qemu.log")"
    fi
    [ "$SECONDS" -lt "$closes" ] || fail "QEMU in $GUEST answered no QMP within $BUDGET s"
    sleep 1
  done
  guest_kvm_evidence

  PROOF_SSH_CONTROLS+=("$WORK/ssh-$part")
  budget 240 || fail "the case's deadline came before $part's SSH answered"
  closes=$((SECONDS + BUDGET))
  until guest_ssh true 2>/dev/null; do
    guest_running || fail "QEMU stopped in $GUEST before the guest's SSH answered"
    [ "$SECONDS" -lt "$closes" ] || fail "the guest's SSH did not answer within $BUDGET s"
    sleep 2
  done
  budget 300 || fail "the case's deadline came before $part's cloud-init finished"
  GUEST_SSH_TIMEOUT=$BUDGET guest_ssh 'cloud-init status --wait --long' >"$GUEST_DIR/cloud-init.txt" 2>&1
  check "$part: cloud-init finished" grep -qE '^\.*status: done' "$GUEST_DIR/cloud-init.txt"
  guest_ssh 'cat /etc/os-release; uname -a; echo "virt: $(systemd-detect-virt)"
    lscpu | grep -i -E "^(hypervisor vendor|virtualization type)"
    echo "sudo: $(readlink -f /usr/bin/sudo)"; sudo --version 2>&1 | head -n 1
    echo "id: $(id)"; echo "sudoers.d:"; ls -la /etc/sudoers.d
    echo "getty@tty1: $(systemctl is-active getty@tty1.service)"' >"$GUEST_DIR/guest.txt" 2>&1
  check "$part: the guest is Ubuntu 26.04" grep -qx 'VERSION_ID="26.04"' "$GUEST_DIR/guest.txt"
  check "$part: the guest runs under KVM (systemd-detect-virt)" grep -qx 'virt: kvm' "$GUEST_DIR/guest.txt"
  check "$part: the test account is in its own group and sudo alone" \
    grep -qE '^id: uid=[0-9]+\(proof\) gid=[0-9]+\(proof\) groups=[0-9]+\(proof\),[0-9]+\(sudo\)$' "$GUEST_DIR/guest.txt"
  check "$part: tty1's getty runs" grep -qx 'getty@tty1: active' "$GUEST_DIR/guest.txt"

  budget 60 || BUDGET=0
  closes=$((SECONDS + BUDGET))
  until docker exec "$GUEST" grep -q 'cyfr-proof login:' /case/serial.log 2>/dev/null; do
    [ "$SECONDS" -lt "$closes" ] || break
    sleep 1
  done
  check "$part: the guest reached its login prompt (serial console)" \
    docker exec "$GUEST" grep -q 'cyfr-proof login:' /case/serial.log
  check "$part: screenshot login-prompt.png" guest_screenshot login-prompt.png
}

# QEMU's own account of KVM inside the container, in GUEST_DIR/kvm.txt.
guest_kvm_evidence() {
  local file="$GUEST_DIR/kvm.txt" kvm
  kvm=$(guest_qmp query-kvm 2>&1) || kvm=""
  {
    echo "host /dev/kvm: $(stat -c '%A %U:%G' /dev/kvm)"
    echo "host account: $(id)"
    echo "QMP query-kvm: $kvm"
    echo "QMP query-version: $(guest_qmp query-version 2>&1)"
    docker exec "$GUEST" cat /case/container.txt
    echo "QEMU's descriptors on KVM:"
    docker exec "$GUEST" sh -c 'pid=$(cat /run/proof/qemu.pid) && echo "pid $pid" && for fd in /proc/$pid/fd/*; do readlink "$fd"; done | grep kvm | sort | uniq -c'
    echo "QEMU's command line:"
    docker exec "$GUEST" sh -c 'tr "\0" " " </proc/$(cat /run/proof/qemu.pid)/cmdline; echo'
  } >"$file" 2>&1
  check "$GUEST_PART: QEMU runs the guest with KVM inside the container (query-kvm)" kvm_enabled "$kvm"
  check "$GUEST_PART: QEMU holds /dev/kvm open" grep -qE '^ *[0-9]+ /dev/kvm$' "$file"
}

# Whether the query-kvm answer $1 says KVM is present and enabled.
kvm_enabled() {
  [ -n "$1" ] && [ "$(json_at "$1" enabled 2>/dev/null)/$(json_at "$1" present 2>/dev/null)" = true/true ]
}

# Signs the test account in on tty1 by typing at its getty, then starts the
# tmux session `proof` on that terminal; the screen then shows the session.
tty1_login() {
  local _attempt closes signed=""
  guest_ssh 'printf "%s\n" "set -g history-limit 50000" "set -g status off" >~/.tmux.conf' ||
    fail "the tmux settings were not written"
  for _attempt in 1 2 3; do
    printf '%s\n' "$PROOF_USER" | guest_keys || fail "QMP did not type on the guest's keyboard"
    sleep 3
    { cat "$WORK/password"; printf '\n'; } | guest_keys || fail "QMP did not type on the guest's keyboard"
    budget 30 || fail "the case's deadline came before the test account signed in on tty1"
    closes=$((SECONDS + BUDGET))
    while [ "$SECONDS" -lt "$closes" ]; do
      if guest_ssh "pgrep -u $PROOF_USER -t tty1 -x bash" >/dev/null 2>&1; then
        signed=1
        break 2
      fi
      sleep 1
    done
  done
  if [ -z "$signed" ]; then
    guest_screenshot tty1-login-failed.png || true
    fail "the test account did not sign in on tty1 after three tries ($GUEST_DIR/tty1-login-failed.png)"
  fi
  printf '%s\n' 'tmux new-session -s proof' | guest_keys || fail "QMP did not type on the guest's keyboard"
  budget 60 || fail "the case's deadline came before the tmux session proof started on tty1"
  closes=$((SECONDS + BUDGET))
  until guest_ssh 'tmux has-session -t proof' 2>/dev/null; do
    [ "$SECONDS" -lt "$closes" ] || fail "no tmux session proof started on tty1 within $BUDGET s"
    sleep 1
  done
  pane_wait '\$ *$' 30 || fail "the shell in the tmux session drew no prompt within $PANE_BUDGET s"
  guest_ssh 'tmux list-clients -F "#{client_tty} #{session_name}"' >"$GUEST_DIR/tmux-clients.txt" 2>&1
  check "$GUEST_PART: the tmux session proof is shown on tty1" grep -qx '/dev/tty1 proof' "$GUEST_DIR/tmux-clients.txt"
}

# The pane's whole history, wrapped lines joined. A read that fails is
# recorded in GUEST_DIR/ssh-failures.txt, with the guest's view of SSH
# from QEMU's user network, the first time in a row it fails.
PANE_READ_FAILING=""
pane_capture() {
  local out
  if out=$(guest_ssh 'tmux capture-pane -p -J -t proof -S - -E -' 2>"$WORK/capture.err"); then
    PANE_READ_FAILING=""
    printf '%s\n' "$out"
    return 0
  fi
  if [ -z "$PANE_READ_FAILING" ]; then
    PANE_READ_FAILING=1
    {
      echo "== $(date -u +%FT%TZ), ${SECONDS}s into the run: a pane read failed"
      cat "$WORK/capture.err"
      echo "-- QEMU's user network:"
      guest_qmp human-monitor-command '{"command-line": "info usernet"}' 2>&1
      echo "-- ssh -v:"
      timeout 20 ssh -v -F /dev/null -T -i "$WORK/key" -o "ProxyCommand=docker exec -i $GUEST nc 127.0.0.1 2222" \
        -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=5 "$PROOF_USER@guest" true 2>&1 | tail -n 25
    } >>"$GUEST_DIR/ssh-failures.txt" 2>&1
  fi
  return 1
}

# The pane's history as GUEST_DIR/$1, no setup link's token in it.
pane_save() {
  pane_capture 2>&1 | links_redacted >"$GUEST_DIR/$1"
}

# Types the line $1 into the pane, then Enter.
pane_type() {
  guest_ssh "tmux send-keys -t proof -l -- $(printf '%q' "$1") && tmux send-keys -t proof Enter"
}

# Types the test account's password into the pane, then Enter. It passes
# through a tmux buffer from SSH's standard input, never a command line.
pane_password() {
  guest_ssh_in 'tmux load-buffer -b proof-password - && tmux paste-buffer -d -b proof-password -t proof && tmux send-keys -t proof Enter' <"$WORK/password"
}

# pane_wait REGEX SECONDS: whether a pane line matches the extended REGEX
# within SECONDS, cut at the case's deadline (PANE_BUDGET holds what it
# waited); PANE_SCREEN holds the last read.
pane_wait() {
  local closes
  budget "$2" || { PANE_BUDGET=0; return 1; }
  PANE_BUDGET=$BUDGET
  closes=$((SECONDS + BUDGET))
  while :; do
    PANE_SCREEN=$(pane_capture 2>/dev/null) || PANE_SCREEN=""
    grep -qE -- "$1" <<<"$PANE_SCREEN" && return 0
    [ "$SECONDS" -lt "$closes" ] || return 1
    sleep 1
  done
}

# pane_converse SECONDS DONE [PATTERN ANSWER]...: reads the pane each
# second until a line matches the extended regex DONE, within SECONDS cut
# at the case's deadline (PANE_BUDGET holds what it waited). Whenever more
# lines match a PATTERN than it has answered, it types that PATTERN's
# ANSWER: a line, for @password the test account's password, or for @end the
# end of the input, Ctrl-D.
# PANE_ANSWERED[i] counts the answers to the i-th PATTERN, which is the
# number of times what it matches was asked; PANE_SCREEN holds the last
# read. Returns 1 at the deadline, or when a PATTERN is asked a fourth time.
pane_converse() {
  local done_re=$2 closes i seen
  local -a patterns=() answers=()
  PANE_ANSWERED=()
  budget "$1" || { PANE_BUDGET=0; return 1; }
  PANE_BUDGET=$BUDGET
  shift 2
  while [ "$#" -ge 2 ]; do
    patterns+=("$1")
    answers+=("$2")
    shift 2
  done
  for i in "${!patterns[@]}"; do PANE_ANSWERED[i]=0; done
  closes=$((SECONDS + PANE_BUDGET))
  while :; do
    PANE_SCREEN=$(pane_capture 2>/dev/null) || PANE_SCREEN=""
    for i in "${!patterns[@]}"; do
      seen=$(grep -cE -- "${patterns[i]}" <<<"$PANE_SCREEN")
      [ "$seen" -gt "${PANE_ANSWERED[i]}" ] || continue
      [ "${PANE_ANSWERED[i]}" -lt 3 ] || return 1
      if [ "${answers[i]}" = @password ]; then
        pane_password || return 1
      elif [ "${answers[i]}" = @end ]; then
        guest_ssh 'tmux send-keys -t proof C-d' || return 1
      else
        pane_type "${answers[i]}" || return 1
      fi
      PANE_ANSWERED[i]=$((PANE_ANSWERED[i] + 1))
    done
    grep -qE -- "$done_re" <<<"$PANE_SCREEN" && return 0
    [ "$SECONDS" -lt "$closes" ] || return 1
    sleep 1
  done
}

# A step's evidence is its own: the pane's history is saved as
# transcript-NAME.txt and cleared, so the next step counts only its own
# prompts.
pane_step_end() {
  pane_save "transcript-$1.txt"
  pane_type 'clear' && guest_ssh 'tmux clear-history -t proof' || return 1
  pane_wait '\$ *$' 30
}

# The step NAME: the line LINE typed into the pane, ending at
# "NAME exit status N", within SECONDS, answering [PATTERN ANSWER]...
# Leaves the exit status in PANE_STATUS and the transcript in
# GUEST_DIR/transcript-NAME.txt.
pane_step() {
  local name=$1 line=$2 seconds=$3
  shift 3
  PANE_STATUS=""
  pane_type "$line; echo \"$name exit status \$?\"" || fail "$name: the line was not typed"
  if ! pane_converse "$seconds" "^$name exit status [0-9]+" "$@"; then
    pane_save "transcript-$name.txt"
    guest_screenshot "$name-stuck.png" || true
    fail "$name: no exit within $PANE_BUDGET s (its $seconds s, cut at the case's deadline), or a question was asked a fourth time ($GUEST_DIR/transcript-$name.txt)"
  fi
  PANE_STATUS=$(grep -oE "^$name exit status [0-9]+" <<<"$PANE_SCREEN" | tail -n 1 | awk '{print $NF}')
  pane_save "transcript-$name.txt"
}

# The two images the guest's home runs: CYFRD_IMAGE, and this tree's Locus
# image, which scripts/image.sh --undated locus builds outside the queue
# before the run, its use by this run recorded so the janitor keeps it while
# the run lives; without it the run exits 69, naming its command, and it never
# builds it. Each is known by the digest the image store names it by, which
# the guest's store then has too.
CYFRD_DIGEST="" LOCUS_IMAGE="" LOCUS_DIGEST="" SCHEMA=""
candidate_images_use() {
  step "this tree's images: Dockerfile's, and Locus's by scripts/image.sh --undated (stand-in for a signed candidate)"
  CYFRD_DIGEST=$(store_digest "$CYFRD_IMAGE") || exit 1
  LOCUS_IMAGE=$("$ROOT/scripts/image.sh" --undated --tag-only locus) || fail "scripts/image.sh named no Locus image for this tree"
  if [ "$(docker image inspect -f '{{index .Config.Labels "works.cyfr.image-inputs"}}' "$LOCUS_IMAGE" 2>/dev/null)" != "${LOCUS_IMAGE#*:in-}" ]; then
    echo "install proof: this tree's Locus image $LOCUS_IMAGE is not built; run scripts/image.sh --undated locus first, outside the queue" >&2
    exit 69
  fi
  "$ROOT/scripts/image.sh" --undated --for "$$" locus >/dev/null 2>>"$OUT/candidate-images.log" ||
    fail "the run's use of $LOCUS_IMAGE was not recorded ($OUT/candidate-images.log)"
  LOCUS_DIGEST=$(store_digest "$LOCUS_IMAGE") || exit 1
  SCHEMA=$(release_schema "$CYFRD_IMAGE") || exit 1
  ok "using $CYFRD_IMAGE ($CYFRD_DIGEST) and $LOCUS_IMAGE ($LOCUS_DIGEST)"
}

# This tree's release for the guest, stamped as the release
# INSTALL_VERSION and made as release.yml makes one: the scaffold, which names
# the two images by their digests, its manifest, and the command line, which
# reads them from GUEST_RELEASES on the guest, unsigned
# (apps/codex/cmd/release_proof.go). Its bytes are not a signed release: the
# case runs it in place of the program the installer put down, a stand-in for
# a signed candidate, and says so in candidate.txt and in results.txt.
CANDIDATE_BIN="" CANDIDATE_SCAFFOLD="" CANDIDATE_MANIFEST=""
GUEST_RELEASES=/opt/cyfr-proof/releases
candidate_build() {
  step "this tree's cyfr for linux/amd64, its scaffold and its manifest, stamped $INSTALL_VERSION (stand-in for a signed candidate)"
  CANDIDATE_BIN="$WORK/cyfr" CANDIDATE_SCAFFOLD="$WORK/cyfr-scaffold.tar.gz" CANDIDATE_MANIFEST="$WORK/release.json"
  GOOS=linux GOARCH=amd64 proof_fg release_cli "$ROOT/apps/codex" "$INSTALL_VERSION" "$GUEST_RELEASES" "$CANDIDATE_BIN" >"$OUT/candidate-build.log" 2>&1 ||
    fail "the candidate did not build ($OUT/candidate-build.log)"
  "$ROOT/scripts/release/scaffold.sh" "$CANDIDATE_SCAFFOLD" "$INSTALL_VERSION" "$CYFRD_DIGEST" "$LOCUS_DIGEST" >>"$OUT/candidate-build.log" 2>&1 ||
    fail "this tree's scaffold was not packed ($OUT/candidate-build.log)"
  # The run builds no enterprise image, and no step here reads its digest.
  "$ROOT/scripts/release/manifest.sh" "$CANDIDATE_SCAFFOLD" "$INSTALL_VERSION" "$CYFRD_DIGEST" "$NO_ENTERPRISE_IMAGE" "$LOCUS_DIGEST" "$SCHEMA" \
    >"$CANDIDATE_MANIFEST" 2>>"$OUT/candidate-build.log" || fail "this tree's release.json was not written ($OUT/candidate-build.log)"
  STAND_IN="stand-in: ${PUBLISHED:+after the installer ran, }cyfr is this tree's, built here with the releaseproof tag and stamped $INSTALL_VERSION, not a signed release's delivery; its first run lays down this tree's scaffold from $GUEST_RELEASES, unsigned, whose images are $CYFRD_IMAGE and $LOCUS_IMAGE, loaded into the guest"
  {
    echo "$STAND_IN"
    echo "built from $ROOT at $(git -C "$ROOT" rev-parse HEAD), with these changes:"
    git -C "$ROOT" status --short
    echo "sha256: $(sha256sum <"$CANDIDATE_BIN" | cut -d ' ' -f 1)"
    echo "scaffold sha256: $(sha256sum <"$CANDIDATE_SCAFFOLD" | cut -d ' ' -f 1)"
    echo "cyfrd and the teller: $CYFRD_IMAGE, $CYFRD_DIGEST, schema $SCHEMA, an image given to the run and not built by it"
    echo "Locus: $LOCUS_IMAGE, $LOCUS_DIGEST"
  } >"$OUT/candidate.txt"
  cp "$CANDIDATE_MANIFEST" "$OUT/release.json" || fail "the manifest was not kept"
  ok "built the candidate, $(sed -n 's/^sha256: //p' "$OUT/candidate.txt")"
}

# The guest under way holds this tree's release as INSTALL_VERSION's, and names
# it the newest, in GUEST_RELEASES, root's and readable by every account,
# before the first run.
candidate_release_load() {
  guest_copy_in "$CANDIDATE_SCAFFOLD" cyfr-scaffold.tar.gz && guest_copy_in "$CANDIDATE_MANIFEST" release.json ||
    fail "this tree's release was not copied into the guest"
  guest_root "install -d -m 0755 $GUEST_RELEASES/$INSTALL_VERSION &&
    install -m 0644 /home/proof/cyfr-scaffold.tar.gz /home/proof/release.json $GUEST_RELEASES/$INSTALL_VERSION/ &&
    rm /home/proof/cyfr-scaffold.tar.gz /home/proof/release.json &&
    echo $INSTALL_VERSION >$GUEST_RELEASES/latest && chmod 0644 $GUEST_RELEASES/latest" ||
    fail "this tree's release was not put in $GUEST_RELEASES ($GUEST_DIR/root.txt)"
}

# Loads the two images into the guest under way, whose Docker the first run
# installed, under the names the scaffold has them by, so that a start finds
# there what no registry has. Nothing the first run laid down is touched.
candidate_images_load() {
  local one repository image digest name held
  docker save "$CYFRD_IMAGE" "$LOCUS_IMAGE" | GUEST_SSH_TIMEOUT=600 guest_ssh_in 'cat >cyfr-candidate.tar' ||
    fail "the images were not copied into the guest"
  guest_root 'docker load -i /home/proof/cyfr-candidate.tar; status=$?; rm -f /home/proof/cyfr-candidate.tar; exit $status' ||
    fail "the guest's Docker did not load the images ($GUEST_DIR/root.txt)"
  guest_ssh 'cat ~/cyfr/docker-compose.yml' >"$GUEST_DIR/docker-compose.yml" || fail "the guest's docker-compose.yml was not read"
  for one in "ghcr.io/cyfrworks/cyfr $CYFRD_IMAGE $CYFRD_DIGEST" "ghcr.io/cyfrworks/cyfr-locus $LOCUS_IMAGE $LOCUS_DIGEST"; do
    read -r repository image digest <<<"$one"
    name=$(stack_image "$repository" "$GUEST_DIR/docker-compose.yml")
    check "docker-compose.yml names $repository by this release and this tree's image's digest (it names ${name:-none})" \
      test "$name" = "$repository:$INSTALL_VERSION@$digest"
    guest_root "docker tag $image $repository:$INSTALL_VERSION && docker image rm $image" || fail "$image was not named $repository in the guest ($GUEST_DIR/root.txt)"
    held=$(guest_root_out "docker image inspect -f '{{.Id}}' $repository:$INSTALL_VERSION@$digest")
    check "the guest's Docker has that image by that very name (it answers ${held:-none})" test -n "$held"
  done
}

# The guest's home reads its people's accounts at an account service outside
# itself, as a person's does: the cyfr.run stand-in
# (tests/registry-stand-in/standin.py), which checks no signature and no
# quota, run in the guest by a root unit of the harness's (proof-standin). It
# answers at https://dir.test, on 0.0.0.0:443 with TLS of its own and this
# tree's account pages, and on the guest's own loopback without TLS, which is
# how this machine writes an account to it (tests/lib/accounts.mjs); its state
# is kept across the guest's boots. The run's own authority, made on this host,
# issued its certificate. The guest finds dir.test in /etc/hosts and trusts the
# authority by its system store (account_standin); the home by what its
# operator says (home_settings).
ACCOUNT_SERVICE=https://dir.test
STANDIN_DIR=/opt/proof-standin
STANDIN_PLAIN_PORT=8080

# account_standin: before the install script, the run's authority and its
# certificate for dir.test, made on this host, and the stand-in, its pages,
# that certificate and its key copied into the guest; the unit started and
# enabled, so it starts at every boot; dir.test in /etc/hosts and the
# authority in the guest's system store.
account_standin() {
  local dir="$WORK/standin" file
  mkdir -p "$dir/pages" || fail "no folder for the account service's authority"
  printf '%s\n' "subjectAltName=DNS:dir.test" "basicConstraints=critical,CA:FALSE" "keyUsage=critical,digitalSignature" \
    "extendedKeyUsage=serverAuth" >"$dir/ext"
  (umask 077 &&
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=CYFR install proof authority" \
      -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -addext "nameConstraints=critical,permitted;DNS:test" -keyout "$dir/authority.key" -out "$dir/authority.pem" &&
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=dir.test" \
      -keyout "$dir/key.pem" -out "$dir/cert.csr" &&
    openssl x509 -req -in "$dir/cert.csr" -CA "$dir/authority.pem" -CAkey "$dir/authority.key" \
      -set_serial "0x$(openssl rand -hex 16)" -days 2 -extfile "$dir/ext" -out "$dir/cert.pem") >"$dir/openssl.log" 2>&1 ||
    fail "the account service's authority and certificate were not made ($dir/openssl.log)"
  chmod a+r "$dir/authority.pem"
  guest_ssh 'mkdir -p ~/proof-standin/pages' || fail "no folder in the guest for the account service"
  guest_copy_in "$ROOT/tests/registry-stand-in/standin.py" proof-standin/standin.py &&
    guest_copy_in "$dir/authority.pem" proof-standin/authority.pem &&
    guest_copy_in "$dir/cert.pem" proof-standin/cert.pem &&
    guest_copy_in "$dir/key.pem" proof-standin/key.pem || fail "the account service was not copied into the guest"
  for file in "$ROOT"/web/account/dist/*; do
    guest_copy_in "$file" "proof-standin/pages/$(basename "$file")" || fail "the account pages were not copied into the guest"
  done
  printf '%s\n' '[Unit]' "Description=The install proof's account service, dir.test: the cyfr.run stand-in" \
    'After=network.target' '' '[Service]' \
    "ExecStart=/usr/bin/python3 -I $STANDIN_DIR/standin.py --address 127.0.0.1 --port $STANDIN_PLAIN_PORT --also-tls 0.0.0.0:443 $STANDIN_DIR/cert.pem $STANDIN_DIR/key.pem --state /var/lib/proof-standin/state.json --ready-file /run/proof-standin/ready --origin $ACCOUNT_SERVICE --pages $STANDIN_DIR/pages" \
    'StateDirectory=proof-standin' 'RuntimeDirectory=proof-standin' 'Restart=on-failure' '' '[Install]' 'WantedBy=multi-user.target' |
    guest_ssh_in 'cat >proof-standin.service' || fail "the account service's unit was not copied into the guest"
  guest_root "install -d -m 0755 $STANDIN_DIR $STANDIN_DIR/pages &&
    install -m 0644 /home/proof/proof-standin/standin.py /home/proof/proof-standin/cert.pem $STANDIN_DIR/ &&
    install -m 0600 /home/proof/proof-standin/key.pem $STANDIN_DIR/ &&
    install -m 0644 /home/proof/proof-standin/pages/* $STANDIN_DIR/pages/ &&
    install -m 0644 /home/proof/proof-standin/authority.pem /usr/local/share/ca-certificates/cyfr-proof-standin.crt &&
    update-ca-certificates >/dev/null &&
    { grep -qx '127.0.0.1 dir.test' /etc/hosts || echo '127.0.0.1 dir.test' >>/etc/hosts; } &&
    install -m 0644 /home/proof/proof-standin.service /etc/systemd/system/ &&
    rm -rf /home/proof/proof-standin.service /home/proof/proof-standin/standin.py /home/proof/proof-standin/cert.pem /home/proof/proof-standin/key.pem /home/proof/proof-standin/pages &&
    systemctl daemon-reload && systemctl enable --now proof-standin.service" ||
    fail "the account service was not started in the guest ($GUEST_DIR/root.txt)"
}

# account_service WHEN: the account service answers the guest at
# https://dir.test over the guest's trust: its directory and its registry
# that origin, and the policy a new account accepts. It waits, within the case's budget, for the unit after a boot.
account_service() {
  local closes
  budget 120 || fail "the case's deadline came before the account service answered"
  closes=$((SECONDS + BUDGET))
  until guest_ssh "curl -sf --max-time 5 $ACCOUNT_SERVICE/account/config.json >/dev/null"; do
    [ "$SECONDS" -lt "$closes" ] || break
    sleep 2
  done
  guest_ssh "curl -sS --max-time 5 $ACCOUNT_SERVICE/account/config.json" >"$GUEST_DIR/account-config-guest-$1.json" 2>&1
  check "the account service answers the guest at $ACCOUNT_SERVICE, naming itself and its policy ($1)" \
    python3 -I -c '
import json, sys
o = sys.argv[2]
want = {"directory": o, "registry": o, "policy": {"version": "stand-in-1", "url": o + "/v1/legal/terms/stand-in-1"}}
sys.exit(0 if json.load(open(sys.argv[1])) == want else 1)' \
    "$GUEST_DIR/account-config-guest-$1.json" "$ACCOUNT_SERVICE"
}

# account_seen WHEN: every request the account service answered since the
# guest first booted it, as its journal has them (the client's address,
# the request line, the status), in GUEST_DIR/standin-WHEN.txt.
account_seen() {
  guest_root_out 'journalctl -u proof-standin --no-pager -o cat' >"$GUEST_DIR/standin-$1.txt" 2>&1
}

# The guest's home reads its people's accounts at the stand-in, as an operator
# has it read an account service of their own (.env.example):
# CYFR_DIRECTORY_URL names it, and CYFR_CERTIFICATE_ROOTS the file beside .env
# of whoever vouches for it. dir.test is in no DNS, so a compose file of the
# operator's own says where it is: the guest, by Docker's own name for it.
home_settings() {
  guest_ssh_in 'cat >~/cyfr/docker-compose.override.yml' <<'YAML' || fail "the operator's compose file was not written"
services:
  cyfrd:
    extra_hosts:
      - "dir.test:host-gateway"
YAML
  printf '%s\n' "CYFR_DIRECTORY_URL=$ACCOUNT_SERVICE" "CYFR_CERTIFICATE_ROOTS=roots.pem" |
    guest_ssh_in 'cd ~/cyfr && cp ~/proof-standin/authority.pem roots.pem && { [ -z "$(tail -c 1 .env)" ] || echo; cat; } >>.env' ||
    fail ".env was not given the account service"
}

# Nothing in the run reaches cyfr.run: before the install script, the
# guest's firewall drops every packet to cyfr.run's addresses, as this
# host resolves them, whether a program on the guest or a container sends
# it, and a unit of the harness's (cyfr-proof-guard) sets the rules again
# at every boot. Their counters say whether anything tried.
#
# Nor does anything learn an address of tailcat.dev, where a link service
# fetches its relays at every start: a CYFR's link is off until its first
# question is answered, and nobody does here. The same unit drops every DNS question for that name sent to
# port 53, UDP or TCP, over IPv4 or IPv6, so neither family's address, nor
# one the name answers with later, is ever learnt. Those rules count the
# questions for the name, of which there are none.
CYFR_RUN_ADDRESSES=""
cyfr_run_guard() {
  local exec="" a family chain proto
  [ -n "$CYFR_RUN_ADDRESSES" ] ||
    CYFR_RUN_ADDRESSES=$(getent ahostsv4 cyfr.run registry.cyfr.run | awk '{print $1}' | sort -u | tr '\n' ' ')
  [ -n "$CYFR_RUN_ADDRESSES" ] || fail "cyfr.run's addresses did not resolve on this host, so the guest cannot be kept from them"
  for a in $CYFR_RUN_ADDRESSES; do
    exec+="ExecStart=/usr/sbin/iptables -w -t raw -A OUTPUT -d $a -m comment --comment cyfr-proof-guard -j DROP
ExecStart=/usr/sbin/iptables -w -t raw -A PREROUTING -d $a -m comment --comment cyfr-proof-guard -j DROP
"
  done
  for family in iptables ip6tables; do
    for chain in OUTPUT PREROUTING; do
      for proto in udp tcp; do
        exec+="ExecStart=/usr/sbin/$family -w -t raw -A $chain -p $proto --dport 53 -m string --algo bm --icase --hex-string '|07|tailcat|03|dev|00|' -m comment --comment cyfr-proof-link-guard -j DROP
"
      done
    done
  done
  printf '[Unit]\nDescription=The install proof keeps this guest from cyfr.run and tailcat.dev\nDefaultDependencies=no\nAfter=local-fs.target systemd-modules-load.service\nBefore=network-pre.target docker.service\nWants=network-pre.target\n\n[Service]\nType=oneshot\nRemainAfterExit=yes\n%s\n[Install]\nWantedBy=multi-user.target\n' "$exec" |
    guest_ssh_in 'cat >cyfr-proof-guard.service' || fail "the guard's unit was not copied into the guest"
  guest_root 'install -m 0644 /home/proof/cyfr-proof-guard.service /etc/systemd/system/ && rm -f /home/proof/cyfr-proof-guard.service &&
    systemctl daemon-reload && systemctl enable --now cyfr-proof-guard.service' || fail "the guard was not set ($GUEST_DIR/root.txt)"
  cyfr_run_guarded start
}

# cyfr_run_guarded WHEN [final]: the guard's rules stand, each address's
# two, in GUEST_DIR/cyfr-run-guard-WHEN.txt with their counters, and the
# eight for tailcat.dev, in GUEST_DIR/link-guard-WHEN.txt with theirs,
# whose sum is the questions for the name since the last boot; with final,
# the counters since the last boot say that nothing tried either.
cyfr_run_guarded() {
  local file="$GUEST_DIR/cyfr-run-guard-$1.txt" link="$GUEST_DIR/link-guard-$1.txt" tried asked
  guest_root_out 'iptables -w -t raw -L -v -n -x' >"$file"
  check "the guest drops every packet to cyfr.run, $CYFR_RUN_ADDRESSES($1)" \
    sh -c 'for a in $2; do [ "$(grep cyfr-proof-guard "$1" | grep -c " $a ")" = 2 ] || exit 1; done' sh "$file" "$CYFR_RUN_ADDRESSES"
  guest_root_out 'iptables -w -t raw -L -v -n -x && ip6tables -w -t raw -L -v -n -x' >"$link"
  asked=$(awk '/cyfr-proof-link-guard/ { n += $1 } END { print n + 0 }' "$link")
  check "the guest drops every DNS question for tailcat.dev, over IPv4 and IPv6 ($1)" \
    sh -c '[ "$(grep -c cyfr-proof-link-guard "$1")" = 8 ]' sh "$link"
  [ "${2:-}" = final ] || return 0
  tried=$(awk '/cyfr-proof-guard/ { n += $1 } END { print n + 0 }' "$file")
  check "nothing on the guest sent a packet to cyfr.run since its last boot ($tried dropped)" test "$tried" = 0
  check "nothing on the guest asked for tailcat.dev since its last boot ($asked dropped)" test "$asked" = 0
}

# guest_root COMMAND: COMMAND as root over SSH, the harness's own setup, the
# password on sudo's standard input; guest_root_out answers its standard
# output, its errors in GUEST_DIR/root.txt.
guest_root() {
  { cat "$WORK/password"; printf '\n'; } | guest_ssh_in "sudo -S -k -p '' sh -c $(printf '%q' "$1")" >>"$GUEST_DIR/root.txt" 2>&1
}
guest_root_out() {
  { cat "$WORK/password"; printf '\n'; } | guest_ssh_in "sudo -S -k -p '' sh -c $(printf '%q' "$1")" 2>>"$GUEST_DIR/root.txt"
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
}

# guest_forward PORT: a port of this machine's loopback that is the guest's
# loopback's PORT while the run's SSH connection stands, in FORWARDED.
FORWARDED=""
guest_forward() {
  FORWARDED=$(run_names_free_port) || fail "no port of this machine for the guest's $1"
  timeout 30 ssh -F /dev/null -o "ControlPath=$WORK/ssh-$GUEST_PART" -O forward -L "127.0.0.1:$FORWARDED:127.0.0.1:$1" "$PROOF_USER@guest" >/dev/null 2>"$WORK/forward.err" ||
    fail "the guest's port $1 was not forwarded to this machine: $(cat "$WORK/forward.err")"
}

# home_answers: whether the guest's home serves its screen at its address, as
# scripts/release/smoke.sh reads it.
home_answers() { guest_ssh "curl -sf --max-time 5 $HOME_AT/ | grep -q '/_k/[0-9a-f]*\.js'"; }

# home_runs [RECORD]: whether the services that run are those of a home reached
# from this computer alone, with no link, and Locus and its guard say that they are
# well, within a minute: the teller ends and starts again when it has had nothing to
# do, and a container that ends and starts over and over runs too. Where not,
# GUEST_DIR/RECORD (runs.txt) says what ran and what was well.
home_runs() {
  guest_root_out "project=\$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' /home/proof/cyfr/.env 2>/dev/null || true)
    project=\${project:-cyfr}
    for n in \$(seq 1 30); do
      runs=\$(docker ps --filter \"label=com.docker.compose.project=\$project\" --format '{{.Label \"com.docker.compose.service\"}}' | sort | paste -sd ' ')
      well=\$(docker ps --filter \"label=com.docker.compose.project=\$project\" --filter health=healthy --format '{{.Label \"com.docker.compose.service\"}}' | sort | paste -sd ' ')
      [ \"\$runs, \$well\" != 'cyfrd locus locus-guard teller, locus locus-guard' ] || exit 0
      sleep 2
    done
    echo \"runs: \$runs\"
    echo \"well: \$well\"
    exit 1" >"$GUEST_DIR/${1:-runs.txt}"
}

# home_container: what the guest's Docker calls cyfrd's container, by the name
# its .env gives the stack.
home_container() {
  guest_ssh 'project=$(sed -n "s/^COMPOSE_PROJECT_NAME=//p" ~/cyfr/.env) && [ -n "$project" ] && echo "$project-cyfrd-1"'
}

# profile_loaded: whether the AppArmor profile the guest's .env names is loaded,
# and enforced.
profile_loaded() {
  guest_root 'grep -qF "$(sed -n s/^CYFR_LOCUS_APPARMOR=//p /home/proof/cyfr/.env) (enforce)" /sys/kernel/security/apparmor/profiles'
}

# token_in_no_file RECORD: whether the token on standard input is in no
# process's arguments and in no file of CYFR's folder, read as root, where it is
# found named in GUEST_DIR/RECORD. It travels on standard input and stays in a
# shell's memory.
token_in_no_file() {
  local token
  token=$(cat)
  [ -n "$token" ] || return 1
  { cat "$WORK/password"; printf '\n%s\n' "$token"; } |
    guest_ssh_in "sudo -S -k -p '' bash -c $(printf '%q' 'IFS= read -r token && [ "${#token}" = 64 ] || exit 2
      case "$(ps -eo args)" in *"$token"*) echo "an argument holds it"; exit 1 ;; esac
      printf "%s\n" "$token" | grep -rlF -f - /home/proof/cyfr
      [ "${PIPESTATUS[1]}" = 1 ]')" >"$GUEST_DIR/$1" 2>>"$GUEST_DIR/root.txt"
}

# keys_with_the_teller_alone RECORD: whether the keys to the home's data, which
# its teller has in data/teller/keyring.json, each 32 bytes in base64url, are in no
# other file of CYFR's folder, read as root. GUEST_DIR/RECORD names every file that
# holds one.
keys_with_the_teller_alone() {
  guest_root_out 'cd /home/proof/cyfr && keys=$(grep -oE "\"[A-Za-z0-9_-]{43}\"" data/teller/keyring.json | tr -d "\"") && [ -n "$keys" ] &&
    printf "%s\n" "$keys" | grep -rlF -f - .' >"$GUEST_DIR/$1"
  [ "$(cat "$GUEST_DIR/$1")" = ./data/teller/keyring.json ]
}

# What an uninstall is to leave as it is, read as root: CYFR's folder and each
# of its volumes, every entry's kind, size, mode, owner and link, and every
# file's digest.
left_as_it_is() {
  guest_root_out '
    set -eu
    project=$(sed -n "s/^COMPOSE_PROJECT_NAME=//p" /home/proof/cyfr/.env 2>/dev/null || true)
    project=${project:-cyfr}
    for of in /home/proof/cyfr $(docker volume ls -q --filter "label=com.docker.compose.project=$project" | sort | xargs -r docker volume inspect -f "{{.Mountpoint}}"); do
      echo "$of:"
      cd "$of"
      find . -printf "%p %y %s %m %U:%G %l\n" | LC_ALL=C sort
      find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
    done'
}

# The boot's journal and apt's history, read once nothing else is to be
# observed. Reading the system journal takes root, its password on sudo's
# standard input.
guest_journal() {
  { cat "$WORK/password"; printf '\n'; } |
    guest_ssh_in 'sudo -S -k journalctl -b --no-pager -o short-iso' >"$GUEST_DIR/journal.txt" 2>"$GUEST_DIR/journal.err" || true
  grep -iE 'sudo' "$GUEST_DIR/journal.txt" >"$GUEST_DIR/journal-sudo.txt" || true
  guest_ssh 'cat /var/log/apt/history.log' >"$GUEST_DIR/apt-history.log" 2>&1 || true
}

# part_verdict PART: the part's verdict in OUT/results.txt, with the
# stand-in's label; 1 when a check failed.
part_verdict() {
  local label=""
  [ -z "$STAND_IN" ] || label=" ($STAND_IN)"
  if [ "$CHECK_FAILURES" -eq 0 ]; then
    printf '%s: passed%s\n' "$1" "$label" | tee -a "$OUT/results.txt"
    return 0
  fi
  printf '%s: failed, %s checks (%s)%s\n' "$1" "$CHECK_FAILURES" "$GUEST_DIR/results.txt" "$label" | tee -a "$OUT/results.txt"
  return 1
}
