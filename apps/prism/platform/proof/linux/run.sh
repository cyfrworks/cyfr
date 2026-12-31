#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Holds what prism-platform brings on Linux to the services of a desktop: the
# login manager, the keyring and polkit of the Dockerfile beside this, in a
# container that has nothing of this machine's but its processors.
#
# The container's systemd keeps the container's own cgroups, for which it may
# mount. The machine's switch for sleep and its terminals are laid over, so
# that nothing asked in there is asked of this machine.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
prism="$(cd "$here/../../.." && pwd)"
name="cyfr-prism-platform-$$"
work="$(mktemp -d)"
trap 'docker rm --force "$name" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

cargo build --manifest-path "$prism/Cargo.toml" --locked -p prism-platform --example linux-proof
install -m 0755 "${CARGO_TARGET_DIR:-$prism/target}/debug/examples/linux-proof" "$work/linux-proof"
# By its own id: a name would be another checkout's too.
image="$(docker build --quiet "$here")"

mkdir "$work/no-terminals"
echo 'freeze mem' >"$work/sleeps"
docker run --detach --name "$name" --user root --memory 2g --pids-limit 800 \
  --cap-add SYS_ADMIN --security-opt apparmor=unconfined --security-opt seccomp=unconfined \
  --cgroupns private --tmpfs /run --tmpfs /tmp --env container=docker \
  --volume "$work/sleeps:/sys/power/state" \
  --volume "$work/no-terminals:/sys/devices/virtual/tty:ro" \
  --volume "$work/linux-proof:/linux-proof:ro" \
  --volume "$prism/platform/src/linux/run.cyfr.app.policy:/usr/share/polkit-1/actions/run.cyfr.app.policy:ro" \
  "$image" >/dev/null
docker exec "$name" timeout 30 sh -c \
  'until systemctl is-system-running --wait 2>/dev/null; do sleep 0.1; done' >/dev/null
if ! docker exec "$name" /seated.sh /linux-proof; then
  docker exec "$name" journalctl --no-pager --lines 30 --identifier systemd-logind --identifier gnome-keyring-daemon --identifier polkitd
  exit 1
fi
