# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Tincture do
  @moduledoc """
  A tincture invoking one of its dependencies (`invoke/2`), for a person
  signed in to this CYFR: the caller's own athanor, for a caller Sanctum's
  private-access policy admits, or, for a visit, the athanor of the
  tincture's owner. The tincture is read again on every call — a
  surface's cached tincture is never authority — and an absent tincture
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

  A visit is a frame whose credential's row names a share
  (`Sanctum.Context`'s `frame.share_id`), never an argument. Its call runs
  as the tincture's owner: the share is read now and the tincture in the
  owner's athanor at the release the frame pinned
  (`Sanctum.TinctureAccess.get_shared/3`), and the run is rooted there on
  the owner's manifest, the owner its principal, the tincture its caller,
  so the owner's own answers, keys, budget, root slot and storage serve
  it, and the visitor chooses nothing of what it may reach. Its root
  names the visitor and counts one use of the share under its caps in its
  admission's transaction, which reads the share again and the frame's
  credential row, named by the id the context's frame carries
  (`Arca.Execution.admit/3`): a share revoked, narrowed or no longer
  holding the visitor, and a frame whose credential ended since the call
  was admitted (the window closed or suspended, the visitor signed out),
  refuse the run, with nothing run or counted, as a missing tincture.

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
         {:ok, reach} <- reach(ctx, publisher, name) do
      run(ctx, reach, reference, call)
    else
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  # What the call reaches: for a visit's frame, the share's tincture at the
  # frame's pin, read through the share now, beside its owner's context
  # and the share; for any other caller, the tincture of its own athanor.
  defp reach(%Context{frame: %{} = frame} = ctx, publisher, name) do
    case Map.get(frame, :share_id) do
      nil -> own(ctx, publisher, name)
      share_id -> visit(ctx, share_id, frame, publisher, name)
    end
  end

  defp reach(%Context{} = ctx, publisher, name), do: own(ctx, publisher, name)

  defp own(ctx, publisher, name) do
    with {:ok, tincture} <- found(Sanctum.TinctureAccess.get_private(ctx, publisher, name)),
         do: {:ok, %{tincture: tincture}}
  end

  # The share's tincture must be the one the frame pins; the owner never
  # visits their own (`:own`), and a share of another tincture is none of
  # this frame's.
  defp visit(ctx, share_id, frame, publisher, name) do
    pin = %{version: frame.reference.version, version_digest: frame.version_digest}

    case Sanctum.TinctureAccess.get_shared(ctx, share_id, pin) do
      {:ok, %{tincture: %{publisher: ^publisher, name: ^name}} = visit} -> {:ok, visit}
      {:error, :unavailable} -> {:error, :unavailable}
      _refused -> {:error, :not_found}
    end
  end

  # A frame's call names its own tincture, or nothing runs.
  defp framed(%Context{frame_ref: nil}, _publisher, _name), do: :ok
  defp framed(%Context{frame_ref: %{publisher: publisher, name: name}}, publisher, name), do: :ok
  defp framed(%Context{}, _publisher, _name), do: {:error, :not_found}

  # The run's context, the tincture it roots at and the options handed to
  # it. A visit's run is the owner's: the tincture's own context built
  # from the owner's, rooted at the release the frame pinned, its caller
  # the tincture, naming the share's use its admission verifies and counts,
  # its visitor the person the run is for, from the frame whose credential
  # row the gate read, which the admission reads again. Any other frame's run is its tincture's: the tincture's own
  # context, correlated by the request the gate filed this call under and
  # started on the frame's admission path (the root's row records the
  # frame's origin, and its calls the frame's door), its caller the
  # tincture the frame's credential pins.
  # Any other caller's run is on its own context, whose key, device or
  # person `Opus.Record` names the caller.
  defp runs_as(%Context{} = ctx, %{tincture: tincture, owner: owner, share: share}) do
    run_ctx = %{
      Sanctum.build_tincture_context(owner, tincture)
      | request_id: ctx.request_id,
        origin: ctx.origin,
        via: ctx.via
    }

    {run_ctx, Prima.EntryRef.build("t", tincture.publisher, tincture.name, tincture.version),
     [
       caller: {:tincture, %{publisher: tincture.publisher, name: tincture.name}},
       share_use: %{
         share_id: share.id,
         user_id: ctx.user_id,
         admitted: %{audience: share.audience, thread_id: share.thread_id},
         credential_id: ctx.frame.id
       }
     ]}
  end

  defp runs_as(%Context{frame_ref: %{publisher: publisher, name: name}} = ctx, %{
         tincture: tincture
       }) do
    run_ctx = %{
      Sanctum.build_tincture_context(ctx, tincture)
      | request_id: ctx.request_id,
        origin: ctx.origin,
        via: ctx.via
    }

    {run_ctx, Prima.EntryRef.build("t", tincture.publisher, tincture.name),
     [caller: {:tincture, %{publisher: publisher, name: name}}]}
  end

  defp runs_as(%Context{} = ctx, %{tincture: tincture}),
    do: {ctx, Prima.EntryRef.build("t", tincture.publisher, tincture.name), []}

  # A refusal reads as absence; a store that cannot answer stays
  # unavailable.

  defp found({:ok, tincture}), do: {:ok, tincture}
  defp found({:error, :unavailable}), do: {:error, :unavailable}
  defp found({:error, _refused}), do: {:error, :not_found}

  # `ctx` is the caller's, as the gate admitted it, which the run's
  # identity derives from.
  defp run(ctx, reach, reference, call) do
    {run_ctx, tincture_ref, root_opts} = runs_as(ctx, reach)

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
        root_opts ++ [execution_id: ctx.execution_id]
      )

    duration_ms =
      System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)

    finish(answered(outcome), meta, duration_ms)
  end

  # A visit whose share no longer admits its visitor at admission is
  # answered as a missing tincture, as every refusal of a visit is.
  defp answered({:error, :share_not_admitted}), do: {:error, :not_found}
  defp answered(outcome), do: outcome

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

  # What a caller is told as it is: no worker service answering, a visit
  # refused at admission, a share's cap reached. Anything else is logged
  # for the operator too.
  defp expected?(reason) when reason in [:execution_unavailable, :not_found, :connection_cap],
    do: true

  defp expected?(_reason), do: false
end
