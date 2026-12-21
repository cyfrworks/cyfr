# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.Definition do
  @moduledoc """
  A program row's definition: the one command and environment its
  `config` holds (`validate/1`), the program settings a row carries beside
  them (`validate_row/1`), and the program a sync defines (`program/2`,
  `wire/1`).

  A program row runs one program on the backends service Locus serves
  (`Opus.Programs`), a shell command with an environment:

      %{"command" => "npx -y @modelcontextprotocol/server-github",
        "env" => %{"GITHUB_PERSONAL_ACCESS_TOKEN" => "vault:gh-token"}}

  On the wire the program is named `program_name/0`, the same for every
  row: the row itself is the owner the service runs it under.

  `validate/1` answers the definition normalized, or
  `{:error, {:invalid_argument, message}}`:

    * the config holds no key but `config_keys/0`;
    * the command meets `Prima.LocusBackends.check_command/1`: text beyond
      whitespace, at most `Prima.LocusBackends.max_command_bytes/0` bytes,
      no NUL byte and no `vault:` — every process of the program's own
      session can read its command line, so a credential never goes in one;
    * an env name matches `^[A-Z_][A-Z0-9_]{0,63}$` and is none of the
      wire's reserved names (`Prima.LocusBackends.reserved_env_names/0`:
      `PATH HOME USER LOGNAME SHELL TMPDIR PWD`), nor prefixed with one of
      `Prima.LocusBackends.reserved_env_prefixes/0` (`CYFR_`, `LOCUS_`,
      `KEEPER_`) — the keeper sets the names, and the prefixes are CYFR's,
      Locus's and the keeper's, the list the keeper and the service refuse
      too;
    * an env value is a vault template (`Prima.VaultRef`); only the
      non-secret names in `Prima.LocusBackends.literal_env_names/0` may
      hold a literal, of at most 4096 bytes, instead;
    * the env names at most `Prima.LocusBackends.max_env_names/0`
      variables besides `TERM`, which a terminal is given when the env
      names none.

  `warnings/1` answers what a definition does that the administrator may
  choose but is told of, one sentence each: a command that holds one of
  its own vault-bound env names as an expansion (`$NAME`, `${NAME…}`,
  quoted or escaped alike), or, beside a vault-bound name, a command
  substitution, arithmetic expansion or indirection (`$(`, a backtick,
  `$[`, `${!`, `${ `, `${|`), read with its line continuations joined,
  places the value on the command line. The check reads the command's
  text, not what a program it starts does: `printenv NAME | xargs …` or a
  program that passes the value to a child puts it on a command line too.
  """

  alias Prima.{KeeperProtocol, LocusBackends, VaultRef}

  @env_name ~r/\A[A-Z_][A-Z0-9_]{0,63}\z/
  @max_literal_bytes 4096
  @program_name "program"

  @program_keys ~w(talk home home_max_bytes hosts)
  # What a program's config may hold: its definition, its settings, and
  # the keys a connection's config shares.
  @config_keys ~w(command env timeout_ms tool_patterns console) ++ @program_keys
  # How CYFR talks to a program: the store's vocabulary, the
  # `programs_talk_known` check's, read once at compile time for the guard.
  @talks Arca.ProgramStorage.talks()

  @typedoc "A validated definition: the command and its environment as stored."
  @type definition :: %{String.t() => String.t() | %{String.t() => String.t()}}

  @doc "The name every program goes by on the backends wire."
  @spec program_name() :: String.t()
  def program_name, do: @program_name

  @doc """
  How CYFR talks to a program, the `talk` an add names:
  `Arca.ProgramStorage.talks/0`'s vocabulary.
  """
  @spec talks() :: [String.t()]
  def talks, do: @talks

  @doc "The keys a program's config may hold."
  @spec config_keys() :: [String.t()]
  def config_keys, do: @config_keys

  @doc "Validate and normalize a program's config to its definition: its command and env."
  @spec validate(term()) :: {:ok, definition()} | {:error, {:invalid_argument, String.t()}}
  def validate(%{} = config) do
    with :ok <- only_keys(config),
         :ok <- check_command(config["command"]),
         {:ok, env} <- check_env(Map.get(config, "env") || %{}) do
      {:ok, %{"command" => config["command"], "env" => env}}
    end
  end

  def validate(_config), do: invalid("config must be an object")

  @doc "A stored row's definition, as `validate/1` takes it: its command and env columns."
  @spec of_row(map()) :: %{String.t() => term()}
  def of_row(row), do: %{"command" => Map.get(row, :command), "env" => Map.get(row, :env) || %{}}

  @doc "The vault entry names a definition's env templates reference, sorted and unique."
  @spec entry_names(term()) :: [String.t()]
  def entry_names(%{"env" => %{} = env}),
    do: env |> VaultRef.names() |> Enum.uniq() |> Enum.sort()

  def entry_names(_definition), do: []

  # The command runs as `/bin/sh -c command` (the backends role's
  # `locusbackends.Spawn`), so a
  # vault-bound name the shell expands puts the disclosed value in a child's
  # argv, which every process of the program's own session can read. The forms
  # that compute a value at run time can expand any name. A
  # backslash-newline is joined before the shell reads a word, so it is
  # joined here too.
  @computed ["$(", "`", "$[", "${!", "${ ", "${\t", "${\n", "${|"]

  @doc """
  The warnings a program's definition carries: each vault-bound env name
  its command expands, then, beside the vault-bound names it does not
  expand, the first form that computes a value when the shell runs it.
  Empty when there is nothing to warn of.
  """
  @spec warnings(term()) :: [String.t()]
  def warnings(%{"command" => command} = definition) when is_binary(command) do
    bound =
      case Map.get(definition, "env") do
        %{} = env -> for {key, value} <- Enum.sort(env), VaultRef.vault_ref?(value), do: key
        _absent -> []
      end

    text = String.replace(command, "\\\n", "")
    {expanded, beside} = Enum.split_with(bound, &expands?(text, &1))
    form = if beside != [], do: Enum.find(@computed, &String.contains?(text, &1))

    Enum.map(expanded, &warning({:expands, &1})) ++
      if(form, do: [warning({:computes, form, beside})], else: [])
  end

  def warnings(_definition), do: []

  defp expands?(text, key) do
    Regex.match?(~r/\$\{?#{Regex.escape(key)}(?![A-Za-z0-9_])/, text)
  end

  @exposed "on the command line, where every process of the program's own session " <>
             "can read it; the safe route is to let the program read it from its environment"

  defp warning({:expands, var}) do
    "The command expands #{var}, a vault-bound env name: the value is placed #{@exposed}."
  end

  defp warning({:computes, form, vars}) do
    "The command has #{inspect(form)} beside the vault-bound #{Enum.join(vars, ", ")}: " <>
      "a command substitution, arithmetic expansion or indirection can place the value " <>
      "#{@exposed}."
  end

  # Aqua's two browsers: the person's, and the second, for work a
  # workspace thread keeps apart, each a row of its own.
  @browser_names %{person: "aqua-browser", apart: "aqua-browser-apart"}
  @browser_command "cyfr-browser"

  @typedoc "Which of Aqua's two browsers: the person's, or the one for work kept apart."
  @type chrome :: :person | :apart

  @doc """
  The name the row of Aqua's browser `chrome` goes by: the person's
  (`:person`), or the second, which a workspace thread opened apart uses
  (`:apart`).
  """
  @spec browser_name(chrome()) :: String.t()
  def browser_name(chrome \\ :person) when is_map_key(@browser_names, chrome),
    do: Map.fetch!(@browser_names, chrome)

  @doc "The command of Aqua's browser: the browser driver."
  @spec browser_command() :: String.t()
  def browser_command, do: @browser_command

  # The profile; the Chromium it runs is the image's.
  @browser_home_bytes 2 * 1024 * 1024 * 1024

  @doc """
  Aqua's browser as the config of the row a person adds once
  (`programs.create`, confirmed as any program's definition is), which
  the Programs page's form is filled from: the browser driver's command,
  which starts the image's Chromium over its debugging pipe inside the
  box, with no environment, talked to as `browser`, in the row's kept
  folder, which holds its profile, bounded at 2 GiB.
  """
  @spec browser() :: map()
  def browser do
    %{
      "command" => @browser_command,
      "env" => %{},
      "talk" => "browser",
      "home" => "kept",
      "home_max_bytes" => @browser_home_bytes
    }
  end

  @doc """
  Whether a stored row is one of Aqua's browsers: named by
  `browser_name/1`, whose `talk` is `browser`, the driver's command with
  no environment, in a kept folder. Each of the two has its own folder, so
  its own profile, and its hosts and bounds are the person's to set, as
  any program's are; a row of either name with another talk, any other
  command, an environment or a scratch folder is not the browser.
  """
  @spec browser?(map()) :: boolean()
  def browser?(%{name: name, talk: "browser", home: "kept"} = row) when is_binary(name) do
    name in Map.values(@browser_names) and Map.get(row, :command) == @browser_command and
      Map.get(row, :env) in [nil, %{}]
  end

  def browser?(_row), do: false

  @doc """
  Whether the program a kept row's command runs lives in the row's own
  folder: a word of its command is a path beginning `~/`, where its
  vendor's installer leaves it (`opencode`'s, `@brains`). Emptying the
  folder then takes the program too.
  """
  @spec in_folder?(map()) :: boolean()
  def in_folder?(%{home: "kept", command: command}) when is_binary(command),
    do: command |> String.split() |> Enum.any?(&String.starts_with?(&1, "~/"))

  def in_folder?(_row), do: false

  # The program brains CYFR ships a driver for: the row's name, the title a
  # person reads, and the command its install form is prefilled with, the
  # driver first and then the program where its vendor's installer leaves
  # it, which the driver installs on the row's terminal, and how the
  # program is signed in (`brains/0`).
  # `Arca.ProgramStorage.driver/1` is the one list of driver words; a
  # test holds each command to it.
  @brains [
    %{
      name: "claude-code",
      title: "Claude Code",
      sign_in: :required,
      command: "cyfr-claude-code claude"
    },
    %{
      name: "openai-codex",
      title: "OpenAI Codex",
      sign_in: :terminal,
      command: "cyfr-codex codex"
    },
    %{
      name: "antigravity",
      title: "Antigravity",
      sign_in: :required,
      command: "cyfr-antigravity agy"
    },
    %{
      name: "opencode",
      title: "OpenCode",
      sign_in: :optional,
      command: "cyfr-opencode ~/.opencode/bin/opencode"
    },
    %{
      name: "cursor",
      title: "Cursor",
      sign_in: :required,
      command: "cyfr-cursor cursor-agent"
    }
  ]

  # The drivers that point their program at the athanor's packs in its
  # session's space, which the program loads as its own skills (T5).
  @pack_drivers ~w(cyfr-claude-code cyfr-codex)

  @doc """
  Whether a program row's driver points its program at the athanor's
  packs in its session's space (`/run/cyfr/scrolls`), each loaded by the
  program as its own skills: the one fact that decides it, from the row's
  driver word (`Arca.ProgramStorage.driver/1`). True for Claude Code's
  driver and Codex's; false for every other driver, an ACP program's
  among them, and for a row that names none. Such a program's own loader
  is the list of its scrolls, so its turn's briefing carries no index of
  them (`Aqua.Harness.facts/1`, `loader?`).
  """
  @spec loads_packs?(String.t() | nil) :: boolean()
  def loads_packs?(driver), do: driver in @pack_drivers

  @typedoc "A program brain CYFR ships a driver for (`brains/0`)."
  @type brain :: %{
          name: String.t(),
          title: String.t(),
          sign_in: :required | :terminal | :optional,
          command: String.t()
        }

  @doc """
  The program brains a person can connect, in the order Aqua's setup
  lists them: each a row whose talk is brain, with a kept folder, named `name`, whose
  command is `command`. `sign_in` says whether the program answers only
  once signed in to the person's own plan, by a login that names its page
  (`:required`, `Opus.Brain.sign_in/3`) or by one the person follows on
  a terminal of the program (`:terminal`, `sign_in_word/0`), or also
  unsigned, on models of its own that
  cost nothing (`:optional`). The one source of a brain's install: Set up
  (`PrismWeb.SetUpComponent`, on the Aqua and Programs pages) makes its
  row from it once the person confirms it, and it runs nothing itself.
  """
  @spec brains() :: [brain()]
  def brains, do: @brains

  @doc """
  The one word that follows a brain's command on a terminal to open the
  program's sign-in there: its driver runs its program's own login for it,
  with the words and environment that login takes (the brain wire's
  vector, `sign_in_word`).
  """
  @spec sign_in_word() :: String.t()
  def sign_in_word, do: "cyfr-sign-in"

  @doc "The program brain named `name` (`brains/0`), or nil."
  @spec brain(String.t()) :: brain() | nil
  def brain(name) when is_binary(name), do: Enum.find(@brains, &(&1.name == name))

  @doc """
  The `config` a program row of the brain named `name` is made with, as
  CYFR ships it: how CYFR talks to it, its command, no environment, and a
  kept folder; nil for a name that is no brain's. Set up installs it
  (`PrismWeb.SetUpComponent`), and an add whose config is exactly this one
  is a change CYFR ships (`Opus.Programs.Operations`).
  """
  @spec brain_config(String.t()) :: map() | nil
  def brain_config(name) when is_binary(name) do
    case brain(name) do
      %{command: command} ->
        %{"talk" => "brain", "command" => command, "env" => %{}, "home" => "kept"}

      nil ->
        nil
    end
  end

  @typedoc "One program a sync defines, its environment as stored (templates unresolved)."
  @type program :: %{
          name: String.t(),
          command: String.t(),
          env: %{String.t() => String.t()},
          home: :scratch | :kept,
          home_max_bytes: pos_integer() | nil,
          hosts: [String.t(), ...] | nil,
          packs: boolean()
        }

  @doc """
  The program settings a row carries beside its definition, checked: its
  `talk`, when the config names one (an add's does; an update's does not,
  since no update writes it), is `terminal`, `mcp`, `brain` or `browser`;
  `home` is `"scratch"` or `"kept"`, a kept home being the
  row's own folder; `home_max_bytes` is a kept home's alone, at least
  1 MiB; `hosts`, the only hosts the program reaches beside the resolver
  and the deployment's private hosts, is a list the keeper takes (`Prima.KeeperProtocol.valid_hosts?/1`: 1 to
  32 distinct exact hostnames, no wildcard, scheme, port or trailing dot),
  stored as its JSON text; absent, the program reaches public hosts.
  Answers the columns to store, every one named (nil when absent; `talk`
  only when the config names it), or `{:error, {:invalid_argument, message}}`.
  """
  @spec validate_row(map()) :: {:ok, map()} | {:error, {:invalid_argument, String.t()}}
  def validate_row(config) do
    home = Map.get(config, "home") || "scratch"

    with :ok <- check_talk(config),
         :ok <- check_home(home),
         :ok <- check_home_max(home, config["home_max_bytes"]),
         {:ok, hosts} <- check_hosts(config["hosts"]) do
      columns = %{home: home, home_max_bytes: config["home_max_bytes"], hosts: hosts}

      {:ok,
       if(Map.has_key?(config, "talk"),
         do: Map.put(columns, :talk, config["talk"]),
         else: columns
       )}
    end
  end

  @doc "The config keys that are a program's settings, stored as columns rather than in `config_json`."
  @spec program_keys() :: [String.t()]
  def program_keys, do: @program_keys

  defp check_talk(%{"talk" => talk}) when talk in @talks, do: :ok
  defp check_talk(config) when not is_map_key(config, "talk"), do: :ok

  defp check_talk(_config),
    do:
      invalid(
        "config.talk must be terminal (its terminal alone), mcp (CYFR speaks MCP to it), " <>
          "brain (a crew member's brain drives it) or browser (Aqua's browser)"
      )

  defp check_home(home) when home in ["scratch", "kept"], do: :ok
  defp check_home(_home), do: invalid("config.home must be scratch or kept")

  @min_home_bytes 1_048_576

  defp check_home_max(_home, nil), do: :ok

  defp check_home_max("kept", bytes) when is_integer(bytes) do
    max = KeeperProtocol.request_bounds().max_home_bytes

    if bytes >= @min_home_bytes and bytes <= max,
      do: :ok,
      else: invalid("config.home_max_bytes must be from #{@min_home_bytes} to #{max} bytes")
  end

  defp check_home_max("kept", _bytes),
    do: invalid("config.home_max_bytes must be a whole number of bytes")

  defp check_home_max(_home, _bytes),
    do: invalid("config.home_max_bytes bounds a kept home: set config.home to kept")

  defp check_hosts(nil), do: {:ok, nil}

  defp check_hosts(hosts) do
    if KeeperProtocol.valid_hosts?(hosts),
      do: {:ok, Jason.encode!(hosts)},
      else: invalid(hosts_refusal(hosts))
  end

  # The first host the keeper's list would not take, said by name; a list
  # whose every host is right by how many it may name.
  defp hosts_refusal([_ | _] = hosts) do
    case {Enum.reject(hosts, &Prima.Destination.exact_host?/1), hosts -- Enum.uniq(hosts)} do
      {[wrong | _], _repeated} ->
        "#{inspect(wrong)} is not an exact, lowercase hostname: " <>
          "no wildcard, scheme, port, address or trailing dot"

      {[], [repeated | _]} ->
        "#{inspect(repeated)} is named more than once: name each host once"

      {[], []} ->
        hosts_refusal([])
    end
  end

  defp hosts_refusal(_none),
    do:
      "A program's hosts are a list of 1 to #{KeeperProtocol.request_bounds().max_hosts} hostnames"

  @doc """
  A row's settings as its `config` shows them: each program key it holds,
  `hosts` as the list it stores.
  """
  @spec settings(map()) :: %{String.t() => term()}
  def settings(row) do
    for key <- @program_keys,
        value = setting(row, key),
        value != nil,
        into: %{},
        do: {key, value}
  end

  defp setting(row, "hosts") do
    case stored_hosts(row) do
      {:ok, hosts} -> hosts
      {:error, _} -> Map.get(row, :hosts)
    end
  end

  defp setting(row, key), do: Map.get(row, String.to_existing_atom(key))

  # The stored network list: absent, or the JSON text of a list the keeper
  # takes. Anything else is refused, never read as no list, which would
  # open the program to every public host.
  defp stored_hosts(row) do
    case Map.get(row, :hosts) do
      nil ->
        {:ok, nil}

      text when is_binary(text) ->
        case Jason.decode(text) do
          {:ok, hosts} ->
            if KeeperProtocol.valid_hosts?(hosts), do: {:ok, hosts}, else: unreadable()

          {:error, _} ->
            unreadable()
        end

      _other ->
        unreadable()
    end
  end

  defp unreadable, do: invalid("The program's stored hosts do not read; save the program again")

  @doc """
  The program a stored row defines from its validated definition, with the
  row's program settings and whether it loads the athanor's packs
  (`loads_packs?/1`), or the refusal of a row whose stored hosts do not
  read.
  """
  @spec program(map(), definition()) ::
          {:ok, program()} | {:error, {:invalid_argument, String.t()}}
  def program(row, %{"command" => command, "env" => env}) do
    with {:ok, hosts} <- stored_hosts(row) do
      {:ok,
       %{
         name: @program_name,
         command: command,
         env: env,
         home: if(Map.get(row, :home) == "kept", do: :kept, else: :scratch),
         home_max_bytes: Map.get(row, :home_max_bytes),
         hosts: hosts,
         packs: loads_packs?(Arca.ProgramStorage.driver(row))
       }}
    end
  end

  @doc "A program as a sync names it on the wire (`Prima.LocusBackends`): its env names, never its values."
  @spec wire(program()) :: LocusBackends.program()
  def wire(program) do
    %{
      name: program.name,
      command: program.command,
      env_names: program.env |> Map.keys() |> Enum.sort(),
      home: program.home,
      home_max_bytes: program.home_max_bytes,
      hosts: program.hosts,
      packs: program.packs
    }
  end

  defp only_keys(config) do
    case Map.keys(config) -- @config_keys do
      [] -> :ok
      extra -> invalid("config has unknown keys: #{Enum.join(Enum.sort(extra), ", ")}")
    end
  end

  # The command rule is `Prima.LocusBackends.check_command/1`'s; the
  # sentences are this surface's.
  defp check_command(command) do
    case LocusBackends.check_command(command) do
      :ok ->
        :ok

      {:error, :not_a_string} ->
        invalid("A program needs a command string: config.command")

      {:error, :empty} ->
        invalid("A program needs a command: config.command")

      {:error, :too_long} ->
        invalid("config.command is longer than #{LocusBackends.max_command_bytes()} bytes")

      {:error, :nul} ->
        invalid("config.command has a NUL byte")

      {:error, :vault_reference} ->
        invalid(
          "config.command names a vault entry — a command line is visible to every " <>
            "process of its session; pass it through config.env instead"
        )
    end
  end

  defp check_env(env) when is_map(env) do
    with :ok <- env_count(env) do
      check_env_entries(env)
    end
  end

  defp check_env(_env), do: invalid("config.env must be an object")

  defp env_count(env) do
    max = LocusBackends.max_env_names()

    if map_size(Map.delete(env, "TERM")) <= max,
      do: :ok,
      else: invalid("config.env names at most #{max} variables besides TERM")
  end

  defp check_env_entries(env) do
    env
    |> Enum.sort()
    |> each(fn {key, value} -> env_entry(key, value) end)
    |> case do
      {:ok, pairs} -> {:ok, Map.new(pairs)}
      error -> error
    end
  end

  defp env_entry(key, value) when is_binary(key) and is_binary(value) do
    case setting_refusal(key, value) do
      nil -> {:ok, {key, value}}
      why -> invalid("A setting in config.env #{why}")
    end
  end

  defp env_entry(_key, _value), do: invalid("A setting in config.env must be a string value")

  @doc """
  Why a program's environment does not take the setting `name` with
  `value`, or nil when it does: what is wrong, as a sentence goes on from
  the setting it is about. It never quotes the name, which can be a secret
  pasted alone: one ending in `=` reads as a name with nothing after it. A
  caller that knows the setting another way, as a form does by its line,
  names it so.
  """
  @spec setting_refusal(String.t(), String.t()) :: String.t() | nil
  def setting_refusal(name, value) when is_binary(name) and is_binary(value) do
    cond do
      not Regex.match?(@env_name, name) ->
        "has a name that must match #{Regex.source(@env_name)}"

      name in LocusBackends.reserved_env_names() or
          String.starts_with?(name, LocusBackends.reserved_env_prefixes()) ->
        "has a name that is reserved"

      VaultRef.unresolved_ref?(value) ->
        "names a reference this server does not resolve: use \"vault:ENTRY\""

      VaultRef.vault_ref?(value) ->
        nil

      name not in LocusBackends.literal_env_names() ->
        "must reference a vault entry (\"vault:ENTRY\"); " <>
          "only #{Enum.join(LocusBackends.literal_env_names(), ", ")} may hold a literal"

      byte_size(value) > @max_literal_bytes or String.contains?(value, <<0>>) ->
        "holds a value that is too long or no text"

      true ->
        nil
    end
  end

  defp each(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp invalid(message), do: {:error, {:invalid_argument, message}}
end
