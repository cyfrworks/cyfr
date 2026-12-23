# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.EntryToolTest do
  @moduledoc """
  The `entry` tool finds an entry by what it is and does: `list` filters
  by kind, the reference's letter, and names each row by its pinned
  `entry_ref` and its `kind`; `inspect` answers a reagent's functions,
  each with the JSON Schemas of its arguments and result, and a
  tincture's none. A reagent and a tincture share a name and stay two
  entries.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Compendium.Provider

  # The members a listed entry and an inspected one carry, exactly: the
  # answer names its entry by entry_ref and kind and by no other key.
  @listed_keys ~w(athanor_id category description digest entry_ref exports forked_from
                  functions id imports inserted_at kind license manifest name provenance
                  publisher publisher_id release_digest signature_verified
                  signer_identity signer_issuer size source tags updated_at
                  upstream_superseded version)a
  @inspected_keys ~w(athanor_id category description digest entry_ref exports functions id
                     imports inserted_at kind license manifest name publisher publisher_id
                     release_digest signature_verified signer_identity signer_issuer size
                     source tags updated_at version)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    dir = Path.join(System.tmp_dir!(), "entry_tool_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, dir})

    ctx = Sanctum.TestContext.local()

    reagent =
      Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "weather", "0.1.0",
        manifest: %{"name" => "weather", "version" => "0.1.0", "description" => "Forecasts"},
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )

    tincture =
      Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "weather", "0.1.0",
        manifest: %{
          "name" => "weather",
          "version" => "0.1.0",
          "description" => "The forecast's page",
          "tincture" => %{"entry" => "index.html"}
        },
        files: [{"index.html", "<html><body>Weather</body></html>"}]
      )

    {:ok, _} = Compendium.Registry.register_from_arca(ctx, reagent)
    {:ok, _} = Compendium.Registry.register_from_arca(ctx, tincture)

    {:ok, ctx: ctx}
  end

  defp entry(ctx, args), do: Provider.handle("entry", ctx, args)

  describe "an entry a later release adds" do
    setup %{ctx: ctx} do
      seed = Path.join(System.tmp_dir!(), "entry_tool_seed_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(seed) end)
      Prima.Test.Env.put_app_env(:arca, :seed_path, seed)

      # The athanor is filled from the seed of its day, then the next one
      # ships an entry more.
      Arca.Test.UnitFixtures.seed_entry!("r", "local", "clock", "1.0.0",
        manifest: %{"name" => "clock", "version" => "1.0.0"},
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )

      {:ok, athanor} = Arca.Athanors.get(Prima.Actor.system(ctx.instance), ctx.athanor_id)
      {:ok, _filled} = Sanctum.Provisioning.provision(ctx.instance, athanor, ctx)
      {:ok, %{offered: []}} = entry(ctx, %{"action" => "list"})

      Arca.Test.UnitFixtures.seed_entry!("r", "local", "pr-watch", "1.0.0",
        manifest: %{
          "name" => "pr-watch",
          "version" => "1.0.0",
          "description" => "Follows a pull request's checks"
        },
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )

      {:ok, seed: seed}
    end

    @offer "r:local.pr-watch:1.0.0"

    # The registry of the test's configuration is a port with no listener.
    test "is found by list, search and status with no registry, apart from what is installed", %{
      ctx: ctx
    } do
      for args <- [
            %{"action" => "list"},
            %{"action" => "list", "kind" => "r"},
            %{"action" => "search", "query" => "Pull Request"},
            %{"action" => "search", "query" => "pr-watch", "kind" => "r", "source" => "local"},
            %{"action" => "status"}
          ] do
        assert {:ok, %{entries: entries, offered: [offer]}} = entry(ctx, args)
        assert %{entry_ref: @offer, kind: "r", version: "1.0.0", held: nil} = offer
        assert offer.description == "Follows a pull request's checks"
        # What a reader uses, and never the whole manifest.
        assert offer.canvas == false
        refute Map.has_key?(offer, :manifest)
        refute Enum.any?(entries, &((&1[:entry_ref] || &1[:reference]) == @offer))
      end

      for args <- [
            %{"action" => "list", "kind" => "t"},
            %{"action" => "list", "embeddable" => true},
            %{"action" => "search", "query" => "forecast"},
            %{"action" => "search", "query" => "pr-watch", "kind" => "t"}
          ] do
        assert {:ok, %{offered: []}} = entry(ctx, args)
      end
    end

    test "is installed by the pull of its reference, and is then no offer", %{ctx: ctx} do
      assert {:ok, %{entry_ref: @offer}} =
               entry(ctx, %{"action" => "pull", "reference" => @offer})

      assert {:ok, %{entries: entries, offered: []}} = entry(ctx, %{"action" => "list"})
      assert %{provenance: "bundled"} = Enum.find(entries, &(&1.entry_ref == @offer))
    end

    test "that cannot be read is said, never left out", %{ctx: ctx, seed: seed} do
      File.write!(
        Path.join(seed, "entries/local/r/pr-watch/1.0.0/cyfr-manifest.json"),
        "{"
      )

      for args <- [
            %{"action" => "list"},
            %{"action" => "search", "query" => "forecast"},
            %{"action" => "status"}
          ] do
        assert {{:error, _said}, _log} = with_log(fn -> entry(ctx, args) end)
      end

      # What carries no offer does not read it.
      for args <- [
            %{"action" => "list", "embeddable" => true},
            %{"action" => "search", "query" => "clock", "embeddable" => true},
            %{"action" => "search", "query" => "clock", "source" => "local", "embeddable" => true}
          ] do
        assert {:ok, %{offered: []}} = entry(ctx, args)
      end

      assert {:ok, [_ | _]} = Compendium.Providers.Entry.installed(ctx, nil)
    end

    test "that is a canvas is the same offer in Preferences and in the list", %{ctx: ctx} do
      Arca.Test.UnitFixtures.seed_entry!("t", "local", "board", "1.0.0",
        manifest: %{
          "name" => "board",
          "version" => "1.0.0",
          "tincture" => %{"entry" => "index.html", "canvas" => %{}}
        },
        files: [{"index.html", "<html></html>"}]
      )

      offers = fn ->
        {:ok, %{entries: held, offered: offered}} =
          entry(ctx, %{"action" => "list", "kind" => "t"})

        {for(%{canvas: true} = offer <- offered, do: offer.entry_ref),
         Enum.map(Compendium.Canvas.offers(ctx, held), & &1.ref)}
      end

      assert offers.() == {["t:local.board:1.0.0"], ["t:local.board:1.0.0"]}
      {:ok, _} = entry(ctx, %{"action" => "pull", "reference" => "t:local.board:1.0.0"})
      assert offers.() == {[], []}
    end
  end

  test "list filters by kind, and names each row by its reference and kind", %{ctx: ctx} do
    for {kind, description} <- [{"r", "Forecasts"}, {"t", "The forecast's page"}] do
      assert {:ok, %{entries: entries, total: total}} =
               entry(ctx, %{"action" => "list", "kind" => kind})

      weather = Enum.filter(entries, &(&1.name == "weather"))

      assert [%{entry_ref: ref, kind: ^kind, description: ^description}] = weather,
             "list kind #{kind}"

      assert ref == "#{kind}:local.weather:0.1.0"
      assert total == length(entries)
      assert Enum.all?(entries, &(&1.kind == kind))
      for listed <- entries, do: assert(Enum.sort(Map.keys(listed)) == @listed_keys)
    end

    # Without a kind, both entries of the name are listed.
    assert {:ok, %{entries: entries}} = entry(ctx, %{"action" => "list"})

    assert entries
           |> Enum.filter(&(&1.name == "weather"))
           |> Enum.map(& &1.entry_ref)
           |> Enum.sort() ==
             ["r:local.weather:0.1.0", "t:local.weather:0.1.0"]
  end

  # The declared default is what a call that sends no limit gets: the
  # gate inserts no default, so the handler's own is the one shown.
  test "a list sent no limit answers as many rows as its declared default allows", %{ctx: ctx} do
    for n <- 1..20 do
      unit =
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "many-#{n}", "0.1.0",
          manifest: %{"name" => "many-#{n}", "version" => "0.1.0"},
          wasm: Cyfr.Test.Guests.wasm(:reagent)
        )

      {:ok, _} = Compendium.Registry.register_from_arca(ctx, unit)
    end

    list = Enum.find(tool().operations, &(&1.action == "list"))
    %Prima.Arg{default: default} = Enum.find(list.args, &(&1.name == "limit"))

    assert {:ok, %{entries: entries}} = entry(ctx, %{"action" => "list"})
    assert length(entries) == 22
    assert length(entries) <= default
  end

  test "inspect lists a reagent's functions, each with its schemas", %{ctx: ctx} do
    assert {:ok, inspected} =
             entry(ctx, %{"action" => "inspect", "reference" => "r:local.weather:0.1.0"})

    assert %{"entry_ref" => "r:local.weather:0.1.0", "kind" => "r"} = inspected
    assert Enum.sort(Map.keys(inspected)) == @inspected_keys

    assert [_ | _] = functions = inspected["functions"]
    assert "api#run" in Enum.map(functions, & &1["name"])

    for function <- functions do
      expected =
        case Prima.JsonForm.schema(Map.delete(function, "schema")) do
          {:ok, schema} -> schema
          {:error, :no_json_form} -> nil
        end

      assert function["schema"] == expected, function["name"]
    end

    run = Enum.find(functions, &(&1["name"] == "api#run"))
    assert %{"args" => %{"type" => "object", "additionalProperties" => false}} = run["schema"]

    # Versionless, the newest is inspected and the asked-for spelling kept.
    assert {:ok, %{"entry_ref" => "r:local.weather:0.1.0", "resolved_from" => "r:local.weather"}} =
             entry(ctx, %{"action" => "inspect", "reference" => "r:local.weather"})
  end

  test "inspect of a tincture of the same name is the tincture, with no functions", %{ctx: ctx} do
    assert {:ok, %{"entry_ref" => "t:local.weather:0.1.0", "kind" => "t", "functions" => nil}} =
             entry(ctx, %{"action" => "inspect", "reference" => "t:local.weather:0.1.0"})
  end

  test "a kind that is not an entry's letter is refused by the tool's argument", %{ctx: ctx} do
    for kind <- ["reagent", "tincture", "s"] do
      assert {:error, _} =
               Sanctum.Gate.call_external("entry", ctx, %{"action" => "list", "kind" => kind})
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    # A caller shown one action of entry learns of no other from what it
    # answers: no description of an entry or its fields names another
    # action. Field names are not words of this kind: a row's `status` or
    # `kind` names a value, not an action.
    test "a view of one action names no other action in any description" do
      actions = Enum.map(tool().operations, & &1.action)

      for action <- actions do
        view = Prima.Operation.restrict(tool(), [action])

        words =
          view.operations
          |> Enum.flat_map(&answer_descriptions/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.join(" ")
          |> String.downcase()
          |> String.split(~r/[^a-z_]+/)

        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end
    end

    test "each success is its declared entry", %{ctx: ctx} do
      call = fn action, args -> entry(ctx, Map.put(args, "action", action)) end
      held = &Prima.Test.Answers.assert_answer(Provider, "entry", &1, &2, &3)

      held.("search", "results", call.("search", %{"source" => "local"}))
      held.("search", "results", call.("search", %{"embeddable" => true}))

      # The suite's registry is a loopback port nothing answers at.
      {searched, _log} = with_log(fn -> call.("search", %{"query" => "weather"}) end)
      assert %{incomplete: true, entries: [_ | _]} = held.("search", "incomplete", searched)

      {searched, _log} = with_log(fn -> call.("search", %{"source" => "remote"}) end)
      assert %{entries: []} = held.("search", "incomplete", searched)

      reagent = %{"reference" => "r:local.weather:0.1.0"}
      tincture = %{"reference" => "t:local.weather:0.1.0"}

      held.("inspect", "entry", call.("inspect", tincture))

      dependent =
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "almanac", "0.1.0",
          manifest: %{
            "name" => "almanac",
            "version" => "0.1.0",
            "description" => "Reads the forecast",
            "dependencies" => %{
              "static" => [
                "r:local.weather:0.1.0",
                %{"ref" => "r:local.tides:1.0.0", "optional" => true, "reason" => "Tides"}
              ]
            }
          },
          wasm: Cyfr.Test.Guests.wasm(:reagent)
        )

      {:ok, _} = Compendium.Registry.register_from_arca(ctx, dependent)

      # An inspection's entry is picked by whether its manifest declares
      # dependencies, whether the reference asked was its pinned one, and
      # include_readme.
      inspected =
        for {reference, readme, named} <- [
              {"r:local.weather:0.1.0", false, "entry"},
              {"r:local.weather", false, "resolved"},
              {"r:local.weather:0.1.0", true, "with_readme"},
              {"r:local.weather", true, "resolved_with_readme"},
              {"r:local.almanac:0.1.0", false, "with_dependencies"},
              {"r:local.almanac", false, "with_dependencies_resolved"},
              {"r:local.almanac:0.1.0", true, "with_dependencies_with_readme"},
              {"r:local.almanac", true, "with_dependencies_resolved_with_readme"}
            ],
            into: %{} do
          args = %{"reference" => reference, "include_readme" => readme}
          {named, held.("inspect", named, call.("inspect", args))}
        end

      assert %{"resolved_from" => "r:local.weather"} = inspected["resolved"]
      assert %{"readme" => nil} = inspected["with_readme"]

      assert %{"dependencies" => [_, _], "optional_missing" => ["r:local.tides:1.0.0"]} =
               inspected["with_dependencies"]

      held.("list", "rows", call.("list", %{}))
      held.("status", "entry", call.("status", reagent))

      # A manifest naming the entry it was copied from answers its lineage.
      offshoot =
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "offshoot", "0.1.0",
          manifest: %{
            "name" => "offshoot",
            "version" => "0.1.0",
            "forked_from" => "r:acme.upstream:1.0.0"
          },
          wasm: Cyfr.Test.Guests.wasm(:reagent)
        )

      {:ok, _} = Compendium.Registry.register_from_arca(ctx, offshoot)

      assert %{forked_from: "r:acme.upstream:1.0.0", upstream_superseded: false} =
               held.(
                 "status",
                 "lineage",
                 call.("status", %{"reference" => "r:local.offshoot:0.1.0"})
               )

      held.("status", "overview", call.("status", %{}))
      held.("categories", "roster", call.("categories", %{}))

      {:ok, row} = Compendium.Registry.get(ctx, "weather", "0.1.0", "local", "r")
      held.("get_blob", "blob", call.("get_blob", %{"digest" => row.digest}))

      held.(
        "read_resource",
        "metadata",
        call.("read_resource", %{"uri" => "compendium://entries/r:local.weather:0.1.0"})
      )

      held.(
        "read_resource",
        "asset",
        call.("read_resource", %{
          "uri" => "compendium://assets/t:local.weather:0.1.0/index.html"
        })
      )

      held.("create", "entry", call.("create", %{"name" => "answers-new", "kind" => "r"}))

      Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "acme", "upstream", "1.0.0",
        manifest: %{"name" => "upstream", "version" => "1.0.0", "publisher" => "acme"},
        wasm: false,
        files: [{"src/Cargo.toml", "[package]\nname = \"upstream\""}]
      )

      held.("fork", "entry", call.("fork", %{"reference" => "r:acme.upstream:1.0.0"}))

      preview = held.("removal", "preview", call.("removal", tincture))

      shown = %{
        "registrations" => Enum.map(preview.related, & &1.id),
        "answers" => preview.last
      }

      held.("delete", "receipt", call.("delete", Map.put(tincture, "shown", shown)))
    end
  end

  # What a version CYFR ships answers: its drift, its reset and the copy
  # of a newer shipped version.
  describe "what each action answers of a shipped entry" do
    setup %{ctx: ctx} do
      Arca.Cache.init()
      seed = Path.join(System.tmp_dir!(), "entry_seed_#{System.unique_integer([:positive])}")
      Prima.Test.Env.put_app_env(:arca, :seed_path, seed)
      on_exit(fn -> File.rm_rf!(seed) end)

      {:ok, _} =
        Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "almanac", "1.0.0",
          manifest: %{"version" => "1.0.0", "description" => "shipped"},
          wasm: Cyfr.Test.Guests.wasm(:reagent)
        )

      :ok
    end

    test "each success is its declared entry", %{ctx: ctx} do
      call = fn action, args -> entry(ctx, Map.put(args, "action", action)) end
      held = &Prima.Test.Answers.assert_answer(Provider, "entry", &1, &2, &3)
      shipped = %{"reference" => "r:local.almanac:1.0.0"}

      assert %{drift: "pristine"} = held.("status", "pristine", call.("status", shipped))

      unit = Compendium.EntryPath.version_dir("r", "local", "almanac", "1.0.0")
      Arca.Test.UnitFixtures.unit_write!(ctx, unit, "notes.txt", "edited")

      assert %{drift: "modified", diff: %{added: ["notes.txt"]}} =
               held.("status", "modified", call.("status", shipped))

      # A shipped copy whose manifest names the entry it was copied from.
      {:ok, _} =
        Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "chronicle", "1.0.0",
          manifest: %{
            "version" => "1.0.0",
            "description" => "shipped",
            "forked_from" => "r:acme.upstream:1.0.0"
          },
          wasm: Cyfr.Test.Guests.wasm(:reagent)
        )

      chronicle = %{"reference" => "r:local.chronicle:1.0.0"}
      held.("status", "pristine_lineage", call.("status", chronicle))

      unit = Compendium.EntryPath.version_dir("r", "local", "chronicle", "1.0.0")
      Arca.Test.UnitFixtures.unit_write!(ctx, unit, "notes.txt", "edited")
      held.("status", "modified_lineage", call.("status", chronicle))

      held.("reset", "receipt", call.("reset", shipped))

      Arca.Test.UnitFixtures.seed_entry!("r", "local", "almanac", "1.1.0",
        manifest: %{"version" => "1.1.0", "description" => "shipped"},
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )

      held.("pull", "shipped", call.("pull", %{"reference" => "r:local.almanac:1.1.0"}))
    end
  end

  # What the configured registry's REST answers become: a search of it, a
  # listing of it, and a release's deprecation and yank.
  describe "what each action answers of the registry's REST" do
    setup do
      stub = Cyfr.Test.HTTPStub.open()
      Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")
      {:ok, stub: stub}
    end

    test "each success is its declared entry", %{ctx: ctx, stub: stub} do
      call = fn ctx, action, args -> entry(ctx, Map.put(args, "action", action)) end
      held = &Prima.Test.Answers.assert_answer(Provider, "entry", &1, &2, &3)

      rows = [
        %{
          "id" => "ent_1",
          "name" => "weather",
          "version" => "0.2.0",
          "kind" => "r",
          "namespace_slug" => "local",
          "description" => "Forecasts",
          "tags" => [],
          "status" => "active"
        },
        %{"name" => "tides", "version" => "1.0.0", "kind" => "r", "namespace_slug" => "alice"}
      ]

      Cyfr.Test.HTTPStub.expect(stub, "GET", "/v1/entries", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{"entries" => rows, "total" => 2}))
      end)

      assert %{entries: [_, _]} =
               held.("search", "results", call.(ctx, "search", %{"source" => "remote"}))

      assert %{local_count: 2, remote_count: 1} =
               held.("search", "merged", call.(ctx, "search", %{"query" => "weather"}))

      assert %{total: 2} = held.("discover", "listing", call.(ctx, "discover", %{}))

      publisher = Cyfr.Test.RegistryStub.caller("entry_answers")
      registry = Compendium.RegistryHost.canonical_host()

      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          publisher,
          registry,
          "alice",
          "tok_answers",
          "personal"
        )

      for action <- ~w(deprecate yank) do
        Cyfr.Test.HTTPStub.expect_once(
          stub,
          "POST",
          "/v1/entries/alice/r/tides/1.0.0/#{action}",
          fn conn ->
            conn
            |> Plug.Conn.put_resp_header("content-type", "application/json")
            |> Plug.Conn.resp(200, Jason.encode!(%{"status" => action, "reason" => "v2"}))
          end
        )

        held.(
          action,
          "registry",
          call.(publisher, action, %{"reference" => "r:alice.tides:1.0.0", "reason" => "v2"})
        )
      end
    end
  end

  # What a registry's OCI store answers become: a pull, with and without
  # what its manifest depends on, and a push.
  describe "what each action answers of the registry's store" do
    setup {Cyfr.Test.RegistryStub, :start}

    @tag :capture_log
    test "each success is its declared entry", stub do
      held = &Prima.Test.Answers.assert_answer(Provider, "entry", &1, &2, &3)
      pull = fn reference -> entry(stub.a, %{"action" => "pull", "reference" => reference}) end

      # r:alice.forecast:1.0.0 declares the stub's own release, which the
      # caller does not hold yet.
      Cyfr.Test.RegistryStub.publish(stub.agent, "1.0.0",
        name: "forecast",
        config: %{"dependencies" => %{"static" => ["r:alice.pinned:1.0.0"]}}
      )

      assert %{failed_pulls: [], pulled_dependencies: ["r:alice.pinned:1.0.0"]} =
               held.("pull", "with_dependencies", pull.("r:alice.forecast:1.0.0"))

      Cyfr.Test.RegistryStub.publish(stub.agent, "1.0.0", name: "barometer")
      held.("pull", "registry", pull.("#{stub.registry}/alice/r/barometer:1.0.0"))

      {pusher, user} = Sanctum.TestContext.person!(stub.a, %{email: "answers@example.com"})

      {:ok, _} =
        Sanctum.Tenancy.Users.set_namespace(Arca.Test.SuiteBoot.instance(), user, "alice")

      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          pusher,
          stub.registry,
          "alice",
          "tok_a",
          "personal"
        )

      Cyfr.Test.RegistryStub.allow(stub.agent, ["Bearer tok_a"])

      # A push reads its component by digest, and the module's weather
      # reagent holds the same bytes: its unit is laid in the stub's
      # storage too, where the read finds it whichever row answers.
      Arca.Test.UnitFixtures.tenant_entry!(stub.ctx, "r", "local", "weather", "0.1.0",
        manifest: %{"name" => "weather", "version" => "0.1.0", "description" => "Forecasts"},
        wasm: stub.wasm
      )

      unit =
        Arca.Test.UnitFixtures.tenant_entry!(pusher, "r", "local", "answers-tool", "1.0.0",
          manifest: %{"name" => "answers-tool", "version" => "1.0.0", "description" => "Pushed"},
          wasm: stub.wasm
        )

      {:ok, _} = Compendium.Registry.register_from_arca(pusher, unit)

      held.(
        "push",
        "receipt",
        entry(pusher, %{"action" => "push", "reference" => "r:local.answers-tool:1.0.0"})
      )

      # The registry unreachable, a cached manifest answers, and the pull
      # says it may be stale.
      unreachable = "localhost:1"
      Prima.Test.Env.put_app_env(:cyfr, :oci_registry_url, unreachable)

      for name <- ~w(barometer forecast) do
        manifest = Cyfr.Test.RegistryStub.manifest_of(stub.agent, "1.0.0", name)

        :ok =
          Compendium.OCI.Cache.put_manifest(
            Arca.Test.SuiteBoot.instance(),
            unreachable,
            "alice/r/#{name}",
            "1.0.0",
            manifest,
            Prima.Digest.sha256(manifest)
          )
      end

      held.("pull", "registry_warned", pull.("#{unreachable}/alice/r/barometer:1.0.0"))
      held.("pull", "with_dependencies_warned", pull.("#{unreachable}/alice/r/forecast:1.0.0"))
    end
  end

  defp tool, do: Compendium.Providers.Entry.definition()

  # Every description of an action's answers, their fields' at any depth.
  defp answer_descriptions(operation),
    do: Enum.flat_map(Prima.Operation.entries(operation), &arg_descriptions/1)

  defp arg_descriptions(%Prima.Arg{description: text, type: type}),
    do: [text | type_descriptions(type)]

  defp type_descriptions({:record, fields}), do: Enum.flat_map(fields, &arg_descriptions/1)
  defp type_descriptions({kind, item}) when kind in [:array, :map], do: arg_descriptions(item)
  defp type_descriptions(_scalar), do: []
end
