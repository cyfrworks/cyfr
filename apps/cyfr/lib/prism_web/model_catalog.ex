# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ModelCatalog do
  @moduledoc """
  One loader for the model catalogue the pickers show.

  Callers use `load/2` to request models and `parse/1` to decode the
  resulting message.

  The catalogue is `Aqua.models/1`: each of Aqua's brains, the model
  reagents of its fixed list (`Aqua.Models`), asked for its models as
  Aqua once the person's standing answers cover its key's line. A pane
  asks for it on every mount — every thread
  switch — so a run's answer is kept per CYFR and athanor in `Arca.Cache` for a
  short while (`ttl_ms/0`): a hit is delivered to the caller's mailbox at
  once, with no run and no deadline armed, and a key bound or dropped in
  the meantime is seen when the entry lapses or `forget/2` is called. A
  run that began before a `forget/2` does not keep what it lists.
  """

  # If a provider hangs, the picker settles on the stored model instead
  # of staying empty. One deadline for the whole listing.
  @timeout_ms 60_000

  # Short: long enough that switching threads does not run the listing
  # again, short enough that a key bound on the Aqua page shows in the
  # picker within the minute even where nothing calls `forget/2`.
  @ttl_ms :timer.minutes(1)

  # How long a forget is remembered: longer than any run of the listing
  # that began before it can still be out.
  @forgotten_ms :timer.minutes(30)

  @doc "How long one athanor's catalogue is kept, in milliseconds."
  @spec ttl_ms() :: pos_integer()
  def ttl_ms, do: @ttl_ms

  @doc """
  Load the catalogue for the calling LiveView under `ask`, the caller's
  own number for this load. Sends `{:list_models_result, tag, ask,
  result}` — at once from the cache, else from a supervised run that also
  arms a `{:task_timeout, :models, ask}` deadline. A caller may have two
  loads out at once: the answers and deadlines arrive in any order, and
  the number says which was asked last.
  The load never waits on the worker service: whether one answers is
  asked inside the run, so a worker that hangs holds no page's mount, and
  one that is down or silent answers `{:error, :execution_unavailable}`
  there, which is not kept. The run belongs to the page that asked: when
  the page goes away the run ends, starts nothing and keeps nothing; two
  pages asking at once run one each. A context with no athanor has nothing to
  load, and the caller's `:models_loaded` should be set — signalled by
  `:unavailable`. `tag` is the focus the catalogue was read for
  (`CyfrWeb.ContextGuard.capture/1`); the caller takes the result through
  `CyfrWeb.ContextGuard.deliver/3`, so a catalogue read for one athanor is
  never shown under another.
  """
  @spec load(Sanctum.Context.t(), term()) :: :ok | :unavailable
  def load(%Sanctum.Context{instance: instance, athanor_id: athanor_id} = ctx, ask)
      when is_binary(athanor_id) do
    tag = CyfrWeb.ContextGuard.capture(ctx)

    case Arca.Cache.get(key(instance, athanor_id)) do
      {:ok, result} ->
        send(self(), {:list_models_result, tag, ask, {:ok, result}})
        :ok

      :miss ->
        run(ctx, tag, ask)
    end
  end

  # No athanor, no catalogue: nothing to run it against and nowhere to keep
  # it — answered here rather than raised inside the task, which would
  # leave the caller waiting out the deadline.
  def load(%Sanctum.Context{}, _ask), do: :unavailable

  @doc "The catalogue kept now for `ctx`'s athanor, as `parse/1` gives it: with none kept, one that says nothing."
  @spec kept(Sanctum.Context.t()) :: %{models: map(), refs: map(), errors: map(), refused: map()}
  def kept(%Sanctum.Context{instance: instance, athanor_id: athanor_id}) do
    case Arca.Cache.get(key(instance, athanor_id)) do
      {:ok, result} -> parse(result)
      :miss -> parse(nil)
    end
  end

  defp run(%Sanctum.Context{instance: instance, athanor_id: athanor_id} = ctx, tag, ask) do
    lv = self()
    logger_metadata = Prima.LoggerContext.capture()
    began = began(instance, athanor_id)

    Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
      # The run is the asking page's: linked to it, it ends when the page
      # does (a LiveView ends on a shutdown), with nothing started or kept
      # past that; a page already gone ends it here. Its own failure is
      # unlinked first, so a raise ends the run and never the page.
      Process.link(lv)

      try do
        Prima.LoggerContext.restore(logger_metadata)

        result =
          if Opus.available?(), do: Aqua.models(ctx), else: {:error, :execution_unavailable}

        with {:ok, catalogue} <- result, do: remember(instance, athanor_id, catalogue, began)
        send(lv, {:list_models_result, tag, ask, result})
      catch
        kind, reason ->
          Process.unlink(lv)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end)

    Process.send_after(lv, {:task_timeout, :models, ask}, @timeout_ms)
    :ok
  end

  @doc """
  What a run takes as it begins, for `remember/4`: the mark of the last
  `forget/2` of `instance`'s `athanor_id`.
  """
  @spec began(Prima.Instance.t(), String.t()) :: term()
  def began(%Prima.Instance{} = instance, athanor_id) when is_binary(athanor_id),
    do: Arca.Cache.get(forgotten(instance, athanor_id))

  @doc """
  Keep what a run answered for `instance`'s `athanor_id`, as the next
  `load/2` will read it. With `began` (`began/2`, taken as the run
  began), it is kept only when no `forget/2` came since: a key bound or
  replaced while the run was out makes its listing the old key's.
  """
  @spec remember(Prima.Instance.t(), String.t(), term()) :: :ok
  def remember(%Prima.Instance{} = instance, athanor_id, catalogue) when is_binary(athanor_id) do
    Arca.Cache.put(key(instance, athanor_id), catalogue, @ttl_ms)
    :ok
  end

  @spec remember(Prima.Instance.t(), String.t(), term(), term()) :: :ok
  def remember(%Prima.Instance{} = instance, athanor_id, catalogue, began)
      when is_binary(athanor_id) do
    if began(instance, athanor_id) == began,
      do: remember(instance, athanor_id, catalogue),
      else: :ok
  end

  @doc """
  Drop `instance`'s kept catalogue of `athanor_id` — a key was bound,
  replaced or removed; the next `load/2` there runs, and a run already out
  does not keep what it lists (`remember/4`).
  """
  @spec forget(Prima.Instance.t(), String.t()) :: :ok
  def forget(%Prima.Instance{} = instance, athanor_id) when is_binary(athanor_id) do
    mark = System.unique_integer([:monotonic])
    Arca.Cache.put(forgotten(instance, athanor_id), mark, @forgotten_ms)
    Arca.Cache.invalidate(key(instance, athanor_id))
    :ok
  end

  @doc """
  Decode a `{:list_models_result, tag, ask, {:ok, result}}` payload into
  `%{models: %{provider => [model_id]}, refs: %{provider => ref}, errors:
  %{provider => sentence}, refused: %{provider => sentence}}` — every
  part, so a page cannot silently drop one again. `refused` is what a
  provider that refused the key said, and `errors` what any other that
  listed no models said instead.
  """
  @spec parse(term()) :: %{models: map(), refs: map(), errors: map(), refused: map()}
  def parse(result) when is_map(result) do
    models =
      (result["models"] || %{})
      |> Enum.filter(fn {_provider, ids} -> is_list(ids) end)
      |> Map.new(fn {provider, ids} -> {provider, Enum.filter(ids, &is_binary/1)} end)

    %{
      models: models,
      refs: result["refs"] || %{},
      errors: sentences(result["errors"]),
      refused: sentences(result["refused"])
    }
  end

  def parse(_), do: %{models: %{}, refs: %{}, errors: %{}, refused: %{}}

  defp sentences(by_provider) do
    (by_provider || %{})
    |> Enum.filter(fn {_provider, sentence} -> is_binary(sentence) end)
    |> Map.new()
  end

  # Spelled here rather than in `Arca.Cache.Keys`: the entry is the
  # console's own read-through, nothing else reads or sweeps it by shape.
  # Under the CYFR's id: two CYFRs hold athanors of one id.
  defp key(%Prima.Instance{id: id}, athanor_id), do: {id, {:model_catalog, athanor_id}}

  defp forgotten(%Prima.Instance{id: id}, athanor_id),
    do: {id, {:model_catalog_forgotten, athanor_id}}
end
