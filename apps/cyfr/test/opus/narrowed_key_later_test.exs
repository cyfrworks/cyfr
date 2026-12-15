# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.NarrowedKeyLaterTest do
  @moduledoc """
  What a key narrowed to named tools may set to run later, through the
  gate: a schedule, a feed or a webhook it makes, points anew or sets
  going again calls only a tool the key names, refused as a run of
  another is, with nothing written. Pausing, deleting and reading are no
  start, and a key with no tools, and its person, are as they were.
  """

  # The storage root is the application's.
  use ExUnit.Case, async: false

  alias Sanctum.TestContext

  @guest Cyfr.Test.Guests.wasm(:reagent)
  @call %{"function" => "api#run", "args" => %{}}
  @other_call %{"function" => "api#run", "args" => %{"trap" => true}}
  @refused "This API key may run only the tools named when it was made, and this is not one of them."

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    root = Path.join(System.tmp_dir!(), "narrowed_key_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, root})
    on_exit(fn -> File.rm_rf!(root) end)

    person = TestContext.issuer!(TestContext.local())
    TestContext.ready!(person.athanor_id)

    for name <- ["named", "other"], version <- ["1.0.0", "1.1.0"] do
      {:ok, _entry} =
        Compendium.Registry.publish_bytes(
          person,
          @guest,
          %{
            name: name,
            version: version,
            description: "A reagent",
            manifest: Jason.encode!(%{"results" => %{"api#run" => %{"type" => "json"}}})
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )
    end

    {:ok,
     person: person,
     narrowed: key!(person, "narrowed", ["r:local.named"]),
     open: key!(person, "open", [])}
  end

  describe "a schedule" do
    test "a narrowed key makes one of its own tool and none of another", context do
      %{narrowed: narrowed, open: open, person: person} = context

      assert refused(schedule(narrowed, "create", made("other", "by-narrowed"))) == @refused
      assert names(person) == []

      for {ctx, reagent, name} <- [
            {narrowed, "named", "a"},
            {open, "other", "b"},
            {person, "other", "c"}
          ] do
        assert {:ok, %{name: ^name}} = schedule(ctx, "create", made(reagent, name))
      end
    end

    test "a narrowed key points one only at its own tool, and changes nothing of what another " <>
           "tool's runs or when",
         %{narrowed: narrowed, open: open, person: person} do
      {:ok, own} = schedule(person, "create", made("named", "own"))
      {:ok, others} = schedule(person, "create", made("other", "others"))

      for {row, change} <- [
            {own, %{"reference" => "r:local.other"}},
            {others, %{"input" => @other_call}},
            {others, %{"cron_expression" => "* * * * *"}},
            {others, %{"missed_runs" => "catch_up", "catch_up_limit" => 1}}
          ] do
        assert {change, refused(update(narrowed, row, change))} == {change, @refused}
        assert get(person, row) == row
      end

      assert {:ok, own} = update(narrowed, own, %{"input" => @other_call})
      assert own.input == @other_call

      assert {:ok, %{reference: "r:local.named"}} =
               update(narrowed, others, %{"reference" => "r:local.named"})

      assert {:ok, %{reference: "r:local.other"}} =
               update(open, own, %{"reference" => "r:local.other"})
    end

    test "a narrowed key pauses another tool's, and neither resumes it nor moves its version",
         %{narrowed: narrowed, open: open, person: person} do
      {:ok, %{schedule_id: id}} = schedule(person, "create", made("other", "others"))
      {:ok, %{schedule_id: own}} = schedule(person, "create", made("named", "own"))

      assert {:ok, %{status: "paused"} = paused} =
               schedule(narrowed, "pause", %{"schedule_id" => id})

      for action <- ["resume", "re_resolve"] do
        assert {action, refused(schedule(narrowed, action, %{"schedule_id" => id}))} ==
                 {action, @refused}

        assert get(person, paused).status == "paused"
        assert {:ok, _} = schedule(narrowed, action, %{"schedule_id" => own})
      end

      assert {:ok, %{status: "active"}} = schedule(open, "resume", %{"schedule_id" => id})
      assert {:ok, %{deleted: true}} = schedule(narrowed, "delete", %{"schedule_id" => id})
    end
  end

  describe "a feed" do
    test "a narrowed key binds its own tool and none of another", context do
      %{narrowed: narrowed, open: open, person: person} = context

      assert refused(gate(narrowed, "feed", "bind", bound("other", "a"))) == @refused
      assert {:ok, []} = Opus.Feeds.list(person)

      assert {:ok, %{feed: "b"}} = gate(narrowed, "feed", "bind", bound("named", "b"))
      assert {:ok, %{feed: "c"}} = gate(open, "feed", "bind", bound("other", "c"))
    end
  end

  describe "a webhook" do
    test "a narrowed key asks for one of its own tool and none of another", context do
      %{narrowed: narrowed, open: open, person: person} = context

      assert refused(gate(narrowed, "webhook", "create", hook("other", "a"))) == @refused
      assert {:ok, %{webhooks: []}} = gate(person, "webhook", "list", %{})

      # One it may make is its person's to confirm, as any key's is.
      for {key, reagent, name} <- [{narrowed, "named", "b"}, {open, "other", "c"}] do
        assert {:error, {:confirmation_required, _ask}} =
                 gate(key, "webhook", "create", hook(reagent, name))
      end
    end

    test "a narrowed key points one only at its own tool, changes nothing of what another " <>
           "tool's calls, and asks for no new secret of it",
         %{narrowed: narrowed, open: open, person: person} do
      for {reagent, name} <- [{"named", "own"}, {"other", "others"}] do
        assert {:ok, _made} =
                 TestContext.confirming(
                   person,
                   &gate(&1, "webhook", "create", hook(reagent, name))
                 )
      end

      for {name, change} <- [
            {"own", %{"target_ref" => "r:local.other"}},
            {"others", %{"args_template" => %{"trap" => true}}},
            {"others", %{"function" => "api#other"}}
          ] do
        {:ok, before} = gate(person, "webhook", "get", %{"name" => name})
        args = Map.put(change, "name", name)

        assert {change, refused(gate(narrowed, "webhook", "update", args))} == {change, @refused}
        assert {:ok, before} == gate(person, "webhook", "get", %{"name" => name})
      end

      assert refused(gate(narrowed, "webhook", "rotate", %{"name" => "others"})) == @refused

      assert {:error, {:confirmation_required, _ask}} =
               gate(narrowed, "webhook", "rotate", %{"name" => "own"})

      assert {:ok, %{description: "mine"}} =
               gate(narrowed, "webhook", "update", %{"name" => "own", "description" => "mine"})

      assert {:ok, %{description: "any"}} =
               gate(open, "webhook", "update", %{"name" => "others", "description" => "any"})

      assert {:ok, %{revoked: true}} = gate(narrowed, "webhook", "revoke", %{"name" => "others"})
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp key!(person, name, tools) do
    {:ok, %{api_key: raw}} =
      TestContext.create_key(person, %{
        name: name,
        scope: ["execute", "storage_read", "admin"],
        tools: tools
      })

    {:ok, key} =
      Sanctum.Caller.establish(person.instance, {:api_key, raw},
        client_ip: "127.0.0.1",
        via: :mcp
      )

    key
  end

  defp gate(ctx, tool, action, args),
    do: Sanctum.Gate.call_external(tool, ctx, Map.put(args, "action", action))

  defp schedule(ctx, action, args), do: gate(ctx, "schedule", action, args)

  defp update(ctx, %{schedule_id: id, definition: read}, change),
    do: schedule(ctx, "update", Map.merge(change, %{"schedule_id" => id, "definition" => read}))

  defp get(ctx, %{schedule_id: id}) do
    {:ok, schedule} = schedule(ctx, "get", %{"schedule_id" => id})
    schedule
  end

  defp names(ctx) do
    {:ok, %{schedules: schedules}} = schedule(ctx, "list", %{})
    Enum.map(schedules, & &1.name)
  end

  defp made(reagent, name) do
    %{
      "name" => name,
      "cron_expression" => "0 3 1 1 *",
      "reference" => "r:local.#{reagent}",
      "input" => @call
    }
  end

  defp bound(reagent, name) do
    %{
      "name" => name,
      "label" => "Feed #{name}",
      "reference" => "r:local.#{reagent}",
      "function" => "api#run",
      "args" => %{},
      "interval_minutes" => 60,
      "actions" => []
    }
  end

  defp hook(reagent, name) do
    %{
      "name" => name,
      "target_ref" => "r:local.#{reagent}",
      "function" => "api#run",
      "replay_protection" => "none"
    }
  end

  # A refused answer's sentence, as every surface renders it.
  defp refused({:error, reason}), do: Sanctum.Refusals.classify(reason).message
  defp refused(answered), do: answered
end
