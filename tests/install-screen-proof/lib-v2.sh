# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# The install proof's helpers for a CYFR of V2, sourced by run-v2.sh after
# lib.sh, whose guest, SSH and pane functions it goes by. It defines four of
# them again: pane_save, which keeps no setup link's token, guest_screenshot,
# which takes no picture while one is on the display, observe_start, which
# records nothing, and candidate_build, this tree's command line, scaffold and
# manifest of V2. Around the stack:
# candidate_images_use once per run, this tree's two images; per guest
# candidate_release_load, candidate_images_load, standin_plain, which has the
# account directory's stand-in answer this machine too, home_settings, which
# has the guest's home read accounts there, and guest_forward. The V1 walk
# reads none of it.
#
# It reads what lib.sh reads, and CYFRD_IMAGE: an image of this tree's
# Dockerfile.cyfrd, which run-v2.sh takes from RELEASE_BOOT_IMAGE.

# shellcheck source=../lib/candidate-release.sh
. "$ROOT/tests/lib/candidate-release.sh"
# shellcheck source=printed-v2.sh
. "$HERE/printed-v2.sh"
# shellcheck source=../../scripts/lib/run-names.sh
. "$ROOT/scripts/lib/run-names.sh"

# The home's address on the guest, and what the guest's compose project, its
# folder's name, calls it (apps/codex/internal/access, privateAddress).
HOME_AT=http://localhost:4000
HOME_CONTAINER=cyfr-cyfrd-1
# Where the stand-in answers without TLS, on the guest's own loopback.
STANDIN_PLAIN_PORT=8080

pane_save() { pane_capture 2>&1 | links_redacted >"$GUEST_DIR/$1"; }

# LINK_SHOWN is set while the display may show a setup link.
LINK_SHOWN=""
# lib.sh's own, by another name.
eval "$(declare -f guest_screenshot | sed '1s/^guest_screenshot/guest_picture/')"
guest_screenshot() {
  [ -z "$LINK_SHOWN" ] || { echo "no picture $1: a setup link is on the display" >&2; return 1; }
  guest_picture "$1"
}

# run.sh's guest_reboot has the screen's request heads recorded from each boot
# on, and this guest has no screen.
observe_start() { :; }

# The two images the guest's home runs: CYFRD_IMAGE, and this tree's Locus
# image as V1's walk has it (candidate_image, lib.sh). Each is known by the
# digest the image store names it by, which the guest's store then has too.
CYFRD_IMAGE="${CYFRD_IMAGE:-}" CYFRD_DIGEST="" LOCUS_DIGEST="" SCHEMA=""
candidate_images_use() {
  step "this tree's images: Dockerfile.cyfrd's, and Locus's by scripts/image.sh --undated (stand-in for a signed candidate)"
  CYFRD_DIGEST=$(store_digest "$CYFRD_IMAGE") || exit 1
  LOCUS_IMAGE=$(candidate_image locus) || exit $?
  LOCUS_DIGEST=$(store_digest "$LOCUS_IMAGE") || exit 1
  SCHEMA=$(release_schema "$CYFRD_IMAGE") || exit 1
  ok "using $CYFRD_IMAGE ($CYFRD_DIGEST) and $LOCUS_IMAGE ($LOCUS_DIGEST)"
}

