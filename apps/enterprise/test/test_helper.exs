# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

# The platform settings the host's boot installed, with the suite's own
# values over the roster's defaults, as the core's suite has them: a
# hosted CYFR's opening reads them.
Cyfr.Test.Settings.install!()

# The storage roots, the schema check, the sandbox mode and the seeded
# athanors of the suite's CYFR, as every database app's suite has them.
Arca.Test.SuiteBoot.boot!(seed: &Sanctum.TestContext.seed_athanors!/1)

ExUnit.start(assert_receive_timeout: Prima.Test.Wait.receive_ms())
