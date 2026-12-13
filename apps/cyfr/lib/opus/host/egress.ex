# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Host.Egress do
  @moduledoc """
  The host call a runner makes before its guest's outbound request:
  `egress_pin` (`c:Prima.HostAPI.egress_pin/3`). The engine resolves no
  name itself; CYFR resolves the URL's host, decides the address under the
  authority it holds for the calling attempt, and answers the address the
  engine connects to (`Prima.PinnedTarget`).

  `Opus.Host` verifies the call and reads its args
  (`Prima.PinnedTarget.read_request/1`, `malformed` otherwise) before
  `pin/2` acts. The attempt must be held by the calling runner and live,
  as for a child or a catalog tool (`Opus.Attempt.call/4` with
  `:chain`); otherwise the call is `lost` or `unavailable` and nothing is
  resolved. What decides the address is the run's admitted authority,
  never the runner's copy of it, in this order:

    1. the URL's host matches the edge's `egress.domains`
       (`Prima.Network.domain_allowed?/2`, where `"*"` matches every
       host); an authority with no edge, an edge with no egress, and a
       host no pattern matches are `domain`;
    2. a `redirect` names, as `from`, a pin this attempt was answered
       within the last two windows, and its URL has that pin's origin
       (`Prima.Network.same_origin?/2`: scheme, host and effective port);
       anything else is `redirect_credentials`. The engine carries the
       request's credentials on a guest's redirect, so the hop stays on
       its pin's origin: a hop elsewhere is refused, not stripped;
    3. a runner's pin raises the line `http <host>` for the call's number
       (`Opus.Host.Question.line/4`), bound to the request's digest
       (`Opus.Host.call_digest/2`) over its URL as the keeper sends the
       request and asks its recheck: the scheme and host in lower case,
       an IPv6 host in brackets, the port only where it is not the
       scheme's default, then the path (`/` for none) and the query as
       the guest wrote them, and no fragment. Every spelling of one
       request (a bare origin, an explicit default port, an upper-case
       host, a fragment) so binds one digest; the vectors'
       `pinned_urls` (`tests/fixtures/host_api.json`) hold the form on
       every side. The digest covers the URL, the purpose and a
       redirect's `from`, and no method: a GET and a DELETE of one URL
       share it, as the person's answer is to the line `http <host>`,
       never to a method. A line no answer covers is `asked`,
       the person's no `line_denied`, and the number bound to another
       request `call_mismatch` or spent `spent`. An attached request's
       own pin raises none: its credential line was raised already
       (`Opus.Host.AttachedFetch`);
    4. only then is the host resolved, once, through
       `Sanctum.Network.pin/2`, IPv4 first and IPv6 only when no IPv4
       address resolves, and a name that resolves to nothing is
       `resolution`. A host the names refused is never resolved, so a
       guest cannot carry data out in the labels of a name its policy
       refuses;
    5. a metadata address (`Prima.Cidr.metadata?/1`) is `metadata`,
       whatever the policy grants;
    6. a private address (`Prima.Cidr.private_ip?/1`) is `denied` unless
       the edge grants it (`egress.private_ips`, IPs and CIDRs); an
       authority with no edge, or an edge with no egress, grants no
       private address. The operator's `CYFR_PRIVATE_EGRESS_TARGETS` is
       the control plane's own and never applies to a guest.

  A pin answers the address with the URL's scheme and port, its host (an
  IPv6 literal in brackets), an `id` minted for it, an `expires_at` one
  header window (`Prima.WorkerAuth.window_ms/0`) past the call and the
  call's number. "This time only" covers the request its number names
  until the keeper's recheck (`recheck`), the decision that admits the
  request, spends it: a pin to the same request under the same number is
  answered again until then, and a recheck of a spent number is
  `spent`. Every
  request is decided here afresh: the relay asks again at the moment it
  sends (the Go runtime's relay). Each of the five refusals of the address is recorded
  once, here, as a denial of the attempt's reagent in its athanor
  (`Sanctum.Policy.Enforcement.record/1`, as `Opus.Host.Storage` records
  a runner's `record_denial`): `domain` as `domain_blocked`, the others as
  `denied`. Its reason is led by the request's purpose (`fetch: …`,
  `attached: …`) and names the host and never the URL, whose path and
  query can carry a credential. No runner records a pin's refusal again.

  `pin/2` takes the purposes a runner may ask for and `:attached`, the pin
  CYFR takes for an attached request (`Opus.Host.AttachedFetch`), which
  names the need it carries (`:need`), is decided the same way and is
  recorded as its own; a runner's
  `egress_pin` naming `attached` never reaches here, since its args do not
  read (`Prima.PinnedTarget.read_request/1`).

  Pins are not persisted. The pins an attempt was answered are kept, each
  as its origin (a `%URI{}` of its scheme, host and port) under the
  attempt and its id, in a node-local ETS table for two header windows,
  which is as long as a redirect of the request a pin was answered for
  can follow it: one window for the pin and one for the answer's own
  timeout (`Prima.HostAPI.request_timeout_ms/1`).
  `Opus.Host.Egress.Pins` owns the table and sweeps it; `Opus.Supervisor`
  starts it once for the node, before the host listener whose calls
  write it.

  Names resolve through `:inet`, or, in a test build alone (`Prima.TestSeam.value/2`),
  through the module the application's `:egress_resolver` names, a test's
  scripted resolver, which answers `getaddr/2` as `:inet` does; a release
  resolves through `:inet` whatever its configuration says.
  """

  require Prima.TestSeam

  alias Opus.Attempt
  alias Prima.Authority
  alias Prima.Authority.Blob.Edge
  alias Prima.PinnedTarget

  @window_ms Prima.WorkerAuth.window_ms()
  @keep_ms 2 * @window_ms
  @table __MODULE__

  @typedoc "An attached request's pin: the URL and the need whose credential it carries."
  @type attached :: %{
          url: String.t(),
          purpose: :attached,
          from: nil,
          need: String.t(),
          ask_no: pos_integer()
        }

  @typedoc "What `pin/2` answers."
  @type answer ::
          {:ok, PinnedTarget.t()}
          | {:error, :lost | :ended | :unavailable | PinnedTarget.refusal()}

  @doc """
  Pin the address the attempt of `caller` (the verified header) may reach
  `request`'s URL at, for its purpose.
  """
  @spec pin(Attempt.caller(), PinnedTarget.request() | attached()) :: answer()
  def pin(caller, %{url: url, purpose: _purpose} = request) when is_binary(url) do
    now = System.system_time(:millisecond)

    resolver =
      Prima.TestSeam.value(:inet, fn -> Application.get_env(:cyfr, :egress_resolver, :inet) end)

    with {:ok, chain} <- Attempt.call(caller.instance, caller.execution_id, caller, :chain) do
      case decide(caller, request, chain, resolver, now) do
        {:ok, pin} ->
          remember(caller, pin, now)
          {:ok, pin}

        {:refused, :malformed, _sentence} ->
          {:error, :malformed}

        {:refused, refusal, sentence} ->
          record(chain, refusal, request.purpose, sentence)
          {:error, refusal}

        {:error, _refusal} = refused ->
          refused
      end
    end
  end

  @doc """
  The decision of one pin for `caller`'s `request` under `chain`, in the
  module doc's order, resolving through `resolver` at `now`: the pin, a
  refusal of the address with its sentence, or a refusal by the call's
  number.
  """
  @spec decide(Attempt.caller(), map(), map(), module(), integer()) ::
          {:ok, PinnedTarget.t()} | {:refused, atom(), String.t()} | {:error, term()}
  def decide(caller, request, chain, resolver, now) do
    edge = edge(chain.authority)

    # The name checks and the line come before the resolution: a refused
    # host is never looked up.
    with {:ok, uri} <- parse(request.url),
         :ok <- domain_allowed(uri, edge),
         :ok <- same_origin(caller, request, uri, now),
         :ok <- line(caller, request, uri),
         {:ok, pinned} <- resolve(request.url, resolver),
         :ok <- permitted(pinned, private_ips(edge)),
         {:ok, pin} <- pinned(pinned, request.ask_no, now),
         :ok <- spend(caller, request, uri) do
      {:ok, pin}
    end
  end

  # A runner's pin asks its line; an attached request raised its own.
  defp line(_caller, %{purpose: :attached}, _uri), do: :ok

  # The question names what is reached and for which task: the origin,
  # then the call's number in its run and the run's id, so a person
  # matches the card against the run Activities lists. The request's
  # path is not shown.
  defp line(caller, request, uri) do
    host = host_of(uri)
    {_op, digest} = call = call(request, uri)

    Opus.Host.Question.line(step(caller, "line"), request.ask_no, call, %{
      line: {:http, host},
      summary: Prima.Question.Line.encode({:http, host}),
      operation:
        "#{scheme_of(uri)}://#{host}:#{uri.port}\n" <>
          "call #{request.ask_no} of run #{caller.execution_id}",
      request_digest: digest,
      connection: nil
    })
  end

  # The keeper's recheck admits the request: it spends the number.
  defp spend(caller, %{recheck: true} = request, uri) do
    Attempt.call(
      caller.instance,
      caller.execution_id,
      step(caller, "spend"),
      {:spend, request.ask_no, call(request, uri)}
    )
  end

  defp spend(_caller, _request, _uri), do: :ok

  # The request's stable members, as a runner's args spell them, its URL
  # as the keeper sends it (`sent_url/1`).
  defp call(request, uri) do
    args = %{"url" => sent_url(uri), "purpose" => Atom.to_string(request.purpose)}
    args = if request.from, do: Map.put(args, "from", request.from), else: args
    {:egress_pin, Opus.Host.call_digest(:egress_pin, args)}
  end

  # The URL the keeper sends a pinned request as and asks its recheck
  # with, in the form step 3 of the moduledoc defines.
  defp sent_url(%URI{} = uri) do
    scheme = scheme_of(uri)
    port = if uri.port == URI.default_port(scheme), do: "", else: ":#{uri.port}"
    path = if uri.path in [nil, ""], do: "/", else: uri.path
    query = if uri.query, do: "?" <> uri.query, else: ""
    "#{scheme}://#{host_of(uri)}#{port}#{path}#{query}"
  end

  defp step(caller, name), do: %{caller | nonce: caller.nonce <> "/pin-" <> name}

  defp parse(url) do
    case Prima.Network.parse_url(url) do
      {:ok, uri} -> {:ok, uri}
      {:error, _invalid, sentence} -> {:refused, :malformed, sentence}
    end
  end

  # Resolved once, under no private-address policy: a metadata address is
  # this step's one refusal, and it is refused before any policy. The
  # private-address policy is applied to that same address next, so
  # nothing is resolved twice.
  defp resolve(url, resolver) do
    case Sanctum.Network.pin(url, private_policy: :allow_all, resolver: resolver) do
      {:ok, pinned} -> {:ok, pinned}
      {:error, :private_ip_blocked, sentence} -> {:refused, :metadata, sentence}
      {:error, :dns_error, sentence} -> {:refused, :resolution, sentence}
      {:error, _invalid, sentence} -> {:refused, :malformed, sentence}
    end
  end

  defp permitted(pinned, private_ips) do
    case Prima.Network.pin(pinned.uri, pinned.ip_tuple, private_policy: {:allowlist, private_ips}) do
      {:ok, _pinned} -> :ok
      {:error, :private_ip_blocked, sentence} -> {:refused, :denied, sentence}
    end
  end

  # The admitted authority's edge; an authority with none (`resources:
  # :none`) reads as `nil`, which allows no domain and grants no private
  # address.
  defp edge(%Authority{resources: %Edge{} = edge}), do: edge
  defp edge(_authority), do: nil

  defp domain_allowed(%URI{host: host} = uri, edge) do
    if Prima.Network.domain_allowed?(host, Edge.domains(edge)),
      do: :ok,
      else: {:refused, :domain, "host #{host_of(uri)} is not in the egress domains"}
  end

  defp private_ips(%Edge{egress: %{private_ips: ips}}) when is_list(ips), do: ips
  defp private_ips(_edge), do: []

  # A redirect carries the request's credentials, so it keeps to the
  # origin of the pin it follows: a hop to another scheme, host or port,
  # or from a pin this attempt holds no live row of (never answered, or
  # past its keep), is refused.
  defp same_origin(_caller, %{purpose: purpose}, _uri, _now) when purpose != :redirect, do: :ok

  defp same_origin(caller, %{from: from}, uri, now) do
    case :ets.lookup(@table, {caller.attempt, from}) do
      [{_key, origin, keep_until}] when keep_until >= now ->
        if Prima.Network.same_origin?(uri, origin),
          do: :ok,
          else: redirect_refused("to another origin than its pin's", uri)

      _none_live ->
        redirect_refused("from a pin this attempt holds none of", uri)
    end
  end

  defp redirect_refused(why, uri) do
    {:refused, :redirect_credentials,
     "redirect to #{scheme_of(uri)}://#{host_of(uri)}:#{uri.port} refused with credentials: " <>
       why}
  end

  defp pinned(%{ip: ip, ip_tuple: ip_tuple, uri: uri}, ask_no, now) do
    pin = %PinnedTarget{
      id: "pin_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false),
      ip: ip,
      family: if(tuple_size(ip_tuple) == 4, do: 4, else: 6),
      scheme: scheme_of(uri),
      port: uri.port,
      host: host_of(uri),
      expires_at: now + @window_ms,
      ask_no: ask_no
    }

    if PinnedTarget.valid?(pin),
      do: {:ok, pin},
      else: {:refused, :malformed, "the URL names no host a pin can carry"}
  end

  # `URI` answers an IPv6 literal without its brackets; a pin carries it as
  # the Host header and the certificate name it, in brackets.
  defp host_of(%URI{host: host}) do
    host = String.downcase(host)

    case :inet.parse_ipv6strict_address(String.to_charlist(host)) do
      {:ok, _address} -> "[" <> host <> "]"
      {:error, _not_v6} -> host
    end
  end

  defp scheme_of(%URI{scheme: scheme}), do: String.downcase(scheme)

  defp remember(caller, pin, now) do
    origin = %URI{scheme: pin.scheme, host: pin.host, port: pin.port}
    :ets.insert(@table, {{caller.attempt, pin.id}, origin, now + @keep_ms})
    :ok
  end

  # The same record a runner's `record_denial` of a policy refusal writes,
  # attributed to the attempt's reagent, by its reference, in its guest context, its reason
  # led by the purpose the pin was asked for: a host outside the domains as
  # the domain refusal it is, every other refusal as a denial.
  defp record(chain, refusal, purpose, sentence) do
    Sanctum.Policy.Enforcement.record(%{
      ctx: chain.ctx,
      entry_ref: chain.entry_ref,
      event_type: if(refusal == :domain, do: :domain_blocked, else: :denied),
      decision: :denied,
      decision_reason: "#{purpose}: #{sentence}"
    })
  end

  defmodule Pins do
    @moduledoc false
    # The node's table of recent pins, `{{attempt, id}, origin,
    # keep_until}`, owned here and swept each header window of every row
    # past its keep_until. `Opus.Supervisor` starts the one owner, so
    # every listener's calls share one table.

    use GenServer

    @table Opus.Host.Egress
    @window_ms Prima.WorkerAuth.window_ms()

    def child_spec(_opts) do
      %{id: __MODULE__, start: {__MODULE__, :start_link, []}}
    end

    def start_link, do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

    @impl true
    def init(:ok) do
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])

      Process.send_after(self(), :sweep, @window_ms)
      {:ok, nil}
    end

    @impl true
    def handle_info(:sweep, state) do
      now = System.system_time(:millisecond)

      :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])

      Process.send_after(self(), :sweep, @window_ms)
      {:noreply, state}
    end
  end
end
