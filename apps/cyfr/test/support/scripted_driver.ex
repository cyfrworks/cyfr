# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.ScriptedDriver do
  @moduledoc """
  Aqua's browser driver as a script, on the terminal sessions of a
  scripted backends service (`Cyfr.Test.ScriptedBackends`, `set(fake,
  :terminal, pid)`): it speaks the driver's framing as the driver does
  (`Opus.Browser.Frame`, whose vectors bind it to the driver), with
  Chrome's part answered by the test. Test-only.

  On a session's start it writes `hello`. Each request is reported to the
  test as `{:driver, :req, session, request}` and answered by `answer`
  (a function of the request: `{:ok, map}`, `{:error, code, sentence}`,
  `{:error, "dialog", sentence, box}` for one a page's box refused,
  or `:hold`, which holds it until `release/2`). An answer goes out in
  chunks of `chunk` bytes, base64, one frame unacknowledged at a time, the
  next only after the host's `ack` of the last; `again` rewinds a response
  and sends it again from the chunk it names, and one it no longer holds,
  or never held, is answered `gone`. A response is kept until its last
  chunk is acknowledged or for `keep_ms`. `flood/2` sends the next
  released response's every chunk at once, as a driver that ignored the
  acknowledgements would, to force a tail. Every `again` is reported as
  `{:driver, :again, session, id, seq}`.

  As the driver does, it tells the host which windows stand (`windows`),
  before the answer that changed them: a window stands from an `open`,
  `page` or `restore` answered well to a `close` or `putaway` answered
  well, or as `windows/2` sets them. It tells each window's tabs too
  (`tabs`): the one an `open` or a `page` answered, those a `restore`
  named, or those `tabs/4` sets, and none of a window it closes. It tells
  both again when the host asks (`which`), reported as `{:driver, :which,
  session}`. Told to `end`, reported as `{:driver, :end, session}`, it runs
  `farewell`, a function of the session, says `bye` and exits, unless its
  `exits` option is false.

  The screen (C12) is a request of op `screen`, reported and answered as
  any request is, and refused as the driver refuses it while its window
  does not stand. Its bytes are the test's to write (`screen/4`), and so
  is what it takes of the host's (`screenack/3`). The host's bytes, its
  acknowledgements, its view's size and its end are reported as `{:driver, :screen,
  session, screen, seq, bytes}`, `{:driver, :screenack, session, screen,
  seq}`, `{:driver, :screensize, session, screen, width, height}` and
  `{:driver, :screenend, session, screen}`.

  A put (C15) is a request of op `page` that says how many `part`
  messages follow it (`of`): each part is reported as `{:driver, :part,
  session, id, seq, bytes}`, its base64 read, and once the last is in the
  put is reported as `{:driver, :put, session, request, bytes}`, the
  files' bytes laid end to end, and answered as any request is. A page's
  call is the test's to write (`call/6`, naming the put it belongs to by
  its request's id, its body's bytes carried in base64 as the driver
  carries them), and the host's `answer` is reported
  as `{:driver, :answer, session, id, status, body}`, and each `event`
  of a call's run as `{:driver, :event, session, id, ev, event}`.
  """

  use GenServer

  alias Opus.Browser.Frame

  @doc "Start a driver reporting to `test`; options: `answer`, `chunk`, `keep_ms`, `hello`, `exits`."
  def start(test, opts \\ []) do
    {:ok, pid} = GenServer.start_link(__MODULE__, {test, opts})
    pid
  end

  @doc "Answer the held request `id` now, as `answer` would."
  def release(driver, id), do: GenServer.call(driver, {:release, id})

  @doc "Send the next response whole, every chunk at once."
  def flood(driver, on \\ true), do: GenServer.call(driver, {:flood, on})

  @doc "Write `bytes` on every session as the driver's own output."
  def write(driver, bytes), do: GenServer.call(driver, {:write, bytes})

  @doc "Write `bytes` on session `session` alone, as that driver's own output."
  def write(driver, session, bytes), do: GenServer.call(driver, {:write, session, bytes})

  @doc "The frame of the bytes `seq`, counted from 0, of screen `screen`."
  def screen_frame(screen, seq, bytes),
    do:
      Frame.message(%{
        "t" => "screen",
        "id" => screen,
        "seq" => seq,
        "bytes" => Base.encode64(bytes)
      })

  @doc "Write the bytes `seq` of screen `screen` on every session."
  def screen(driver, screen, seq, bytes), do: write(driver, screen_frame(screen, seq, bytes))

  @doc "Say on every session that screen `screen` took the host's bytes up to `seq`."
  def screenack(driver, screen, seq),
    do: write(driver, Frame.message(%{"t" => "screenack", "id" => screen, "seq" => seq}))

  @doc "End screen `screen` on every session."
  def screenend(driver, screen),
    do: write(driver, Frame.message(%{"t" => "screenend", "id" => screen}))

  @doc "The windows of every session are `names`."
  def windows(driver, names), do: GenServer.call(driver, {:windows, names})

  @doc """
  The tabs of window `win` of every session are `tabs`, each an address and
  whose it is, `front` the place of the one in front.
  """
  def tabs(driver, win, tabs, front \\ 0),
    do:
      GenServer.call(driver, {
        :tabs,
        win,
        %{"tabs" => for({url, by} <- tabs, do: %{"url" => url, "by" => by}), "front" => front}
      })

  @doc "What window `win` is told with as the driver ends, in place of what stands."
  def last_tabs(driver, win, tabs), do: GenServer.call(driver, {:last_tabs, win, tabs})

  @doc """
  Pass up a page's call `id` from window `win` on every session: the id of
  the `page` request whose put it belongs to, its `op` and its `body`'s
  bytes.
  """
  def call(driver, id, win, put, op, body),
    do: write(driver, call_frame(id, win, put, op, body))

  @doc "Pass up a page's call as `call/6` does, on session `session` alone."
  def call(driver, session, id, win, put, op, body),
    do: write(driver, session, call_frame(id, win, put, op, body))

  defp call_frame(id, win, put, op, body),
    do:
      Frame.message(%{
        "t" => "call",
        "id" => id,
        "win" => win,
        "put" => put,
        "op" => op,
        "body" => Base.encode64(body)
      })

  @impl true
  def init({test, opts}) do
    {:ok,
     %{
       test: test,
       answer: Keyword.get(opts, :answer, fn _request -> {:ok, %{}} end),
       chunk: Keyword.get(opts, :chunk, 49_152),
       keep_ms: Keyword.get(opts, :keep_ms, 120_000),
       hello: Keyword.get(opts, :hello, %{}),
       exits: Keyword.get(opts, :exits, true),
       last: %{},
       flood: false,
       fake: nil,
       sessions: %{}
     }}
  end

  @impl true
  def handle_call({:release, id}, _from, state) do
    state =
      Enum.reduce(state.sessions, state, fn {session, s}, state ->
        case Map.pop(s.held, id) do
          {nil, _held} ->
            state

          {request, held} ->
            state = put_in(state.sessions[session], %{s | held: held})
            respond(state, session, id, request, answer_of(state, request, :released))
        end
      end)

    {:reply, :ok, state}
  end

  def handle_call({:flood, on}, _from, state), do: {:reply, :ok, %{state | flood: on}}

  def handle_call({:windows, names}, _from, state) do
    state =
      Enum.reduce(Map.keys(state.sessions), state, fn session, state ->
        stand(state, session, names)
      end)

    {:reply, :ok, state}
  end

  def handle_call({:tabs, win, tabs}, _from, state) do
    state = Enum.reduce(Map.keys(state.sessions), state, &told(&2, &1, win, tabs))
    {:reply, :ok, state}
  end

  def handle_call({:last_tabs, win, tabs}, _from, state) do
    tabs = %{"tabs" => for({url, by} <- tabs, do: %{"url" => url, "by" => by}), "front" => 0}
    {:reply, :ok, put_in(state.last[win], tabs)}
  end

  def handle_call({:write, bytes}, _from, state) do
    for {session, _s} <- state.sessions,
        do: Cyfr.Test.ScriptedBackends.write_raw(state.fake, session, bytes)

    {:reply, :ok, state}
  end

  def handle_call({:write, session, bytes}, _from, state) do
    Cyfr.Test.ScriptedBackends.write_raw(state.fake, session, bytes)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:terminal_opened, fake, session}, state) do
    session_state = %{
      buffer: "",
      responses: %{},
      order: [],
      outstanding: nil,
      held: %{},
      puts: %{},
      windows: [],
      tabs: %{}
    }

    state = %{state | fake: fake, sessions: Map.put(state.sessions, session, session_state)}

    hello =
      Map.merge(
        %{"t" => "hello", "v" => 1, "chunk" => state.chunk, "keep_ms" => state.keep_ms},
        state.hello
      )

    write_frame(state, session, hello)
    send(state.test, {:driver, :opened, session})
    {:noreply, state}
  end

  def handle_info({:terminal_input, _fake, session, bytes}, state) do
    case state.sessions[session] do
      nil ->
        {:noreply, state}

      s ->
        {bodies, rest} = Frame.decode(s.buffer <> bytes, Frame.max_to_driver())
        state = put_in(state.sessions[session].buffer, rest)
        {:noreply, Enum.reduce(bodies, state, &message(&2, session, Jason.decode!(&1)))}
    end
  end

  def handle_info({:expire, session, id}, state) do
    case get_in(state.sessions, [session, :responses, id]) do
      nil -> {:noreply, state}
      _response -> {:noreply, drop(state, session, id)}
    end
  end

  # ---------------------------------------------------------------------------

  # A put waits for its parts; the last of them lets it be answered.
  defp message(state, session, %{"t" => "req", "id" => id, "of" => of} = request) when of > 0 do
    send(state.test, {:driver, :req, session, request})
    put_in(state.sessions[session].puts[id], %{request: request, parts: []})
  end

  defp message(state, session, %{"t" => "req", "id" => id} = request) do
    send(state.test, {:driver, :req, session, request})
    answer_request(state, session, id, request)
  end

  defp message(state, session, %{"t" => "part", "id" => id, "seq" => seq, "part" => part}) do
    bytes = Base.decode64!(part)
    send(state.test, {:driver, :part, session, id, seq, bytes})

    case state.sessions[session].puts[id] do
      %{request: %{"of" => of} = request, parts: parts} when length(parts) + 1 == of ->
        state = update_in(state.sessions[session].puts, &Map.delete(&1, id))
        send(state.test, {:driver, :put, session, request, IO.iodata_to_binary(parts ++ [bytes])})
        answer_request(state, session, id, request)

      %{parts: parts} = put ->
        put_in(state.sessions[session].puts[id], %{put | parts: parts ++ [bytes]})

      nil ->
        state
    end
  end

  defp message(state, session, %{"t" => "answer", "id" => id, "status" => status, "body" => body}) do
    send(state.test, {:driver, :answer, session, id, status, body})
    state
  end

  defp message(state, session, %{"t" => "event", "id" => id, "ev" => ev, "event" => event}) do
    send(state.test, {:driver, :event, session, id, ev, event})
    state
  end

  # An acknowledgement names the last chunk of the unbroken run the host
  # holds: it acknowledges every chunk up to it, and the last one ends the
  # response.
  defp message(state, session, %{"t" => "ack", "id" => id, "seq" => seq}) do
    s = state.sessions[session]

    state =
      case s.outstanding do
        {^id, sent} when sent <= seq -> put_in(state.sessions[session].outstanding, nil)
        _other -> state
      end

    case s.responses[id] do
      nil ->
        pump(state, session)

      %{of: of} when seq >= of - 1 ->
        state |> drop(session, id) |> pump(session)

      response ->
        state
        |> put_in([Access.key(:sessions), session, :responses, id], %{
          response
          | next: max(response.next, seq + 1)
        })
        |> pump(session)
    end
  end

  defp message(state, session, %{"t" => "again", "id" => id, "seq" => seq}) do
    send(state.test, {:driver, :again, session, id, seq})
    s = state.sessions[session]

    cond do
      Map.has_key?(s.held, id) ->
        state

      response = s.responses[id] ->
        state =
          if match?({^id, _}, s.outstanding),
            do: put_in(state.sessions[session].outstanding, nil),
            else: state

        state
        |> put_in([Access.key(:sessions), session, :responses, id], %{response | next: seq})
        |> pump(session)

      true ->
        write_frame(state, session, %{"t" => "gone", "id" => id})
        state
    end
  end

  defp message(state, session, %{"t" => "screen", "id" => screen, "seq" => seq} = said) do
    send(state.test, {:driver, :screen, session, screen, seq, Base.decode64!(said["bytes"])})
    state
  end

  defp message(state, session, %{"t" => "screenack", "id" => screen, "seq" => seq}) do
    send(state.test, {:driver, :screenack, session, screen, seq})
    state
  end

  defp message(state, session, %{"t" => "screensize", "id" => screen} = view) do
    send(state.test, {:driver, :screensize, session, screen, view["width"], view["height"]})
    state
  end

  defp message(state, session, %{"t" => "screenend", "id" => screen}) do
    send(state.test, {:driver, :screenend, session, screen})
    state
  end

  defp message(state, session, %{"t" => "which"}) do
    send(state.test, {:driver, :which, session})
    s = state.sessions[session]
    state = say_windows(state, session)
    Enum.reduce(s.tabs, state, fn {win, tabs}, state -> told(state, session, win, tabs) end)
  end

  defp message(state, session, %{"t" => "end"}) do
    send(state.test, {:driver, :end, session})

    if state.exits do
      state = Enum.reduce(state.last, state, fn {win, tabs}, s -> told(s, session, win, tabs) end)
      write_frame(state, session, %{"t" => "bye"})
      Cyfr.Test.ScriptedBackends.exited(state.fake, session)
      %{state | sessions: Map.delete(state.sessions, session)}
    else
      state
    end
  end

  defp message(state, _session, _other), do: state

  defp answer_request(state, session, id, request) do
    case answer_of(state, request, :arrived) do
      :hold ->
        send(state.test, {:driver, :holding, session, id})
        update_in(state.sessions[session].held, &Map.put(&1, id, request))

      answered ->
        respond(state, session, id, request, answered)
    end
  end

  defp respond(state, session, id, request, answered) do
    s = state.sessions[session]
    win = request["win"]

    case {request["op"], answered} do
      {op, {:ok, answer}} when op in ["open", "page"] ->
        tab = %{"url" => answer["url"] || request["args"]["url"], "by" => "aqua"}

        state
        |> stand(session, Enum.uniq(s.windows ++ [win]))
        |> told(session, win, %{"tabs" => [tab], "front" => 0})
        |> respond(session, id, answered)

      {"restore", {:ok, _}} ->
        state
        |> stand(session, Enum.uniq(s.windows ++ [win]))
        |> told(session, win, Map.take(request["args"], ["tabs", "front"]))
        |> respond(session, id, answered)

      {"close", {:ok, _}} ->
        state
        |> told(session, win, %{"tabs" => [], "front" => 0})
        |> stand(session, s.windows -- [win])
        |> respond(session, id, answered)

      {"putaway", {:ok, _}} ->
        state |> stand(session, s.windows -- [win]) |> respond(session, id, answered)

      {"screen", {:ok, _}} ->
        if win in s.windows,
          do: respond(state, session, id, answered),
          else: respond(state, session, id, {:error, "no_window", "Open a page first."})

      _another ->
        respond(state, session, id, answered)
    end
  end

  # The host hears which windows stand each time that changes.
  defp stand(state, session, names) do
    before = state.sessions[session]
    tabs = Map.take(before.tabs, names)
    state = put_in(state.sessions[session], %{before | windows: names, tabs: tabs})
    if before.windows == names, do: state, else: say_windows(state, session)
  end

  defp say_windows(state, session) do
    write_frame(state, session, %{"t" => "windows", "names" => state.sessions[session].windows})
    state
  end

  defp told(state, session, win, tabs) do
    write_frame(state, session, Map.merge(tabs, %{"t" => "tabs", "win" => win}))
    put_in(state.sessions[session].tabs[win], tabs)
  end

  defp answer_of(state, request, moment) do
    case {state.answer.(request), moment} do
      {:hold, :released} -> {:ok, %{}}
      {answered, _moment} -> answered
    end
  end

  defp respond(state, session, id, answered) do
    text =
      case answered do
        {:ok, map} ->
          Jason.encode!(%{"ok" => map})

        {:error, code, sentence} ->
          Jason.encode!(%{"error" => %{"code" => code, "message" => sentence}})

        {:error, code, sentence, box} ->
          Jason.encode!(%{"error" => %{"code" => code, "message" => sentence, "box" => box}})
      end

    parts = chunks(text, state.chunk)
    Process.send_after(self(), {:expire, session, id}, state.keep_ms)

    if state.flood do
      for {part, seq} <- Enum.with_index(parts),
          do: write_frame(state, session, chunk_frame(id, seq, length(parts), part))

      response = %{parts: parts, of: length(parts), next: length(parts)}
      state = %{state | flood: false}
      state = put_in(state.sessions[session].responses[id], response)
      update_in(state.sessions[session].order, &(&1 ++ [id]))
    else
      state =
        put_in(state.sessions[session].responses[id], %{parts: parts, of: length(parts), next: 0})

      state = update_in(state.sessions[session].order, &(&1 ++ [id]))
      pump(state, session)
    end
  end

  # The one send slot: the next chunk of the first response with one to
  # send, while nothing is unacknowledged.
  defp pump(state, session) do
    s = state.sessions[session]

    with nil <- s.outstanding,
         id when id != nil <-
           Enum.find(s.order, fn id ->
             response = s.responses[id]
             response != nil and response.next < response.of
           end) do
      response = s.responses[id]

      write_frame(
        state,
        session,
        chunk_frame(id, response.next, response.of, Enum.at(response.parts, response.next))
      )

      put_in(state.sessions[session].outstanding, {id, response.next})
    else
      _busy_or_none -> state
    end
  end

  defp drop(state, session, id) do
    state
    |> update_in([Access.key(:sessions), session, :responses], &Map.delete(&1, id))
    |> update_in([Access.key(:sessions), session, :order], &List.delete(&1, id))
  end

  defp chunk_frame(id, seq, of, part),
    do: %{"t" => "res", "id" => id, "seq" => seq, "of" => of, "part" => Base.encode64(part)}

  defp write_frame(state, session, map),
    do: Cyfr.Test.ScriptedBackends.write_raw(state.fake, session, Frame.message(map))

  defp chunks(text, size) when byte_size(text) <= size, do: [text]

  defp chunks(text, size),
    do: [
      binary_part(text, 0, size) | chunks(binary_part(text, size, byte_size(text) - size), size)
    ]
end
