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
  """

  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.AquaPage, only: [tree!: 0]
  import ExUnit.CaptureLog
  import Prima.Test.Wait

  alias CyfrWeb.TypedSecrets
  alias Phoenix.LiveView.Socket
  alias PrismWeb.{SetUpComponent, SystemLayer}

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
      field: "code",
      page: "/programs",
      event: "finish",
      component: SetUpComponent,
      program: "claude-code",
      with: %{"note" => @planted}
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
  # test's, under the options the endpoint mounts it with.
  defp browse!(conn, path) do
    conn = get(conn, athanor_path(path))

    main =
      conn |> html_response(200) |> LazyHTML.from_document() |> LazyHTML.query("[data-phx-main]")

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

    browser =
      frame!(browser, "phx_join", %{
        "url" => address <> athanor_path(path),
        "params" => %{"_mounts" => 0},
        "session" => session,
        "static" => static
      })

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
        {:reply, :ok, _reply, state} -> state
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

  # The form on the page, as a person has it before they type.
  defp at_form!(conn, ctx, form) do
    entry = form[:entry] && entry!(ctx, form.entry)
    if form[:program], do: program!(ctx, form.program)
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

  # The window's program, on this CYFR.
  defp program!(ctx, name) do
    {:ok, _row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        talk: "brain",
        home: "kept",
        command: Opus.Programs.Definition.brain(name).command,
        env: %{}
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

  defp drawn!(browser, %{component: SetUpComponent}) do
    browser = click!(browser, "set_up", %{"program" => "claude-code"})
    page = %{way: "link_code", link: "https://example.com/a", host: "example.com", code: nil}

    Phoenix.LiveView.send_update(browser.page, SetUpComponent,
      id: "set-up",
      sign_in: {:waiting, page}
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
      assert held() == 1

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
            Cyfr.Test.LeastAnswers.serve(Sanctum.Provider, %{operation => &failing/1}, fn ->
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
end
