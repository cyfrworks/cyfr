# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.ReducesAuthorityRosterTest do
  @moduledoc """
  The actions the table declares `reduces_authority` (`Prima.Operation`),
  pinned: while the storage reserve is depleted the gate admits these and
  reads alone (`ARCHITECTURE.md` §6.9), so a declaration added or dropped
  without editing this list fails here, naming it.
  """

  use ExUnit.Case, async: true

  alias Prima.Operation
  alias Sanctum.Catalog

  # Each takes authority away and gives none: signing out, one session of
  # one's own ended, a command line withdrawing its sign-in, revoking (a command line's session and a
  # shared key among them), removing a device from this CYFR, withdrawing
  # consent, leaving or removing
  # someone from a shared thread, withdrawing its invitation, denying
  # someone at a door, taking an administrator's mark away, archiving a
  # shared thread and stopping Aqua using the person's browser.
  @roster ~w(
    browser.turn_off
    door.clear_admin
    door.deny
    invitation.revoke
    key.revoke
    pairing.remove
    program.stop
    session.end
    session.lock
    session.logout
    share.revoke
    shared_thread.leave
    shared_thread.remove
    shared_thread.withdraw
    vault.revoke
    webhook.revoke
  )

  test "the table declares exactly the roster reduces_authority" do
    declared = Enum.filter(Catalog.tool_actions(), &Catalog.reduces_authority?/1)

    assert Enum.sort(declared) == @roster,
           """
           the actions declared reduces_authority differ from the roster:
             declared only: #{Enum.join(declared -- @roster, ", ")}
             missing: #{Enum.join(@roster -- declared, ", ")}
           """
  end

  test "every rostered action is one the table holds, and none is a read" do
    actions = Catalog.tool_actions()

    for name <- @roster do
      assert name in actions, "#{name} is not an action of the table"
      assert Catalog.tool_kind(tool(name), action(name)) != :read, "#{name} is a read"
    end
  end

  test "a name the table does not hold, or holds unflagged, reduces no authority" do
    refute Catalog.reduces_authority?("session.whoami")
    refute Catalog.reduces_authority?("pairing.begin")
    refute Catalog.reduces_authority?("nothing.revoke")
    refute Catalog.reduces_authority?("revoke")
    refute Catalog.reduces_authority?("")
  end

  test "the declaration refuses a flag that is not a boolean, or one on a read" do
    assert_raise ArgumentError, fn ->
      Operation.new("t", "a", "A", [],
        kind: :write,
        planes: [:external],
        reduces_authority: :yes,
        answers: [Prima.Arg.new("answer", :json)]
      )
    end

    assert_raise ArgumentError, "a read takes no authority away", fn ->
      Operation.new("t", "a", "A", [],
        kind: :read,
        planes: [:external],
        reduces_authority: true,
        answers: [Prima.Arg.new("answer", :json)]
      )
    end

    refute Operation.new("t", "a", "A", [],
             kind: :write,
             planes: [:external],
             answers: [Prima.Arg.new("answer", :json)]
           ).reduces_authority
  end

  test "the flag is the gate's metadata, absent from the annotation view" do
    op =
      Operation.new("t", "a", "A", [],
        kind: :destructive,
        planes: [:external],
        reduces_authority: true,
        answers: [Prima.Arg.new("answer", :json)]
      )

    refute Map.has_key?(Operation.annotations(op), :reduces_authority)
  end

  defp tool(name), do: name |> String.split(".") |> hd()
  defp action(name), do: name |> String.split(".") |> List.last()
end
