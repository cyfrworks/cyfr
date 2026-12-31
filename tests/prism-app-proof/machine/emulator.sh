#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
#   tests/prism-app-proof/machine/emulator.sh
#
# Sets up QEMU, in which machine.mjs runs the proof's homes, on one of GitHub's
# Macs or Windows: from Homebrew, or by the installer that QEMU's own maintainer
# for Windows makes for each processor, held to its digest.
set -euo pipefail
retry="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/scripts/ci/retry.sh"
if [ "$(uname -s)" = Darwin ]; then
  HOMEBREW_NO_INSTALL_CLEANUP=1 exec "$retry" brew install --quiet qemu
fi
case $(node -p process.arch) in
  x64)
    installer=w64/2026/qemu-w64-setup-20261218.exe
    sha512=ce9e978ccf715a9cb987c7097ce7e99eb60567af771672eb215895943e89e3e0fa86dafa21394cd4dcfcb9b3f796515c43daa3dd1bef8983917bcc0466a6d2c8
    ;;
  arm64)
    installer=aarch64/2026/qemu-arm-setup-20261218.exe
    sha512=99186d68e96f8924fcab15f33695ba87e2fa3eee0b4e9f9cf1be8e89b81650dfb823aad302e3764e606d490b5a3e2802b8290ca6825c46845b50a9f054b967da
    ;;
esac
"$retry" curl -sSfL -o "$RUNNER_TEMP/qemu.exe" "https://qemu.weilnetz.de/$installer"
sha512sum --check <<<"$sha512 *$RUNNER_TEMP/qemu.exe"
# Git's shell would take /S for a path of its own.
MSYS2_ARG_CONV_EXCL='*' "$RUNNER_TEMP/qemu.exe" /S
echo 'C:\Program Files\qemu' >>"$GITHUB_PATH"
