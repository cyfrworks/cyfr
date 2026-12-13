# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Registry.ClientSyncTest do
  # Tests that point the client at an HTTP stub or at a seeded cache
  # (`:registry_url`, `:oci_registry_url` and the
  # storage root are global configuration) or capture its log (the capture
  # and the log level are global), so they run alone. The rest of the
  # client's tests run async in `Compendium.Registry.ClientTest`.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Compendium.Registry.{Client, CredentialStore}
  alias Compendium.Provider
  alias Compendium.OCI.{Cache, Errors, Reference, Transport}
  alias Cyfr.Test.HTTPStub

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  # Boots a real (but ephemeral) HTTP server per test (`Cyfr.Test.HTTPStub`) and points
  # the client at it through the :registry_url override; a loopback host is
  # reached over http (`Compendium.RegistryHost.base_url/1`). The stub fails the test on any request it holds no
  # expectation for, so a test that sets none proves that no request left.
  defp point_at_stub(_context) do
    stub = HTTPStub.open()
    original_url = Application.get_env(:cyfr, :registry_url)

    Application.put_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")

    on_exit(fn ->
      restore_env(:cyfr, :registry_url, original_url)
    end)

    {:ok, stub: stub}
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  defp json_resp(conn, status, body, headers \\ []) do
    headers
    |> Enum.reduce(conn, fn [name, value], conn ->
      Plug.Conn.put_resp_header(conn, name, value)
    end)
    |> Plug.Conn.put_resp_header("content-type", "application/json")
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end

  defp auth_header(conn) do
    conn
    |> Plug.Conn.get_req_header("authorization")
    |> List.first()
  end

  defp read_json(conn) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    {Jason.decode!(raw), conn}
  end

  # Every query pair in order: a repeated key would collapse in a map.
  defp query_pairs(conn), do: conn.query_string |> URI.query_decoder() |> Enum.to_list()

  # ============================================================================
  # Request shapes — what each call puts on the wire
  # ============================================================================

  describe "request shapes" do
    setup :point_at_stub

    test "issue_additional_token/3 with a nil label sends device_label()", %{stub: stub} do
      label = CredentialStore.device_label(Arca.Test.SuiteBoot.instance())

      HTTPStub.expect_once(stub, "POST", "/v1/namespaces/alice/tokens", fn conn ->
        assert auth_header(conn) == "Bearer fake-bearer"
        {body, conn} = read_json(conn)
        assert body == %{"label" => label}

        json_resp(conn, 200, %{"id" => "t3", "token" => "cyfr_pt_t3", "label" => label})
      end)

      assert {:ok, %{"id" => "t3"}} =
               Client.issue_additional_token(
                 Arca.Test.SuiteBoot.instance(),
                 "alice",
                 "fake-bearer",
                 nil
               )
    end

    test "deprecate_entry/6 leaves a legitimate slug, name and version untouched", %{
      stub: stub
    } do
      parent = self()

      HTTPStub.expect_once(stub, fn conn ->
        send(parent, {:request, conn.method, conn.request_path})
        json_resp(conn, 200, %{"status" => "deprecated"})
      end)

      assert {:ok, _} =
               Client.deprecate_entry(
                 "stripe.com",
                 "r",
                 "api-v2",
                 "1.2.3-beta+abc",
                 "legacy",
                 "cyfr_pt_y"
               )

      # `+` in a semver build tag is reserved, so it escapes; everything a
      # real slug/name/version uses is unreserved and survives verbatim.
      assert_received {:request, "POST",
                       "/v1/entries/stripe.com/r/api-v2/1.2.3-beta%2Babc/deprecate"}
    end

    test "yank_entry/6 sends an empty reason", %{stub: stub} do
      HTTPStub.expect_once(
        stub,
        "POST",
        "/v1/entries/alice/r/widget/1.0.0/yank",
        fn conn ->
          assert auth_header(conn) == "Bearer cyfr_pt_x"
          {body, conn} = read_json(conn)
          assert body == %{"reason" => ""}

          json_resp(conn, 200, %{"status" => "yanked"})
        end
      )

      assert {:ok, %{"status" => "yanked"}} =
               Client.yank_entry("alice", "r", "widget", "1.0.0", "", "cyfr_pt_x")
    end
  end

  # ============================================================================
  # The entry API — registry_wire.json's entries, which cyfr.run's
  # internal/api/entries_wire_test.go reads too
  # ============================================================================

  @wire Path.expand("../../../../../tests/fixtures/registry_wire.json", __DIR__)

  describe "the entry API's vectors" do
    # Reading the section and running its cases are one act: every entry
    # runs here against a stub of its own, or is a failure where it cannot
    # run, each failure kept under its position and name, and the test fails
    # with all of them. A case with no call whose answer is no refusal is the
    # registry's alone (its result is null): CYFR never sends it and reads
    # nothing of it, so it is counted and not run.
    test "every case of registry_wire.json's entries holds", %{ctx: ctx} do
      cases = Jason.decode!(File.read!(@wire))["entries"]
      assert is_list(cases) and cases != [], "registry_wire.json holds no entries"

      results =
        for {vector, at} <- Enum.with_index(cases, 1) do
          case vector do
            %{"name" => _, "call" => nil, "request" => _, "result" => nil} ->
              {:registry_only, nil}

            %{"name" => name, "call" => _, "request" => _} when is_binary(name) ->
              failure = case_failure(vector, ctx)
              {:ran, failure && "case #{at} (#{name}): #{failure}"}

            _ ->
              {:not_run, "case #{at} has no name, call or request: #{inspect(vector)}"}
          end
        end

      failures = for {_, failure} <- results, failure, do: failure
      assert failures == [], Enum.join(failures, "\n\n")

      assert Enum.count(results, &match?({kept, _} when kept in [:ran, :registry_only], &1)) ==
               length(cases)

      # The kinds CYFR's calls send: the tincture's beside the reagent's.
      assert Enum.any?(cases, &(&1["call"] && "t" in List.wrap(&1["args"])))
    end
  end

  # Why a case does not hold, or nil when it does.
  defp case_failure(vector, ctx) do
    stub = HTTPStub.open()

    got =
      Prima.Test.Env.with_app_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}", fn ->
        entry_case(vector, ctx, stub)
      end)

    unless got == vector["result"],
      do: "returned #{inspect(got)}, want #{inspect(vector["result"])}"
  rescue
    error -> Exception.message(error)
  end

  # A case with no call is only the registry's: CYFR never sends its
  # request, and reads its answer as any call's.
  defp entry_case(
         %{"call" => nil, "request" => %{}, "answer" => answer, "result" => result},
         _ctx,
         _stub
       ) do
    error = Errors.from_api_response(answer["status"], Jason.encode!(answer["body"]), "discover")
    outcome({:error, error}, result)
  end

  # The stub tells the test what reached it and answers the case's answer;
  # the call's request is then held to the case's.
  defp entry_case(%{"request" => request, "answer" => answer} = vector, ctx, stub) do
    bearer = request["token_namespace"] && "cyfr_pt_" <> request["token_namespace"]
    parent = self()
    # This case's own mark: a message an earlier case's stub left is not its.
    sent_by = make_ref()

    HTTPStub.expect_once(stub, request["method"], request["path"], fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)

      send(
        parent,
        {:sent, sent_by,
         %{
           "query" => Enum.map(query_pairs(conn), &Tuple.to_list/1),
           "bearer" => auth_header(conn),
           "body" => if(raw == "", do: nil, else: Jason.decode!(raw))
         }}
      )

      json_resp(conn, answer["status"], answer["body"], answer["headers"] || [])
    end)

    got = vector["call"] |> call(vector["args"], ctx, bearer) |> outcome(vector["result"])

    want = %{
      "query" => request["query"],
      "bearer" => bearer && "Bearer " <> bearer,
      "body" => request["body"]
    }

    receive do
      {:sent, ^sent_by, ^want} -> got
      {:sent, ^sent_by, sent} -> flunk("sent #{inspect(sent)}, want #{inspect(want)}")
    after
      0 -> flunk("sent no #{request["method"]} #{request["path"]}")
    end
  end

  defp call(name, [params], _ctx, nil) when name in ~w(discover search) do
    params = Map.new(params, fn {key, value} -> {String.to_existing_atom(key), value} end)
    apply(Client, String.to_existing_atom(name), [params])
  end

  defp call(name, args, ctx, nil) when name in ~w(get_entry get_latest_entry),
    do: apply(Client, String.to_existing_atom(name), [ctx | args])

  defp call(name, args, _ctx, bearer)
       when name in ~w(deprecate_entry yank_entry create_abuse_report),
       do: apply(Client, String.to_existing_atom(name), args ++ [bearer])

  # What a call returns, as the vector writes it: a listing without the
  # registry CYFR names it by, atom keys as strings; a refusal as its
  # reason, and its sentence where the case names one (and always where
  # the case is no refusal, so a failure says what refused it).
  defp outcome({:ok, value}, _result), do: value |> Map.delete(:registry) |> string_keys()

  defp outcome({:error, %Errors{reason: reason, message: message}}, result) do
    refusal = %{"error" => Atom.to_string(reason), "message" => message}
    if Map.has_key?(result, "error"), do: Map.take(refusal, Map.keys(result)), else: refusal
  end

  defp string_keys(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), string_keys(v)} end)
  defp string_keys(list) when is_list(list), do: Enum.map(list, &string_keys/1)
  defp string_keys(value), do: value

  # ============================================================================
  # MCP Routing — a search asks cyfr.run beside the local index, as `source` says
  # ============================================================================

  describe "MCP search routing" do
    setup :point_at_stub

    test "a search asks cyfr.run and answers the local rows, marked incomplete, when it refuses",
         %{ctx: ctx, stub: stub} do
      HTTPStub.expect_once(stub, "GET", "/v1/entries", fn conn ->
        assert {"q", "nonexistent-entry-xyz"} in query_pairs(conn)
        json_resp(conn, 403, %{"error" => "denied"})
      end)

      {{:ok, result}, log} =
        with_log(fn ->
          Provider.handle("entry", ctx, %{
            "action" => "search",
            "query" => "nonexistent-entry-xyz"
          })
        end)

      assert is_list(result.entries)
      assert result.incomplete == true

      # The operator's log line speaks of the registry, as the note does.
      assert log =~ "REGISTRY SEARCH FAILED"
      refute log =~ ~r/cyfr\.run/i

      assert result.registry_error =~
               "Access denied for #{Compendium.RegistryHost.canonical_rest_host()}"

      assert result.note =~
               "INCOMPLETE RESULTS — #{Compendium.RegistryHost.canonical_rest_host()} search failed"

      refute result.note =~ "cyfr.run"
      assert result.note =~ "Only local entries are shown."
    end

    test "a search the registry answers 404 says so in one sentence, with no entry advice",
         %{ctx: ctx, stub: stub} do
      HTTPStub.expect_once(stub, "GET", "/v1/entries", fn conn ->
        json_resp(conn, 404, %{"error" => "not found"})
      end)

      {{:ok, result}, _log} =
        with_log(fn ->
          Provider.handle("entry", ctx, %{"action" => "search", "query" => "pdf"})
        end)

      host = Compendium.RegistryHost.canonical_rest_host()

      assert result.note ==
               "INCOMPLETE RESULTS — #{host} search failed: Resource not found on #{host} " <>
                 "(HTTP 404, not_found). Only local entries are shown."
    end

    test "a refusal whose advice ends a sentence adds no second full stop",
         %{ctx: ctx, stub: stub} do
      HTTPStub.expect_once(stub, "GET", "/v1/entries", fn conn ->
        json_resp(conn, 403, %{"error" => "denied"})
      end)

      {{:ok, result}, _log} =
        with_log(fn ->
          Provider.handle("entry", ctx, %{"action" => "search", "query" => "pdf"})
        end)

      assert result.note =~ "on the Registry page. Only local entries are shown."
      refute result.note =~ ".."
    end

    # The registry's search and listing are public: a bearer that no
    # longer stands turns them into a 401 there, so neither carries the
    # push token this home holds.
    test "a search and a listing carry no token, whatever push tokens this home holds",
         %{ctx: ctx, stub: stub} do
      registry = Compendium.RegistryHost.canonical_host()
      :ok = CredentialStore.put_push_token(ctx, registry, "alice", "cyfr_pt_alice", "personal")
      parent = self()

      HTTPStub.expect(stub, "GET", "/v1/entries", fn conn ->
        send(parent, {:authorization, query_pairs(conn), auth_header(conn)})
        json_resp(conn, 200, %{"entries" => [], "total" => 0})
      end)

      {searched, _log} =
        with_log(fn ->
          Provider.handle("entry", ctx, %{
            "action" => "search",
            "query" => "nonexistent-entry-xyz"
          })
        end)

      assert_received {:authorization, searched_with, searched_under}
      assert {"q", "nonexistent-entry-xyz"} in searched_with
      assert searched_under == nil
      assert {:ok, result} = searched
      refute Map.has_key?(result, :incomplete)

      assert {:ok, %{entries: [], total: 0}} =
               Provider.handle("entry", ctx, %{"action" => "discover", "namespace" => "alice"})

      assert_received {:authorization, [{"namespace", "alice"}], listed_under}
      assert listed_under == nil
    end

    # A stored row that does not open holds nothing a public read needs.
    test "a damaged stored push token does not stop a search or a listing",
         %{ctx: ctx, stub: stub} do
      registry = Compendium.RegistryHost.canonical_host()
      aad = Sanctum.CipherAAD.registry_token(ctx.user_id, registry, "zeta.dev")
      {:ok, ciphertext} = Sanctum.Cipher.encrypt(Arca.Test.SuiteBoot.instance(), "not json", aad)

      :ok =
        Arca.RegistryTokenStorage.put(Arca.Test.SuiteBoot.instance(), %{
          user_id: ctx.user_id,
          registry: registry,
          namespace_slug: "zeta.dev",
          credential_ciphertext: ciphertext
        })

      HTTPStub.expect(stub, "GET", "/v1/entries", fn conn ->
        json_resp(conn, 200, %{"entries" => [], "total" => 0})
      end)

      {searched, _log} =
        with_log(fn ->
          Provider.handle("entry", ctx, %{
            "action" => "search",
            "query" => "nonexistent-entry-xyz"
          })
        end)

      assert {:ok, result} = searched
      refute Map.has_key?(result, :incomplete)

      assert {:ok, %{entries: [], total: 0}} =
               Provider.handle("entry", ctx, %{"action" => "discover", "namespace" => "zeta.dev"})
    end

    test "a local-only search sends cyfr.run nothing", %{ctx: ctx, stub: stub} do
      # No expectation is set: the stub fails the test on any request that
      # reaches it.
      _ = stub

      {:ok, result} =
        Provider.handle("entry", ctx, %{
          "action" => "search",
          "source" => "local",
          "query" => "nonexistent-entry-xyz"
        })

      assert is_list(result.entries)
      refute Map.has_key?(result, :incomplete)
      refute Map.has_key?(result, :registry_error)
    end
  end

  # ============================================================================
  # MCP Routing — discover asks cyfr.run's REST API for the configured host only
  # ============================================================================

  describe "MCP discover routing" do
    setup :point_at_stub

    test "discover asks cyfr.run's REST API", %{ctx: ctx, stub: stub} do
      HTTPStub.expect_once(stub, "GET", "/v1/entries", fn conn ->
        assert query_pairs(conn) == []

        json_resp(conn, 200, %{
          "entries" => [
            %{
              "name" => "data-processor",
              "kind" => "r",
              "namespace_slug" => "cyfr",
              "unlisted" => true
            }
          ],
          "total" => 1
        })
      end)

      assert {:ok, result} = Provider.handle("entry", ctx, %{"action" => "discover"})

      assert result == %{
               registry: Compendium.RegistryHost.canonical_host(),
               entries: [
                 %{name: "data-processor", kind: "r", namespace_slug: "cyfr", publisher: "cyfr"}
               ],
               total: 1
             }
    end

    test "a listing without its total, or with an entry that is no object, is refused",
         %{stub: stub} do
      HTTPStub.expect(stub, "GET", "/v1/entries", fn conn ->
        case conn.query_string do
          "namespace=a" -> json_resp(conn, 200, %{"entries" => []})
          _ -> json_resp(conn, 200, %{"entries" => ["entry"], "total" => 1})
        end
      end)

      for params <- [%{namespace: "a"}, %{namespace: "b"}] do
        assert {:error, %Errors{reason: :parse_error}} = Client.discover(params)
      end
    end

    # The entry tool's discover hands its namespace and kind to the
    # listing; one it drops leaves the whole registry's newest entries in
    # the answer.
    test "discover asks cyfr.run by namespace, with its kind", %{ctx: ctx, stub: stub} do
      HTTPStub.expect_once(stub, "GET", "/v1/entries", fn conn ->
        assert query_pairs(conn) == [{"namespace", "cyfr"}, {"kind", "t"}]
        json_resp(conn, 200, %{"entries" => [], "total" => 0})
      end)

      assert {:ok, %{registry: Compendium.RegistryHost.canonical_host(), entries: [], total: 0}} ==
               Provider.handle("entry", ctx, %{
                 "action" => "discover",
                 "namespace" => "cyfr",
                 "kind" => "t"
               })
    end
  end

  # ============================================================================
  # MCP Pull — a stale cache's warning reaches the caller
  # ============================================================================

  # The canonical OCI host is the closed loopback port of `config/test.exs`,
  # so a tag's digest check never answers. The cache holds the manifest under
  # its own digest and the blobs it names, in a storage root of the test's
  # own; the caller's entitlement memo is what lets the pull serve them.
  describe "MCP pull - stale cache warning" do
    setup do
      root =
        Path.join(System.tmp_dir!(), "cyfr_registry_stale_#{System.unique_integer([:positive])}")

      File.mkdir_p!(root)
      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, root})

      on_exit(fn ->
        File.rm_rf!(root)
      end)

      Cyfr.Test.Sandbox.stop_work_on_exit()

      registry = Compendium.RegistryHost.canonical_host()
      name = "stale#{System.unique_integer([:positive])}"
      repository = "alice/r/#{name}"

      # The test guest and its WIT folder: a pull that gets as far as
      # storing it registers it.
      wasm = Cyfr.Test.Guests.wasm(:reagent)

      {:ok, wit} =
        Compendium.Archive.create_tar_gz(wit_entries(Cyfr.Test.Guests.unit_files(:reagent)))

      functions = Jason.encode!([])
      config = Jason.encode!(%{"name" => name, "version" => "1.0.0"})
      manifest = manifest_json(config, wasm, functions, wit)

      for blob <- [config, wasm, functions, wit],
          do:
            :ok = Cache.put_blob(Arca.Test.SuiteBoot.instance(), Prima.Digest.sha256(blob), blob)

      {:ok,
       registry: registry,
       repository: repository,
       manifest: manifest,
       digest: Prima.Digest.sha256(manifest),
       reference: "#{registry}/#{repository}:1.0.0",
       ref: %Reference{registry: registry, repository: repository, tag: "1.0.0"}}
    end

    @stale_warning "Registry was unreachable during digest check — cached manifest may be stale"

    test "an anonymous pull served from a stale cache answers its warning", c do
      # A cached body that does not hash to its recorded digest is never
      # served: the pull refetches, and the registry does not answer.
      :ok =
        Cache.put_manifest(
          Arca.Test.SuiteBoot.instance(),
          c.registry,
          c.repository,
          "1.0.0",
          c.manifest <> " ",
          c.digest
        )

      entitle!(credential_key(c.ctx, c.ref), c)

      assert {:error, refused} =
               Provider.handle("entry", c.ctx, %{
                 "action" => "pull",
                 "reference" => c.reference
               })

      assert refused =~ "Failed to connect to #{c.registry}"

      :ok =
        Cache.put_manifest(
          Arca.Test.SuiteBoot.instance(),
          c.registry,
          c.repository,
          "1.0.0",
          c.manifest,
          c.digest
        )

      assert {:ok, result} =
               Provider.handle("entry", c.ctx, %{
                 "action" => "pull",
                 "reference" => c.reference
               })

      assert result.status == "pulled"
      assert result[:warning] == @stale_warning
      assert result.auth_note =~ "You are pulling anonymously"
    end

    test "an anonymous pull refused for ownership answers the ownership refusal", c do
      :ok =
        Cache.put_manifest(
          Arca.Test.SuiteBoot.instance(),
          c.registry,
          c.repository,
          "1.0.0",
          c.manifest,
          c.digest
        )

      entitle!(credential_key(c.ctx, c.ref), c)
      on_exit(fn -> Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed) end)
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

      assert {:error, :not_owner} =
               Provider.handle("entry", c.ctx, %{
                 "action" => "pull",
                 "reference" => c.reference
               })
    end

    test "a signed-in pull is served from a stale cache only under its own entitlement", c do
      signed_in = Sanctum.TestContext.local()
      :ok = CredentialStore.put_push_token(signed_in, c.registry, "alice", "tok_a", "personal")

      :ok =
        Cache.put_manifest(
          Arca.Test.SuiteBoot.instance(),
          c.registry,
          c.repository,
          "1.0.0",
          c.manifest,
          c.digest
        )

      # The anonymous memo is not this caller's: the registry is asked
      # under its credential, does not answer, and nothing is served.
      entitle!("anonymous", c)
      key = credential_key(signed_in, c.ref)
      refute key == "anonymous"

      assert {:error, refused} =
               Provider.handle("entry", signed_in, %{
                 "action" => "pull",
                 "reference" => c.reference
               })

      assert refused =~ "Failed to connect to #{c.registry}"

      entitle!(key, c)

      assert {:ok, result} =
               Provider.handle("entry", signed_in, %{
                 "action" => "pull",
                 "reference" => c.reference
               })

      assert result.status == "pulled"
      assert result[:warning] == @stale_warning
      refute Map.has_key?(result, :auth_note)
    end
  end

  # The memo outlives the test unless it is forgotten.
  defp entitle!(key, c) do
    :ok = Cache.entitle(Arca.Test.SuiteBoot.instance(), key, c.registry, c.repository)

    on_exit(fn ->
      Cache.forget_entitlement(Arca.Test.SuiteBoot.instance(), key, c.registry, c.repository)
    end)
  end

  defp credential_key(ctx, ref) do
    {:ok, key} = Transport.credential_key(ctx, ref)
    key
  end

  # A reagent's OCI image manifest in the entry's layout: `wasm`, its
  # functions and its WIT folder under `config`. The pull does not read
  # the functions layer, so any document stands in for it.
  defp manifest_json(config, wasm, functions, wit) do
    layer = fn media_type, bytes ->
      %{
        "mediaType" => media_type,
        "size" => byte_size(bytes),
        "digest" => Prima.Digest.sha256(bytes)
      }
    end

    Jason.encode!(%{
      "schemaVersion" => 2,
      "mediaType" => "application/vnd.oci.image.manifest.v1+json",
      "artifactType" => "application/vnd.cyfr.entry.v1",
      "config" => layer.("application/vnd.cyfr.manifest.v1+json", config),
      "layers" => [
        layer.("application/vnd.cyfr.reagent.v1+wasm", wasm),
        layer.("application/vnd.cyfr.functions.v1+json", functions),
        layer.("application/vnd.cyfr.wit.v1.tar+gzip", wit)
      ],
      "annotations" => %{}
    })
  end

  # A WIT layer's entries: the folder's files, relative to `wit/`.
  defp wit_entries(files),
    do:
      for(
        {["wit" | segments], bytes} <- files,
        do: {String.to_charlist(Path.join(segments)), bytes}
      )

  describe "a refusal names the configured registry" do
    setup :point_at_stub

    test "a taken-down entry names the registry that took it down, never cyfr.run", %{
      ctx: ctx,
      stub: stub
    } do
      host = Compendium.RegistryHost.canonical_rest_host()

      HTTPStub.expect_once(stub, "GET", "/v1/entries/local/r/probe/1.0.0", fn conn ->
        Plug.Conn.send_resp(conn, 410, "{}")
      end)

      assert {:error, %Errors{reason: :taken_down, registry: ^host} = err} =
               Client.get_entry(ctx, "r", "local", "probe", "1.0.0")

      refusal = Compendium.Providers.Shared.refusal(err)
      assert refusal.message =~ "Entry taken down on #{host}"
      assert refusal.message =~ "removed by #{host}'s moderators"
      refute refusal.message =~ "cyfr.run"
    end
  end

  describe "happy-path wire tests (HTTP stub)" do
    # Confirms method + path + Authorization-header plumbing for every
    # Registry.Client endpoint, and the 200-response decode path that a
    # refused connection can never reach.
    setup :point_at_stub

    test "a damaged stored push token refuses an entry read before any request leaves", %{
      ctx: ctx,
      stub: stub
    } do
      registry = Compendium.RegistryHost.canonical_host()

      # One usable token, and one row that does not open: the damaged row
      # fails the choice, rather than handing over the other token or
      # sending the request anonymously.
      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          ctx,
          registry,
          "zeta.example",
          "cyfr_pt_usable",
          "personal"
        )

      aad = Sanctum.CipherAAD.registry_token(ctx.user_id, registry, "alice")
      {:ok, ciphertext} = Sanctum.Cipher.encrypt(Arca.Test.SuiteBoot.instance(), "not json", aad)

      :ok =
        Arca.RegistryTokenStorage.put(Arca.Test.SuiteBoot.instance(), %{
          user_id: ctx.user_id,
          registry: registry,
          namespace_slug: "alice",
          credential_ciphertext: ciphertext
        })

      # No expectation is set: the stub fails the test on any request that
      # reaches it.
      _ = stub

      assert {:error, {:corrupt, :registry_credential}} =
               Client.get_entry(ctx, "r", "alice", "thing", "1.0.0")

      assert %Prima.Refusal{class: :corrupt} =
               Prima.Refusal.classify({:corrupt, :registry_credential})
    end

    test "get_namespace/1 — GET /v1/namespaces/{slug} without auth", %{stub: stub} do
      HTTPStub.expect_once(stub, "GET", "/v1/namespaces/alice", fn conn ->
        assert auth_header(conn) == nil

        json_resp(conn, 200, %{
          "slug" => "alice",
          "kind" => "personal",
          "domain_verified" => false
        })
      end)

      assert {:ok, %{"slug" => "alice"}} = Client.get_namespace("alice")
    end

    test "list_tokens/2 — GET /v1/namespaces/{slug}/tokens with Bearer", %{stub: stub} do
      HTTPStub.expect_once(stub, "GET", "/v1/namespaces/alice/tokens", fn conn ->
        assert auth_header(conn) == "Bearer cyfr_pt_alice_abc"

        json_resp(conn, 200, %{
          "tokens" => [
            %{"id" => "t1", "label" => "laptop", "created_at" => "2026-04-01T00:00:00Z"}
          ]
        })
      end)

      assert {:ok, %{"tokens" => [%{"id" => "t1"}]}} =
               Client.list_tokens("alice", "cyfr_pt_alice_abc")
    end

    test "issue_additional_token/3 — POST /v1/namespaces/{slug}/tokens with Bearer", %{
      stub: stub
    } do
      HTTPStub.expect_once(stub, "POST", "/v1/namespaces/alice/tokens", fn conn ->
        assert auth_header(conn) == "Bearer cyfr_pt_alice_abc"
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert %{"label" => "workstation"} = Jason.decode!(raw)

        json_resp(conn, 200, %{
          "id" => "t2",
          "token" => "cyfr_pt_new_xyz",
          "label" => "workstation",
          "created_at" => "2026-04-21T00:00:00Z"
        })
      end)

      assert {:ok, %{"token" => "cyfr_pt_new_xyz", "id" => "t2"}} =
               Client.issue_additional_token(
                 Arca.Test.SuiteBoot.instance(),
                 "alice",
                 "cyfr_pt_alice_abc",
                 "workstation"
               )
    end

    test "revoke_token/3 — DELETE /v1/namespaces/{slug}/tokens/{id} returns :ok", %{
      stub: stub
    } do
      HTTPStub.expect_once(stub, "DELETE", "/v1/namespaces/alice/tokens/t1", fn conn ->
        assert auth_header(conn) == "Bearer cyfr_pt_alice_abc"
        Plug.Conn.resp(conn, 204, "")
      end)

      assert :ok = Client.revoke_token("alice", "t1", "cyfr_pt_alice_abc")
    end

    test "add_member/4 — POST /v1/namespaces/{slug}/members with Bearer + body", %{stub: stub} do
      HTTPStub.expect_once(stub, "POST", "/v1/namespaces/stripe.com/members", fn conn ->
        assert auth_header(conn) == "Bearer cyfr_pt_stripe_admin"
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        assert body["target_personal_slug"] == "bob"
        assert body["role"] == "member"

        json_resp(conn, 200, %{
          "slug" => "stripe.com",
          "member" => %{"personal_slug" => "bob", "role" => "member"}
        })
      end)

      assert {:ok, %{"member" => %{"personal_slug" => "bob"}}} =
               Client.add_member("stripe.com", "bob", "member", "cyfr_pt_stripe_admin")
    end

    test "update_member/4 — PATCH /v1/namespaces/{slug}/members/{target} with Bearer", %{
      stub: stub
    } do
      HTTPStub.expect_once(stub, "PATCH", "/v1/namespaces/stripe.com/members/bob", fn conn ->
        assert auth_header(conn) == "Bearer cyfr_pt_stripe_admin"
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert %{"role" => "admin"} = Jason.decode!(raw)

        json_resp(conn, 200, %{
          "member" => %{"personal_slug" => "bob", "role" => "admin"}
        })
      end)

      assert {:ok, %{"member" => %{"role" => "admin"}}} =
               Client.update_member("stripe.com", "bob", "admin", "cyfr_pt_stripe_admin")
    end

    test "remove_member/3 — DELETE /v1/namespaces/{slug}/members/{target} returns :ok", %{
      stub: stub
    } do
      HTTPStub.expect_once(stub, "DELETE", "/v1/namespaces/stripe.com/members/bob", fn conn ->
        assert auth_header(conn) == "Bearer cyfr_pt_stripe_admin"
        Plug.Conn.resp(conn, 204, "")
      end)

      assert :ok = Client.remove_member("stripe.com", "bob", "cyfr_pt_stripe_admin")
    end

    test "list_members/2 — GET /v1/namespaces/{slug}/members with Bearer", %{stub: stub} do
      HTTPStub.expect_once(stub, "GET", "/v1/namespaces/stripe.com/members", fn conn ->
        assert auth_header(conn) == "Bearer cyfr_pt_stripe_admin"

        json_resp(conn, 200, %{
          "members" => [
            %{"personal_slug" => "alice", "role" => "admin"},
            %{"personal_slug" => "bob", "role" => "member"}
          ]
        })
      end)

      assert {:ok, %{"members" => [%{"role" => "admin"}, %{"role" => "member"}]}} =
               Client.list_members("stripe.com", "cyfr_pt_stripe_admin")
    end

    test "list_my_reports/2 — GET /v1/abuse-reports/mine with paging and Bearer", %{
      stub: stub
    } do
      HTTPStub.expect_once(stub, "GET", "/v1/abuse-reports/mine", fn conn ->
        assert auth_header(conn) == "Bearer cyfr_pt_alice"
        params = Plug.Conn.fetch_query_params(conn).query_params
        assert params["limit"] == "10"
        assert params["offset"] == "20"

        json_resp(conn, 200, %{"reports" => [%{"id" => "rep_1"}], "total" => 1})
      end)

      assert {:ok, %{"reports" => [%{"id" => "rep_1"}], "total" => 1}} =
               Client.list_my_reports("cyfr_pt_alice", limit: 10, offset: 20)
    end

    test "get_legal_page/1 — GET /v1/legal/{name}, no bearer", %{stub: stub} do
      HTTPStub.expect_once(stub, "GET", "/v1/legal/terms", fn conn ->
        assert auth_header(conn) == nil

        json_resp(conn, 200, %{
          "name" => "terms",
          "title" => "Terms of Service",
          "content_markdown" => "# Terms"
        })
      end)

      assert {:ok, %{"name" => "terms", "content_markdown" => "# Terms"}} =
               Client.get_legal_page("terms")
    end

    test "get_legal_version/0 — GET /v1/legal/version, no bearer", %{stub: stub} do
      HTTPStub.expect_once(stub, "GET", "/v1/legal/version", fn conn ->
        assert auth_header(conn) == nil

        json_resp(conn, 200, %{
          "policy_version" => "2026-08-01",
          "policies" => [%{"name" => "terms", "title" => "Terms", "sha256" => "abc"}]
        })
      end)

      assert {:ok, %{"policy_version" => "2026-08-01"}} = Client.get_legal_version()
    end

    test "a slug carrying path separators stays one segment", %{stub: stub} do
      parent = self()

      HTTPStub.expect(stub, fn conn ->
        send(parent, {:segments, conn.path_info})
        json_resp(conn, 404, %{"error" => "not found"})
      end)

      {:error, %Errors{}} = Client.get_namespace("../v1/legal/version")

      # Three segments, the slug escaped into the third — not six segments
      # addressing a different endpoint.
      assert_received {:segments, ["v1", "namespaces", "..%2Fv1%2Flegal%2Fversion"]}
    end
  end

  describe "happy-path log redaction" do
    # Token-returning endpoints route through log_token_returning_result/redact.
    # Verify that on a successful response containing a `token` field, the
    # Logger.info line carries `[REDACTED]` and never the raw token value.
    setup :point_at_stub

    @raw_token "cyfr_pt_SUPERSECRET_TEST_ONLY_zzz"

    # Bumps the primary Logger level to :info for the duration of the call
    # (config/test.exs sets it to :warning globally) so the Logger.info line
    # in `log_token_returning_result/2` actually reaches ExUnit.CaptureLog.
    defp with_info_log(fun) do
      original = Logger.level()

      try do
        Logger.configure(level: :info)
        capture_log([level: :info], fun)
      after
        Logger.configure(level: original)
      end
    end

    test "issue_additional_token — token is redacted", %{stub: stub} do
      HTTPStub.expect_once(stub, "POST", "/v1/namespaces/alice/tokens", fn conn ->
        json_resp(conn, 200, %{
          "id" => "t2",
          "token" => @raw_token,
          "label" => "l",
          "created_at" => "2026-04-21T00:00:00Z"
        })
      end)

      log =
        with_info_log(fn ->
          {:ok, _} =
            Client.issue_additional_token(Arca.Test.SuiteBoot.instance(), "alice", "bearer", "l")
        end)

      assert log =~ "[REDACTED]"
      refute log =~ @raw_token
    end
  end

  # A registry request a key of the person's account signed is sent as its
  # bytes, to the route the registry takes its operation at, with no bearer;
  # the answer is decoded, and each refusal the registry answers in its
  # envelope reaches the caller as its protocol name.
  describe "signed/2" do
    setup :point_at_stub

    @bytes ~s({"operation":"policy.accept"})

    test "sends the signed bytes as they are to the operation's route, under no bearer", %{
      stub: stub
    } do
      for {operation, path} <- [
            {"policy.accept", "/v1/legal/accept"},
            {"tokens.mint", "/v1/tokens/mint"},
            {"appeal.file", "/v1/appeals"},
            {"publisher.claim", "/v1/namespaces/publisher/claim"},
            {"publisher.verify", "/v1/namespaces/publisher/verify"},
            {"handle.claim", "/v1/namespaces/personal/claim"}
          ] do
        HTTPStub.expect_once(stub, "POST", path, fn conn ->
          assert auth_header(conn) == nil
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          assert raw == @bytes
          json_resp(conn, 201, %{"accepted" => true})
        end)

        log =
          capture_log(fn ->
            assert {:ok, %{"accepted" => true}} = Client.signed(operation, @bytes)
          end)

        refute log =~ "refused"
      end
    end

    test "the registry's refusals reach the caller by their protocol names", %{stub: stub} do
      # A 429 says the registry did not act, so the transport asks again:
      # the registry answers every attempt the same.
      {:ok, refusal} = Agent.start_link(fn -> nil end)

      HTTPStub.expect(stub, "POST", "/v1/legal/accept", fn conn ->
        {status, body} = Agent.get(refusal, & &1)

        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(status, body)
      end)

      for {name, extra, expected} <- [
            {:unknown_identity, %{}, :unknown_identity},
            {:bad_signature, %{}, :bad_signature},
            {:replayed, %{}, :replayed},
            {:policy_required, %{"required_version" => "2026-09"}, {:policy_required, "2026-09"}},
            {:policy_required, %{}, {:policy_required, nil}},
            {:directory_unavailable, %{}, :directory_unavailable},
            {:rate_limited, %{}, :rate_limited},
            {:dns_timeout, %{}, :dns_timeout}
          ] do
        Agent.update(refusal, fn _ -> Sanctum.Test.RegistryStub.refusal(name, extra) end)

        capture_log(fn ->
          assert Client.signed("policy.accept", @bytes) == {:error, expected}, inspect(name)
        end)
      end
    end

    test "an answer that cannot be read is malformed, and a gateway's is no answer", %{
      stub: stub
    } do
      for {status, body, expected} <- [
            {200, "not json", :malformed_answer},
            {200, "[]", :malformed_answer},
            {400, ~s({"error":"bad"}), :malformed_answer},
            {503, "Bad Gateway", :registry_unavailable}
          ] do
        HTTPStub.expect_once(stub, "POST", "/v1/legal/accept", fn conn ->
          Plug.Conn.resp(conn, status, body)
        end)

        capture_log(fn ->
          assert Client.signed("policy.accept", @bytes) == {:error, expected}, body
        end)
      end
    end

    test "a registry that does not answer is unavailable" do
      # Keep the refused port reserved so another test cannot serve it.
      {:ok, socket} = :socket.open(:inet, :stream, :tcp)
      on_exit(fn -> :socket.close(socket) end)
      :ok = :socket.bind(socket, %{family: :inet, addr: {127, 0, 0, 1}, port: 0})
      {:ok, %{port: port}} = :socket.sockname(socket)
      Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:#{port}")

      log =
        capture_log(fn ->
          assert Client.signed("policy.accept", @bytes) == {:error, :registry_unavailable}
        end)

      assert log =~ "policy.accept refused"
    end

    test "a token's answer is logged redacted", %{stub: stub} do
      HTTPStub.expect_once(stub, "POST", "/v1/tokens/mint", fn conn ->
        json_resp(conn, 200, %{"memberships" => [], "token" => "cyfr_pt_SIGNED_SECRET"})
      end)

      log = with_info_log(fn -> {:ok, _} = Client.signed("tokens.mint", @bytes) end)

      assert log =~ "[REDACTED]"
      refute log =~ "cyfr_pt_SIGNED_SECRET"
    end
  end
end