# This tree's release for the guests, stamped as the published release
# INSTALL_VERSION and made as a release of V2 is: the scaffold, which names
# the two images by their digests, and its manifest. The command line reads
# them from GUEST_RELEASES on the guest, unsigned (apps/codex/cmd/release_proof.go).
CANDIDATE_MANIFEST=""
candidate_build() {
  step "this tree's cyfr of V2 for linux/amd64, its scaffold and its manifest, stamped $INSTALL_VERSION (stand-in for a signed candidate)"
  CANDIDATE_BIN="$WORK/cyfr" CANDIDATE_SCAFFOLD="$WORK/cyfr-scaffold.tar.gz" CANDIDATE_MANIFEST="$WORK/release.json"
  GOOS=linux GOARCH=amd64 proof_fg release_cli "$ROOT/apps/codex" "$INSTALL_VERSION" "$GUEST_RELEASES" "$CANDIDATE_BIN" >"$OUT/candidate-build.log" 2>&1 ||
    fail "the candidate did not build ($OUT/candidate-build.log)"
  "$ROOT/scripts/v2/release/scaffold.sh" "$CANDIDATE_SCAFFOLD" "$INSTALL_VERSION" "$CYFRD_DIGEST" "$LOCUS_DIGEST" >>"$OUT/candidate-build.log" 2>&1 ||
    fail "this tree's scaffold was not packed ($OUT/candidate-build.log)"
  # The run builds no enterprise image, and no step here reads its digest.
  "$ROOT/scripts/v2/release/manifest.sh" "$CANDIDATE_SCAFFOLD" "$INSTALL_VERSION" "$CYFRD_DIGEST" "$NO_ENTERPRISE_IMAGE" "$LOCUS_DIGEST" "$SCHEMA" \
    >"$CANDIDATE_MANIFEST" 2>>"$OUT/candidate-build.log" || fail "this tree's release.json was not written ($OUT/candidate-build.log)"
  STAND_IN="stand-in: after the installer ran, cyfr is this tree's of V2, built here with the releaseproof tag and stamped $INSTALL_VERSION, not a signed release's delivery; its first run lays down this tree's scaffold from $GUEST_RELEASES, unsigned, whose images are $CYFRD_IMAGE and $LOCUS_IMAGE, loaded into the guest"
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

# The guest under way holds this tree's release: lib.sh's scaffold and newest
# version, and its manifest beside them.
candidate_release_load() {
  candidate_scaffold_load
  guest_copy_in "$CANDIDATE_MANIFEST" release.json &&
    guest_root "install -m 0644 /home/proof/release.json $GUEST_RELEASES/$INSTALL_VERSION/ && rm /home/proof/release.json" ||
    fail "the manifest was not put in $GUEST_RELEASES ($GUEST_DIR/root.txt)"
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

# The stand-in account_standin started (lib.sh) answers on the guest's own
# loopback without TLS too, which is how this machine writes an account to it
# (tests/lib/accounts.mjs); the guest and its home read it at
# https://dir.test alone.
standin_plain() {
  printf '%s\n' '[Service]' 'ExecStart=' \
    "ExecStart=/usr/bin/python3 -I $STANDIN_DIR/standin.py --address 127.0.0.1 --port $STANDIN_PLAIN_PORT --also-tls 0.0.0.0:443 $STANDIN_DIR/cert.pem $STANDIN_DIR/key.pem --state /var/lib/proof-standin/state.json --ready-file /run/proof-standin/ready --origin $ACCOUNT_SERVICE --pages $STANDIN_DIR/pages" |
    guest_ssh_in 'cat >proof-standin.conf' || fail "the account service's second listener was not copied into the guest"
  guest_root 'install -D -m 0644 /home/proof/proof-standin.conf /etc/systemd/system/proof-standin.service.d/plain.conf && rm /home/proof/proof-standin.conf &&
    systemctl daemon-reload && systemctl restart proof-standin.service' || fail "the account service did not start again ($GUEST_DIR/root.txt)"
}

# The guest's home reads its people's accounts at the stand-in, as an operator
# has it read an account service of their own (deploy/v2/.env.example):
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

# guest_forward PORT: a port of this machine's loopback that is the guest's
# loopback's PORT while the run's SSH connection stands, in FORWARDED.
FORWARDED=""
guest_forward() {
  FORWARDED=$(run_names_free_port) || fail "no port of this machine for the guest's $1"
  timeout 30 ssh -F /dev/null -o "ControlPath=$WORK/ssh-$GUEST_PART" -O forward -L "127.0.0.1:$FORWARDED:127.0.0.1:$1" "$PROOF_USER@guest" >/dev/null 2>"$WORK/forward.err" ||
    fail "the guest's port $1 was not forwarded to this machine: $(cat "$WORK/forward.err")"
}

# home_answers: whether the guest's home serves its screen at its address, as
# scripts/v2/release/smoke.sh reads it.
home_answers() { guest_ssh "curl -sf --max-time 5 $HOME_AT/ | grep -q '/_k/[0-9a-f]*\.js'"; }

# home_runs [RECORD]: whether the services that run are those of a home reached
# from this computer alone, its link off, within a minute, named in
# GUEST_DIR/RECORD (runs.txt): the teller ends and starts again when it has had
# nothing to do.
home_runs() {
  guest_root_out "for n in \$(seq 1 30); do
      runs=\$(docker ps --filter label=com.docker.compose.project=cyfr --format '{{.Label \"com.docker.compose.service\"}}' | sort | paste -sd ' ')
      [ \"\$runs\" != 'cyfrd locus locus-guard teller' ] || exit 0
      sleep 2
    done
    echo \"\$runs\"
    exit 1" >"$GUEST_DIR/${1:-runs.txt}"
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

# What an uninstall is to leave as it is, read as root: CYFR's folder and each
# of its volumes, every entry's kind, size, mode, owner and link, and every
# file's digest.
left_as_it_is() {
  guest_root_out '
    set -eu
    for of in /home/proof/cyfr $(docker volume ls -q --filter label=com.docker.compose.project=cyfr | sort | xargs -r docker volume inspect -f "{{.Mountpoint}}"); do
      echo "$of:"
      cd "$of"
      find . -printf "%p %y %s %m %U:%G %l\n" | LC_ALL=C sort
      find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
    done'
}
