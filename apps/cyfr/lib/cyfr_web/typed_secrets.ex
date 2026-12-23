# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.TypedSecrets do
  @moduledoc """
  How a secret a person types reaches the page that asked for it: never as
  a parameter of the page's event, which the event's telemetry, a trace's
  exception and a crashed page's report all carry.

  A field that holds one is marked by its name, `typed_secret[<field>]`
  (`name/1`), which `PrismWeb.CoreComponents.secret_field/1` writes and
  no form writes itself. The console socket's serializer
  (`CyfrWeb.LiveSerializer`) takes the value of every marked field out of
  an event before the message leaves the socket's process:

    * a submit's value is held here (`hold/3`) and its parameter becomes
      a token. An empty value stays empty, so a page can say a field was
      left blank;
    * a change's value is dropped, held nowhere. A page hears which field
      changed, and never what it holds. The form a reconnected page
      recovers is such a change.

  A hook's event marks what it carries the same way, as the map
  `typed_secret`, and is held as a submit's is: what a person does on the
  screen of Aqua's browser (`PrismWeb.ShellLive.BrowserLive`).

  The page opens what its submit held with `open/3`, once, inside the
  function that hands the value to its owner.

  ## Who can open one

  A value is held under the socket's process, the topic of the page it was
  sent to and a random token, and answers for the three together. Another
  page, person, session or CYFR is another socket or topic, and another
  node has another table: each opens nothing, and what it tried stays
  held. Opening takes the value out, so a token opens once. A parameter
  that is not a token this socket was given, a value sent raw among them,
  opens nothing.

  ## How long

  Until it is opened or 30 seconds pass, the time a page's browser
  waits for an event's answer before it loads the page again. That is so
  for a socket that has closed too: what it held stays, opened by nobody,
  for what is left of its 30 seconds. One socket holds at most 16 values,
  as many as the longest form a program asks has fields, and 1 MiB at
  once, the topics they were sent to counted with them, since a sender
  chooses its frame's topic and is asked nothing before it. Past either,
  nothing is held and the token opens nothing. The bound is each
  socket's, and the table has none of its own.

  A socket is known by its registration (`CyfrWeb.LiveInstances`). One that
  outlived a restart of that registry has none, and what it sends in a
  frame Phoenix decodes in another process, one over 250 KB, is held for
  that process and opens nothing: its page says the value did not arrive.
  Every smaller frame opens as before, and the page's next socket is
  registered.

  This process owns the table and ends what is past its time. It is told
  which key to end and never a value, so its own crash report holds none;
  when it restarts, what was held is gone. Whatever the cause, a token
  that opens nothing is answered `{:error, {:not_arrived, field}}`, and
  the page says so (`not_arrived/0`).
  """

  use GenServer

  @field "typed_secret"

  @held_ms 30_000
  @most_held 16
  @most_bytes 1_048_576

  defmodule Crash do
    @moduledoc """
    What a crash inside `CyfrWeb.TypedSecrets.open/3` is raised as: the
    kind it was, with nothing of the term or of any call's arguments, which
    may hold the secret that was open.
    """
    defexception [:was]

    @impl true
    def message(%{was: was}), do: "#{was} while a typed secret was open"
  end

  @typedoc "The page a value was sent to: its socket's process and its topic there."
  @type page :: %{transport: pid(), topic: String.t()}

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The name of the form control that holds the secret `field`."
  @spec name(String.t()) :: String.t()
  def name(field) when is_binary(field), do: "#{@field}[#{field}]"

  @doc "Whether a form control's name marks its value as a secret."
  @spec marked?(String.t()) :: boolean()
  def marked?(@field), do: true
  def marked?(@field <> "[" <> _field), do: true
  def marked?(_name), do: false

  @doc "What a page says of a field whose value did not reach it."
  @spec not_arrived() :: String.t()
  def not_arrived, do: "What you typed did not arrive. Send it again."

  @doc """
  Hold `value`, sent to the page at `topic` over the socket whose process
  is `transport`, for `held_ms`, and answer its token. The token is
  answered whether or not the value could be held: the page that opens it
  learns which.
  """
  @spec hold(pid(), String.t(), String.t(), non_neg_integer()) :: String.t()
  def hold(transport, topic, value, held_ms \\ @held_ms)
      when is_pid(transport) and is_binary(topic) and is_binary(value) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    # A copy: the topic the socket decoded may point into the whole frame,
    # and keeping it would keep the frame. The value is new text already,
    # built as its form's encoding was read or copied out of a hook's event.
    key = {transport, :binary.copy(topic), token}
    bytes = byte_size(topic) + byte_size(value)

    # No table, between the owner's end and its restart, holds nothing.
    # The error's frame carries the row, so it ends here. The end is asked
    # for first, so a process killed in between, as Phoenix kills one whose
    # frame takes too much memory to decode, leaves no row without one. No
    # test shows it: none can stop a process between the two.
    try do
      if room?(transport, bytes) do
        GenServer.cast(__MODULE__, {:held, key, held_ms})
        :ets.insert(__MODULE__, {key, value, bytes})
      end
    rescue
      ArgumentError -> :ok
    end

    token
  end

  # The table is ordered by its key, so a socket's own rows are all the
  # match reads.
  defp room?(transport, bytes) do
    held = :ets.select(__MODULE__, [{{{transport, :_, :_}, :_, :"$1"}, [], [:"$1"]}])
    length(held) < @most_held and Enum.sum(held) + bytes <= @most_bytes
  end

  @doc """
  The page a socket is, for a page that opens its secret off its own
  process: `open/3` takes it in the socket's place.
  """
  @spec page(Phoenix.LiveView.Socket.t()) :: page()
  def page(%Phoenix.LiveView.Socket{transport_pid: transport, id: id}),
    do: %{transport: transport, topic: "lv:" <> id}

  @doc """
  Open the secrets `params`, an event's parameters, were sent with, and
  answer what `fun` answers for them: a map from each field's name to its
  value, `""` for one left empty, and empty itself when the form has none.

  The values are `fun`'s alone. It hands them to their owner, and puts
  none in an assign, a message or its answer. When it raises, exits or
  throws, the page crashes as it would have, with a `Crash` in the error's
  place and no argument in its stacktrace.

  `{:error, {:not_arrived, field}}` when the value of `field` is not held
  for this page; `fun` is not called then.
  """
  @spec open(Phoenix.LiveView.Socket.t() | page(), map(), (map() -> answer)) ::
          answer | {:error, {:not_arrived, String.t()}}
        when answer: term()
  def open(%Phoenix.LiveView.Socket{} = socket, params, fun),
    do: open(page(socket), params, fun)

  def open(%{transport: _, topic: _} = page, params, fun)
      when is_map(params) and is_function(fun, 1) do
    with {:ok, values} <- take(page, Map.get(params, @field, %{})), do: within(fun, values)
  end

  defp take(page, %{} = tokens) do
    Enum.reduce_while(tokens, {:ok, %{}}, fn
      {field, ""}, {:ok, values} ->
        {:cont, {:ok, Map.put(values, field, "")}}

      {field, token}, {:ok, values} ->
        case take_one(page, token) do
          {:ok, value} -> {:cont, {:ok, Map.put(values, field, value)}}
          :error -> {:halt, {:error, {:not_arrived, field}}}
        end
    end)
  end

  defp take(_page, _not_a_forms), do: {:error, {:not_arrived, @field}}

  defp take_one(%{transport: transport, topic: topic}, token) when is_binary(token) do
    case :ets.take(__MODULE__, {transport, topic, token}) do
      [{_key, value, _bytes}] -> {:ok, value}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp take_one(_page, _not_a_token), do: :error

  defp within(fun, values) do
    fun.(values)
  catch
    kind, reason ->
      reraise %Crash{was: was(kind, reason, __STACKTRACE__)}, places(__STACKTRACE__)
  end

  defp was(:error, reason, stacktrace),
    do:
      Exception.normalize(:error, reason, stacktrace).__struct__
      |> Module.split()
      |> Enum.join(".")

  defp was(kind, _reason, _stacktrace), do: to_string(kind)

  # Each frame's function, arity and line: its arguments, and what an
  # error adds to a frame to explain itself, can hold the value.
  defp places(stacktrace) do
    Enum.map(stacktrace, fn
      {module, function, args, at} -> {module, function, arity(args), line(at)}
      {fun, args, at} -> {fun, arity(args), line(at)}
    end)
  end

  defp arity(args) when is_list(args), do: length(args)
  defp arity(arity), do: arity

  defp line(at), do: Keyword.take(at, [:file, :line])

  @impl GenServer
  def init(nil) do
    :ets.new(__MODULE__, [:named_table, :public, :ordered_set, write_concurrency: true])
    {:ok, nil}
  end

  @impl GenServer
  def handle_cast({:held, key, held_ms}, state) do
    Process.send_after(self(), {:past, key}, held_ms)
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:past, key}, state) do
    :ets.delete(__MODULE__, key)
    {:noreply, state}
  end
end
