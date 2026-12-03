# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.NotSetUpNoticeTest do
  @moduledoc """
  The boot's notice for a CYFR with no person yet, after the marker
  `cyfr up` looks for: how its first person sets it up, the setup link
  every CYFR serves, and what `cyfr init` writes when no setup token is
  set; and, after no such marker, how a spent one is replaced. It never
  carries the token.
  """

  # The setup token is the suite's CYFR's, which every test of it reads.
  use ExUnit.Case, async: false

  @token String.duplicate("5e", 32)

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  test "the marker is the one `cyfr` reads" do
    assert Cyfr.Application.not_set_up_marker() == "[Cyfr] Not set up:"
  end

  test "the notice names the setup link, never its token" do
    instance = Arca.Test.SuiteBoot.instance()
    :ok = Cyfr.Test.SanctumValues.setup_token!(instance, @token)

    assert Cyfr.Application.not_set_up_notice(instance) ==
             "[Cyfr] Not set up: no one is set up on this CYFR yet. Its first person, who administers it, opens " <>
               "the setup link `cyfr init` printed (#{Sanctum.shared_address(instance)}/setup#…), or presses Open CYFR " <>
               "in the CYFR app that set it up."
  end

  test "with no setup token, the notice says no one can set it up and what writes one" do
    instance = Arca.Test.SuiteBoot.instance()
    :ok = Cyfr.Test.SanctumValues.setup_token!(instance, nil)
    notice = Cyfr.Application.not_set_up_notice(instance)
    assert notice =~ ~r/^\[Cyfr\] Not set up: .*CYFR_SETUP_TOKEN is unset/
  end

  test "with its setup token spent, as a restore spends it, the notice says how to get a new one, after no marker `cyfr` would offer the spent link at" do
    instance = Arca.Test.SuiteBoot.instance()
    :ok = Cyfr.Test.SanctumValues.setup_token!(instance, @token)

    :ok =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.transaction(fn -> Arca.InstallationClaims.spend_current!() end)
        :ok
      end)

    notice = Cyfr.Application.not_set_up_notice(instance)

    assert notice ==
             "[Cyfr] Setup link spent: no one is set up on this CYFR yet, and its setup link is " <>
               "spent (a restore spends it), so no one can set it up with it: take CYFR_SETUP_TOKEN " <>
               "out of .env, run `cyfr init`, which writes a new one, then `cyfr down` and `cyfr up`."

    refute notice =~ @token
  end
end
