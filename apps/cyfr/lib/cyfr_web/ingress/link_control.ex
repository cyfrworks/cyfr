# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Ingress.LinkControl do
  @moduledoc """
  The link service's control channel, `cyfr-link-control/v1`: one
  WebSocket from the link service to `/link/control` on the tunnel
  listener (`CyfrWeb.Ingress`), whose messages `tests/fixtures/link.json`
  pins (`control`, `messages`, `message_refusals`).

  The upgrade is the one tunnel request that names no peer: one that
  carries an `x-cyfr-link-peer` header, does not carry the link's secret
  in `x-cyfr-link-secret` (`Sanctum.Link.secret?/1`), or does not offer
  the protocol is refused 403 before anything else is read.

  Each text frame is one JSON object:

    * from the service, `link {text}` when the channel opens, kept for
      whoever shows the link (`Sanctum.Link.channel_open/2`); `admit
      {key}`, answered `answer {key, admit}` (`Sanctum.Link.admit/2`), or
      not at all when this CYFR could not read whether the key stands,
      which the service takes as no answer and remembers as no refusal;
      `peers {keys, paths}`, each reported peer that does not stand
      dropped and each one's path kept for the device list
      (`Sanctum.Link.reconcile/2`);
    * from here, `answer` and `drop {key}`, sent once a standing change
      commits (`Sanctum.Link`).

  A frame that is no such message from the service, one before `link`,
  or a binary frame closes the channel: the service opens it again, and
  admits no one new meanwhile.

  A channel asks the one opening its upgrade was admitted to, and ends
  with it (`CyfrWeb.LiveInstances`, kind `:link`; `CyfrWeb.LiveSocket`):
  the service opens it again, and the new one asks the opening there is.
  """

  @behaviour WebSock

  import Plug.Conn, only: [get_req_header: 2, put_resp_header: 3]

  @protocol "cyfr-link-control/v1"
  @secret_header "x-cyfr-link-secret"
  @peer_header "x-cyfr-link-peer"

  @doc false
  # The tunnel listener's handling of `/link/control` (`CyfrWeb.Ingress`).
  @spec call(Plug.Conn.t()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn) do
    instance = CyfrWeb.Ingress.instance!(conn)

    if get_req_header(conn, @peer_header) == [] and
         match?([_secret], get_req_header(conn, @secret_header)) and
         Sanctum.Link.secret?(hd(get_req_header(conn, @secret_header))) and
         offered?(conn) do
      conn
      |> put_resp_header("sec-websocket-protocol", @protocol)
      |> WebSockAdapter.upgrade(__MODULE__, %{instance: instance, open: false}, timeout: 120_000)
      |> Plug.Conn.halt()
    else
      CyfrWeb.ApiError.halt(conn, 403, :link_refused, nil)
    end
  end

  defp offered?(conn) do
    conn
    |> get_req_header("sec-websocket-protocol")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.member?(@protocol)
  end

  @impl WebSock
  def init(state) do
    :ok = CyfrWeb.LiveInstances.register(:link, state.instance)
    {:ok, state}
  end

  @impl WebSock
  def handle_in({text, opcode: :text}, state) do
    case {decode(text), state.open} do
      {{:ok, %{"type" => "link", "text" => link}}, false} ->
        :ok = Sanctum.Link.channel_open(state.instance, link)
        {:ok, %{state | open: true}}

      {{:ok, %{"type" => "admit", "key" => key}}, true} ->
        case Sanctum.Link.admit(state.instance, key) do
          :unread -> {:ok, state}
          admit -> reply(%{"type" => "answer", "key" => key, "admit" => admit}, state)
        end

      {{:ok, %{"type" => "peers", "keys" => keys, "paths" => paths}}, true} ->
        :ok = Sanctum.Link.reconcile(state.instance, Map.new(Enum.zip(keys, paths)))
        {:ok, state}

      _no_message ->
        {:stop, :normal, {1008, "not a cyfr-link-control/v1 message"}, state}
    end
  end

  def handle_in(_binary, state),
    do: {:stop, :normal, {1003, "cyfr-link-control/v1 is text"}, state}

  @impl WebSock
  def handle_info({:link_drop, key}, state), do: reply(%{"type" => "drop", "key" => key}, state)

  # Its opening ended: 1001, going away.
  def handle_info(%Phoenix.Socket.Broadcast{event: "disconnect"}, state),
    do: {:stop, :normal, {1001, "closing"}, state}

  def handle_info(_other, state), do: {:ok, state}

  defp reply(message, state), do: {:push, {:text, Jason.encode!(message)}, state}

  # A service message as the vector file holds them: one object, its type
  # and exactly its own fields, every key a tunnel public key.
  @doc false
  @spec decode(String.t()) :: {:ok, map()} | :error
  def decode(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{"type" => "link", "text" => link} = m} when map_size(m) == 2 and is_binary(link) ->
        {:ok, m}

      {:ok, %{"type" => "admit", "key" => key} = m} when map_size(m) == 2 ->
        if Sanctum.ClientIp.peer?(key), do: {:ok, m}, else: :error

      {:ok, %{"type" => "peers", "keys" => keys, "paths" => paths} = m}
      when map_size(m) == 3 and is_list(keys) and is_list(paths) and
             length(keys) == length(paths) ->
        if Enum.all?(keys, &Sanctum.ClientIp.peer?/1) and
             Enum.all?(paths, &(&1 in ["direct", "relay", "away"])),
           do: {:ok, m},
           else: :error

      _other ->
        :error
    end
  end

  def decode(_text), do: :error
end
