# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.DefinitionTest do
  @moduledoc """
  A program's definition: one command that names no vault entry, env names that are neither malformed nor reserved,
  and env values that are vault templates except for the non-secret names
  that may hold literals; a command that places a vault-bound value on the
  command line is accepted and warned of. A program is one kind, whatever
  CYFR talks to it as, every one defined and run by the same rules.
  """
  use ExUnit.Case, async: true

  alias Opus.Programs.Definition

  defp config(overrides \\ %{}) do
    Map.merge(
      %{
        "command" => "npx -y @modelcontextprotocol/server-github",
        "env" => %{
          "GITHUB_PERSONAL_ACCESS_TOKEN" => "Bearer vault:gh-token",
          "NODE_ENV" => "production"
        }
      },
      overrides
    )
  end

  defp token(command, env \\ %{"GITHUB_PERSONAL_ACCESS_TOKEN" => "vault:gh-token"}) do
    %{"command" => command, "env" => env}
  end

  defp refused(config) do
    assert {:error, {:invalid_argument, message}} = Definition.validate(config)
    message
  end

  test "a valid config is answered as its definition, with an absent env as an empty map" do
    assert {:ok, definition} = Definition.validate(config(%{"timeout_ms" => 5_000}))
    assert definition == config()

    bare = %{"command" => "npx -y @modelcontextprotocol/server-filesystem /tmp"}
    assert {:ok, %{"command" => _, "env" => %{}}} = Definition.validate(bare)
  end

  test "a program is one command and one environment: a backends list is an unknown key" do
    assert refused(%{"backends" => [config()]}) =~ "unknown keys: backends"
    assert refused(config(%{"cwd" => "/"})) =~ "unknown keys: cwd"
    assert refused(nil) =~ "must be an object"
    assert Definition.program_name() == "program"
  end

  test "a command is a non-empty string that names no vault entry" do
    assert refused(config(%{"command" => "  "})) =~ "needs a command"
    assert refused(config(%{"command" => nil})) =~ "command"
    assert refused(%{"env" => %{}}) =~ "command"
    assert refused(config(%{"command" => "run --token vault:gh-token"})) =~ "visible"
    assert refused(config(%{"command" => "run VAULT:gh"})) =~ "visible"
    assert refused(config(%{"command" => "a" <> <<0>>})) =~ "NUL"
    too_long = String.duplicate("a", Prima.LocusBackends.max_command_bytes() + 1)
    assert refused(config(%{"command" => too_long})) =~ "longer"

    assert {:ok, _} =
             Definition.validate(
               config(%{"command" => binary_part(too_long, 1, byte_size(too_long) - 1)})
             )
  end

  # A definition whose command places a vault-bound value on the command
  # line is the administrator's to make: it is accepted as written and
  # carries the warning.
  defp warned(config) do
    assert {:ok, normalized} = Definition.validate(config)
    assert normalized == Map.put_new(config, "env", %{})
    Definition.warnings(normalized)
  end

  @exposed "on the command line, where every process of the program's own session " <>
             "can read it; the safe route is to let the program read it from its environment."

  describe "a vault-bound env name on the command line is warned of" do
    test "a command that expands a vault-bound name is accepted, with a warning naming it" do
      for command <- [
            ~s(npx server --token "$GITHUB_PERSONAL_ACCESS_TOKEN"),
            "npx server --token $GITHUB_PERSONAL_ACCESS_TOKEN",
            "npx server --token=${GITHUB_PERSONAL_ACCESS_TOKEN}",
            "npx server --token ${GITHUB_PERSONAL_ACCESS_TOKEN:-none}",
            "npx server --token ${GITHUB_PERSONAL_ACCESS_TOKEN#ghp_}",
            "sh -c 'npx server --token \\$GITHUB_PERSONAL_ACCESS_TOKEN'",
            "npx server --token $\\\nGITHUB_PERSONAL_ACCESS_TOKEN",
            "npx server --token $GITHUB_PERSONAL_\\\nACCESS_TOKEN"
          ] do
        assert warned(token(command)) == [
                 "The command expands GITHUB_PERSONAL_ACCESS_TOKEN, a vault-bound env " <>
                   "name: the value is placed " <> @exposed
               ],
               command
      end
    end

    test "beside a vault-bound name, a form that computes a value at run time is warned of" do
      for {command, form} <- [
            {"npx server --token \"$(printenv GITHUB_PERSONAL_ACCESS_TOKEN)\"", "$("},
            {"npx server --token `printenv GITHUB_PERSONAL_ACCESS_TOKEN`", "`"},
            {"npx server --id $((GITHUB_PERSONAL_ACCESS_TOKEN))", "$("},
            {"npx server --id $[GITHUB_PERSONAL_ACCESS_TOKEN]", "$["},
            {"V=GITHUB_PERSONAL_ACCESS_TOKEN; bash -c 'npx server --token ${!V}'", "${!"},
            {"bash -c 'npx server --token ${ printenv GITHUB_PERSONAL_ACCESS_TOKEN; }'", "${ "},
            {"bash -c 'npx server --token ${|REPLY=x;}'", "${|"},
            {"npx server --token $\\\n(printenv GITHUB_PERSONAL_ACCESS_TOKEN)", "$("}
          ] do
        assert warned(token(command)) == [
                 "The command has #{inspect(form)} beside the vault-bound " <>
                   "GITHUB_PERSONAL_ACCESS_TOKEN: a command substitution, arithmetic expansion " <>
                   "or indirection can place the value " <> @exposed
               ],
               command
      end

      env = %{"B_TOKEN" => "vault:b", "A_TOKEN" => "Bearer vault:a", "NODE_ENV" => "production"}
      assert [warning] = warned(token("run $(pwd)", env))
      assert warning =~ "beside the vault-bound A_TOKEN, B_TOKEN: "
    end

    test "every expanded name is warned of, then a computing form beside the others" do
      env = %{"A_TOKEN" => "vault:a", "B_TOKEN" => "vault:b", "C_TOKEN" => "vault:c"}

      assert [a, c, computed] = warned(token("run --a $A_TOKEN --c ${C_TOKEN} --d $(date)", env))
      assert a =~ "The command expands A_TOKEN, a vault-bound env name"
      assert c =~ "The command expands C_TOKEN, a vault-bound env name"
      assert computed =~ ~s(The command has "$(" beside the vault-bound B_TOKEN: )
    end

    test "a command that reads the value from its environment carries no warning" do
      for command <- [
            "npx server",
            "npx -y @modelcontextprotocol/server-github --stdio",
            "npx server --log $NODE_ENV --tz ${TZ}",
            "npx server --other $GITHUB_PERSONAL_ACCESS_TOKEN_FILE ${GITHUB_PERSONAL_ACCESS_TOKENS}",
            "npx server --price 5$ --len ${#GITHUB_PERSONAL_ACCESS_TOKEN}"
          ] do
        env = %{"GITHUB_PERSONAL_ACCESS_TOKEN" => "vault:gh-token", "NODE_ENV" => "production"}
        assert warned(token(command, env)) == [], command
      end

      # With no vault-bound name a command may compute what it likes, and
      # expand the literal names it holds.
      env = %{"NODE_ENV" => "production"}
      command = "node \"$(npm root -g)/server/index.js\" --env $NODE_ENV `date +%s`"
      assert warned(token(command, env)) == []
      assert warned(token(command, %{})) == []
      assert warned(%{"command" => command}) == []
    end

    test "a literal-name entry bound to the vault is vault-bound too" do
      assert [warning] = warned(token("run --log $DEBUG", %{"DEBUG" => "vault:dbg"}))
      assert warning =~ "The command expands DEBUG"
    end

    test "the literal vault: refusal stands beside the warning" do
      assert refused(token("run --token vault:gh-token")) =~ "names a vault entry"

      assert refused(token("run --token VAULT:gh-token", %{})) =~ "names a vault entry"
    end
  end

  test "env names are well formed and none is reserved" do
    for name <- ["lower", "1ST", "A-B", String.duplicate("A", 65)] do
      assert refused(config(%{"env" => %{name => "vault:x"}})) =~ "must match"
    end

    for name <-
          ~w(PATH HOME USER LOGNAME SHELL TMPDIR PWD CYFR_LOCUS_BACKENDS_KEY LOCUS_BACKENDS_PORT KEEPER_CHANNEL) do
      assert refused(config(%{"env" => %{name => "vault:x"}})) =~ "reserved"
    end
  end

  # A terminal open adds TERM when a row names none, and the keeper refuses
  # a spawn whose environment passes its bound: a row at the bound opened
  # a run but could never open a terminal.
  test "an env names at most the keeper's bound less one variable besides TERM" do
    keeper =
      Path.expand("../../../../../tests/fixtures/keeper_protocol.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()

    max = Prima.LocusBackends.max_env_names()
    assert max == keeper["request_bounds"]["max_env"] - 1

    names = fn n -> Map.new(1..n, &{"V#{&1}", "vault:x"}) end
    assert {:ok, _} = Definition.validate(config(%{"env" => names.(max)}))

    assert {:ok, %{"env" => env}} =
             Definition.validate(config(%{"env" => Map.put(names.(max), "TERM", "vault:term")}))

    assert map_size(env) == max + 1

    assert refused(config(%{"env" => names.(max + 1)})) ==
             "config.env names at most #{max} variables besides TERM"
  end

  # The keeper's vectors and the backends wire's hold the prefixes the
  # keeper and the backends service refuse, and the wire's the names the
  # service lets hold a literal, so a program CYFR accepts is one neither
  # of them refuses for its env.
  test "the reserved prefixes and the literal names are the keeper's and the backends wire's vectors'" do
    vectors = fn name ->
      Path.expand("../../../../../tests/fixtures/#{name}", __DIR__)
      |> File.read!()
      |> Jason.decode!()
    end

    keeper = vectors.("keeper_protocol.json")
    wire = vectors.("locus_backends.json")

    assert [_ | _] = prefixes = keeper["reserved_env_prefixes"]
    assert wire["reserved_env_prefixes"] == prefixes
    assert Prima.LocusBackends.reserved_env_prefixes() == prefixes
    assert Prima.LocusBackends.literal_env_names() == wire["literal_env_names"]

    for name <- Prima.LocusBackends.reserved_env_names() ++ Enum.map(prefixes, &(&1 <> "TOKEN")) do
      assert refused(config(%{"env" => %{name => "vault:x"}})) =~ "reserved"
    end
  end

  test "an env value is a vault template; only the non-secret names may hold a literal" do
    assert refused(config(%{"env" => %{"API_KEY" => "sk-literal"}})) =~
             "must reference a vault entry"

    for unresolved <- ["secret:x", "Token secret:x", "vault:"] do
      assert refused(config(%{"env" => %{"API_KEY" => unresolved}})) =~ "does not resolve"
      assert refused(config(%{"env" => %{"NODE_ENV" => unresolved}})) =~ "does not resolve"
    end

    assert refused(config(%{"env" => %{"API_KEY" => 42}})) =~ "string value"
    assert refused(config(%{"env" => ["API_KEY"]})) =~ "must be an object"

    for name <- Prima.LocusBackends.literal_env_names() do
      assert {:ok, _} = Definition.validate(config(%{"env" => %{name => "1"}}))
    end
  end

  # A key pasted alone that ends in `=` is a name with nothing after it.
  test "a refusal of a setting never quotes its name, which can be a secret" do
    for {name, value} <- [
          {"c2VjcmV0/K2V5", ""},
          {"c2VjcmV0a2V5", ""},
          {"c2VjcmV0a2V5", "a literal"},
          {"c2VjcmV0a2V5", "secret:x"},
          {"c2VjcmV0a2V5", 42},
          {"CYFR_c2VjcmV0", "vault:x"}
        ] do
      said = refused(config(%{"env" => %{"NODE_ENV" => "production", name => value}}))
      assert said =~ "A setting in config.env "
      refute said =~ "c2VjcmV0"
    end

    assert Definition.setting_refusal("API_KEY", "vault:x") == nil
    assert Definition.setting_refusal("NODE_ENV", "production") == nil
  end

  test "the vault entries the env templates reference, sorted and unique" do
    definition =
      config(%{
        "env" => %{
          "A" => "vault:zeta",
          "B" => "vault:gh-token",
          "C" => "Bearer vault:gh-token",
          "NODE_ENV" => "production"
        }
      })

    assert Definition.entry_names(definition) == ["gh-token", "zeta"]
    assert Definition.entry_names(%{}) == []
    assert Definition.entry_names(nil) == []
  end

  describe "one kind of program, told apart by how CYFR talks to it" do
    defp row(overrides), do: Map.merge(Map.put(config(), "home", "scratch"), overrides)

    test "a program of every talk runs through one definition" do
      columns =
        for talk <- Definition.talks(), into: %{} do
          assert {:ok, columns} = Definition.validate_row(row(%{"talk" => talk}))
          {talk, columns}
        end

      # The columns differ in the talk alone, and the program a sync defines
      # from any of the rows is the same, on the wire as in memory.
      assert Map.new(columns, fn {talk, stored} -> {talk, stored.talk} end) ==
               Map.new(Definition.talks(), &{&1, &1})

      assert [_one] = columns |> Map.values() |> Enum.map(&Map.delete(&1, :talk)) |> Enum.uniq()

      {:ok, definition} = Definition.validate(row(%{"talk" => "mcp"}))
      programs = for {_talk, stored} <- columns, do: Definition.program(stored, definition)

      assert [{:ok, program}] = Enum.uniq(programs)

      assert program.name == Definition.program_name()
      assert Definition.wire(program).command == config()["command"]
    end

    test "the sessions of a brain with a kept home share, and no other program's do" do
      shared =
        for talk <- Definition.talks(), home <- ~w(scratch kept) do
          row = row(%{"talk" => talk, "home" => home})
          {:ok, stored} = Definition.validate_row(row)
          {:ok, definition} = Definition.validate(row)
          {:ok, program} = Definition.program(stored, definition)
          {{talk, home}, Definition.wire(program).shared}
        end

      assert for({program, true} <- shared, do: program) == [{"brain", "kept"}]
    end

    test "the talk is terminal, mcp, brain or browser, and nothing reads the old kinds" do
      assert Definition.talks() == ~w(terminal mcp brain browser)

      for talk <- [nil, "driven", "program", "stdio", "http", "MCP"] do
        assert {:error, {:invalid_argument, message}} =
                 Definition.validate_row(row(%{"talk" => talk}))

        assert message ==
                 "config.talk must be terminal (its terminal alone), " <>
                   "mcp (CYFR speaks MCP to it), " <>
                   "brain (a crew member's brain drives it) or browser (Aqua's browser)"
      end

      for old <- ["transport", "mark"] do
        assert refused(config(%{old => "program"})) =~ "unknown keys: #{old}"
      end
    end

    # An update's config names no talk, since no update writes it.
    test "a config that names no talk yields columns with no talk" do
      assert {:ok, columns} = Definition.validate_row(row(%{}))
      refute Map.has_key?(columns, :talk)
      assert columns == %{home: "scratch", home_max_bytes: nil, hosts: nil}
    end

    test "a kept program of every talk names no login entry: its folder is its row's" do
      for talk <- Definition.talks() do
        assert {:ok, columns} =
                 Definition.validate_row(row(%{"talk" => talk, "home" => "kept"}))

        assert columns.home == "kept"
        refute Map.has_key?(columns, :login_entry_id)
      end

      refute "login_entry_id" in Definition.program_keys()
      refute "login_entry_id" in Definition.config_keys()
    end
  end

  test "each program brain is a definition its row can hold, its command starting with a driver" do
    names = Enum.map(Definition.brains(), & &1.name)
    assert names == Enum.uniq(names)

    drivers =
      for %{name: name, title: title, command: command} <- Definition.brains() do
        assert is_binary(title) and title != "", name
        assert Aqua.Files.Path.valid_name?(name), name
        assert {:ok, %{"command" => ^command}} = Definition.validate(%{"command" => command})

        driver = Arca.ProgramStorage.driver(%{command: command})
        assert is_binary(driver), "#{name}: #{command} starts with no brain driver"
        driver
      end

    assert drivers == Enum.uniq(drivers)
    assert Definition.brain("claude-code").title == "Claude Code"
    assert Definition.brain("antigravity").title == "Antigravity"
    assert Definition.brain("opencode").title == "OpenCode"
    assert Definition.brain("cursor").title == "Cursor"
    assert Definition.brain("nope") == nil

    # OpenCode alone answers unsigned, on its own free models.
    assert Map.new(Definition.brains(), &{&1.name, &1.sign_in}) == %{
             "claude-code" => :required,
             "openai-codex" => :required,
             "antigravity" => :required,
             "opencode" => :optional,
             "cursor" => :required
           }
  end

  test "each program brain's command is its driver, then its program where its vendor's " <>
         "installer leaves it" do
    for {name, driver, program} <- [
          {"claude-code", "cyfr-claude-code", "claude"},
          {"openai-codex", "cyfr-codex", "codex"},
          {"antigravity", "cyfr-antigravity", "agy"},
          {"opencode", "cyfr-opencode", "~/.opencode/bin/opencode"},
          {"cursor", "cyfr-cursor", "cursor-agent"}
        ] do
      command = Definition.brain(name).command
      assert command == driver <> " " <> program, name
      assert Arca.ProgramStorage.driver(%{command: command}) == driver, name
    end

    assert length(Definition.brains()) == 5
  end

  describe "loads_packs?/1" do
    test "only Claude Code's and Codex's drivers point their program at the packs" do
      assert Definition.loads_packs?("cyfr-claude-code")
      assert Definition.loads_packs?("cyfr-codex")

      for driver <- [
            "cyfr-antigravity",
            "cyfr-opencode",
            "cyfr-cursor",
            "cyfr-acp",
            "claude",
            nil
          ] do
        refute Definition.loads_packs?(driver), inspect(driver)
      end
    end

    test "each shipped brain's command is decided by its own driver word" do
      decided =
        for %{name: name, command: command} <- Definition.brains(),
            do: {name, Definition.loads_packs?(Arca.ProgramStorage.driver(%{command: command}))}

      assert Map.new(decided) == %{
               "claude-code" => true,
               "openai-codex" => true,
               "antigravity" => false,
               "opencode" => false,
               "cursor" => false
             }
    end

    test "a brain's row mounts the packs as its command column's driver decides" do
      for {command, packs} <- [
            {"cyfr-claude-code claude", true},
            {"cyfr-opencode ~/.opencode/bin/opencode", false}
          ] do
        {:ok, definition} = Definition.validate(%{"command" => command})
        row = %{talk: "brain", home: "kept", command: command, env: %{}}
        assert {:ok, program} = Definition.program(row, definition)
        assert program.packs == packs, command
      end
    end
  end
end
