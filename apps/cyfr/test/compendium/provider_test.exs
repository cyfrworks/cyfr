# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ProviderTest do
  use ExUnit.Case, async: false

  alias Arca.Test.SuiteBoot
  alias Compendium.Provider
  alias Compendium.Registry
  alias Cyfr.Test.HTTPStub
  alias Sanctum.Context

  @valid_wasm Cyfr.Test.Guests.wasm(:reagent)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir = Path.join(System.tmp_dir!(), "cyfr_mcp_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(test_dir)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_dir})

    # The athanor holds the shipped tree, as a fill leaves it.
    :ok = Sanctum.TestContext.shipped!(Sanctum.TestContext.athanor_id())

    # The REST host is a loopback port with no listener, so cyfr.run fallback
    # tests are refused at once on this machine and reach no registry.
    original_registry_url = Application.get_env(:cyfr, :registry_url)
    Application.put_env(:cyfr, :registry_url, "127.0.0.1:19")

    ctx = Sanctum.TestContext.local()

    on_exit(fn ->
      File.rm_rf!(test_dir)

      if original_registry_url,
        do: Application.put_env(:cyfr, :registry_url, original_registry_url),
        else: Application.delete_env(:cyfr, :registry_url)
    end)

    # A call may ask for the shared athanor's fill, which runs in the
    # background under the paths above: it stops before they are put back.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, ctx: ctx, test_dir: test_dir}
  end

  # ============================================================================
  # Resource Discovery
  # ============================================================================

  describe "resources/0" do
    test "returns no concrete resources" do
      resources = Provider.resources()
      assert resources == []
    end
  end

  describe "resource_templates/0" do
    test "returns entry and asset resource templates" do
      templates = Provider.resource_templates()
      assert length(templates) == 2

      uris = Enum.map(templates, & &1.uriTemplate)
      assert "compendium://entries/{reference}" in uris
      assert "compendium://assets/{reference}/{path}" in uris
    end
  end

  # A resource read is the declared `entry.read_resource`, admitted by
  # the gate like any other call.
  defp read(ctx, uri),
    do:
      Sanctum.Gate.call_external("entry", ctx, %{
        "action" => "read_resource",
        "uri" => uri
      })

  describe "entry.read_resource" do
    test "reads entry metadata resource", %{ctx: ctx} do
      {:ok, _entry} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "read-test",
            version: "1.0.0",
            description: "A test entry for read"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {:ok, result} = read(ctx, "compendium://entries/r:local.read-test:1.0.0")
      assert result.mimeType == "application/json"

      content = Jason.decode!(result.content)
      assert content["name"] == "read-test"
      assert content["version"] == "1.0.0"
      assert content["publisher"] == "local"
      assert is_binary(content["digest"])
    end

    test "returns error for non-existent entry", %{ctx: ctx} do
      {:error, msg} = read(ctx, "compendium://entries/r:local.nonexistent:1.0.0")
      assert err_msg(msg) =~ "not found"
    end

    test "refuses anonymous reads before tenant resolution", %{ctx: ctx} do
      {:ok, _entry} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "anon-read",
            version: "1.0.0",
            description: "must not be readable anonymously"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      # An unauthenticated context carries no athanor and must not read this
      # athanor's data by exact reference. Same shape the Authenticate plug
      # mints for a no-credential request.
      anon =
        Sanctum.Context.build(
          instance: SuiteBoot.instance(),
          user_id: nil,
          athanor_id: nil,
          permissions: [],
          scope: :athanor,
          auth_method: nil,
          authenticated: false,
          via: :screen
        )

      # Refused at the gate, before any tenant resolution or read.
      assert {:error,
              %Prima.Refusal{stage: :admission, reason: {:tool_auth_required, "entry"} = msg}} =
               read(anon, "compendium://entries/r:local.anon-read:1.0.0")

      assert err_msg(msg) =~ "requires authentication"

      assert {:error, %Prima.Refusal{stage: :admission, reason: {:tool_auth_required, "entry"}}} =
               read(anon, "compendium://assets/r:local.anon-read:1.0.0/README.md")
    end

    # N11: what the API key checkbox says entry_read lets a key read: an
    # entry's metadata and its files, a local one's included.
    test "entry_read gates an entry's metadata and files, a local one's included",
         %{ctx: ctx} do
      {:ok, _} =
        Registry.publish_bytes(ctx, @valid_wasm, %{name: "asset-test", version: "1.0.0"},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      Arca.Test.UnitFixtures.unit_write!(
        ctx,
        ["entries", "local", "r", "asset-test", "1.0.0"],
        "config.json",
        "an unpublished file"
      )

      key = fn perms -> %{ctx | auth_method: :api_key, permissions: MapSet.new(perms)} end

      for uri <- [
            "compendium://entries/r:local.asset-test:1.0.0",
            "compendium://assets/r:local.asset-test:1.0.0/config.json"
          ] do
        assert {:error, %Prima.Refusal{reason: {:missing_permission, :entry_read}}} =
                 read(key.([]), uri)

        assert {:ok, _} = read(key.([:entry_read]), uri)
      end

      assert {:ok, %{content: bytes}} =
               read(
                 key.([:entry_read]),
                 "compendium://assets/r:local.asset-test:1.0.0/config.json"
               )

      assert Base.decode64!(bytes) == "an unpublished file"
    end

    test "reads asset from entry directory", %{ctx: ctx} do
      {:ok, _entry} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "asset-test",
            version: "1.0.0"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      # An asset file inside the entry's unit
      asset_content = ~s({"key": "value"})

      Arca.Test.UnitFixtures.unit_write!(
        ctx,
        ["entries", "local", "r", "asset-test", "1.0.0"],
        "config.json",
        asset_content
      )

      {:ok, result} = read(ctx, "compendium://assets/r:local.asset-test:1.0.0/config.json")
      assert result.mimeType == "application/octet-stream"
      assert Base.decode64!(result.content) == asset_content
    end

    test "returns error for non-existent asset", %{ctx: ctx} do
      {:error, msg} = read(ctx, "compendium://assets/r:local.nocomp:1.0.0/missing.txt")
      assert err_msg(msg) =~ "not found"
    end

    test "a hostile asset path is a typed refusal, never a raise", %{ctx: ctx} do
      {:ok, _entry} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "asset-guard",
            version: "1.0.0"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      for hostile <- [
            "..%2F..%2Fetc%2Fpasswd",
            "../../../etc/passwd",
            "%2e%2e/%2e%2e/secret",
            "a\\b",
            String.duplicate("a", 300)
          ] do
        assert {:error, msg} =
                 read(ctx, "compendium://assets/r:local.asset-guard:1.0.0/#{hostile}")

        assert err_msg(msg) =~ "Invalid asset path"
      end

      # A path of only empty segments refuses as empty, not as a read.
      assert {:error, msg} = read(ctx, "compendium://assets/r:local.asset-guard:1.0.0///")
      assert err_msg(msg) =~ "Invalid asset path"
    end

    test "returns error for unknown resource", %{ctx: ctx} do
      {:error, {:invalid_argument, msg}} = read(ctx, "compendium://unknown")
      assert msg =~ "Unknown resource"
    end

    test "requires :entry_read, and a storage key does not have it", %{ctx: ctx} do
      {:ok, _entry} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "perm-read",
            version: "1.0.0"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      uri = "compendium://entries/r:local.perm-read:1.0.0"

      key = fn permissions ->
        %{ctx | auth_method: :api_key, permissions: MapSet.new(permissions)}
      end

      assert {:ok, _} = read(key.([:entry_read]), uri)

      assert {:error,
              %Prima.Refusal{stage: :admission, reason: {:missing_permission, :entry_read}}} =
               read(key.([:storage_read]), uri)
    end
  end

  # ============================================================================
  # Status
  # ============================================================================

  describe "status/0 — the registry's health" do
    # The probe is off in the suite (it is a DNS and TLS round trip); these
    # turn it on against the closed loopback port the suite configures as
    # the registry, so the answer is immediate and never leaves this machine.
    setup do
      previous = Application.get_env(:cyfr, :registry_health_probe)
      key = {:registry_health, Compendium.RegistryHost.canonical_host()}
      Arca.Cache.invalidate(key)

      on_exit(fn ->
        Application.put_env(:cyfr, :registry_health_probe, previous)
        Arca.Cache.invalidate(key)
      end)

      {:ok, key: key}
    end

    test "a configured registry that does not answer is unreachable, within the probe's timeout" do
      Application.put_env(:cyfr, :registry_health_probe, true)
      started = System.monotonic_time(:millisecond)

      assert Provider.status() == %{"registry" => "unreachable"}
      assert System.monotonic_time(:millisecond) - started < 5_000
    end

    # The suite's private-egress targets name loopback (`config/test.exs`),
    # and a loopback registry is dialled over plain HTTP, as the registry
    # clients dial it (`Sanctum.registry_base_url/1`).
    for {status, answer} <- [{200, "ok"}, {503, "error"}] do
      test "a loopback registry answering #{status} over HTTP reads #{answer}" do
        stub = HTTPStub.open()
        HTTPStub.stub(stub, "GET", "/health", &Plug.Conn.send_resp(&1, unquote(status), "health"))
        host = "127.0.0.1:#{stub.port}"
        on_exit(fn -> Arca.Cache.invalidate({:registry_health, host}) end)
        Prima.Test.Env.put_app_env(:cyfr, :oci_registry_url, host)
        Prima.Test.Env.put_app_env(:cyfr, :registry_health_probe, true)

        assert Provider.status() == %{"registry" => unquote(answer)}
      end
    end

    test "the probe's answer is memoized per registry", %{key: key} do
      Application.put_env(:cyfr, :registry_health_probe, true)

      assert Provider.status() == %{"registry" => "unreachable"}
      assert Arca.Cache.get(key) == {:ok, "unreachable"}

      # A memoized answer is served without probing again.
      Arca.Cache.put(key, "ok", 30_000)
      assert Provider.status() == %{"registry" => "ok"}
    end

    test "what configuration decides is answered afresh, never from a cached probe" do
      Application.put_env(:cyfr, :registry_health_probe, true)
      assert Provider.status() == %{"registry" => "unreachable"}

      Application.put_env(:cyfr, :registry_health_probe, false)
      assert Provider.status() == %{"registry" => "unknown"}
    end

    test "with the probe off the answer is unknown, never a guess" do
      Application.put_env(:cyfr, :registry_health_probe, false)
      assert Provider.status() == %{"registry" => "unknown"}
    end

    test "system.status reports the registry under the Compendium domain's scope" do
      Application.put_env(:cyfr, :registry_health_probe, false)

      {:ok, result} =
        Sanctum.Gate.call_external("system", Sanctum.TestContext.local(), %{
          "action" => "status",
          "scope" => "compendium"
        })

      assert result.services["registry"] == "unknown"
    end
  end

  # ============================================================================
  # Tool Discovery
  # ============================================================================

  describe "tools/0" do
    test "returns action-based tools: entry, registry" do
      tools = Provider.tools()
      assert length(tools) == 2

      tool_names = Enum.map(tools, & &1.name)
      assert "entry" in tool_names
      assert "registry" in tool_names
    end

    test "tool has required schema fields" do
      tool = Enum.find(Provider.tools(), &(&1.name == "entry"))

      assert is_binary(tool.name)
      assert tool.name == "entry"
      assert is_binary(tool.title)
      assert is_binary(tool.description)
      assert is_map(tool.input_schema)
      assert tool.input_schema["type"] == "object"
      assert "action" in tool.input_schema["required"]
    end

    test "entry tool has correct actions" do
      tool = Enum.find(Provider.tools(), &(&1.name == "entry"))
      actions = tool.input_schema["properties"]["action"]["enum"]

      assert "search" in actions
      assert "inspect" in actions
      assert "pull" in actions
      assert "push" in actions
      assert "categories" in actions
      assert "get_blob" in actions
      assert "list" in actions
      assert "delete" in actions
    end

    test "entry tool has kind filter enum" do
      tool = Enum.find(Provider.tools(), &(&1.name == "entry"))
      kind_schema = action_schema(tool, "search")["properties"]["kind"]

      assert kind_schema["type"] == "string"
      assert kind_schema["enum"] == ["r", "t"]
    end
  end

  # ============================================================================
  # Entry Tool - Search Action
  # ============================================================================

  describe "entry tool - search action" do
    test "search returns empty results for empty registry", %{ctx: ctx} do
      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "search",
          "query" => "data processing"
        })

      assert result.entries == []
      assert result.total == 0
    end

    test "accepts filter parameters", %{ctx: ctx} do
      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "search",
          "query" => "api",
          "kind" => "r",
          "category" => "api-integrations",
          "license" => "MIT"
        })

      assert result.entries == []
      assert result.total == 0
    end

    # The local store failing is the store's refusal, in the closed table's
    # words, never a crash of the tool.
    test "a search the store cannot answer is refused as the store's", %{ctx: ctx} do
      try do
        Arca.Repo.query!("ALTER TABLE entries RENAME TO entries_unavailable")

        assert {:error, :database_error} =
                 Provider.handle("entry", ctx, %{"action" => "search", "query" => "weather"})
      after
        Arca.Repo.query!("ALTER TABLE entries_unavailable RENAME TO entries")
      end
    end
  end

  # ============================================================================
  # Entry Tool - Search Action: what each row says the person holds
  # ============================================================================

  describe "entry tool - search rows say what the person holds" do
    defp hold!(ctx, name, version) do
      {:ok, _} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{name: name, publisher: "alice", version: version, manifest: "{}"},
          origin: :remote,
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )
    end

    # The registry answering every search with alice's `rows`, each
    # `{name, version}` or `{name, version, description}`; a version of
    # `:absent` leaves the key out.
    defp registry!(rows) do
      stub = HTTPStub.open()
      Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")

      entries =
        Enum.map(rows, fn row ->
          {name, version, description} =
            case row do
              {name, version} -> {name, version, ""}
              {name, version, description} -> {name, version, description}
            end

          row = %{
            "name" => name,
            "version" => version,
            "kind" => "r",
            "namespace_slug" => "alice",
            "description" => description
          }

          if version == :absent, do: Map.delete(row, "version"), else: row
        end)

      HTTPStub.expect(stub, "GET", "/v1/entries", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{"entries" => entries, "total" => length(entries)}))
      end)
    end

    defp answer!(ctx, query, extra \\ %{}) do
      {:ok, answer} =
        Provider.handle("entry", ctx, Map.merge(%{"action" => "search", "query" => query}, extra))

      answer
    end

    defp search!(ctx, query, extra \\ %{}), do: answer!(ctx, query, extra).entries

    defp row(rows, name, version),
      do: Enum.find(rows, &(&1.name == name and &1.version == version))

    # The row's contract is `Compendium.Providers.Entry`'s `held_row/2`;
    # each numbered line is held here.

    # 1. A row's version and reference are what its half said; an absent
    # version and a null one are the same.
    for {how, version} <- [{"absent", :absent}, {"null", nil}] do
      test "1. a versionless row (#{how}) keeps its reference, never rewritten", %{ctx: ctx} do
        hold!(ctx, "zephyr", "1.0.0")
        registry!([{"zephyr", unquote(version), "forecast"}])

        assert [row] = search!(ctx, "forecast")
        assert row[:version] == nil
        assert row.entry_ref == "r:alice.zephyr"
        refute Map.has_key?(row, :resolved_from)
      end
    end

    # 2. Of the versions a row offers, those held; a row that offers none
    # carries the newest held.
    test "2. a row names the held versions it offers, not every held version", %{ctx: ctx} do
      for version <- ["1.0.0", "1.0.1", "1.0.2"], do: hold!(ctx, "zephyr", version)
      registry!([{"zephyr", "1.0.1"}, {"zephyr", "2.0.0"}])

      rows = search!(ctx, "zephyr")

      assert %{held_versions: ["1.0.2", "1.0.1"]} = row(rows, "zephyr", "1.0.2")
      assert %{held_versions: ["1.0.1"]} = row(rows, "zephyr", "1.0.1")
      assert %{held_versions: ["1.0.1", "1.0.0"]} = row(rows, "zephyr", "1.0.0")
    end

    test "2. a row that offers no version names the newest held", %{ctx: ctx} do
      hold!(ctx, "zephyr", "1.0.0")
      hold!(ctx, "zephyr", "1.1.0")
      registry!([{"zephyr", nil, "forecast"}, {"gust", nil, "forecast"}])

      rows = search!(ctx, "forecast")

      assert %{held_versions: ["1.1.0"]} = Enum.find(rows, &(&1.name == "zephyr"))
      assert %{held_versions: []} = Enum.find(rows, &(&1.name == "gust"))
    end

    # 3. The newest held is the one `entry.inspect` resolves.
    test "3. the newest held is chosen as entry inspect chooses it", %{ctx: ctx} do
      hold!(ctx, "zephyr", "1.0.0+a")
      hold!(ctx, "zephyr", "1.0.0+b")
      registry!([{"zephyr", nil, "forecast"}])

      {:ok, %{"version" => inspected}} =
        Provider.handle("entry", ctx, %{"action" => "inspect", "reference" => "r:alice.zephyr"})

      assert [%{held_versions: [^inspected], local_version: ^inspected}] =
               search!(ctx, "forecast")

      assert inspected == "1.0.0+b"
    end

    # 4. `local_version` is what the person holds now, read after both
    # halves answered: a version removed while the registry answers is
    # neither held, nor the version an update starts from.
    test "4. a version removed while the registry answers is not held", %{ctx: ctx} do
      hold!(ctx, "zephyr", "0.9.0")
      hold!(ctx, "zephyr", "1.0.0")
      test = self()
      stub = HTTPStub.open()
      Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")

      HTTPStub.expect(stub, "GET", "/v1/entries", fn conn ->
        send(test, {:asked, self()})
        assert_receive :answer, 30_000

        row = %{
          "name" => "zephyr",
          "version" => "1.0.0",
          "kind" => "r",
          "namespace_slug" => "alice"
        }

        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{"entries" => [row], "total" => 1}))
      end)

      searching = Task.async(fn -> search!(ctx, "zephyr") end)
      assert_receive {:asked, registry}, 30_000

      assert {:ok, _} =
               Provider.handle("entry", ctx, %{
                 "action" => "delete",
                 "reference" => "r:alice.zephyr:1.0.0",
                 "shown" => %{"registrations" => [], "answers" => false}
               })

      send(registry, :answer)
      rows = Task.await(searching, 30_000)

      assert %{held_versions: [], local_version: "0.9.0", update_available: true} =
               row(rows, "zephyr", "1.0.0")

      assert %{held_versions: ["0.9.0"], local_version: "0.9.0"} = row(rows, "zephyr", "0.9.0")
    end

    test "4. a registry row of an entry the local half did not return names the newest held",
         %{ctx: ctx} do
      hold!(ctx, "zephyr", "1.0.0")
      registry!([{"zephyr", "1.0.0", "forecast"}, {"zephyr", "2.0.0", "forecast"}])

      assert [%{version: "2.0.0", local_version: "1.0.0", held_versions: ["1.0.0"]}] =
               search!(ctx, "forecast")
    end

    # 5. An update is a version the registry names, newer than the newest
    # held.
    test "5. an update is a registry version newer than the newest held", %{ctx: ctx} do
      hold!(ctx, "zephyr", "1.0.0")
      hold!(ctx, "zephyr", "2.0.0")
      registry!([{"zephyr", "1.0.0"}, {"zephyr", "3.0.0"}, {"gust", "1.0.0"}])

      rows = search!(ctx, "zephyr")
      assert %{update_available: true} = row(rows, "zephyr", "2.0.0")
      assert %{update_available: false} = row(rows, "gust", "1.0.0")

      registry!([{"zephyr", "2.0.0"}])
      assert %{update_available: false} = row(search!(ctx, "zephyr"), "zephyr", "2.0.0")
    end

    test "5. no update when the registry names no version", %{ctx: ctx} do
      hold!(ctx, "zephyr", "1.0.0")
      registry!([{"zephyr", nil, "forecast"}])

      assert [%{update_available: false}] = search!(ctx, "forecast")
    end

    # 6. A row the Compendium would refuse is left out, and the note says so.
    test "6. a registry row whose reference the Compendium would refuse is left out, and said",
         %{ctx: ctx} do
      registry!([{"gust", "not-a-version"}, {"breeze", "1.0.0"}])

      answer = answer!(ctx, "wind")
      assert ["breeze"] = Enum.map(answer.entries, & &1.name)
      assert answer.incomplete == true
      assert answer.note =~ "1 entry whose reference CYFR cannot read; it is not shown."
    end

    # A field a reference is built from that is not a string (a version
    # neither a string nor null) leaves its row out, never the answer.
    test "6. a registry row with a field of the wrong type is left out, and the rest answered",
         %{ctx: ctx} do
      hold!(ctx, "zephyr", "1.0.0")

      row = %{
        "name" => "zephyr-wind",
        "version" => "1.0.0",
        "kind" => "r",
        "namespace_slug" => "alice"
      }

      rows = [
        row,
        %{row | "version" => %{"major" => 1, "minor" => 0}},
        %{row | "name" => 5},
        %{row | "kind" => ["r"]},
        %{row | "namespace_slug" => %{"slug" => "alice"}}
      ]

      stub = HTTPStub.open()
      Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")

      HTTPStub.expect(stub, "GET", "/v1/entries", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{"entries" => rows, "total" => length(rows)}))
      end)

      answer = answer!(ctx, "zephyr")

      assert Enum.sort(Enum.map(answer.entries, &{&1.name, &1.version})) ==
               [{"zephyr", "1.0.0"}, {"zephyr-wind", "1.0.0"}]

      assert answer.incomplete == true
      assert answer.note =~ "4 entries whose reference CYFR cannot read; they are not shown."
    end

    test "the registry's half is held to the limit asked", %{ctx: ctx} do
      registry!([{"gust", "1.0.0"}, {"breeze", "1.0.0"}, {"squall", "1.0.0"}])

      rows = search!(ctx, "wind", %{"limit" => 2})
      assert length(Enum.filter(rows, &is_nil(&1.local_version))) == 2
    end

    test "when the registry cannot be searched, each local row is held", %{ctx: ctx} do
      hold!(ctx, "zephyr", "1.0.0")

      assert [%{held_versions: ["1.0.0"]}] = search!(ctx, "zephyr")
    end

    # A thousand held versions of one entry are read and compared once per
    # entry, and each row names only the held versions it offers.
    @tag timeout: 300_000
    test "a thousand held versions of one entry answer in time, each row naming its own",
         %{ctx: ctx} do
      for n <- 1..1000, do: hold!(ctx, "zephyr", "1.0.#{n}")
      registry!([{"zephyr", "2.0.0"}])

      {took, rows} = :timer.tc(fn -> search!(ctx, "zephyr", %{"limit" => 1000}) end)

      assert length(rows) == 1000

      for row <- rows do
        assert %{update_available: true, local_version: "1.0.1000"} = row
        assert row.held_versions == [row.version]
      end

      assert took < 2_000_000, "the search took #{div(took, 1000)} ms"
    end
  end

  # ============================================================================
  # Entry Tool - Inspect Action
  # ============================================================================

  describe "entry tool - inspect action" do
    test "inspect response includes entry_ref", %{ctx: ctx} do
      {:ok, _entry} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "ref-test",
            version: "1.0.0",
            description: "Test entry for ref"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.ref-test:1.0.0"
        })

      assert result["entry_ref"] == "r:local.ref-test:1.0.0"
    end

    test "inspect response names the entry's kind by its letter", %{ctx: ctx} do
      {:ok, _entry} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "typed-ref-test",
            version: "1.0.0",
            description: "Test entry for typed ref"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.typed-ref-test:1.0.0"
        })

      assert result["entry_ref"] == "r:local.typed-ref-test:1.0.0"
      assert result["kind"] == "r"
    end

    test "returns error for non-existent entry", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.example-tool:1.0.0"
        })

      assert err_msg(msg) =~ "not found"
    end

    test "inspect returns not-found without cyfr.run fallback", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:cyfr.data-processor:1.0.0"
        })

      assert err_msg(msg) =~ "not found"
      refute err_msg(msg) =~ "cyfr.run"
    end

    test "inspect with version-less ref to nonexistent entry returns error", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.nonexistent-entry"
        })

      assert err_msg(msg) =~ "nonexistent-entry"
    end

    test "inspect with pinned ref to nonexistent entry falls through to not-found", %{
      ctx: ctx
    } do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.nonexistent-entry:1.0.0"
        })

      assert err_msg(msg) == "Entry not found: r:local.nonexistent-entry:1.0.0"
    end

    test "inspect with latest reference resolves to semantic version", %{ctx: ctx} do
      {:ok, _entry} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "version-resolve",
            version: "2.3.4",
            description: "Test entry for latest resolution"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      # Reference without version defaults to nil (resolve to latest)
      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.version-resolve"
        })

      # entry_ref must contain the resolved semver, not be version-less
      assert result["entry_ref"] == "r:local.version-resolve:2.3.4"
      refute result["entry_ref"] =~ "latest"
    end
  end

  # ============================================================================
  # Entry Tool - Pull Action
  # ============================================================================

  describe "entry tool - pull action" do
    test "rejects pull of a local entry the server does not ship", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "pull",
          "reference" => "r:local.example-tool:1.0.0"
        })

      assert err_msg(msg) =~ "not a version the server ships"
      assert err_msg(msg) =~ "a local entry comes from your tree, never pulled"
      refute err_msg(msg) =~ "register"
    end

    test "rejects an OCI pull from a non-configured registry host", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "pull",
          "reference" => "ghcr.io/alice/reagents/data-processor:1.0.0"
        })

      assert err_msg(msg) =~ "only supports #{Compendium.RegistryHost.canonical_host()}"
      assert err_msg(msg) =~ "ghcr.io"
    end

    test "single-user pull failure returns a binary error with the reference", %{ctx: ctx} do
      # An unreachable registry must return a clean pull error.
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "pull",
          "reference" => "#{Compendium.RegistryHost.canonical_host()}/cyfr/reagents/test:1.0.0"
        })

      assert is_binary(msg)
    end

    # A pull reads no credential: a stored token that does not open, or a
    # store that cannot answer, leaves it to the registry, which this
    # suite's canonical host (a closed port) does not answer.
    @tag :capture_log
    test "a push token that does not open stops no pull: it reads no credential",
         %{ctx: ctx} do
      registry = Compendium.RegistryHost.canonical_host()
      aad = Sanctum.CipherAAD.registry_token(ctx.user_id, registry, "cyfr")

      {:ok, ciphertext} =
        Sanctum.Cipher.encrypt(
          Arca.Test.SuiteBoot.instance(),
          ~s({"type":"push_token","token":""}),
          aad
        )

      :ok =
        Arca.RegistryTokenStorage.put(Arca.Test.SuiteBoot.instance(), %{
          user_id: ctx.user_id,
          registry: registry,
          namespace_slug: "cyfr",
          credential_ciphertext: ciphertext
        })

      assert {:error, message} =
               Provider.handle("entry", ctx, %{
                 "action" => "pull",
                 "reference" => "#{registry}/cyfr/r/test:1.0.0"
               })

      assert message =~ "Failed to connect to #{registry}"
    end

    @tag :capture_log
    test "a credential store that cannot answer stops no pull: it reads no credential",
         %{ctx: ctx} do
      Arca.Repo.query!("ALTER TABLE registry_tokens RENAME TO registry_tokens_unavailable")
      registry = Compendium.RegistryHost.canonical_host()

      assert {:error, message} =
               Provider.handle("entry", ctx, %{
                 "action" => "pull",
                 "reference" => "#{registry}/cyfr/r/test:1.0.0"
               })

      assert message =~ "Failed to connect to #{registry}"
    end
  end

  # ============================================================================
  # Registry host validation
  # ============================================================================

  describe "registry host validation" do
    test "rejects a pull from a non-configured registry host", %{ctx: ctx} do
      # The deployment talks to its configured registry only — a foreign OCI
      # host is rejected regardless of who the caller is.
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "pull",
          "reference" => "ghcr.io/alice/reagents/data-processor:1.0.0"
        })

      assert err_msg(msg) =~ "only supports #{Compendium.RegistryHost.canonical_host()}"
      assert err_msg(msg) =~ "ghcr.io"
    end

    test "discover takes no registry: it asks the one this deployment names" do
      assert {:error, {:invalid_argument, "Unknown field: registry"}} =
               Prima.Operation.cast(Compendium.Providers.Entry.definition(), %{
                 "action" => "discover",
                 "registry" => "ghcr.io"
               })
    end

    test "returns a parse error for a malformed OCI reference in pull", %{ctx: ctx} do
      # "ghcr.io/" has a registry but no repository — triggers parse error
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "pull",
          "reference" => "ghcr.io/"
        })

      assert err_msg(msg) =~ "Invalid OCI reference"
    end
  end

  # ============================================================================
  # Entry Tool - Push Action
  # ============================================================================

  describe "entry tool - push action" do
    test "rejects push of a non-local namespace to a registry", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "push",
          "reference" => "r:stripe.stripe:1.0.0"
        })

      assert err_msg(msg) =~ "Only entries in the local namespace"
      assert err_msg(msg) =~ "namespace 'stripe'"
    end

    test "returns error when the version is missing", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "push",
          "reference" => "r:local.my-tool"
        })

      assert err_msg(msg) =~ "Version is required"
    end

    test "push of a local entry without a claimed namespace asks the user to claim one",
         %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "push",
          "reference" => "r:local.my-tool:1.0.0"
        })

      # A local publish requires the person's name recorded here; the error must say where.
      refute err_msg(msg) =~ "No push token for namespace 'local'"
      assert err_msg(msg) =~ "does not know your @name"
      assert err_msg(msg) =~ "in Settings, under Your @name"
    end

    # The OCI gateway on loopback, answering every request 401: the registry
    # no longer accepts the namespace's token.
    defp gateway_refusing_tokens do
      %{port: port} = Sanctum.Test.RegistryStub.serve!(fn _request -> {401, ""} end)
      original = Application.get_env(:cyfr, :oci_registry_url)

      on_exit(fn ->
        if original,
          do: Application.put_env(:cyfr, :oci_registry_url, original),
          else: Application.delete_env(:cyfr, :oci_registry_url)
      end)

      Application.put_env(:cyfr, :oci_registry_url, "127.0.0.1:#{port}")
    end

    defp claimed_pusher(ctx) do
      {ctx, user} = Sanctum.TestContext.person!(ctx, %{email: "pusher@example.com"})

      {:ok, _} =
        Sanctum.Tenancy.Users.set_namespace(Arca.Test.SuiteBoot.instance(), user, "testns")

      {:ok, _} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "pushed-tool",
            version: "1.0.0",
            description: "A reagent to push"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      ctx
    end

    test "a push with no token for its namespace sends nothing and names the sync", %{ctx: ctx} do
      ctx = claimed_pusher(ctx)
      gateway_refusing_tokens()

      assert {:error, reason} =
               Provider.handle("entry", ctx, %{
                 "action" => "push",
                 "reference" => "r:local.pushed-tool:1.0.0"
               })

      assert err_msg(reason) =~ "get a push token on the Registry page"
      refute_received {:registry_request, _}
    end

    @tag :capture_log
    test "a push whose token the registry refuses removes it and names the sync", %{ctx: ctx} do
      ctx = claimed_pusher(ctx)
      gateway_refusing_tokens()
      registry = Compendium.RegistryHost.canonical_host()

      :ok =
        Registry.CredentialStore.put_push_token(
          ctx,
          registry,
          "testns",
          "cyfr_pt_revoked",
          "personal"
        )

      assert {:error, reason} =
               Provider.handle("entry", ctx, %{
                 "action" => "push",
                 "reference" => "r:local.pushed-tool:1.0.0"
               })

      assert err_msg(reason) =~ "get a push token on the Registry page"
      assert {:error, :not_found} = Registry.CredentialStore.get(ctx, registry, "testns")
    end

    test "push of a local entry resolves the caller's claimed personal namespace",
         %{ctx: ctx} do
      # A claimed namespace is on the users row; the push token beside it.
      {ctx, user} = Sanctum.TestContext.person!(ctx, %{email: "testns@example.com"})

      {:ok, _} =
        Sanctum.Tenancy.Users.set_namespace(Arca.Test.SuiteBoot.instance(), user, "testns")

      :ok =
        Registry.CredentialStore.put_push_token(
          ctx,
          Compendium.RegistryHost.canonical_host(),
          "testns",
          "cyfr_pt_test",
          "personal"
        )

      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "push",
          "reference" => "r:local.my-tool:1.0.0"
        })

      # Resolution succeeded (no claim/credential error); the push then fails only
      # because the local entry itself was never built in this test.
      refute err_msg(msg) =~ "does not know your @name"
      refute err_msg(msg) =~ "No push token"
      assert err_msg(msg) =~ "Entry not found locally"
    end

    @tag :capture_log
    test "a 401 removes the token that request carried, never one a sync stored after it",
         %{ctx: ctx} do
      ctx = claimed_pusher(ctx)
      {:ok, count} = Agent.start_link(fn -> 0 end)

      # The first request, the push's existence check, is a read and carries
      # no token; a sync replaces the token stored before the push while it
      # runs, and the push's write, carrying the replacement, is refused.
      %{port: port} =
        Sanctum.Test.RegistryStub.serve!(fn _request ->
          n = Agent.get_and_update(count, &{&1, &1 + 1})

          if n == 0 do
            :ok =
              Registry.CredentialStore.put_push_token(
                ctx,
                Compendium.RegistryHost.canonical_host(),
                "testns",
                "cyfr_pt_after_sync",
                "personal"
              )

            {200, ""}
          else
            {401, ""}
          end
        end)

      original = Application.get_env(:cyfr, :oci_registry_url)

      on_exit(fn ->
        if original,
          do: Application.put_env(:cyfr, :oci_registry_url, original),
          else: Application.delete_env(:cyfr, :oci_registry_url)
      end)

      Application.put_env(:cyfr, :oci_registry_url, "127.0.0.1:#{port}")
      registry = Compendium.RegistryHost.canonical_host()

      :ok =
        Registry.CredentialStore.put_push_token(
          ctx,
          registry,
          "testns",
          "cyfr_pt_before_sync",
          "personal"
        )

      assert {:error, :registry_token_missing} =
               Compendium.OCI.Client.push(ctx, "r:local.pushed-tool:1.0.0", registry)

      assert_received {:registry_request, %{method: "HEAD", headers: first}}
      refute Enum.any?(first, &(&1 =~ "cyfr_pt_"))
      assert_received {:registry_request, %{method: "POST", headers: refused}}
      assert Enum.any?(refused, &(&1 =~ "cyfr_pt_after_sync"))

      # The refused token, the replacement, is the one removed.
      assert {:error, :not_found} = Registry.CredentialStore.get(ctx, registry, "testns")
    end

    @tag :capture_log
    test "a 401 to a token a sync replaced after it was sent keeps the replacement",
         %{ctx: ctx} do
      ctx = claimed_pusher(ctx)
      {:ok, count} = Agent.start_link(fn -> 0 end)

      # Every request is refused, and while each runs a sync stores a newer
      # token than the one that request carried: the token stored last was
      # carried by no refused request.
      %{port: port} =
        Sanctum.Test.RegistryStub.serve!(fn _request ->
          n = Agent.get_and_update(count, &{&1, &1 + 1})

          :ok =
            Registry.CredentialStore.put_push_token(
              ctx,
              Compendium.RegistryHost.canonical_host(),
              "testns",
              "cyfr_pt_replacement_#{n}",
              "personal"
            )

          {401, ""}
        end)

      original = Application.get_env(:cyfr, :oci_registry_url)

      on_exit(fn ->
        if original,
          do: Application.put_env(:cyfr, :oci_registry_url, original),
          else: Application.delete_env(:cyfr, :oci_registry_url)
      end)

      Application.put_env(:cyfr, :oci_registry_url, "127.0.0.1:#{port}")
      registry = Compendium.RegistryHost.canonical_host()

      :ok =
        Registry.CredentialStore.put_push_token(
          ctx,
          registry,
          "testns",
          "cyfr_pt_sent",
          "personal"
        )

      assert {:error, :registry_token_missing} =
               Compendium.OCI.Client.push(ctx, "r:local.pushed-tool:1.0.0", registry)

      last = Agent.get(count, & &1) - 1
      assert {:ok, %{token: stored}} = Registry.CredentialStore.get(ctx, registry, "testns")
      assert stored == "cyfr_pt_replacement_#{last}"
    end

    test "rejects a push to a non-cyfr.run registry", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "push",
          "reference" => "r:local.my-tool:1.0.0",
          "registry" => "ghcr.io"
        })

      assert err_msg(msg) =~ "only supports #{Compendium.RegistryHost.canonical_host()}"
      assert err_msg(msg) =~ "ghcr.io"
    end
  end

  # ============================================================================
  # No register, no setup plan
  # ============================================================================

  # D8: registration is facts. An entry of the athanor's own is registered
  # as it is written, and as each change of its unit under `entries/`
  # lands, so the tool offers no step anyone performs and no setup plan.
  describe "entry tool - no register, no setup plan" do
    test "the tool declares neither, and the gate runs neither", %{ctx: ctx} do
      tool = Enum.find(Provider.tools(), &(&1.name == "entry"))
      actions = tool.input_schema["properties"]["action"]["enum"]

      refute "register" in actions
      refute "setup_plan" in actions

      for action <- ~w(register setup_plan) do
        assert {:error, _refused} =
                 Sanctum.Gate.call_external("entry", ctx, %{
                   "action" => action,
                   "reference" => "r:local.example-tool:1.0.0"
                 }),
               action
      end
    end
  end

  # ============================================================================
  # Entry Tool - Inspect with Dependencies
  # ============================================================================

  describe "entry tool - inspect with dependencies" do
    # A local reagent's unit: `manifest` beside the test reagent and its WIT.
    defp setup_dep_test_dir(_test_dir, name, version, manifest) do
      Arca.Test.UnitFixtures.tenant_entry!(
        Sanctum.TestContext.local(),
        "r",
        "local",
        name,
        version,
        manifest: manifest,
        wasm: @valid_wasm
      )
    end

    test "inspect entry with no deps has no dependency fields", %{ctx: ctx} do
      {:ok, _} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "no-dep-reagent",
            version: "1.0.0",
            description: "A reagent with no deps"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.no-dep-reagent:1.0.0"
        })

      refute Map.has_key?(result, "dependencies")
      refute Map.has_key?(result, "all_satisfied")
      refute Map.has_key?(result, "missing")
      refute Map.has_key?(result, "has_dynamic")
    end

    test "inspect a reagent with all deps satisfied", %{ctx: ctx, test_dir: test_dir} do
      # Register the dependency
      dep_dir =
        setup_dep_test_dir(test_dir, "inspect-dep", "0.1.0", %{
          "version" => "0.1.0",
          "description" => "A dependency"
        })

      {:ok, _} = Registry.register_from_arca(ctx, dep_dir)

      # Register a reagent that depends on it
      dir =
        setup_dep_test_dir(test_dir, "inspect-with-dep", "0.1.0", %{
          "version" => "0.1.0",
          "description" => "A reagent with deps",
          "dependencies" => %{
            "static" => [
              %{
                "ref" => "r:local.inspect-dep:0.1.0",
                "optional" => false,
                "reason" => "Required"
              }
            ]
          }
        })

      {:ok, _} = Registry.register_from_arca(ctx, dir)

      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.inspect-with-dep:0.1.0"
        })

      assert result["all_satisfied"] == true
      assert is_list(result["dependencies"])
      assert result["missing"] == []
      assert result["has_dynamic"] == false
    end

    test "inspect a reagent with missing required deps", %{ctx: ctx, test_dir: test_dir} do
      dir =
        setup_dep_test_dir(test_dir, "inspect-missing-dep", "0.1.0", %{
          "version" => "0.1.0",
          "description" => "Reagent with missing dep",
          "dependencies" => %{
            "static" => [
              %{
                "ref" => "r:local.nonexistent-inspect:0.1.0",
                "optional" => false,
                "reason" => "Missing"
              }
            ]
          }
        })

      {:ok, _} = Registry.register_from_arca(ctx, dir)

      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.inspect-missing-dep:0.1.0"
        })

      assert result["all_satisfied"] == false
      assert "r:local.nonexistent-inspect:0.1.0" in result["missing"]
    end

    test "inspect a reagent with dynamic deps", %{ctx: ctx, test_dir: test_dir} do
      dir =
        setup_dep_test_dir(test_dir, "inspect-dynamic-dep", "0.1.0", %{
          "version" => "0.1.0",
          "description" => "Reagent with dynamic deps",
          "dependencies" => %{
            "dynamic" => %{
              "discovery" => "entry.search",
              "description" => "Discovers reagents at runtime"
            }
          }
        })

      {:ok, _} = Registry.register_from_arca(ctx, dir)

      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.inspect-dynamic-dep:0.1.0"
        })

      assert result["has_dynamic"] == true
    end
  end

  # ============================================================================
  # Entry Tool - Categories Action
  # ============================================================================

  describe "entry tool - categories action" do
    test "returns list of categories", %{ctx: ctx} do
      {:ok, result} = Provider.handle("entry", ctx, %{"action" => "categories"})

      assert is_list(result.categories)
      assert length(result.categories) == 5

      category_names = Enum.map(result.categories, & &1.name)
      assert "api-integrations" in category_names
      assert "data-processing" in category_names
      assert "ai-ml" in category_names
      assert "security" in category_names
      assert "utilities" in category_names
    end

    test "categories have descriptions", %{ctx: ctx} do
      {:ok, result} = Provider.handle("entry", ctx, %{"action" => "categories"})

      for category <- result.categories do
        assert is_binary(category.name)
        assert is_binary(category.description)
      end
    end
  end

  # ============================================================================
  # Entry Tool - Get Blob Action
  # ============================================================================

  describe "entry tool - get_blob action" do
    test "returns error for non-existent blob", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "get_blob",
          "digest" => "sha256:nonexistent"
        })

      assert err_msg(msg) =~ "not found" or err_msg(msg) =~ "Blob"
    end

    test "has digest property in tool schema" do
      tool = Enum.find(Provider.tools(), &(&1.name == "entry"))
      digest_schema = action_schema(tool, "get_blob")["properties"]["digest"]

      assert digest_schema["type"] == "string"
      assert digest_schema["description"] =~ "digest"
    end
  end

  # ============================================================================
  # Entry Tool - List Action
  # ============================================================================

  describe "entry tool - list action" do
    test "list returns empty results for empty registry", %{ctx: ctx} do
      {:ok, result} = Provider.handle("entry", ctx, %{"action" => "list"})

      assert result.entries == []
      assert result.total == 0
    end

    test "list returns all installed entries", %{ctx: ctx} do
      {:ok, _} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "list-test-a",
            version: "1.0.0",
            description: "First test entry"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {:ok, _} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "list-test-b",
            version: "1.0.0",
            description: "Second test entry"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {:ok, result} = Provider.handle("entry", ctx, %{"action" => "list"})

      assert result.total >= 2
      names = Enum.map(result.entries, &(&1[:name] || &1["name"]))
      assert "list-test-a" in names
      assert "list-test-b" in names

      # Every listed row carries its provenance and its fork's upstream, and
      # what CYFR ships beyond them comes apart: the one data path the
      # Compendium page consumes.
      assert is_list(result.offered)

      for entry <- result.entries do
        assert entry[:provenance] in ["bundled", "user", "remote"]
        assert is_boolean(entry[:upstream_superseded])
      end
    end

    test "list filters by kind", %{ctx: ctx} do
      {:ok, _} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "list-kind-r",
            version: "1.0.0",
            description: "A reagent"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {:ok, reagents} = Provider.handle("entry", ctx, %{"action" => "list", "kind" => "r"})
      assert "list-kind-r" in Enum.map(reagents.entries, & &1[:name])
      assert Enum.all?(reagents.entries, &(&1[:kind] == "r"))

      {:ok, tinctures} = Provider.handle("entry", ctx, %{"action" => "list", "kind" => "t"})
      refute "list-kind-r" in Enum.map(tinctures.entries, & &1[:name])
      assert Enum.all?(tinctures.entries, &(&1[:kind] == "t"))
    end

    test "list includes source field", %{ctx: ctx} do
      {:ok, _} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "list-source-test",
            version: "1.0.0",
            description: "Entry with source"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {:ok, result} = Provider.handle("entry", ctx, %{"action" => "list"})

      for entry <- result.entries do
        source = entry[:source] || entry["source"]
        assert source != nil, "entry should have a source field"
      end
    end
  end

  # ============================================================================
  # Entry Tool - Remove Action
  # ============================================================================

  describe "entry tool - delete action" do
    test "removes a published entry", %{ctx: ctx} do
      {:ok, _} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "remove-test",
            version: "1.0.0",
            description: "Entry to remove"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      # Verify it exists
      {:ok, _} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.remove-test:1.0.0"
        })

      # Remove it
      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "delete",
          "reference" => "r:local.remove-test:1.0.0",
          "shown" => %{"registrations" => [], "answers" => true}
        })

      assert result.status == "deleted"
      assert result.reference == "r:local.remove-test:1.0.0"

      # Verify it's gone
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.remove-test:1.0.0"
        })

      assert err_msg(msg) =~ "not found"
    end

    test "removes a filesystem entry", %{ctx: ctx} do
      manifest = %{
        "version" => "1.0.0",
        "description" => "FS entry to remove"
      }

      segments =
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "remove-fs-test", "1.0.0",
          manifest: manifest,
          wasm: @valid_wasm
        )

      {:ok, _} = Registry.register_from_arca(ctx, segments)

      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "delete",
          "reference" => "r:local.remove-fs-test:1.0.0",
          "shown" => %{"registrations" => [], "answers" => true}
        })

      assert result.status == "deleted"
    end

    test "returns error for non-existent entry", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "delete",
          "reference" => "r:local.nonexistent-remove:1.0.0",
          "shown" => %{"registrations" => [], "answers" => true}
        })

      assert err_msg(msg) =~ "not found"
    end

    test "returns error for invalid reference", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "delete",
          "reference" => "!!invalid!!"
        })

      assert err_msg(msg) =~ "not found" or err_msg(msg) =~ "Invalid reference"
    end
  end

  # ============================================================================
  # Guide Tool
  # ============================================================================

  describe "entry inspect - include_readme" do
    test "inspect with include_readme returns readme content", %{ctx: ctx} do
      readme_content = "# Readme Test Entry\n\nThis is the README."
      manifest = %{"version" => "1.0.0", "name" => "readme-test"}

      segments =
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "readme-test", "1.0.0",
          manifest: manifest,
          wasm: @valid_wasm,
          files: [{"README.md", readme_content}]
        )

      {:ok, _} = Registry.register_from_arca(ctx, segments)

      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.readme-test:1.0.0",
          "include_readme" => true
        })

      assert result["readme"] == readme_content
    end

    test "inspect without include_readme omits readme", %{ctx: ctx} do
      manifest = %{"version" => "1.0.0", "name" => "no-readme-flag"}

      segments =
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "no-readme-flag", "1.0.0",
          manifest: manifest,
          wasm: @valid_wasm,
          files: [{"README.md", "# Has README"}]
        )

      {:ok, _} = Registry.register_from_arca(ctx, segments)

      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.no-readme-flag:1.0.0"
        })

      refute Map.has_key?(result, "readme")
    end

    test "inspect with include_readme returns nil when no README", %{ctx: ctx} do
      manifest = %{"version" => "1.0.0", "name" => "no-readme-file"}

      segments =
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "no-readme-file", "1.0.0",
          manifest: manifest,
          wasm: @valid_wasm
        )

      {:ok, _} = Registry.register_from_arca(ctx, segments)

      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "inspect",
          "reference" => "r:local.no-readme-file:1.0.0",
          "include_readme" => true
        })

      assert result["readme"] == nil
    end
  end

  describe "entry tool - status overview" do
    test "status without a reference answers the whole-athanor overview", %{ctx: ctx} do
      segments =
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "ov-tool", "1.0.0",
          manifest: %{"version" => "1.0.0", "name" => "ov-tool"},
          wasm: @valid_wasm
        )

      {:ok, _} = Registry.register_from_arca(ctx, segments)

      {:ok, %{entries: entries, counts: counts} = result} =
        Provider.handle("entry", ctx, %{"action" => "status"})

      entry = Enum.find(entries, &(&1.reference =~ "ov-tool"))
      assert entry.provenance == "user"
      refute Enum.any?(result.offered, &(&1.name == "ov-tool"))
      assert counts.user >= 1
    end
  end

  describe "tool schema" do
    test "all internal tools declare per-action kind annotations" do
      for tool <- Provider.tools() do
        action_enum = get_in(tool.input_schema, ["properties", "action", "enum"]) || []
        actions_meta = get_in(tool, [:annotations, :actions]) || %{}

        for a <- action_enum do
          assert Map.has_key?(actions_meta, a),
                 "#{tool.name}.#{a} is missing from annotations.actions"

          %{kind: kind} = actions_meta[a]

          assert kind in [:read, :write, :execute, :destructive, :external],
                 "#{tool.name}.#{a} has unexpected kind #{inspect(kind)}"
        end
      end
    end
  end

  # ============================================================================
  # Auto-pull Dependencies
  # ============================================================================

  describe "entry tool - pull with dependency auto-pull" do
    defp setup_entry_dir(_test_dir, name, version, manifest) do
      Arca.Test.UnitFixtures.tenant_entry!(
        Sanctum.TestContext.local(),
        "r",
        "local",
        name,
        version,
        manifest: manifest,
        wasm: @valid_wasm
      )
    end

    test "rejects pull of a registered local reagent the server does not ship", %{
      ctx: ctx,
      test_dir: test_dir
    } do
      dir =
        setup_entry_dir(test_dir, "test-registered", "0.1.0", %{
          "version" => "0.1.0",
          "description" => "A test reagent"
        })

      {:ok, _} = Registry.register_from_arca(ctx, dir)

      {:error, msg} =
        Provider.handle("entry", ctx, %{
          "action" => "pull",
          "reference" => "r:local.test-registered:0.1.0"
        })

      assert err_msg(msg) =~ "not a version the server ships"
    end
  end

  # ============================================================================
  # Permission Gates
  # ============================================================================

  describe "permission gates" do
    setup do
      restricted_ctx = %Context{
        instance: SuiteBoot.instance(),
        via: :mcp,
        user_id: "restricted_user",
        athanor_id: "ath_test",
        permissions: MapSet.new([:entry_read]),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      {:ok, restricted_ctx: restricted_ctx}
    end

    test "entry.create denied without :entry_manage", %{restricted_ctx: restricted_ctx} do
      assert {:error,
              %Prima.Refusal{stage: :admission, reason: {:missing_permission, :entry_manage}}} =
               Sanctum.Gate.call_external("entry", restricted_ctx, %{
                 "action" => "create",
                 "name" => "test-entry",
                 "kind" => "r"
               })
    end

    # A push is a person's act, and the gate asks consent before the
    # permission: the key is told it needs a person signed in, which no
    # scope would change.
    test "entry.push by a key without :entry_manage is told it needs a person signed in",
         %{restricted_ctx: restricted_ctx} do
      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
              }} =
               Sanctum.Gate.call_external("entry", restricted_ctx, %{
                 "action" => "push",
                 "reference" => "r:local.test:0.1.0"
               })
    end

    test "entry.push is a person's act — an API key with every permission is refused at the gate" do
      key_ctx = %Context{
        instance: SuiteBoot.instance(),
        via: :mcp,
        user_id: "github|https://github.com|keyholder",
        athanor_id: "ath_test",
        permissions: MapSet.new([:*]),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      # The interactive consent class admits a surface, never a permission
      # atom: the refusal is the gate's, before any handler runs.
      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                class: :forbidden,
                reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
              } = refusal} =
               Sanctum.Gate.call_external("entry", key_ctx, %{
                 "action" => "push",
                 "reference" => "r:local.test:0.1.0"
               })

      assert Sanctum.Refusals.render(refusal) ==
               "Only a person signed in to CYFR can do this; an API key cannot."

      # Discovery agrees with dispatch: the key is not shown the push.
      refute "push" in visible_entry_actions(key_ctx)
      assert "search" in visible_entry_actions(key_ctx)
    end

    # Deprecating and yanking speak for a publisher, as a push does: an API
    # key with every permission is refused at the gate, and discovery hides
    # both from it.
    test "entry.deprecate and entry.yank are a person's acts — an API key is refused at the gate" do
      key_ctx = %Context{
        instance: SuiteBoot.instance(),
        via: :mcp,
        user_id: "github|https://github.com|keyholder",
        athanor_id: "ath_test",
        permissions: MapSet.new([:*]),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      for action <- ~w(deprecate yank) do
        assert {:error,
                %Prima.Refusal{
                  stage: :admission,
                  class: :forbidden,
                  reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
                }} =
                 Sanctum.Gate.call_external("entry", key_ctx, %{
                   "action" => action,
                   "reference" => "r:alice.widget:1.0.0",
                   "reason" => "superseded"
                 }),
               "entry.#{action} admitted an API key"

        refute action in visible_entry_actions(key_ctx)
      end
    end

    # A signed-in person passes the gate and reaches the handler, which
    # asks for the namespace's push token.
    test "entry.deprecate and entry.yank admit a signed-in person to the handler",
         %{ctx: ctx} do
      ctx = %{ctx | origin: :interactive}
      assert ctx.auth_method == :session

      for action <- ~w(deprecate yank) do
        assert action in visible_entry_actions(ctx)

        assert {:error, reason} =
                 Sanctum.Gate.call_external("entry", ctx, %{
                   "action" => action,
                   "reference" => "r:alice.widget:1.0.0",
                   "reason" => "superseded"
                 })

        assert Sanctum.Refusals.render(reason) ==
                 "This CYFR holds no push token for alice: get a push token on the Registry page."
      end
    end

    test "registry's person-only actions refuse an API key at the gate, and discovery hides them" do
      key_ctx = %Context{
        instance: SuiteBoot.instance(),
        via: :mcp,
        user_id: "github|https://github.com|keyholder",
        athanor_id: "ath_test",
        permissions: MapSet.new([:*]),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      person_only =
        ~w(claim_publisher verify_publisher tokens_issue tokens_revoke members_add
           members_update members_remove report appeal)

      args = %{
        "slug" => "someslug",
        "token_id" => "tok_1",
        "target_personal_slug" => "bob",
        "role" => "member",
        "category" => "spam",
        "details" => "d",
        "target_namespace" => "alice",
        "provider" => "github",
        "action_type" => "ban",
        "action_ref" => "github|1",
        "argument" => "a"
      }

      for action <- person_only do
        assert {:error,
                %Prima.Refusal{
                  stage: :admission,
                  class: :forbidden,
                  reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
                }} =
                 Sanctum.Gate.call_external("registry", key_ctx, Map.put(args, "action", action)),
               "registry.#{action} admitted an API key"
      end

      visible = visible_actions("registry", key_ctx)

      for action <- person_only do
        refute action in visible, "discovery shows an API key registry.#{action}"
      end

      # What a key may do on the registry stays visible to it.
      assert "whoami" in visible
      assert "tokens_list" in visible
    end

    test "registry's person-only actions are shown to a signed-in person", %{ctx: ctx} do
      assert ctx.auth_method == :session
      visible = visible_actions("registry", ctx)

      for action <-
            ~w(claim_publisher verify_publisher tokens_issue tokens_revoke members_add
               members_update members_remove report appeal) do
        assert action in visible
      end
    end

    test "entry.push is shown to and dispatched for a signed-in person", %{ctx: ctx} do
      assert ctx.auth_method == :session
      assert "push" in visible_entry_actions(ctx)

      # Admitted: the handler runs and answers the domain's own refusal (no
      # claimed namespace), not the gate's.
      assert {:error, msg} =
               Sanctum.Gate.call_external("entry", ctx, %{
                 "action" => "push",
                 "reference" => "r:local.my-tool:1.0.0"
               })

      refute match?(%Prima.Refusal{stage: :admission}, msg)
      assert err_msg(msg) =~ "does not know your @name"
    end

    test "entry.delete denied without :entry_manage", %{restricted_ctx: restricted_ctx} do
      assert {:error,
              %Prima.Refusal{stage: :admission, reason: {:missing_permission, :entry_manage}}} =
               Sanctum.Gate.call_external("entry", restricted_ctx, %{
                 "action" => "delete",
                 "reference" => "r:local.test:0.1.0",
                 "shown" => %{"registrations" => [], "answers" => true}
               })
    end

    # What an uninstall would take is the delete's to read: the same
    # permission, so a caller who may not remove learns nothing of a
    # component's schedules and webhooks by asking.
    test "entry.removal denied without :entry_manage", %{restricted_ctx: restricted_ctx} do
      assert {:error,
              %Prima.Refusal{stage: :admission, reason: {:missing_permission, :entry_manage}}} =
               Sanctum.Gate.call_external("entry", restricted_ctx, %{
                 "action" => "removal",
                 "reference" => "r:local.test:0.1.0"
               })
    end
  end

  # ============================================================================
  # Schema drift guards
  # ============================================================================

  describe "registry.report category enum" do
    # Locked to cyfr.run `abuse_reports.category` CHECK constraint.
    # If this fails, server and client drifted — reconcile both sides before
    # adjusting the expected list.
    @expected_report_categories MapSet.new(~w(
      impersonation
      malware
      dmca
      spam
      other
      csam
      objectionable
      ip_infringement
      security
      policy_violation
      ncii
    ))

    test "MCP schema exposes exactly the 11 cyfr.run-supported categories" do
      registry_tool = Enum.find(Provider.tools(), &(&1.name == "registry"))
      assert registry_tool, "registry tool missing from Provider.tools/0"

      enum =
        registry_tool
        |> action_schema("report")
        |> get_in(["properties", "category", "enum"])
        |> MapSet.new()

      assert MapSet.equal?(enum, @expected_report_categories),
             "registry.report category enum drifted. Got: " <>
               inspect(MapSet.to_list(enum)) <>
               "; expected: " <> inspect(MapSet.to_list(@expected_report_categories))
    end
  end

  # Registry errors must be readable.
  describe "registry MCP — error formatting (HTTP stub)" do
    setup do
      stub = HTTPStub.open()
      original_url = Application.get_env(:cyfr, :registry_url)

      Application.put_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")

      on_exit(fn ->
        if original_url,
          do: Application.put_env(:cyfr, :registry_url, original_url),
          else: Application.delete_env(:cyfr, :registry_url)
      end)

      {:ok, stub: stub}
    end

    test "registry.legal-version surfaces 503 errors as a readable refusal (no inspected struct)",
         %{stub: stub, ctx: ctx} do
      HTTPStub.expect(stub, "GET", "/v1/legal/version", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(503, ~s({"errors":[{"code":"UNAVAILABLE","message":"db down"}]}))
      end)

      assert {:error, %Prima.Refusal{class: :unavailable} = msg} =
               Provider.handle("registry", ctx, %{"action" => "legal_version"})

      # Must NOT be an inspected struct dump.
      refute err_msg(msg) =~ "%Compendium.OCI.Errors{"
      # Must include the canonical "(HTTP 503, registry_unavailable)" suffix
      # produced by Errors.to_string/1.
      assert err_msg(msg) =~ "503"
      assert err_msg(msg) =~ "registry_unavailable"
    end
  end

  # Providers answer typed reasons where the class is clear; the shared
  # renderer is the one spelling of every sentence, so assert through it.
  # Plain strings pass through unchanged.
  # The entry actions `ctx` is shown by `tools/list`.
  defp visible_entry_actions(ctx), do: visible_actions("entry", ctx)

  defp visible_actions(tool, ctx) do
    {:ok, %{tools: tools}} = Sanctum.Gate.call_external("tools", ctx, %{"action" => "list"})

    tools
    |> Enum.find(&(&1["name"] == tool))
    |> get_in(["inputSchema", "properties", "action", "enum"])
  end

  defp err_msg(reason) do
    Sanctum.Refusals.render(reason) ||
      flunk("unrenderable refusal: #{inspect(reason)}")
  end

  # One action's own declaration, as `Prima.Operation.cast/2` applies it;
  # the tool's discovery schema merges every action into one flat object.
  defp action_schema(tool, action) do
    case Enum.find(tool.operations, &(&1.action == action)) do
      nil ->
        flunk("missing schema for #{tool.name}.#{action}")

      operation ->
        operation.args
        |> Prima.Arg.schema()
        |> put_in(["properties", "action"], %{"type" => "string", "const" => action})
        |> Map.update!("required", &["action" | &1])
    end
  end
end
