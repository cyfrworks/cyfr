# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.NotSetUpNoticeTest do
  @moduledoc """
  The boot's notice for a CYFR with no person yet, after the marker
  `cyfr up` looks for: how its first person sets it up, the setup link
  every CYFR serves, and what `cyfr init` writes when no setup token is
  set. It never carries the token.
  """

  # The setup token is one of the suite's CYFR's values, which every test
  # of it reads.
  use ExUnit.Case, async: false

  @token String.duplicate("5e", 32)

  test "the marker is the one `cyfr` reads" do
    assert Cyfr.Application.not_set_up_marker() == "[Cyfr] Not set up:"
  end

  test "the notice names the setup link, never its token" do
    instance = with_setup_token(@token)

    assert Cyfr.Application.not_set_up_notice(instance) ==
             "no one is set up on this CYFR yet. Its first person, who administers it, opens " <>
               "the setup link `cyfr init` printed (#{Sanctum.shared_address(instance)}/setup#…), or presses Open CYFR " <>
               "in the CYFR app that set it up."
  end

  test "with no setup token, the notice says no one can set it up and what writes one" do
    instance = with_setup_token(nil)
    assert Cyfr.Application.not_set_up_notice(instance) =~ "CYFR_SETUP_TOKEN is unset"
  end

  # The suite's CYFR's values as its opening handed them over, with `token`
  # as its setup token, and the values it had put back when the test ends.
  defp with_setup_token(token) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, values} = Sanctum.Values.fetch(instance)
    on_exit(fn -> :ok = Sanctum.open(instance, values) end)
    :ok = Sanctum.open(instance, %{values | setup_token: token})
    instance
  end
end
