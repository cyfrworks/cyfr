# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Egress do
  @moduledoc """
  Bounded control-plane HTTP transport over `Sanctum.Network.pin/2`.

  Every request connects to the validated address with the original TLS
  hostname and Host identity. Redirects, retries and content decoding remain
  disabled; callers validate and pin any subsequent destination themselves.

  It carries the control plane's own requests, each made by the module
  that owns it: registry, OCI, MCP, OAuth token, identity directory and
  webhook notification requests, those to the Locus backends service, the
  release channel's listing (`Cyfr.ReleaseChannel`), and the archive of a
  pack an Aqua offered, fetched from GitHub when the person opens its
  sheet (`Aqua.Files.Packs.fetch/2`).
  A new outside service the control plane calls joins through this
  transport.

  Each request is made over HTTP/1.1 on a connection of its own
  (`Sanctum.Egress.Connection`), which Mint opens to the pinned address and
  closes once the answer is read or the request fails: no pool holds it. So
  no request waits on a connection another holds, a long poll to the Locus
  backends service among them, and no pool, process or name is left behind
  for a host once its requests have ended. A plain connection is closed
  without lingering, so it leaves no wait (TIME_WAIT) on this side either.

  A guest's request never comes here. Opus pins its target under the
  attempt's authority (`Opus.Host.Egress`); the runtime service connects
  a guest's own fetch to that pin for its runners (the Go runtime's relay),
  and the control plane connects a guest's attached request to it on a
  connection of its own (`Opus.Host.AttachedFetch`). Beside that attached
  request, the control plane's other outbound HTTP is a closed inventory
  of sites that connect for themselves: the object store at its
  configured endpoint (`Arca.Adapters.S3`); and the signed wires to the worker and
  builds services the deployment names (`Opus.WorkerClient`,
  `Compendium.Builds.Client`). `Cyfr.EgressInventoryTest` fails on any
  outbound HTTP site it does not classify. The link service, a process of
  its own, keeps its own inventory (`apps/codex/internal/link`).
  """

  import Prima.MapUtil, only: [put_unless_nil: 3]

  @doc """
  Issue an HTTP request with SSRF protection AND DNS-rebinding protection.

  Resolves and validates the host once (`Sanctum.Network.pin/2`), then connects
  to that validated IP while preserving the original hostname for SNI / cert
  verification / `Host` (no second DNS resolution → no rebinding window). The
  body is returned raw (no decompression/decoding) and redirects are NOT
  followed, so callers stay in control of redirect validation.

  Returns a Finch-style 4-tuple `{:ok, status, headers, body}` (headers as a
  `[{name, value}]` list) or `{:error, reason}`. A request the address
  check refuses before connecting is `{:error, {:refused, type, message}}`:
  `type` is `:invalid_url`, `:dns_error` (the host does not resolve) or
  `:private_ip_blocked` (the policy refuses the address), the one a caller
  matches; `message` is a sentence for a person, never matched.

  ## Options

    * `:private_policy` — see `Sanctum.Network.pin/2` (default `:deny`)
    * `:resolver` — see `Sanctum.Network.pin/2` (default `:inet`)
    * `:receive_timeout` — ms (default 30_000)
    * `:transport_opts` — extra Mint transport opts
    * `:max_response_bytes` — enforce a response-size ceiling WHILE the
      body streams in (via `Prima.BoundedBody.collector/1`), aborting the transfer
      at the limit instead of buffering an arbitrarily large body first.
      Exceeding it returns `{:error, {:response_too_large, size, max}}`.
  """
  @type refusal :: {:refused, :invalid_url | :dns_error | :private_ip_blocked, String.t()}

  @spec pinned_request(atom(), String.t(), [{String.t(), String.t()}], binary() | nil, keyword()) ::
          {:ok, non_neg_integer(), [{String.t(), String.t()}], binary()}
          | {:error, refusal() | term()}
  def pinned_request(method, url, headers \\ [], body \\ nil, opts \\ []) do
    # The identity semantics matter here: no accept-encoding and no decode
    # (OCI digest verification hashes the body as received), no redirects,
    # no Req-level retry — `pin/2` bakes exactly that policy in, and this
    # adds only the method, the headers, the body and the ceiling.
    case Sanctum.Network.pin(url, opts) do
      {:ok, %{req_opts: req_opts}} ->
        max_bytes = Keyword.get(opts, :max_response_bytes)

        req_opts =
          req_opts
          |> Keyword.put(:method, method)
          |> Keyword.put(:headers, headers)
          |> put_unless_nil(:body, body)
          |> put_unless_nil(:into, max_bytes && Prima.BoundedBody.collector(max_bytes))
          |> Keyword.put(:adapter, Sanctum.Egress.Connection)

        case Req.request(req_opts) do
          {:ok, %Req.Response{status: status, headers: resp_headers} = resp} ->
            with {:ok, resp_body} <- response_body(resp, max_bytes) do
              {:ok, status, flatten_headers(resp_headers), resp_body}
            end

          {:error, reason} ->
            {:error, reason}
        end

      {:error, type, message} ->
        {:error, {:refused, type, message}}
    end
  end

  defp response_body(%Req.Response{body: body}, nil), do: {:ok, body}
  defp response_body(resp, max_bytes), do: Prima.BoundedBody.read(resp, max_bytes)

  # Req returns headers as %{name => [values]}; flatten to the [{name, value}]
  # list shape the Finch-style callers expect.
  defp flatten_headers(headers) when is_map(headers) do
    Enum.flat_map(headers, fn {k, vs} ->
      Enum.map(List.wrap(vs), &{to_string(k), to_string(&1)})
    end)
  end
