# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.HostListener do
  @moduledoc """
  The HTTP face of `Opus.Host`: one Bandit listener of its own,
  serving the host routes `Prima.WorkerWire` declares, on the bind address
  and port its child spec is given. A worker service posts its runners'
  host calls here, each as the runner signed it under its attempt's keys
  and the service verified it before posting it unchanged, and its two
  reports, a runner's exit and its runners' operator events; nothing
  else is served.

  Every request is refused as early as its evidence allows, before any
  authorized action and, for anything the header alone decides, before
  the body is read, in the order `Prima.WorkerAuth` documents and
  `tests/fixtures/host_api.json`'s `pre_body_refusals` pin:

    1. the route is a host route and the method is `POST`, else `404`;
    2. an opening of this BEAM holds its CYFR's lease
       (`Arca.ControlPlane.held?/1`), else `503`, answered as
       `Opus.Host` would refuse it;
    3. the `x-cyfr-auth` header is present exactly once, else `401`;
    4. the header verifies over its fields and the body hash it names — a
       host call under the call key of the attempt it names, at the
       standing of the opening of the CYFR the call acts in
       (`Opus.Host.opening/2`, the open CYFR the header's athanor names,
       under that opening's keys: `Opus.Keys.standing/1`, its generation
       and its activation, so a call of another opening is refused here,
       `Prima.WorkerAuth.verify_host_call_header/4`), a report
       (`runner_exited`, `report_events`) under the dispatch key of the
       worker service it names
       (`Prima.WorkerAuth.verify_report_header/3`) — refused `401`, in
       the verifier's order: a version token other than `v1`, then a
       header that does not parse, a timestamp outside the window, a MAC
       that is not the key's, another generation and another `member`;
       a header naming no CYFR open here is refused as one whose MAC
       fails, after the same parse, window and derivations, and nothing
       the header names is read for its CYFR's lease or logged before its
       MAC verifies;
    5. for a callback that is not idempotent (`Prima.HostAPI.retry/1`), the
       header's nonce has not been presented within the window before, for
       its attempt or, for a `report_events`, whose header names none, for
       its worker service and boot, else `401`;
    6. for every call but `attach`, which is the claim, and the two
       reports, which name no attempt of their own, the attempt row is
       running at the header's fence and claimed by the runner the header
       names (`Arca.ExecutionAttempts.held?/4`): the runner id is the worker
       service's, the one it verified before it posted the call. An
       attempt whose row another write already ended (a cancel, a lapse,
       its parent's close) under the header's claim, terminal at the
       header's fence and claimed by the header's runner
       (`Opus.Attempt.ended?/2`), is answered `ended`, final; a header
       naming any other runner, or an attempt whose claim is gone, is
       answered as `Host` answers it, `lost`, and a renewal, which answers
       each attempt it names, `lost` either way (`unavailable` when the
       store cannot answer). Each is sealed for the call as any answer is,
       on a connection the listener closes, and its body is never read.

  Each of those is answered on a connection the listener closes, and the
  body is never read. Then:

    7. the body is at most `Prima.HostAPI.max_body_bytes/0`, else `413`,
       sent before the rest of the body is read, on a connection the
       listener closes once it has dropped the rest (below), and is the
       one the header named (`Prima.WorkerAuth.verify_body/2`), else
       `401`;
    8. a host call's body opens as the `:body` of the call the header
       names, under the attempt's seal key derived from the root
       (`Prima.WorkerAuth.open_call/4`), else `401`;
    9. the body is at this wire's version, else `400` `unknown_version`,
       read before its `op`, and its `op` is the route's callback with
       arguments that are an object, else `400` `malformed`
       (`Prima.WorkerWire.read_request_body/2`); a `report_events` batch is
       read whole there too (`Prima.HostAPI.read_events/1`), and one record
       off the runner's roster refuses it whole, `400` `malformed`, so no
       batch is emitted in part.

  A body over the bound is never kept. Its refusal is sent first; then
  what the client still sends of the body is read and dropped, each read
  dropped before the next is made, so no more than the bound is held at
  once, and the connection closes when the body ends, or at one deadline
  for the whole of the rest: the listener's receive timeout
  (ThousandIsland's `read_timeout`, which its Bandit options configure),
  counted from the drain's start. Each read waits only for what is left
  of it, and at the deadline the connection's reading side is shut, which
  also ends a read Bandit makes of several receives, as it reads a chunked
  body; the shut is made by a process the drain starts, which stops with
  the drain or with the connection's process. A client that writes its
  whole body before it reads its answer so reads the refusal, where a
  connection closed on unread bytes resets under it and loses the answer.
  Only a caller whose header verified is read so far, and only while the
  whole body is within the largest a worker service's relay carries for
  its runner (`Prima.RunnerRelay.max_body_bytes/0`); past that the
  connection closes with the rest unread.

  A host call crosses sealed: its HTTP body is
  `Prima.WorkerAuth.seal_call/5` of the `{"v", "op", "args"}` JSON in the
  `:body` direction, the header is computed over those sealed bytes, and
  the answer is the JSON `Opus.Host.call/2` produces sealed in
  the `:answer` direction under the same call. `Host.call/2` reads the
  JSON and verifies its header over it, so the listener hands it the
  opened JSON under the verified fields re-signed over that JSON with the
  attempt's call key, which CYFR derives from the root as `Host` does:
  the fields, timestamp and nonce are the runner's, and `Host` verifies
  the whole call again itself. A report (`runner_exited`, `report_events`)
  crosses as plain JSON under its report header, and its answer is plain.

  A tool call whose handler stopped once it may have acted, or a storage
  write that may have landed, which `Host` answers `:unanswered`, is
  answered as an unheld call is: `503` `lost`, unsealed, on a connection
  the listener closes. The runner reads no answer, and a call it never
  asks again ends uncertain.

  An `attached_fetch` refused before its admission is answered as any
  call is, sealed. Admitted, its answer is streamed: `Host` writes each
  sealed frame (`Prima.WorkerAuth.seal_frame/7`) through the stream the
  listener hands it, which opens a `200` answer of
  `Prima.WorkerWire.attached_frames_content_type/0` with its first frame
  and writes every frame as a chunk as it arrives, the last an `end` or
  an `error`. A runner connection that no longer takes a chunk stops the
  request (`Opus.Host.AttachedFetch`), and the attempt's deadline ends
  the stream with an `error` frame.

  Every listener refusal is written by `Prima.WorkerWire.error/2`, so it
  carries the wire's version, and is `{"v": 4, "error": "lost"}` but the
  unknown route's `not_found`, an unowned report's `unavailable`, a
  header or body at another version's `unknown_version` (a worker at
  another version of the wire is told so) and a body that is not the
  route's call's `malformed`; the reason is logged, the header and body
  never. An answer, sealed or plain, is sent as `200` whatever it says: a
  refusal `Host` answers is an answer, not a transport failure. This
  listener's checks are defence in depth, and keep an unauthenticated
  caller from making CYFR read what it sent.

  Nothing here is configured from the application environment: the
  supervisor that starts it names the bind, the port and the drain
  (`child_spec/1`), so a test binds port 0 and reads what it was given
  (`port/1`).
  """

  use Plug.Router, copy_opts_to_assign: :host_listener

  require Logger

  alias Prima.{HostAPI, RunnerRelay, WorkerAuth, WorkerWire}
  alias Opus.{Host, Keys}

  plug(:match)
  plug(:dispatch)

  # Where the conn an attached request's frames stream on is kept while its
  # answer is written.
  @stream {__MODULE__, :stream}

  # The worker service's reports: each signed with its dispatch key, plain,
  # naming no attempt of its own.
  @reports HostAPI.reports()

  @typedoc """
  How the listener is started: the address to bind, the port (0 for any
  free one) and the drain, in milliseconds.
  """
  @type option ::
          {:bind, :inet.ip_address()}
          | {:port, :inet.port_number()}
          | {:drain_ms, non_neg_integer()}

  @doc """
  The listener's child spec: a supervisor of the nonce memory and the
  Bandit server, serving HTTP/1.1 alone, bound to `:bind` on `:port`
  (0 for any free one). On shutdown the server stops accepting and lets
  the connections already open finish for `:drain_ms` before it closes
  them. All three are required. The node's pin table
  (`Opus.Host.Egress.Pins`) is started before it, by `Opus.Supervisor`.
  """
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    %{id: __MODULE__, start: {__MODULE__.Supervisor, :start_link, [opts]}, type: :supervisor}
  end

  @doc "The port the listener started as `supervisor` is bound to."
  @spec port(pid()) :: :inet.port_number()
  defdelegate port(supervisor), to: __MODULE__.Supervisor

  match _ do
    with "POST" <- conn.method,
         {:ok, callback} <- WorkerWire.host_callback(conn.request_path) do
      serve(conn, callback)
    else
      _ -> refuse(close(conn), 404, :not_found)
    end
  end

  # ---------------------------------------------------------------------------
  # One request
  # ---------------------------------------------------------------------------

  defp serve(conn, callback) do
    now = System.system_time(:millisecond)

    with :ok <- owned(callback),
         {:ok, header} <- auth_header(conn),
         {:ok, instance, fields, body_hash} <- verify_header(callback, header, now),
         :ok <- fresh_nonce(conn, callback, fields, now),
         :ok <- claimed(callback, instance, fields),
         {:ok, body, read} <- bounded_body(conn),
         :ok <- verify_body(read, body_hash, body),
         {:ok, call} <- open(read, callback, instance, fields, header, body),
         :ok <- names_route(read, callback, call.json) do
      respond(read, callback, fields, call)
    else
      # A refusal after the body was read answers on the conn that read it;
      # one before it closes the connection, so nothing more of the body is
      # read to reuse it. A body over the bound is refused on a closing
      # connection too, and what remains of it is dropped before it closes.
      {:answered, instance, fields, name} -> answer_unread(close(conn), instance, fields, name)
      {:refused, read, status, name} -> refuse(read, status, name)
      {:refused, status, name} -> refuse(close(conn), status, name)
      {:over_bound, read, rest} -> read |> close() |> refuse(413, :lost) |> drop_rest(rest)
    end
  end

  # A BEAM none of whose openings holds its lease answers for no attempt;
  # `Host` refuses with the same word, so it is answered before the body
  # is read. A call's own CYFR is checked once `Opus.Host.opening/2` has
  # named it.
  defp owned(callback) do
    if Enum.any?(Cyfr.Instances.open_instances(), &Arca.ControlPlane.held?/1) do
      :ok
    else
      not_held(callback)
    end
  end

  defp not_held(callback) do
    Logger.warning(
      "[Opus.HostListener] #{callback} refused: no opening of this BEAM holds its lease"
    )

    {:refused, 503, if(callback in @reports, do: :unavailable, else: :lost)}
  end

  defp auth_header(conn) do
    case get_req_header(conn, WorkerWire.auth_header()) do
      [header] ->
        {:ok, header}

      headers ->
        Logger.warning(
          "[Opus.HostListener] refused: #{length(headers)} " <>
            "#{WorkerWire.auth_header()} headers"
        )

        {:refused, 401, :lost}
    end
  end

  # A worker at another version of the wire is told so; every other header
  # refusal is `lost`, its reason logged.
  defp header_refused(callback, :unknown_version) do
    Logger.warning("[Opus.HostListener] #{callback} refused: unknown_version")
    {:refused, 401, :unknown_version}
  end

  defp header_refused(callback, reason) do
    Logger.warning("[Opus.HostListener] #{callback} refused: #{reason}")
    {:refused, 401, :lost}
  end

  # A report verifies under the dispatch key of the service it names; a
  # host call under the call key of the attempt it names, at its
  # opening's standing. A generation the control plane cannot answer
  # verifies nothing, and a call of another opening is refused before its
  # body is read.
  # A report names no CYFR (nil): it is the worker service's own, and
  # `Opus.Host` settles each attempt it names in that attempt's CYFR. A
  # host call acts in the CYFR `Opus.Host.opening/2` names; its fields
  # stay as the worker sent them, each id naming that CYFR.
  defp verify_header(callback, header, now) when callback in @reports do
    case WorkerAuth.verify_report_header(Keys.root(), header, now) do
      {:ok, fields, body_hash} -> {:ok, nil, fields, body_hash}
      {:error, reason} -> header_refused(callback, reason)
    end
  end

  defp verify_header(callback, header, now) do
    case Opus.Host.opening(header, now) do
      {:ok, instance, fields, body_hash} ->
        {:ok, instance, fields, body_hash}

      {:error, :not_held} ->
        not_held(callback)

      {:error, :not_open} ->
        Logger.warning(
          "[Opus.HostListener] #{callback} refused: no open CYFR of this BEAM holds " <>
            "the attempt it names"
        )

        {:refused, 401, :lost}

      {:error, :unavailable} ->
        Logger.warning(
          "[Opus.HostListener] #{callback} refused: the control-plane generation, or " <>
            "the row of the attempt it names, could not be read"
        )

        {:refused, 503, :lost}

      {:error, reason} ->
        header_refused(callback, reason)
    end
  end

  # A nonce is remembered per attempt, or for a report of events per
  # worker service and boot, for as long as a header carrying it still
  # verifies. An idempotent callback (`runner_exited` among them) may be
  # repeated as it is.
  defp fresh_nonce(conn, callback, fields, now) do
    if HostAPI.retry(callback) == :idempotent or
         __MODULE__.Nonces.fresh?(conn.assigns.host_listener.nonces, fields, now) do
      :ok
    else
      Logger.warning(
        "[Opus.HostListener] #{callback} refused: replayed, the nonce was presented " <>
          "before"
      )

      {:refused, 401, :lost}
    end
  end

  # Every call after attach is the claiming runner's: the row must be
  # running at the header's fence and claimed by the runner the header
  # names, the one the worker service verified before posting. Attach is
  # the claim itself, and a report names no attempt of its own. `Host`
  # checks the hold again, under the attempt's grant.
  defp claimed(callback, _instance, _fields) when callback == :attach or callback in @reports,
    do: :ok

  defp claimed(callback, instance, fields) do
    {:ok, local} = Opus.Host.local(instance, fields)

    case Arca.ExecutionAttempts.held?(
           Prima.Actor.in_athanor(instance, local.athanor_id),
           local.attempt,
           local.fence,
           local.runner
         ) do
      true ->
        :ok

      false ->
        answer = gone(callback, instance, local)

        Logger.warning(
          "[Opus.HostListener] #{callback} refused #{answer}: the attempt is not held by " <>
            "the runner the header names"
        )

        {:answered, instance, fields, answer}

      {:error, _reason} ->
        Logger.warning(
          "[Opus.HostListener] #{callback} refused: the attempt's claim could not be read"
        )

        {:answered, instance, fields, :unavailable}
    end
  end

  # A row another write ended under the header's claim is `ended`, final:
  # the runner closes that attempt as ended by that write and the rest of
  # its subtree goes on. Only a claim that is gone is `lost`, which stops
  # the attempt's work. A renewal answers each attempt it names, so its
  # own refusal stays `lost`.
  defp gone(:renew, _instance, _fields), do: :lost

  defp gone(_callback, instance, fields) do
    case Opus.Attempt.ended?(instance, fields) do
      true -> :ended
      false -> :lost
      :unavailable -> :unavailable
    end
  end

  # `Host`'s own answer for a call it would refuse on the same row, given
  # before the body is read: sealed for the header's call under the
  # attempt's seal key, so the runner reads it as the answer it is and
  # never as a lost one.
  defp answer_unread(conn, instance, fields, name) do
    {:ok, seal_key} = WorkerAuth.attempt_seal_key(Keys.opening_root(instance), fields)
    json = Jason.encode!(WorkerWire.error(name))
    {:ok, sealed} = WorkerAuth.seal_call(seal_key, :answer, fields, json)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, sealed)
  end

  # The body is read only after the header verified, and only up to the
  # contract's bound: a declared length over it is refused without a read,
  # and a longer one as soon as the bound is passed. Either is answered
  # `{:over_bound, conn, rest}`, `rest` the most of it still to drop.
  defp bounded_body(conn) do
    max = HostAPI.max_body_bytes()

    with :ok <- declared_length(conn, max),
         {:ok, body, conn} <- Plug.Conn.read_body(conn, length: max, read_length: max) do
      {:ok, body, conn}
    else
      {:more, partial, conn} ->
        Logger.warning("[Opus.HostListener] refused: the body exceeds #{max} bytes")
        {:over_bound, conn, RunnerRelay.max_body_bytes() - byte_size(partial)}

      {:error, _reason} ->
        Logger.warning("[Opus.HostListener] refused: the body could not be read")
        {:refused, 400, :lost}

      {:over_bound, _conn, _rest} = refused ->
        refused
    end
  end

  # A declared length over the bound is refused before any of the body is
  # read, and one past the most ever dropped has none of it read at all.
  defp declared_length(conn, max) do
    with [length] <- get_req_header(conn, "content-length"),
         {declared, ""} when declared > max <- Integer.parse(length) do
      Logger.warning(
        "[Opus.HostListener] refused: the body declares #{declared} bytes, over #{max}"
      )

      {:over_bound, conn, if(declared <= RunnerRelay.max_body_bytes(), do: declared, else: 0)}
    else
      _ -> :ok
    end
  end

  # What the client still sends of a refused body, read and dropped a read
  # at a time, at most `rest` bytes of it, until the body ends, the client
  # stops sending it or the listener's receive timeout has passed since
  # the drain began. The refusal was sent first, and a connection closed
  # with the rest unread would reset under a client still writing it
  # before that client read the refusal. A connection that is not Bandit's
  # HTTP/1 socket, or whose receive timeout is unbounded, closes with the
  # rest unread.
  defp drop_rest(conn, rest) when rest > 0 do
    case receive_timeout(conn) do
      {:ok, socket, timeout} ->
        deadline = System.monotonic_time(:millisecond) + timeout
        shut = spawn(__MODULE__, :shut_at, [self(), socket, deadline])

        try do
          drop_rest(conn, rest, deadline)
        after
          send(shut, :stop)
        end

      :error ->
        conn
    end
  end

  defp drop_rest(conn, _rest), do: conn

  # Each read's length is also its receive size, so a body of declared
  # length takes one receive a read, which waits no longer than the time
  # left; the several receives of a chunked body's read are ended by the
  # shut at the deadline.
  defp drop_rest(conn, rest, deadline) do
    left = deadline - System.monotonic_time(:millisecond)
    length = min(rest, HostAPI.max_body_bytes())

    if rest > 0 and left > 0 do
      case read_dropped(conn, length: length, read_length: length, read_timeout: left) do
        {:more, dropped, conn} -> drop_rest(conn, rest - byte_size(dropped), deadline)
        {:ok, _dropped, conn} -> conn
        {:error, _reason} -> conn
      end
    else
      conn
    end
  end

  @doc false
  # The deadline's shut, a process of its own beside the connection's,
  # which is blocked in a receive when the deadline comes: it shuts the
  # socket's reading side at `deadline`, a monotonic millisecond the drain
  # computed before starting it, so a late start waits only for what is
  # left of the one deadline; unless it is told to stop first or the
  # connection's process `owner` ends, so no shut outlives the drain it
  # bounds.
  @spec shut_at(pid(), ThousandIsland.Socket.t(), integer()) :: :ok
  def shut_at(owner, socket, deadline) do
    watch = Process.monitor(owner)
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      :stop -> :ok
      {:DOWN, ^watch, :process, ^owner, _reason} -> :ok
    after
      left ->
        _ = ThousandIsland.Socket.shutdown(socket, :read)
        :ok
    end
  end

  defp receive_timeout(%Plug.Conn{
         adapter:
           {Bandit.Adapter,
            %{transport: %{socket: %ThousandIsland.Socket{read_timeout: timeout} = socket}}}
       })
       when is_integer(timeout),
       do: {:ok, socket, timeout}

  defp receive_timeout(_conn), do: :error

  # Bandit raises when a read times out, the client has gone or the
  # reading side was shut; either way nothing more of the body arrives.
  defp read_dropped(conn, opts) do
    Plug.Conn.read_body(conn, opts)
  rescue
    _gone in [Bandit.HTTPError, Bandit.TransportError] -> {:error, :gone}
  end

  defp verify_body(read, body_hash, body) do
    case WorkerAuth.verify_body(body_hash, body) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[Opus.HostListener] refused: the body is not the header's: #{reason}")

        {:refused, read, 401, :lost}
    end
  end

  # A report crosses plain. A host call's body opens under the attempt's
  # seal key as the `:body` of the header's call, and the opened JSON is
  # handed to `Host` under the same verified fields, signed over it with
  # the attempt's call key, since `Host` verifies the header over the body
  # it reads. Both keys derive from the opening's root and the verified
  # fields, as the worker sent them.
  defp open(_read, callback, _instance, _fields, header, body) when callback in @reports,
    do: {:ok, %{header: header, json: body}}

  defp open(read, callback, instance, fields, _header, body) do
    root = Keys.opening_root(instance)
    {:ok, seal_key} = WorkerAuth.attempt_seal_key(root, fields)

    case WorkerAuth.open_call(seal_key, :body, fields, body) do
      {:ok, json} ->
        {:ok, call_key} = WorkerAuth.attempt_call_key(root, fields)
        {:ok, header} = WorkerAuth.host_call_header(call_key, fields, json)
        {:ok, %{header: header, json: json, seal_key: seal_key}}

      {:error, :unsealable} ->
        Logger.warning(
          "[Opus.HostListener] #{callback} refused: the body does not open as the " <>
            "header's call"
        )

        {:refused, read, 401, :lost}
    end
  end

  # An attached request's answer is either an ordinary sealed answer (a
  # refusal before its admission) or, admitted, the frames `Host` writes
  # through the stream it is handed, in the order it writes them. The
  # stream opens with its first frame; the conn it was opened on is kept
  # in this process, the one serving the request, which every frame is
  # written from.
  defp respond(read, :attached_fetch, fields, call) do
    Process.delete(@stream)
    json = Host.call(call.header, call.json, &stream_frame(read, &1))

    case Process.delete(@stream) do
      nil -> send_answer(read, seal_answer(call, fields, json))
      streamed -> streamed
    end
  end

  # A call `Host` leaves unanswered is closed as an unheld call is
  # (`owned/1`): the runner reads no answer, and ends a call it never asks
  # again uncertain.
  defp respond(read, callback, fields, call) do
    case answer(callback, fields, call) do
      :unanswered -> read |> close() |> refuse(503, :lost)
      answer -> send_answer(read, answer)
    end
  end

  defp send_answer(read, answer) do
    read
    |> put_resp_content_type("application/json")
    |> send_resp(200, answer)
  end

  # One sealed frame, written as it arrives. A connection that no longer
  # takes one is answered `{:error, :closed}`, and the request it answers
  # stops.
  defp stream_frame(read, frame) do
    conn =
      case Process.get(@stream) do
        nil ->
          read
          |> put_resp_content_type(WorkerWire.attached_frames_content_type(), nil)
          |> send_chunked(200)

        %Plug.Conn{} = conn ->
          conn
      end

    case chunk(conn, frame) do
      {:ok, conn} ->
        Process.put(@stream, conn)
        :ok

      {:error, _reason} ->
        Process.put(@stream, conn)
        {:error, :closed}
    end
  end

  defp answer(:runner_exited, _fields, call), do: Host.runner_exited(call.header, call.json)
  defp answer(:report_events, _fields, call), do: Host.events_report(call.header, call.json)

  defp answer(_callback, fields, call) do
    case Host.call(call.header, call.json) do
      :unanswered -> :unanswered
      json -> seal_answer(call, fields, json)
    end
  end

  defp seal_answer(call, fields, json) do
    {:ok, sealed} = WorkerAuth.seal_call(call.seal_key, :answer, fields, json)
    sealed
  end

  # The opened body is read at this wire's version before its `op`, and the
  # route and the body name the same callback, so a body cannot be posted
  # at another route. A batch of events is read whole here, so none is
  # emitted in part.
  defp names_route(read, callback, body) do
    read_body =
      case Jason.decode(body) do
        {:ok, decoded} -> WorkerWire.read_request_body(HostAPI, decoded)
        {:error, _not_json} -> {:error, :malformed}
      end

    case read_body do
      {:ok, :report_events, args} when callback == :report_events ->
        whole_batch(read, args)

      {:ok, ^callback, _args} ->
        :ok

      {:error, :unknown_version} ->
        Logger.warning("[Opus.HostListener] #{callback} refused: the body is at another version")

        {:refused, read, 400, :unknown_version}

      _other ->
        Logger.warning("[Opus.HostListener] #{callback} refused: the body does not name it")

        {:refused, read, 400, :malformed}
    end
  end

  defp whole_batch(read, args) do
    case HostAPI.read_events(args) do
      {:ok, _events} ->
        :ok

      :error ->
        Logger.warning("[Opus.HostListener] report_events refused: a record is not the roster's")
        {:refused, read, 400, :malformed}
    end
  end

  defp close(conn), do: put_resp_header(conn, "connection", "close")

  defp refuse(conn, status, name) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(WorkerWire.error(name)))
  end

  defmodule Supervisor do
    @moduledoc false
    # One listener: the nonce table, owned here so a request that crashes
    # forgets nothing, its sweeper and the Bandit server the nonce table
    # is handed to.

    use Elixir.Supervisor

    @server :server

    def start_link(opts), do: Elixir.Supervisor.start_link(__MODULE__, opts)

    @doc "The port the listener started as `supervisor` is bound to."
    def port(supervisor) when is_pid(supervisor) do
      {@server, bandit, _type, _modules} =
        supervisor |> Elixir.Supervisor.which_children() |> List.keyfind(@server, 0)

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
      port
    end

    @impl true
    def init(opts) do
      bind = Keyword.fetch!(opts, :bind)
      port = Keyword.fetch!(opts, :port)
      drain_ms = Keyword.fetch!(opts, :drain_ms)
      nonces = Opus.HostListener.Nonces.new()

      children = [
        {Opus.HostListener.Nonces, nonces},
        # HTTP/1.1 alone, as every Bandit listener of the product serves;
        # host_listener_http2_test.exs holds it.
        Elixir.Supervisor.child_spec(
          {Bandit,
           plug: {Opus.HostListener, %{nonces: nonces}},
           scheme: :http,
           ip: bind,
           port: port,
           startup_log: false,
           http_2_options: [enabled: false],
           thousand_island_options: [shutdown_timeout: drain_ms]},
          id: @server
        )
      ]

      Elixir.Supervisor.init(children, strategy: :one_for_all)
    end
  end

  defmodule Nonces do
    @moduledoc false
    # The nonces host calls have presented, per attempt, and reports of
    # events, per worker service and boot, remembered for twice the header
    # window (a header within the window on either side of the clock still
    # verifies) and swept on the window.

    use GenServer

    @window_ms Prima.WorkerAuth.window_ms()

    @doc "A new, empty nonce table, owned by the calling process."
    def new, do: :ets.new(__MODULE__, [:public, :set, write_concurrency: true])

    @doc """
    Whether the header's nonce was not presented within the window, for
    its attempt, or for a report's worker service and boot, remembering it
    if so.
    """
    @spec fresh?(
            :ets.table(),
            Prima.WorkerAuth.host_call() | Prima.WorkerAuth.dispatch(),
            integer()
          ) ::
            boolean()
    def fresh?(table, %{attempt: attempt, nonce: nonce}, now),
      do: :ets.insert_new(table, {{attempt, nonce}, now + 2 * @window_ms})

    def fresh?(table, %{service: service, boot: boot, nonce: nonce}, now),
      do: :ets.insert_new(table, {{{:report, service, boot}, nonce}, now + 2 * @window_ms})

    def start_link(table), do: GenServer.start_link(__MODULE__, table)

    @impl true
    def init(table) do
      Process.send_after(self(), :sweep, @window_ms)
      {:ok, table}
    end

    @impl true
    def handle_info(:sweep, table) do
      now = System.system_time(:millisecond)
      :ets.select_delete(table, [{{:_, :"$1"}, [{:<, :"$1", now}], [true]}])
      Process.send_after(self(), :sweep, @window_ms)
      {:noreply, table}
    end
  end
end
