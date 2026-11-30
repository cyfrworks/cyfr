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

  import Cyfr.Test.RegistryStub, only: [allow: 2, manifest_of: 3, publish: 3, requests: 1]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  setup {RegistryStub, :start}

  # r:alice.forecast:1.0.0 declares r:alice.pinned:1.0.0, the stub's own
  # release, which the caller does not hold.
  test "a pull answers the dependencies it pulled, and registers them", ctx do
    %{a: a} = ctx
    allow(ctx.agent, ["Bearer tok_a"])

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
             {"GET", "alice/r/forecast/manifests/1.0.0", "Bearer tok_a"},
             {"GET", "alice/r/pinned/manifests/1.0.0", "Bearer tok_a"}
           ]
  end
end
