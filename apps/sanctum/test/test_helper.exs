# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# The cap port every capped write asks. In an umbrella run the host's boot
# (`Cyfr.Application`) installed it before this file runs; Sanctum's own
# build has no host, so the suite installs the one implementation itself,
# before the first test that writes a tenant byte — only when nothing has,
# as arca's suite does.
try do
  Prima.Caps.impl!()
rescue
  Prima.Caps.NotInstalledError -> Prima.Caps.install!(Sanctum.Tenancy.Caps)
end

# The entry-facts port, which every sign-in asks to fill the person's
# athanor. Sanctum's own build has no Compendium, so the suite
# installs one that fills nothing (`Sanctum.Test.Entries`) where no
# boot installed the host's.
Sanctum.Test.Entries.install!()

# The platform settings Sanctum reads (the caps, the session idle timeout,
# the webhook skew window). The host installs every setting's declaration
# at its boot, which an umbrella run has done and Sanctum's own build has
# not: the suite keeps a boot's declaration and installs these defaults
# where there is none (`Sanctum.Test.Settings.install!/0`).
Sanctum.Test.Settings.install!()

# The operation table, whose words label what a confirmation shows. The host
# loads it at its boot, which an umbrella run has done; Sanctum's own build
# configures no provider, so there the suite configures every one Sanctum
# itself holds and loads those: a confirmation reads here as it does in CYFR.
try do
  Sanctum.Catalog.operations()
rescue
  Sanctum.Catalog.NotLoadedError ->
    providers =
      for module <- Application.spec(:sanctum, :modules),
          Code.ensure_loaded?(module),
          Prima.Provider in Keyword.get(module.module_info(:attributes), :behaviour, []),
          do: module

    Application.put_env(:sanctum, :tool_providers, providers)
    Sanctum.Catalog.load!()
end

# The one redaction vocabulary, which the host feeds Phoenix at boot.
# Sanctum's own build boots no host, so the suite does what the boot does,
# before any test reads a filtered parameter; in an umbrella run it puts
# the same value back.
Application.put_env(:phoenix, :filter_parameters, Prima.Sanitizer.filter_parameters())

# The boot identity, the storage roots, the schema check, the sandbox mode
# and the seeded athanors, as every database app's suite has them.
Arca.Test.SuiteBoot.boot!(seed: &Sanctum.TestContext.seed_athanors!/1, stand_ins: true)

# The suite CYFR's values, handed to Sanctum as its owner hands them at
# opening: its addresses, exposure, keyring and setup token.
Sanctum.TestContext.open_values!(Arca.Test.SuiteBoot.instance())

ExUnit.start(assert_receive_timeout: Prima.Test.Wait.receive_ms())
