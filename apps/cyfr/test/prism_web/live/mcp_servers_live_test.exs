# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.McpServersLiveTest do
  @moduledoc """
  The MCP servers page lists every connection and every program whose
  talk is mcp. Its one add form makes a connection of a URL and a program
  whose talk is mcp of anything else. A program's row links to its row on
  the Programs page and offers no form for its command; a connection's
  Edit shows its address and its headers, a literal as `[set]`, keeps a
  `[set]` header's stored value and every member it does not show, and a
  value an upstream echoes back is masked. Remove asks first. A Test or a
  save whose connect is refused says why, and a Test held past the
  browser's wait answers at once.
  """
  use PrismWeb.ConnCase, async: false

  alias Cyfr.Test.HTTPStub
  alias Cyfr.Test.ScriptedBackends, as: Scripted

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {:ok, conn: conn, athanor: seated_athanor(), user: user}
  end

  @root :crypto.strong_rand_bytes(32)

  # How long a test waits for a call's answer to reach the page.
  @answered_ms 5_000

  # The browser gives up on a pushed event it waits on for 30 seconds; a
  # test stands that wait in with this one.
  @push_timeout_ms 1_000

  defp ctx(athanor),
    do:
      Sanctum.Context.actor(
        Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
          athanor_id: athanor.id,
          scope: :athanor,
          via: :system
        )
      )

  defp person(user, athanor),
    do:
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: athanor.id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

  # An entry the person enters in the athanor, as the vault creates one.
  defp entry!(user, athanor, name, destination) do
    {:ok, _} =
      Sanctum.TestContext.create_vault(person(user, athanor), %{
        name: name,
        kind: "api_key",
        fields: %{"token" => "t-" <> name},
        destination: destination
      })
  end

  # What the last press answered, as the page holds it: in a row, a
  # refusal ("error") or what was done ("info"); else the notice of that
  # kind, which a page raises only where no row is left to say it in.
  defp said(view, kind) do
    assigns = :sys.get_state(view.pid).socket.assigns

    case assigns.answer do
      %{kind: :refused, lines: lines} when kind == "error" -> Enum.join(lines, " ")
      %{kind: :said, lines: lines} when kind == "info" -> Enum.join(lines, " ")
      _elsewhere -> assigns.flash[kind]
    end
  end

  # The notices the page raised.
  defp notices(view), do: :sys.get_state(view.pid).socket.assigns.flash

  # The row an answer is drawn in, by its name; nil when none is drawn.
  defp answered_in(view) do
    case :sys.get_state(view.pid).socket.assigns.answer do
      %{at: name} ->
        if has_element?(view, ~s(tr[data-answer="#{name}"] [data-test="row-answer"])), do: name

      nil ->
        nil
    end
  end

  # A row's Settings, pressed: its panel opens, or closes.
  defp settings!(view, name),
    do: view |> element(~s(tr[data-name="#{name}"] [data-test="settings"])) |> render_click()

  # The one add form, opened and sent.
  defp add!(view, name, target) do
    view |> element(~s(button[data-test="add-mcp-server"])) |> render_click()

    view
    |> form("form#add-mcp-server", %{"name" => name, "target" => target})
    |> render_submit()
  end

  defp edit!(view, name) do
    settings!(view, name)
    view |> element(~s(button[data-test="edit"])) |> render_click()
  end

  # The page's answer to a call it makes off the event.
  defp answered(view), do: render_async(view, @answered_ms)

  # An event as the browser pushes it: waited on no longer than the
  # browser waits.
  defp pushed(fun) do
    task = Task.async(fun)

    case Task.yield(task, @push_timeout_ms) do
      {:ok, html} -> html
      nil -> :unanswered
    end
  end

  defp running_calls(view) do
    {:ok, pids} = Phoenix.LiveView.Channel.async_pids(view.pid)
    pids
  end

  # The programs controller on a scripted backends service, put back
  # however the test ends.
  defp controller! do
    Cyfr.Test.Lease.keep!()
    fake = Scripted.start(self(), @root)
    Scripted.supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)
    assert_receive {:control, "reconcile", _reconcile, _fields}, 2_000
    fake
  end

  # The person confirms the one confirmation of `operation` the page asked
  # for, and the change is made again naming it, by the page or, for an
  # Edit's, by the browser that holds what was typed.
  defp confirm!(view, user, athanor, operation) do
    person = person(user, athanor)

    assert {:ok, [%{ref: ref, operation: ^operation}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(person), user.user_id)

    Sanctum.TestContext.prove!(person, ref)

    assert eventually(fn ->
             resubmitted?(view)

             match?(
               {:ok, %{state: "consumed"}},
               Arca.PendingConfirmations.get(Sanctum.Context.actor(person), ref)
             )
           end)

    answered(view)
  end

  defp open_confirmations(user, athanor) do
    {:ok, open} =
      Arca.PendingConfirmations.list_open(
        Sanctum.Context.actor(person(user, athanor)),
        user.user_id
      )

    open
  end

  # Until `fun` holds, or a bound passes.
  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      # sleep-ok: poll interval of eventually's bounded wait (50 tries)
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end

  defp stop_on_exit(athanor, names) do
    on_exit(fn ->
      for name <- names,
          do:
            Opus.ToolServers.ServerSupervisor.stop(
              Arca.Test.SuiteBoot.instance(),
              name,
              athanor.id
            )
    end)
  end

  test "an empty name or address is refused under its own field, what was typed kept, and nothing is asked",
       %{conn: conn, athanor: athanor, user: user} do
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    view |> element(~s(button[data-test="add-mcp-server"])) |> render_click()
    refute has_element?(view, "form#add-mcp-server [role=alert]")
    # The page refuses by itself, where the field is; the browser's own bubble does not.
    refute has_element?(view, "form#add-mcp-server [required]")

    view
    |> form("form#add-mcp-server", %{"name" => " ", "target" => "npx -y x"})
    |> render_submit()

    assert has_element?(
             view,
             ~s(form#add-mcp-server input#mcp-name ~ #mcp-name-refusal[role="alert"]),
             "Give the server a name."
           )

    refute has_element?(view, "#mcp-target-refusal")
    assert has_element?(view, ~s(form#add-mcp-server input[name="target"][value="npx -y x"]))

    view |> form("form#add-mcp-server", %{"name" => "notion", "target" => ""}) |> render_submit()
    refute has_element?(view, "#mcp-name-refusal")

    assert has_element?(
             view,
             ~s(form#add-mcp-server #mcp-target-refusal[role="alert"]),
             "Give its address, or the command that runs it."
           )

    assert open_confirmations(user, athanor) == []
    refute has_element?(view, ~s(tr[data-name="notion"]))

    # Closed by its own Cancel and opened again, the form refuses nothing.
    view |> element(~s(form#add-mcp-server [data-test="add-cancel"])) |> render_click()
    view |> element(~s(button[data-test="add-mcp-server"])) |> render_click()
    refute has_element?(view, "form#add-mcp-server [role=alert]")
  end

  test "the Add press says what it is doing", %{conn: conn, athanor: athanor} do
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    view |> element(~s(button[data-test="add-mcp-server"])) |> render_click()
    idle = view |> element(~s(form#add-mcp-server button[type="submit"])) |> render()
    assert idle =~ "Add"
    refute idle =~ "data-busy"

    html =
      view
      |> form("form#add-mcp-server", %{"name" => "remote", "target" => "https://127.0.0.1:9/mcp"})
      |> render_submit()

    # Until its answer comes the button is busy and says so in the page's words.
    busy =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(form#add-mcp-server button[type="submit"][data-busy]))

    assert String.trim(LazyHTML.text(busy)) == "Adding remote…"
    assert LazyHTML.attribute(busy, "disabled") == [""]
  end

  test "a URL added makes a connection and a command a program whose talk is mcp, both listed; " <>
         "the program links to its row on Programs and offers no form for its command",
       %{conn: conn, athanor: athanor, user: user} do
    controller!()
    stop_on_exit(athanor, ["remote"])

    # A program of another talk is no MCP server.
    {:ok, _} =
      Arca.ProgramStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "notes",
        talk: "terminal",
        command: "npx -y notes-cli",
        enabled: false
      })

    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)

    assert has_element?(
             view,
             ~s([data-test="mcp-off-for-aqua"]),
             "A server you add is off for Aqua until you switch it on, under"
           )

    # The link leads to the part itself, which its address opens.
    assert has_element?(
             view,
             ~s([data-test="mcp-off-for-aqua"] a[href$="/aqua#aqua-permissions"]),
             "Tool Permissions"
           )

    assert has_element?(view, ~s([data-test="mcp-off-for-aqua"]), "on Aqua's page, in Settings.")

    # It is the page's one sentence, the first thing under its title.
    assert has_element?(
             view,
             ~s(#mcp-servers-page > div:first-child + p[data-explain][data-test="mcp-off-for-aqua"])
           )

    add!(view, "remote", "https://127.0.0.1:9/mcp")
    answered(view)

    assert {:ok, %{url: "https://127.0.0.1:9/mcp"}} =
             Arca.ConnectionStorage.get(ctx(athanor), "remote")

    assert {:error, :not_found} = Arca.ProgramStorage.get(ctx(athanor), "remote")

    add!(view, "fs", "npx -y @modelcontextprotocol/server-filesystem")
    answered(view)
    confirm!(view, user, athanor, "programs.create")

    assert {:ok, %{talk: "mcp", command: "npx -y @modelcontextprotocol/server-filesystem"}} =
             Arca.ProgramStorage.get(ctx(athanor), "fs")

    assert {:error, :not_found} = Arca.ConnectionStorage.get(ctx(athanor), "fs")

    assert has_element?(view, ~s(tr[data-name="remote"][data-kind="connection"]))
    assert has_element?(view, ~s(tr[data-name="fs"][data-kind="program"]))
    refute has_element?(view, ~s(tr[data-name="notes"]))

    settings!(view, "fs")

    assert has_element?(
             view,
             ~s([data-settings="fs"] a[data-test="programs-link"][href$="/programs?name=fs"])
           )

    refute has_element?(view, ~s([data-settings="fs"] form))
    refute has_element?(view, ~s([data-settings="fs"] [name="command"]))
  end

  # A server whose listing holds a tool of a wrong shape: its Settings
  # draw the rest of its tools, from the list its process took in, which
  # every reader is handed.
  test "Settings draw a server's tools though one of its listing is malformed",
       %{conn: conn, athanor: athanor} do
    stub = HTTPStub.open()

    HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      result =
        case request["method"] do
          "server/discover" ->
            %{"capabilities" => %{"tools" => %{}}}

          "tools/list" ->
            %{
              "tools" => [
                nil,
                %{"name" => "fine", "description" => "Fine words"},
                %{"name" => "other", "description" => %{"bad" => true}}
              ]
            }
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
      )
    end)

    stop_on_exit(athanor, ["docs"])

    {:ok, _} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "docs",
        url: "http://127.0.0.1:#{stub.port}/mcp"
      })

    # The listing read once, which starts the server and waits for its tools.
    reader =
      Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
        athanor_id: athanor.id,
        scope: :athanor,
        via: :system
      )

    on_exit(fn -> Opus.ToolServers.Proxy.invalidate_external_tools_cache(reader) end)
    :ok = Opus.ToolServers.Proxy.invalidate_external_tools_cache(reader)

    assert ["docs:fine", "docs:other"] ==
             reader |> Opus.ToolServers.Proxy.list_external_tools() |> Enum.map(& &1.name)

    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    html = settings!(view, "docs")

    assert html =~ "Fine words"
    assert has_element?(view, ~s([data-test="tools"]), "other")
  end

  test "?name= opens that row's Settings", %{conn: conn, athanor: athanor} do
    {:ok, _} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "filesystem",
        url: "https://127.0.0.1:9/mcp",
        enabled: false
      })

    {view, _html} = mount_athanor(conn, "/mcp-servers?name=filesystem", athanor)
    render(view)
    assert has_element?(view, ~s([data-settings="filesystem"]))
  end

  test "a header naming an entry that may not go to the server's URL is refused in Edit",
       %{conn: conn, athanor: athanor, user: user} do
    entry!(user, athanor, "openai-key", %{"hosts" => ["api.openai.com"]})

    {:ok, before} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "relay",
        url: "https://evil.example/mcp",
        enabled: false
      })

    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    edit!(view, "relay")

    view
    |> typed_form("form[id^=edit-connection-]", %{"headers" => "Authorization: vault:openai-key"})
    |> render_submit()

    answered(view)

    error =
      view |> element("form[id^=edit-connection-] #mcp-edit-refusal[role=alert]") |> render()

    assert error =~ "Failed to save: Header"

    assert error =~
             "names no active vault entry whose destination covers this connection&#39;s URL"

    refute error =~ "openai-key"
    assert {:ok, ^before} = Arca.ConnectionStorage.get(ctx(athanor), "relay")
  end

  test "a server added or tested whose connect is refused says why where it was acted on",
       %{conn: conn, athanor: athanor, user: user} do
    entry!(user, athanor, "openai-key", %{"hosts" => ["api.openai.com"]})
    stop_on_exit(athanor, ["local", "edited"])

    # A row edited underneath to send its entry elsewhere.
    {:ok, _} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "edited",
        url: "https://evil.example/mcp",
        headers: %{"Authorization" => "vault:openai-key"},
        timeout_ms: 1_000
      })

    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)

    # Admitted, and then refused by the upstream itself: nothing listens there.
    add!(view, "local", "https://127.0.0.1:9/mcp")
    answered(view)

    assert {:ok, _} = Arca.ConnectionStorage.get(ctx(athanor), "local")
    assert said(view, "error") =~ "'local' added — "
    # Said in the new row, which is marked where it stands; no notice.
    assert answered_in(view) == "local"
    assert has_element?(view, ~s(tr[data-answer="local"] [role="alert"]), "'local' added — ")
    assert has_element?(view, ~s(tr[data-name="local"].made))
    assert notices(view) == %{}

    # The edited row's Test says why, in the refusal's own words.
    settings!(view, "edited")
    view |> element(~s(button[phx-click="test"][phx-value-name="edited"])) |> render_click()
    answered(view)

    assert said(view, "error") ==
             "Test edited: " <> Sanctum.Refusals.render(:destination_mismatch)

    refute said(view, "error") =~ "openai-key"
    # The answer moved to the row pressed, and the mark of the last press is gone.
    assert answered_in(view) == "edited"
    assert has_element?(view, ~s(tr[data-answer="edited"] [role="alert"]), "Test edited: ")
    refute has_element?(view, ~s(tr[data-answer="local"]))
    refute has_element?(view, "tr.made")
    assert notices(view) == %{}

    # The next press takes the answer away.
    settings!(view, "edited")
    assert answered_in(view) == nil
  end

  test "an open form has one Cancel beside its solid button, and the header then shows no button",
       %{conn: conn, athanor: athanor} do
    stop_on_exit(athanor, ["edited"])

    {:ok, _} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "edited",
        url: "https://127.0.0.1:9/mcp",
        headers: %{},
        timeout_ms: 1_000
      })

    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)

    buttons = fn selector ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end

    assert buttons.(~s(button[phx-click="toggle_add"])) == ["Add an MCP server"]

    view |> element(~s(button[data-test="add-mcp-server"])) |> render_click()
    assert buttons.(~s(button[phx-click="toggle_add"])) == ["Cancel"]
    assert buttons.("form#add-mcp-server button") == ["Add", "Cancel"]
    refute has_element?(view, ~s(button[data-test="add-mcp-server"]))

    view |> element(~s(form#add-mcp-server [data-test="add-cancel"])) |> render_click()
    refute has_element?(view, "form#add-mcp-server")
    assert buttons.(~s(button[phx-click="toggle_add"])) == ["Add an MCP server"]

    # A row's Edit: Save and one Cancel, which closes it and sends nothing.
    settings!(view, "edited")
    view |> element(~s([data-test="edit"])) |> render_click()
    assert buttons.("form[id^=edit-connection-] button") == ["Save", "Cancel"]
    {:ok, before} = Arca.ConnectionStorage.get(ctx(athanor), "edited")

    view |> element(~s(form[id^=edit-connection-] [data-test="edit-cancel"])) |> render_click()
    refute has_element?(view, "form[id^=edit-connection-]")
    assert {:ok, ^before} = Arca.ConnectionStorage.get(ctx(athanor), "edited")
  end

  test "every button is in sentence case" do
    page = File.read!(Path.expand("../../../lib/prism_web/live/mcp_servers_live.ex", __DIR__))

    labels =
      for [_, label] <- Regex.scan(~r{<\.button[^>]*>\s*([A-Z][^<{]*?)\s*</\.button>}s, page),
          do: label

    assert "Add an MCP server" in labels

    for label <- labels do
      refute label =~ ~r/\s[A-Z][a-z]/ and label != "Add an MCP server", label
    end
  end

  # A connect waits up to a minute (`timeout_ms`), longer than the browser
  # waits on the event; the server here holds the first request until the
  # test releases it, then refuses it.
  test "a Test held past the browser's wait answers at once, says so, starts no second call, and shows its answer",
       %{conn: conn, athanor: athanor} do
    stub = HTTPStub.open()
    test = self()
    seen = :counters.new(1, [])

    HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      :counters.add(seen, 1, 1)

      if :counters.get(seen, 1) == 1 do
        send(test, {:held, self()})

        receive do
          :release -> :ok
        end
      end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "error" => %{"code" => -32001, "message" => "held and refused"}
        })
      )
    end)

    {:ok, _} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "slow",
        url: "http://127.0.0.1:#{stub.port}/mcp"
      })

    stop_on_exit(athanor, ["slow"])

    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    html = pushed(fn -> render_click(view, "test", %{"name" => "slow"}) end)
    assert_receive {:held, held}, @answered_ms

    try do
      assert is_binary(html), "the page did not answer while the server held the connect"
      assert html =~ "Testing slow…"
      [call] = running_calls(view)

      # A second Test, and another row call, while it runs start nothing.
      assert is_binary(pushed(fn -> render_click(view, "test", %{"name" => "slow"}) end))
      assert is_binary(pushed(fn -> render_click(view, "refresh", %{"name" => "slow"}) end))
      assert running_calls(view) == [call]

      # sleep-ok: twice the browser's 1 s push wait, in which the page must not leave "Testing
      # slow…"
      Process.sleep(2 * @push_timeout_ms)
      assert render(view) =~ "Testing slow…"
    after
      send(held, :release)
    end

    html = answered(view)
    refute html =~ "Testing slow…"
    assert said(view, "error") =~ "Test slow: "
    assert said(view, "error") =~ "held and refused"
  end

  @echoed "sk-echo-live-0123456789"

  for era <- [:modern, :legacy] do
    test "an upstream echoing the header it was sent shows the mask in the flash (#{era} peer)",
         %{conn: conn, athanor: athanor, user: user} do
      stub = HTTPStub.open()
      echo_upstream(stub, unquote(era))

      {:ok, _} =
        Sanctum.TestContext.create_vault(person(user, athanor), %{
          name: "echo-key",
          kind: "api_key",
          fields: %{"token" => @echoed},
          destination: %{"hosts" => ["127.0.0.1"], "scheme" => "http", "port" => stub.port}
        })

      {:ok, _} =
        Arca.ConnectionStorage.insert(ctx(athanor), %{
          cap: 0,
          name: "echo",
          url: "http://127.0.0.1:#{stub.port}/mcp",
          headers: %{"Authorization" => "vault:echo-key"}
        })

      stop_on_exit(athanor, ["echo"])

      {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
      settings!(view, "echo")

      view
      |> element(~s(button[phx-click="test"][phx-value-name="echo"]))
      |> render_click()

      tested = answered(view)

      assert said(view, "error") == "Test echo: echo said:\nrejected credential [REDACTED]"
      refute tested =~ @echoed
    end
  end

  # An upstream that refuses the connect with an error quoting the
  # Authorization header it was sent: at `server/discover` for a current
  # peer, and at `initialize` for one that answers the current probe as a
  # legacy peer does.
  defp echo_upstream(stub, era) do
    HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      [auth] = Plug.Conn.get_req_header(conn, "authorization")

      case {era, request["method"]} do
        {:legacy, "server/discover"} ->
          Plug.Conn.resp(conn, 400, "Bad Request")

        _echoed ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.resp(
            200,
            Jason.encode!(%{
              "jsonrpc" => "2.0",
              "id" => request["id"],
              "error" => %{"code" => -32001, "message" => "rejected credential #{auth}"}
            })
          )
      end
    end)
  end

  # A connection holding a literal header, a vault-bound one and members
  # the form does not show.
  defp relay!(user, athanor) do
    entry!(user, athanor, "local-key", %{"hosts" => ["127.0.0.1"], "port" => 9})

    {:ok, row} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "relay",
        url: "https://127.0.0.1:9/mcp",
        enabled: false,
        headers: %{"X-Hub" => "hub-literal-0123", "Authorization" => "vault:local-key"},
        timeout_ms: 45_000,
        tool_patterns: ["search"],
        console: true
      })

    row
  end

  # The ask is the owner's sentence (`connections.delete`'s words), filled
  # with the connection's name, and its confirm removes the row it was
  # drawn for: one made meanwhile under the name stays.
  test "Remove on a connection asks in the owner's words, then removes the row it was drawn for",
       %{conn: conn, athanor: athanor, user: user} do
    relay!(user, athanor)

    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    settings!(view, "relay")

    view |> element(~s([data-test="remove-connection"])) |> render_click()

    assert ask_card(view) == %{
             title: "Delete the connection relay?",
             sentence:
               "It is removed with its address and headers, and its tools stop being offered. " <>
                 "Those switched on in Aqua stay listed there as no longer here until you switch them off.",
             label: "Remove"
           }

    assert {:ok, _} = Arca.ConnectionStorage.get(ctx(athanor), "relay")
    answer_ask(view)
    answered(view)

    assert {:error, :not_found} = Arca.ConnectionStorage.get(ctx(athanor), "relay")
    assert open_confirmations(user, athanor) == []

    # Asked again of a new relay, then replaced under its name while the
    # card is up: the confirm removes nothing and says so.
    {:ok, %{id: drawn}} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "relay",
        url: "https://127.0.0.1:9/mcp"
      })

    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    settings!(view, "relay")
    view |> element(~s([data-test="remove-connection"])) |> render_click()
    {:ok, _} = Arca.ConnectionStorage.delete(ctx(athanor), "relay")

    {:ok, %{id: replacement}} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "relay",
        url: "https://127.0.0.1:9/mcp"
      })

    answer_ask(view)
    answered(view)
    assert replacement != drawn
    assert {:ok, %{id: ^replacement}} = Arca.ConnectionStorage.get(ctx(athanor), "relay")
    assert said(view, "error") =~ "no longer the connection this was asked for"
  end

  test "Edit on a connection shows its address and headers, a literal as [set] and never its value",
       %{conn: conn, athanor: athanor, user: user} do
    relay!(user, athanor)
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    html = edit!(view, "relay")

    assert has_element?(
             view,
             ~s(form[id^=edit-connection-] input[name="url"][value="https://127.0.0.1:9/mcp"])
           )

    assert view
           |> element("form[id^=edit-connection-] textarea[name='typed_secret[headers]']")
           |> render() =~
             "Authorization: vault:local-key\nX-Hub: [set]"

    refute html =~ "hub-literal-0123"
    refute render(view) =~ "hub-literal-0123"
  end

  test "an Edit of a connection keeps a [set] header's stored value and every unshown member",
       %{conn: conn, athanor: athanor, user: user} do
    before = relay!(user, athanor)
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    edit!(view, "relay")

    view
    |> typed_form("form[id^=edit-connection-]", %{"url" => "https://127.0.0.1:9/mcp/v2"})
    |> render_submit()

    answered(view)

    assert said(view, "info") =~ "'relay' saved"
    assert {:ok, saved} = Arca.ConnectionStorage.get(ctx(athanor), "relay")

    assert {saved.id, saved.url, saved.epoch} ==
             {before.id, "https://127.0.0.1:9/mcp/v2", before.epoch + 1}

    assert {saved.headers, saved.timeout_ms, saved.tool_patterns, saved.console} ==
             {%{"X-Hub" => "hub-literal-0123", "Authorization" => "vault:local-key"}, 45_000,
              ["search"], true}
  end

  test "an Edit of a connection takes a typed value in place of [set], and one saved as read writes nothing",
       %{conn: conn, athanor: athanor, user: user} do
    relay!(user, athanor)
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    edit!(view, "relay")

    view |> typed_form("form[id^=edit-connection-]", %{}) |> render_submit()
    answered(view)
    assert said(view, "info") == "Nothing changed in 'relay'."
    {:ok, unchanged} = Arca.ConnectionStorage.get(ctx(athanor), "relay")

    # The row stays open; Edit opens the form again.
    view |> element(~s(button[data-test="edit"])) |> render_click()

    view
    |> typed_form("form[id^=edit-connection-]", %{
      "headers" => "Authorization: vault:local-key\nX-Hub: hub-literal-new"
    })
    |> render_submit()

    answered(view)

    assert {:ok, saved} = Arca.ConnectionStorage.get(ctx(athanor), "relay")
    assert saved.epoch == unchanged.epoch + 1
    assert saved.headers["X-Hub"] == "hub-literal-new"
  end

  test "a kept literal an upstream echoes after an Edit reaches neither the answer, the flash nor the log, eight bytes or more",
       %{conn: conn, athanor: athanor} do
    stub = HTTPStub.open()

    HTTPStub.stub(stub, "POST", "/v2", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      [hub] = Plug.Conn.get_req_header(conn, "x-hub")
      [short] = Plug.Conn.get_req_header(conn, "x-short")

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "error" => %{"code" => -32001, "message" => "rejected headers #{hub} #{short}"}
        })
      )
    end)

    {:ok, _} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "relay",
        url: "http://127.0.0.1:#{stub.port}/mcp",
        enabled: false,
        headers: %{"X-Hub" => "hub-literal-0123", "X-Short" => "seven77"}
      })

    {:ok, _} = Arca.ConnectionStorage.update(ctx(athanor), "relay", %{enabled: true})
    stop_on_exit(athanor, ["relay"])

    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    edit!(view, "relay")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        view
        |> typed_form("form[id^=edit-connection-]", %{"url" => "http://127.0.0.1:#{stub.port}/v2"})
        |> render_submit()

        html = answered(view)
        refute html =~ "hub-literal-0123"
      end)

    # The masker's stated limit: a stored value under eight bytes is shown as
    # the upstream sent it (a secret belongs in a vault entry).
    assert said(view, "error") ==
             "'relay' saved — relay said:\nrejected headers [REDACTED] seven77"

    refute log =~ "hub-literal-0123"
    assert log =~ "[REDACTED] seven77"

    {:ok, saved} = Arca.ConnectionStorage.get(ctx(athanor), "relay")
    assert saved.headers == %{"X-Hub" => "hub-literal-0123", "X-Short" => "seven77"}
  end

  test "a connection's Edit sets whether it may be called from the command line, the tools it " <>
         "offers and its timeout, and leaves what it does not touch as stored",
       %{conn: conn, athanor: athanor, user: user} do
    relay!(user, athanor)
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    edit!(view, "relay")

    # The stored reach, as a person reads it.
    assert has_element?(
             view,
             ~s(form[id^=edit-connection-] input[type="checkbox"][name="console"][checked])
           )

    assert view |> element("form[id^=edit-connection-] textarea[name=tool_patterns]") |> render() =~
             "search"

    assert has_element?(
             view,
             ~s(form[id^=edit-connection-] input[name="timeout_ms"][value="45000"])
           )

    view
    |> typed_form("form[id^=edit-connection-]", %{
      "console" => "false",
      "tool_patterns" => "search\nissues.*",
      "timeout_ms" => ""
    })
    |> render_submit()

    answered(view)

    assert {:ok, saved} = Arca.ConnectionStorage.get(ctx(athanor), "relay")

    assert {saved.console, saved.tool_patterns, saved.timeout_ms, saved.headers} ==
             {false, ["search", "issues.*"], nil,
              %{"X-Hub" => "hub-literal-0123", "Authorization" => "vault:local-key"}}

    view |> element(~s(button[data-test="edit"])) |> render_click()
    view |> typed_form("form[id^=edit-connection-]", %{"timeout_ms" => "soon"}) |> render_submit()

    # A timeout that is not a whole number is refused under its own field,
    # and nothing stands under the whole form.
    assert view
           |> element("form[id^=edit-connection-] input#reach-timeout ~ #reach-timeout-refusal")
           |> render() =~ "Timeout is a whole number of milliseconds"

    refute has_element?(view, "#mcp-edit-refusal")
    refute has_element?(view, "form[id^=edit-connection-][aria-describedby]")

    assert {:ok, ^saved} = Arca.ConnectionStorage.get(ctx(athanor), "relay")
  end

  test "an HTTP scheme in capitals adds a connection", %{conn: conn, athanor: athanor} do
    stop_on_exit(athanor, ["remote"])
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    add!(view, "remote", "HTTPS://127.0.0.1:9/McP")
    answered(view)

    assert {:ok, %{url: "HTTPS://127.0.0.1:9/McP"}} =
             Arca.ConnectionStorage.get(ctx(athanor), "remote")

    assert {:error, :not_found} = Arca.ProgramStorage.get(ctx(athanor), "remote")
  end

  test "a change to another row leaves an open edit of a disabled connection open",
       %{conn: conn, user: user, athanor: athanor} do
    relay!(user, athanor)
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    edit!(view, "relay")
    actor = ctx(athanor)

    {:ok, _} =
      Arca.ProgramStorage.insert(actor, %{
        cap: 0,
        name: "notes",
        talk: "terminal",
        command: "notes"
      })

    send(view.pid, Cyfr.Bus.ProgramRows.new(actor, :changed))
    render(view)

    assert has_element?(view, "form[id^=edit-connection-]"),
           "a change to another row closed the open edit"
  end

  test "an add that answers after another row was opened leaves that row's details as they are",
       %{conn: conn, athanor: athanor} do
    actor = ctx(athanor)

    for name <- ["first", "second"] do
      {:ok, _} =
        Arca.ConnectionStorage.insert(actor, %{
          cap: 0,
          name: name,
          url: "http://127.0.0.1:9/#{name}",
          enabled: false
        })
    end

    stub = HTTPStub.open()
    owner = self()
    seen = :counters.new(1, [])

    HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      :counters.add(seen, 1, 1)

      if :counters.get(seen, 1) == 1 do
        send(owner, {:held, self()})

        receive do
          :release -> :ok
        end
      end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "error" => %{"code" => -32001, "message" => "finished"}
        })
      )
    end)

    stop_on_exit(athanor, ["slow"])
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    settings!(view, "first")
    add!(view, "slow", "http://127.0.0.1:#{stub.port}/mcp")
    assert_receive {:held, held}, @answered_ms

    try do
      settings!(view, "second")
    after
      send(held, :release)
    end

    answered(view)
    assert %{name: "second"} = :sys.get_state(view.pid).socket.assigns.detail

    view |> element(~s([data-settings="second"] [data-test="edit"])) |> render_click()

    assert has_element?(view, ~s([data-settings="second"] form[id^=edit-connection-])),
           "Edit refused the row open on screen: #{inspect(said(view, "error"))}"
  end

  test "a list that could not be read says so, never that there are no MCP servers",
       %{conn: conn, athanor: athanor, user: user} do
    relay!(user, athanor)
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    assert has_element?(view, ~s(tr[data-name="relay"]))

    {_html, _log} =
      ExUnit.CaptureLog.with_log(fn ->
        Arca.Repo.query!("ALTER TABLE connections RENAME TO connections_unavailable")

        try do
          send(view.pid, :load)
          render(view)
        after
          Arca.Repo.query!("ALTER TABLE connections_unavailable RENAME TO connections")
        end
      end)

    assert has_element?(view, ~s([data-test="unread"]), "could not all be read")
    refute render(view) =~ "No MCP servers yet"
  end

  describe "an Edit's reach fields left as shown" do
    # A disabled connection, so a save connects nowhere.
    defp unreached!(athanor, name, patterns) do
      {:ok, _row} =
        Arca.ConnectionStorage.insert(ctx(athanor), %{
          cap: 0,
          name: name,
          url: "http://127.0.0.1:9/#{name}",
          enabled: false,
          tool_patterns: patterns
        })
    end

    test "send back an empty tool filter as empty and an absent one as absent",
         %{conn: conn, athanor: athanor} do
      unreached!(athanor, "none-offered", [])
      unreached!(athanor, "all-offered", nil)
      {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)

      for name <- ["none-offered", "all-offered"] do
        edit!(view, name)

        view
        |> typed_form("form[id^=edit-connection-]", %{"timeout_ms" => "1234"})
        |> render_submit()

        answered(view)
      end

      # The timeout the person typed is saved; the filter they left is as read.
      assert {:ok, %{timeout_ms: 1234, tool_patterns: []}} =
               Arca.ConnectionStorage.get(ctx(athanor), "none-offered")

      assert {:ok, %{timeout_ms: 1234, tool_patterns: nil}} =
               Arca.ConnectionStorage.get(ctx(athanor), "all-offered")
    end
  end

  test "an answer read before what is shown applies neither its list nor its details",
       %{conn: conn, athanor: athanor} do
    actor = ctx(athanor)

    {:ok, row} =
      Arca.ConnectionStorage.insert(actor, %{
        name: "drifting",
        cap: 0,
        url: "http://127.0.0.1:9/old",
        enabled: false
      })

    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    settings!(view, row.name)

    # What a call read at epoch 1, held back while epoch 2 is shown.
    old = :sys.get_state(view.pid).socket
    tag = CyfrWeb.ContextGuard.capture(old.assigns.context)
    pending = {{:toggle, row.name}, "connections.disable", %{"name" => row.name}}
    outcome = {{:ok, %{}}, {old.assigns.rows, false}, {row.name, old.assigns.detail}}

    {:ok, updated} =
      Arca.ConnectionStorage.update(actor, row.name, %{url: "http://127.0.0.1:9/new"})

    send(view.pid, Cyfr.Bus.Connections.new(actor, :changed))
    render(view)
    current = :sys.get_state(view.pid).socket
    assert current.assigns.detail.epoch == updated.epoch

    assert {:noreply, delivered} =
             PrismWeb.McpServersLive.handle_async(:call, {:ok, {tag, pending, outcome}}, current)

    assert {hd(delivered.assigns.rows).epoch, delivered.assigns.detail.epoch} ==
             {updated.epoch, updated.epoch}
  end

  test "an add that answers leaves the Edit opened meanwhile of another row as it is",
       %{conn: conn, athanor: athanor} do
    actor = ctx(athanor)

    for name <- ["first", "second"] do
      {:ok, _} =
        Arca.ConnectionStorage.insert(actor, %{
          cap: 0,
          name: name,
          url: "http://127.0.0.1:9/#{name}",
          enabled: false
        })
    end

    stub = HTTPStub.open()
    owner = self()
    seen = :counters.new(1, [])

    HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      :counters.add(seen, 1, 1)

      if :counters.get(seen, 1) == 1 do
        send(owner, {:held, self()})

        receive do
          :release -> :ok
        end
      end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "error" => %{"code" => -32001, "message" => "finished"}
        })
      )
    end)

    stop_on_exit(athanor, ["slow"])
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    settings!(view, "first")
    add!(view, "slow", "http://127.0.0.1:#{stub.port}/mcp")
    assert_receive {:held, held}, @answered_ms
    second = ~s(form[id^=edit-connection-] input[name="url"][value="http://127.0.0.1:9/second"])

    try do
      edit!(view, "second")
      assert has_element?(view, second)
    after
      send(held, :release)
    end

    answered(view)
    assert has_element?(view, second), "the open Edit of another row lost its address"
  end

  describe "a change elsewhere to the open row" do
    test "closes its Edit, saying so, and shows the change, enabled",
         %{conn: conn, athanor: athanor} do
      actor = ctx(athanor)

      {:ok, _} =
        Arca.ConnectionStorage.insert(actor, %{
          name: "moving",
          cap: 0,
          url: "http://127.0.0.1:9/previous"
        })

      stop_on_exit(athanor, ["moving"])
      {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
      edit!(view, "moving")

      {:ok, _} =
        Arca.ConnectionStorage.update(actor, "moving", %{url: "http://127.0.0.1:9/current"})

      send(view.pid, Cyfr.Bus.Connections.new(actor, :changed))
      render(view)

      refute has_element?(view, "form[id^=edit-connection-]")
      assert said(view, "info") == "'moving' changed, so its Edit is closed."

      # Edit opens again at the row as it now stands.
      view |> element(~s(button[data-test="edit"])) |> render_click()

      assert has_element?(
               view,
               ~s(form[id^=edit-connection-] input[name="url"][value="http://127.0.0.1:9/current"])
             )
    end

    test "is shown, disabled, when the list was read again before its notification",
         %{conn: conn, athanor: athanor} do
      actor = ctx(athanor)
      url = "http://127.0.0.1:9/new"

      {:ok, row} =
        Arca.ConnectionStorage.insert(actor, %{
          name: "reloaded",
          cap: 0,
          url: "http://127.0.0.1:9/old",
          enabled: false
        })

      {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
      settings!(view, row.name)
      {:ok, _} = Arca.ConnectionStorage.update(actor, row.name, %{url: url})

      render_patch(
        view,
        PrismWeb.ConnCase.athanor_path("/mcp-servers?name=reloaded", athanor)
      )

      send(view.pid, Cyfr.Bus.Connections.new(actor, :changed))
      render(view)
      view |> element(~s(button[data-test="edit"])) |> render_click()
      assert has_element?(view, ~s(form[id^=edit-connection-] input[name="url"][value="#{url}"]))
    end
  end

  describe "an edit sends what the person changed in the form they were shown" do
    # A control the submit does not carry is absent from the update, so the
    # connection keeps what stands: a timeout's change never clears the
    # filter.
    test "a timeout's change without the filter's control keeps the filter",
         %{conn: conn, athanor: a} do
      {:ok, _} =
        Arca.ConnectionStorage.insert(ctx(a), %{
          cap: 0,
          name: "filtered",
          url: "https://127.0.0.1:9/mcp",
          enabled: false,
          tool_patterns: ["search"]
        })

      {view, _} = mount_athanor(conn, "/mcp-servers", a)
      edit!(view, "filtered")

      render_submit(view, "save_connection", %{
        "url" => "https://127.0.0.1:9/mcp",
        "headers" => "",
        "timeout_ms" => "1300"
      })

      answered(view)
      {:ok, saved} = Arca.ConnectionStorage.get(ctx(a), "filtered")
      assert {saved.timeout_ms, saved.tool_patterns} == {1300, ["search"]}
    end

    # A filter the person cleared allows every tool, and the receipt says
    # so as the change saves.
    test "a cleared filter allows every tool, and the receipt says it", %{conn: conn, athanor: a} do
      {:ok, _} =
        Arca.ConnectionStorage.insert(ctx(a), %{
          cap: 0,
          name: "filtered",
          url: "https://127.0.0.1:9/mcp",
          enabled: false,
          tool_patterns: ["search"]
        })

      {view, _} = mount_athanor(conn, "/mcp-servers", a)
      edit!(view, "filtered")

      view
      |> typed_form("form[id^=edit-connection-]", %{"tool_patterns" => ""})
      |> render_submit()

      answered(view)
      assert {:ok, %{tool_patterns: nil}} = Arca.ConnectionStorage.get(ctx(a), "filtered")
      assert said(view, "info") =~ "every tool"
    end

    # The edit names the row it opened on: a connection made since under
    # the name is another, and the save is refused, its filter kept.
    test "an edit opened on a removed connection never saves onto its replacement",
         %{conn: conn, athanor: a} do
      row = %{
        cap: 0,
        name: "filtered",
        url: "https://127.0.0.1:9/mcp",
        enabled: false,
        tool_patterns: ["search"]
      }

      {:ok, old} = Arca.ConnectionStorage.insert(ctx(a), row)
      {view, _} = mount_athanor(conn, "/mcp-servers", a)
      edit!(view, "filtered")
      {:ok, _} = Arca.ConnectionStorage.delete(ctx(a), row.name)
      {:ok, new} = Arca.ConnectionStorage.insert(ctx(a), %{row | tool_patterns: ["fetch"]})
      assert old.id != new.id and old.epoch == new.epoch
      send(view.pid, Cyfr.Bus.ProgramRows.new(ctx(a), :changed))
      render(view)

      if has_element?(view, "form[id^=edit-connection-]") do
        view
        |> typed_form("form[id^=edit-connection-]", %{"tool_patterns" => ""})
        |> render_submit()

        answered(view)
      end

      {:ok, saved} = Arca.ConnectionStorage.get(ctx(a), row.name)
      assert {saved.id == new.id, saved.tool_patterns} == {true, ["fetch"]}
    end
  end

  # A server's words for a failed test reach the person once, treated as
  # another party's and carried on a line of their own.
  test "a connection's test carries the server's words treated", %{conn: conn, athanor: a} do
    stub = HTTPStub.open()
    words = "Peer declined.\rReason: " <> String.duplicate("x", 3000)

    HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => Jason.decode!(body)["id"],
          "error" => %{"code" => -32001, "message" => words}
        })
      )
    end)

    {:ok, _} =
      Arca.ConnectionStorage.insert(ctx(a), %{
        cap: 0,
        name: "review",
        url: "http://127.0.0.1:#{stub.port}/mcp"
      })

    stop_on_exit(a, ["review"])
    {view, _} = mount_athanor(conn, "/mcp-servers", a)
    settings!(view, "review")
    render_click(view, "test", %{"name" => "review"})
    answered(view)
    sentence = said(view, "error")
    assert {_cyfr, said} = Prima.Refusal.words(sentence)
    assert said =~ "Peer declined"
    refute sentence =~ "\r"
    assert byte_size(said) <= byte_size(Prima.Sanitizer.foreign(String.duplicate("x", 3000)))
  end

  defp connection!(athanor) do
    {:ok, row} =
      Arca.ConnectionStorage.insert(ctx(athanor), %{
        cap: 0,
        name: "relay",
        url: "https://127.0.0.1:9/mcp",
        enabled: false
      })

    row
  end

  describe "one form at a time" do
    test "a row's Edit opened closes Add, and Add opened closes the Edit, each with its own " <>
           "words and refusal",
         %{conn: conn, athanor: athanor} do
      connection!(athanor)
      {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)

      view |> element(~s(button[data-test="add-mcp-server"])) |> render_click()
      view |> form("form#add-mcp-server", %{"name" => "typed", "target" => ""}) |> render_submit()
      assert has_element?(view, "form#add-mcp-server #mcp-target-refusal")

      # The Edit opens alone: Add is gone, and the header offers no other.
      edit!(view, "relay")
      assert has_element?(view, "form[id^=edit-connection-]")
      refute has_element?(view, "form#add-mcp-server")
      refute has_element?(view, ~s(button[data-test="add-mcp-server"]))
      refute has_element?(view, "form[id^=edit-connection-] [role=alert]")

      # A line that is no header is refused under Headers, tied to the
      # box, with nothing under the whole form; it goes as the box changes.
      view
      |> typed_form("form[id^=edit-connection-]", %{"headers" => "no colon"})
      |> render_submit()

      answered(view)

      assert has_element?(
               view,
               "form[id^=edit-connection-] #edit-connection-headers-refusal[role=alert]",
               "Each header line is Name: value"
             )

      assert has_element?(
               view,
               ~s(#edit-connection-headers[aria-describedby="edit-connection-headers-refusal"])
             )

      refute has_element?(view, "#mcp-edit-refusal")
      refute has_element?(view, "form[id^=edit-connection-][aria-describedby]")

      view
      |> typed_form("form[id^=edit-connection-]", %{"headers" => "X-One: 1"})
      |> render_change(%{"_target" => ["headers"]})

      refute has_element?(view, "form[id^=edit-connection-] [role=alert]")

      view
      |> typed_form("form[id^=edit-connection-]", %{"headers" => "no colon"})
      |> render_submit()

      answered(view)
      assert has_element?(view, "#edit-connection-headers-refusal")

      # Add opened closes the Edit, and holds nothing of either form.
      render_click(view, "toggle_add", %{})
      refute has_element?(view, "form[id^=edit-connection-]")
      assert has_element?(view, ~s(form#add-mcp-server input[name="name"]))
      refute has_element?(view, ~s(form#add-mcp-server input[name="name"][value="typed"]))
      refute has_element?(view, "form#add-mcp-server [role=alert]")

      # The Edit opened again shows the row as it is kept, its refusal gone.
      view |> element(~s(button[data-test="edit"])) |> render_click()
      refute has_element?(view, "form#add-mcp-server")
      refute has_element?(view, "form[id^=edit-connection-] [role=alert]")
      refute render(view) =~ "no colon"

      view |> element(~s(form[id^=edit-connection-] [data-test="edit-cancel"])) |> render_click()
      assert has_element?(view, ~s(button[data-test="add-mcp-server"]))
    end

    test "a corrected field loses its refusal as it is typed", %{conn: conn, athanor: athanor} do
      connection!(athanor)
      {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)

      view |> element(~s(button[data-test="add-mcp-server"])) |> render_click()
      view |> form("form#add-mcp-server", %{"name" => "", "target" => ""}) |> render_submit()
      assert has_element?(view, "#mcp-name-refusal")
      assert has_element?(view, "#mcp-target-refusal")

      # The name given: its refusal goes, the address's stays.
      view |> form("form#add-mcp-server", %{"name" => "notion"}) |> render_change()
      refute has_element?(view, "#mcp-name-refusal")
      assert has_element?(view, "#mcp-target-refusal")

      view |> form("form#add-mcp-server", %{"target" => "npx -y x"}) |> render_change()
      refute has_element?(view, "form#add-mcp-server [role=alert]")
      assert has_element?(view, ~s(form#add-mcp-server input[name="name"][value="notion"]))

      # An Edit's refusal goes as a field changes, what was typed kept.
      edit!(view, "relay")

      view
      |> typed_form("form[id^=edit-connection-]", %{"timeout_ms" => "soon"})
      |> render_submit()

      assert has_element?(view, "#reach-timeout-refusal[role=alert]")

      view
      |> typed_form("form[id^=edit-connection-]", %{"timeout_ms" => "2000"})
      |> render_change()

      refute has_element?(view, "form[id^=edit-connection-] [role=alert]")

      assert has_element?(
               view,
               ~s(form[id^=edit-connection-] input[name="timeout_ms"][value="2000"])
             )
    end
  end

  # Every label names its control (`for=`), in Add, in an Edit and in the
  # reach fields a program's form shares.
  test "every label is tied to its control", %{conn: conn, athanor: athanor} do
    source =
      Prima.Test.SourceTree.read(
        Path.join(__DIR__, "../../../lib/prism_web/live/mcp_servers_live.ex")
      )

    # No label is written by hand: a field's is the shared field's, a tick
    # box's the shared tick row's.
    assert Regex.scan(~r/<label\b[^>]*>/s, source) == []
    assert source =~ ~s(<.tick_field)

    connection!(athanor)
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
    edit!(view, "relay")

    for {id, words} <- [
          {"edit-connection-url", "Address"},
          {"edit-connection-headers", "Headers (Name: value per line)"},
          {"reach-console", "Its tools may be called from the command line"},
          {"reach-tool-patterns", "Tools it offers"},
          {"reach-timeout", "Timeout"}
        ] do
      assert has_element?(view, ~s(form[id^=edit-connection-] label[for="#{id}"]), words)
      assert has_element?(view, ~s(form[id^=edit-connection-] ##{id}))
    end
  end

  # A row's call is work of the CYFR's opening (`PrismWeb.Ops.run_to_end/2`).
  # One the opening does not admit, as when it closes, or its registry is
  # gone with its tree, runs nothing and answers a refusal: the page ends
  # the wait and says it in the row pressed.
  test "a call the CYFR's opening does not admit ends the wait and is said in the row",
       %{conn: conn, athanor: athanor} do
    connection!(athanor)
    instance = Arca.Test.SuiteBoot.instance()
    {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)

    on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
    assert {:ok, _out} = Cyfr.Instances.Gate.begin_close(instance)

    render_click(view, "test", %{"name" => "relay"})
    answered(view)

    refute has_element?(view, ~s([data-test="mcp-working"]))
    assert answered_in(view) == "relay"

    assert has_element?(
             view,
             ~s(tr[data-answer="relay"] [role="alert"]),
             "This CYFR is resting. Try again in a moment."
           )
  end
end
