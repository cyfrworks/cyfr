# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.TinctureDataController do
  @moduledoc """
  The tincture data routes, `Prima.TinctureWire`'s endpoint side:

      POST /_f/v1/invoke               — call a reagent the tincture declares
      POST /_f/v1/action               — run a system action the tincture declares
      GET  /_f/v1/socket               — an app's stream connection
      GET  /_f/v1/o/:frame_id/socket   — a canvas's stream connection

  A connection's upgrade admits nothing here: it is handed to its socket
  (`Emissary.Web.FrameSocket`), which admits each subscription it carries.

  ## Who is asking

  A frame presents its per-open credential as a bearer and nothing else,
  established with the version it opened and the grant it opened under
  (`Emissary.Web.FrameAdmission.frame/3`): a bearer copied out of its
  frame carries exactly that authority and nothing wider.

  A public tincture's page names the tincture as `public` and presents no
  bearer: it is admitted only for a tincture that is public, under the
  address's public context (`Sanctum.TinctureAccess`), and never under a
  viewer's session — no route here reads a cookie. A request with neither
  is refused as `no_frame`; one with both is refused unread.

  ## What it may reach

  Under that grant, the tincture's declaration bounds what it reaches:
  an invoke names a reagent among its `dependencies.static`
  (`Compendium.tincture_invokes?/2`) and an action one of its `actions`.
  Anything else is refused before dispatch. An admitted invoke runs
  through the gate's `tincture` operation (`invoke_protected` for a frame,
  `invoke_public` for a public page) with the reagent's reference, the
  function's canonical name and its arguments, which the run takes as its
  call document (`Prima.Call`); an action through the gate under the
  frame's context.

  ## A frame's run as it happens

  A frame's invoke is answered with its run's events as they happen and
  then its answer, as lines (`Prima.TinctureWire.stream_type/0`). The
  endpoint mints the run's id before it calls the gate
  (`Sanctum.Context`'s `execution_id`), hears that run's events from
  before the gate dispatches it, in its execution stream's order
  (`Emissary.Web.ExecutionEventsController.deliver/6`), and calls the
  gate in a task the endpoint is not linked to, so the endpoint's end
  never ends the run. A refusal before admission, when the run left no
  event, is answered as one refusal at its status; anything else is
  answered `200`. The stream holds its frame as the frame's stream
  connection does (`Emissary.Web.FrameSocket`): it hears its person's
  standing and its own credential suspended or revoked, establishes the
  frame again on such news and before an event once its context is past
  its freshness bound, and ends with the refusal as its last line when
  the frame no longer stands, while the run goes on to its end. A
  public page's invoke and an action are answered once, when the gate
  has answered.

  A canvas (a tincture that declares the `tincture.canvas` block) invokes
  no reagent and runs no operation, whatever its declaration names:
  these routes refuse its frame's credential `forbidden`
  (`canvas_path_required`). It reads its streams over its own stream
  connection alone.

  ## Limits

  Each request is charged the invocation rate of its frame credential, or
  of a public page's address and tincture
  (`Emissary.Web.FrameAdmission.charge/1`), refused over its bound with a
  typed refusal.

  Every answer, a refusal included, is the wire's own shape; a refusal
  made here is the request's one recorded decision
  (`CyfrWeb.Plugs.CallIdentity`), and a refusal the gate made is the
  gate's.
  """

  use Emissary.Web, :controller

  @behaviour CyfrWeb.ErrorRenderer

  alias Cyfr.Bus.{AthanorArchived, CallerInvalidated, ExecutionEvent, FrameCredential, Session}
  alias CyfrWeb.Plugs.CallIdentity
  alias Emissary.Web.{ExecutionEventsController, FrameAdmission, FrameSocket}
  alias Prima.TinctureWire
  alias Sanctum.Context

  @doc "Call a function of a reagent the tincture declares."
  @spec invoke(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def invoke(conn, _params), do: handle(conn, :invoke)

  @doc "Run a system action the tincture declares."
  @spec system_action(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def system_action(conn, _params), do: handle(conn, :action)

  @doc "Upgrade to an app's stream connection."
  @spec socket(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def socket(conn, _params), do: upgrade(conn, :shared)

  @doc "Upgrade to the stream connection of the canvas open the path's `frame_id` names."
  @spec canvas_socket(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def canvas_socket(conn, %{"frame_id" => frame_id}), do: upgrade(conn, {:canvas, frame_id})

  # A request that is no WebSocket upgrade is refused in the wire's shape.
  defp upgrade(conn, path) do
    case WebSockAdapter.UpgradeValidation.validate_upgrade(conn) do
      :ok -> FrameSocket.upgrade(conn, path)
      {:error, sentence} -> refuse(conn, Prima.Refusal.classify({:invalid_argument, sentence}))
    end
  end

  # ---------------------------------------------------------------------------
  # The wire's refusal, as a renderer
  # ---------------------------------------------------------------------------

  @doc """
  Render `reason` as the wire's refusal, at `status`, as a refusal made
  before the gate: recorded once as the request's decision
  (`CyfrWeb.Plugs.CallIdentity.refused/2`). The pipeline's rate limit
  renders through it, so a throttled frame reads the same shape.
  """
  @impl true
  def send(%Plug.Conn{} = conn, status, reason, _message) do
    refusal = %{Sanctum.Refusals.classify(reason) | stage: :admission}

    conn
    |> CallIdentity.refused(refusal)
    |> answer(status, refusal)
  end

  @doc "Render `reason` as `send/4` does and halt the pipeline."
  @impl true
  def halt(%Plug.Conn{} = conn, status, reason, message) do
    conn
    |> __MODULE__.send(status, reason, message)
    |> Plug.Conn.halt()
  end

  defp answer(conn, status, %Prima.Refusal{} = refusal) do
    conn
    |> retry_after(refusal.reason)
    |> challenge(status)
    |> put_status(status)
    |> json(TinctureWire.refusal(refusal))
  end

  # A refusal made here, before the gate.
  defp refuse(conn, %Prima.Refusal{} = refusal),
    do: __MODULE__.send(conn, Prima.Refusal.http_status(refusal.class), refusal, nil)

  # A refusal the gate made and recorded.
  defp refused_by_gate(conn, reason) do
    refusal = Sanctum.Refusals.classify(reason)

    conn
    |> CallIdentity.decided()
    |> answer(Prima.Refusal.http_status(refusal.class), refusal)
  end

  defp retry_after(conn, {:rate_limited, seconds}) when is_integer(seconds),
    do: put_resp_header(conn, "retry-after", Integer.to_string(seconds))

  defp retry_after(conn, _reason), do: conn

  # RFC 9110 §15.5.2: a 401 MUST carry at least one challenge.
  defp challenge(conn, 401), do: put_resp_header(conn, "www-authenticate", "Bearer")
  defp challenge(conn, _status), do: conn

  # ---------------------------------------------------------------------------
  # Admission
  # ---------------------------------------------------------------------------

  defp handle(conn, kind) do
    case admit(conn, kind) do
      {:ok, conn, request, caller} -> dispatch(conn, kind, request, caller)
      {:error, conn, refusal} -> refuse(conn, refusal)
    end
  end

  # In order: the body, who is asking, where it may ask, the charge, then
  # the grant. The charge follows the caller, so a frame's undeclared
  # attempts count against it too.
  defp admit(conn, kind) do
    with {:ok, request} <- decode(conn, kind),
         conn = names_run(conn, kind, request),
         {:ok, caller} <- caller(conn, request) do
      conn = assign(conn, :context, caller.ctx)

      with :ok <- placed(caller),
           :ok <- FrameAdmission.charge(caller),
           :ok <- granted(kind, request, caller) do
        {:ok, conn, request, caller}
      else
        {:error, refusal} -> {:error, conn, refusal}
      end
    else
      {:error, refusal} -> {:error, conn, refusal}
    end
  end

  # A frame's invoke names the run it starts: the id is minted here,
  # before the frame's context is stamped, which copies it
  # (`CyfrWeb.Plugs.CallIdentity.stamp/2`). A public page's invoke and an
  # action name none, so their contexts carry none.
  defp names_run(conn, :invoke, request) do
    if is_nil(Map.get(request, :public)),
      do: assign(conn, :execution_id, Prima.UUID7.execution_id()),
      else: conn
  end

  defp names_run(conn, :action, _request), do: conn

  defp decode(conn, kind) do
    case TinctureWire.decode_request(kind, conn.body_params) do
      {:ok, request} -> {:ok, request}
      {:error, sentence} -> {:error, Prima.Refusal.classify({:invalid_argument, sentence})}
    end
  end

  defp caller(conn, request) do
    case {bearer(conn), Map.get(request, :public)} do
      {{:ok, bearer}, nil} ->
        with {:ok, caller} <-
               FrameAdmission.frame(
                 CyfrWeb.Ingress.instance!(conn),
                 bearer,
                 Sanctum.ClientIp.resolve(conn),
                 entry: Sanctum.ClientIp.ingress(conn)
               ) do
          {:ok, %{caller | ctx: CallIdentity.stamp(conn, caller.ctx)}}
        end

      {:none, %{} = public} ->
        public_caller(conn, public)

      {:none, nil} ->
        {:error, FrameAdmission.no_frame()}

      {:invalid, _public} ->
        {:error, Prima.Refusal.classify(:invalid_credential)}

      {{:ok, _bearer}, %{}} ->
        {:error,
         Prima.Refusal.classify(
           {:invalid_argument,
            "A request carries a frame credential or names a public tincture, not both"}
         )}
    end
  end

  defp bearer(conn) do
    case get_req_header(conn, TinctureWire.bearer_header()) do
      [] ->
        :none

      [value] ->
        case TinctureWire.read_bearer(value) do
          {:ok, bearer} -> {:ok, bearer}
          :error -> :invalid
        end

      _several ->
        :invalid
    end
  end

  # A public tincture's page: the tincture must be public in the athanor
  # its address names, and nothing runs under anything but that
  # address's public context.
  defp public_caller(conn, %{athanor: athanor, publisher: publisher, name: name}) do
    client_ip = Sanctum.ClientIp.resolve(conn)

    with {:ok, public_ctx} <-
           Sanctum.TinctureAccess.public_context(CyfrWeb.Ingress.instance!(conn), athanor),
         {:ok, tincture} <- Sanctum.TinctureAccess.get_public(public_ctx, publisher, name),
         {:ok, declaration} <- FrameAdmission.declaration(tincture.manifest) do
      ctx = FrameAdmission.interactive(CallIdentity.stamp(conn, public_ctx))

      {:ok,
       %{
         ctx: %{ctx | client_ip: client_ip},
         route: :public,
         address: athanor,
         tincture: %{publisher: publisher, name: name},
         manifest: tincture.manifest,
         declaration: declaration,
         rate_key: {:public, public_ctx.athanor_id, publisher, name, client_ip}
       }}
    else
      {:error, %Prima.Refusal{} = refusal} ->
        {:error, refusal}

      {:error, :unavailable} ->
        {:error, Prima.Refusal.classify(:unavailable)}

      {:error, _absent_or_private} ->
        {:error, Prima.Refusal.classify({:not_found, "Tincture", "#{publisher}/#{name}"})}
    end
  end

  # A canvas invokes and runs nothing: its frame reaches no route here.
  defp placed(%{route: :protected, declaration: declaration}) do
    if FrameAdmission.canvas?(declaration),
      do: {:error, FrameAdmission.canvas_path_required()},
      else: :ok
  end

  defp placed(%{route: :public}), do: :ok

  # ---------------------------------------------------------------------------
  # The grant: the tincture's declaration
  # ---------------------------------------------------------------------------

  defp granted(:invoke, %{ref: ref}, %{manifest: manifest}) do
    if Compendium.tincture_invokes?(manifest, ref),
      do: :ok,
      else: {:error, Prima.Refusal.undeclared(:reagent)}
  end

  defp granted(:action, %{operation: operation}, %{declaration: declaration}) do
    if operation in declaration.actions,
      do: :ok,
      else: {:error, Prima.Refusal.undeclared(:action)}
  end

  # ---------------------------------------------------------------------------
  # Dispatch
  # ---------------------------------------------------------------------------

  defp dispatch(conn, :invoke, request, caller) do
    %{publisher: publisher, name: name} = caller.tincture

    args =
      %{
        "publisher" => publisher,
        "tincture_name" => name,
        "reference" => request.ref,
        "function" => request.function,
        "args" => request.args
      }
      |> Map.merge(route_args(caller))

    case caller.route do
      :protected -> run(conn, caller, args)
      :public -> call(conn, caller.ctx, "tincture", args)
    end
  end

  defp dispatch(conn, :action, %{operation: operation, args: args}, caller) do
    [tool, action] = String.split(operation, ".", parts: 2)
    call(conn, caller.ctx, tool, Map.put(args, "action", action))
  end

  # The route fixes the profile the run roots at: a frame's is the
  # tincture's owner profile in its own athanor, a public page's the
  # public profile the address names.
  defp route_args(%{route: :public, address: address}),
    do: %{"action" => "invoke_public", "athanor" => address}

  defp route_args(%{route: :protected}), do: %{"action" => "invoke_protected"}

  # The gate authorizes, casts and records the call under the request's
  # own call id; its refusal is its row.
  defp call(conn, ctx, tool, args) do
    case gate(ctx, tool, args) do
      {:ok, result} -> json(conn, TinctureWire.result(result))
      {:error, reason} -> refused_by_gate(conn, reason)
    end
  end

  defp gate(ctx, tool, args),
    do: Sanctum.Gate.call_external(tool, ctx, args, call_id: ctx.call_id)

  # ---------------------------------------------------------------------------
  # A frame's invoke: its run as it happens
  # ---------------------------------------------------------------------------

  # The run's events are heard from before the gate dispatches it, so none
  # is missed, and the gate runs in a task the endpoint is not linked to.
  # Every exit lets go of all of it, the task included, so nothing of this
  # run reaches the connection's next request; the run goes on to its end.
  defp run(conn, %{ctx: %Context{} = ctx} = caller, args) do
    stream = %{
      id: ctx.execution_id,
      scope: Prima.Actor.in_athanor(ctx.instance, ctx.athanor_id),
      caller: caller,
      entry: Sanctum.ClientIp.ingress(conn),
      cursor: {0, 0},
      terminal: false,
      task: nil
    }

    Opus.subscribe_events(stream.id, stream.scope)
    :ok = Cyfr.Bus.subscribe_standing(ctx.instance)
    :ok = Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.frame_credentials(ctx.user_id))

    task =
      Task.Supervisor.async_nolink(Emissary.Web.TaskSupervisor, fn ->
        gate(ctx, "tincture", args)
      end)

    stream = %{stream | task: task}

    try do
      pending(conn, stream)
    after
      let_go(stream)
    end
  end

  # Until the gate answers: its answer is taken whenever it is there,
  # whatever came before it; otherwise each event goes out as it comes,
  # the first answering `200`, and news of the frame's standing is heard.
  defp pending(conn, %{task: task} = stream) do
    case Task.yield(task, 0) do
      nil -> listen(conn, stream)
      outcome -> answered(conn, stream, outcome)
    end
  end

  defp listen(conn, %{id: id, task: %Task{ref: ref}} = stream) do
    receive do
      {^ref, answer} ->
        Process.demonitor(ref, [:flush])
        answered(conn, stream, {:ok, answer})

      {:DOWN, ^ref, :process, _pid, reason} ->
        answered(conn, stream, {:exit, reason})

      %ExecutionEvent{execution_id: ^id} = live ->
        case forward(opened(conn), stream, ExecutionEvent.event(live)) do
          {:ok, conn, stream} -> pending(conn, stream)
          {:halt, conn} -> conn
        end

      %FrameCredential{} = news ->
        listened(conn, stream, news)

      news
      when is_struct(news, Session) or is_struct(news, CallerInvalidated) or
             is_struct(news, AthanorArchived) ->
        listened(conn, stream, news)
    end
  end

  defp listened(conn, stream, news) do
    case on_news(conn, stream, news) do
      {:ok, stream} -> pending(conn, stream)
      {:halt, conn} -> conn
    end
  end

  # News of the frame's standing: news about it establishes the frame
  # again, and a refusal ends the stream on `conn`, after every line
  # already written to it.
  defp on_news(conn, stream, news) do
    case standing(news, stream) do
      {:ok, stream} -> {:ok, stream}
      {:refused, refusal} -> {:halt, ended(conn, refusal)}
    end
  end

  # The gate has answered. A refusal before any event went out, of a run
  # the gate never admitted, is today's one refusal at its status: an
  # admitted run has left an event in the store, a row or a buffered
  # delta, by the time the gate answers for it. The one admitted run that
  # has none yet, one whose handler the gate gave up on between writing
  # its row and its first event, is answered so too: the page reads the
  # same refusal either way, and no storage read of the row is made here,
  # which would be a surface's read of the store. Anything else is answered
  # `200`: every event and every news of the frame's standing already
  # heard, in the order they came, since the replay keeps only the last of
  # a run's deltas while each was broadcast to this stream before it, and
  # a refusal ends the stream after the events that came before it; then
  # every event after the cursor the store holds, to the run's terminal
  # one, and the answer last.
  defp answered(conn, stream, {:exit, _reason}),
    do: answered(conn, stream, {:ok, {:error, :internal_error}})

  defp answered(
         %Plug.Conn{state: :unset} = conn,
         %{id: id, scope: scope} = stream,
         {:ok, {:error, reason}}
       ) do
    if Opus.events_since(scope.instance, id, {0, 0}, scope.athanor_id) == [],
      do: refused_by_gate(conn, reason),
      else: finish(opened(conn), stream, {:error, reason})
  end

  defp answered(conn, stream, {:ok, outcome}), do: finish(opened(conn), stream, outcome)

  defp finish(conn, stream, outcome) do
    with {:ok, conn, stream} <- heard(conn, stream),
         {:ok, conn, stream} <- forward(conn, stream, :replay),
         {:ok, conn, _stream} <- standing_now(conn, stream) do
      written(conn, answer_line(outcome))
    else
      {:halt, conn} -> conn
    end
  end

  defp answer_line({:ok, result}), do: TinctureWire.result(result)
  defp answer_line({:error, reason}), do: TinctureWire.refusal(Sanctum.Refusals.classify(reason))

  # What came before the gate's answer or with it, in the order it came.
  defp heard(conn, %{id: id} = stream) do
    receive do
      %ExecutionEvent{execution_id: ^id} = live ->
        with {:ok, conn, stream} <- forward(conn, stream, ExecutionEvent.event(live)),
             do: heard(conn, stream)

      %FrameCredential{} = news ->
        with {:ok, stream} <- on_news(conn, stream, news), do: heard(conn, stream)

      news
      when is_struct(news, Session) or is_struct(news, CallerInvalidated) or
             is_struct(news, AthanorArchived) ->
        with {:ok, stream} <- on_news(conn, stream, news), do: heard(conn, stream)
    after
      0 -> {:ok, conn, stream}
    end
  end

  # The answer goes out under a frame that still stands.
  defp standing_now(conn, stream) do
    case fresh(stream) do
      {:ok, stream} -> {:ok, conn, stream}
      {:refused, refusal} -> {:halt, ended(conn, refusal)}
    end
  end

  # An event goes out by the execution stream's order rule, under a frame
  # that still stands: one whose context is past its freshness bound is
  # established again first. Nothing goes out after the run's terminal
  # event.
  defp forward(conn, %{terminal: true} = stream, _event), do: {:ok, conn, stream}

  defp forward(conn, stream, event) do
    with {:ok, stream} <- fresh(stream) do
      case ExecutionEventsController.deliver(
             conn,
             stream.id,
             stream.scope,
             stream.cursor,
             event,
             &line/2
           ) do
        {conn, cursor, :open} -> {:ok, conn, %{stream | cursor: cursor}}
        {conn, cursor, :terminal} -> {:ok, conn, %{stream | cursor: cursor, terminal: true}}
        {conn, _cursor, :gone} -> {:halt, conn}
      end
    else
      {:refused, refusal} -> {:halt, ended(conn, refusal)}
    end
  end

  defp fresh(%{caller: %{ctx: ctx}} = stream) do
    if Sanctum.Caller.fresh?(ctx), do: {:ok, stream}, else: revalidate(stream)
  end

  defp standing(message, %{caller: %{ctx: ctx}} = stream) do
    if FrameAdmission.about?(message, ctx), do: revalidate(stream), else: {:ok, stream}
  end

  # The frame established again, held to its credential's row, with its
  # version and grant, as its stream connection establishes it.
  defp revalidate(%{caller: caller} = stream) do
    case FrameAdmission.frame(caller.ctx.instance, caller.bearer, caller.client_ip,
           entry: stream.entry,
           held: true
         ) do
      {:ok, held} -> {:ok, %{stream | caller: held}}
      {:error, refusal} -> {:refused, refusal}
    end
  end

  # The frame no longer stands: its stream ends with the refusal as its
  # last line, and the run goes on to its end.
  defp ended(conn, refusal), do: conn |> opened() |> written(TinctureWire.refusal(refusal))

  # The answer's head, once: `200`, its lines to follow. The decision is
  # the gate's.
  defp opened(%Plug.Conn{state: :chunked} = conn), do: conn

  defp opened(conn) do
    conn
    |> CallIdentity.decided()
    |> put_resp_content_type(TinctureWire.stream_type(), nil)
    |> send_chunked(200)
  end

  defp line(conn, object), do: chunk(conn, TinctureWire.line(object))

  defp written(conn, object) do
    case line(conn, object) do
      {:ok, conn} -> conn
      {:error, _closed} -> conn
    end
  end

  defp let_go(%{id: id, scope: scope, task: task, caller: %{ctx: ctx}}) do
    Task.ignore(task)
    Opus.unsubscribe_events(id, scope)
    :ok = Cyfr.Bus.unsubscribe_standing(ctx.instance)
    :ok = Cyfr.Bus.unsubscribe_global(ctx.instance, Cyfr.Bus.frame_credentials(ctx.user_id))
    flush(id)
  end

  defp flush(id) do
    receive do
      %ExecutionEvent{execution_id: ^id} -> flush(id)
    after
      0 -> :ok
    end
  end
end
