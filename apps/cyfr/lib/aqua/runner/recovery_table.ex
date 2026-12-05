# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Runner.RecoveryTable do
  @moduledoc """
  What a runner does with each open turn it finds when it starts, from
  the rows alone: an accepted turn waits its turn again; a turn paused on
  a call whose outcome is unknown waits for its sender's next line, and
  continues once one is on the tape; a turn paused around a launch that
  never closed is stopped the same way, its launch step the unknown
  outcome; a running turn a dead runner left
  holding an unacknowledged unknown outcome is set down paused on it; any
  other running turn is taken over (its predecessor's attempt retired, a
  successor opened) and adopted, or ended uncertain past the recovery cap.

  A turn another process on this boot holds (`Aqua.Loop.holder/2`) is
  none of these: it is answered held, and nothing is written for it. Every
  take is made from the fence the turn was read with; a turn whose fence
  moved, or which left the state it was read in, belongs to whoever moved
  it and has no action.

  A take whose own transaction finds this opening's slot lost
  (`:not_owner`) wrote nothing, and the plan is refused
  `{:error, :control_plane_lost}` with nothing taken after it: the
  thread's turns are the slot holder's to recover, and a runner that
  lost its slot acts on none of them.

  Every take here goes through the thread's claim, in the transaction
  that counts the recovery (`Aqua.Tape.bump_recovery/2`,
  `pause_recovered/3`), so an opening that did not take the claim cannot
  spend a recovery against a turn another live opening is running.
  """

  alias Aqua.Tape
  alias Sanctum.Context

  @type action ::
          {:queue, Tape.turn()}
          | {:wait, Tape.turn()}
          | {:continue, Tape.turn()}
          | {:adopt, Tape.turn()}
          | {:held, Tape.turn(), pid()}
          | {:uncertain, Tape.turn(), String.t()}

  # A take refused for one of these found the turn moved since it was read.
  @moved [:superseded, :not_open, :not_running]

  @doc """
  The action for every open root turn of the thread, oldest first.
  A store that cannot answer refuses: no plan is not an empty plan. A
  take that finds this opening's slot lost refuses
  `{:error, :control_plane_lost}`.
  """
  @spec plan(Context.t(), String.t()) :: {:ok, [action()]} | {:error, term()}
  def plan(%Context{} = ctx, thread_id), do: plan_turns(ctx, thread_id, fn _turn -> true end)

  @doc """
  `plan/2` for the one root turn `turn_id` of the thread, read again: no
  action once it is over.
  """
  @spec plan_turn(Context.t(), String.t(), String.t()) :: {:ok, [action()]} | {:error, term()}
  def plan_turn(%Context{} = ctx, thread_id, turn_id),
    do: plan_turns(ctx, thread_id, &(&1.id == turn_id))

  defp plan_turns(ctx, thread_id, wanted?) do
    with {:ok, turns} <- Tape.open_turns(ctx, thread_id) do
      turns
      |> Enum.filter(wanted?)
      |> Enum.reduce_while({:ok, []}, fn turn, {:ok, planned} ->
        case action(ctx, turn) do
          {:error, :control_plane_lost} = lost -> {:halt, lost}
          action -> {:cont, {:ok, planned ++ List.wrap(action)}}
        end
      end)
    end
  end

  @doc """
  Whether nothing but its sender's next line can move `turn`: a turn
  paused on a call whose outcome is unknown, with no line of its sender's
  past its stop yet. Every other open turn moves without one: a queued
  turn runs once the runner reaches it, a turn paused around a launch
  continues or is stopped on it at recovery, a running turn is taken
  over or set down, and a paused one with a steer pending continues.
  """
  @spec waits_on_sender?(Context.t(), Tape.turn()) :: boolean()
  def waits_on_sender?(%Context{} = ctx, %{status: "paused", paused_reason: "uncertain"} = turn),
    do: not Tape.steer_pending?(ctx, turn)

  def waits_on_sender?(%Context{}, _turn), do: false

  defp action(ctx, turn) do
    case Aqua.Loop.holder(ctx.instance, turn.id) do
      nil -> classify(ctx, turn)
      holder -> {:held, turn, holder}
    end
  end

  defp classify(_ctx, %{status: "accepted"} = turn), do: {:queue, turn}

  defp classify(ctx, %{status: "paused", paused_reason: "uncertain"} = turn),
    do: if(waits_on_sender?(ctx, turn), do: {:wait, turn}, else: {:continue, turn})

  defp classify(ctx, %{status: "paused", paused_reason: "launch"} = turn) do
    case turn.launch_step_id && Tape.step(ctx, turn.launch_step_id) do
      {:ok, %{dispatch_state: "dispatched"} = step} -> settle_launch(ctx, turn, step)
      _ -> {:continue, turn}
    end
  end

  defp classify(ctx, %{status: "running"} = turn) do
    if Tape.unacknowledged_episode?(ctx, turn),
      do: set_down(ctx, turn),
      else: take_over(ctx, turn)
  end

  defp classify(_ctx, turn),
    do: {:uncertain, turn, "the turn is in no state a runner can continue"}

  # A launch is never replayed (`Prima.TurnStep.unresolved/1`):
  # whether the application started is not known from here, and the turn
  # stops on it. The continuation settles any other open step.
  defp settle_launch(ctx, turn, step) do
    with :uncertain <- Prima.TurnStep.unresolved(step),
         {:ok, %{turn: paused}} <-
           Tape.pause_uncertain(ctx, turn, %{
             step_id: step.id,
             generation: step.generation,
             reason: "the server stopped while the application was launched"
           }) do
      classify(ctx, paused)
    else
      {:error, reason} when reason in @moved ->
        nil

      {:error, reason} ->
        {:uncertain, turn, "the launch could not be settled: " <> Aqua.Ops.render_refusal(reason)}

      _settled_on_continue ->
        {:continue, turn}
    end
  end

  # Set down, never taken over: a takeover would open a running successor
  # and count a recovery for a turn a person has to continue.
  defp set_down(ctx, turn) do
    case Tape.pause_recovered(
           ctx,
           turn,
           "the server restarted while a call's outcome was unknown"
         ) do
      {:ok, paused} ->
        {:wait, paused}

      {:error, :not_owner} ->
        {:error, :control_plane_lost}

      {:error, reason} when reason in @moved ->
        nil

      {:error, reason} ->
        {:uncertain, turn, "the turn could not be set down: " <> Aqua.Ops.render_refusal(reason)}
    end
  end

  defp take_over(ctx, turn) do
    case Tape.bump_recovery(ctx, turn) do
      {:ok, taken} ->
        _ =
          Tape.append_aborted(
            ctx,
            taken,
            "the server restarted while the assistant was working",
            %{"restarted" => true}
          )

        {:adopt, taken}

      {:error, :recovery_exhausted} ->
        {:uncertain, turn, "the turn was interrupted too many times"}

      {:error, :not_owner} ->
        {:error, :control_plane_lost}

      {:error, reason} when reason in @moved ->
        nil

      {:error, reason} ->
        {:uncertain, turn,
         "the turn could not be taken over: " <> Aqua.Ops.render_refusal(reason)}
    end
  end
end
