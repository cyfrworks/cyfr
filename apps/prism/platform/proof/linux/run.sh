#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Holds what the app does on Linux to the services of a desktop, in a container
# that has nothing of this machine's but its processors: run.sh platform|sandbox
#
#   platform  what prism-platform brings, against the login manager, the
#             keyring and polkit (main.rs)
#   sandbox   that the app opens each page shut in, and none otherwise
#             (sandbox.sh). It embeds web/prism/native, which has to be built.
#
# The container's systemd keeps the container's own cgroups, for which it may
# mount. The machine's switch for sleep and its terminals are laid over, so
# that nothing asked in there is asked of this machine.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
prism="$(cd "$here/../../.." && pwd)"
case "${1:-}" in
  platform)
    stage=desktop
    build=(-p prism-platform --example linux-proof)
    built=examples/linux-proof
    program=/linux-proof
    proof=(/seated.sh /linux-proof)
    ;;
  sandbox)
    stage=app
    build=(-p prism)
    built=prism
    program=/usr/bin/prism
    proof=(/sandbox.sh)
    ;;
  *)
    echo "usage: $0 platform|sandbox" >&2
    exit 64
    ;;
esac
name="${PROOF_RUN_PREFIX:-}cyfr-prism-$1-$$"
work="$(mktemp -d)"
trap 'docker rm --force "$name" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

app=$(jq -er .identifier "$prism/shell/tauri.conf.json")
sed "s/@APP@/$app/g" "$prism/platform/src/linux/sign.policy" >"$work/policy"
chmod 0644 "$work/policy"
cargo build --manifest-path "$prism/Cargo.toml" --locked "${build[@]}"
install -m 0755 "${CARGO_TARGET_DIR:-$prism/target}/debug/$built" "$work/program"
# By its own id: a name would be another checkout's too.
image="$(docker build --quiet --target "$stage" "$here")"

mkdir "$work/no-terminals"
echo 'freeze mem' >"$work/sleeps"
docker run --detach --name "$name" --user root --memory 4g --pids-limit 1500 --shm-size 512m \
  --cap-add SYS_ADMIN --cap-add NET_ADMIN \
  --security-opt apparmor=unconfined --security-opt seccomp=unconfined --security-opt systempaths=unconfined \
  --cgroupns private --tmpfs /run --tmpfs /tmp --env container=docker \
  --volume "$work/sleeps:/sys/power/state" \
  --volume "$work/no-terminals:/sys/devices/virtual/tty:ro" \
  --volume "$work/program:$program:ro" \
  --volume "$work/policy:/usr/share/polkit-1/actions/$app.policy:ro" \
  "$image" >/dev/null
docker exec "$name" timeout 30 sh -c \
  'until systemctl is-system-running --wait 2>/dev/null; do sleep 0.1; done' >/dev/null
if ! docker exec "$name" "${proof[@]}"; then
  docker exec "$name" journalctl --no-pager --lines 30 --identifier systemd-logind --identifier gnome-keyring-daemon --identifier polkitd
  exit 1
fi
