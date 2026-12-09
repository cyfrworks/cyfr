# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.ExecutionEventsController do
  @moduledoc """
  SSE endpoint for streaming execution events.

  `GET /api/executions/:id/events` — subscribes to the execution's
  stream, replays what a client at its cursor has yet to see, and streams
  SSE until a terminal lifecycle event (`execution.completed`, `.failed`,
  `.cancelled`, `.lapsed`, `.result_lost`).

  An event's `id` is its number: a durable row's `<seq>`, a delta's
  `<durable>.<n>`. `Last-Event-ID` resumes from either; the durable rows
  after it are replayed in order, then the deltas still buffered under
  the last of them. Delivery is in commit order whatever order
  publications arrive in: a live event that does not immediately follow
  the cursor is a trigger to read the rows again.

  An open stream holds the caller's standing to the same rule the
  console does (`CyfrWeb.ContextGuard.watch/1`): it revalidates on every
  standing announcement about its caller and at least every thirty
  seconds, and a refusal ends it as the deadline does — the client's
  reconnect is then answered by the authentication plug.
  """

  use Emissary.Web, :controller

  require CyfrWeb.ContextGuard

  alias CyfrWeb.ContextGuard

  @keep_alive_interval_ms CyfrWeb.SSE.keep_alive_ms()
  @terminal_types Arca.ExecutionEvents.terminal_types()

  def stream(conn, %{"id" => execution_id}) do
    cond do
      not Opus.available?() ->
        CyfrWeb.ApiError.send(
          conn,
          503,
          :execution_unavailable,
          nil
        )

      true ->
        ctx = conn.assigns[:context]

        with {:auth, %Sanctum.Context{authenticated: true} = ctx} <- {:auth, ctx},
             :ok <- may_read_runs(ctx),
             {:exec, %{id: _} = exec} <-
               {:exec, Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), execution_id)},
             :ok <- authorize_execution_read(ctx, exec),
             :ok <- CyfrWeb.SSE.claim_slot(:sse_slot, ctx, :opus_events_max_concurrent) do
          cursor = parse_last_event_id(conn)

          # The slot goes with the stream on every path, so a kept-alive
          # connection's next request is counted afresh.
          try do
            conn
            |> CyfrWeb.SSE.open()
            |> stream_events(ctx, execution_id, cursor, exec)
          after
            CyfrWeb.SSE.release_slot(:sse_slot, ctx)
          end
        else
          {:auth, _} ->
            CyfrWeb.ApiError.send(conn, 401, :unauthenticated, nil)

          {:refused, refusal} ->
            CyfrWeb.ApiError.send(conn, 403, refusal, nil)

          # Non-existent and not-yours both return 404 to avoid leaking which
          # execution IDs exist in the system via 403/404 distinction.
          {:exec, nil} ->
            CyfrWeb.ApiError.send(conn, 404, :not_found, nil)

          # The lookup is `with_db_rescue`-wrapped, so a store that cannot
          # answer arrives here rather than raising. It is neither "no such
          # execution" nor "not yours" — saying 404 would tell a caller their
          # execution is gone during a blip — so it answers the same 503 the
          # engine-unavailable branch above does.
          {:exec, {:error, :database_error}} ->
            CyfrWeb.ApiError.send(conn, 503, :unavailable, nil)

          {:error, :forbidden} ->
            CyfrWeb.ApiError.send(conn, 404, :not_found, nil)

          {:error, :stream_limit} ->
            CyfrWeb.ApiError.send(
              conn,
              429,
              :stream_limit,
              nil
            )
        end
    end
  end

  # A credential without `:storage_read` reads no run's events, and is told
  # so before the id is looked up: the refusal is the same for a run that
  # exists and one that does not, so it discloses nothing. An API key's
  # sentence names the scope to make it with.
  defp may_read_runs(%Sanctum.Context{} = ctx) do
    case Sanctum.Context.require_permission(ctx, :storage_read) do
      :ok -> :ok
      {:error, reason} -> {:refused, Sanctum.Refusals.classify(reason, ctx.auth_method)}
    end
  end

  # Single authorization chokepoint: `Sanctum.Context.authorize/3` with the
  # `{:execution, record}` resource requires `:storage_read` and verifies the
  # record's tenant, the caller's own athanor, so a credential of theirs
  # that holds `:storage_read` reads the stream. The chokepoint returns `{:error, String.t()}`; collapse
  # it to the controller's `:forbidden` so both not-found and not-authorized
  # stay 404 (no execution-id existence disclosure).
  defp authorize_execution_read(%Sanctum.Context{} = ctx, %{id: _} = exec) do
    case Sanctum.Context.authorize(ctx, :storage_read, {:execution, exec}) do
      :ok -> :ok
      {:error, _reason} -> {:error, :forbidden}
    end
  end

  # The record's scope, its CYFR and athanor, rides along so unsubscribe
  # targets the SAME tenant-scoped topic subscribe used, and a
  # platform-scoped viewer may carry a different athanor than the record it
  # was authorized to read. The subscription
  # comes first and the replay once, so replay and live never overlap.
  #
  # The lifetime is a timer armed as the stream opens, so a quiet stream
  # ends at its deadline rather than at the next keep-alive. Its message
  # carries a fresh ref: a stale deadline can never end another stream.
  defp stream_events(conn, ctx, execution_id, cursor, exec) do
    scope = Prima.Actor.in_athanor(ctx.instance, exec.athanor_id)
    Opus.subscribe_events(execution_id, scope)
    watch = ContextGuard.watch(ctx)
    stream = {execution_id, scope, watch}
    deadline = arm_deadline(ctx)

    case deliver(conn, execution_id, scope, cursor, :replay, &send_sse_event/2) do
      {conn, cursor, :open} -> event_loop(conn, stream, cursor, deadline)
      {conn, _cursor, _ended} -> close(conn, stream, deadline)
    end
  end

  defp arm_deadline(ctx) do
    ref = make_ref()
    remaining = max(CyfrWeb.SSE.deadline(ctx.instance, :opus_events_max_ms) - now_ms(), 0)
    {ref, Process.send_after(self(), {__MODULE__, :deadline, ref}, remaining)}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # Every exit path closes here. The timer and a deadline message already
  # queued go with the stream, so a kept-alive connection's next request
  # finds neither.
  defp close(conn, {execution_id, scope, watch}, {ref, timer}) do
    Process.cancel_timer(timer)
    flush_deadline(ref)
    Opus.unsubscribe_events(execution_id, scope)
    ContextGuard.unwatch(watch)
    conn
  end

  defp flush_deadline(ref) do
    receive do
      {__MODULE__, :deadline, ^ref} -> :ok
    after
      0 -> :ok
    end
  end

  @typedoc "Where a reader has delivered to: the last durable event and, under it, the last delta."
  @type cursor :: {non_neg_integer(), non_neg_integer()}

  @typedoc """
  Whether a stream goes on: `:open`, `:terminal` once its run's terminal
  event went out, `:gone` once a send failed.
  """
  @type delivered :: :open | :terminal | :gone

  @doc """
  The order rule every reader of an execution's events delivers by: this
  stream, and a frame's invoke (`Emissary.Web.TinctureDataController`).

  `event` is a live event of `execution_id`'s stream, as
  `Cyfr.Bus.ExecutionEvent.event/1` projects it, or `:replay`. The live
  event that immediately follows `cursor` goes straight out, and one
  already delivered (an older prefix, or a delta the replay covered) is
  dropped. Anything else means rows the notification overtook, or a
  prefix this reader has not reached, and everything after the cursor is
  read instead, as `:replay` reads it (`Opus.events_since/4`): the
  durable rows in order, each followed by the deltas still buffered
  under it. So delivery is in commit order whatever order publications
  arrive in, and nothing is sent twice.

  `send` writes one event to `acc` and answers `{:ok, acc}`, or
  `{:error, reason}` when it could not. Answers `acc`, the cursor
  delivered to, and whether the stream goes on.
  """
  @spec deliver(
          acc,
          String.t(),
          Prima.Actor.t(),
          cursor(),
          map() | :replay,
          (acc, map() -> {:ok, acc} | {:error, term()})
        ) :: {acc, cursor(), delivered()}
        when acc: term()
  def deliver(acc, execution_id, scope, cursor, :replay, send) do
    scope.instance
    |> Opus.events_since(execution_id, cursor, scope.athanor_id)
    |> Enum.reduce_while({acc, cursor, :open}, fn event, {acc, cursor, :open} ->
      case sent(acc, cursor, event, send) do
        {acc, cursor, :open} -> {:cont, {acc, cursor, :open}}
        ended -> {:halt, ended}
      end
    end)
  end

  def deliver(acc, execution_id, scope, {durable, n} = cursor, event, send) do
    cond do
      # Already delivered: an older prefix, or a delta the replay covered.
      behind?(event, cursor) -> {acc, cursor, :open}
      # The next durable row, or the next delta under the current prefix.
      next?(event, durable, n) -> sent(acc, cursor, event, send)
      true -> deliver(acc, execution_id, scope, cursor, :replay, send)
    end
  end

  defp sent(acc, cursor, event, send) do
    case send.(acc, event) do
      {:ok, acc} ->
        {acc, cursor_after(event, cursor), if(terminal_event?(event), do: :terminal, else: :open)}

      {:error, _} ->
        {acc, cursor, :gone}
    end
  end

  # A live event is a trigger, delivered by the order rule (`deliver/6`).
  # The deadline message bounds a stream whose execution never reaches a
  # terminal event — the client reconnects with Last-Event-ID and misses
  # nothing.
  #
  # The caller's standing is watched the whole time: a standing
  # announcement about them, or the watch's periodic recheck, revalidates,
  # and a refusal ends the stream the way the deadline does.
  defp event_loop(conn, {execution_id, scope, watch} = stream, cursor, {ref, _timer} = deadline) do
    receive do
      {__MODULE__, :deadline, ^ref} ->
        close(conn, stream, deadline)

      %Cyfr.Bus.ExecutionEvent{} = live ->
        event = Cyfr.Bus.ExecutionEvent.event(live)

        case deliver(conn, execution_id, scope, cursor, event, &send_sse_event/2) do
          {conn, cursor, :open} -> event_loop(conn, stream, cursor, deadline)
          {conn, _cursor, _ended} -> close(conn, stream, deadline)
        end

      message when ContextGuard.standing_message(message) ->
        case ContextGuard.standing(message, watch) do
          {:ok, watch} -> event_loop(conn, {execution_id, scope, watch}, cursor, deadline)
          {:refused, _reason} -> close(conn, stream, deadline)
          :ignore -> event_loop(conn, stream, cursor, deadline)
        end
    after
      @keep_alive_interval_ms ->
        case chunk(conn, CyfrWeb.SSE.keep_alive_comment()) do
          {:ok, conn} ->
            event_loop(conn, stream, cursor, deadline)

          {:error, _} ->
            close(conn, stream, deadline)
        end
    end
  end

  defp behind?(%{durable: d, delta: nil}, {durable, _n}), do: d <= durable

  defp behind?(%{durable: d, delta: delta}, {durable, n}),
    do: d < durable or (d == durable and delta <= n)

  defp behind?(_event, _cursor), do: false

  defp next?(%{durable: d, delta: nil}, durable, _n), do: d == durable + 1
  defp next?(%{durable: d, delta: delta}, durable, n), do: d == durable and delta == n + 1
  defp next?(_event, _durable, _n), do: false

  defp cursor_after(%{durable: d, delta: nil}, _cursor), do: {d, 0}
  defp cursor_after(%{durable: d, delta: delta}, _cursor), do: {d, delta}
  defp cursor_after(_event, cursor), do: cursor

  defp terminal_event?(%{type: type}), do: type in @terminal_types

  defp send_sse_event(conn, event) do
    data =
      case Jason.encode(event.data) do
        {:ok, encoded} -> encoded
        {:error, _} -> ~s({"error":"Event data not serializable"})
      end

    sse_message = "id: #{event.sequence}\nevent: #{event.type}\ndata: #{data}\n\n"
    chunk(conn, sse_message)
  end

  # `Last-Event-ID` is `<durable>` or `<durable>.<n>`: the last durable
  # event delivered and, under it, the last delta. Anything else resumes
  # from the start.
  defp parse_last_event_id(conn) do
    case get_req_header(conn, "last-event-id") do
      [val | _] -> parse_cursor(val)
      [] -> {0, 0}
    end
  end

  @spec parse_cursor(String.t()) :: {non_neg_integer(), non_neg_integer()}
  defp parse_cursor(value) when is_binary(value) do
    case String.split(value, ".", parts: 2) do
      [durable] -> {parse_int(durable), 0}
      [durable, n] -> {parse_int(durable), parse_int(n)}
    end
  end

  defp parse_int(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> 0
    end
  end
end
