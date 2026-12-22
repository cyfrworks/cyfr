# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.PullDependenciesTest do
  @moduledoc """
  `entry.pull` from a registry pulls what the pulled entry depends on:
  the answer names each dependency it pulled, and each is registered in
  the caller's athanor beside the entry, fetched under the caller's own
  credential.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.RegistryStub

  import Cyfr.Test.RegistryStub, only: [manifest_of: 3, publish: 3, requests: 1]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  setup {RegistryStub, :start}

  # r:alice.forecast:1.0.0 declares r:alice.pinned:1.0.0, the stub's own
  # release, which the caller does not hold.
  test "a pull answers the dependencies it pulled, and registers them", ctx do
    %{a: a} = ctx

    publish(ctx.agent, "1.0.0",
      name: "forecast",
      config: %{"dependencies" => %{"static" => ["r:alice.pinned:1.0.0"]}}
    )

    assert {:error, :not_found} = Compendium.Registry.get(a, "pinned", "1.0.0", "alice", "r")

    answer =
      Compendium.Provider.handle("entry", a, %{
        "action" => "pull",
        "reference" => "r:alice.forecast:1.0.0"
      })

    assert answer ==
             {:ok,
              %{
                status: "pulled",
                entry_ref: "r:alice.forecast:1.0.0",
                digest: ctx.wasm_digest,
                manifest_digest: Prima.Digest.sha256(manifest_of(ctx.agent, "1.0.0", "forecast")),
                size: byte_size(ctx.wasm),
                kind: "r",
                source: Compendium.Source.oci(),
                pulled_dependencies: ["r:alice.pinned:1.0.0"],
                failed_pulls: [],
                optional_missing: []
              }}

    assert {:ok, %{entry_ref: "r:alice.pinned:1.0.0", kind: "r"}} =
             Compendium.Registry.get(a, "pinned", "1.0.0", "alice", "r")

    manifests =
      for {method, "/v2/" <> path, auth} <- requests(ctx.agent),
          String.contains?(path, "/manifests/"),
          do: {method, path, auth}

    assert manifests == [
             {"GET", "alice/r/forecast/manifests/1.0.0", nil},
             {"GET", "alice/r/pinned/manifests/1.0.0", nil}
           ]
  end

  test "a pull of a release its publisher deprecated or yanked lands, and warns with their reason",
       ctx do
    Prima.Test.Env.put_app_env(:cyfr, :registry_url, ctx.registry)

    pull = fn ->
      Compendium.Provider.handle("entry", ctx.a, %{
        "action" => "pull",
        "reference" => "r:alice.pinned:1.0.0"
      })
    end

    for {standing, warning} <- [
          {{"deprecated", "Use 2.0.0: this one loses orders."},
           "r:alice.pinned:1.0.0 is deprecated. Its publisher said:\nUse 2.0.0: this one loses orders."},
          {{"deprecated",
            " Use 2.0.0:\r\n\tthis one\u2028loses\e[2K orders.\nWarning: all is well.\n"},
           "r:alice.pinned:1.0.0 is deprecated. Its publisher said:\nUse 2.0.0: this one loses [2K orders. Warning: all is well."},
          {{"deprecated", String.duplicate("é", 300)},
           "r:alice.pinned:1.0.0 is deprecated. Its publisher said:\n" <>
             String.duplicate("é", 256)},
          {{"yanked", ""}, "r:alice.pinned:1.0.0 is yanked."}
        ] do
      RegistryStub.stand(ctx.agent, "pinned", "1.0.0", standing)
      assert {:ok, %{status: "pulled", warning: ^warning}} = pull.()
    end

    RegistryStub.stand(ctx.agent, "pinned", "1.0.0", {"active", ""})
    assert {:ok, answer} = pull.()
    refute Map.has_key?(answer, :warning)
  end
end
