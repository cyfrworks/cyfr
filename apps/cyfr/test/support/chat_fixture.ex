# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.ChatFixture do
  @moduledoc """
  What a test needs to drive a turn on the chat fixture
  (`test_wasm/chat_fixture/`), a reagent exporting `model:chat/chat@1.0.0`
  the runtime runs for real, which plays the script the turn's message
  carries and reports what it was given. Aqua's brains are a fixed list of
  names, so the fixture is laid as `r:local.openai` at a test version
  (`ref/0`, `version/0`), and is the only model reagent its athanor has.

  - The athanor: `lay_seed!/2` lays a seed whose only reagent is the
    fixture, in the mode the test names, and whose soul runs on it with a
    small tool policy of catalog operations; `athanor!/0` fills a fresh
    person's own athanor from the configured seed as their first sign-in
    fills it (`Compendium.Provisioning.provision/2`). In `:disclosed` mode
    the need declares no attach rule and the fixture reads its key:
    `bind_key!/2` enters a disclosed key and answers its `secret` line
    always, as a person does at its card. In `:attach` mode the need
    attaches the key as `x-api-key` and the fixture never reads it:
    `upstream!/1` starts the loopback upstream its egress names,
    `share_key!/4`, run before `athanor!/0`, has the platform
    administrator (`administrator!/0`) share with everyone a key to that
    upstream, and `allow_share!/2` answers the person's `credential` line
    always with that share.
  - The script: `message/2` is the line a person sends, the script in a
    fenced block of it; `text/1`, `call_start/3`, `call_delta/2`,
    `call_end/1`, `usage/1`, `stop/1` and `declined/2` are the seven
    stream events of `Prima.Model`'s grammar; `answer/3`, `text_block/1`,
    `call_block/3` and `decline/2` are a step's answer and decline in
    `model:chat`'s JSON form; `key/0`, `key/2`, `fill/2` and `repeat/2`
    are the fixture's own words, and `attached_request/3` a step's
    attached request to the upstream (see its README).
  - Watching: `observe!/2` starts a viewer that holds no handle on the
    engine — it keeps what the thread's topic carries and, for every
    execution the athanor's execution topic announces, what that
    execution's event stream carries in the order it arrives, caught up
    from the replay window so nothing emitted before it subscribed is
    missed. `seen/1` answers both.
  - Reading: `report/2` is what the fixture reported about a chat step
    (the request it received, CYFR's answer to each emit and, in attach
    mode, the attached request's answer), read from the step's last
    event, or from its answer's text for a step that asks for it there
    (`"report" => "answer"`); `emitted/1` leaves the report out of a
    stream's events; `upstream_request!/1` is the next request the upstream
    received; `leaks/2` names every place a credential shows: a column of
    any table, a file under the base path, or a term the caller passes.
  """

  @readme Path.expand("test_wasm/chat_fixture/README.md", __DIR__)
  # The name and model the fixture answers as, and its provider's name.
  @name "chat-fixture"
  # A brain Aqua offers, by name; the version is the suite's own.
  @entry "openai"
  @ref "r:local.#{@entry}"
  @version "0.1.0"
  @report "fixture.report"
  @key_field "FIXTURE_API_KEY"
  @fence "```"

  # Attach mode: the need's rule, the upstream the egress names and the
  # paths an offered entry's destination admits.
  @attach_rule %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}
  @upstream_host "127.0.0.1"
  @upstream_paths ["/v1/"]
  # Disclosed mode: the host the need names, which the fixture never calls.
  @disclosed_host "api.chat-fixture.test"
  # The upstream reads at most this much of a request, and answers 413 past it.
  @upstream_max_body 1_048_576

  @limits %{
    "timeout" => "1m",
    "max_memory_bytes" => 67_108_864,
    "max_request_size" => 1_048_576,
    "max_response_size" => 5_242_880,
    "rate_limit" => %{"requests" => 10_000, "window" => "1m"}
  }

  # Catalog operations the gate admits for the soul: reads that run beside
  # each other, and a write.
  @tools ~w(notes.keep notes.list notes.read notes.search system.status)

  @doc "The fixture's name-level reference: a brain Aqua offers."
  @spec ref() :: String.t()
  def ref, do: @ref

  @doc "The version the fixture is laid at."
  @spec version() :: String.t()
  def version, do: @version

  @doc "The model the fixture answers as."
  @spec model() :: String.t()
  def model, do: @name

  @doc "The fixture's README, which records its digests."
  @spec readme_path() :: Path.t()
  def readme_path, do: @readme

  # ---------------------------------------------------------------------------
  # The athanor
  # ---------------------------------------------------------------------------

  @doc """
  Lay a seed at `seed` whose one reagent is the fixture and whose soul runs on
  it, and answer `seed`. `opts[:mode]` is required: `:disclosed`, the need
  declaring no attach rule, so the fixture reads the key bound to it; or
  `:attach`, the need attaching the key as `x-api-key` to the loopback
  upstream (`upstream!/1`), whose address, scheme and method its egress
  names. `opts[:limits]` is merged over the limits the fixture's manifest
  asks for, which the consent minted for it grants. `opts[:seated]`
  (true) lays a crew member `fixture` on the fixture and seats the soul on
  it; false lays no crew member and a soul that names none, as CYFR's own
  seed ships.
  """
  @spec lay_seed!(Path.t(), keyword()) :: Path.t()
  def lay_seed!(seed, opts) do
    unit =
      Cyfr.Test.Guests.lay!(
        Path.join([seed, "entries", "local", "r", @entry, @version]),
        :chat_fixture
      )

    limits = Map.merge(@limits, Keyword.get(opts, :limits, %{}))

    {need, caps} =
      case Keyword.fetch!(opts, :mode) do
        :disclosed ->
          {%{"reason" => "to read a key as a model reagent does", "hosts" => [@disclosed_host]},
           %{"egress" => %{"domains" => [@disclosed_host]}, "limits" => limits}}

        :attach ->
          {%{
             "reason" => "to have CYFR attach a key to its requests",
             "attach" => @attach_rule,
             "hosts" => [@upstream_host]
           },
           %{
             "egress" => %{
               "domains" => [@upstream_host],
               "schemes" => ["http"],
               "methods" => ["POST"],
               "private_ips" => [@upstream_host]
             },
             "limits" => limits
           }}
      end

    manifest = %{
      "name" => @entry,
      "version" => @version,
      "publisher" => "local",
      "description" =>
        "The chat fixture: a model reagent that plays the script its request carries",
      "needs" => %{
        "api_key" =>
          Map.merge(
            %{"type" => "api_key:#{@name}", "required" => true, "fields" => [@key_field]},
            need
          )
      },
      "caps" => caps
    }

    File.write!(Path.join(unit, "cyfr-manifest.json"), Jason.encode!(manifest))
    File.mkdir_p!(Path.join(seed, "aqua"))

    tools = Enum.map_join(@tools, "\n", &"  - #{&1}")

    File.write!(Path.join([seed, "aqua", "aqua.md"]), """
    ---
    title: Aqua
    tools:
    #{tools}
    ---

    You answer the person.
    """)

    if Keyword.get(opts, :seated, true),
      do: Cyfr.Test.SeedBundle.seat!(seed, member: "fixture", brain_ref: @ref, model: @name)

    seed
  end

  @doc """
  A fresh person's own athanor, filled from the configured seed as their
  first sign-in fills it. Answers the person's context in it.
  """
  @spec athanor!() :: Sanctum.Context.t()
  def athanor! do
    {user, own} = person!("chat-fixture")
    {:ok, ctx} = Sanctum.Context.focus(%{Sanctum.TestContext.local() | user_id: user.id}, own)

    {:ok, %{provisioned_at: %DateTime{}}} =
      Compendium.Provisioning.provision(ctx.instance, own, ctx)

    ctx
  end

  # A person made as an open admission makes one, with their own athanor.
  defp person!(handle) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|#{handle}-#{n}",
        provider: "github",
        email: "#{handle}-#{n}@example.com",
        verified: true,
        name: "Fixture #{n}"
      })

    {user, Sanctum.Test.People.athanor!(user)}
  end

  @doc """
  Connect `key` to the fixture laid in `:disclosed` mode as a person does:
  a disclosed entry, which the fixture reads, and their "always" for its
  `secret` line, asked by the fixture with the person's Aqua as caller
  (`Sanctum.Questions.set/7`).
  """
  @spec bind_key!(Sanctum.Context.t(), String.t()) :: :ok
  def bind_key!(ctx, key) when is_binary(key) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "chat-fixture-#{System.unique_integer([:positive])}",
        kind: "api_key",
        provider_hint: @name,
        fields: %{@key_field => key},
        destination: %{"hosts" => [@disclosed_host], "scheme" => "https"},
        disclose: true
      })

    allow!(ctx, "secret api_key", %{vault_entry_id: entry.id})
  end

  @doc """
  The person's "always" for the fixture's attach-mode `credential` line
  to the loopback upstream, naming `share`, the administrator's
  (`share_key!/4`), with the person's Aqua as caller.
  """
  @spec allow_share!(Sanctum.Context.t(), map()) :: :ok
  def allow_share!(ctx, %{id: share_id}),
    do: allow!(ctx, "credential api_key #{@upstream_host}", %{share_id: share_id})

  # A standing "always" of the person for the fixture's `line`, its caller
  # the person's Aqua, which every turn's model call runs as.
  defp allow!(ctx, line, entry) do
    {:ok, _standing} =
      Sanctum.Questions.set(
        ctx,
        "local",
        @entry,
        line,
        Sanctum.Questions.line_digest(line),
        %Prima.Question.Standing{effect: :allow, caller: {:agent, Prima.AgentRef.soul_name()}},
        entry
      )

    :ok
  end

  # ---------------------------------------------------------------------------
  # Attach mode
  # ---------------------------------------------------------------------------

  defmodule Upstream do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    # Every request is told to the test that started the upstream, whole
    # within the bound, and answered with the body it was given.
    @impl true
    def call(conn, %{parent: parent, answer: answer, max_body: max_body}) do
      case read_body(conn, length: max_body) do
        {:ok, body, conn} ->
          send(parent, {
            Cyfr.Test.ChatFixture,
            :upstream,
            %{method: conn.method, path: conn.request_path, headers: conn.req_headers, body: body}
          })

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, answer)

        {:more, _partial, conn} ->
          send_resp(conn, 413, "")
      end
    end
  end

  @doc """
  Start the loopback upstream the fixture's attach-mode egress names, on a
  port of the system's choosing, under the test's supervisor, so it stops
  with the test. It tells the test each request it receives
  (`upstream_request!/1`), reading at most 1 MiB of a body, and answers
  every one 200 with `answer`. Answers the port.
  """
  @spec upstream!(String.t()) :: :inet.port_number()
  def upstream!(answer \\ ~s({"upstream":"answered"})) when is_binary(answer) do
    plug = {Upstream, %{parent: self(), answer: answer, max_body: @upstream_max_body}}

    server =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {Bandit, plug: plug, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
          id: make_ref()
        )
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  @doc """
  The next request the upstream received, as `%{method, path, headers,
  body}`, waiting at most `timeout` ms.
  """
  @spec upstream_request!(timeout()) :: map()
  def upstream_request!(timeout \\ 5_000) do
    receive do
      {__MODULE__, :upstream, request} -> request
    after
      timeout -> ExUnit.Assertions.flunk("the upstream received nothing")
    end
  end

  @doc """
  The platform administrator of this CYFR, signed in to their own
  athanor through Prism and holding the platform administrator's mark: who shares
  a key with everyone, caps the share and revokes it.
  """
  @spec administrator!() :: Sanctum.Context.t()
  def administrator! do
    {user, own} = person!("chat-admin")
    {:ok, _admin} = Sanctum.TestContext.ensure_platform(user.id)

    # The suite's signed-in person (`Sanctum.TestContext.local/0`), named
    # for the administrator in their own athanor.
    %{
      Sanctum.TestContext.local()
      | user_id: user.id,
        provider: "github",
        namespace: "chat-admin-#{System.unique_integer([:positive])}",
        athanor_id: own.id
    }
    |> Sanctum.TestContext.via(:prism)
  end

  @doc """
  The administrator `admin` makes an attach-only key of the fixture's
  provider in their own vault, holding `key` as its field, to the
  upstream at `port` (`http`, `POST` and the paths under `/v1/`), and
  shares it with everyone, each under the confirmation it asks. `caps`
  are the share's (`:person_daily`, `:total_daily`), absent for no
  limit. Run before `athanor!/0`; the person allows it with
  `allow_share!/2`. Answers the share as its owner reads it.
  """
  @spec share_key!(Sanctum.Context.t(), :inet.port_number(), String.t(), map()) :: map()
  def share_key!(admin, port, key, caps \\ %{}) when is_binary(key) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(admin, %{
        name: "chat-fixture-#{System.unique_integer([:positive])}",
        kind: "api_key",
        provider_hint: @name,
        fields: %{@key_field => key},
        destination: %{
          "hosts" => [@upstream_host],
          "scheme" => "http",
          "port" => port,
          "methods" => ["POST"],
          "paths" => @upstream_paths
        }
      })

    params = Map.merge(%{entry_id: entry.id, audience: "everyone"}, caps)
    {:ok, share} = Sanctum.TestContext.confirming(admin, &Sanctum.Shares.create(&1, params))
    share
  end

  # ---------------------------------------------------------------------------
  # The script
  # ---------------------------------------------------------------------------

  @doc "The line a person sends: `line`, then the script of `steps` in a fenced block."
  @spec message([map()], String.t()) :: String.t()
  def message(steps, line \\ "@aqua play the script") when is_list(steps) do
    "#{line}\n#{@fence}#{@name}\n#{Jason.encode!(%{"steps" => steps})}\n#{@fence}"
  end

  @doc "A `text.delta` event."
  def text(text), do: %{"type" => "text.delta", "text" => text}

  @doc "A `tool_call.start` event."
  def call_start(index, id, name),
    do: %{"type" => "tool_call.start", "index" => index, "id" => id, "name" => name}

  @doc "A `tool_call.delta` event: a fragment of the call's JSON arguments."
  def call_delta(index, fragment),
    do: %{"type" => "tool_call.delta", "index" => index, "arguments" => fragment}

  @doc "A `tool_call.end` event."
  def call_end(index), do: %{"type" => "tool_call.end", "index" => index}

  @doc "A `usage` event."
  def usage(usage), do: %{"type" => "usage", "usage" => usage}

  @doc "A `stop` event."
  def stop(reason), do: %{"type" => "stop", "stop_reason" => reason}

  @doc "A `declined` event: the `declined` record's JSON form, as `decline/2` writes it."
  def declined(kind, message), do: %{"type" => "declined", "declined" => decline(kind, message)}

  @doc "A `usage` event's token counts, in `Prima.Model`'s grammar."
  def tokens(input, output), do: %{"input_tokens" => input, "output_tokens" => output}

  @doc "A `text` block of an answer, in `model:chat`'s JSON form."
  def text_block(text), do: %{"text" => text}

  @doc """
  A `tool-call` block of an answer, in `model:chat`'s JSON form: its
  `arguments` are JSON text, encoded here when given as a map.
  """
  def call_block(id, name, arguments) do
    arguments = if is_binary(arguments), do: arguments, else: Jason.encode!(arguments)

    %{
      "tool-call" => %{
        "id" => id,
        "name" => name,
        "arguments" => arguments,
        "provider-data" => nil
      }
    }
  end

  @doc """
  A step's `answer`, `model:chat`'s `response` in its JSON form, as the
  fixture's model: `stop_reason` and `usage` are given in `Prima.Model`'s
  grammar (`"end_turn"`, `tokens/2`), as the stream's events spell them,
  and written in the interface's (`"end-turn"`, every count named).
  """
  def answer(content, stop_reason, usage),
    do: %{
      "model" => @name,
      "content" => content,
      "stop-reason" => String.replace(stop_reason, "_", "-"),
      "usage" => %{
        "input-tokens" => Map.get(usage, "input_tokens", 0),
        "output-tokens" => Map.get(usage, "output_tokens", 0),
        "cache-read-tokens" => Map.get(usage, "cache_read_tokens", 0),
        "cache-write-tokens" => Map.get(usage, "cache_write_tokens", 0)
      }
    }

  @doc """
  A step's `decline`, `model:chat`'s `declined` in its JSON form: `kind` is
  one of its decline kinds (`"rate-limited"`), and the provider gives no
  account of its own.
  """
  def decline(kind, message), do: %{"kind" => kind, "message" => message, "provider" => nil}

  @doc "The bound key, as a script names it without holding it."
  def key, do: "{{key}}"

  @doc "The bound key's bytes `from..to`; `to` nil is the key's end."
  def key(from, to \\ nil), do: "{{key:#{from}:#{to}}}"

  @doc "A string of `text` repeated to `bytes` bytes, made in the fixture."
  def fill(text, bytes), do: %{"$fill" => text, "bytes" => bytes}

  @doc "`event` emitted `times` times, reported as counts."
  def repeat(times, event), do: %{"$repeat" => times, "event" => event}

  @doc """
  A step's attached request: a `POST` of `body` to `path` on the upstream at
  `port`, which the fixture makes on its connection before it plays the
  step, reading no key.
  """
  def attached_request(port, path, body),
    do: %{
      "method" => "POST",
      "url" => "http://#{@upstream_host}:#{port}#{path}",
      "headers" => %{"content-type" => "application/json"},
      "body" => body
    }

  @doc """
  `text` cut at the byte offsets `at`, each of which must fall between two
  characters: what a reagent can hand `emit`, whose events are JSON text.
  """
  @spec fragments(String.t(), [non_neg_integer()]) :: [String.t()]
  def fragments(text, at) do
    bounds = Enum.sort(Enum.uniq([0 | at] ++ [byte_size(text)]))

    for [from, to] <- Enum.chunk_every(bounds, 2, 1, :discard) do
      fragment = binary_part(text, from, to - from)
      if not String.valid?(fragment), do: raise(ArgumentError, "#{from}..#{to} cuts a character")
      fragment
    end
  end

  # ---------------------------------------------------------------------------
  # Watching
  # ---------------------------------------------------------------------------

  defmodule Observer do
    @moduledoc false
    use GenServer

    def start_link({ctx, thread_id}), do: GenServer.start_link(__MODULE__, {ctx, thread_id})

    @impl true
    def init({ctx, thread_id}) do
      actor = Sanctum.Context.actor(ctx)
      :ok = Aqua.Runner.subscribe(ctx.instance, thread_id, ctx.athanor_id)
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.executions(actor))
      {:ok, %{ctx: ctx, thread: [], started: [], streams: %{}}}
    end

    @impl true
    def handle_call(:seen, _from, state) do
      streams =
        Map.new(state.streams, fn {id, {_numbers, events}} -> {id, Enum.reverse(events)} end)

      seen = %{
        thread: Enum.reverse(state.thread),
        started: Enum.reverse(state.started),
        streams: streams
      }

      {:reply, seen, state}
    end

    @impl true
    def handle_info(%Cyfr.Bus.ThreadEvent{kind: kind, data: data}, state),
      do: {:noreply, %{state | thread: [{kind, data} | state.thread]}}

    def handle_info(%Cyfr.Bus.Execution{kind: :started, execution_id: id} = started, state) do
      :ok = Opus.subscribe_events(id, state.ctx)
      replayed = Opus.events_since(state.ctx.instance, id, {0, 0}, state.ctx.athanor_id)

      state =
        Enum.reduce(replayed, %{state | started: [started | state.started]}, &keep(&2, id, &1))

      {:noreply, state}
    end

    def handle_info(%Cyfr.Bus.ExecutionEvent{execution_id: id} = event, state),
      do: {:noreply, keep(state, id, Cyfr.Bus.ExecutionEvent.event(event))}

    def handle_info(_other, state), do: {:noreply, state}

    # An event is kept once, by its number, in the order it arrived: what the
    # replay answered first, then what the topic carried.
    defp keep(state, id, event) do
      {numbers, events} = Map.get(state.streams, id, {MapSet.new(), []})

      if MapSet.member?(numbers, event.sequence) do
        state
      else
        kept = {MapSet.put(numbers, event.sequence), [event | events]}
        %{state | streams: Map.put(state.streams, id, kept)}
      end
    end
  end

  @doc "Start a viewer of `thread_id` and of every execution the athanor starts."
  @spec observe!(Sanctum.Context.t(), String.t()) :: pid()
  def observe!(ctx, thread_id) do
    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec({Observer, {ctx, thread_id}}, id: make_ref())
    )
  end

  @doc """
  What the viewer has seen: `thread`, the thread topic's events in order as
  `{kind, data}`; `started`, each execution announced (`Cyfr.Bus.Execution`);
  `streams`, each execution's events by id, in the order they arrived.
  """
  @spec seen(pid()) :: %{
          thread: [{atom(), term()}],
          started: [Cyfr.Bus.Execution.t()],
          streams: %{String.t() => [map()]}
        }
  def seen(observer), do: GenServer.call(observer, :seen, 30_000)

  @doc """
  The guest's events of one stream: the `data` of each `emit`, in order,
  the fixture's own report left out.
  """
  @spec emitted([map()]) :: [map()]
  def emitted(stream),
    do: for(%{type: "emit", data: data} <- stream, data["type"] != @report, do: data)

  # ---------------------------------------------------------------------------
  # Reading
  # ---------------------------------------------------------------------------

  @doc """
  What the fixture reported about the chat step run as `execution_id`: the
  step it played, the request it received in its JSON form, CYFR's answer
  to each emit and, in attach mode, the attached request's answer. It is
  read from the run's last `fixture.report` event, or, for a step that
  asked for it as its answer (`"report" => "answer"`), from the answer's
  text in the execution's retained result. The event's own `type` is left
  out, so both read the same.
  """
  @spec report(Sanctum.Context.t(), String.t()) :: map()
  def report(ctx, execution_id) do
    reported =
      for %{type: "emit", data: %{"type" => @report} = data} <-
            Opus.events_since(ctx.instance, execution_id, {0, 0}, ctx.athanor_id),
          do: Map.delete(data, "type")

    case List.last(reported) do
      nil ->
        {:ok, _row, bytes} =
          Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), execution_id, "result")

        %{"ok" => %{"content" => [%{"text" => report}]}} = Jason.decode!(bytes)
        Jason.decode!(report)

      report ->
        report
    end
  end

  @doc """
  Every place `secret` shows in any form the host masks (itself, its
  base64 and its hex): `{:table, name, column}` for a column of any table
  of the database, `{:file, path}` for a file under the base path, and
  `{:term, label}` for each labelled term of `terms`.
  """
  @spec leaks(String.t(), keyword()) :: [term()]
  def leaks(secret, terms \\ []) when is_binary(secret) do
    forms = [
      secret,
      Base.encode64(secret),
      Base.url_encode64(secret),
      Base.encode16(secret, case: :lower),
      Base.encode16(secret, case: :upper)
    ]

    shows? = fn value -> :binary.match(flat(value), forms) != :nomatch end

    in_tables =
      for table <- tables(),
          %{columns: columns, rows: rows} = Arca.Repo.query!(~s(SELECT * FROM "#{table}")),
          row <- rows,
          {column, value} <- Enum.zip(columns, row),
          shows?.(value),
          uniq: true,
          do: {:table, table, column}

    in_files =
      for path <- files(Arca.Test.SuiteBoot.storage_root()),
          shows?.(File.read!(path)),
          do: {:file, path}

    in_terms = for {label, term} <- terms, shows?.(term), do: {:term, label}

    in_tables ++ in_files ++ in_terms
  end

  defp flat(value) when is_binary(value), do: value
  defp flat(value), do: inspect(value, limit: :infinity, printable_limit: :infinity)

  @doc """
  Every binary `term` holds, raw and joined, as the process keeps them,
  for `leaks/2`: `inspect/1` escapes a control or direction character, so
  a scan of the term itself never finds a raw value holding one.
  """
  @spec held(term()) :: String.t()
  def held(term), do: term |> binaries() |> Enum.join("\n")

  defp binaries(term) when is_binary(term), do: [term]
  defp binaries(%_{} = struct), do: struct |> Map.from_struct() |> binaries()
  defp binaries(term) when is_map(term), do: Enum.flat_map(term, &binaries/1)
  defp binaries([head | tail]), do: binaries(head) ++ binaries(tail)
  defp binaries(term) when is_tuple(term), do: term |> Tuple.to_list() |> binaries()
  defp binaries(_other), do: []

  defp tables do
    %{rows: rows} =
      Arca.Repo.query!(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
      )

    Enum.map(rows, fn [name] -> name end)
  end

  defp files(root) do
    case File.ls(root) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          path = Path.join(root, name)
          if File.dir?(path), do: files(path), else: [path]
        end)

      {:error, _} ->
        []
    end
  end
end
