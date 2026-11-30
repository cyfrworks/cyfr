# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Test.ComponentHelpers do
  @moduledoc false

  @doc """
  Registers a test entry's row with the given manifest, `kind` its letter
  (`"r"` or `"t"`). Used by tests that need a registered entry for
  target-ref existence checks. Pass a ctx to register under a specific
  tenant (defaults to the local test tenant).
  """
  def register_test_component(name, version, kind, manifest, ctx \\ nil)
      when kind in ["r", "t"] do
    ctx = ctx || Sanctum.TestContext.local()
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    digest = "sha256:test"
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)

    attrs = %{
      id:
        "test_#{:crypto.hash(:sha256, "#{name}#{version}#{kind}#{ctx.athanor_id}") |> Base.encode16(case: :lower) |> binary_part(0, 16)}",
      name: name,
      version: version,
      kind: kind,
      description: "Test entry",
      tags: "[]",
      digest: digest,
      release_digest: release_digest,
      size: 100,
      exports: "[]",
      manifest: Jason.encode!(manifest),
      publisher: "local",
      publisher_id: ctx.user_id,
      source: Compendium.Source.filesystem(),
      signature_verified: false,
      inserted_at: now,
      updated_at: now
    }

    Arca.ComponentStorage.put_component(Sanctum.Context.actor(ctx), attrs)
  end
end
