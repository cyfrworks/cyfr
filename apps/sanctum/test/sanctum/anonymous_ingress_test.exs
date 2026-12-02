# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.AnonymousIngressTest do
  use ExUnit.Case, async: false

  # What a dispense is made for, as an attempt names it. An anonymous
  # caller is refused before any binding lifetime is read.
  @dispense %{root_execution_id: "exec_reader_test", profile_id: nil, consent_id: nil}

  alias Arca.Test.SuiteBoot
  alias Sanctum.Context

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp anonymous_exec_ctx do
    # Exactly what a public tincture invocation mints
    Sanctum.build_tincture_context(
      Context.build(instance: SuiteBoot.instance(), authenticated: false, scope: :athanor),
      %{publisher: "alice", name: "widget"}
    )
  end

  describe "credential plane denies anonymous contexts" do
    # Anonymous execution must never receive vault credential material.

    test "delegated OAuth tokens are never dispensed anonymously" do
      anon = anonymous_exec_ctx()

      resource = %{
        entry_id: "vlt_anon_probe",
        binding_digest: "sha256:x",
        scope: "athanor",
        binding_key: "t:alice.widget|@ingress|default",
        destination: %Prima.Destination{hosts: ["oauth2.googleapis.com"], scheme: "https"},
        attach: nil,
        projection: %{fields: %{}, scopes: []}
      }

      assert {:error, reason} =
               Sanctum.VaultReader.oauth_token(anon, resource, "google", @dispense)

      assert reason == :anonymous_denied or match?({:anonymous_denied, _}, reason)
    end

    test "an authenticated invoker's tincture context is not anonymous", %{ctx: ctx} do
      invoked = Sanctum.build_tincture_context(ctx, %{publisher: "alice", name: "widget"})

      refute invoked.anonymous
      assert invoked.authenticated
      # Carries the invoker's own identity and permission set, not a minted one.
      assert invoked.user_id == ctx.user_id
      assert MapSet.equal?(invoked.permissions, ctx.permissions)
    end
  end

  describe "Tenancy.channel_active?/2" do
    test "a standing channel needs an active athanor and a creator who is not denied" do
      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.create(SuiteBoot.instance(), %{
          owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          name: "Athanor X",
          slug: "athanor-x-#{System.unique_integer([:positive])}",
          created_by: "system"
        })

      n = System.unique_integer([:positive])

      {:ok, departed} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|departed-#{n}",
          provider: "github",
          email: "departed-#{n}@example.com",
          verified: true
        })

      # Whoever created it — a person who is not the athanor's, one of the
      # server's own principals — the channel belongs to the athanor and
      # keeps running; a creator that names nobody stands for nothing.
      instance = SuiteBoot.instance()
      assert Sanctum.Tenancy.channel_active?(instance, athanor.id, departed.id)
      assert Sanctum.Tenancy.channel_active?(instance, athanor.id, "webhook:hook")
      refute Sanctum.Tenancy.channel_active?(instance, athanor.id, nil)

      # An archived athanor closes every channel it owns.
      Sanctum.TestContext.archive!(athanor.id)
      refute Sanctum.Tenancy.channel_active?(instance, athanor.id, departed.id)

      # And no channel survives without an athanor.
      refute Sanctum.Tenancy.channel_active?(instance, nil, "anyone")
    end
  end
end