end

defmodule Sanctum.Egress.Connection do
  @moduledoc false

  # The Req adapter `Sanctum.Egress.pinned_request/5` makes its request
  # through: one connection, opened to the pinned address under the pin's
  # connect options and closed on every path, so no pool, process or name
  # outlives the request. Req's own adapter would start a Finch for every
  # distinct set of connect options (one per pinned host name), never
  # stopped, and hold every request to one address to its 50 connections.
  #
  # The connect options are those `Prima.Network.pin/3` built: the host name
  # kept for SNI, the certificate check and the `Host` header, the connect
  # timeout, and the transport options where given. As Finch opens a
  # connection: `nodelay` unless set, TCP keepalive, read passively, and
  # HTTP/1.1 alone. `:receive_timeout` bounds each read, as it bounds
  # Finch's. Errors are Req's, as its adapter reports them.
  #
  # The connection is closed without lingering. On a plain connection,
  # the Locus services' among them, the close resets it, after the whole
  # answer was read or the request failed, so no TIME_WAIT is left on this
  # side: a closing side otherwise keeps each connection's local port for a
  # minute, and a reader asking the Locus backends service again at each
  # line a session writes, as fast as a model streams, would use up the
  # ports to that one address. Nothing a caller was owed is lost: the
  # answer is whole, or nothing more is wanted of it. A request body still
  # unsent when the caller's wait ends is cut there, and since every body
  # is framed by its length the server cannot take the short one as whole.
  # Over TLS the close is TLS's own: its close notice, a half-close and a
  # wait of up to 5 s for the other side to close; whether a TIME_WAIT
  # stays on this side then depends on whose close goes first.

  @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run(%Req.Request{} = request) do
    connect = Map.get(request.options, :connect_options, [])
    url = request.url
    scheme = if url.scheme == "https", do: :https, else: :http

    transport_opts =
      connect
      |> Keyword.get(:transport_opts, [])
      |> Keyword.put_new(:timeout, Keyword.fetch!(connect, :timeout))
      |> Keyword.put_new(:nodelay, true)
      |> Keyword.put(:keepalive, true)
      |> Keyword.put(:linger, {true, 0})

    conn_opts = [
      hostname: Keyword.fetch!(connect, :hostname),
      transport_opts: transport_opts,
      protocols: [:http1],
      mode: :passive
    ]

    {:ok, address} = :inet.parse_address(String.to_charlist(url.host))

    case Mint.HTTP.connect(scheme, address, url.port, conn_opts) do
      {:ok, conn} ->
        # Every later state of `conn` holds this one socket, so closing it
        # here closes the connection however the exchange ended.
        try do
          exchange(conn, request)
        after
          Mint.HTTP.close(conn)
        end

      {:error, error} ->
        {request, failure(error)}
    end
  end

  defp exchange(conn, request) do
    method = request.method |> to_string() |> String.upcase()
    path = path(request.url)
    headers = for {name, values} <- request.headers, value <- values, do: {name, value}

    case Mint.HTTP.request(conn, method, path, headers, request.body) do
      {:ok, conn, ref} ->
        answer = %{
          ref: ref,
          request: request,
          response: Req.Response.new(),
          body: [],
          head?: false
        }

        read(conn, answer, Map.get(request.options, :receive_timeout, 15_000))

      {:error, _conn, error} ->
        {request, failure(error)}
    end
  end

  defp path(%URI{path: path, query: query}) do
    path = if path in [nil, ""], do: "/", else: path
    if query in [nil, ""], do: path, else: path <> "?" <> query
  end

  defp read(conn, answer, timeout) do
    case Mint.HTTP.recv(conn, 0, timeout) do
      {:ok, conn, responses} ->
        case answered(responses, answer) do
          {:more, answer} -> read(conn, answer, timeout)
          {:done, answer} -> {answer.request, finished(answer)}
          {:error, error} -> {answer.request, failure(error)}
        end

      {:error, _conn, error, _responses} ->
        {answer.request, failure(error)}
    end
  end

  # One read's pieces of the answer, in order. Each status starts the
  # answer again, so an informational one's are replaced by the final's;
  # the first header block after a status is its head, and any later block,
  # a trailer section even after an empty body, is not kept. An `into:`
  # function that halts ends it.
  defp answered([], answer), do: {:more, answer}

  defp answered([{:status, ref, status} | rest], %{ref: ref} = answer) do
    response = %{answer.response | status: status, headers: %{}}
    answered(rest, %{answer | response: response, head?: false})
  end

  defp answered([{:headers, ref, fields} | rest], %{ref: ref, head?: false} = answer) do
    headers = Req.Response.new(headers: fields).headers
    answered(rest, %{answer | response: %{answer.response | headers: headers}, head?: true})
  end

  defp answered([{:headers, ref, _trailers} | rest], %{ref: ref} = answer),
    do: answered(rest, answer)

  defp answered([{:data, ref, data} | rest], %{ref: ref} = answer) do
    case answer.request.into do
      nil ->
        answered(rest, %{answer | body: [answer.body | data]})

      into when is_function(into, 2) ->
        case into.({:data, data}, {answer.request, answer.response}) do
          {:cont, {request, response}} ->
            answered(rest, %{answer | request: request, response: response})

          {:halt, {request, response}} ->
            {:done, %{answer | request: request, response: response}}
        end
    end
  end

  defp answered([{:done, ref} | _rest], %{ref: ref} = answer), do: {:done, answer}
  defp answered([{:error, ref, error} | _rest], %{ref: ref}), do: {:error, error}
  defp answered([_other | rest], answer), do: answered(rest, answer)

  defp finished(%{request: %{into: nil}} = answer),
    do: %{answer.response | body: IO.iodata_to_binary(answer.body)}

  defp finished(answer), do: answer.response

  defp failure(%Mint.TransportError{reason: reason}), do: %Req.TransportError{reason: reason}

  defp failure(%Mint.HTTPError{reason: reason}),
    do: %Req.HTTPError{protocol: :http1, reason: reason}
end
