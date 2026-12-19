# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Providers.SettingsTest do
  @moduledoc """
  The `settings` tool through the gate: the server's operators alone may
  list, set and reset the platform settings, and each refusal of
  `Cyfr.Platform.Settings` reaches the caller as its class and sentence.
  """

  use ExUnit.Case, async: false

  alias Arca.PlatformSettings, as: Store
  alias Sanctum.Refusals
  alias Sanctum.Context

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    instance = Arca.Test.SuiteBoot.instance()
    pinned = Application.get_env(:cyfr, :deployment_pinned)

    on_exit(fn ->
      if pinned,
        do: Application.put_env(:cyfr, :deployment_pinned, pinned),
        else: Application.delete_env(:cyfr, :deployment_pinned)

      Store.invalidate(instance, :all)
    end)

    Application.put_env(:cyfr, :deployment_pinned, [])

    ctx = fn admin? ->
      Context.build(
        instance: instance,
        user_id: "github|https://github.com|ops-#{System.unique_integer([:positive])}",
        athanor_id: Sanctum.TestContext.athanor_id(),
        provider: "github",
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        platform_admin: admin?,
        via: :screen
      )
    end

    {:ok, admin: ctx.(true), member: ctx.(false), instance: instance}
  end

  defp call(ctx, args), do: Sanctum.Gate.call_external("settings", ctx, args)

  defp class({:error, reason}), do: Refusals.classify(reason).class

  test "the tool is the operator's: refused for a member, hidden from its tools, open to an admin",
       %{admin: admin, member: member} do
    for action <- ["list", "set", "reset"] do
      assert {:error, %Prima.Refusal{stage: :admission, reason: :platform_admin_required}} =
               call(member, %{"action" => action, "key" => "device_label", "value" => "x"})
    end

    assert Sanctum.Visibility.filter_for_context(Sanctum.Catalog.list_tools(), member)
           |> Enum.all?(&(&1.name != "settings"))

    assert {:ok, %{settings: settings, count: count, revision: revision}} =
             call(admin, %{"action" => "list"})

    assert count == length(settings) and count == length(Cyfr.Platform.Settings.Roster.entries())
    assert is_integer(revision)
  end

  test "set and reset write through the store, against the revision list answered",
       %{admin: admin, instance: instance} do
    {:ok, %{revision: read}} = call(admin, %{"action" => "list"})

    assert {:ok, %{key: "frame_invocation_max", value: 240, revision: set_at}} =
             call(admin, %{
               "action" => "set",
               "key" => "frame_invocation_max",
               "value" => "240",
               "revision" => read
             })

    assert set_at == read + 1
    assert Store.effective(instance, "frame_invocation_max") == {:ok, 240}

    # A value written in the unit list shows it in is stored multiplied
    # out; one that does not convert exactly is refused naming the form.
    assert {:ok, %{value: 172_800, revision: in_days}} =
             call(admin, %{
               "action" => "set",
               "key" => "session_ttl_hours",
               "value" => "7200",
               "unit" => "days",
               "revision" => set_at
             })

    # A caller that names no unit writes in the unit the setting stores,
    # as before there was one to name.
    assert {:ok, %{value: 48, revision: in_hours}} =
             call(admin, %{
               "action" => "set",
               "key" => "session_ttl_hours",
               "value" => "48",
               "revision" => in_days
             })

    in_days = in_hours

    halved =
      call(admin, %{
        "action" => "set",
        "key" => "session_ttl_hours",
        "value" => "0.01",
        "unit" => "days",
        "revision" => in_days
      })

    assert {class(halved), Refusals.render(elem(halved, 1))} ==
             {:invalid_argument, "session_ttl_hours must come to a whole number of hours"}

    assert {:ok, %{value: 240}} =
             call(admin, %{
               "action" => "set",
               "key" => "frame_invocation_max",
               "value" => "240",
               "revision" => in_days
             })

    read = in_days
    set_at = in_days + 1

    # A second operator who read the same revision is refused, and told why.
    stale =
      call(admin, %{
        "action" => "set",
        "key" => "frame_invocation_max",
        "value" => "300",
        "revision" => read
      })

    assert class(stale) == :conflict
    assert Refusals.render(elem(stale, 1)) =~ "changed since they were read"

    # A set or reset that names no revision is refused, and the value stands.
    for args <- [%{"action" => "reset"}, %{"action" => "set", "value" => "60"}] do
      unread = call(admin, Map.put(args, "key", "frame_invocation_max"))

      assert {class(unread), Refusals.render(elem(unread, 1))} ==
               {:invalid_argument, "Missing required field: revision"}
    end

    assert Store.effective(instance, "frame_invocation_max") == {:ok, 240}

    assert {:ok, %{value: 120, revision: reset_at}} =
             call(admin, %{
               "action" => "reset",
               "key" => "frame_invocation_max",
               "revision" => set_at
             })

    assert reset_at == set_at + 1

    # The row is gone, so the key reads its installed default, the roster's.
    assert Store.get(instance, "frame_invocation_max") == {:error, :not_found}
    assert Store.effective(instance, "frame_invocation_max") == {:ok, 120}
  end

  test "each refusal reaches the caller as its class", %{admin: admin} do
    {:ok, %{revision: read}} = call(admin, %{"action" => "list"})
    set = &call(admin, %{"action" => "set", "key" => &1, "value" => &2, "revision" => read})

    invalid = set.("frame_invocation_max", "0")
    assert class(invalid) == :invalid_argument

    assert Refusals.render(elem(invalid, 1)) ==
             "frame_invocation_max must be a whole number of requests from 1 to 1000000000"

    unknown = set.("no_such", "1")
    assert class(unknown) == :not_found

    Application.put_env(:cyfr, :deployment_pinned, [{"max_athanors", 5}])
    pinned = call(admin, %{"action" => "reset", "key" => "max_athanors", "revision" => read})
    assert class(pinned) == :conflict
    assert Refusals.render(elem(pinned, 1)) =~ "set by this server's environment"
  end

  test "the log level is the operator's: settings set log_level debug is refused as unknown and the level stays",
       %{admin: admin} do
    level = Logger.level()
    {:ok, %{revision: read}} = call(admin, %{"action" => "list"})

    for args <- [%{"action" => "set", "value" => "debug"}, %{"action" => "reset"}] do
      unknown = call(admin, Map.merge(args, %{"key" => "log_level", "revision" => read}))
      assert class(unknown) == :not_found
    end

    assert Logger.level() == level
    assert {:ok, %{revision: ^read, settings: settings}} = call(admin, %{"action" => "list"})
    refute Enum.any?(settings, &(&1.key == "log_level"))
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    # A caller shown one action of settings learns of no other from the
    # words of its answers.
    test "a view of one action names no other action in an answer's description" do
      [tool] = Cyfr.Providers.Settings.tools()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        view = Prima.Operation.restrict(tool, [action])
        words = described_words([Map.get(view, :output_schema)])
        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end
    end

    test "each success is its declared entry", %{admin: admin} do
      held = &Prima.Test.Answers.assert_answer(Cyfr.Providers.Settings, "settings", &1, &2, &3)

      %{revision: read} = held.("list", "listing", call(admin, %{"action" => "list"}))

      %{revision: set} =
        held.(
          "set",
          "setting",
          call(admin, %{
            "action" => "set",
            "key" => "frame_invocation_max",
            "value" => "240",
            "revision" => read
          })
        )

      # A setting an administrator's row sets lists its revision, writer
      # and time.
      %{settings: settings} = held.("list", "listing", call(admin, %{"action" => "list"}))

      assert %{source: "administrator", revision: row} =
               Enum.find(settings, &(&1.key == "frame_invocation_max"))

      assert is_integer(row)

      held.(
        "reset",
        "setting",
        call(admin, %{"action" => "reset", "key" => "frame_invocation_max", "revision" => set})
      )
    end
  end

  # Every description a schema holds, at any depth, as its words.
  defp described_words(schemas) do
    schemas
    |> descriptions()
    |> Enum.join(" ")
    |> String.downcase()
    |> String.split(~r/[^a-z_]+/, trim: true)
  end

  defp descriptions(%{} = map) do
    own = if is_binary(map["description"]), do: [map["description"]], else: []
    own ++ Enum.flat_map(Map.values(map), &descriptions/1)
  end

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_other), do: []
end
