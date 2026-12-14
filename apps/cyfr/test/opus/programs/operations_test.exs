# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.OperationsTest do
  use ExUnit.Case, async: false

  alias Opus.Programs.Operations

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    ctx = Sanctum.TestContext.local()

    # The entry the backends' env reads, disclosed: an environment hands it
    # to the process it starts.
    {:ok, _} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "gh-token",
        kind: "api_key",
        fields: %{"token" => "ghp_provider_test_0123456789"},
        destination: %{"hosts" => ["api.github.com"]},
        disclose: true
      })

    {:ok, ctx: ctx}
  end

  @program_config %{
    "talk" => "mcp",
    "command" => "npx -y @modelcontextprotocol/server-github",
    "env" => %{"GITHUB_PERSONAL_ACCESS_TOKEN" => "vault:gh-token"}
  }

  @program_row %{
    command: "npx -y @modelcontextprotocol/server-github",
    env: %{"GITHUB_PERSONAL_ACCESS_TOKEN" => "vault:gh-token"}
  }

  @untalked "'scratchy' talks terminal: CYFR speaks MCP only to an mcp program, so it has " <>
              "no tools to test or refresh"

  defp insert!(ctx, attrs) do
    {:ok, row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), Map.merge(%{cap: 0}, attrs))

    row
  end

  # A success held to the entry its action declares (`Prima.Operation`'s
  # `answers`), required fields and all.
  defp held(action, entry, result),
    do: Prima.Test.Answers.assert_answer(Operations, "programs", action, entry, result)

  # A programs controller against the scripted backends service, its
  # control plane put back however the test ends, registered before it is
  # taken.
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
    fake
  end

  test "every action of programs declares what it answers" do
    [tool] = Operations.tools()
    assert Enum.all?(tool.operations, &match?([_ | _], Prima.Operation.entries(&1)))
  end

  # An answer's words name no action of the tool but its own: a caller
  # shown one action learns of no other from what it answers.
  test "no answer's description names another action of programs" do
    [tool] = Operations.tools()
    actions = Enum.map(tool.operations, & &1.action)

    for op <- tool.operations,
        entry <- Prima.Operation.entries(op),
        word <- answer_words(entry) do
      refute word in (actions -- [op.action]), "#{op.action} #{entry.name}: #{word}"
    end
  end

  test "a program is refused while no backends service is configured", %{ctx: ctx} do
    refute Opus.Programs.running?()

    assert {:error, {:invalid_argument, message}} =
             Operations.handle("programs", ctx, %{
               "action" => "create",
               "name" => "piped",
               "config" => @program_config
             })

    assert message =~ "CYFR_LOCUS_BACKENDS_KEY"
    assert {:error, :not_found} = Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "piped")
  end

  test "a create names a talk the declaration enumerates, and the gate refuses another",
       %{ctx: ctx} do
    assert {:error, %Prima.Refusal{stage: :admission, reason: {:invalid_argument, message}}} =
             Sanctum.Gate.call_external("programs", Sanctum.TestContext.local(:api), %{
               "action" => "create",
               "name" => "piped",
               "config" => Map.put(@program_config, "talk", "ws")
             })

    assert message =~ "config.talk"
    assert {:error, :not_found} = Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "piped")
  end

  test "create refuses a talk that is none of terminal, mcp, brain and browser", %{ctx: ctx} do
    _fake = backends!()
    assert Opus.Programs.running?()

    assert {:error, {:invalid_argument, "config.talk must be terminal" <> _}} =
             Operations.handle("programs", ctx, %{
               "action" => "create",
               "name" => "piped",
               "config" => Map.put(@program_config, "talk", "remote")
             })

    assert {:error, :not_found} = Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "piped")
  end

  test "an add that names no talk is refused, and so is an update that names one",
       %{ctx: ctx} do
    _fake = backends!()
    actor = Sanctum.Context.actor(ctx)

    assert {:error, {:invalid_argument, "config.talk names how CYFR talks" <> _}} =
             Operations.handle("programs", ctx, %{
               "action" => "create",
               "name" => "piped",
               "config" => Map.delete(@program_config, "talk")
             })

    assert {:error, :not_found} = Arca.ProgramStorage.get(actor, "piped")

    row = insert!(ctx, Map.merge(@program_row, %{name: "scratchy", talk: "terminal"}))

    assert {:error, {:invalid_argument, "config.talk is set when a program is added" <> _}} =
             Operations.handle("programs", ctx, %{
               "action" => "update",
               "name" => "scratchy",
               "epoch" => row.epoch,
               "config" => Map.put(@program_config, "talk", "brain")
             })

    assert {:ok, %{talk: "terminal", epoch: epoch}} = Arca.ProgramStorage.get(actor, "scratchy")
    assert epoch == row.epoch
  end

  test "an open and a reset name the program, never a vault entry, and only a kept " <>
         "program's home resets",
       %{ctx: ctx} do
    for action <- ["open", "reset_home"] do
      assert {:error, %Prima.Refusal{stage: :admission, reason: {:invalid_argument, message}}} =
               Sanctum.Gate.call_external("programs", Sanctum.TestContext.local(:api), %{
                 "action" => action,
                 "name" => "claude",
                 "entry" => "vlt_01"
               })

      assert message =~ "entry", action
    end

    actor = Sanctum.Context.actor(ctx)

    {:ok, _} =
      Arca.ConnectionStorage.insert(actor, %{cap: 0, name: "webby", url: "https://x/mcp"})

    insert!(ctx, Map.merge(@program_row, %{name: "scratchy", talk: "terminal"}))

    assert {:error, {:invalid_argument, "'" <> _ = message}} =
             Operations.handle("programs", ctx, %{"action" => "reset_home", "name" => "scratchy"})

    assert message =~ "keeps no home"

    # A connection is no program: the programs tool finds none of its name.
    for name <- ["webby", "nobody"] do
      assert {:error, {:not_found, "Program", ^name}} =
               Operations.handle("programs", ctx, %{"action" => "reset_home", "name" => name})
    end
  end

  test "a reset beside a start says the program is starting, a dead service that the " <>
         "reset is unavailable",
       %{ctx: ctx} do
    fake = backends!()

    %{id: home} =
      insert!(ctx, %{
        name: "claude",
        talk: "terminal",
        home: "kept",
        command: "npx -y @anthropic-ai/claude",
        env: %{}
      })

    reset = fn ->
      with {:error, reason} <-
             Operations.handle("programs", ctx, %{"action" => "reset_home", "name" => "claude"}),
           do: {:error, Sanctum.Refusals.render(reason)}
    end

    # Locus answers `conflict` for a home an open is still preparing.
    Cyfr.Test.ScriptedBackends.refuse_once(fake, "home", "conflict")
    kept = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), home)
    beside_start = reset.()
    assert_receive {:control, "home", %{"op" => "reset", "home_id" => ^kept}, _fields}, 2_000
    after_start = reset.()
    held("reset_home", "reset", after_start)
    Cyfr.Test.ScriptedBackends.down(fake)
    service_down = reset.()

    assert %{beside_start: beside_start, after_start: after_start, service_down: service_down} ==
             %{
               beside_start:
                 {:error,
                  "The program is starting or its folder is being changed. " <>
                    "Try again when that has finished."},
               after_start:
                 {:ok, %{reset: "claude", id: home, emptied: "claude's folder (#{home})"}},
               service_down: {:error, "The folder reset is unavailable — retry shortly"}
             }
  end

  test "a reset that names the row it was drawn for resets that row alone: another row " <>
         "of the name is refused and nothing is sent",
       %{ctx: ctx} do
    fake = backends!()
    actor = Sanctum.Context.actor(ctx)
    kept = %{name: "claude", talk: "terminal", home: "kept", command: "claude", env: %{}}
    %{id: drawn} = insert!(ctx, kept)
    {:ok, _} = Arca.ProgramStorage.delete(actor, "claude")
    %{id: replacement} = insert!(ctx, kept)

    assert {:error, {:conflict, sentence}} =
             Operations.handle("programs", ctx, %{
               "action" => "reset_home",
               "name" => "claude",
               "id" => drawn
             })

    assert sentence =~ "no longer the program this was asked for"
    refute_received {:control, "home", %{"op" => "reset"}, _fields}

    assert {:ok, %{id: ^replacement}} =
             Operations.handle("programs", ctx, %{
               "action" => "reset_home",
               "name" => "claude",
               "id" => replacement
             })

    assert_receive {:control, "home", %{"op" => "reset"}, _fields}, 2_000
    _ = fake
  end

  test "a removal that names the row it was drawn for is refused for another row of the " <>
         "name, which stays",
       %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    %{id: drawn} = insert!(ctx, Map.merge(@program_row, %{name: "gh", talk: "terminal"}))
    {:ok, _} = Arca.ProgramStorage.delete(actor, "gh")
    %{id: replacement} = insert!(ctx, Map.merge(@program_row, %{name: "gh", talk: "terminal"}))

    assert {:error, {:conflict, sentence}} =
             Operations.handle("programs", ctx, %{
               "action" => "delete",
               "name" => "gh",
               "id" => drawn
             })

    assert sentence =~ "no longer the program this was asked for"
    assert {:ok, %{id: ^replacement}} = Arca.ProgramStorage.get(actor, "gh")
  end

  test "enabling an enabled program, or disabling a disabled one, changes nothing: its " <>
         "epoch stays and it answers changed false",
       %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    insert!(ctx, Map.merge(@program_row, %{name: "gh", talk: "terminal"}))
    {:ok, %{epoch: epoch}} = Arca.ProgramStorage.get(actor, "gh")
    toggle = &Operations.handle("programs", ctx, %{"action" => &1, "name" => "gh"})

    enabled = toggle.("enable")
    held("enable", "unchanged", enabled)
    assert {:ok, %{changed: false, enabled: true, epoch: ^epoch}} = enabled
    assert {:ok, %{epoch: ^epoch}} = Arca.ProgramStorage.get(actor, "gh")

    # A disable that moves it raises the epoch once and names what it
    # ended: nothing ran here.
    moved = epoch + 1
    disabled = toggle.("disable")
    held("disable", "changed", disabled)
    assert {:ok, %{changed: true, enabled: false, epoch: ^moved, ended: []}} = disabled
    disabled_again = toggle.("disable")
    held("disable", "unchanged", disabled_again)
    assert {:ok, %{changed: false, enabled: false, epoch: ^moved}} = disabled_again
    assert {:ok, %{epoch: ^moved, enabled: false}} = Arca.ProgramStorage.get(actor, "gh")
  end

  test "restart is for an enabled program only", %{ctx: ctx} do
    {:ok, _} =
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "webby",
        url: "https://x.com/mcp"
      })

    insert!(ctx, Map.merge(@program_row, %{name: "sleepy", talk: "mcp", enabled: false}))

    assert {:error, {:invalid_argument, "Program 'sleepy' is disabled" <> _}} =
             Operations.handle("programs", ctx, %{
               "action" => "restart",
               "name" => "sleepy"
             })

    # A connection is no program: the programs tool finds none of its name.
    for name <- ["webby", "nobody"] do
      assert {:error, {:not_found, "Program", ^name}} =
               Operations.handle("programs", ctx, %{
                 "action" => "restart",
                 "name" => name
               })
    end
  end

  # A program with no tools to discover is started again at its next epoch
  # and answers ready, with no tools and no error.
  test "a terminal program restarts ready at its next epoch", %{ctx: ctx} do
    %{epoch: epoch} = insert!(ctx, Map.merge(@program_row, %{name: "scratchy", talk: "terminal"}))
    moved = epoch + 1

    restarted =
      Operations.handle("programs", ctx, %{"action" => "restart", "name" => "scratchy"})

    held("restart", "ready", restarted)
    assert {:ok, %{action: "restarted", status: "ready", epoch: ^moved} = answer} = restarted
    refute Map.has_key?(answer, :error)
  end

  # An mcp program whose handshake the backends service refuses lists no
  # tools, and is saved all the same: a create, an update and a restart
  # each answer it failed, status error with the service's reason.
  test "an mcp program whose handshake is refused answers failed to a create, an update " <>
         "and a restart",
       %{ctx: ctx} do
    fake = backends!()
    Cyfr.Test.ScriptedBackends.refuse_always(fake, "initialize", "bad_request")
    actor = Sanctum.Context.actor(ctx)
    refused = "the backends service refused (bad_request)"

    created =
      Sanctum.TestContext.confirming(ctx, fn person ->
        Operations.handle("programs", person, %{
          "action" => "create",
          "name" => "piped",
          "config" => @program_config
        })
      end)

    held("create", "failed", created)
    assert {:ok, %{status: "error", error: ^refused, epoch: 1} = answer} = created
    refute Map.has_key?(answer, :tool_names)
    assert {:ok, %{epoch: 1}} = Arca.ProgramStorage.get(actor, "piped")

    updated =
      Sanctum.TestContext.confirming(ctx, fn person ->
        Operations.handle("programs", person, %{
          "action" => "update",
          "name" => "piped",
          "epoch" => 1,
          "config" => Map.delete(@program_config, "talk")
        })
      end)

    held("update", "failed", updated)
    assert {:ok, %{status: "error", error: ^refused, epoch: 2}} = updated

    restarted =
      Operations.handle("programs", ctx, %{"action" => "restart", "name" => "piped"})

    held("restart", "failed", restarted)

    assert {:ok, %{action: "restarted", status: "error", error: ^refused, epoch: 3}} =
             restarted
  end

  test "a restart refused for ownership answers the ownership refusal and keeps the epoch",
       %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    insert!(ctx, Map.merge(@program_row, %{name: "kept", talk: "mcp"}))

    {:ok, %{epoch: epoch}} = Arca.ProgramStorage.get(actor, "kept")
    on_exit(fn -> Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed) end)
    Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

    assert {:error, :not_owner} =
             Operations.handle("programs", ctx, %{"action" => "restart", "name" => "kept"})

    assert {:ok, %{epoch: ^epoch}} = Arca.ProgramStorage.get(actor, "kept")
  end

  test "get shows the warnings a stored definition carries, and none when it carries none",
       %{ctx: ctx} do
    expanding = "npx server --token ${GITHUB_PERSONAL_ACCESS_TOKEN}"

    for {name, command} <- [{"warned", expanding}, {"quiet", @program_row.command}] do
      insert!(
        ctx,
        Map.merge(@program_row, %{name: name, talk: "mcp", enabled: false, command: command})
      )
    end

    warned = Operations.handle("programs", ctx, %{"action" => "get", "name" => "warned"})
    held("get", "program", warned)
    assert {:ok, %{warnings: [warning]}} = warned

    assert warning ==
             "The command expands GITHUB_PERSONAL_ACCESS_TOKEN, a vault-bound env name: " <>
               "the value is placed on the command line, where every process " <>
               "of the program's own session can read it; the " <>
               "safe route is to let the program read it from its environment."

    assert {:ok, %{warnings: []}} =
             Operations.handle("programs", ctx, %{"action" => "get", "name" => "quiet"})
  end

  test "get answers the timeout the client waits, the default when none is stored",
       %{ctx: ctx} do
    insert!(ctx, Map.merge(@program_row, %{name: "unset", talk: "mcp", enabled: false}))

    insert!(
      ctx,
      Map.merge(@program_row, %{name: "set", talk: "mcp", enabled: false, timeout_ms: 5_000})
    )

    assert {:ok, %{config: %{"timeout_ms" => 30_000}}} =
             Operations.handle("programs", ctx, %{"action" => "get", "name" => "unset"})

    assert {:ok, %{config: %{"timeout_ms" => 5_000}}} =
             Operations.handle("programs", ctx, %{"action" => "get", "name" => "set"})
  end

  test "an add beyond the cap programs and connections share is refused as a limit reached",
       %{ctx: ctx} do
    _fake = backends!()
    Cyfr.Test.Settings.put("max_external_servers_per_athanor", 2)
    insert!(ctx, Map.merge(@program_row, %{name: "held", talk: "mcp"}))

    {:ok, _connection} =
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "linked",
        url: "https://api.github.com/mcp"
      })

    assert {:error, reason} =
             Sanctum.TestContext.confirming(ctx, fn person ->
               Operations.handle("programs", person, %{
                 "action" => "create",
                 "name" => "third",
                 "config" => @program_config
               })
             end)

    assert reason == {:limit_reached, :max_external_servers_per_athanor, 2}
    assert %Prima.Refusal{class: :rate_limited} = Prima.Refusal.classify(reason)
    assert {:error, :not_found} = Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "third")
  end

  test "an add whose name a connection holds is refused as a conflict naming both kinds",
       %{ctx: ctx} do
    _fake = backends!()

    {:ok, _connection} =
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "claude-code",
        url: "https://api.github.com/mcp"
      })

    assert {:error, {:conflict, sentence} = reason} =
             Sanctum.TestContext.confirming(ctx, fn person ->
               Operations.handle("programs", person, %{
                 "action" => "create",
                 "name" => "claude-code",
                 "config" => @program_config
               })
             end)

    assert sentence ==
             "'claude-code' is already used by a program or a connection: " <>
               "change that one or choose another name"

    assert %Prima.Refusal{class: :conflict} = Prima.Refusal.classify(reason)

    assert {:error, :not_found} =
             Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "claude-code")
  end

  test "list names the talk and the vault entries the env reads", %{ctx: ctx} do
    insert!(ctx, Map.merge(@program_row, %{name: "listed", talk: "mcp"}))

    listed = Operations.handle("programs", ctx, %{"action" => "list"})
    held("list", "programs", listed)
    assert {:ok, %{programs: [program], count: 1}} = listed

    assert %{name: "listed", talk: "mcp", vault_refs: ["gh-token"]} = program
    refute Map.has_key?(program, :url)
  end

  test "a terminal program is skipped by a refresh of all, and refused by name as having no " <>
         "tools",
       %{ctx: ctx} do
    insert!(ctx, Map.merge(@program_row, %{name: "scratchy", talk: "terminal"}))

    refreshed = Operations.handle("programs", ctx, %{"action" => "refresh", "all" => true})
    held("refresh", "all", refreshed)
    assert {:ok, %{refreshed: [], failed: []}} = refreshed

    assert {:error, {:invalid_argument, @untalked}} =
             Operations.handle("programs", ctx, %{"action" => "refresh", "name" => "scratchy"})
  end

  # An omitted or blank name is not the batch: a call that names neither
  # one program nor all refreshes nothing, and neither does one that names
  # both.
  test "a refresh naming no program, a blank one, or a name and all is refused",
       %{ctx: ctx} do
    insert!(ctx, Map.merge(@program_row, %{name: "listed", talk: "mcp"}))

    refused =
      {:error,
       {:invalid_argument,
        "Name one program to refresh, or send all: true for every enabled one, not both"}}

    for args <- [
          %{},
          %{"name" => ""},
          %{"name" => "  "},
          %{"all" => false},
          %{"name" => "listed", "all" => true}
        ] do
      assert {args, refused} ==
               {args, Operations.handle("programs", ctx, Map.put(args, "action", "refresh"))}
    end
  end

  test "a terminal program is refused by name as having no tools when tested", %{ctx: ctx} do
    insert!(ctx, Map.merge(@program_row, %{name: "scratchy", talk: "terminal"}))

    assert {:error, {:invalid_argument, @untalked}} =
             Operations.handle("programs", ctx, %{"action" => "test", "name" => "scratchy"})
  end

  test "a disabled terminal program tested or refreshed by name is refused for its talk, " <>
         "not as disabled",
       %{ctx: ctx} do
    insert!(ctx, Map.merge(@program_row, %{name: "scratchy", talk: "terminal", enabled: false}))
    untalked = {:error, {:invalid_argument, @untalked}}

    for action <- ["test", "refresh"] do
      assert {action, untalked} ==
               {action,
                Operations.handle("programs", ctx, %{"action" => action, "name" => "scratchy"})}
    end
  end

  # The words of an answer's description and its fields', at every depth.
  defp answer_words(%Prima.Arg{description: description, type: type}) do
    words = (description || "") |> String.downcase() |> String.split(~r/[^a-z_]+/, trim: true)

    words ++
      case type do
        {:record, fields} -> Enum.flat_map(fields, &answer_words/1)
        {kind, item} when kind in [:array, :map] -> answer_words(item)
        _scalar -> []
      end
  end
end
