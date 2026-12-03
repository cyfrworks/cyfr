# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# MinIO backs the :s3_integration suites; each runs only when selected.
# A case tagged :linux reads this OS process's descriptors from /proc.
ExUnit.configure(
  exclude: [:s3_integration] ++ if(:os.type() == {:unix, :linux}, do: [], else: [:linux])
)

# The cap port every capped write asks. Nothing above this app implements
# it here, so the suite installs its own admitting double — the ceilings
# are the tenancy domain's, and a case about a refusal needs that domain.
#
# Only when nothing has installed one, exactly as the locators
# (`Arca.Test.SuiteBoot`). The port is one process-wide term and this file
# can run in the same VM as another app's suite, where `Cyfr.Application`
# has already installed the real implementation: replacing it with the
# double would admit the writes the cap refusals under
# `apps/cyfr/test/arca` expect refused.
try do
  Prima.Caps.impl!()
rescue
  Prima.Caps.NotInstalledError -> Prima.Caps.install!(Arca.Test.Caps)
end

# The boot identity, the storage roots, the schema check, the sandbox mode
# and the seeded athanors, as every database app's suite has them.
Arca.Test.SuiteBoot.boot!(seed: &Arca.Test.Actor.seed_athanors!/1, stand_ins: true)

ExUnit.start(assert_receive_timeout: Prima.Test.Wait.receive_ms())
