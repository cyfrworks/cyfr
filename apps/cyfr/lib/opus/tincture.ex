# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Tincture do
  @moduledoc """
  A tincture invoking one of its dependencies (`invoke/2`), for a person
  signed in to this CYFR: the caller's own athanor, for a caller Sanctum's
  private-access policy admits. The tincture is read again on every call —
  a surface's cached tincture is never authority — and an absent tincture
  answers as an inaccessible one does, `not_found`; a store that cannot
  answer is `unavailable`. The run roots at the tincture's own manifest,
  and its edge to `reference` decides what the dependency may reach
  (`Opus.run_root_edge/5`).

  Whose run it is comes from what admitted the call, never from an
  argument (`Opus.Record`), so only that caller's own standing answers
  cover its lines. A frame's call is its tincture's: the one its
  credential's row pins (`Sanctum.Context`'s `frame_ref`, which only
  CYFR's own code sets) is the run's caller, and arguments naming another
  tincture answer `not_found`, as a tincture the frame cannot reach. Any
  other caller's call is its own, as its `execution.run` would be: a
  key's, a paired device's or a person's, run on its own context, naming
  a tincture as far as that context reaches (a key narrowed to named
  tools opens only a listed tincture's route).

  The arguments are the gate's cast of the declared operation's
  (`Opus.Providers.Tincture`); the gate is their one validator, and the
  dependency's `function` and `args` become the run's call document
  (`Prima.Call`), whose function is refused here when it is not a
  canonical name. A
  context that has entered a guest refuses.

  A run that completes answers the reagent's result itself, in its JSON
  form, whatever its case, an `err` among them: it is what the page
  resolves with (`Prima.TinctureWire.result/1`), and nothing of the run
  beside it is the page's. A run that broke, and every refusal of CYFR's,
  is a `%Prima.Refusal{}`: the surface renders it, the gate logs the call
  and correlates it by its own request id, and this module emits the
  invocation's telemetry.
  """

  require Logger

  alias Sanctum.Context

  @typedoc "The reagent's result, in its JSON form."
  @type result :: term()

  @start [:cyfr, :opus, :tincture, :invoke, :start]
  @stop [:cyfr, :opus, :tincture, :invoke, :stop]

  @doc """
  Invoke `args["function"]` of `args["reference"]` with `args["args"]`,
  rooted at the manifest of the tincture
  `args["publisher"]`/`args["tincture_name"]`, as the caller `ctx` admits
  (moduledoc). The arguments are the gate's cast of the declared
  operation's.
  """
  @spec invoke(Context.t(), map()) :: {:ok, result()} | {:error, Prima.Refusal.t()}
  def invoke(%Context{plane: :guest}, _args),
    do: {:error, refusal({:guest_plane_call, "tincture"})}

  def invoke(%Context{} = ctx, args) do
    %{
      "publisher" => publisher,
      "tincture_name" => name,
      "reference" => reference,
      "function" => function,
      "args" => call_args
    } = args

    with :ok <- framed(ctx, publisher, name),
         {:ok, call} <- Opus.Provider.call(function, call_args),
         {:ok, tincture} <- found(Sanctum.TinctureAccess.get_private(ctx, publisher, name)) do
      run(ctx, tincture, reference, call)
    else
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  # A frame's call names its own tincture, or nothing runs.
  defp framed(%Context{frame_ref: nil}, _publisher, _name), do: :ok
  defp framed(%Context{frame_ref: %{publisher: publisher, name: name}}, publisher, name), do: :ok
  defp framed(%Context{}, _publisher, _name), do: {:error, :not_found}

  # The run's context and the caller handed to it. A frame's run is its
  # tincture's: the tincture's own context, correlated by the request the
  # gate filed this call under and started on the frame's admission path
  # (the root's row records the frame's origin), its caller the tincture
  # the frame's credential pins. Any other caller's run is on its own
  # context, whose key, device or person `Opus.Record` names the caller.
  defp runs_as(%Context{frame_ref: %{publisher: publisher, name: name}} = ctx, tincture) do
    run_ctx = %{
      Sanctum.build_tincture_context(ctx, tincture)
      | request_id: ctx.request_id,
        origin: ctx.origin
    }

    {run_ctx, [caller: {:tincture, %{publisher: publisher, name: name}}]}
  end

  defp runs_as(%Context{} = ctx, _tincture), do: {ctx, []}

  # A refusal reads as absence; a store that cannot answer stays
  # unavailable.

  defp found({:ok, tincture}), do: {:ok, tincture}
  defp found({:error, :unavailable}), do: {:error, :unavailable}
  defp found({:error, _refused}), do: {:error, :not_found}

  # `ctx` is the caller's, as the gate admitted it, which the run's
  # identity derives from.
  defp run(ctx, tincture, reference, call) do
    tincture_ref = Prima.EntryRef.build("t", tincture.publisher, tincture.name)
    {run_ctx, caller} = runs_as(ctx, tincture)

    if is_binary(run_ctx.request_id), do: Prima.LoggerContext.set_request_id(run_ctx.request_id)
    Prima.LoggerContext.set_from_context(run_ctx)

    meta = %{
      instance: run_ctx.instance,
      request_id: run_ctx.request_id,
      tincture_ref: tincture_ref,
      reference: reference,
      athanor_id: run_ctx.athanor_id,
      user_id: run_ctx.user_id
    }

    :telemetry.execute(@start, %{system_time: System.system_time()}, meta)
    started = System.monotonic_time()

    # With no worker service answering, dispatch refuses it
    # `:execution_unavailable` before anything is admitted.
    outcome =
      Opus.run_root_edge(
        run_ctx,
        tincture_ref,
        reference,
        call,
        # A frame's invoke names its run: the endpoint minted the id and
        # streams that run's events to the frame. Any other caller's
        # context carries none, and the run takes an id of its own.
        caller ++ [execution_id: ctx.execution_id]
      )

    duration_ms =
      System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)

    finish(outcome, meta, duration_ms)
  end

  defp finish({:ok, %{output: output}}, meta, duration_ms) do
    :telemetry.execute(@stop, %{duration_ms: duration_ms}, Map.put(meta, :status, :ok))
    {:ok, output}
  end

  defp finish({:error, reason}, meta, duration_ms) do
    # Sanitized before `inspect/1`, which would erase the field boundaries
    # the redaction reads.
    unless expected?(reason),
      do: Logger.warning("[Opus.Tincture] refused: #{inspect(Prima.Sanitizer.sanitize(reason))}")

    refusal = refusal(reason)

    :telemetry.execute(
      @stop,
      %{duration_ms: duration_ms},
      Map.merge(meta, %{status: :error, error: refusal})
    )

    {:error, refusal}
  end

  # Every reason is the closed table's.
  defp refusal(reason), do: Sanctum.Refusals.classify(reason)

  # What a caller is told as it is: no worker service answering. Anything
  # else is logged for the operator too.
  defp expected?(:execution_unavailable), do: true
  defp expected?(_reason), do: false
end
