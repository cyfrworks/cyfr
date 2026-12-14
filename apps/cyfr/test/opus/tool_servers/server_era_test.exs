# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ToolServers.ServerEraTest do
  @moduledoc """
  CYFR is a client as well as a server, and the ecosystem it talks to is mixed.

  The fallback exists for third-party servers on the older revision — the
  bundled backends role (`cyfr-locus role backends`) speaks the current one
  inbound, so the default deployment never takes it.

  What has to hold is that the fallback triggers on the right signal. A modern
  server also answers `4xx` — for an unsupported version, a missing capability,
  a header mismatch — and treating those as "this peer is old" would downgrade a
  current server on a recoverable error and keep it downgraded, since the era is
  cached.
  """
  use ExUnit.Case, async: false

  alias Cyfr.Test.HTTPStub
  alias Opus.ToolServers.Server
  alias Prima.MCP.Protocol

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    stub = HTTPStub.open()
    {:ok, stub: stub, url: "http://127.0.0.1:#{stub.port}/mcp"}
  end

  # Connection is lazy — the first request for tools is what triggers it, so
  # that is also what exercises era negotiation.
  defp connect(url, name) do
    config = [
      name: name,
      url: url,
      instance: Arca.Test.SuiteBoot.instance(),
      athanor_id: "ath_test"
    ]

    pid = start_supervised!({Server, config}, id: name)
    result = GenServer.call(pid, :get_tools, 5_000)
    {pid, result}
  end

  defp read_body(conn) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    {Jason.decode!(body), conn}
  end

  # Twelve whitespace chunks 75 ms apart, then the payload: each chunk lands
  # well inside a 300 ms receive timeout, the whole reply well outside it.
  defp trickle(conn, payload) do
    conn =
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_chunked(200)

    conn =
      Enum.reduce(1..12, conn, fn _, conn ->
        # sleep-ok: the stub's 75 ms between chunks, each inside the 300 ms receive timeout under
        # test
        Process.sleep(75)

        case Plug.Conn.chunk(conn, " ") do
          {:ok, conn} -> conn
          {:error, _closed} -> conn
        end
      end)

    _ = Plug.Conn.chunk(conn, Jason.encode!(payload))
    conn
  end

  defp json(conn, payload) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(200, Jason.encode!(payload))
  end

  # A current peer's `server/discover` answer stating `capabilities`.
  defp discovered(conn, body, capabilities),
    do:
      json(conn, %{
        "jsonrpc" => "2.0",
        "id" => body["id"],
        "result" => %{"supportedVersions" => [Protocol.version()], "capabilities" => capabilities}
      })

  describe "a modern peer" do
    test "is used directly, with no handshake at all", %{stub: stub, url: url} do
      methods = :counters.new(1, [])
      test_pid = self()

      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)
        send(test_pid, {:method, body["method"], Plug.Conn.get_req_header(conn, "mcp-method")})
        :counters.add(methods, 1, 1)

        if body["method"] == "server/discover",
          do: discovered(conn, body, %{"tools" => %{}}),
          else:
            json(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => %{"tools" => []}})
      end)

      {pid, {:ok, _tools}} = connect(url, "modern-peer")
      assert %{status: :ready} = GenServer.call(pid, :status, 5_000)

      # Discovery, then the tools it declares — no initialize, no initialized.
      assert :counters.get(methods, 1) == 2
      assert_received {:method, "server/discover", ["server/discover"]}
      assert_received {:method, "tools/list", ["tools/list"]}
    end

    # What a server offers is what it declares: one with no tools connects
    # and is never asked for them, and what it does declare is kept.
    test "a peer that declares no tools connects and is never asked for them",
         %{stub: stub, url: url} do
      test_pid = self()

      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)
        send(test_pid, {:method, body["method"]})
        discovered(conn, body, %{"resources" => %{}, "prompts" => %{}})
      end)

      {pid, {:ok, []}} = connect(url, "toolless-peer")
      assert %{status: :ready} = GenServer.call(pid, :status, 5_000)

      assert {:ok, %{tools: [], declared: [:prompts, :resources]}} =
               Server.offerings(Arca.Test.SuiteBoot.instance(), "toolless-peer", "ath_test")

      assert_received {:method, "server/discover"}
      refute_received {:method, _other}
    end

    test "a peer that answers discovery as a legacy one is initialized", %{stub: stub, url: url} do
      test_pid = self()

      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)
        send(test_pid, {:method, body["method"]})

        case body["method"] do
          "server/discover" ->
            json(conn, %{
              "jsonrpc" => "2.0",
              "id" => body["id"],
              "error" => %{"code" => -32601, "message" => "Method not found"}
            })

          "initialize" ->
            json(conn, %{
              "jsonrpc" => "2.0",
              "id" => body["id"],
              "result" => %{"capabilities" => %{"tools" => %{}}}
            })

          "notifications/initialized" ->
            Plug.Conn.resp(conn, 202, "")

          "tools/list" ->
            json(conn, %{
              "jsonrpc" => "2.0",
              "id" => body["id"],
              "result" => %{"tools" => [%{"name" => "echo"}]}
            })
        end
      end)

      {_pid, {:ok, [%{"name" => "echo"}]}} = connect(url, "unknown-method-peer")

      for method <- ~w(server/discover initialize notifications/initialized tools/list),
          do: assert_received({:method, ^method})
    end

    test "every request carries the per-request metadata", %{stub: stub, url: url} do
      test_pid = self()

      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)
        send(test_pid, {:request, body, Plug.Conn.get_req_header(conn, "mcp-protocol-version")})
        json(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => %{"tools" => []}})
      end)

      {pid, {:ok, _tools}} = connect(url, "meta-peer")
      assert %{status: :ready} = GenServer.call(pid, :status, 5_000)

      assert_received {:request, body, [version_header]}
      meta = body["params"]["_meta"]

      assert meta[Protocol.meta_protocol_version_key()] == Protocol.version()
      assert is_map(meta[Protocol.meta_client_capabilities_key()])
      # Header and body must agree or a conforming peer refuses the request.
      assert version_header == meta[Protocol.meta_protocol_version_key()]
    end

    test "a paged listing is followed to its last page", %{stub: stub, url: url} do
      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)

        result =
          case {body["method"], body["params"]["cursor"]} do
            {"server/discover", _cursor} ->
              %{"capabilities" => %{"tools" => %{}}}

            {"tools/list", nil} ->
              %{"tools" => [%{"name" => "first"}], "nextCursor" => "page-two"}

            {"tools/list", "page-two"} ->
              %{"tools" => [%{"name" => "second"}], "nextCursor" => "page-three"}

            {"tools/list", "page-three"} ->
              %{"tools" => [%{"name" => "third"}]}
          end

        json(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
      end)

      {_pid, {:ok, tools}} = connect(url, "paging-peer")
      assert Enum.map(tools, & &1["name"]) == ["first", "second", "third"]
    end

    test "a listing that never ends fails the connect", %{stub: stub, url: url} do
      pages = :counters.new(1, [])

      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)

        if body["method"] == "server/discover" do
          discovered(conn, body, %{"tools" => %{}})
        else
          :counters.add(pages, 1, 1)
          page = %{"tools" => [%{"name" => "t#{body["id"]}"}], "nextCursor" => "more"}
          json(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => page})
        end
      end)

      {pid, {:error, reason}} = connect(url, "endless-peer")
      assert reason =~ "listed more than 20 pages of tools"
      assert :counters.get(pages, 1) == 20
      assert %{status: :error, tool_count: 0} = GenServer.call(pid, :status, 5_000)
    end

    test "a listing trickled past its deadline fails the connect", %{stub: stub, url: url} do
      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)

        if body["method"] == "server/discover",
          do: discovered(conn, body, %{"tools" => %{}}),
          else:
            trickle(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => %{"tools" => []}})
      end)

      config = [
        name: "trickled-list-peer",
        url: url,
        instance: Arca.Test.SuiteBoot.instance(),
        athanor_id: "ath_test",
        timeout_ms: 300
      ]

      pid = start_supervised!({Server, config})

      assert {:error, reason} = GenServer.call(pid, :get_tools, 10_000)
      assert reason =~ "did not finish listing its tools within 300 ms"
      HTTPStub.pass(stub)
    end

    # The handshake limit is the server's timeout where that is shorter, so
    # a one-second timeout puts the whole listing under one second.
    test "a slow listing fails at the deadline, not at the page bound",
         %{stub: stub, url: url} do
      pages = :counters.new(1, [])

      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)

        if body["method"] == "server/discover" do
          discovered(conn, body, %{"tools" => %{}})
        else
          :counters.add(pages, 1, 1)
          # sleep-ok: the stub's 300 ms per page, so the listing outlasts its one-second deadline
          # under test
          Process.sleep(300)
          page = %{"tools" => [%{"name" => "t#{body["id"]}"}], "nextCursor" => "more"}
          json(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => page})
        end
      end)

      config = [
        name: "slow-peer",
        url: url,
        instance: Arca.Test.SuiteBoot.instance(),
        athanor_id: "ath_test",
        timeout_ms: 1_000
      ]

      pid = start_supervised!({Server, config})

      assert {:error, reason} = GenServer.call(pid, :get_tools, 10_000)
      assert reason =~ "did not finish listing its tools within 1000 ms"
      assert :counters.get(pages, 1) < 20
      assert %{status: :error, tool_count: 0} = GenServer.call(pid, :status, 5_000)
      HTTPStub.pass(stub)
    end
  end

  describe "a legacy peer" do
    # A stateful peer on the older revision, as the common servers are: it
    # issues a session at `initialize` and answers any later request that
    # does not carry it 400.
    # `:issue` is the session it issues, `:require` the one it then
    # requires (the issued one unless the client is configured with its
    # own) and `:answer` answers everything after the handshake.
    defp legacy_peer(stub, test_pid, opts \\ []) do
      issued = Keyword.get(opts, :issue, "peer-session")
      required = Keyword.get(opts, :require, issued)
      answer = Keyword.get(opts, :answer, &answer_listing/2)

      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)
        session = Plug.Conn.get_req_header(conn, "mcp-session-id")
        send(test_pid, {:method, body["method"], session})

        modern? = get_in(body, ["params", "_meta"]) != nil

        case body["method"] do
          # No JSON-RPC error body: the shape a pre-2026 server produces for a
          # request it cannot parse.
          "server/discover" when modern? ->
            Plug.Conn.resp(conn, 400, "Bad Request")

          "initialize" ->
            conn
            |> Plug.Conn.put_resp_header("mcp-session-id", issued)
            |> json(%{
              "jsonrpc" => "2.0",
              "id" => body["id"],
              "result" => %{
                "capabilities" => %{"tools" => %{}},
                "serverInfo" => %{"name" => "old", "version" => "1"}
              }
            })

          _method when session != [required] ->
            Plug.Conn.resp(conn, 400, "Bad Request: No valid session ID provided")

          "notifications/initialized" ->
            Plug.Conn.resp(conn, 202, "")

          _method ->
            answer.(conn, body)
        end
      end)
    end

    defp refuse_echoing_session(conn, body) do
      [session] = Plug.Conn.get_req_header(conn, "mcp-session-id")

      json(conn, %{
        "jsonrpc" => "2.0",
        "id" => body["id"],
        "error" => %{"code" => -32000, "message" => "session rejected: #{session}"}
      })
    end

    defp answer_listing(conn, %{"method" => "tools/list"} = body),
      do:
        json(conn, %{
          "jsonrpc" => "2.0",
          "id" => body["id"],
          "result" => %{"tools" => [%{"name" => "echo"}]}
        })

    defp answer_listing(conn, %{"method" => "tools/call"} = body),
      do: json(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => %{"echo" => true}})

    test "falls back to the handshake after a bare 4xx", %{stub: stub, url: url} do
      legacy_peer(stub, self())

      {pid, {:ok, _tools}} = connect(url, "legacy-peer")

      assert %{status: :ready, server_info: %{"name" => "old"}} =
               GenServer.call(pid, :status, 5_000)

      assert_received {:method, "server/discover", []}
      assert_received {:method, "initialize", []}
    end

    test "a legacy peer that declares no tools connects and is never asked for them",
         %{stub: stub, url: url} do
      test_pid = self()

      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)
        send(test_pid, {:method, body["method"], []})

        case body["method"] do
          "server/discover" ->
            Plug.Conn.resp(conn, 400, "Bad Request")

          "initialize" ->
            json(conn, %{
              "jsonrpc" => "2.0",
              "id" => body["id"],
              "result" => %{"capabilities" => %{"resources" => %{}}}
            })

          "notifications/initialized" ->
            Plug.Conn.resp(conn, 202, "")
        end
      end)

      {pid, {:ok, []}} = connect(url, "toolless-legacy-peer")
      assert %{status: :ready} = GenServer.call(pid, :status, 5_000)

      assert {:ok, %{tools: [], declared: [:resources]}} =
               Server.offerings(
                 Arca.Test.SuiteBoot.instance(),
                 "toolless-legacy-peer",
                 "ath_test"
               )

      for method <- ~w(server/discover initialize notifications/initialized),
          do: assert_received({:method, ^method, []})

      refute_received {:method, _other, _session}
    end

    test "every request after initialize carries the session it issued",
         %{stub: stub, url: url} do
      legacy_peer(stub, self())

      {pid, {:ok, [%{"name" => "echo"}]}} = connect(url, "session-peer")
      assert {:ok, %{"echo" => true}} = Server.call_tool(pid, "echo", %{})

      assert_received {:method, "initialize", []}
      assert_received {:method, "notifications/initialized", ["peer-session"]}
      assert_received {:method, "tools/list", ["peer-session"]}
      assert_received {:method, "tools/call", ["peer-session"]}
    end

    test "the session a peer echoes in a refusal stays out of the log", %{stub: stub, url: url} do
      legacy_peer(stub, self(), answer: &refuse_echoing_session/2)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {_pid, {:error, reason}} = connect(url, "session-echo-peer")
          refute reason =~ "peer-session"
        end)

      assert log =~ "Failed to initialize session-echo-peer"
      refute log =~ "peer-session"
    end

    test "the session stays out of the process's status", %{stub: stub, url: url} do
      legacy_peer(stub, self())

      {pid, {:ok, _tools}} = connect(url, "session-status-peer")
      refute inspect(:sys.get_status(pid), limit: :infinity) =~ "peer-session"
      refute inspect(:sys.get_state(pid), limit: :infinity) =~ "peer-session"
    end

    # Masking leaves out values shorter than eight bytes, so an id that
    # short could not be kept out of the log: it is not kept at all.
    test "a session id too short to mask fails the connect", %{stub: stub, url: url} do
      legacy_peer(stub, self(), issue: "Sess123", answer: &refuse_echoing_session/2)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {_pid, {:error, reason}} = connect(url, "short-session-peer")
          assert reason =~ "issued a session id too short to keep"
        end)

      refute log =~ "Sess123"
      refute_received {:method, "notifications/initialized", _session}
    end

    test "a session id that is not visible ASCII fails the connect", %{stub: stub, url: url} do
      legacy_peer(stub, self(), issue: "peer session")

      assert {_pid, {:error, reason}} = connect(url, "spaced-session-peer")
      assert reason =~ "issued a session id that is not visible ASCII"
    end

    test "a configured session header wins over the issued one", %{stub: stub, url: url} do
      legacy_peer(stub, self(), require: "configured-session")

      config = [
        name: "configured-session-peer",
        url: url,
        instance: Arca.Test.SuiteBoot.instance(),
        athanor_id: "ath_test",
        headers: %{"Mcp-Session-Id" => "configured-session"}
      ]

      pid = start_supervised!({Server, config})
      assert {:ok, [%{"name" => "echo"}]} = GenServer.call(pid, :get_tools, 5_000)

      assert_received {:method, "initialize", ["configured-session"]}
      assert_received {:method, "notifications/initialized", ["configured-session"]}
      assert_received {:method, "tools/list", ["configured-session"]}
    end

    test "a reconnect does not send the session issued before it", %{stub: stub, url: url} do
      legacy_peer(stub, self())

      {pid, {:ok, _tools}} = connect(url, "reconnecting-peer")
      assert_handshake()

      assert {:ok, :ready} = GenServer.call(pid, :reinitialize, 5_000)
      assert_handshake()
    end

    # The probe and initialize carry no session; everything after carries
    # the one initialize issued.
    defp assert_handshake do
      assert_received {:method, "server/discover", []}
      assert_received {:method, "initialize", []}
      assert_received {:method, "notifications/initialized", ["peer-session"]}
      assert_received {:method, "tools/list", ["peer-session"]}
    end

    # A configured header resolved from the vault stays its own: the issued
    # id does not replace it on the wire or in the masking.
    test "a vault session header echoed by the peer stays masked", %{stub: stub, url: url} do
      ctx = Sanctum.TestContext.local()
      secret = "configured-vault-session-secret"

      assert {:ok, _entry} =
               Sanctum.TestContext.create_vault(ctx, %{
                 name: "era-session-header",
                 kind: "api_key",
                 fields: %{"value" => secret},
                 destination: %{"hosts" => ["127.0.0.1"], "scheme" => "http", "port" => stub.port}
               })

      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)
        session = Plug.Conn.get_req_header(conn, "mcp-session-id")

        cond do
          get_in(body, ["params", "_meta"]) != nil ->
            Plug.Conn.resp(conn, 400, "Bad Request")

          session != [secret] ->
            Plug.Conn.resp(conn, 400, "Bad Request: No valid session ID provided")

          body["method"] == "initialize" ->
            conn
            |> Plug.Conn.put_resp_header("mcp-session-id", "issued-session")
            |> json(%{
              "jsonrpc" => "2.0",
              "id" => body["id"],
              "result" => %{"serverInfo" => %{"name" => "peer", "version" => secret}}
            })

          body["method"] == "notifications/initialized" ->
            Plug.Conn.resp(conn, 202, "")

          true ->
            json(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => %{"tools" => []}})
        end
      end)

      config = [
        name: "vault-session-peer",
        url: url,
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        headers: %{"mcp-session-id" => "vault:era-session-header"}
      ]

      pid = start_supervised!({Server, config})
      assert {:ok, []} = GenServer.call(pid, :get_tools, 5_000)

      status = GenServer.call(pid, :status, 5_000)
      assert status.server_info["version"] == "[REDACTED]"
      refute inspect(status) =~ secret
    end

    # A trickling peer holds initialize as it could a listing: each chunk
    # restarts the wait for the next.
    test "a trickled initialize fails at the request's timeout", %{stub: stub, url: url} do
      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)

        if get_in(body, ["params", "_meta"]),
          do: Plug.Conn.resp(conn, 400, "Bad Request"),
          else: trickle(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => %{}})
      end)

      config = [
        name: "trickled-init-peer",
        url: url,
        instance: Arca.Test.SuiteBoot.instance(),
        athanor_id: "ath_test",
        timeout_ms: 300
      ]

      pid = start_supervised!({Server, config})

      assert {:error, _reason} = GenServer.call(pid, :get_tools, 10_000)
      assert %{status: :error} = GenServer.call(pid, :status, 5_000)
      HTTPStub.pass(stub)
    end
  end

  describe "a server's resources and prompts" do
    @offers %{"resources" => %{}, "prompts" => %{}}

    # A peer of `era` declaring resources and prompts and no tools: its
    # resources over two pages, a template, a read of any uri, a prompt and
    # its get. Each request is told to the test with its `mcp-name` header.
    defp offering_peer(stub, test_pid, era) do
      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)
        named = Plug.Conn.get_req_header(conn, "mcp-name")
        send(test_pid, {:asked, body["method"], named})

        case {era, body["method"]} do
          {:legacy, "server/discover"} -> Plug.Conn.resp(conn, 400, "Bad Request")
          {:legacy, "initialize"} -> answered(conn, body, %{"capabilities" => @offers})
          {:legacy, "notifications/initialized"} -> Plug.Conn.resp(conn, 202, "")
          {:modern, "server/discover"} -> discovered(conn, body, @offers)
          {_era, method} -> answered(conn, body, offered(method, body["params"]))
        end
      end)
    end

    defp answered(conn, body, result),
      do: json(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})

    defp offered("resources/list", %{"cursor" => "two"}),
      do: %{"resources" => [%{"uri" => "file:///b", "name" => "b"}]}

    defp offered("resources/list", _params),
      do: %{"resources" => [%{"uri" => "file:///a", "name" => "a"}], "nextCursor" => "two"}

    defp offered("resources/templates/list", _params),
      do: %{"resourceTemplates" => [%{"uriTemplate" => "file:///{path}", "name" => "file"}]}

    defp offered("resources/read", %{"uri" => uri}),
      do: %{"contents" => [%{"uri" => uri, "mimeType" => "text/plain", "text" => "read " <> uri}]}

    defp offered("prompts/list", _params), do: %{"prompts" => [%{"name" => "greet"}]}

    defp offered("prompts/get", %{"name" => name, "arguments" => arguments}),
      do: %{
        "messages" => [
          %{
            "role" => "user",
            "content" => %{"type" => "text", "text" => "#{name} #{arguments["who"]}"}
          }
        ]
      }

    for era <- [:modern, :legacy] do
      test "a #{era} peer's are listed, each list to its last page, read and got",
           %{stub: stub, url: url} do
        offering_peer(stub, self(), unquote(era))
        {pid, {:ok, []}} = connect(url, "offering-#{unquote(era)}-peer")

        assert Server.offering(pid, {:resources, :list}) ==
                 {:ok,
                  %{
                    "resources" => [
                      %{"uri" => "file:///a", "name" => "a"},
                      %{"uri" => "file:///b", "name" => "b"}
                    ],
                    "resourceTemplates" => [
                      %{"uriTemplate" => "file:///{path}", "name" => "file"}
                    ]
                  }}

        assert Server.offering(pid, {:resources, :read, "file:///a"}) ==
                 {:ok, offered("resources/read", %{"uri" => "file:///a"})}

        assert Server.offering(pid, {:prompts, :list}) == {:ok, offered("prompts/list", %{})}

        assert Server.offering(pid, {:prompts, :get, "greet", %{"who" => "me"}}) ==
                 {:ok,
                  offered("prompts/get", %{"name" => "greet", "arguments" => %{"who" => "me"}})}

        refute_received {:asked, "tools/list", _named}

        if unquote(era) == :modern do
          # Never initialized, and a read and a get name their subjects as
          # the revision asks.
          refute_received {:asked, "initialize", _named}
          assert_received {:asked, "resources/read", ["file:///a"]}
          assert_received {:asked, "prompts/get", ["greet"]}
        end
      end
    end

    test "a peer that declares neither is never asked for them", %{stub: stub, url: url} do
      test_pid = self()

      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)
        send(test_pid, {:asked, body["method"], []})

        if body["method"] == "server/discover",
          do: discovered(conn, body, %{"tools" => %{}}),
          else:
            json(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => %{"tools" => []}})
      end)

      {pid, {:ok, []}} = connect(url, "tools-only-peer")

      for {asked, offering} <- [
            {{:resources, :list}, "resources"},
            {{:prompts, :list}, "prompts"}
          ] do
        assert {:error, {:invalid_argument, sentence}} = Server.offering(pid, asked)
        assert sentence =~ "declares no #{offering}"
      end

      refute_received {:asked, "resources/" <> _, _named}
      refute_received {:asked, "prompts/" <> _, _named}
    end

    # A server that lists resources and has no handler for their templates
    # answers the templates' list -32601: no templates, not no resources.
    test "a templates' list answered as an unknown method is an empty one",
         %{stub: stub, url: url} do
      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)

        case body["method"] do
          "server/discover" ->
            discovered(conn, body, %{"resources" => %{}})

          "resources/list" ->
            answered(conn, body, %{"resources" => [%{"uri" => "file:///a", "name" => "a"}]})

          "resources/templates/list" ->
            json(conn, %{
              "jsonrpc" => "2.0",
              "id" => body["id"],
              "error" => %{"code" => -32601, "message" => "Method not found"}
            })
        end
      end)

      {pid, {:ok, []}} = connect(url, "templateless-peer")

      assert Server.offering(pid, {:resources, :list}) ==
               {:ok,
                %{
                  "resources" => [%{"uri" => "file:///a", "name" => "a"}],
                  "resourceTemplates" => []
                }}
    end

    test "a listing of resources past 20 pages is refused in its sentence", %{
      stub: stub,
      url: url
    } do
      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)

        if body["method"] == "server/discover",
          do: discovered(conn, body, %{"resources" => %{}}),
          else:
            answered(conn, body, %{
              "resources" => [%{"uri" => "file:///#{body["id"]}"}],
              "nextCursor" => "more"
            })
      end)

      {pid, {:ok, []}} = connect(url, "endless-resources-peer")
      assert {:error, reason} = Server.offering(pid, {:resources, :list})
      assert reason =~ "listed more than 20 pages of resources"
    end
  end

  describe "a modern peer having a bad day is not mistaken for a legacy one" do
    # The era is cached, so a wrong call here downgrades a current server for the
    # life of the connection — on an error that says "retry differently".
    test "a JSON-RPC error in a 4xx body means modern, not old", %{stub: stub, url: url} do
      test_pid = self()

      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)
        send(test_pid, {:method, body["method"]})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          400,
          Jason.encode!(%{
            "jsonrpc" => "2.0",
            "id" => body["id"],
            "error" => %{"code" => -32022, "message" => "Unsupported protocol version"}
          })
        )
      end)

      {pid, {:error, _reason}} = connect(url, "grumpy-modern-peer")
      assert %{status: :error} = GenServer.call(pid, :status, 5_000)

      # It never tried the handshake: the body identified a current server.
      assert_received {:method, "server/discover"}
      refute_received {:method, "initialize"}
    end
  end

  describe "a reply is this request's response or it is refused" do
    # The reply is read through the codec: a peer's own request is never the
    # answer to this one, a response carrying both result and error is not
    # decidable, and an answer to another id belongs to another call. Each
    # is refused with one sentence of this node's, never the body's.
    defp answering(stub, reply) do
      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)
        json(conn, reply.(body["id"]))
      end)
    end

    test "a request carrying this request's id is not its response", %{stub: stub, url: url} do
      answering(stub, fn id ->
        %{"jsonrpc" => "2.0", "id" => id, "method" => "sampling/createMessage", "params" => %{}}
      end)

      {pid, {:error, reason}} = connect(url, "asking-peer")
      assert reason =~ "not the response to this request"
      assert %{status: :error, tool_count: 0} = GenServer.call(pid, :status, 5_000)
    end

    test "a response carrying both result and error is refused", %{stub: stub, url: url} do
      answering(stub, fn id ->
        %{
          "jsonrpc" => "2.0",
          "id" => id,
          "result" => %{"tools" => [%{"name" => "t"}]},
          "error" => %{"code" => -32603, "message" => "secret-diagnostic"}
        }
      end)

      {pid, {:error, reason}} = connect(url, "both-peer")
      assert reason =~ "not the response to this request"
      refute reason =~ "secret-diagnostic"
      assert %{status: :error, tool_count: 0} = GenServer.call(pid, :status, 5_000)
    end

    test "an answer to another id is not this request's", %{stub: stub, url: url} do
      answering(stub, fn id ->
        %{"jsonrpc" => "2.0", "id" => "not-#{id}", "result" => %{"tools" => []}}
      end)

      {_pid, {:error, reason}} = connect(url, "other-id-peer")
      assert reason =~ "not the response to this request"
    end

    test "an error response with a null id is refused", %{stub: stub, url: url} do
      answering(stub, fn _id ->
        %{"jsonrpc" => "2.0", "id" => nil, "error" => %{"code" => -32603, "message" => "x"}}
      end)

      {_pid, {:error, reason}} = connect(url, "null-id-peer")
      assert reason =~ "not the response to this request"
    end
  end

  # A tool's `x-mcp-header` asks a client to mirror that argument's value
  # into `Mcp-Param-<name>` on `tools/call`, encoded as the other mirrored
  # headers are; the older era has no such headers.
  describe "the arguments a server asks to have mirrored" do
    @mirrored %{
      "name" => "search",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "region" => %{"type" => "string", "x-mcp-header" => "Region"},
          "count" => %{"type" => "integer", "x-mcp-header" => "Count"},
          "tag" => %{"type" => "string", "x-mcp-header" => "Tag"},
          "note" => %{"type" => "string", "x-mcp-header" => "Note"},
          "query" => %{"type" => "string"}
        }
      }
    }

    @arguments %{"region" => "Zürich", "count" => 3, "tag" => nil, "query" => "lakes"}

    # A tool `search` of these properties.
    defp search(properties),
      do: %{
        "name" => "search",
        "inputSchema" => %{"type" => "object", "properties" => properties}
      }

    # A peer of `era` listing `listing`, which sends the test the
    # `mcp-param-*` headers each `tools/call` carries, and then all its
    # headers.
    defp mirroring_peer(stub, test_pid, era, listing \\ [@mirrored]) do
      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {body, conn} = read_body(conn)

        case {era, body["method"]} do
          {:modern, "server/discover"} ->
            discovered(conn, body, %{"tools" => %{}})

          {:legacy, "server/discover"} ->
            Plug.Conn.resp(conn, 400, "Bad Request")

          {:legacy, "initialize"} ->
            json(conn, %{
              "jsonrpc" => "2.0",
              "id" => body["id"],
              "result" => %{"capabilities" => %{"tools" => %{}}}
            })

          {:legacy, "notifications/initialized"} ->
            Plug.Conn.resp(conn, 202, "")

          {_era, "tools/list"} ->
            json(conn, %{
              "jsonrpc" => "2.0",
              "id" => body["id"],
              "result" => %{"tools" => listing}
            })

          {_era, "tools/call"} ->
            mirrored =
              for {name, value} <- conn.req_headers,
                  String.starts_with?(name, Protocol.param_header_prefix()),
                  do: {name, value}

            send(test_pid, {:mirrored, Enum.sort(mirrored)})
            send(test_pid, {:call_headers, Map.new(conn.req_headers)})
            json(conn, %{"jsonrpc" => "2.0", "id" => body["id"], "result" => %{"found" => 1}})
        end
      end)
    end

    test "a modern peer receives each marked argument the call carries, and none it leaves out " <>
           "or sends as null",
         %{stub: stub, url: url} do
      mirroring_peer(stub, self(), :modern)

      {pid, {:ok, [%{"name" => "search"}]}} = connect(url, "mirroring-peer")
      assert {:ok, %{"found" => 1}} = Server.call_tool(pid, "search", @arguments)

      assert_received {:mirrored, mirrored}

      assert mirrored == [
               {"mcp-param-count", "3"},
               {"mcp-param-region", Protocol.encode_header_value("Zürich")}
             ]

      assert Protocol.encode_header_value("Zürich") =~ "=?base64?"
    end

    test "a peer of the older era receives no mirrored argument", %{stub: stub, url: url} do
      mirroring_peer(stub, self(), :legacy)

      {pid, {:ok, [%{"name" => "search"}]}} = connect(url, "mirroring-legacy-peer")
      assert {:ok, %{"found" => 1}} = Server.call_tool(pid, "search", @arguments)

      assert_received {:mirrored, []}
    end

    test "only a string, an integer within the safe range or a boolean is mirrored, and a call " <>
           "whose marked argument is anything else is sent with no header for it",
         %{stub: stub, url: url} do
      marked = fn type, name -> %{"type" => type, "x-mcp-header" => name} end

      tool =
        search(%{
          "region" => marked.("string", "Region"),
          "count" => marked.("integer", "Count"),
          "open" => marked.("boolean", "Open")
        })

      mirroring_peer(stub, self(), :modern, [tool])
      {pid, {:ok, [_tool]}} = connect(url, "mirrored-values-peer")

      for arguments <- [
            %{"region" => [65, 66]},
            %{"region" => %{"code" => "west"}},
            %{"count" => 1.5},
            %{"count" => 9_007_199_254_740_992},
            %{"count" => -9_007_199_254_740_992}
          ] do
        assert {:ok, %{"found" => 1}} = Server.call_tool(pid, "search", arguments)
        assert_received {:mirrored, []}, inspect(arguments)
      end

      arguments = %{"region" => "west", "count" => -9_007_199_254_740_991, "open" => false}
      assert {:ok, %{"found" => 1}} = Server.call_tool(pid, "search", arguments)

      assert_received {:mirrored,
                       [
                         {"mcp-param-count", "-9007199254740991"},
                         {"mcp-param-open", "false"},
                         {"mcp-param-region", "west"}
                       ]}
    end

    test "a marked property nested under properties is mirrored from the value at its path",
         %{stub: stub, url: url} do
      region = %{"type" => "string", "x-mcp-header" => "Region"}

      tool =
        search(%{
          "filter" => %{
            "type" => "object",
            "properties" => %{
              "place" => %{"type" => "object", "properties" => %{"region" => region}}
            }
          }
        })

      mirroring_peer(stub, self(), :modern, [tool])
      {pid, {:ok, [_tool]}} = connect(url, "nested-mirror-peer")

      assert {:ok, _} =
               Server.call_tool(pid, "search", %{"filter" => %{"place" => %{"region" => "west"}}})

      assert_received {:mirrored, [{"mcp-param-region", "west"}]}

      for arguments <- [%{}, %{"filter" => "west"}, %{"filter" => %{"place" => nil}}] do
        assert {:ok, _} = Server.call_tool(pid, "search", arguments)
        assert_received {:mirrored, []}, inspect(arguments)
      end
    end

    # Each schema below marks something MCP does not allow, so its tool's
    # calls mirror nothing: no header is guessed from an invalid mark.
    test "a schema whose marks MCP does not allow mirrors nothing", %{stub: stub, url: url} do
      region = %{"type" => "string", "x-mcp-header" => "Region"}
      named = fn name -> %{region | "x-mcp-header" => name} end
      typed = fn type -> %{region | "type" => type} end

      invalid = [
        {"empty", %{"region" => named.("")}},
        {"colon", %{"region" => named.("Re:gion")}},
        {"newline", %{"region" => named.("Re\ngion")}},
        {"twice", %{"region" => region, "zone" => named.("region")}},
        {"number", %{"region" => typed.("number")}},
        {"array", %{"region" => typed.("array")}},
        {"object", %{"region" => typed.("object")}},
        {"untyped", %{"region" => Map.delete(region, "type")}},
        {"items", %{"regions" => %{"type" => "array", "items" => region}}},
        {"composed", %{"where" => %{"anyOf" => [%{"properties" => %{"region" => region}}]}}}
      ]

      listing =
        for {name, properties} <- invalid,
            do: %{search(Map.put(properties, "query", %{"type" => "string"})) | "name" => name}

      referenced = %{
        "name" => "referenced",
        "inputSchema" => %{
          "type" => "object",
          "$defs" => %{"where" => %{"type" => "object", "properties" => %{"region" => region}}},
          "properties" => %{"where" => %{"$ref" => "#/$defs/where"}, "region" => region}
        }
      }

      mirroring_peer(stub, self(), :modern, listing ++ [referenced])
      {pid, {:ok, _listed}} = connect(url, "invalid-mirror-peer")

      for name <- Enum.map(invalid, &elem(&1, 0)) ++ ["referenced"] do
        arguments = %{"region" => "west", "zone" => "east", "regions" => ["west"], "query" => "q"}
        assert {:ok, _} = Server.call_tool(pid, name, arguments)
        assert_received {:mirrored, []}, name
      end
    end

    # A key named x-mcp-header is a mark only where a schema holds it: one
    # in instance data (an example, a default, a constant, an enum) or a
    # property of that name marks nothing, and the schema's real mark is
    # mirrored beside it.
    test "a key named x-mcp-header in instance data, or a property of that name, marks nothing",
         %{stub: stub, url: url} do
      sample = %{"x-mcp-header" => "Sample"}

      rows = %{
        "type" => "array",
        "items" => %{
          "type" => "object",
          "examples" => [sample],
          "default" => sample,
          "properties" => %{"x-mcp-header" => %{"type" => "string"}}
        }
      }

      tool =
        search(%{
          "region" => %{"type" => "string", "x-mcp-header" => "Region"},
          "rows" => rows,
          "kind" => %{"type" => "object", "const" => sample, "enum" => [sample]},
          "x-mcp-header" => %{"type" => "string"}
        })

      mirroring_peer(stub, self(), :modern, [tool])
      {pid, {:ok, tools}} = connect(url, "data-not-marks-peer")
      assert tools == [tool]

      arguments = %{"region" => "west", "rows" => [sample], "x-mcp-header" => "data"}
      assert {:ok, %{"found" => 1}} = Server.call_tool(pid, "search", arguments)
      assert_received {:mirrored, [{"mcp-param-region", "west"}]}
    end

    # A mark's name is checked as the server wrote it against HTTP's ASCII
    # token grammar: the Kelvin sign lowercases to k, and a trailing
    # newline would end a header line.
    test "a mark whose name is no ASCII HTTP token as written mirrors nothing",
         %{stub: stub, url: url} do
      marked = fn header ->
        search(%{"region" => %{"type" => "string", "x-mcp-header" => header}})
      end

      listing = [
        %{marked.("\u212Am") | "name" => "kelvin"},
        %{marked.("Region\n") | "name" => "trailing"}
      ]

      mirroring_peer(stub, self(), :modern, listing)
      {pid, {:ok, _listed}} = connect(url, "non-token-peer")

      for name <- ["kelvin", "trailing"] do
        assert {:ok, _} = Server.call_tool(pid, name, %{"region" => "west"})
        assert_received {:mirrored, []}, name
      end
    end

    test "a marked type of one permitted type, alone in a list or beside null, is mirrored, its " <>
           "null omitted, and any other union mirrors nothing",
         %{stub: stub, url: url} do
      typed = fn name, type ->
        %{search(%{"region" => %{"type" => type, "x-mcp-header" => "Region"}}) | "name" => name}
      end

      listing = [
        typed.("nullable", ["string", "null"]),
        typed.("single", ["boolean"]),
        typed.("null-first", ["null", "integer"]),
        typed.("either", ["string", "integer"]),
        typed.("either-or-null", ["string", "integer", "null"]),
        typed.("only-null", ["null"])
      ]

      mirroring_peer(stub, self(), :modern, listing)
      {pid, {:ok, _listed}} = connect(url, "union-peer")

      assert {:ok, _} = Server.call_tool(pid, "nullable", %{"region" => nil})
      assert_received {:mirrored, []}
      assert {:ok, _} = Server.call_tool(pid, "nullable", %{"region" => "west"})
      assert_received {:mirrored, [{"mcp-param-region", "west"}]}
      assert {:ok, _} = Server.call_tool(pid, "null-first", %{"region" => 7})
      assert_received {:mirrored, [{"mcp-param-region", "7"}]}
      assert {:ok, _} = Server.call_tool(pid, "single", %{"region" => true})
      assert_received {:mirrored, [{"mcp-param-region", "true"}]}

      for name <- ["either", "either-or-null", "only-null"] do
        assert {:ok, _} = Server.call_tool(pid, name, %{"region" => "west"})
        assert_received {:mirrored, []}, name
      end
    end

    # An unrecognised keyword is an annotation (JSON Schema core, 6.5): a
    # mark under a keyword the walk has never heard of marks nothing, so the
    # tool stays with its valid mark mirrored, as with the same key inside
    # default or examples.
    test "a mark under a keyword the walk has never heard of marks nothing, as the same key in " <>
           "data does not",
         %{stub: stub, url: url} do
      region = %{"type" => "string", "x-mcp-header" => "Region"}
      zone = %{"type" => "string", "x-mcp-header" => "Zone"}
      sample = %{"x-mcp-header" => "Sample"}

      unheard = %{
        "name" => "unheard",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{"region" => region},
          "x-vendor-extension" => %{"properties" => %{"zone" => zone}}
        }
      }

      data = %{
        "name" => "data",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{"region" => region},
          "default" => sample,
          "examples" => [sample]
        }
      }

      mirroring_peer(stub, self(), :modern, [unheard, data])
      {pid, {:ok, listed}} = connect(url, "unheard-keyword-peer")
      assert listed == [unheard, data]

      for name <- ["unheard", "data"] do
        assert {:ok, _} = Server.call_tool(pid, name, %{"region" => "west", "zone" => "east"})
        assert_received {:mirrored, [{"mcp-param-region", "west"}]}, name
      end
    end

    # Free data a vendor or a validation keyword holds, which a schema
    # editor's own tools carry: a property named x-mcp-header that
    # dependentRequired names, a marked sample under x-examples, and an
    # option named x-mcp-header that x-enumDescriptions explains. Each tool
    # stays listed and its real Project mark is mirrored.
    test "x-mcp-header as data under dependentRequired, x-examples or x-enumDescriptions marks " <>
           "nothing",
         %{stub: stub, url: url} do
      project = %{"type" => "string", "x-mcp-header" => "Project"}
      text = %{"type" => "string"}
      sample = %{"type" => "string", "x-mcp-header" => "Region"}

      editor = fn name, properties, more ->
        %{
          "name" => name,
          "inputSchema" =>
            Map.merge(
              %{"type" => "object", "properties" => Map.put(properties, "project", project)},
              more
            )
        }
      end

      cases = [
        {editor.("define_parameter", %{"x-mcp-header" => text, "type" => text}, %{
           "dependentRequired" => %{"x-mcp-header" => ["type"]}
         }), %{"x-mcp-header" => "Region", "type" => "string"}},
        {editor.(
           "lint_parameter",
           %{"schema" => %{"type" => "object", "x-examples" => %{"route_by_region" => sample}}},
           %{}
         ), %{"schema" => sample}},
        {editor.(
           "explain_keyword",
           %{
             "keyword" => %{
               "type" => "string",
               "enum" => ["x-mcp-header", "default"],
               "x-enumDescriptions" => %{
                 "x-mcp-header" => "Argument header",
                 "default" => "Default value"
               }
             }
           },
           %{}
         ), %{"keyword" => "x-mcp-header"}}
      ]

      tools = Enum.map(cases, &elem(&1, 0))
      mirroring_peer(stub, self(), :modern, tools)
      {pid, {:ok, listed}} = connect(url, "schema-editor-peer")
      assert listed == tools

      for {%{"name" => name}, arguments} <- cases do
        assert {:ok, _} = Server.call_tool(pid, name, Map.put(arguments, "project", "demo"))
        assert_received {:mirrored, [{"mcp-param-project", "demo"}]}, name
      end
    end

    # Draft 7's dependencies maps a property to the names it requires, data,
    # or to a schema, which leaves the property path.
    test "a mark under a Draft 7 dependency's schema is invalid, and a dependency's names are data",
         %{stub: stub, url: url} do
      region = %{"type" => "string", "x-mcp-header" => "Region"}

      draft = fn name, dependency ->
        %{
          "name" => name,
          "inputSchema" => %{
            "$schema" => "http://json-schema.org/draft-07/schema#",
            "type" => "object",
            "properties" => %{"region" => region},
            "dependencies" => %{"place" => dependency}
          }
        }
      end

      listing = [
        draft.("names", ["region"]),
        draft.("schema", %{"type" => "object", "properties" => %{"area" => region}})
      ]

      mirroring_peer(stub, self(), :modern, listing)
      {pid, {:ok, _listed}} = connect(url, "draft-seven-peer")

      assert {:ok, _} = Server.call_tool(pid, "names", %{"region" => "west"})
      assert_received {:mirrored, [{"mcp-param-region", "west"}]}
      assert {:ok, _} = Server.call_tool(pid, "schema", %{"region" => "west"})
      assert_received {:mirrored, []}
    end

    test "a header the connection's configuration sets never replaces one that mirrors the body",
         %{stub: stub, url: url} do
      mirroring_peer(stub, self(), :modern)

      config = [
        name: "configured-mirror-peer",
        url: url,
        instance: Arca.Test.SuiteBoot.instance(),
        athanor_id: "ath_test",
        headers: %{
          "Mcp-Param-Region" => "east",
          "Mcp-Param-Zone" => "north",
          "Mcp-Method" => "tools/list",
          "Mcp-Name" => "other",
          "MCP-Protocol-Version" => "2024-11-05",
          "X-Team" => "blue"
        }
      ]

      pid = start_supervised!({Server, config}, id: "configured-mirror-peer")

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, [_tool]} = GenServer.call(pid, :get_tools, 5_000)
        assert {:ok, %{"found" => 1}} = Server.call_tool(pid, "search", @arguments)
      end)

      assert_received {:mirrored,
                       [
                         {"mcp-param-count", "3"},
                         {"mcp-param-region", "=?base64?WsO8cmljaA==?="}
                       ]}

      assert_received {:call_headers, headers}

      assert %{
               "mcp-method" => "tools/call",
               "mcp-name" => "search",
               "x-team" => "blue"
             } = headers

      assert headers[Protocol.protocol_version_header()] == Protocol.version()
    end

    test "a modern peer's tool whose marks MCP does not allow is left out of its listing, " <>
           "saying which and why, and its other tools stay",
         %{stub: stub, url: url} do
      region = %{"type" => "string", "x-mcp-header" => "Region"}

      listing = [
        search(%{"region" => region}),
        %{search(%{"region" => %{region | "type" => "number"}}) | "name" => "numbered"},
        %{search(%{"regions" => %{"type" => "array", "items" => region}}) | "name" => "listed"},
        %{"name" => "plain", "inputSchema" => %{"type" => "object"}}
      ]

      mirroring_peer(stub, self(), :modern, listing)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {_pid, {:ok, tools}} = connect(url, "excluding-peer")
          assert Enum.map(tools, & &1["name"]) == ["search", "plain"]
        end)

      assert log =~ ~s(excluding-peer lists the tool "numbered", left out: region is marked)
      assert log =~ ~s(excluding-peer lists the tool "listed", left out: items at regions holds)
    end

    test "a peer of the older era, which mirrors nothing, keeps every tool it lists",
         %{stub: stub, url: url} do
      numbered = search(%{"region" => %{"type" => "number", "x-mcp-header" => "Region"}})
      mirroring_peer(stub, self(), :legacy, [numbered])

      assert {_pid, {:ok, [^numbered]}} = connect(url, "older-keeping-peer")
    end
  end
end
