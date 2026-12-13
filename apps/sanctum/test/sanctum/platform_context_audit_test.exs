# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.PlatformContextAuditTest do
  @moduledoc """
  Platform-context construction emits audit telemetry, and nothing else
  does. Internal builders are sanctioned; direct Context.build attempts
  emit an unsanctioned event before raising. A person's focus, an
  operator's included, is no platform context and emits nothing: the
  capability is over the instance, and a person's platform capability
  never enters an athanor.
  """
  use ExUnit.Case, async: false

  alias Arca.Test.SuiteBoot
  alias Sanctum.Context

  setup do
    handler = "platform-context-audit-#{System.unique_integer([:positive])}"
    parent = self()

    # This case's own process alone: other modules build internal contexts
    # beside it.
    :telemetry.attach(
      handler,
      [:cyfr, :sanctum, :platform_context],
      fn _e, meas, meta, _ ->
        if self() == parent, do: send(parent, {:platform_ctx, meas, meta})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  test "Context.internal/2 emits a sanctioned platform event" do
    Context.internal(SuiteBoot.instance(), via: :system)
    assert_received {:platform_ctx, %{count: 1}, meta}
    assert meta.sanctioned == true
    assert meta.user_id == "system"
    assert is_binary(meta.caller)
  end

  test "Sanctum.system_context/1 is sanctioned" do
    Sanctum.system_context(SuiteBoot.instance())
    assert_received {:platform_ctx, %{count: 1}, %{sanctioned: true}}
  end

  test "Sanctum.Context.internal(scope: :platform, via: :system) is sanctioned and does not raise" do
    assert %Context{scope: :platform} =
             Sanctum.Context.internal(SuiteBoot.instance(), user_id: "svc", via: :system)

    assert_received {:platform_ctx, %{count: 1}, %{sanctioned: true, user_id: "svc"}}
  end

  test "a direct Context.build(scope: :platform, via: :screen) is refused, and the attempt recorded" do
    assert_raise ArgumentError, ~r/platform-scope context is built only by/, fn ->
      Context.build(
        instance: SuiteBoot.instance(),
        user_id: "u1",
        scope: :platform,
        authenticated: true,
        via: :screen
      )
    end

    assert_received {:platform_ctx, %{count: 1}, %{sanctioned: false, user_id: "u1"}}
  end

  test "Sanctum.TestContext.platform/1 is the sanctioned fixture path" do
    assert %Context{scope: :platform, platform_admin: true} =
             Sanctum.TestContext.platform(user_id: "ops", platform_admin: true)

    assert_received {:platform_ctx, %{count: 1}, %{sanctioned: true, user_id: "ops"}}
  end

  test "non-platform construction emits NO platform event" do
    Context.build(
      instance: SuiteBoot.instance(),
      user_id: "u",
      namespace: "ns",
      scope: :athanor,
      authenticated: true,
      via: :screen
    )

    refute_received {:platform_ctx, _, _}
  end

  test "an athanor-scoped unauthenticated context is not platform" do
    # Scope :athanor, not :platform.
    Context.build(
      instance: SuiteBoot.instance(),
      scope: :athanor,
      athanor_id: "ath_acme",
      authenticated: false,
      via: :screen
    )

    refute_received {:platform_ctx, _, _}
  end

  describe "a person's focus" do
    setup tags do
      Arca.Test.Sandbox.setup!(tags)
      :ok
    end

    test "emits no platform event, an operator's included, admitted or refused" do
      n = System.unique_integer([:positive])

      {:ok, alice} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|audit-alice-#{n}",
          provider: "github"
        })

      {:ok, ops} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|audit-ops-#{n}",
          provider: "github"
        })

      athanor = Sanctum.Test.People.athanor!(alice)
      own = Sanctum.Test.People.athanor!(ops)
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.id)

      person = fn user_id, athanor_id, admin? ->
        Context.build(
          instance: SuiteBoot.instance(),
          user_id: user_id,
          athanor_id: athanor_id,
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          authenticated: true,
          platform_admin: admin?,
          via: :screen
        )
      end

      # Whatever setting the rows up built is not the focus's.
      flush()

      # The owner's focus, an operator's refused one, and the revalidation
      # of an operator's session that still names the athanor, which moves
      # it to their own.
      assert {:ok, _} = Context.focus(person.(alice.id, nil, false), athanor.id)
      assert {:error, :not_found} = Context.focus(person.(ops.id, nil, true), athanor.id)

      own_id = own.id

      assert {:ok, %{athanor_id: ^own_id}} =
               Sanctum.Tenancy.revalidate(person.(ops.id, athanor.id, true))

      refute_received {:platform_ctx, _, _}
    end
  end

  defp flush do
    receive do
      {:platform_ctx, _, _} -> flush()
    after
      0 -> :ok
    end
  end
end
