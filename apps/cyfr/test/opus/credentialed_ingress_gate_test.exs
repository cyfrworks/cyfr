# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.CredentialedIngressGateTest do
  @moduledoc """
  Verifies that every classified ingress roots its run through
  `Opus.run_root`, so the run is admitted on its reagent's manifest
  (`Opus.Admission.root/3`) and holds a credential only through a need
  that manifest declares, at the guarded call that asks its line.
  Cyfr.IngressInventoryTest checks the roster for complete ingress
  coverage.
  """

  use ExUnit.Case, async: false

  describe "per-ingress routing" do
    # Every tincture surface shares the :tincture flag — one ingress,
    # three transports, one implementation (`Opus.Tincture.invoke/2`,
    # behind the declared `tincture` operation), so one row here.
    @ingresses [
      {:mcp, "apps/cyfr/lib/opus/provider.ex"},
      {:cron, "apps/cyfr/lib/opus/schedules/scheduler.ex"},
      {:webhook, "apps/cyfr/lib/emissary/web/controllers/webhook_controller.ex"},
      {:tincture, "apps/cyfr/lib/opus/tincture.ex"},
      {:feed, "apps/cyfr/lib/opus/feeds.ex"}
    ]

    test "each ingress routes through the chain" do
      root = Path.expand("../../../..", __DIR__)

      for {_ingress, path} <- @ingresses do
        source = File.read!(Path.join(root, path))

        assert String.contains?(source, "Opus.run_root"),
               "#{path} does not route through the chain"
      end
    end
  end
end
