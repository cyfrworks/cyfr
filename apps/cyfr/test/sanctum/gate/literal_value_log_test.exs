# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.LiteralValueLogTest do
  @moduledoc """
  A secret written as a connection's header or a program's setting, where a
  vault reference belongs, is in no row the call leaves, whatever the header
  or the setting is called: the call log holds its length, whether
  the owner refuses it or stores it, and the reference beside it as it was
  written. One in a connection's address or a program's command is in no
  row but its own either, the calls that read it back included.

  Each name here is one the redaction vocabulary does not know, so the
  declaration alone (`Prima.Arg`'s `bulk: :literal`) keeps the value out.
  """

  use ExUnit.Case, async: false

  @secret "sk-literal-canary-0123456789"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local(:prism)}
  end

  defp measured(bytes), do: %{"not_kept_bytes" => byte_size(bytes)}

  # The call's answer and its row, every column of it as text.
  defp called(ctx, tool, args) do
    call_id = Prima.UUID7.generate_id("call")
    answer = Sanctum.Gate.call_external(tool, ctx, args, call_id: call_id)
    row = Arca.Repo.get(Arca.Schemas.CallLog, call_id)
    {answer, row, inspect(Map.from_struct(row), limit: :infinity, printable_limit: :infinity)}
  end

  # The tables whose rows hold `value`, among all the store's schemas.
  defp holding(value) do
    tables =
      for module <- Application.spec(:arca, :modules),
          Code.ensure_loaded?(module),
          function_exported?(module, :__schema__, 1),
          table = module.__schema__(:source),
          uniq: true,
          do: table

    assert "call_logs" in tables and "decision_logs" in tables

    Enum.filter(tables, fn table ->
      {:ok, %{rows: rows}} = Arca.Repo.query(~s(SELECT * FROM "#{table}"))
      inspect(rows, limit: :infinity, printable_limit: :infinity) =~ value
    end)
  end

  defp connection(ctx) do
    {:ok, row} =
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "hub",
        url: "https://127.0.0.1:9/mcp",
        headers: %{},
        enabled: false
      })

    row
  end

  # A programs controller against the scripted backends service: without one
  # a create is refused before its owner reads the settings.
  defp backends! do
    on_exit(fn ->
      Arca.ControlPlane.forget_generation(Arca.Test.SuiteBoot.instance())
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
    end)

    root = :crypto.strong_rand_bytes(32)
    fake = Cyfr.Test.ScriptedBackends.start(self(), root)

    Cyfr.Test.ScriptedBackends.supervise_controller(
      url: fake.url,
      root: root,
      tick_ms: 3_600_000
    )

    assert_receive {:control, "reconcile", _reconcile, _fields}, 2_000
  end

  test "a header the owner refuses is in no table, and its call's row names the reference beside it",
       %{ctx: ctx} do
    refute Prima.Sanitizer.sensitive_key?("X-Key")
    row = connection(ctx)

    {answer, logged, text} =
      called(ctx, "connections", %{
        "action" => "update",
        "name" => "hub",
        "id" => row.id,
        "epoch" => row.epoch,
        "config" => %{
          "url" => "https://127.0.0.1:9/mcp",
          "headers" => %{"X-Key" => @secret, "X-Hub" => "Bearer vault:hub-entry"}
        }
      })

    assert {:error, "Header 'X-Key' looks like a credential" <> _} = answer
    assert logged.status == "error"
    refute text =~ @secret
    assert holding(@secret) == []

    assert Jason.decode!(logged.input)["config"]["headers"] == %{
             "X-Key" => measured(@secret),
             "X-Hub" => "Bearer vault:hub-entry"
           }
  end

  test "a header the owner stores is in its connection's row alone", %{ctx: ctx} do
    row = connection(ctx)

    {answer, logged, text} =
      called(ctx, "connections", %{
        "action" => "update",
        "name" => "hub",
        "id" => row.id,
        "epoch" => row.epoch,
        "config" => %{"url" => "https://127.0.0.1:9/mcp", "headers" => %{"X-Plain" => @secret}}
      })

    assert {:ok, _saved} = answer
    assert logged.status == "success"
    refute text =~ @secret
    assert holding(@secret) == ["connections"]
  end

  test "a program's setting the owner refuses is in no table, and its call's row names the " <>
         "reference beside it",
       %{ctx: ctx} do
    refute Prima.Sanitizer.sensitive_key?("MY_PAT")
    backends!()

    {answer, logged, text} =
      called(ctx, "programs", %{
        "action" => "create",
        "name" => "gh",
        "config" => %{
          "talk" => "mcp",
          "command" => "npx -y @example/gh",
          "env" => %{"MY_PAT" => @secret, "HUB" => "vault:hub-entry"}
        }
      })

    assert {:error, refused} = answer
    assert inspect(refused) =~ "must reference a vault entry"
    assert logged.status == "error"
    refute text =~ @secret
    assert holding(@secret) == []

    assert Jason.decode!(logged.input)["config"]["env"] == %{
             "MY_PAT" => measured(@secret),
             "HUB" => "vault:hub-entry"
           }
  end

  test "a secret written before or after a reference is in no table", %{ctx: ctx} do
    backends!()

    for value <- [
          @secret <> " vault:hub-entry",
          "vault:hub-entry " <> @secret,
          "vault:hub-entry\n" <> @secret,
          "Bearer " <> @secret <> " vault:hub-entry"
        ] do
      {answer, logged, text} =
        called(ctx, "programs", %{
          "action" => "create",
          "name" => "gh",
          "config" => %{
            "talk" => "mcp",
            "command" => "npx -y @example/gh",
            "env" => %{"MY_PAT" => value}
          }
        })

      assert {:error, _refused} = answer
      refute text =~ @secret
      assert Jason.decode!(logged.input)["config"]["env"] == %{"MY_PAT" => measured(value)}
    end

    assert holding(@secret) == []
  end

  test "a call refused at the gate keeps it out too, its config of another shape included",
       %{ctx: ctx} do
    for config <- [%{"env" => "MY_PAT=" <> @secret}, %{"env" => [@secret]}, "MY_PAT=" <> @secret] do
      {answer, logged, text} =
        called(ctx, "programs", %{"action" => "create", "name" => "gh", "config" => config})

      assert {:error, _refused} = answer
      assert logged.status == "error"
      refute text =~ @secret
    end

    assert holding(@secret) == []
  end

  # A key may stand anywhere in an address or a command, under any name or
  # none, so the call's row holds the length of either, as it was sent and
  # as it is answered, on a call the owner refuses too.
  test "an address and a command are in their rows alone, and the calls that write and read them hold their lengths",
       %{ctx: ctx} do
    address = "https://127.0.0.1:9/" <> @secret <> "/mcp"
    row = connection(ctx)

    {answer, logged, text} =
      called(ctx, "connections", %{
        "action" => "update",
        "name" => "hub",
        "id" => row.id,
        "epoch" => row.epoch,
        "config" => %{"url" => address, "headers" => %{}}
      })

    assert {:ok, %{url: ^address}} = answer
    assert logged.status == "success"
    refute text =~ @secret
    assert Jason.decode!(logged.input)["config"]["url"] == measured(address)
    assert Jason.decode!(logged.output)["url"] == measured(address)

    for read <- [%{"action" => "list"}, %{"action" => "get", "name" => "hub"}] do
      {{:ok, shown}, logged, text} = called(ctx, "connections", read)
      assert inspect(shown) =~ @secret
      assert logged.status == "success"
      refute text =~ @secret
    end

    {{:error, _refused}, _logged, text} =
      called(ctx, "connections", %{
        "action" => "create",
        "name" => "hub2",
        "config" => %{"url" => "ftp://example.com/" <> @secret}
      })

    refute text =~ @secret
    assert holding(@secret) == ["connections"]

    command = "npx -y @example/gh --api-key " <> @secret

    {:ok, _row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "gh",
        talk: "terminal",
        enabled: false,
        home: "scratch",
        command: command,
        env: %{}
      })

    {{:ok, shown}, logged, text} = called(ctx, "programs", %{"action" => "get", "name" => "gh"})
    assert inspect(shown) =~ @secret
    assert logged.status == "success"
    refute text =~ @secret
    assert Jason.decode!(logged.output)["config"]["command"] == measured(command)

    {{:error, _refused}, logged, text} =
      called(ctx, "programs", %{
        "action" => "create",
        "name" => "gh",
        "config" => %{"talk" => "terminal", "command" => command, "env" => %{}}
      })

    refute text =~ @secret
    assert Jason.decode!(logged.input)["config"]["command"] == measured(command)
    assert Enum.sort(holding(@secret)) == ["connections", "programs"]
  end

  @refused_words "Header 'X-Office-Password' looks like a credential and must reference a vault entry — " <>
                   "use \"vault:ENTRY\" (a single-field vault entry)"

  test "a connection that stores a password header works as it did, and is refused as it is saved again",
       %{ctx: ctx} do
    stub = Cyfr.Test.HTTPStub.open()
    me = self()

    Cyfr.Test.HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
      send(me, {:sent, Plug.Conn.get_req_header(conn, "x-office-password")})
      Plug.Conn.resp(conn, 400, "Bad Request")
    end)

    on_exit(fn ->
      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "old",
        ctx.athanor_id
      )
    end)

    url = "http://127.0.0.1:#{stub.port}/mcp"
    actor = Sanctum.Context.actor(ctx)

    {:ok, _} =
      Arca.ConnectionStorage.insert(actor, %{
        cap: 0,
        name: "old",
        url: url,
        enabled: false,
        headers: %{"X-Office-Password" => @secret}
      })

    # Enabled, shown and tested as before: the header goes out as stored.
    {answer, _, text} = called(ctx, "connections", %{"action" => "enable", "name" => "old"})
    assert {:ok, %{enabled: true}} = answer
    refute text =~ @secret

    {_tested, _, text} = called(ctx, "connections", %{"action" => "test", "name" => "old"})
    refute text =~ @secret
    assert_received {:sent, [@secret]}

    {got, _, text} = called(ctx, "connections", %{"action" => "get", "name" => "old"})
    assert {:ok, %{epoch: epoch, config: %{"headers" => %{"X-Office-Password" => "[set]"}}}} = got
    refute text =~ @secret

    # Saved again, the header kept or typed: one refusal, and the row as it was.
    {:ok, before} = Arca.ConnectionStorage.get(actor, "old")

    for {config, extra} <- [
          {%{"url" => url <> "/v2", "headers" => %{}},
           %{"keep_headers" => ["X-Office-Password"]}},
          {%{"url" => url, "headers" => %{"X-Office-Password" => @secret <> "-new"}}, %{}}
        ] do
      {answer, logged, text} =
        called(
          ctx,
          "connections",
          Map.merge(
            %{"action" => "update", "name" => "old", "epoch" => epoch, "config" => config},
            extra
          )
        )

      assert answer == {:error, @refused_words}
      assert logged.status == "error"
      refute text =~ @secret
      assert {:ok, ^before} = Arca.ConnectionStorage.get(actor, "old")
    end

    assert holding(@secret) == ["connections"]
    assert holding(@secret <> "-new") == []
  end
end
