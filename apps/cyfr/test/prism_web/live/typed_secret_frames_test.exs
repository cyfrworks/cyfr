# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.TypedSecretFramesTest do
  @moduledoc """
  A secret typed into each of the console's forms, sent as a browser sends
  it: a frame on the console's own socket, decoded by the serializer its
  endpoint names and taken by the page a person opened. (The LiveView test
  client has no serializer, so no test of a page through it shows this.)

  Each form is changed, submitted, and submitted to a page made to crash
  before its handler and inside it. The value is looked for in what would
  hold it: the metadata of every LiveView event, each exported span, and
  every log line at debug level, a crashed page's report among them.
  Beside it each frame carries `@planted` in a field that is no secret,
  which the same searches must find, so a search that reads nothing
  fails.

  A program's form in a thread is one of them, whose every value is held
  so, a secret or not: its controls are read from the form as the thread
  draws it, so one a person types into that is no typed secret is found.

  What a person does on the screen of Aqua's browser is sent and looked
  for the same way, and what the screen shows beside it.

  The secret a page joins by (`assets/js/page_secret.js`) is sent and
  looked for the same way: by it alone a page whose connection dropped is
  handed back the change it asked for.
  """

  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.AquaPage, only: [tree!: 0]
  import ExUnit.CaptureLog
  import Prima.Test.Wait

  alias CyfrWeb.TypedSecrets
  alias Phoenix.LiveView.Socket
  alias PrismWeb.SystemLayer

  @planted "planted-canary"
  @mismatch :no_such_event

  # What is sent beside the secret in each form, and the page it is on. A
  # header and a setting are named as the owner's own record of the call
  # redacts them (`Prima.Sanitizer`), so a value found is the page's doing.
  # `owner` is the call it hands the secret to on the page's own process.
  # The last four make theirs off it, where `CyfrWeb.TypedSecretsTest` shows
  # what a crash says.
  @forms [
    %{
      field: "value",
      page: "/vault",
      event: "create",
      owner: "vault.create",
      change: "edited",
      with: %{
        "form" => "create",
        "kind" => "api_key",
        "name" => @planted,
        "destination_hosts" => "api.example.com"
      }
    },
    %{
      field: "fields",
      page: "/vault",
      event: "create",
      owner: "vault.create",
      change: "edited",
      as: "KEY=",
      with: %{
        "form" => "create",
        "kind" => "api_key",
        "name" => @planted,
        "destination_hosts" => "api.example.com"
      }
    },
    %{
      field: "value",
      page: "/vault",
      event: "rotate",
      owner: "vault.rotate",
      change: "edited",
      entry: %{"KEY" => "before"},
      with: %{"payload_rev" => "0", "note" => @planted}
    },
    %{
      field: "fields",
      page: "/vault",
      event: "rotate",
      owner: "vault.rotate",
      change: "edited",
      as: "ONE=1\nTWO=",
      entry: %{"ONE" => "1", "TWO" => "2"},
      with: %{"payload_rev" => "0", "note" => @planted}
    },
    %{
      field: "client_secret",
      page: "/vault",
      event: "set_client",
      owner: "oauth.set_client",
      change: "edited",
      with: %{"form" => "clients", "provider" => "google", "client_id" => @planted}
    },
    %{
      field: "secret",
      page: "/vault",
      event: "enter_credential",
      owner: "vault.create",
      component: SystemLayer,
      with: %{
        "prompt_id" => "c1",
        "destination_hosts" => "api.example.com",
        "note" => @planted
      }
    },
    %{
      field: "key",
      page: "/aqua",
      event: "paste_key",
      owner: "vault.create",
      shipped: "openai",
      with: %{"provider" => "openai", "note" => @planted}
    },
    %{
      field: "headers",
      page: "/mcp-servers",
      event: "save_connection",
      change: "fill_edit",
      as: "Authorization: vault:hub\nX-Token: ",
      connection: "hub",
      with: %{"url" => "https://127.0.0.1:9/mcp", "note" => @planted}
    },
    %{
      field: "env",
      page: "/programs",
      event: "add_program",
      change: "fill_program",
      as: "NODE_ENV=production\nGITHUB_TOKEN=",
      with: %{"name" => "gh", "command" => @planted, "talk" => "mcp", "home" => "kept"}
    },
    %{
      field: "terminal_args",
      page: "/programs",
      event: "open",
      with: %{"name" => "claude", "note" => @planted}
    },
    %{
      field: "whole form",
      page: :thread,
      event: "answer_question",
      owner: "thread.reply",
      provider: Aqua.Providers.Thread,
      asks: [
        %{"name" => "who", "title" => "Who?", "type" => "string"},
        %{"name" => "pin", "title" => "PIN", "type" => "string", "secret" => true},
        %{"name" => "many", "title" => "How many?", "type" => "number", "maximum" => 5},
        %{"name" => "mail", "title" => "Email", "type" => "string", "format" => "email"},
        %{"name" => "at", "title" => "Where?", "type" => "string", "format" => "uri"},
        %{"name" => "on", "title" => "When?", "type" => "string", "format" => "date"},
        %{
          "name" => "colour",
          "title" => "Colour?",
          "type" => "enum",
          "options" => [%{"value" => "red", "label" => "Red"}],
          "other" => true
        }
      ],
      with: %{"note" => @planted}
    }
  ]

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: seated_athanor().id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    traced!()
    Prima.Test.Env.configure_logger(level: :debug)
    %{conn: conn, ctx: ctx}
  end

  # ————— the three places —————

  # Every LiveView event's metadata and every span goes to the test: a
  # term as its external form, which holds whatever a handler could read
  # of it, a closure's values among them.
  defp traced! do
    test = self()
    id = "typed-secret-frames-#{System.unique_integer([:positive])}"

    events =
      for of <- [:live_view, :live_component],
          stage <- [:start, :stop, :exception],
          do: [:phoenix, of, :handle_event, stage]

    :telemetry.attach_many(
      id,
      events,
      fn [_, _, _, stage], _measures, meta, _ ->
        send(test, {:metadata, stage, :erlang.term_to_binary(meta)})
      end,
      nil
    )

    # Started afresh under this exporter, and again after the test under
    # what stood before, which is restored first.
    restart = fn ->
      _ = Application.stop(:opentelemetry)
      {:ok, _} = Application.ensure_all_started(:opentelemetry)
    end

    on_exit(fn ->
      :telemetry.detach(id)
      :telemetry.detach({OpentelemetryPhoenix, :live_view})
      restart.()
    end)

    Prima.Test.Env.put_app_env(:opentelemetry, :processors, [
      {:otel_simple_processor, %{exporter: {:otel_exporter_pid, test}}}
    ])

    restart.()
    OpentelemetryPhoenix.attach_liveview_handlers()
  end

  defp metadata(stage) do
    receive do
      {:metadata, ^stage, meta} -> [meta | metadata(stage)]
    after
      0 -> []
    end
  end

  # Each span is exported as it ends, in the page's process, and arrives
  # after the answer it was ended before.
  defp spans do
    receive do
      {:span, span} -> [:erlang.term_to_binary(span) | spans()]
    after
      200 -> []
    end
  end

  # How many values are held for the test's socket: one once a submit
  # reached its page, none once the page opened it.
  defp held, do: :ets.select_count(TypedSecrets, [{{{self(), :_, :_}, :_, :_}, [], [true]}])

  defp holds?(texts, value), do: Enum.any?(texts, &(:binary.match(&1, value) != :nomatch))

  # ————— a browser's socket —————

  # The page at `path` as a browser has it: its address answered over
  # HTTP, then joined on the console's socket, whose process is the
  # test's, under the options the endpoint mounts it with. A thread's pane
  # has no address: it is drawn on its own, as the panel draws it.
  defp browse!(conn, {:pane, thread}), do: browse!(conn, {:view, PrismWeb.ThreadPaneLive, thread})

  # A view its page draws in itself, drawn on its own for `thread`.
  defp browse!(conn, {:view, view, thread}) do
    conn = get(conn, athanor_path("/vault"))

    session =
      view_session(%{"athanor_id" => seated_athanor().id, "thread_id" => thread.id})

    pane =
      conn
      |> PrismWeb.Layouts.desktop_conn()
      |> Phoenix.Component.live_render(view, session: session)
      |> Phoenix.HTML.safe_to_string()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-phx-session]")

    {browser, join} = connect!(conn, pane, %{})
    joined!(browser, join)
  end

  defp browse!(conn, path) do
    {browser, join} = opened!(conn, path)
    joined!(browser, join)
  end

  # The page at `path` as it was answered, its socket open, and the join
  # that is to be sent for it.
  defp opened!(conn, path) do
    conn = get(conn, athanor_path(path))

    main =
      conn |> html_response(200) |> LazyHTML.from_document() |> LazyHTML.query("[data-phx-main]")

    address = Sanctum.private_address(Arca.Test.SuiteBoot.instance())
    connect!(conn, main, %{"url" => address <> athanor_path(path)})
  end

  defp connect!(conn, main, at) do
    [id] = LazyHTML.attribute(main, "id")
    [session] = LazyHTML.attribute(main, "data-phx-session")
    [static] = LazyHTML.attribute(main, "data-phx-static")

    {"/live", module, opts} = List.keyfind(CyfrWeb.Endpoint.__sockets__(), "/live", 0)
    address = Sanctum.private_address(Arca.Test.SuiteBoot.instance())

    {:ok, state} =
      module.connect(%{
        endpoint: CyfrWeb.Endpoint,
        transport: :websocket,
        options: opts[:websocket],
        params: %{"vsn" => "2.0.0"},
        connect_info: %{
          peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
          x_headers: [{"x-cyfr-ingress", "loopback"}],
          uri: URI.parse(address <> "/live/websocket"),
          user_agent: "a browser",
          session: Plug.Conn.get_session(conn)
        }
      })

    {:ok, state} = module.init(state)
    browser = %{module: module, topic: "lv:" <> id, state: state, page: nil}
    join = %{"params" => %{"_mounts" => 0}, "session" => session, "static" => static}
    {browser, Map.merge(at, join)}
  end

  defp joined!(browser, join) do
    browser = frame!(browser, "phx_join", join)
    {%{channels: channels}, _socket} = browser.state
    {page, _monitor, _status} = Map.fetch!(channels, browser.topic)
    on_exit(fn -> Process.exit(page, :kill) end)
    # The page's first reads have been served.
    _ = :sys.get_state(page)
    %{browser | page: page}
  end

  defp frame!(browser, event, payload) do
    frame = Jason.encode!(["1", "2", browser.topic, event, payload])

    state =
      case browser.module.handle_in({frame, opcode: :text}, browser.state) do
        {:ok, state} -> state
        {:reply, _status, _reply, state} -> state
      end

    %{browser | state: state}
  end

  # A form's event as LiveView's client sends it.
  defp form!(browser, form, event, pairs, meta) do
    payload = %{
      "type" => "form",
      "event" => event,
      "value" => URI.encode_query(pairs),
      "meta" => meta
    }

    cid = form[:component] && cid(browser.page, form.component)
    frame!(browser, "event", if(cid, do: Map.put(payload, "cid", cid), else: payload))
  end

  defp click!(browser, event, value) do
    browser = frame!(browser, "event", %{"type" => "click", "event" => event, "value" => value})
    _ = :sys.get_state(browser.page)
    browser
  end

  defp cid(page, component) do
    {_cids, %{^component => ids}, _next} = :sys.get_state(page).components
    [cid] = Map.values(ids)
    cid
  end

  # A program's form as the thread draws it, waiting on its person.
  defp question(fields) do
    payload = %{"kind" => "form", "program" => "Claude Code", "form" => %{"fields" => fields}}

    render_component(&PrismWeb.ThreadPaneLive.program_question/1,
      id: "q",
      msg: %{id: "msg_q", status: "pending", payload: Jason.encode!(payload)},
      answerable: true
    )
    |> LazyHTML.from_fragment()
  end

  # Its controls a person types into, by name, in the order drawn; and what
  # it sends beside them untouched.
  defp boxes(drawn) do
    drawn
    |> LazyHTML.query("input, textarea")
    |> Enum.reject(&(hd(LazyHTML.attribute(&1, "type")) in ~w(hidden radio checkbox)))
    |> Enum.map(&hd(LazyHTML.attribute(&1, "name")))
  end

  defp beside(drawn) do
    for control <- LazyHTML.query(drawn, ~s(input[type="hidden"])), into: %{} do
      {hd(LazyHTML.attribute(control, "name")), hd(LazyHTML.attribute(control, "value"))}
    end
  end

  # The form on the page, as a person has it before they type.
  defp at_form!(conn, ctx, %{asks: fields} = form) do
    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    {browse!(conn, {:pane, thread}), Map.merge(beside(question(fields)), form.with)}
  end

  defp at_form!(conn, ctx, form) do
    entry = form[:entry] && entry!(ctx, form.entry)
    if form[:shipped], do: shipped!(ctx, form.shipped)
    if form[:connection], do: connection!(ctx, form.connection)
    browser = browse!(conn, form.page)
    drawn!(browser, form)
    {browser, if(entry, do: Map.put(form.with, "entry_id", entry), else: form.with)}
  end

  # A key's brain as CYFR ships it, whose definition names where a paste goes.
  defp shipped!(ctx, name) do
    tree!()
    Cyfr.Test.SeedBundle.lay!([name])
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    assert {:ok, _key} = Aqua.shipped_key(ctx, name)
  end

  # A connection whose headers the Edit opens on: a reference and a literal.
  defp connection!(ctx, name) do
    {:ok, _row} =
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        url: "https://127.0.0.1:9/mcp",
        headers: %{"Authorization" => "vault:hub", "X-Hub" => "stored-literal-0123"},
        enabled: false
      })
  end

  defp entry!(ctx, fields) do
    {:ok, %{id: id}} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "rotated-#{System.unique_integer([:positive])}",
        kind: if(map_size(fields) == 1, do: "api_key", else: "bundle"),
        fields: fields,
        destination: %{"hosts" => ["api.example.com"], "scheme" => "https"},
        disclose: false
      })

    id
  end

  defp drawn!(browser, %{event: "create"}), do: click!(browser, "show_add", %{"mode" => "fields"})

  defp drawn!(browser, %{event: "add_program"}),
    do: click!(browser, "toggle_add", %{"form" => "program"})

  defp drawn!(browser, %{event: "save_connection", connection: name}) do
    browser = click!(browser, "toggle_expand", %{"name" => name})
    settled!(browser.page)
    click!(browser, "edit", %{"name" => name})
  end

  defp drawn!(browser, %{event: "set_client"}),
    do: click!(browser, "show_add", %{"mode" => "client"})

  defp drawn!(browser, %{component: SystemLayer}) do
    prompt = %{
      id: "c1",
      kind: :credential_entry,
      action: :credential_entry,
      subject: %{name: "frames-#{System.unique_integer([:positive])}"}
    }

    Phoenix.LiveView.send_update(browser.page, SystemLayer,
      id: SystemLayer.layer_id(),
      prompt: prompt
    )

    _ = :sys.get_state(browser.page)
    browser
  end

  defp drawn!(browser, _form), do: browser

  # The page given a handler none of whose clauses takes the event, as a
  # form's own would not: it crashes with the event's parameters among the
  # arguments of the call that failed, before the form's handler.
  defp mismatched!(browser, form) do
    socket!(browser, form, fn socket ->
      Phoenix.LiveView.attach_hook(socket, @mismatch, :handle_event, &__MODULE__.takes_none/3)
    end)
  end

  # The socket the form's event is handled with, the page's or its
  # component's, changed by `fun`.
  defp socket!(browser, %{component: component}, fun) do
    :sys.replace_state(browser.page, fn state ->
      {cids, ids, next} = state.components
      cid = ids[component] |> Map.values() |> hd()
      {module, id, assigns, private, prints} = cids[cid]
      socket = fun.(%Socket{assigns: Map.put(assigns, :__changed__, %{}), private: private})
      assigns = Map.delete(socket.assigns, :__changed__)
      cids = %{cids | cid => {module, id, assigns, socket.private, prints}}
      %{state | components: {cids, ids, next}}
    end)
  end

  defp socket!(browser, _form, fun),
    do: :sys.replace_state(browser.page, &%{&1 | socket: fun.(&1.socket)})

  @doc false
  def takes_none(@mismatch, _params, socket), do: {:cont, socket}

  @doc false
  def takes_no_bytes({Opus.Browser, _watch, message}, socket)
      when not is_tuple(message) or elem(message, 0) != :bytes,
      do: {:cont, socket}

  def takes_no_bytes(message, socket) when not is_tuple(message), do: {:cont, socket}

  defp ended!(page) do
    ref = Process.monitor(page)
    assert_receive {:DOWN, ^ref, :process, ^page, _reason}, 5_000
  end

  # The page has served the event and what it started: a call made off its
  # process answered.
  defp settled!(page) do
    wait_until(
      fn ->
        state = :sys.get_state(page)

        state.socket.assigns[:working] == nil and
          not (inspect(state.components, limit: :infinity) =~ "finishing: true")
      end,
      10_000,
      "the page's call answered"
    )
  end

  defp secret, do: "sk-typed-#{System.unique_integer([:positive])}-canary"

  # A program's form, the secret typed in every box of it.
  defp typed(%{asks: fields}, secret),
    do: Map.new(boxes(question(fields)), &{&1, secret})

  defp typed(form, secret),
    do: %{TypedSecrets.name(form.field) => (form[:as] || "") <> secret}

  # ————— the forms —————

  for form <- @forms do
    @form form
    @named "#{form.event}, its #{form.field}"

    if form[:change] do
      test "#{@named}: a change reaches the page with nothing of it", %{conn: conn, ctx: ctx} do
        form = @form
        {browser, beside} = at_form!(conn, ctx, form)
        secret = secret()

        log =
          capture_log([level: :debug], fn ->
            target = %{"_target" => ["typed_secret", form.field]}
            form!(browser, form, form.change, Map.merge(beside, typed(form, secret)), target)
            _ = :sys.get_state(browser.page)
          end)

        seen = metadata(:start) ++ metadata(:stop)
        assert holds?(seen, @planted)
        refute holds?(seen, secret)
        assert log =~ @planted
        refute log =~ secret
        refute holds?(spans(), secret)
        refute holds?([:erlang.term_to_binary(:sys.get_state(browser.page))], secret)
      end
    end

    test "#{@named}: a submit reaches the page with nothing of it, and the page keeps none",
         %{conn: conn, ctx: ctx} do
      form = @form
      {browser, beside} = at_form!(conn, ctx, form)
      secret = secret()

      log =
        capture_log([level: :debug], fn ->
          form!(browser, form, form.event, Map.merge(beside, typed(form, secret)), %{})
          settled!(browser.page)
        end)

      seen = metadata(:start) ++ metadata(:stop)
      assert holds?(seen, @planted)
      refute holds?(seen, secret)
      assert log =~ @planted
      refute log =~ secret
      spans = spans()
      assert holds?(spans, "handle_event##{form.event}")
      refute holds?(spans, secret)
      refute holds?([:erlang.term_to_binary(:sys.get_state(browser.page))], secret)
      # The page opened it.
      assert held() == 0
    end

    test "#{@named}: a page that crashes before its handler reports nothing of it",
         %{conn: conn, ctx: ctx} do
      form = @form
      {browser, beside} = at_form!(conn, ctx, form)
      mismatched!(browser, form)
      secret = secret()

      log =
        capture_log([level: :debug], fn ->
          form!(browser, form, form.event, Map.merge(beside, typed(form, secret)), %{})
          ended!(browser.page)
        end)

      seen = metadata(:exception)
      assert holds?(seen, @planted)
      refute holds?(seen, secret)

      # The trace's exception carries the arguments of the call that failed.
      spans = spans()
      assert holds?(spans, "FunctionClauseError")
      assert holds?(spans, @planted)
      refute holds?(spans, secret)

      # Nothing opened it, so what the reports hold is a live token, good on
      # this socket alone and for no longer than the page would have had.
      assert held() == map_size(typed(form, secret))

      assert log =~ "FunctionClauseError"
      assert log =~ "Last message"
      assert log =~ @planted
      refute log =~ secret
    end

    if form[:owner] do
      test "#{@named}: a page whose owner's call fails with it in hand reports nothing of it",
           %{conn: conn, ctx: ctx} do
        %{owner: operation} = form = @form
        {browser, beside} = at_form!(conn, ctx, form)
        secret = secret()

        log =
          capture_log([level: :debug], fn ->
            provider = form[:provider] || Sanctum.Provider

            Cyfr.Test.LeastAnswers.serve(provider, %{operation => &failing/1}, fn ->
              form!(browser, form, form.event, Map.merge(beside, typed(form, secret)), %{})
              ended!(browser.page)
            end)
          end)

        # The search for the value comes first: it is what fails when a
        # crash says more than its kind and place.
        seen = metadata(:exception)
        spans = spans()
        refute holds?(seen, secret)
        refute holds?(spans, secret)
        refute log =~ secret

        assert holds?(seen, @planted)
        assert holds?(spans, "throw while a typed secret was open")
        assert log =~ "throw while a typed secret was open"
        assert log =~ "Last message"
        assert log =~ @planted
      end
    end
  end

  # An owner's call that fails as one whose clause does not match does: its
  # arguments, the secret among them, are in the reason and in the frame of
  # the call that failed. It is thrown, since the gate answers what its
  # handler raises, and a throw reaches the page.
  defp failing(args) do
    :erlang.raise(:throw, {:no_clause, args}, [{__MODULE__, :failing, [args], []}])
  end

  # ————— what it is for —————

  test "a key typed into a frame is the key stored, and the page that saved it holds none of it",
       %{conn: conn, ctx: ctx} do
    [form | _] = @forms
    {browser, beside} = at_form!(conn, ctx, form)
    secret = secret()
    submit = fn -> form!(browser, form, "create", Map.merge(beside, typed(form, secret)), %{}) end

    submit.()
    _ = :sys.get_state(browser.page)

    assert {:ok, [%{ref: ref, operation: "vault.create"}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

    Sanctum.TestContext.prove!(ctx, ref)
    submit.()
    _ = :sys.get_state(browser.page)

    {:ok, entries} = Sanctum.Vault.list(ctx)
    assert %{id: id} = Enum.find(entries, &(&1.name == @planted))
    {:ok, row} = Arca.VaultStorage.get(Sanctum.Context.actor(ctx), id)
    aad = Sanctum.CipherAAD.vault_entry(ctx.athanor_id, id, row.provider_hint)
    {:ok, plaintext} = Sanctum.Cipher.decrypt(ctx.instance, row.sealed_payload, aad)
    assert {:ok, %{"fields" => %{"API_KEY" => ^secret}}} = Sanctum.Vault.Payload.decode(plaintext)

    held = [
      :erlang.term_to_binary(:sys.get_state(browser.page)),
      :erlang.term_to_binary(Process.info(browser.page, [:messages, :dictionary]))
    ]

    assert holds?(held, @planted)
    refute holds?(held, secret)
  end

  describe "the secret a page joins by" do
    defp joining({browser, join}, secret) do
      params = %{"page_secret" => secret, "note" => @planted}
      {browser, Map.update!(join, "params", &Map.merge(&1, params))}
    end

    # What the page asked for waits, its connection is lost, and what the
    # page is known by, read where the server keeps it, joins as it.
    test "reaches no page, report or log, and what the server keeps in its place opens nothing",
         %{conn: conn, ctx: ctx} do
      secret = secret()
      {browser, join} = conn |> opened!("/api-keys") |> joining(secret)
      actor = Sanctum.Context.actor(ctx)
      name = "asked-#{System.unique_integer([:positive])}"

      log =
        capture_log([level: :debug], fn ->
          asking = joined!(browser, join)
          create = %{"type" => "form", "event" => "create", "value" => "name=#{name}"}
          asking = frame!(asking, "event", create)
          _ = :sys.get_state(asking.page)
          {:dictionary, kept} = Process.info(asking.page, :dictionary)
          refute holds?([:erlang.term_to_binary({kept, :sys.get_state(asking.page)})], secret)
          refute holds?([:erlang.term_to_binary(:sys.get_state(SystemLayer.Askers))], secret)
          GenServer.stop(asking.page, {:shutdown, :closed})
        end)

      refute log =~ secret
      refute holds?(metadata(:start) ++ metadata(:stop), secret)
      refute holds?(spans(), secret)

      assert {:ok, [%{ref: ref}]} = Arca.PendingConfirmations.list_open(actor, ctx.user_id)
      Sanctum.TestContext.prove!(ctx, ref)
      made? = fn -> Enum.any?(elem(Sanctum.ApiKey.list(ctx), 1), &(&1.name == name)) end

      kept = Base.encode64(:crypto.hash(:sha256, secret))
      assert holds?([:erlang.term_to_binary(:sys.get_state(SystemLayer.Askers))], kept)
      {browser, join} = conn |> opened!("/api-keys") |> joining(kept)
      joined!(browser, join)
      refute made?.()

      {browser, join} = conn |> opened!("/api-keys") |> joining(secret)
      joined!(browser, join)
      wait_until(made?, 2_000, "the key made by the page that joined with it")
    end

    test "is in no report of a join that crashed", %{conn: conn} do
      secret = secret()
      {browser, join} = conn |> opened!("/api-keys") |> joining(secret)
      :ok = Supervisor.terminate_child(Cyfr.WebSupervisor, SystemLayer.Askers)
      on_exit(fn -> Supervisor.restart_child(Cyfr.WebSupervisor, SystemLayer.Askers) end)

      log = capture_log([level: :debug], fn -> frame!(browser, "phx_join", join) end)

      assert log =~ "Last message"
      assert log =~ @planted
      refute log =~ secret
      refute holds?(spans(), secret)
    end
  end

  describe "the screen of Aqua's browser" do
    alias Cyfr.Test.ScriptedDriver, as: Driver
    alias Cyfr.Test.WatchedBrowser

    # The page of a workspace thread's browser as a person has it once they
    # asked to see it, with the driver it shows and its screen's number.
    setup %{conn: conn, ctx: ctx} do
      ctx = %{ctx | origin: :interactive}
      driver = WatchedBrowser.start!(ctx)
      {:ok, daily} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
      workspace = WatchedBrowser.open!(ctx, daily, "Look it up")
      WatchedBrowser.browse!(ctx, workspace)
      browser = browse!(conn, {:view, PrismWeb.ShellLive.BrowserLive, workspace})
      browser = hook!(browser, "browser_watch", %{})
      browser = hook!(browser, "browser_view", %{"width" => 620, "height" => 522})
      assert_receive {:driver, :req, _s, %{"op" => "screen", "id" => id}}, 5_000

      wait_until(
        fn -> :sys.get_state(browser.page).socket.assigns.screen == id end,
        2_000,
        "the page to be on the screen"
      )

      %{browser: browser, driver: driver, screen: id}
    end

    # A hook's event as LiveView's client sends it.
    defp hook!(browser, event, value),
      do: frame!(browser, "event", %{"type" => "hook", "event" => event, "value" => value})

    # What the page's script says: `typed`, as bytes for the screen.
    defp say!(browser, typed) do
      %{watch: {_holder, ref}, screen: screen} = :sys.get_state(browser.page).socket.assigns

      hook!(browser, "browser_say", %{
        "screen" => "#{:erlang.ref_to_list(ref)}#{screen}",
        "taken" => 0,
        "note" => @planted,
        "typed_secret" => %{"screen" => Base.encode64(typed)}
      })
    end

    # The bytes the page pushed to its browser.
    defp shown_on_the_socket(bytes) do
      encoded = Base.encode64(bytes)

      receive do
        {:socket_push, :text, frame} ->
          IO.iodata_to_binary(frame) =~ encoded or shown_on_the_socket(bytes)
      after
        5_000 -> false
      end
    end

    # Whether any of `texts` holds `value`, as it stands or as it travels.
    defp either?(texts, value), do: holds?(texts, value) or holds?(texts, Base.encode64(value))

    test "reaches Chrome and the person, and is in no log, assign, event, trace or message kept of either",
         %{browser: browser, driver: driver, screen: id} do
      {typed, shown} = {secret(), secret()}

      log =
        capture_log([level: :debug], fn ->
          say!(browser, typed)
          assert_receive {:driver, :screen, _s, ^id, 0, ^typed}, 5_000
          :ok = Driver.screen(driver, id, 0, shown)
          assert shown_on_the_socket(shown)
          _ = :sys.get_state(browser.page)
        end)

      seen = metadata(:start) ++ metadata(:stop)
      spans = spans()

      kept = [
        :erlang.term_to_binary(:sys.get_state(browser.page)),
        :erlang.term_to_binary(Process.info(browser.page, [:messages, :dictionary]))
      ]

      assert holds?(seen, @planted)
      assert log =~ @planted
      assert holds?(spans, "handle_event#browser_say")

      for secret <- [typed, shown], texts <- [seen, spans, kept, [log]] do
        refute either?(texts, secret)
      end

      assert held() == 0
    end

    test "is in no report of a page that crashes on what the person did",
         %{browser: browser} do
      mismatched!(browser, %{})
      typed = secret()

      log =
        capture_log([level: :debug], fn ->
          say!(browser, typed)
          ended!(browser.page)
        end)

      assert log =~ "Last message"
      assert log =~ @planted
      refute either?([log], typed)
      refute either?(metadata(:exception), typed)
      spans = spans()
      assert holds?(spans, @planted)
      refute either?(spans, typed)
    end

    test "is in no report of a page that crashes on what the screen shows",
         %{browser: browser, driver: driver, screen: id} do
      socket!(browser, %{}, fn socket ->
        Phoenix.LiveView.attach_hook(
          socket,
          @mismatch,
          :handle_info,
          &__MODULE__.takes_no_bytes/2
        )
      end)

      shown = secret()

      log =
        capture_log([level: :debug], fn ->
          :ok = Driver.screen(driver, id, 0, shown)
          ended!(browser.page)
        end)

      assert log =~ "FunctionClauseError"
      assert log =~ "Last message"
      assert log =~ "Opus.Programs.Output"
      refute either?([log], shown)
      refute either?(spans(), shown)
    end
  end

  describe "a program's form, filled and sent" do
    # Sent as the thread draws it: `typed` in its boxes, in the order they
    # stand, and `picked` on its options. What `answer` says is the
    # operation's own answer; answered are the arguments it was called with.
    defp send_form!(conn, ctx, fields, typed, picked, answer \\ {:ok, %{"replied" => true}}) do
      test = self()
      {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
      browser = browse!(conn, {:pane, thread})
      drawn = question(fields)
      names = boxes(drawn)
      assert length(names) == length(typed)
      pairs = Map.to_list(beside(drawn)) ++ Enum.zip(names, typed) ++ picked

      reply = fn args ->
        send(test, {:replied, args})
        answer
      end

      Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Thread, %{"thread.reply" => reply}, fn ->
        form!(browser, %{}, "answer_question", pairs, %{})
        _ = :sys.get_state(browser.page)
      end)

      {browser, thread}
    end

    defp field(name, type, more \\ %{}),
      do: Map.merge(%{"name" => name, "title" => "T", "type" => type}, more)

    test "leaves nothing typed in what the socket hands to the page" do
      form = Enum.find(@forms, &(&1.event == "answer_question"))
      typed = typed(form, "typed-canary")
      # One for each of its fields, a pick's for the person's own words.
      assert map_size(typed) == length(form.asks)
      value = URI.encode_query(Map.put(typed, "note", @planted))
      payload = %{"type" => "form", "event" => form.event, "value" => value}
      frame = Jason.encode!(["1", "2", "lv:phx-a", "event", payload])
      message = CyfrWeb.LiveSerializer.decode!(frame, opcode: :text)
      assert inspect(message) =~ @planted
      refute inspect(message, limit: :infinity, printable_limit: :infinity) =~ "typed-canary"
    end

    test "reaches the operation as each field's own value, by the name its program gave it, " <>
           "whatever the name holds",
         %{conn: conn, ctx: ctx} do
      red = %{"options" => [%{"value" => "red", "label" => "Red"}]}

      fields = [
        field("user[name]", "string"),
        field("a.b c", "integer"),
        field("rate[]", "number"),
        field("half", "number"),
        field("[", "boolean"),
        field("colour[0]", "enum", red),
        field("size&more=1", "enums", Map.put(red, "other", true)),
        field("pin]", "string", %{"secret" => true}),
        field("left", "string"),
        field("no", "boolean")
      ]

      # The boxes stand in the fields' order: a pick has one where it
      # takes the person's own words.
      typed = ["Ada & Co [x]=y", "3", "0.5", "-.5", "blue + green", "00%41", ""]
      picked = [{"picked[4]", "true"}, {"picked[5]", "red"}, {"picked[6][]", "red"}]
      {_browser, thread} = send_form!(conn, ctx, fields, typed, picked)

      assert_receive {:replied, %{"form" => form} = args}
      id = thread.id

      assert %{"action" => "reply", "thread" => ^id, "question" => "msg_q"} = args
      refute is_map_key(args, "choice") or is_map_key(args, "decline")

      assert Jason.decode!(form) == %{
               "user[name]" => "Ada & Co [x]=y",
               "a.b c" => 3,
               "rate[]" => 0.5,
               "half" => -0.5,
               "[" => true,
               "colour[0]" => "red",
               "size&more=1" => ["red", "blue + green"],
               "pin]" => "00%41",
               "no" => false
             }
    end

    test "reaches the operation with a date and time completed, and a picked option whatever " <>
           "its value",
         %{conn: conn, ctx: ctx} do
      fields =
        for(n <- 1..5, do: field("when#{n}", "string", %{"format" => "date-time"})) ++
          [field("none", "enum", %{"options" => [%{"value" => "", "label" => "None"}]})]

      typed = [
        "2026-12-25 10:00",
        "2026-12-25T10:00",
        "2026-12-25T10:00Z",
        "2026-12-25T10:00:00",
        "2026-12-25T10:00:00Z"
      ]

      send_form!(conn, ctx, fields, typed, [{"picked[5]", ""}])
      assert_receive {:replied, %{"form" => form}}
      # This screen reported no zone: its clock is read as UTC.
      completed = for n <- 1..5, into: %{}, do: {"when#{n}", "2026-12-25T10:00:00Z"}
      assert Jason.decode!(form) == Map.put(completed, "none", "")
    end

    test "with as many boxes as a form may have fields arrives whole", %{conn: conn, ctx: ctx} do
      fields = for n <- 1..16, do: field("f#{n}", "string")
      typed = for n <- 1..16, do: "v#{n}"
      send_form!(conn, ctx, fields, typed, [])
      assert_receive {:replied, %{"form" => form}}
      assert Jason.decode!(form) == Map.new(1..16, &{"f#{&1}", "v#{&1}"})
    end

    test "that does not fit is refused in the operation's own words, a number that does not " <>
           "read among it, and what was typed is not on the page",
         %{conn: conn, ctx: ctx} do
      said = "This answer does not fit what was asked. Check each field and send it again."
      refusal = {:error, {:invalid_argument, said}}
      fields = [field("n", "integer"), field("who", "string")]
      {browser, _} = send_form!(conn, ctx, fields, ["1e2", "who-canary"], [], refusal)

      # The number goes as it was typed, never as a field left empty.
      assert_receive {:replied, %{"form" => form}}
      assert Jason.decode!(form) == %{"n" => "1e2", "who" => "who-canary"}

      state = :sys.get_state(browser.page)
      assert state.socket.assigns.flash["error"] == said
      refute holds?([:erlang.term_to_binary(state)], "who-canary")
    end

    test "whose value did not arrive sends nothing and says so", %{conn: conn, ctx: ctx} do
      {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
      browser = browse!(conn, {:pane, thread})
      test = self()
      drawn = question([field("a", "string"), field("b", "string")])
      [first, second] = boxes(drawn)
      pairs = Map.merge(beside(drawn), %{first => "one", second => "two"})

      Cyfr.Test.LeastAnswers.serve(
        Aqua.Providers.Thread,
        %{"thread.reply" => fn args -> send(test, {:replied, args}) end},
        fn ->
          # The page waits until one of the two values held for it is gone.
          :sys.suspend(browser.page)
          form!(browser, %{}, "answer_question", Map.to_list(pairs), %{})
          assert held() == 2
          :ets.match_delete(TypedSecrets, {{self(), :_, :_}, "two", :_})
          :sys.resume(browser.page)
          _ = :sys.get_state(browser.page)
        end
      )

      flash = :sys.get_state(browser.page).socket.assigns.flash
      assert flash["error"] == TypedSecrets.not_arrived()
      refute_received {:replied, _args}
    end
  end
end
