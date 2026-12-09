# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Tincture do
  @moduledoc """
  A tincture invoking one of its dependencies (`invoke/3`).

  The route is the profile the run roots at. `:public` is the tincture's
  public address, whoever calls: the athanor its URL names, read through
  `Sanctum.TinctureAccess.public_context/1`, and the tincture's currently
  published public profile there. The address confers no authority — the
  active public profile admits — the caller's own athanor is not
  consulted, and the run is the public identity's. `:protected` is the
  caller's own athanor and the tincture's owner profile, for a caller
  Sanctum's private-access policy admits. The tincture and its profile are
  read again on every call — a surface's cached tincture is never
  authority — and an absent tincture answers as an inaccessible one does,
  `not_found`; a store that cannot answer is `unavailable`. The profile
  the route selects roots the run and its edge to `reference` decides what
  the dependency may reach (`Opus.run_root_edge/5`).

  The arguments are the gate's cast of the declared operation's
  (`Opus.Providers.Tincture`); the gate is their one validator, and the
  dependency's `function` and `args` become the run's call document
  (`Prima.Call`), whose function is refused here when it is not a
  canonical name. A
  context that has entered a guest refuses; the caller's address
  (`ctx.client_ip`) is what a public profile's per-address rate bucket is
  charged to.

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

  @type route :: :public | :protected

  @typedoc "The reagent's result, in its JSON form."
  @type result :: term()

  @routes [:public, :protected]
  @start [:cyfr, :opus, :tincture, :invoke, :start]
  @stop [:cyfr, :opus, :tincture, :invoke, :stop]

  # A route whose profile does not exist, no longer stands, or was never
  # granted: the tincture is not consented to run under it.
  @unconsented [:no_profile, :no_public_profile]

  @doc """
  Invoke `args["function"]` of `args["reference"]` with `args["args"]` on
  behalf of the tincture `args["publisher"]`/`args["tincture_name"]`,
  rooted at the profile
  `route` selects. The arguments are the gate's cast of the declared
  operation's; `:public` also takes `args["athanor"]`, the tincture's
  public address.
  """
  @spec invoke(Context.t(), map(), route()) :: {:ok, result()} | {:error, Prima.Refusal.t()}
  def invoke(%Context{plane: :guest}, _args, route) when route in @routes,
    do: {:error, refusal({:guest_plane_call, "tincture"})}

  def invoke(%Context{} = ctx, args, route) when route in @routes do
    %{
      "publisher" => publisher,
      "tincture_name" => name,
      "reference" => reference,
      "function" => function,
      "args" => call_args
    } = args

    with {:ok, call} <- Opus.Provider.call(function, call_args),
         {:ok, tincture, source_ctx} <- reread(ctx, route, args, publisher, name) do
      run(ctx, source_ctx, tincture, reference, call, route)
    else
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  # The public route reads under the address's public context, never the
  # caller's; the protected route under the caller's own. A refusal of
  # either reads as absence; a store that cannot answer stays unavailable.
  defp reread(ctx, :public, %{"athanor" => address}, publisher, name) do
    with {:ok, public_ctx} <- Sanctum.TinctureAccess.public_context(ctx.instance, address),
         {:ok, tincture} <- found(Sanctum.TinctureAccess.get_public(public_ctx, publisher, name)) do
      {:ok, tincture, public_ctx}
    end
  end

  defp reread(ctx, :protected, _args, publisher, name) do
    with {:ok, tincture} <- found(Sanctum.TinctureAccess.get_private(ctx, publisher, name)) do
      {:ok, tincture, ctx}
    end
  end

  defp found({:ok, tincture}), do: {:ok, tincture}
  defp found({:error, :unavailable}), do: {:error, :unavailable}
  defp found({:error, _refused}), do: {:error, :not_found}

  # `ctx` is the caller's, as the gate admitted it; `source_ctx` the one
  # the tincture was read under, which the run's identity derives from.
  defp run(ctx, source_ctx, tincture, reference, call, route) do
    tincture_ref = Prima.EntryRef.build("t", tincture.publisher, tincture.name)

    # The run's context is the tincture's, correlated by the request the
    # gate filed this call under, and started on the caller's admission
    # path: the root's row records the caller's origin, not the source's.
    run_ctx = %{
      Sanctum.build_tincture_context(source_ctx, tincture)
      | request_id: ctx.request_id,
        origin: ctx.origin
    }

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
      Opus.run_root_edge(run_ctx, tincture_ref, reference, call,
        route: route,
        client_ip: ctx.client_ip,
        # The tincture is the run's caller, nearer than the key or person
        # behind it: the run's context is the tincture's own, which names
        # no frame.
        caller: {:tincture, %{publisher: tincture.publisher, name: tincture.name}},
        # A frame's invoke names its run: the endpoint minted the id and
        # streams that run's events to the frame. Any other caller's
        # context carries none, and the run takes an id of its own.
        execution_id: ctx.execution_id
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

  # The tincture's own consent refusal keeps the producer's reason; every
  # other reason is the closed table's.
  defp refusal(reason) when reason in @unconsented, do: unconsented(reason)
  defp refusal({:profile_unavailable, _status} = reason), do: unconsented(reason)
  defp refusal(reason), do: Sanctum.Refusals.classify(reason)

  defp unconsented(reason), do: %{Prima.Refusal.classify(:consent_required) | reason: reason}

  # What a caller is told as it is: a profile to grant, no worker service
  # answering. Anything else is logged for the operator too.
  defp expected?(reason) when reason in [:execution_unavailable | @unconsented], do: true
  defp expected?({:profile_unavailable, _status}), do: true
  defp expected?(_reason), do: false
end
