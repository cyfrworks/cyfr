# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Launch do
  @moduledoc """
  The one dispatcher of a launch: an `execution.run` of something that is
  neither a hand nor an agent, which becomes an external-plane
  `execution.run` as a person, so the application roots on its own
  manifest and nothing the turn was offered widens it. A launch is
  an offered `execution.run` a member called (`Aqua.Loop.Policy`), run
  (`run/3`) as the turn's person and held to what that decision read
  (`t:decided/0`).
  A run stands on its manifest and the answers of the person it acts as,
  whoever started it; this is the assistant starting one.

  The input is the durable step and its decision. The person's context
  is rebuilt from the turn's `requested_by`
  (`Sanctum.Tenancy.continuation/3`), so a launch consumed after a
  restart runs as that person, or not at all: an athanor no longer the
  person's refuses it. It carries the origin stored on the turn's row,
  never one inferred from the person: a programmatic turn's launch stays
  `programmatic`, and a turn whose row stores an origin outside the
  vocabulary, damage a hand-edited or restored row can carry, launches
  nothing (`{:approver_unavailable, :no_origin}`). The loop marks the
  step dispatched before calling here, which is what makes a launch
  happen once.

  What the launch runs is a proposal (`proposal/4`, its one definition),
  made from the step's own row and what the decision read. The
  dispatcher reads the step's recorded call itself — the action the step
  was recorded for and the arguments its `tool_call` row holds — runs
  what the row says, and refuses, with nothing run, a decision made on
  any other call. Its arguments are held to rules of their own: the
  assistant itself is never launched, a wrapped reagent is a hand, and
  a caller's lineage is dropped.

  A launch naming an account (`connection`) names one of the person's
  own entries by its name, as the model wrote it; the run's admission
  holds it to the person's own entries (`Opus.Admission.connection/2`),
  and the reagent's credential line uses it when the person's answer
  allows it, else asks.

  A page in Aqua's browser launches as the tincture its manifest
  declares, the version its page put (`Aqua.PageCalls`): the person's
  context carries that tincture as the frame CYFR's own code makes the
  call for (`Sanctum.Context`'s `frame_ref`), so the run's caller is the
  tincture, never Aqua (`Opus.Record`), and the person's answers for
  that tincture are the ones its lines meet.

  The launch's stamp rides the one call on the person's context
  (`Sanctum.Context`'s `launch`): the root is admitted under the step's
  pre-minted id, seeded with the turn's read threads as its row holds them
  when the launch is dispatched (`Opus.Admission`), so a thread the turn
  read is a thread the launched run read. Its manifest and its person's
  answers decide what it reaches. The run's root never takes a seed or an
  id from anything a caller sends.
  """

  alias Aqua.Tape
  alias Sanctum.Context

  @typedoc """
  What the decision that let a launch run read of it (the assistant's
  policy's `{:run, decided}`), which the run is held to as it
  dispatches: the call it decided, its action and its arguments as the
  model wrote them. It lives in the loop from the decision to the
  dispatch and is stored nowhere: a turn continued from its rows decides
  its steps again.
  """
  @type decided :: %{call: %{action: String.t(), args: map()}}

  @launch_actions ~w(run run_stream)

  @doc """
  Run a launch: what `decided` read is what runs, as the turn's person,
  on the reagent's own manifest. A step
  with no decision runs nothing (`{:refused, :not_approved}`). Answers
  the execution the application started (`execution_id` is nil when the
  answer names none) with the tool's whole result.

  Tells a refusal made before the run's admission could write anything —
  by this dispatcher or by the gate's admission stage
  (`%Prima.Refusal{stage: :admission}`) — as `{:refused, reason}`: nothing of the launch ran, and no row was or
  will be written under its id. `{:error, reason}` is any other ending,
  whose run only its row can tell. The loop reads the difference.
  """
  @spec run(Context.t(), Tape.step(), decided() | nil) ::
          {:ok, %{execution_id: String.t() | nil, result: map()}}
          | {:refused, term()}
          | {:error, term()}
  def run(ctx, step, decided \\ nil)

  def run(%Context{} = ctx, step, %{call: _} = decided) do
    case decided_launch(ctx, step, decided) do
      {:ok, launcher, args} -> launch(launcher, args)
      {:error, reason} -> {:refused, reason}
    end
  end

  def run(_ctx, _step, _decided), do: {:refused, :not_approved}

  @doc """
  The canonical proposal of a launch of `action` with `args`, which the
  launch is held to.
  """
  @spec proposal(String.t(), map()) :: map()
  def proposal(action, args) when is_binary(action) and is_map(args),
    do: %{"tool" => "execution", "action" => action, "args" => args}

  # What a launch is held to: the proposal made from the step's own row
  # and what the decision read, run as the turn's person. The row is the
  # last word on what runs: a decision made on another call runs nothing.
  defp decided_launch(ctx, step, %{call: handed}) do
    with {:ok, %{action: action, args: args} = recorded} <- recorded_call(ctx, step),
         :ok <- decided_on(recorded, handed),
         {:ok, person, turn} <- person(ctx, step),
         {:ok, args} <- launch_args(proposal(action, args)) do
      {:ok, person |> for_page(recorded) |> launching(step, turn), args}
    end
  end

  # A tincture's page calls as that tincture, at the version it put.
  defp for_page(person, %{tincture: reference}) when is_binary(reference) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %{kind: "t", namespace: publisher, name: name, version: version}}
      when is_binary(version) ->
        %{person | frame_ref: %{publisher: publisher, name: name, version: version}}

      _not_a_pinned_tincture ->
        person
    end
  end

  defp for_page(person, _recorded), do: person

  defp launch(launcher, args) do
    case Aqua.Ops.call_tool("execution", launcher, args) do
      {:ok, result} -> {:ok, %{execution_id: execution_id(result), result: result}}
      {:error, %Prima.Refusal{stage: :admission} = refused} -> {:refused, refused}
      {:error, reason} -> {:error, reason}
    end
  end

  # The call a launch step records: the action the step was recorded for
  # and the arguments its `tool_call` row holds, as the model wrote them,
  # held to the one name (`recorded/3`). A step recorded for anything but
  # a launch records none.
  defp recorded_call(ctx, %{
         kind: "launch",
         tool: "execution",
         action: action,
         message_id: message_id
       })
       when action in @launch_actions and is_binary(message_id) do
    with {:ok, row} <- Tape.message(ctx, message_id),
         payload = Arca.ThreadStorage.payload(row),
         {:ok, args} <- recorded(payload["name"], arguments(payload), action) do
      # A page's call names the tincture whose page made it.
      tincture = if row.kind == "page_call", do: payload["tincture"]
      {:ok, %{action: action, args: args, tincture: tincture}}
    end
  end

  defp recorded_call(_ctx, _step), do: {:error, no_launch()}

  defp arguments(%{"arguments" => %{} = args}), do: args
  defp arguments(_payload), do: %{}

  # The recorded name and arguments, held to the rule every turn's call
  # is: the one name converted once (`Prima.OperationName.call/2`), an
  # action among its arguments refused, or the handed `execution` with
  # its action among them. Either way the call is the step's own tool and
  # action, and its arguments then hold no action; any other name records
  # no launch.
  defp recorded(name, args, action) do
    case Prima.OperationName.parse(name) do
      {:ok, _pair} ->
        with {:ok, call} <- Prima.OperationName.call(name, args), do: launch_of(call, action)

      :error when name == "execution" ->
        launch_of({name, args}, action)

      :error ->
        {:error, no_launch()}
    end
  end

  defp launch_of({"execution", %{"action" => action} = args}, action),
    do: {:ok, Map.delete(args, "action")}

  defp launch_of(_call, _action), do: {:error, no_launch()}

  defp no_launch, do: {:invalid_argument, "the step records no launch"}

  # The call the run was decided on is the step's own, compared as data:
  # the same action and the same arguments, neither holding an action,
  # compared exactly (a decimal is not the whole number it equals).
  defp decided_on(%{action: action, args: recorded}, %{action: action, args: handed})
       when is_map(handed) do
    if recorded === handed, do: :ok, else: {:error, not_decided()}
  end

  defp decided_on(_recorded, _handed), do: {:error, not_decided()}

  defp not_decided,
    do:
      {:invalid_argument,
       "the call this run was decided on is not the one its step recorded, so nothing ran"}

  # The proposal, as the model wrote it and the decision read it. The
  # assistant itself is never launched, and a wrapped reagent is a hand,
  # not a launch — both are decided again at this last door, whatever the
  # proposal said.
  defp launch_args(%{"tool" => "execution", "action" => action, "args" => args})
       when action in @launch_actions and is_map(args) do
    reference = args["reference"]

    cond do
      not is_binary(reference) ->
        {:error, {:invalid_argument, "execution.#{action} needs a reference"}}

      Prima.AgentRef.agent_ref?(reference) ->
        {:error, {:invalid_argument, "an agent is not a tool to run"}}

      Aqua.Hands.hand_reagent?(reference) ->
        {:error, {:invalid_argument, "#{reference} is a hand, not a launch"}}

      true ->
        {:ok,
         args
         |> Map.put("action", action)
         |> Map.drop(~w(parent_execution_id root_execution_id thread_id turn_id fence step_id))}
    end
  end

  # The person's context also carries the stamp for the run's root
  # (`Sanctum.Context.stamp_launch/2`, called here alone), never from
  # anything a caller sends: the turn's read threads as its row holds them
  # now, which the root is seeded with, the root's id (the step's pre-minted
  # child id, so the loop can read the root's row whatever the launch
  # answers), and Aqua's name, which the root records as its caller:
  # toward CYFR the crew is one caller, whichever member's turn launched
  # it, and the member stays the worker the turn's row names.
  defp launching(caller, step, turn) do
    Sanctum.Context.stamp_launch(caller, %{
      read_threads: Arca.ThreadStorage.threads_of(turn.read_threads),
      execution_id: root_id(step),
      agent: Prima.AgentRef.soul_name()
    })
  end

  defp root_id(%{child_execution_id: id}) when is_binary(id), do: id
  defp root_id(_step), do: Prima.UUID7.execution_id()

  # A launch runs as the turn's person, the one who asked for it
  # (`requested_by`), under the origin the turn's row stores.
  defp person(%Context{} = ctx, %{turn_id: turn_id}) when is_binary(turn_id) do
    case Tape.turn(ctx, turn_id) do
      {:ok, %{requested_by: user_id} = turn} when is_binary(user_id) ->
        continuing(ctx, user_id, turn)

      {:ok, _no_person} ->
        {:error, {:approver_unavailable, :denied}}

      {:error, _} = error ->
        error
    end
  end

  defp person(_ctx, _step), do: {:error, {:approver_unavailable, :denied}}

  defp continuing(ctx, user_id, turn) do
    case Sanctum.Tenancy.continuation(
           ctx.instance,
           user_id,
           Context.athanor!(ctx),
           turn.origin,
           :assistant
         ) do
      {:ok, caller} -> {:ok, caller, turn}
      {:error, reason} -> {:error, {:approver_unavailable, reason}}
    end
  end

  defp execution_id(%{execution_id: id}) when is_binary(id), do: id
  defp execution_id(_result), do: nil
end
