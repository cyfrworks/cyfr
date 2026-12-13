# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.BrainMisfitTest do
  @moduledoc """
  A brain of Aqua's list that is no model reagent: `r:local.openai` laid
  from the suite's plain reagent (`Cyfr.Test.Guests`' `:reagent`, which
  exports `api#run` alone) in the chat fixture's seed, on an athanor its
  person's first sign-in fills. A turn on it is refused by the runtime at
  the describe call's `function` (`model:chat/chat@1.0.0#describe`, which
  the reagent does not export), and says so; nothing is answered. A
  misfit that exports model:chat's names with other types is not laid
  here: the suite holds one `model:chat` package.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  alias Aqua.{Runner, Tape}
  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Bus.ThreadEvent
  alias Cyfr.Test.ChatFixture, as: Fixture

  @moduletag timeout: 180_000

  @turn_ms 90_000
  # The runtime's fault for a call naming no export, at the call's
  # `function` member.
  @refused "The model could not be described: " <>
             "function: the reagent exports no function by that name"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    run_dir = Path.join(System.tmp_dir!(), "brain_misfit_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(run_dir) end)

    seed = Fixture.lay_seed!(Path.join(run_dir, "seed"), mode: :disclosed)
    unit = Path.join([seed, "entries", "local", "r", "openai", Fixture.version()])
    File.rm_rf!(Path.join(unit, "wit"))
    Cyfr.Test.Guests.lay!(unit, :reagent)

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(run_dir, "data")})
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)
    # The seed names no published entry, and nothing may be dialled.
    Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:19")

    # The turn's work stops before the paths it runs under are restored.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    ctx = Fixture.athanor!()

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    :ok = Fixture.bind_key!(ctx, "sk-misfit-0b7d2e")
    {:ok, ctx: ctx}
  end

  test "a brain that exports no model:chat is refused at describe's function, and answers nothing",
       %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)
    :ok = Runner.subscribe(Instances.a(), thread.id, ctx.athanor_id)

    assert {:ok, %{accepted: true, admitted: :turn, turn_id: turn_id}} =
             Runner.send_message(
               %{ctx | origin: :interactive},
               thread.id,
               "@aqua hello",
               :no_chat,
               []
             )

    await_turn(turn_id)

    {:ok, turn} = Tape.turn(ctx, turn_id)
    assert %{status: "failed", error: @refused} = turn

    agent = Arca.Schemas.Message.agent_author()
    assert [] = for(%{author: ^agent} = row <- Threads.messages(actor, thread.id), do: row)
  end

  # The turn's end is announced on the thread's topic, past every other
  # event of the turn.
  defp await_turn(turn_id) do
    receive do
      %ThreadEvent{kind: :turn_finished} -> :ok
      %ThreadEvent{} -> await_turn(turn_id)
    after
      @turn_ms -> flunk("the turn #{turn_id} did not finish")
    end
  end
end
