# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.DesktopTest do
  @moduledoc """
  An app's request read as what it asks the person for, and a canvas's
  send of acts on cards held to its frame before it runs. Nothing is run
  here.
  """

  use ExUnit.Case, async: false

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {ctx, other} = Sanctum.TestContext.two_contexts()
    {:ok, ctx: ctx, other: other}
  end

  describe "an app's request" do
    test "names a grant of an installed entry, versionless", %{ctx: ctx} do
      assert {:error, {:not_found, "Entry", "r:local.nothing-here"}} =
               Compendium.desktop_request(ctx, "grant", %{"ref" => "r:local.nothing-here"})
    end

    test "names a person-only act with arguments its declaration takes, previewed as it runs",
         %{ctx: ctx} do
      args = %{
        "name" => "digest",
        "cron_expression" => "0 8 * * *",
        "reference" => "r:local.digest",
        "profile_id" => "prof-default",
        "input" => %{"b" => [1, 2], "a" => "x"}
      }

      assert {:ok, {:asks, ask}} = Compendium.desktop_request(ctx, "schedule.create", args)
      assert ask.tool == "schedule/create"
      assert ask.args == args
      assert ask.preview.details["input"] == ~s({"a":"x","b":[1,2]})
      assert ask.preview.athanor != nil
    end

    test "refuses what is not the person's own act, what the declaration does not take, and secrets",
         %{ctx: ctx} do
      for {operation, args} <- [
            {"schedule.pause", %{"schedule_id" => "s"}},
            {"profile.grant", %{}},
            {"schedule.list", %{}},
            {"schedule.create", %{"name" => "x", "action" => "delete"}},
            {"schedule.create", %{"nme" => "x"}},
            {"feed.bind", %{"name" => "x", "api_key" => "sk-1"}},
            {"schedule.create", %{"name" => String.duplicate("a", 2_000)}}
          ] do
        assert {:error, {:invalid_argument, sentence}} =
                 Compendium.desktop_request(ctx, operation, args),
               inspect({operation, args})

        assert is_binary(sentence)
      end
    end
  end

  describe "a canvas's acts on cards" do
    test "a canvas bound to no thread is answered invalid_argument before its version and grant are read",
         %{ctx: ctx} do
      unbound = %{ctx | frame_thread: :unbound}
      acts = [%{"card" => "card_none", "act" => "answer"}]

      # A standing that names no version and no grant: had either been
      # read first, it would have been what refused.
      standing = %{version_digest: "sha256:none", grant_revision: 0}

      assert Compendium.Desktop.card(unbound, nil, acts, standing) ==
               {:error,
                {:invalid_argument, "This canvas draws no thread, so it acts on no card."}}
    end
  end
end
