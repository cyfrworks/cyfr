# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# The validator `Prima.Wasm` checks reagents with, as the applications
# that admit or compile reagents install it when they start.
:ok = Prima.ReagentFeatures.install!()

ExUnit.start(assert_receive_timeout: Prima.Test.Wait.receive_ms())
