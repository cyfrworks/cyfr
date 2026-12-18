# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The install proof's helpers, sourced by run.sh after cleanup.sh. The
# case is one function made of them: proof_image_use,
# proof_kvm_preflight, proof_base_verify and proof_seed once per run, then
# per guest guest_boot, which starts a fresh guest and records that it runs
# under KVM and reached its login prompt; tty1_login, which signs the test
# account in on the guest's own screen and starts the tmux session `proof`
# there; the pane_ helpers, which type into that terminal and read it back
# over SSH, so what a case types reaches the program under test through the
# guest's terminal as a person's typing does; guest_ssh and guest_copy_in
# for evidence and files apart from the terminal; guest_screenshot; and
# proof_guest_stop (cleanup.sh). check records each verdict. Around the
# stack: candidate_build and candidate_server_use once per run, this
# tree's cyfr with its scaffold, and its server and Locus images; per
# guest cyfr_run_guard, which keeps it from cyfr.run and tailcat.dev,
# candidate_scaffold_load, candidate_server_load, and account_standin,
# account_settings, account_trust and account_service, the box's account
# service in its guest. On the screen:
# guest_chord types on its keyboard, screen_press and screen_tap press what
# its display shows and screen_shows reads it (guest/screen.py), and
# observe_start, screen_cookie and cookie_answer read the session cookie
# the app sends CYFR and ask the home what it opens.
#
# They read PROOF_PREFIX, VOLUME, WORK, OUT, HERE and ROOT, which run.sh
# sets, and set IMAGE, and GUEST and GUEST_DIR for the guest under way. A
# guest's evidence goes under GUEST_DIR.

# The guests' base and the host's cache of it (CLOUD_*, BASE_DIR).
# shellcheck source=base-image.sh
. "$HERE/base-image.sh"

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
    echo "install-screen proof: the base image is not in $BASE_DIR; run tests/install-screen-proof/prepare.sh first, outside the queue" >&2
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

