# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/caller_host_helper.exs", __DIR__)
Code.require_file("support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.GoneEntryWordsTest do
  @moduledoc """
  What a run that names a vault entry that is gone meets, and the words
  every reader of it is given: the sentence a stopped run fails with says
  a question waits, for whom and where, and nothing of what an answer
  does, since a card with no fitting entry offers no Always; the guides
  say what an always covers, that a standing don't allow still refuses,
  and that a deleted name is refused at the next start.
  """
  use ExUnit.Case, async: false
  alias Cyfr.Test.{Guests, TwoServices}
  alias Cyfr.Test.NestedExecution, as: Probe
  @moduletag :capture_log
  @moduletag timeout: 180_000
  @attached_probe Path.expand("../../../../../tests/wasm/probe/probe.wasm", __DIR__)
  @attached_probe_wit Path.expand("../../../../../tests/wasm/probe/wit", __DIR__)
  @in_turn "test:probe/api@0.1.0#in-turn"
  @entry_secrets %{
    "Work" => "sk-account-work-8a3f",
    "Home" => "sk-account-home-2d7b"
  }

  defmodule Upstream do
    @moduledoc """
    A loopback upstream: every request it receives is told to the test,
    with its path and headers, and answered.
    """
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, %{parent: parent}) do
      send(parent, {:upstream, %{path: conn.request_path, headers: conn.req_headers}})
      send_resp(conn, 200, "hello from upstream")
    end
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    Prima.Test.Env.put_app_env(
      :arca,
      :test_storage,
      {:local,
       Path.join(System.tmp_dir!(), "gone-entry-words-#{System.unique_integer([:positive])}")}
    )

    Cyfr.Test.Sandbox.stop_work_on_exit()
    _ = Sanctum.TestContext.owner!()

    person =
      Sanctum.TestContext.issuer!(%{
        Sanctum.TestContext.local(:prism)
        | user_id: Arca.Test.Actor.owner_id()
      })

    Sanctum.TestContext.ready!(person.athanor_id)
    :ok = Probe.publish_probe!(person)
    port = upstream!()
    "r:local." <> name = probe = publish_attached_probe!(person)
    app = publish_app!(person, probe)
    work = entry!(person, port, "Work", @entry_secrets["Work"])

    request = %{
      "function" => @in_turn,
      "args" => %{
        "ops" => [
          %{
            "fetch" => %{
              "method" => "get",
              "url" => "http://127.0.0.1:#{port}/hello",
              "headers" => [["accept", "text/plain"]],
              "body" => "",
              "fill" => 0,
              "connection" => "api_key",
              "end" => true
            }
          }
        ]
      }
    }

    runner = fn ctx, opts, connection ->
      steps =
        Probe.steps([
          %{"call" => Probe.run(request, reference: probe <> ":1.0.0", connection: connection)}
        ])

      # A visit's run is its tincture's dependency, rooted at the tincture
      # (`Opus.Tincture`); any other is a root of its own.
      result =
        case Keyword.pop(opts, :tincture) do
          {nil, opts} -> Opus.run_root(ctx, app <> ":1.0.0", steps, opts)
          {tincture, opts} -> Opus.run_root_edge(ctx, tincture, app <> ":1.0.0", steps, opts)
        end

      TwoServices.settled!()
      result
    end

    {:ok, person: person, port: port, work: work, run: runner, name: name, app: app}
  end

  defp origin(person, :key, _app) do
    {:ok, %{api_key: raw}} =
      Sanctum.TestContext.create_key(person, %{name: "gone-entry-words", scope: ["execute"]})

    {:ok, key} =
      Sanctum.Caller.establish(person.instance, {:api_key, raw},
        client_ip: "127.0.0.1",
        via: :mcp
      )

    {Sanctum.TestContext.via(key, :mcp), []}
  end

  defp origin(person, :visit, app) do
    {visitor, _} =
      Sanctum.TestContext.person!(%{
        Sanctum.TestContext.local(:prism)
        | user_id: "local|local|visitor"
      })

    refute visitor.user_id == person.user_id
    {tincture, share_use} = Cyfr.Test.Visit.open!(person, visitor, "mail", app)

    {person,
     [
       tincture: tincture,
       caller: {:tincture, %{publisher: "local", name: "mail"}},
       share_use: share_use
     ]}
  end

  for path <- [:key, :visit] do
    test "the #{path} message offers only choices the owner can actually make", %{
      person: person,
      work: work,
      run: run,
      app: app
    } do
      {ctx, opts} = origin(person, unquote(path), app)
      assert {:ok, _} = Sanctum.Vault.revoke(person, work.id)

      assert {:error, %Prima.Refusal{class: :confirmation_required, message: message}} =
               run.(ctx, opts, "Work")

      assert {:ok, [%{ref: ref, state: "left", entries: [], preview: preview}]} =
               Sanctum.Questions.pending(person)

      assert {:ok, %{questions: [entry]}} =
               PrismWeb.Ops.call_tool(person, "question.pending", %{"ref" => ref})

      assert {:ok, prompt} = PrismWeb.SystemLayer.Prompt.question(entry)
      assert [] == PrismWeb.SystemLayer.Question.offered(prompt)
      refute_received {:upstream, _}
      owner = Sanctum.Tenancy.Users.public_name(person.instance, person.user_id)

      {:ok, line} = Prima.Question.Line.decode(preview.line)
      asker = Prima.EntryRef.build("r", preview.publisher, preview.name)

      assert message ==
               if(unquote(path) == :visit,
                 do: Opus.Close.visit_stopped_at_line(owner),
                 else: Opus.Close.stopped_at_line(asker, line)
               )

      refute message =~ "always"
    end
  end

  test "an always for a key covers its runs that use the entry chosen: one naming a revoked " <>
         "entry asks again, and the integration guide says so",
       %{person: person, port: port, work: work, run: run} do
    {ctx, opts} = origin(person, :key, nil)
    home = entry!(person, port, "Home", @entry_secrets["Home"])
    assert {:ok, _} = Sanctum.Vault.revoke(person, work.id)
    assert {:error, reason} = run.(ctx, opts, "Work")

    assert {:ok, [%{ref: ref, state: "left", entries: [%{name: "Home"}]}]} =
             Sanctum.Questions.pending(person)

    {:ok, always} = Prima.Question.Answer.decode(%{"effect" => "allow", "lasts" => "always"})
    assert {:ok, _} = Sanctum.Questions.answer(person, ref, always, %{vault_entry_id: home.id})
    assert {:ok, []} = Sanctum.Questions.pending(person)
    retry = run.(ctx, opts, "Work")
    assert {:error, ^reason} = retry

    assert {:ok, [%{ref: next, state: "left", entries: [%{name: "Home", allowed: true}]}]} =
             Sanctum.Questions.pending(person)

    refute next == ref
    refute_received {:upstream, _}
    guide = File.read!(Path.expand("../../../../../integration-guide.md", __DIR__))

    promises =
      guide
      |> String.split("\n")
      |> Enum.filter(fn line ->
        String.contains?(line, [
          "the key's next runs go through",
          "always for the key lets its next runs through"
        ])
      end)

    assert promises == []

    covers =
      "covers its later runs that ask the same and use the entry chosen there, if any, " <>
        "with no card; a run that names another entry, a gone one included, asks"

    assert length(String.split(guide, covers)) == 4
  end

  test "a key's next unnamed run and a run naming the chosen live entry use it",
       %{person: person, port: port, run: run} do
    {ctx, opts} = origin(person, :key, nil)
    home = entry!(person, port, "Home", @entry_secrets["Home"])
    assert {:error, _} = run.(ctx, opts, "Home")
    assert {:ok, [%{ref: ref, state: "left"}]} = Sanctum.Questions.pending(person)
    {:ok, always} = Prima.Question.Answer.decode(%{"effect" => "allow", "lasts" => "always"})
    assert {:ok, _} = Sanctum.Questions.answer(person, ref, always, %{vault_entry_id: home.id})

    for connection <- [nil, "Home"] do
      assert {:ok, %{status: :completed}} = run.(ctx, opts, connection)
      assert upstream_key!() == @entry_secrets["Home"]
      assert {:ok, []} = Sanctum.Questions.pending(person)
    end
  end

  test "the caller's standing deny still decides a revoked line",
       %{person: person, name: name, work: work, run: run} do
    {ctx, opts} = origin(person, :key, nil)
    line = "credential api_key 127.0.0.1"
    assert {:ok, _} = Sanctum.Vault.revoke(person, work.id)
    assert :ok = Opus.Admission.connection(person, "Work")

    assert {:ok, _} =
             Sanctum.Questions.set(
               person,
               "local",
               name,
               line,
               Sanctum.Questions.line_digest(line),
               %Prima.Question.Standing{effect: :deny, caller: {:key, ctx.api_key_id}},
               nil
             )

    result = run.(ctx, opts, "Work")
    assert {:ok, []} = Sanctum.Questions.pending(person)
    refute_received {:upstream, _}
    assert inspect(result) =~ "line_denied"
    {:ok, tool} = Sanctum.Catalog.get_tool("execution")
    description = get_in(tool.input_schema, ["properties", "connection", "description"])
    assert is_binary(description)

    assert description =~
             "a revoked entry's name passes, and its credential line asks, unless your standing " <>
               "\"don't allow\" for that caller refuses it"
  end

  test "a deleted name is refused on the next admission, never asked again while absent",
       %{person: person, work: work, run: run} do
    {ctx, opts} = origin(person, :key, nil)
    assert :ok = Opus.Admission.connection(person, "Work")
    assert {:ok, _took} = Sanctum.Vault.delete(person, work.id)
    assert {:error, :connection_not_granted} = Opus.Admission.connection(person, "Work")

    assert {:ok, %{output: [%{"err" => %{"refused" => %{"kind" => "connection_not_granted"}}}]}} =
             run.(ctx, opts, "Work")

    assert {:ok, []} = Sanctum.Questions.pending(person)
    refute_received {:upstream, _}
    guide = File.read!(Path.expand("../../../../../reagent-guide.md", __DIR__))

    sentence =
      guide
      |> String.split("A named entry that is gone by the line")
      |> List.last()
      |> String.split(". ")
      |> hd()

    refute sentence =~ "deleted after the run began" and sentence =~ "again at each run until"

    assert guide =~
             "a deleted entry's name asks only in a run already started, and the next start " <>
               "refuses it, `connection_not_granted`, with no card"
  end

  defp upstream! do
    upstream =
      start_supervised!(
        {Bandit,
         plug: {Upstream, %{parent: self()}},
         scheme: :http,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(upstream)
    port
  end

  # The `x-api-key` the upstream's next request carried.
  defp upstream_key! do
    receive do
      {:upstream, %{path: "/hello", headers: headers}} ->
        [key] = for {"x-api-key", value} <- headers, do: value
        key
    after
      10_000 -> flunk("the upstream received nothing")
    end
  end

  # The runtime's test reagent, published as a reagent of the person's own
  # whose need `api_key` is attached to its request as an `x-api-key`
  # header.
  defp publish_attached_probe!(ctx) do
    name = "entry-probe-#{System.unique_integer([:positive])}"

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "needs" => %{
        "api_key" => %{
          "type" => "api_key:upstream.test",
          "reason" => "to call the upstream with your key",
          "fields" => ["KEY"],
          "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"},
          "hosts" => ["127.0.0.1"]
        }
      },
      "caps" => %{
        "egress" => %{
          "domains" => ["127.0.0.1"],
          "methods" => ["GET"],
          "schemes" => ["http"],
          "private_ips" => ["127.0.0.1"]
        }
      }
    }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        File.read!(@attached_probe),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: Probe.wit_unit_files(@attached_probe_wit)
      )

    "r:local." <> name
  end

  # An app of the person's own, the nested probe's bytes, which calls
  # `probe` as its one dependency.
  defp publish_app!(ctx, probe) do
    name = "entry-app-#{System.unique_integer([:positive])}"

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "dependencies" => %{"static" => [%{"ref" => probe}]}
    }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Guests.wasm(:nested_probe),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: Guests.unit_files(:nested_probe)
      )

    "r:local." <> name
  end

  # The person's own attach-only entry `name` of the probe's provider,
  # holding `secret`, to the upstream.
  defp entry!(ctx, port, name, secret) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: name,
        kind: "api_key",
        provider_hint: "upstream.test",
        fields: %{"KEY" => secret},
        destination: %{
          "hosts" => ["127.0.0.1"],
          "scheme" => "http",
          "port" => port,
          "methods" => ["GET"]
        }
      })

    entry
  end
end
