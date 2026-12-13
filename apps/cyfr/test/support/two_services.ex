# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.TwoServices do
  @moduledoc """
  What an integration test needs to run work on the two worker services of
  the test boot at once: the runtime (`Cyfr.Test.RuntimeService`,
  `wrk_local`), which runs a reagent for real in runners that are OS
  processes of their own, and the scripted service
  (`Cyfr.Test.ScriptedWorker`, `wrk_scripted`), which answers from a
  script. Both are reached over HTTP and hold keys of their own. Users are
  `async: false`: the routing, the runtime, the scripted service and
  the suite's wire are each one.

  - The athanor: `lay_seed!/2` lays a seed whose brain is the step stub
    (`stub/0`), a reagent exporting `model:chat/chat@1.0.0` the runtime
    runs for real, laid as `r:local.openai` since Aqua's brains are a fixed
    list of names, under the limits its manifest asks for; `arm!/2` hands
    its runs the key and the token its need names. `scripted/0` names a reagent only the scripted
    service runs.
  - The routing: `route!/2` sends the runs of a reference both services
    can run to one of them, until it is called again.
  - Work under one authority: `root!/3` admits a root holding the
    reservation an authority's budget names, and `run_child!/6` runs a
    child of it on a call document, charged as a chain's child is;
    `scripted_run!/1` is one such child on the scripted service.
  - The wire: `Wire` is a proxy that forwards what it is told to, loses
    what it is told to, holds a call a test asks for until the test lets
    it go, and records what crossed it, each call read as the host reads
    it. The runtime's runners reach CYFR's host listener through the
    suite's own wire (`Cyfr.Test.RuntimeService.wire!/1`) for the whole run,
    so a test holds a guest at one of its host calls (`hold!/2`), reads
    what crossed (`calls/1`, `entered/1`) once it is recorded
    (`settled!/0`) and loses a call (`plan!/2`) without restarting the
    service.

  Every function that attaches a handler, starts a process or changes
  configuration or the wire undoes it when the test ends
  (`ExUnit.Callbacks.on_exit/1`), so each is called from the test process.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Prima.Authority
  alias Cyfr.Test.{AttemptFixtures, ScriptedWorker}
  alias Prima.Test.AuthorityFixtures

  @stub "r:local.openai"
  @scripted "r:local.two-workers"
  @version "0.1.0"
  @key_field "STUB_API_KEY"
  @stub_scopes ["stub.chat"]
  @stub_host "step-stub.example"

  # The function the synthetic root and a scripted run name: the scripted
  # service answers from its script whatever is called.
  @root_function "api#run"

  @stub_limits %{
    "timeout" => "1m",
    "max_memory_bytes" => 67_108_864,
    "max_request_size" => 1_048_576,
    "max_response_size" => 5_242_880,
    "rate_limit" => %{"requests" => 10_000, "window" => "1m"}
  }

  @doc "The step stub's name-level reference: the brain `lay_seed!/2` lays."
  @spec stub() :: String.t()
  def stub, do: @stub

  @doc """
  The scopes the step stub's OAuth need declares and `arm!/2` authorizes
  its entry for; a reagent armed through `arm!/3` declares the same.
  """
  @spec stub_scopes() :: [String.t()]
  def stub_scopes, do: @stub_scopes

  @doc """
  The host the step stub's OAuth need names and `arm!/2`'s entry is for,
  which nothing answers; a reagent armed through `arm!/3` names the same,
  inside its egress.
  """
  @spec stub_host() :: String.t()
  def stub_host, do: @stub_host

  @doc "The version the step stub is laid at."
  @spec version() :: String.t()
  def version, do: @version

  @doc "The name-level reference of the reagent `scripted_run!/1` runs on the scripted service."
  @spec scripted() :: String.t()
  def scripted, do: @scripted

  defmodule Wire do
    @moduledoc """
    A wire between a client and a listener: a Plug served on a loopback
    port that forwards each request, header and body as they are, to its
    `target` and answers what came back.

    What it does with a request is decided, in order, by:

      * its route's plan (`plan/3`): the next planned action of the
        route, consumed — `:forward`; `:forward_then_drop`, which
        forwards and answers 502 in place of the answer (lost after the
        listener acted); or `:drop`, which answers 502 without forwarding
        (lost before it acted);
      * its holds (`hold/3`): a forwarded request a hold's matcher accepts
        is held until its holder releases it (`release/2`) as forwarded or
        dropped, and the holder hears `{Wire, :held, ref, call, conn}`;
        a hold not released in a minute drops the request;
      * its hooks (`after_answer/2`): once a forwarded request's answer is
        back, each hook runs on the call before the answer goes on.

    A call (`t:call/0`) is a request as the host reads it: its route and
    callback, and for a host call the header's verified fields, their ids
    the ones the CYFR's file holds (`Opus.Host.local/2`), and the body and
    answer opened under the attempt's seal key (the opening's root derives
    it, over the fields as sent, `sent`); a runner's exit report is read
    plain; anything else has no fields.

    An answer of `Prima.WorkerWire.attached_frames_content_type/0` (an
    attached request's sealed frames) is streamed through as it arrives,
    each piece sent on as it comes and the content type kept, so a guest
    reads its answer while the control plane is still writing it; such a
    call is recorded with no opened answer. Every other answer is read
    whole and forwarded.

    A wire a test starts (`start!/1`) records every request; the suite's
    (`serve!/2`) records only while a test watches it (`watch/1`), and
    `reset/1` forgets everything a test asked of it, dropping every call
    still held.

    A watched call is recorded once its answer is back, so its listener
    acts on it before it is recorded: whatever the listener does in
    answering it can reach a test first. A watched call is crossing from
    just before the wire forwards or drops it until it is recorded or its
    request fails, and the wire is settled (`settled?/1`) when none is.
    """
    @behaviour Plug

    import Plug.Conn

    alias Opus.Keys
    alias Prima.{WorkerAuth, WorkerWire}

    @max_hold_ms 60_000

    @typedoc "A request as the host reads it."
    @type call :: %{
            route: String.t(),
            callback: atom() | nil,
            fields: map() | nil,
            sent: map() | nil,
            args: map() | nil,
            answer: map() | nil,
            action: atom()
          }

    @type t :: %{agent: pid() | atom(), server: pid(), url: String.t()}

    @doc "A wire to `target` for the calling test, stopped when it ends; it records every request."
    @spec start!(String.t()) :: t()
    def start!(target) do
      agent = ExUnit.Callbacks.start_supervised!({Agent, fn -> initial(true) end})

      server =
        ExUnit.Callbacks.start_supervised!(
          {Bandit,
           plug: {__MODULE__, %{agent: agent, target: target}},
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false}
        )

      wire(agent, server)
    end

    @doc """
    A wire to `target` for the rest of the run, its state kept under
    `name`, held by no test; it records only while watched.
    """
    @spec serve!(String.t(), atom()) :: t()
    def serve!(target, name) do
      {:ok, agent} = Agent.start(fn -> initial(false) end, name: name)

      {:ok, server} =
        Bandit.start_link(
          plug: {__MODULE__, %{agent: agent, target: target}},
          ip: {127, 0, 0, 1},
          port: 0,
          startup_log: false
        )

      Process.unlink(server)
      wire(name, server)
    end

    defp wire(agent, server) do
      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      %{agent: agent, server: server, url: "http://127.0.0.1:#{port}"}
    end

    defp initial(watching) do
      %{
        watching: watching,
        plan: %{},
        holds: [],
        held: %{},
        hooks: [],
        seen: [],
        calls: [],
        crossing: %{}
      }
    end

    @doc "Plan the next actions of `route`, in order."
    def plan(%{agent: agent}, route, actions) when is_list(actions),
      do: Agent.update(agent, &put_in(&1, [:plan, route], actions))

    @doc "What the wire did with each request of `route`, in order."
    def seen(%{agent: agent}, route) do
      for {^route, action} <- Enum.reverse(Agent.get(agent, & &1.seen)), do: action
    end

    @doc "Every call recorded, oldest first."
    @spec calls(t()) :: [call()]
    def calls(%{agent: agent}), do: agent |> Agent.get(& &1.calls) |> Enum.reverse()

    @doc "Record every request from now on."
    def watch(%{agent: agent}), do: Agent.update(agent, &%{&1 | watching: true})

    @doc """
    Whether every watched call is recorded: none is crossing but on a
    request process that has died.
    """
    @spec settled?(t()) :: boolean()
    def settled?(%{agent: agent}),
      do:
        agent |> Agent.get(& &1.crossing) |> Map.values() |> Enum.all?(&(not Process.alive?(&1)))

    @doc """
    Hold each forwarded call `matcher` accepts, telling `:holder` (default
    the caller) `{Wire, :held, ref, call, conn}`, or what `:notify` makes of
    the call and the held connection; only the first with `once: true`.
    Answers the hold's reference.
    """
    @spec hold(t(), (call() -> as_boolean(term())), keyword()) :: reference()
    def hold(%{agent: agent}, matcher, opts \\ []) when is_function(matcher, 1) do
      ref = make_ref()

      hold = %{
        ref: ref,
        matcher: matcher,
        holder: Keyword.get(opts, :holder, self()),
        notify:
          Keyword.get(opts, :notify, fn call, conn -> {__MODULE__, :held, ref, call, conn} end),
        once: Keyword.get(opts, :once, false)
      }

      Agent.update(agent, &%{&1 | holds: &1.holds ++ [hold]})
      hold.ref
    end

    @doc "Let the held call on `conn` go on: `:forward` it, or `:drop` it as lost."
    def release(conn, how \\ :forward) when is_pid(conn) and how in [:forward, :drop] do
      send(conn, {__MODULE__, :release, how})
      :ok
    end

    @doc "Run `hook` on every call whose answer came back, before the answer goes on."
    def after_answer(%{agent: agent}, hook) when is_function(hook, 1),
      do: Agent.update(agent, &%{&1 | hooks: &1.hooks ++ [hook]})

    @doc """
    Forget every plan, hold, hook and record, and stop recording; drop
    every call still held.
    """
    def reset(%{agent: agent}) do
      held = Agent.get_and_update(agent, fn state -> {Map.keys(state.held), initial(false)} end)
      Enum.each(held, &release(&1, :drop))
    end

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, %{agent: agent, target: target}) do
      {:ok, body, conn} = read_body(conn, length: 16_000_000)
      route = conn.request_path

      # Unwatched, a request is forwarded as it is and nothing is read: a
      # plan, a hold and a hook are a watching test's.
      {action, answer} =
        if Agent.get(agent, & &1.watching) do
          call = read(route, get_req_header(conn, WorkerWire.auth_header()), body)

          action =
            case planned(agent, route) do
              :forward -> holding(agent, call)
              planned -> planned
            end

          mark = crossing(agent)

          try do
            answer =
              if action == :drop,
                do: :dropped,
                else: forward(conn, target, route, body, action == :forward)

            call = %{call | action: action, answer: answered(call, answer)}

            if match?(%Req.Response{}, answer) or match?({:streamed, _}, answer),
              do: hooks(agent, call)

            record(agent, route, call)
            {action, answer}
          after
            crossed(agent, mark)
          end
        else
          {:forward, forward(conn, target, route, body, true)}
        end

      case {action, answer} do
        {:forward, {:streamed, conn}} ->
          conn

        {:forward, %Req.Response{status: status, body: answer}} ->
          conn |> put_resp_content_type("application/json") |> send_resp(status, answer)

        _lost ->
          send_resp(conn, 502, "")
      end
    end

    defp planned(agent, route) do
      Agent.get_and_update(agent, fn state ->
        case get_in(state, [:plan, route]) do
          [action | rest] -> {action, put_in(state, [:plan, route], rest)}
          _ -> {:forward, state}
        end
      end)
    end

    # A hold's matcher runs here, in the request's own process, which no
    # CYFR binds: a matcher that reads the database binds its CYFR itself
    # and reads under the holding test's shared sandbox.
    defp holding(agent, call) do
      claimed =
        agent
        |> Agent.get(& &1.holds)
        |> Enum.find(fn hold -> matches?(hold, call) end)
        |> claim(agent)

      case claimed do
        nil ->
          :forward

        hold ->
          send(hold.holder, hold.notify.(call, self()))

          how =
            receive do
              {__MODULE__, :release, how} -> how
            after
              @max_hold_ms -> :drop
            end

          conn = self()
          Agent.update(agent, &%{&1 | held: Map.delete(&1.held, conn)})
          how
      end
    end

    defp matches?(hold, call) do
      hold.matcher.(call)
    rescue
      _ -> false
    end

    defp claim(nil, _agent), do: nil

    # The held connection is this request's process; the update runs in the
    # agent's.
    defp claim(hold, agent) do
      conn = self()

      Agent.get_and_update(agent, fn state ->
        present = Enum.any?(state.holds, &(&1.ref == hold.ref))

        holds =
          if hold.once, do: Enum.reject(state.holds, &(&1.ref == hold.ref)), else: state.holds

        if present,
          do: {hold, %{state | holds: holds, held: Map.put(state.held, conn, hold.ref)}},
          else: {nil, state}
      end)
    end

    defp hooks(agent, call) do
      for hook <- Agent.get(agent, & &1.hooks), do: hook.(call)
    end

    # A call's mark is set before its listener can act on it and cleared
    # only after the call is recorded, or its request has failed: a reader
    # that finds no mark finds every call the listener acted on recorded.
    # The mark names the request's process, which a kill may stop before it
    # clears it.
    defp crossing(agent) do
      mark = make_ref()
      conn = self()

      Agent.update(agent, fn
        %{watching: true} = state -> put_in(state, [:crossing, mark], conn)
        state -> state
      end)

      mark
    end

    defp crossed(agent, mark),
      do: Agent.update(agent, &%{&1 | crossing: Map.delete(&1.crossing, mark)})

    defp record(agent, route, call) do
      Agent.update(agent, fn
        %{watching: true} = state ->
          %{state | seen: [{route, call.action} | state.seen], calls: [call | state.calls]}

        state ->
          state
      end)
    end

    # The listener's answer: read whole, or, for an answer of sealed frames
    # the wire is to pass on, streamed to the client piece by piece as it
    # arrives (`{:streamed, conn}`).
    defp forward(conn, target, route, body, stream?) do
      headers =
        for {name, value} <- conn.req_headers,
            name in [WorkerWire.auth_header(), "content-type"],
            do: {name, value}

      Process.delete({__MODULE__, :streamed})

      into = fn {:data, data}, {req, resp} ->
        cond do
          not (stream? and frames?(resp)) -> {:cont, {req, %{resp | body: resp.body <> data}}}
          stream_piece(conn, data) == :ok -> {:cont, {req, resp}}
          true -> {:halt, {req, resp}}
        end
      end

      response =
        Req.post!(target <> route,
          headers: headers,
          body: body,
          retry: false,
          decode_body: false,
          compressed: false,
          receive_timeout: 60_000,
          into: into
        )

      case Process.delete({__MODULE__, :streamed}) do
        %Plug.Conn{} = streamed ->
          {:streamed, streamed}

        nil when stream? ->
          # An answer of frames with no body is a stream with no piece.
          if frames?(response), do: {:streamed, start_stream(conn)}, else: response

        nil ->
          response
      end
    end

    defp frames?(%Req.Response{} = response) do
      response
      |> Req.Response.get_header("content-type")
      |> Enum.any?(&(&1 == WorkerWire.attached_frames_content_type()))
    end

    # One piece of a streamed answer sent on, the stream opened with the
    # first. A client that is gone stops the answer: the rest is not read.
    defp stream_piece(conn, data) do
      streaming = Process.get({__MODULE__, :streamed}) || start_stream(conn)

      case chunk(streaming, data) do
        {:ok, streaming} ->
          Process.put({__MODULE__, :streamed}, streaming)
          :ok

        {:error, _closed} ->
          Process.put({__MODULE__, :streamed}, streaming)
          :closed
      end
    end

    defp start_stream(conn) do
      conn
      |> put_resp_content_type(WorkerWire.attached_frames_content_type(), nil)
      |> send_chunked(200)
    end

    # ---------------------------------------------------------------------------
    # Reading a request as the host does
    # ---------------------------------------------------------------------------

    defp read(route, headers, body) do
      base = %{
        route: route,
        callback: nil,
        fields: nil,
        sent: nil,
        args: nil,
        answer: nil,
        action: nil
      }

      with "/host/v1/" <> _ <- route,
           {:ok, callback} <- WorkerWire.host_callback(route),
           [header] <- headers,
           {:ok, fields, sent, args} <- open(callback, header, body) do
        %{base | callback: callback, fields: fields, sent: sent, args: args}
      else
        _ ->
          case WorkerWire.host_callback(route) do
            {:ok, callback} -> %{base | callback: callback}
            :error -> base
          end
      end
    end

    defp open(:runner_exited, header, body) do
      with {:ok, fields, _hash} <-
             WorkerAuth.verify_report_header(Keys.root(), header, now()),
           {:ok, %{"args" => args}} <- Jason.decode(body) do
        {:ok, fields, fields, args}
      end
    end

    defp open(_callback, header, body) do
      instance = Arca.Test.SuiteBoot.instance()

      with {:ok, standing} <- Keys.standing(instance),
           {:ok, fields, _hash} <-
             WorkerAuth.verify_host_call_header(
               Keys.opening_root(instance),
               header,
               now(),
               standing
             ),
           {:ok, seal_key} <- WorkerAuth.attempt_seal_key(Keys.opening_root(instance), fields),
           {:ok, json} <- WorkerAuth.open_call(seal_key, :body, fields, body),
           {:ok, %{"args" => args}} <- Jason.decode(json),
           {:ok, local} <- Opus.Host.local(instance, fields) do
        {:ok, local, fields, args}
      end
    end

    defp answered(%{fields: nil}, _answer), do: nil
    defp answered(_call, :dropped), do: nil
    defp answered(_call, {:streamed, _conn}), do: nil

    defp answered(%{callback: :runner_exited}, %Req.Response{status: 200, body: body}),
      do: decoded(body)

    defp answered(%{sent: fields}, %Req.Response{status: 200, body: sealed}) do
      root = Keys.opening_root(Arca.Test.SuiteBoot.instance())

      with {:ok, seal_key} <- WorkerAuth.attempt_seal_key(root, fields),
           {:ok, json} <- WorkerAuth.open_call(seal_key, :answer, fields, sealed) do
        decoded(json)
      else
        _ -> nil
      end
    end

    defp answered(_call, _answer), do: nil

    defp decoded(json) do
      case Jason.decode(json) do
        {:ok, %{} = answer} -> answer
        _ -> nil
      end
    end

    defp now, do: System.system_time(:millisecond)
  end

  # ---------------------------------------------------------------------------
  # The athanor
  # ---------------------------------------------------------------------------

  @doc """
  Lay a seed at `seed` whose one reagent is the step stub and whose soul
  runs on it, and answer `seed`. `opts[:limits]` is merged over the limits the
  stub's manifest asks for (`caps.limits`), which a run of it holds.
  """
  @spec lay_seed!(Path.t(), keyword()) :: Path.t()
  def lay_seed!(seed, opts \\ []) do
    unit =
      Cyfr.Test.Guests.lay!(
        Path.join([seed, "entries", "local", "r", "openai", @version]),
        :step_stub
      )

    manifest = %{
      "name" => "openai",
      "version" => @version,
      "publisher" => "local",
      "description" => "The step stub: a model reagent the two-service matrix runs",
      "needs" => %{
        "api_key" => %{
          "type" => "oauth:step-stub",
          "reason" => "to read a key and a token as a model reagent does",
          "required" => true,
          "fields" => [@key_field],
          "scopes" => @stub_scopes,
          "hosts" => [@stub_host]
        }
      },
      "caps" => %{
        "egress" => %{"domains" => [@stub_host]},
        "limits" => Map.merge(@stub_limits, Keyword.get(opts, :limits, %{}))
      }
    }

    File.write!(Path.join(unit, "cyfr-manifest.json"), Jason.encode!(manifest))
    File.mkdir_p!(Path.join(seed, "aqua"))

    File.write!(Path.join([seed, "aqua", "aqua.md"]), """
    ---
    title: Aqua
    ---

    You answer the person.
    """)

    Cyfr.Test.SeedBundle.seat!(seed, member: "stub", brain_ref: @stub, model: "step-stub")

    seed
  end

  @doc """
  Give the person of `ctx` an OAuth entry whose field is `key` and whose
  bundle holds `token` under the stub's scopes, allow the stub's `secret`
  and `credential` lines always for the person with that entry, and hand
  both to every run of the stub once its runner has attached, before the
  attach is answered and its guest runs: the key through a `secret_get`
  and the token through an `oauth_token`, each under a call number of its
  own on the run's attempt, as a guest's `cyfr:host/secrets` calls hand
  them over. Each joins the run's masking set. `ctx` is a person's
  (`Sanctum.TestContext.person!/2`), since only a person answers a line.
  Answers both, the credentials to look for.
  """
  @spec arm!(Sanctum.Context.t(), key: String.t(), token: String.t()) :: [String.t()]
  def arm!(ctx, key: key, token: token), do: arm!(ctx, @stub, key: key, token: token)

  @doc """
  `arm!/2` for the reagent `ref`, whose `api_key` need reads the step
  stub's field and scopes for the provider it names.
  """
  @spec arm!(Sanctum.Context.t(), String.t(), key: String.t(), token: String.t()) :: [String.t()]
  def arm!(ctx, ref, key: key, token: token) do
    # The entry names the provider `ref`'s need names, the one its token is
    # dispensed for (`dispense/6`): `step-stub` for the stub, the brief's
    # own for the brief. None has a preset, so the entry names its
    # endpoints, ones nothing answers: the token it holds never expires.
    # The run is handed the key and dispensed the token, so the entry is
    # disclosed, to the stub's own host.
    provider = need_provider!(ctx, ref)

    params = %{
      name: "#{ref} key",
      kind: "oauth",
      provider_hint: provider,
      fields: %{@key_field => key},
      oauth: %{"access_token" => token},
      oauth_scopes: @stub_scopes,
      oauth_endpoints: %{
        "authorize_url" => "https://idp.step-stub.example/authorize",
        "token_url" => "https://idp.step-stub.example/token"
      },
      destination: %{"hosts" => [@stub_host], "scheme" => "https"},
      disclose: true
    }

    # Entering the key is a sensitive change, confirmed as its person
    # confirms it (`Sanctum.TestContext.confirmed/3`).
    entering =
      Sanctum.TestContext.confirmed(ctx, :credential_entry, %{
        operation: "vault.create",
        arguments: params,
        resource: params.name
      })

    {:ok, entry} = Sanctum.Vault.create(entering, params)
    {:ok, %{namespace: publisher, name: name}} = Prima.EntryRef.parse(ref)

    # A run started on the person's page is the person's: its lines are
    # covered by their standing always for that caller, naming the entry.
    for line <- ["secret api_key", "credential api_key #{provider}"] do
      {:ok, _standing} =
        Sanctum.Questions.set(
          ctx,
          publisher,
          name,
          line,
          Sanctum.Questions.line_digest(line),
          %Prima.Question.Standing{effect: :allow, caller: :person},
          %{vault_entry_id: entry.id}
        )
    end

    dispense_after_attach!(ctx, ref, key, token, provider)
    [key, token]
  end

  # The provider `ref`'s credential need is for: the qualifier of its
  # type, read from the newest installed version's manifest.
  defp need_provider!(ctx, ref) do
    {:ok, cref} = Prima.EntryRef.parse(ref)
    {:ok, row} = Sanctum.Consent.Entries.get_latest(ctx, cref.name, cref.namespace, cref.kind)
    {:ok, manifest} = Prima.Manifest.decode_strict(Map.get(row, :manifest))

    %{qualifier: qualifier} =
      Enum.find(Prima.Manifest.Needs.from_manifest(manifest), &(&1.name == "api_key"))

    qualifier
  end

  # Hand `key` by a `secret_get` and `token` by an `oauth_token` on the
  # attempt of every run of `ref` once it is its runner's: when its
  # runner's attach is answered, or, for a child its parent's runner is
  # handed at its admission, when that admission is answered; in either
  # case before the answer reaches the runner, so both are in the run's
  # masking set before its guest starts. `provider` is the one the entry
  # and its need name.
  defp dispense_after_attach!(ctx, ref, key, token, provider) do
    wire = watch!()

    Wire.after_answer(wire, fn
      %{callback: :attach, fields: %{execution_id: id}, answer: %{"ok" => _nothing}} ->
        dispense(ctx, ref, id, {key, token}, provider)

      %{callback: :admit_child, answer: %{"ok" => %{"assignment" => assignment}}} ->
        {:ok, %{execution_id: wire}} = Prima.Assignment.read(assignment)
        {:ok, {_cyfr, id}} = Prima.Instance.Wire.decode(wire)
        dispense(ctx, ref, id, {key, token}, provider)

      _call ->
        :ok
    end)
  end

  defp dispense(ctx, ref, id, {key, token}, provider) do
    # An answer's hook runs in the request's process, which no CYFR binds.
    case Arca.Instance.bind(ctx.instance, fn -> Arca.Repo.get(Arca.Schemas.Execution, id) end) do
      %{reference: reference} ->
        if String.starts_with?(reference, ref <> ":") do
          attempt = AttemptFixtures.current!(ctx.athanor_id, id)

          # Each a guarded call under a number of its own on the attempt.
          %{"ok" => ^key} =
            AttemptFixtures.call(attempt, "secret_get", %{"ask_no" => 1, "field" => @key_field})

          %{"ok" => ^token} =
            AttemptFixtures.call(attempt, "oauth_token", %{"ask_no" => 2, "provider" => provider})
        end

        :ok

      nil ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The routing
  # ---------------------------------------------------------------------------

  @doc """
  Send the runs of `refs`, which the scripted service scripts, to
  `:scripted` or to `:runtime` from now on: `config :cyfr, :locus_runtime_workers` with the
  scripted service's entry for them ahead of the rest, or without it. A run
  is routed when it is dispatched, so one already dispatched stays where it
  is. The caller restores `:locus_runtime_workers` when its test ends.
  """
  @spec route!(:scripted | :runtime, [String.t()] | String.t()) :: :ok
  def route!(:scripted, refs) do
    configured = Application.get_env(:cyfr, :locus_runtime_workers)
    Application.put_env(:cyfr, :locus_runtime_workers, ScriptedWorker.workers(refs, configured))
  end

  def route!(:runtime, _refs) do
    configured = Application.get_env(:cyfr, :locus_runtime_workers, [])
    scripted = ScriptedWorker.service()

    Application.put_env(
      :cyfr,
      :locus_runtime_workers,
      Enum.reject(configured, &(&1[:id] == scripted))
    )
  end

  # ---------------------------------------------------------------------------
  # Work under one authority
  # ---------------------------------------------------------------------------

  @typedoc "A root `root!/3` admitted: its execution id and the attempt that owns it."
  @type root :: %{id: String.t(), attempt: String.t()}

  @doc """
  Admit a synthetic root under `authority`: a running row with the
  invocation reservation the authority's budget names, as a root's
  admission mints it, and no guest. The root records `ctx`'s origin, the
  admission path the case models. `opts[:cap]` is the reservation's cap
  (default the budget's).
  """
  @spec root!(Sanctum.Context.t(), Authority.t(), keyword()) :: root()
  def root!(ctx, %Authority{budget: budget}, opts \\ []) do
    root_id = "exec_two_services_root_#{System.unique_integer([:positive])}"
    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        ctx.instance,
        %{
          id: root_id,
          reference: "#{AuthorityFixtures.caller_ref()}:1.0.0",
          function: @root_function,
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          origin: ctx.origin
        },
        reservation: %{budget_id: budget.id, cap: Keyword.get(opts, :cap, budget.cap)},
        grant: grant,
        verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
      )

    %{id: root_id, attempt: attempt.attempt}
  end

  @doc """
  Run `reference` on `call`, a call document (`Prima.Call`), as a child of
  `root` under
  `authority`, as a chain's child is run: its step charges the root's
  budget, its charge row is taken in the root's reservation, and its
  attempt holds both until it stops. Blocks until the run ends, in the
  calling process, its waiter. With `opts[:notify]`, that process is sent
  `{:child_admitted, id}` as the child is admitted (`with_child_id/2`).
  Answers what the run answered and the child's id, nil for a child
  refused before its admission.
  """
  @spec run_child!(Sanctum.Context.t(), Authority.t(), root(), String.t(), map(), keyword()) ::
          {{:ok, map()} | {:error, term()}, String.t() | nil}
  def run_child!(ctx, %Authority{} = authority, root, reference, call, opts \\ []) do
    with_child_id(
      fn ->
        Opus.run_child(authority, reference, nil, call,
          ctx: ctx,
          parent_execution_id: root.id,
          root_execution_id: root.id,
          attempt: root.attempt,
          declared_needs: [],
          retention_class: "chat_step"
        )
      end,
      Keyword.get(opts, :notify)
    )
  end

  @doc """
  Call `run`, which admits at most one child in the calling process
  (`Opus.run_child/5`, or a helper that calls it), and answer what it
  answered with the id CYFR minted for that child, nil when it admitted
  none. A child's id is CYFR's alone to mint, so a test reads it from the
  child's admission, announced in the admitting process
  (`[:cyfr, :opus, :execute, :start]`). With `notify`, that process is
  also sent `{:child_admitted, id}` as the child is admitted, before it
  runs.
  """
  @spec with_child_id((-> result), pid() | nil) :: {result, String.t() | nil}
        when result: term()
  def with_child_id(run, notify \\ nil) when is_function(run, 0) do
    waiter = self()
    handler = {__MODULE__, :child_admitted, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:cyfr, :opus, :execute, :start],
        fn _event, _measurements, %{execution_id: id}, _config ->
          if self() == waiter and is_nil(Process.get(handler)) do
            Process.put(handler, id)
            if notify, do: send(notify, {:child_admitted, id})
          end
        end,
        nil
      )

    # A waiter killed mid-run never reaches `after`: its handler goes when
    # it does.
    watcher =
      spawn(fn ->
        ref = Process.monitor(waiter)

        receive do
          {:DOWN, ^ref, :process, _pid, _reason} -> :ok
          :done -> :ok
        end

        :telemetry.detach(handler)
      end)

    try do
      {run.(), Process.get(handler)}
    after
      :telemetry.detach(handler)
      send(watcher, :done)
      Process.delete(handler)
    end
  end

  @doc """
  A scripted run: a child of a synthetic root, admitted with the charge
  its authority names, as a chain's child is, on the edge the root's
  manifest declares to it. Answers the result and the child's id.
  """
  @spec scripted_run!(Sanctum.Context.t()) :: {{:ok, map()} | {:error, term()}, String.t()}
  def scripted_run!(ctx) do
    auth = scripted_root()
    root = root!(ctx, auth, cap: 2)
    call = %{"function" => @root_function, "args" => %{}}
    run_child!(ctx, auth, root, "#{@scripted}:1.0.0", call)
  end

  # A root authority bound at the synthetic root's reagent, whose manifest
  # declares the scripted reagent, which needs nothing, and nothing else:
  # an invoke no edge declares is refused.
  defp scripted_root do
    caller = AuthorityFixtures.caller_ref()
    limits = AuthorityFixtures.limits_map()

    nodes = %{
      caller => %{"limits" => limits, "edges" => %{"@ingress" => %{}, @scripted => %{}}},
      @scripted => %{"limits" => limits, "edges" => %{}}
    }

    {:ok, blob} = Authority.Blob.parse(%{"canonical" => "jcs-1", "nodes" => nodes})

    {:ok, authority} =
      Authority.root(
        %{source_ref: caller, activation: %{caller => Prima.Digest.sha256(caller)}},
        blob,
        ceiling: AuthorityFixtures.ceiling()
      )

    authority
  end

  # ---------------------------------------------------------------------------
  # The suite's wire: holding a guest, and reading what crossed
  # ---------------------------------------------------------------------------

  @suite_wire __MODULE__.SuiteWire

  @doc """
  Start the suite's wire between the runtime's runners and `target`,
  CYFR's host listener, for the rest of the run, or answer it if it runs.
  """
  @spec serve_wire!(String.t()) :: Wire.t()
  def serve_wire!(target) do
    case wire() do
      nil ->
        wire = Wire.serve!(target, @suite_wire)
        :persistent_term.put({__MODULE__, :wire}, wire)
        wire

      wire ->
        wire
    end
  end

  @doc "The suite's wire, or nil before it is served."
  @spec wire() :: Wire.t() | nil
  def wire do
    with %{} = wire <- :persistent_term.get({__MODULE__, :wire}, nil),
         true <- Process.alive?(wire.server) do
      wire
    else
      _ -> nil
    end
  end

  @doc """
  Record every call crossing the suite's wire for this test, and forget
  them, with every plan, hold and hook, when it ends. Answers the wire.
  """
  @spec watch!() :: Wire.t()
  def watch! do
    wire = wire() || raise "the suite's wire is not served: run from the umbrella root"
    Wire.watch(wire)
    on_exit(fn -> Wire.reset(wire) end)
    wire
  end

  @doc """
  Wait until the suite's wire has recorded every call it took while
  watched (`Wire.settled?/1`); at once when it is not served. CYFR can end
  a run, and the test learn of it, before the calls that ended it are
  recorded, so a test settles the wire before it reads what crossed for a
  run that has ended.
  """
  @spec settled!() :: :ok
  def settled! do
    case wire() do
      nil ->
        :ok

      wire ->
        Prima.Test.Wait.wait_until(
          fn -> Wire.settled?(wire) end,
          30_000,
          "the suite's wire to record every call it took"
        )
    end
  end

  @doc "Every call that crossed the suite's wire while this test watched it, oldest first."
  @spec calls() :: [Wire.call()]
  def calls, do: Wire.calls(wire())

  @doc "The calls of `callback` that crossed for `execution_id`, oldest first."
  @spec calls(atom(), String.t()) :: [Wire.call()]
  def calls(callback, execution_id) do
    for %{callback: ^callback, fields: %{execution_id: ^execution_id}} = call <- calls(),
        do: call
  end

  @doc "Plan the next actions of the host route of `callback` on the suite's wire (`Wire.plan/3`)."
  @spec plan!(atom(), [atom()]) :: :ok
  def plan!(callback, actions) do
    wire = watch!()
    Wire.plan(wire, Prima.WorkerWire.host_route(callback), actions)
  end

  @doc "What the suite's wire did with each call of `callback`, in order."
  @spec seen(atom()) :: [atom()]
  def seen(callback), do: Wire.seen(wire(), Prima.WorkerWire.host_route(callback))

  @doc """
  Hold each host call of `callback` that `which` accepts — an execution
  id, or a function of the call's execution row (nil before it has one)
  and the call — on the suite's wire until the test lets it go
  (`release!/2`): the test receives `{:held, execution_id, conn}` for each.
  `once: true` holds only the first.
  """
  @spec hold!(atom(), String.t() | (map() | nil, Wire.call() -> as_boolean(term())), keyword()) ::
          :ok
  def hold!(callback, which, opts \\ []) do
    wire = watch!()

    _ref =
      Wire.hold(
        wire,
        &holding?(&1, callback, which),
        Keyword.merge(opts,
          holder: self(),
          notify: fn call, conn -> {:held, call.fields.execution_id, conn} end
        )
      )

    :ok
  end

  defp holding?(%{callback: callback, fields: %{execution_id: id}} = call, callback, which) do
    case which do
      ^id ->
        true

      fun when is_function(fun, 2) ->
        execution =
          Arca.Instance.bind(Arca.Test.SuiteBoot.instance(), fn ->
            Arca.Repo.get(Arca.Schemas.Execution, id)
          end)

        fun.(execution, call)

      _other ->
        false
    end
  end

  defp holding?(_call, _callback, _which), do: false

  @doc """
  A test for `hold!/3` that accepts the calls of the next child admitted
  under `parent_id`: a row under it that was not there when the test was
  made. A child's id is CYFR's alone to mint, so a test holds a child it
  is about to start by its place, and reads its id from `{:held, id, conn}`.
  """
  @spec next_child_of(String.t()) :: (map() | nil, Wire.call() -> boolean())
  def next_child_of(parent_id) when is_binary(parent_id) do
    known =
      for %{id: id, parent_execution_id: ^parent_id} <- Arca.Repo.all(Arca.Schemas.Execution),
          into: MapSet.new(),
          do: id

    fn row, _call ->
      row != nil and row.parent_execution_id == parent_id and not MapSet.member?(known, row.id)
    end
  end

  @doc "Let a held call go on (`:forward`), or lose it (`:drop`)."
  @spec release!(pid(), :forward | :drop) :: :ok
  def release!(conn, how \\ :forward), do: Wire.release(conn, how)

  @doc """
  The authority the guest of `execution_id` entered with, as the host
  handed it over: the one its assignment carries, read from the attach
  its runner made or, for a child claimed at its admission, from the
  `admit_child` answer that handed it to its runner. Nil when neither
  crossed the suite's wire while this test watched it.
  """
  @spec entered(String.t()) :: Authority.t() | nil
  def entered(execution_id) do
    Enum.find_value(calls(), fn
      %{callback: :attach, fields: %{execution_id: ^execution_id}, args: %{"assignment" => token}} ->
        authority_of(token)

      %{callback: :admit_child, answer: %{"ok" => %{"assignment" => token}}} ->
        with {:ok, %{execution_id: wire}} <- Prima.Assignment.read(token),
             {:ok, {_cyfr, ^execution_id}} <- Prima.Instance.Wire.decode(wire) do
          authority_of(token)
        else
          _other -> nil
        end

      _call ->
        nil
    end)
  end

  defp authority_of(token) do
    {:ok, assignment} = Prima.Assignment.read(token)
    {:ok, authority} = Authority.from_wire(assignment.authority)
    authority
  end
end