# guest_screenshot NAME: the guest's display as the PNG GUEST_DIR/NAME.
guest_screenshot() {
  local name=$1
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
    /proof/guest-boot.sh "$part" "$memory" "$disk" 4 "$CLOUD_IMAGE" "${GUEST_TPM:-swtpm}" >/dev/null ||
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

pane_save() {
  pane_capture >"$GUEST_DIR/$1" 2>&1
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
# ANSWER: a line, for @password the test account's password, or for
# @interrupt Ctrl-C.
# PANE_ANSWERED[i] counts the answers to the i-th PATTERN, which is the
# number of times what it matches was asked; PANE_SCREEN holds the last
# read. Returns 1 at the deadline, or when a PATTERN is asked a fourth time.
pane_converse() {
  local done_re=$2 closes i seen
  local -a patterns=() answers=()
  PANE_ANSWERED=() PANE_FIRST=() PANE_DONE_AT="" PANE_MARK_AT=()
  budget "$1" || { PANE_BUDGET=0; return 1; }
  PANE_BUDGET=$BUDGET
  shift 2
  while [ "$#" -ge 2 ]; do
    patterns+=("$1")
    answers+=("$2")
    shift 2
  done
  for i in "${!patterns[@]}"; do PANE_ANSWERED[i]=0; done
  PANE_START=$SECONDS
  closes=$((SECONDS + PANE_BUDGET))
  while :; do
    PANE_SCREEN=$(pane_capture 2>/dev/null) || PANE_SCREEN=""
    for i in "${!PANE_MARKS[@]}"; do
      [ -n "${PANE_MARK_AT[i]:-}" ] || ! grep -qE -- "${PANE_MARKS[i]}" <<<"$PANE_SCREEN" || PANE_MARK_AT[i]=$SECONDS
    done
    for i in "${!patterns[@]}"; do
      seen=$(grep -cE -- "${patterns[i]}" <<<"$PANE_SCREEN")
      [ "$seen" -gt 0 ] && [ -z "${PANE_FIRST[i]:-}" ] && PANE_FIRST[i]=$SECONDS
      [ "$seen" -gt "${PANE_ANSWERED[i]}" ] || continue
      [ "${PANE_ANSWERED[i]}" -lt 3 ] || return 1
      if [ "${answers[i]}" = @password ]; then
        pane_password || return 1
      elif [ "${answers[i]}" = @interrupt ]; then
        guest_ssh 'tmux send-keys -t proof C-c' || return 1
      else
        pane_type "${answers[i]}" || return 1
      fi
      PANE_ANSWERED[i]=$((PANE_ANSWERED[i] + 1))
    done
    if grep -qE -- "$done_re" <<<"$PANE_SCREEN"; then
      PANE_DONE_AT=$SECONDS
      return 0
    fi
    [ "$SECONDS" -lt "$closes" ] || return 1
    sleep 1
  done
}

# PANE_MARKS holds extended regexes whose first sighting pane_converse
# times, in PANE_MARK_AT, as PANE_FIRST times each answered pattern's and
# PANE_DONE_AT the end's, all in SECONDS. A step's evidence is its own: the
# pane's history is saved as transcript-NAME.txt and cleared, so the next
# step counts only its own prompts.
PANE_MARKS=() PANE_MARK_AT=() PANE_FIRST=() PANE_DONE_AT="" PANE_START=""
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

# This tree's cyfr for the guests, built once per run and stamped as the
# published release INSTALL_VERSION, with the releaseproof tag as the
# update proofs build theirs (apps/codex/cmd/release_proof.go): it reads
# its releases from GUEST_RELEASES on the guest, unsigned, so cyfr up's
# first run lays down this tree's scaffold (scripts/scaffold-tarball.sh), which
# candidate_build makes beside it and candidate_scaffold_load puts there.
# Its own bytes are not a signed release: the case runs it in place of the
# program the installer put down, a stand-in for a signed candidate, and
# says so in candidate.txt and in results.txt.
CANDIDATE_BIN="" CANDIDATE_SCAFFOLD=""
GUEST_RELEASES=/opt/cyfr-proof/releases
candidate_build() {
  [ -z "$CANDIDATE_BIN" ] || return 0
  step "this tree's cyfr for linux/amd64 and its scaffold, stamped $INSTALL_VERSION (stand-in for a signed candidate)"
  CANDIDATE_BIN="$WORK/cyfr"
  proof_fg timeout 300 env CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -C "$ROOT/apps/codex" -trimpath -tags releaseproof \
    -ldflags "-s -w -X github.com/cyfr/codex/internal/version.Version=$INSTALL_VERSION -X github.com/cyfr/codex/internal/version.Commit=$(git -C "$ROOT" rev-parse --short HEAD) -X github.com/cyfr/codex/cmd.proofReleases=$GUEST_RELEASES" \
    -o "$CANDIDATE_BIN" . >"$OUT/candidate-build.log" 2>&1 || fail "the candidate did not build within 300 s ($OUT/candidate-build.log)"
  CANDIDATE_SCAFFOLD="$WORK/cyfr-scaffold.tar.gz"
  "$ROOT/scripts/scaffold-tarball.sh" "$CANDIDATE_SCAFFOLD" >>"$OUT/candidate-build.log" 2>&1 ||
    fail "this tree's scaffold did not build ($OUT/candidate-build.log)"
  STAND_IN="stand-in: after the installer ran, cyfr is this tree's, built here with the releaseproof tag and stamped $INSTALL_VERSION, not a signed release's delivery; cyfr up's first run lays down this tree's scaffold from $GUEST_RELEASES, unsigned"
  {
    echo "$STAND_IN"
    echo "built from $ROOT at $(git -C "$ROOT" rev-parse HEAD), with these changes:"
    git -C "$ROOT" status --short
    echo "sha256: $(sha256sum <"$CANDIDATE_BIN" | cut -d ' ' -f 1)"
    echo "scaffold sha256: $(sha256sum <"$CANDIDATE_SCAFFOLD" | cut -d ' ' -f 1)"
  } >"$OUT/candidate.txt"
  ok "built the candidate, $(sed -n 's/^sha256: //p' "$OUT/candidate.txt")"
}

# candidate_scaffold_load: the guest under way holds this tree's scaffold
# as release INSTALL_VERSION's, and names it the newest, in
# GUEST_RELEASES, root's and readable by every account, before the first
# run.
candidate_scaffold_load() {
  guest_copy_in "$CANDIDATE_SCAFFOLD" cyfr-scaffold.tar.gz || fail "the scaffold was not copied into the guest"
  guest_root "install -d -m 0755 $GUEST_RELEASES/$INSTALL_VERSION &&
    install -m 0644 /home/proof/cyfr-scaffold.tar.gz $GUEST_RELEASES/$INSTALL_VERSION/ && rm /home/proof/cyfr-scaffold.tar.gz &&
    echo $INSTALL_VERSION >$GUEST_RELEASES/latest && chmod 0644 $GUEST_RELEASES/latest" ||
    fail "the scaffold was not put in $GUEST_RELEASES ($GUEST_DIR/root.txt)"
}

# candidate_app_build: the CYFR app's package around that cyfr, built from
# this tree and stamped $INSTALL_VERSION, which clean_install puts in the
# guest beside it, so `cyfr access screen on` finds the app of its release
# installed and fetches none; candidate.txt says so. The build's packages
# are installed first, into this tree's apps/codex/desktop from its lock
# file (npm ci --ignore-scripts, as CI's jobs install them): a fresh
# checkout has none.
CANDIDATE_DEB=""
candidate_app_build() {
  [ -z "$CANDIDATE_DEB" ] || return 0
  step "this tree's CYFR app around that cyfr, stamped $INSTALL_VERSION (stand-in for a signed candidate)"
  proof_fg timeout 300 env -C "$ROOT/apps/codex/desktop" npm ci --ignore-scripts --no-audit --no-fund >"$OUT/candidate-npm.log" 2>&1 ||
    fail "the CYFR app's build packages did not install from its lock file, within 300 s or at all ($OUT/candidate-npm.log)"
  # electron-builder reads the package from its working directory.
  proof_fg timeout 600 env -C "$ROOT/apps/codex/desktop" TMPDIR="$WORK" node scripts/build.mjs --cyfr "$CANDIDATE_BIN" \
    --version "$INSTALL_VERSION" --arch amd64 --out "$WORK/app" >"$OUT/candidate-app.log" 2>&1 ||
    fail "the candidate app did not build, within 600 s or at all ($OUT/candidate-app.log)"
  CANDIDATE_DEB="$WORK/app/cyfr-desktop_${INSTALL_VERSION}_linux_amd64.deb"
  [ -f "$CANDIDATE_DEB" ] || fail "the candidate app's package is not at $CANDIDATE_DEB ($OUT/candidate-app.log)"
  STAND_IN="$STAND_IN; the CYFR app's package is this tree's, around that cyfr, installed before the first run"
  echo "stand-in: the CYFR app's package is this tree's, sha256 $(sha256sum <"$CANDIDATE_DEB" | cut -d ' ' -f 1), installed in the guest before the first run" >>"$OUT/candidate.txt"
  ok "built the candidate app"
}

# This tree's server and Locus images for the guests, which
# scripts/image.sh --undated app and locus build outside the queue before
# the run, their use by this run recorded so the janitor keeps them while
# the run lives; without one the run exits 69, naming its command, and it
# never builds them. candidate_server_load puts them in each guest in
# place of the images the scaffold's docker-compose.yml names, a stand-in
# for a signed candidate's, which candidate.txt and results.txt say, with
# the tree's commit and each image's id.
APP_IMAGE="" APP_IMAGE_ID="" LOCUS_IMAGE="" LOCUS_IMAGE_ID=""
candidate_image() {
  local tag
  tag=$("$ROOT/scripts/image.sh" --undated --tag-only "$1") || fail "scripts/image.sh named no $1 image for this tree"
  if [ "$(docker image inspect -f '{{index .Config.Labels "works.cyfr.image-inputs"}}' "$tag" 2>/dev/null)" != "${tag#*:in-}" ]; then
    echo "install-screen proof: this tree's $1 image $tag is not built; run scripts/image.sh --undated $1 first, outside the queue" >&2
    exit 69
  fi
  "$ROOT/scripts/image.sh" --undated --for "$$" "$1" >/dev/null 2>>"$OUT/candidate-server.log" ||
    fail "the run's use of $tag was not recorded ($OUT/candidate-server.log)"
  printf '%s\n' "$tag"
}
candidate_server_use() {
  step "this tree's server and Locus images, built by scripts/image.sh --undated (stand-in for a signed candidate)"
  APP_IMAGE=$(candidate_image app) || exit $?
  LOCUS_IMAGE=$(candidate_image locus) || exit $?
  APP_IMAGE_ID=$(docker image inspect -f '{{.Id}}' "$APP_IMAGE") || fail "$APP_IMAGE has no id"
  LOCUS_IMAGE_ID=$(docker image inspect -f '{{.Id}}' "$LOCUS_IMAGE") || fail "$LOCUS_IMAGE has no id"
  STAND_IN="$STAND_IN; the stack runs this tree's images $APP_IMAGE and $LOCUS_IMAGE in place of the ones its docker-compose.yml names"
  {
    echo "stand-in: the cyfr service runs $APP_IMAGE, image id $APP_IMAGE_ID, and the Locus services $LOCUS_IMAGE, image id $LOCUS_IMAGE_ID"
    echo "built by scripts/image.sh --undated from $ROOT at $(git -C "$ROOT" rev-parse HEAD)"
  } >>"$OUT/candidate.txt"
  ok "using $APP_IMAGE ($APP_IMAGE_ID) and $LOCUS_IMAGE ($LOCUS_IMAGE_ID)"
}

# aqua_digest DIR: one digest over every file of DIR/aqua, by its path
# and bytes; the guest runs the same line over its own folder.
FOLDER_DIGEST='find aqua -type f | LC_ALL=C sort | xargs -d "\n" sha256sum | sha256sum | cut -d " " -f 1'
aqua_digest() { (cd "$1" && sh -c "$FOLDER_DIGEST"); }

# Loads the server and Locus images into the guest under way, whose
# Docker the first run installed, and points the docker-compose.yml it laid
# down at them: each line naming a cyfr or cyfr-locus image changes, and
# nothing else. cyfr up starts what that file names and pulls nothing the
# host holds. The aqua/ the first run wrote is this tree's seed/aqua, as the
# scaffold ships it.
candidate_server_load() {
  local loaded image id
  docker save "$APP_IMAGE" "$LOCUS_IMAGE" | GUEST_SSH_TIMEOUT=600 guest_ssh_in 'cat >cyfr-candidate.tar' ||
    fail "the server and Locus images were not copied into the guest"
  guest_root 'docker load -i /home/proof/cyfr-candidate.tar; status=$?; rm -f /home/proof/cyfr-candidate.tar; exit $status' ||
    fail "the guest's Docker did not load the server and Locus images ($GUEST_DIR/root.txt)"
  for image in "$APP_IMAGE=$APP_IMAGE_ID" "$LOCUS_IMAGE=$LOCUS_IMAGE_ID"; do
    id=${image#*=} image=${image%%=*}
    loaded=$(guest_root_out "docker image inspect -f '{{.Id}}' $image")
    check "the guest holds this tree's image $image, id $id (it holds ${loaded:-none})" test "$loaded" = "$id"
  done
  guest_ssh "cd ~/cyfr && cp docker-compose.yml ~/docker-compose.scaffold.yml &&
    sed -i -E 's#^([[:space:]]*image:[[:space:]]*)ghcr\.io/cyfrworks/cyfr:[^[:space:]]+#\1$APP_IMAGE#; s#^([[:space:]]*image:[[:space:]]*)ghcr\.io/cyfrworks/cyfr-locus:[^[:space:]]+#\1$LOCUS_IMAGE#' docker-compose.yml
    diff ~/docker-compose.scaffold.yml docker-compose.yml" >"$GUEST_DIR/compose-candidate.diff" 2>&1
  check "docker-compose.yml names this tree's images for cyfr and Locus, its only changed lines, one for each the scaffold names" \
    python3 -I -c '
import re, sys
diff, compose, app, locus = open(sys.argv[1]).read().splitlines(), open(sys.argv[2]).read(), sys.argv[3], sys.argv[4]
named = [m.group(1) for m in re.finditer(r"^\s*image:\s*ghcr\.io/cyfrworks/(cyfr|cyfr-locus):\S+\s*$", compose, re.M)]
old = [l for l in diff if l.startswith("<")]
new = [l for l in diff if l.startswith(">")]
want = [app if n == "cyfr" else locus for n in named]
# The cyfr image runs twice: cyfr and the link service (cyfr-link).
sys.exit(0 if named.count("cyfr") == 2 and named.count("cyfr-locus") >= 1 and len(old) == len(named)
         and [l.split("image:")[1].strip() for l in new] == want else 1)' \
    "$GUEST_DIR/compose-candidate.diff" "$ROOT/docker-compose.yml" "$APP_IMAGE" "$LOCUS_IMAGE"
  check "the guest's aqua/ is this tree's seed/aqua, file for file, as the first run laid it down" \
    test "$(guest_ssh "cd ~/cyfr && $FOLDER_DIGEST")" = "$(aqua_digest "$ROOT/seed")"
}

# The box reads its people's accounts at an account service outside its
# CYFR, as a person's box does: the cyfr.run stand-in
# (tests/registry-stand-in/standin.py), which checks no signature and no
# quota, run in the guest by a root unit of the harness's (proof-standin)
# at https://dir.test, on 0.0.0.0:443 with TLS of its own and this tree's
# account pages, its state kept across the guest's boots. The run's own
# authority, made on this host, issued its certificate. Each side resolves
# and trusts dir.test in its own way:
#   * the guest, where the screen's shell makes the account and the proof
#     reads it: dir.test is 127.0.0.1 in /etc/hosts and the authority is
#     in its system store (account_standin);
#   * the box's CYFR container: an inetrc naming dir.test at Docker's
#     default bridge gateway, that gateway among its private egress
#     targets (account_settings), and the authority loaded into its node
#     after every boot with CYFR up (account_trust).
ACCOUNT_SERVICE=https://dir.test
STANDIN_DIR=/opt/proof-standin
# The box's private address, http://<private name>.localhost:4000, the name
# the tunnel key the first run minted in ~/cyfr/.env gives it
# (apps/codex/internal/link): the home the proof asks what a cookie opens.
# account_settings sets it, once the first run has written .env.
BOX_HOME=""

# box_address: the box's private address, from the public half of the
# tunnel key in its ~/cyfr/.env.
box_address() {
  local public
  public=$(guest_ssh "sed -n 's/^CYFR_LINK_PUBLIC=//p' ~/cyfr/.env" 2>/dev/null) || return 1
  python3 -I -c 'import base64, hashlib, sys
public = bytes.fromhex(sys.argv[1])
if len(public) != 32: sys.exit(1)
print("http://h-%s.localhost:4000" % base64.b32encode(hashlib.sha256(public).digest()).decode().lower()[:16])' "$public"
}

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
  for file in "$ROOT"/apps/cyfr/priv/static/account/*; do
    guest_copy_in "$file" "proof-standin/pages/$(basename "$file")" || fail "the account pages were not copied into the guest"
  done
  printf '%s\n' '[Unit]' "Description=The install-screen proof's account service, dir.test: the cyfr.run stand-in" \
    'After=network.target' '' '[Service]' \
    "ExecStart=/usr/bin/python3 -I $STANDIN_DIR/standin.py --address 0.0.0.0 --port 443 --state /var/lib/proof-standin/state.json --ready-file /run/proof-standin/ready --origin $ACCOUNT_SERVICE --pages $STANDIN_DIR/pages --tls $STANDIN_DIR/cert.pem $STANDIN_DIR/key.pem" \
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

# account_settings: once the first run has written .env, before the start, .env names
# the account service as the directory and the registry, lets the server's
# calls reach Docker's default bridge gateway, where the guest's stand-in
# answers it, and names the inetrc in ~/cyfr/data/proof/ (the data folder
# the stack binds at /app/data) that resolves dir.test there; the
# authority beside it, which account_trust loads.
account_settings() {
  local gateway
  BOX_HOME=$(box_address) || fail "~/cyfr/.env holds no tunnel key the first run minted"
  gateway=$(guest_root_out "docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}'") &&
    [[ "$gateway" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Docker's default bridge in the guest has no IPv4 gateway ($gateway)"
  printf '{host, {%s}, ["dir.test"]}.\n{lookup, [file, native]}.\n' "${gateway//./,}" |
    guest_ssh_in 'mkdir -p ~/cyfr/data/proof && cat >~/cyfr/data/proof/inetrc && cp ~/proof-standin/authority.pem ~/cyfr/data/proof/' ||
    fail "the inetrc and the authority were not put in ~/cyfr/data/proof"
  printf '%s\n' "CYFR_DIRECTORY_URL=$ACCOUNT_SERVICE" "CYFR_REGISTRY_URL=${ACCOUNT_SERVICE#https://}" \
    "CYFR_PRIVATE_EGRESS_TARGETS=locus,$gateway" "ERL_INETRC=/app/data/proof/inetrc" |
    guest_ssh_in 'cd ~/cyfr && sed -i -E "/^(CYFR_REGISTRY_URL|CYFR_DIRECTORY_URL|CYFR_PRIVATE_EGRESS_TARGETS|ERL_INETRC)=/d" .env &&
    { [ -z "$(tail -c 1 .env)" ] || echo; cat; } >>.env' || fail ".env was not given the account service"
  guest_ssh "grep -E '^(CYFR_REGISTRY_URL|CYFR_DIRECTORY_URL|CYFR_PRIVATE_EGRESS_TARGETS|ERL_INETRC)=' ~/cyfr/.env" >"$GUEST_DIR/env-account.txt" 2>&1
  check ".env reads accounts at $ACCOUNT_SERVICE, reached at the guest's Docker bridge gateway $gateway" \
    sh -c 'grep -qx "CYFR_DIRECTORY_URL=$2" "$1" && grep -qx "CYFR_PRIVATE_EGRESS_TARGETS=locus,$3" "$1" && grep -qx ERL_INETRC=/app/data/proof/inetrc "$1"' \
    sh "$GUEST_DIR/env-account.txt" "$ACCOUNT_SERVICE" "$gateway"
}

# link_off: once the first run has written .env, before the start, the box's link is
# off, CYFR_LINK out of .env as `cyfr access link off` leaves it, as the
# update and compose proofs turn it off and for their reason: on, the box
# would reach tailcat.dev and Tailscale's relays every night.
# tests/link-proof proves the link, against a relay of its own.
link_off() {
  guest_ssh "sed -i '/^CYFR_LINK=/d' ~/cyfr/.env" >"$GUEST_DIR/link-off.txt" 2>&1 || fail "the box's link was not turned off ($GUEST_DIR/link-off.txt)"
  check "the box's .env has the link off" guest_ssh "! grep -q '^CYFR_LINK=' ~/cyfr/.env"
}

# account_trust WHEN: the box's CYFR node takes the run's authority as its
# trusted store (`:public_key.cacerts_load/1` over `bin/cyfr rpc`), as an
# operator adds a certificate authority to a node's store, after a boot
# with CYFR up and before anything reads an account: a node's store is
# its memory's, so each start of the container needs it again. A load
# that fails (no file, or none it can read) does not match :ok, so it
# raises and the mark is never printed.
account_trust() {
  guest_root_out "docker exec -u app cyfr /app/bin/cyfr rpc ':ok = :public_key.cacerts_load(\"/app/data/proof/authority.pem\"); IO.puts(\"TRUST=ok\")'" \
    >"$GUEST_DIR/trust-$1.txt" 2>&1
  check "the box's CYFR trusts the run's authority, which issued dir.test's certificate ($1)" grep -qx TRUST=ok "$GUEST_DIR/trust-$1.txt"
}

# account_service WHEN: the account service answers the guest, where the
# screen asks it, at https://dir.test over the guest's trust: its
# directory and its registry that origin, and the policy a new account
# accepts. It waits, within the case's budget, for the unit after a boot.
account_service() {
  local closes
  budget 120 || fail "the case's deadline came before the account service answered"
  closes=$((SECONDS + BUDGET))
  until guest_ssh "curl -sf --max-time 5 $ACCOUNT_SERVICE/account/config.json >/dev/null"; do
    [ "$SECONDS" -lt "$closes" ] || break
    sleep 2
  done
  guest_ssh "curl -sS --max-time 5 $ACCOUNT_SERVICE/account/config.json" >"$GUEST_DIR/account-config-guest-$1.json" 2>&1
  check "the account service answers the guest at $ACCOUNT_SERVICE, where the screen asks it, naming itself and its policy ($1)" \
    python3 -I -c '
import json, sys
o = sys.argv[2]
want = {"directory": o, "registry": o, "policy": {"version": "stand-in-1", "url": o + "/v1/legal/version"}}
sys.exit(0 if json.load(open(sys.argv[1])) == want else 1)' \
    "$GUEST_DIR/account-config-guest-$1.json" "$ACCOUNT_SERVICE"
}

# account_seen WHEN: every request the account service answered since the
# guest first booted it, as its journal has them (the client's address,
# the request line, the status), in GUEST_DIR/standin-WHEN.txt.
account_seen() {
  guest_root_out 'journalctl -u proof-standin --no-pager -o cat' >"$GUEST_DIR/standin-$1.txt" 2>&1
}

# Nothing in the run reaches cyfr.run: before the install script, the
# guest's firewall drops every packet to cyfr.run's addresses, as this
# host resolves them, whether a program on the guest or a container sends
# it, and a unit of the harness's (cyfr-proof-guard) sets the rules again
# at every boot. Their counters say whether anything tried.
#
# Nor does anything learn an address of tailcat.dev, where a link service
# fetches its relays at every start: the box's own link is off (link_off),
# but its second CYFR, ~/setup-here, set up through the app, has its link
# on. The same unit drops every DNS question for that name sent to port
# 53, UDP or TCP, over IPv4 or IPv6, so neither family's address, nor one
# the name answers with later, is ever learnt. Those rules count questions
# for the name: ~/setup-here's link service is expected to ask, so the
# count is read at each guard read, not held at zero.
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
  printf '[Unit]\nDescription=The install-screen proof keeps this guest from cyfr.run and tailcat.dev\nDefaultDependencies=no\nAfter=local-fs.target systemd-modules-load.service\nBefore=network-pre.target docker.service\nWants=network-pre.target\n\n[Service]\nType=oneshot\nRemainAfterExit=yes\n%s\n[Install]\nWantedBy=multi-user.target\n' "$exec" |
    guest_ssh_in 'cat >cyfr-proof-guard.service' || fail "the guard's unit was not copied into the guest"
  guest_root 'install -m 0644 /home/proof/cyfr-proof-guard.service /etc/systemd/system/ && rm -f /home/proof/cyfr-proof-guard.service &&
    systemctl daemon-reload && systemctl enable --now cyfr-proof-guard.service' || fail "the guard was not set ($GUEST_DIR/root.txt)"
  cyfr_run_guarded start
}

# cyfr_run_guarded WHEN [final]: the guard's rules stand, each address's
# two, in GUEST_DIR/cyfr-run-guard-WHEN.txt with their counters, and the
# eight for tailcat.dev, in GUEST_DIR/link-guard-WHEN.txt with theirs,
# whose sum, the questions for the name dropped since the last boot, the
# check names; with final, the cyfr.run counters since the last boot say
# nothing tried.
cyfr_run_guarded() {
  local file="$GUEST_DIR/cyfr-run-guard-$1.txt" link="$GUEST_DIR/link-guard-$1.txt" tried asked
  guest_root_out 'iptables -w -t raw -L -v -n -x' >"$file"
  check "the guest drops every packet to cyfr.run, $CYFR_RUN_ADDRESSES($1)" \
    sh -c 'for a in $2; do [ "$(grep cyfr-proof-guard "$1" | grep -c " $a ")" = 2 ] || exit 1; done' sh "$file" "$CYFR_RUN_ADDRESSES"
  guest_root_out 'iptables -w -t raw -L -v -n -x && ip6tables -w -t raw -L -v -n -x' >"$link"
  asked=$(awk '/cyfr-proof-link-guard/ { n += $1 } END { print n + 0 }' "$link")
  check "the guest drops every DNS question for tailcat.dev, over IPv4 and IPv6 ($asked dropped since its last boot)($1)" \
    sh -c '[ "$(grep -c cyfr-proof-link-guard "$1")" = 8 ]' sh "$link"
  [ "${2:-}" = final ] || return 0
  tried=$(awk '/cyfr-proof-guard/ { n += $1 } END { print n + 0 }' "$file")
  check "nothing on the guest sent a packet to cyfr.run since its last boot ($tried dropped)" test "$tried" = 0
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

# box_helpers copies box.py into the guest (tests/install-screen-proof/
# box.py) and gives root its own copy, which observe_start runs: as root,
# a unit of its own recording each request head the guest's loopback
# carries to CYFR and to the screen's shell in OBSERVED, root's alone,
# from each boot on. The record holds the screen's session cookies and
# never leaves the guest; the evidence holds their digests.
OBSERVED=/root/proof-observe.jsonl
box_helpers() {
  guest_copy_in "$HERE/box.py" box.py || fail "box.py was not copied into the guest"
  guest_root 'install -m 0700 /home/proof/box.py /root/box.py' || fail "box.py was not given to root ($GUEST_DIR/root.txt)"
  observe_start
}
observe_start() {
  guest_root "systemctl reset-failed proof-observe 2>/dev/null; systemd-run --unit=proof-observe --collect python3 -I /root/box.py observe $OBSERVED" ||
    fail "the request heads are not observed ($GUEST_DIR/root.txt)"
}

# screen_cookie NAME: the session cookie the screen last sent CYFR, once it
# is one no earlier capture held, kept in the guest's
# ~/proof-cookies/NAME.header, mode 600, and never in the evidence, which
# records its digest in GUEST_DIR/cookies.txt, as COOKIE_DIGEST[NAME]
# holds it; answers 1 within 90 s without one, holding none.
declare -A COOKIE_DIGEST=()
COOKIE_SEEN=""
screen_cookie() {
  local closes digest
  unset "COOKIE_DIGEST[$1]"
  budget 90 || return 1
  closes=$((SECONDS + BUDGET))
  while :; do
    digest=$(guest_root_out "install -d -m 700 -o proof -g proof /home/proof/proof-cookies &&
      python3 -I /root/box.py header $OBSERVED 0 /home/proof/proof-cookies/$1.header &&
      chown proof:proof /home/proof/proof-cookies/$1.header")
    case "$COOKIE_SEEN " in
      *" $digest "*) ;;
      *) if [ -n "$digest" ]; then
           COOKIE_SEEN="$COOKIE_SEEN $digest" COOKIE_DIGEST[$1]=$digest
           printf '%s %s\n' "$1" "$digest" >>"$GUEST_DIR/cookies.txt"
           return 0
         fi ;;
    esac
    if [ "$SECONDS" -ge "$closes" ]; then
      guest_ssh "rm -f ~/proof-cookies/$1.header" || true
      return 1
    fi
    sleep 5
  done
}

# cookie_answer NAME: how the home answers the cookie NAME on a page that
# needs a session: "in" when it serves it (200, or a redirect elsewhere
# than the sign-in page), "out" when it sends it to sign in, then the
# status and the redirect, each answer a line of GUEST_DIR/cookie-NAME.txt
# with this host's time.
cookie_answer() {
  local got
  got=$(guest_ssh "curl -s -o /dev/null --max-time 10 -w '%{http_code} %{redirect_url}' -H @\$HOME/proof-cookies/$1.header $BOX_HOME/chat" 2>&1)
  printf '%s %s\n' "$(date -u +%T)" "$got" >>"$GUEST_DIR/cookie-$1.txt"
  case $got in
    200* | 30[1237]\ *) case $got in *"/login"*) echo "out $got" ;; *) echo "in $got" ;; esac ;;
    401* | 403*) echo "out $got" ;;
    *) echo "unknown $got" ;;
  esac
}

# uncaptured NAME: " (no cookie was captured)" when screen_cookie NAME
# captured none, which a check's name then says in place of a reading of
# a cookie that does not exist; nothing otherwise.
uncaptured() { [ -n "${COOKIE_DIGEST[$1]:-}" ] || printf ' (no cookie was captured)'; }

# took_said NAME TOOK MOST: what a check reading the cookie NAME saw: "in
# TOOK s", "in more than MOST s", or that no cookie was captured.
took_said() {
  if [ -z "${COOKIE_DIGEST[$1]:-}" ]; then printf 'no cookie was captured'
  else printf 'in %s s' "${2:-more than $3}"; fi
}

# cookie_out_within NAME SECONDS: the seconds until the home sends the
# cookie NAME to sign in, read each 5 s, or nothing when it serves it
# still after SECONDS.
cookie_out_within() {
  local start=$SECONDS closes
  budget "$2" || return 0
  closes=$((SECONDS + BUDGET))
  while :; do
    case $(cookie_answer "$1") in out*) echo $((SECONDS - start)); return 0 ;; esac
    [ "$SECONDS" -lt "$closes" ] || return 0
    sleep 5
  done
}

# guest_chord KEY...: the keys, by QMP qcode, pressed together.
guest_chord() {
  local keys="" k
  for k in "$@"; do keys+="${keys:+, }{\"type\": \"qcode\", \"data\": \"$k\"}"; done
  guest_qmp send-key "{\"keys\": [$keys]}" >/dev/null
}

# The screen as a person at the box meets it (guest/screen.py): what its
# display shows, read by tesseract on a screendump, and presses of the
# guest's USB tablet there.
screen_read() { proof_fg timeout 180 docker exec "$GUEST" python3 /proof/screen.py "$PROOF_QMP_SOCKET" "$@"; }

# screen_press TEXT [last]: TEXT pressed where the display shows it; each
# press, and each miss with the words read then, is a line of
# GUEST_DIR/screen-press.txt, and each miss a picture of the display,
# screen-missed-N.png, named there.
MISSES=0
screen_press() {
  local at
  if at=$(screen_read press "$@" 2>>"$GUEST_DIR/screen-press.txt"); then
    printf '%s pressed %s at %s\n' "$(date -u +%T)" "$1" "$at" >>"$GUEST_DIR/screen-press.txt"
    return 0
  fi
  screen_missed "$1"
  return 1
}
screen_missed() {
  local picture
  MISSES=$((MISSES + 1))
  picture=screen-missed-$MISSES.png
  guest_screenshot "$picture" || picture="no picture: the screendump failed"
  { printf '%s missed %s (%s); the display read:\n' "$(date -u +%T)" "$1" "$picture"; screen_read words; } >>"$GUEST_DIR/screen-press.txt" 2>&1
}

# screen_shows TEXT SECONDS: whether the display shows TEXT within SECONDS.
screen_shows() {
  local closes
  budget "$2" || return 1
  closes=$((SECONDS + BUDGET))
  until screen_read shows "$1"; do
    [ "$SECONDS" -lt "$closes" ] || return 1
    sleep 2
  done
}

# screen_shows_not TEXT SECONDS: whether the display stops showing TEXT
# within SECONDS, as a read that worked found it (screen.py exits 2 on a
# failed one).
screen_shows_not() {
  local closes status
  budget "$2" || return 1
  closes=$((SECONDS + BUDGET))
  while :; do
    status=0
    screen_read shows "$1" || status=$?
    [ "$status" != 1 ] || return 0
    [ "$status" = 0 ] && [ "$SECONDS" -lt "$closes" ] || return 1
    sleep 2
  done
}

# screen_to_lock SECONDS: Prism's Lock, on Settings' first screen, read
# within SECONDS. The desktop names no page and its search does: Ctrl+Shift+K,
# Settings typed, and Enter, which opens the first result, the page named.
screen_to_lock() {
  guest_chord ctrl shift k || return 1
  sleep 3
  printf 'Settings\n' | guest_keys || return 1
  screen_shows Lock "$1"
}

# screen_reaches_lock SECONDS: the same, asked again until Lock is read or
# SECONDS are gone, for a Prism that is still opening: keys sent before it
# has drawn reach nothing.
screen_reaches_lock() {
  local closes
  budget "$1" || return 1
  closes=$((SECONDS + BUDGET))
  until screen_to_lock 10; do
    [ "$SECONDS" -lt "$closes" ] || return 1
    guest_chord esc || return 1
  done
}

# screen_tap CHARACTERS: CHARACTERS tapped on the on-screen keyboard's
# keys, read from the display, a newline its Enter; a miss is recorded as
# screen_press's are.
screen_tap() { screen_read tap "$1" 2>>"$GUEST_DIR/screen-press.txt" || { screen_missed "a key of the keyboard"; return 1; }; }

# The boot's journal and apt's history, read once nothing else is to be
# observed: reading the system journal takes root, so this is the run's
# one elevation outside the terminal, its password on sudo's standard
# input.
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
