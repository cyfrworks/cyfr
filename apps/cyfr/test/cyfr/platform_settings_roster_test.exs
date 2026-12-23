# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.PlatformSettingsRosterTest do
  @moduledoc """
  The one declaration of every name the `cyfr` boot reads
  (`Cyfr.Platform.Settings.Roster`), held to the tree: each platform
  setting complete, stale-served only where a stale value refuses no one,
  and read through `Arca.PlatformSettings.effective/2`: no reader takes one
  from the application environment, and no test puts one there; each
  machine setting the operator's, written by the boot under the
  application its accessor reads it under. The compose-only class derived
  from `docker-compose.yml` and the tunnel key's minting owner; every
  documented and every read name declared. Then the boot itself, evaluated
  from `config/runtime.exs` the way a release evaluates it: a platform
  setting's presence recorded as a pin, a machine setting's value written
  where its accessor reads it, every undeclared `CYFR_*` name refused by
  name, and a `mix` boot refusing the runtime's stray names through the
  runtime's own declaration.

  The checks are functions of the entries, so each is also run on a
  planted violation it must refuse.
  """

  # Sets the operating system's environment for the duration of a case.
  use ExUnit.Case, async: false

  alias Cyfr.Platform.Settings.Roster
  alias Cyfr.Platform.Settings.Roster.{Entry, Machine}

  @root Path.expand("../../../..", __DIR__)

  # The Locus roles' names and the log names, as their vector holds them
  # for every language that reads them: the runtime role's at its top, the
  # builds and backends roles' in their sections.
  @locus_vector Path.join(@root, "tests/fixtures/locus_settings.json")
                |> File.read!()
                |> Jason.decode!()
  @locus_settings Enum.map(
                    @locus_vector["variables"] ++
                      @locus_vector["builds"]["variables"] ++
                      @locus_vector["backends"]["variables"],
                    & &1["name"]
                  )

  # ---------------------------------------------------------------------------
  # The rules, as functions of the entries
  # ---------------------------------------------------------------------------

  # Caps that gate a creation and the security windows refuse a stale
  # value, and so does the mint rate, the
  # security bound on how fast strangers are minted an athanor; the other
  # rate limits, stream limits and cache bounds serve one.
  @refuse ~w(max_athanors max_pairs_per_person
             max_shared_threads_per_person max_people_per_thread max_schedules_per_athanor max_feeds_per_athanor
             max_external_servers_per_athanor mint_per_hour athanor_storage_bytes session_ttl_hours
             webhook_max_skew_seconds webhook_idempotency_ttl_seconds
             identity_freshness_seconds device_cert_seconds
             clock_skew_seconds confirmation_seconds)

  defp stale_violations(entries) do
    for %Entry{key: key, stale: stale} <- entries,
        expected = if(key in @refuse, do: :refuse, else: :serve),
        stale != expected,
        do: {key, stale}
  end

  # A machine setting is written under the application its accessor reads
  # it under, found in the code as a literal read of `{app, key}`; the log
  # level is Logger's own.
  defp misplaced(machines, reads) do
    for %Machine{app: app, key: key, variable: variable} <- machines,
        app != :logger,
        not MapSet.member?(reads, {Atom.to_string(app), name_of(key)}),
        do: {variable, app, key}
  end

  # A configuration key's name, or a module's as source spells it.
  defp name_of(atom), do: atom |> Atom.to_string() |> String.replace_prefix("Elixir.", "")

  # The keyword a group of settings would be read under whole: the caps
  # under Sanctum.
  @keywords ~w(caps)

  # Every use of a live setting's value in the application environment,
  # under any application, by one of `verbs`: `{path, app, key}`. The key
  # is one of `names`, by default the settings' store keys and
  # `@keywords`, given as the configuration's key or inside a configuration
  # keyed by a module (`config_keys/2`).
  defp env_reads(sources, verbs, names \\ live_names()) do
    names = MapSet.new(names)

    for {path, source} <- sources,
        {app, key} <- config_keys(source, verbs),
        MapSet.member?(names, key),
        do: {path, app, key}
  end

  defp live_names, do: Enum.map(Roster.entries(), & &1.key) ++ @keywords

  defp machine_variables, do: Enum.map(Roster.machine(), & &1.variable)

  # The `{app, key}` pairs `source` reaches through `Application` by one of
  # `verbs` (`config_uses/2`).
  defp config_keys(source, verbs) do
    for {app, key, _module} <- config_uses(source, verbs), key != nil, do: {app, key}
  end

  # Every configuration `source` reaches through `Application` by one of
  # `verbs`, as `{app, key, module}`: a literal key,
  # `Application.get_env(:app, :key)`, is `{app, key, nil}`; a
  # configuration keyed by a module, `config :app, Module, key: value`, is
  # `{app, nil, Module}` whole and `{app, key, Module}` for each key read
  # or written in it in the forms code gives them: in the call
  # (`put_env(:app, Module, key: value)`, or a default), indexed
  # (`get_env(:app, Module)[:key]`), piped
  # (`get_env(:app, Module) |> Keyword.get(:key)`) or passed
  # (`Keyword.get(get_env(:app, Module, []), :key)`).
  defp config_uses(source, verbs) do
    verbs = Enum.join(verbs, "|")

    literal =
      Regex.compile!("Application\\.(?:#{verbs})\\(\\s*:([a-z_]+),\\s*:([a-z_0-9]+)")

    keyed =
      Regex.compile!(
        "(?<passed>Keyword\\.(?:get|fetch!?)\\(\\s*)?" <>
          "Application\\.(?:#{verbs})\\(\\s*:(?<app>[a-z_]+),\\s*" <>
          "(?<module>__MODULE__|[A-Z]\\w*(?:\\.[A-Z]\\w*)*)\\b(?!\\.)" <>
          "(?<args>(?:[^()]++|\\((?&args)\\))*+)\\)" <>
          "(?:\\s*\\[\\s*:(?<index>[a-z_0-9]+)\\s*\\]" <>
          "|\\s*\\|>\\s*Keyword\\.(?:get|fetch!?)\\(\\s*:(?<piped>[a-z_0-9]+)" <>
          "|\\s*,\\s*:(?<argument>[a-z_0-9]+))?"
      )

    parts = [0 | ~w(app module args index piped passed argument)]

    literal_uses =
      for [app, key] <- Regex.scan(literal, source, capture: :all_but_first),
          do: {app, key, nil}

    keyed_uses =
      for match <- Regex.scan(keyed, source, capture: parts, return: :index),
          [_whole, app, module, args, index, piped, passed, argument] =
            Enum.map(match, &part(source, &1)),
          module = module_named(module, source, elem(hd(match), 0)),
          given = if(passed == "", do: "", else: argument),
          key <- [nil, index, piped, given | written_keys(args)],
          key != "",
          do: {app, key, module}

    literal_uses ++ keyed_uses
  end

  defp part(_source, {-1, 0}), do: ""
  defp part(source, {start, length}), do: binary_part(source, start, length)

  # The keys a call's arguments write, `key: value`.
  defp written_keys(args),
    do: List.flatten(Regex.scan(~r/(?<![:\w])([a-z_]\w*):\s/, args, capture: :all_but_first))

  # `__MODULE__` is the module defined last before `offset`, or itself
  # outside any. No library nests one module in another; a nested one
  # reads as its own short name, so a setting under it reads as misplaced
  # rather than passing.
  defp module_named("__MODULE__", source, offset) do
    case Regex.scan(~r/^\s*defmodule\s+([A-Z][\w.]*)/m, binary_part(source, 0, offset),
           capture: :all_but_first
         ) do
      [] -> "__MODULE__"
      names -> List.last(List.last(names))
    end
  end

  defp module_named(name, _source, _offset), do: name

  defp tree(glob) do
    for path <- Path.wildcard(Path.join(@root, glob)),
        do: {Path.relative_to(path, @root), File.read!(path)}
  end

  # Every configuration the libraries read, as
  # `{app, head}`: the literal key, or the module a configuration is keyed
  # by.
  defp lib_reads(sources \\ lib_sources()) do
    for {_path, source} <- sources,
        {app, key, module} <- config_uses(source, ~w(get_env fetch_env!?)),
        into: MapSet.new(),
        do: {app, module || key}
  end

  # The suites and the configuration, less this file, whose plants name
  # what its checks refuse.
  defp suite_sources do
    this = Path.relative_to(__ENV__.file, @root)

    for {path, _source} = file <-
          tree("apps/*/test/**/*.ex") ++ tree("apps/*/test/**/*.exs") ++ tree("config/*.exs"),
        path != this,
        do: file
  end

  defp lib_sources do
    for path <- Path.wildcard(Path.join(@root, "apps/*/lib/**/*.ex")),
        do: {Path.relative_to(path, @root), File.read!(path)}
  end

  # The names a deployment's .env carries that nothing in the tree reads:
  # every `${…}` name docker-compose.yml interpolates, every name
  # `cyfr up` mints for the tunnel key as its owner declares them
  # (`minted_link_names/0`), and every name the `cyfr` command reads as
  # its own, as their owner declares them (`cyfr_names/0`), less those a
  # release's reader spells.
  defp derived_compose_only do
    compose = File.read!(Path.join(@root, "docker-compose.yml"))

    interpolated =
      ~r/\$\{([A-Z][A-Z0-9_]*)/ |> Regex.scan(compose, capture: :all_but_first) |> List.flatten()

    carried = interpolated ++ minted_link_names() ++ cyfr_names()

    read =
      MapSet.new(
        spelled(~w(config/runtime.exs apps/cyfr/lib/cyfr/runtime_config.ex)) ++
          Roster.variables() ++
          machine_variables() ++
          Roster.deployment() ++
          locus_variables()
      )

    carried |> Enum.uniq() |> Enum.reject(&MapSet.member?(read, &1)) |> Enum.sort()
  end

  # The .env names of the tunnel key `cyfr up` mints, as their owner
  # declares them (apps/codex/internal/link/name.go's `KeyVar` and
  # `PublicVar`, which `cyfr up` writes).
  defp minted_link_names do
    ~r/^\s*(?:KeyVar|PublicVar)\s*=\s*"([A-Z][A-Z0-9_]*)"/m
    |> Regex.scan(File.read!(Path.join(@root, "apps/codex/internal/link/name.go")),
      capture: :all_but_first
    )
    |> List.flatten()
  end

  # The .env names the `cyfr` command reads as its own, as their owner
  # declares them (apps/codex/internal/release/enterprise.go's
  # `EnterpriseVar`, the machine's kind, which chooses its image).
  defp cyfr_names do
    ~r/^\s*(?:const\s+)?EnterpriseVar\s*=\s*"([A-Z][A-Z0-9_]*)"/m
    |> Regex.scan(File.read!(Path.join(@root, "apps/codex/internal/release/enterprise.go")),
      capture: :all_but_first
    )
    |> List.flatten()
  end

  # Every name a Locus role reads, as the settings vector holds them.
  defp locus_variables, do: @locus_settings

  defp spelled(files) do
    for file <- files,
        [name] <-
          Regex.scan(~r/"([A-Z][A-Z0-9_]*[A-Z0-9])"/, File.read!(Path.join(@root, file)),
            capture: :all_but_first
          ),
        do: name
  end

  # The names an env example documents: its assignment lines, commented or not.
  defp documented(file) do
    ~r/^#?[ \t]*([A-Z][A-Z0-9_]*)=/m
    |> Regex.scan(File.read!(Path.join(@root, file)), capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  # ---------------------------------------------------------------------------
  # The roster
  # ---------------------------------------------------------------------------

  describe "the entries" do
    test "keys and variables are each declared once, every variable under the prefix" do
      keys = Enum.map(Roster.entries(), & &1.key)
      assert keys == Enum.uniq(keys)

      variables = Roster.variables()
      assert variables == Enum.uniq(variables)
      assert Enum.all?(variables, &String.starts_with?(&1, "CYFR_"))

      foreign = Enum.map(Roster.foreign(), &elem(&1, 0))

      machine = machine_variables()
      assert machine == Enum.uniq(machine)
      assert Enum.all?(machine, &String.starts_with?(&1, "CYFR_"))

      for {a, b} <- [
            {variables, machine},
            {variables ++ machine, Roster.deployment()},
            {variables ++ machine, Roster.compose_only()},
            {Roster.deployment(), Roster.compose_only()},
            {variables ++ machine ++ Roster.deployment(), foreign}
          ] do
        assert MapSet.disjoint?(MapSet.new(a), MapSet.new(b))
      end
    end

    test "exactly the settings that move, and the four the tincture frames read live" do
      assert Enum.sort(Enum.map(Roster.entries(), & &1.key)) ==
               Enum.sort(~w(
                 max_athanors max_pairs_per_person
                 max_shared_threads_per_person max_people_per_thread
                 max_schedules_per_athanor max_feeds_per_athanor
                 max_external_servers_per_athanor mint_per_hour athanor_storage_bytes
                 mcp_subscription_max_concurrent mcp_subscription_max_ms
                 opus_events_max_concurrent opus_events_max_ms
                 session_ttl_hours webhook_max_skew_seconds webhook_idempotency_ttl_seconds
                 device_label health_ready_cache_ms decision_retention_days memory_retention_days
                 program_silence_ms
                 asset_credential_window_s frame_credential_deadline_s
                 frame_invocation_max frame_invocation_window_ms
                 identity_freshness_seconds
                 device_cert_seconds clock_skew_seconds confirmation_seconds
               ))

      for key <- ~w(asset_credential_window_s frame_credential_deadline_s) do
        {:ok, entry} = Roster.fetch(key)
        assert {entry.type, entry.default, entry.stale} == {:duration_s, 3_600, :serve}
      end

      for key <- ~w(frame_invocation_max frame_invocation_window_ms) do
        {:ok, entry} = Roster.fetch(key)
        assert entry.stale == :serve
      end
    end

    test "the identity, device and confirmation settings are Sanctum's, live and read through the store" do
      expected = %{
        "identity_freshness_seconds" => {:duration_s, 300},
        "device_cert_seconds" => {:duration_s, 3_600},
        "clock_skew_seconds" => {:duration_s, 60},
        "confirmation_seconds" => {:duration_s, 300}
      }

      for {key, {type, default}} <- expected do
        {:ok, entry} = Roster.fetch(key)
        assert {entry.type, entry.default} == {type, default}, key

        assert {entry.app, entry.stale} == {:sanctum, :refuse}

        assert entry.variable == "CYFR_" <> String.upcase(key)
      end
    end

    # Sanctum's ceiling on the server's athanors ships with a generous
    # default, and 0 removes it; an athanor's bytes, the
    # pairs a person holds, the shared threads a person makes and the
    # people in one ship with no ceiling, which an administrator sets.
    test "the server's athanors ship bounded; an athanor's bytes, pairs and a shared thread's ceilings unbounded" do
      for {key, default, said} <- [
            {"max_athanors", 10_000, "Unset, 10,000, and 0 removes the ceiling"},
            {"athanor_storage_bytes", nil, "Unset, no ceiling, and 0 is the same"},
            {"max_pairs_per_person", nil, "Unset, no ceiling, and 0 is the same"},
            {"max_shared_threads_per_person", nil, "unset, no ceiling, and 0 is the same"},
            {"max_people_per_thread", nil, "unset, no ceiling, and 0 is the same"}
          ] do
        {:ok, entry} = Roster.fetch(key)

        assert {entry.app, entry.type, entry.default, entry.stale} ==
                 {:sanctum, :integer, default, :refuse}

        assert entry.group in [:people, :spaces]

        assert entry.doc =~ said
        assert entry.validator.(0) == {:ok, 0}
      end
    end

    # The shared threads a person makes count while anyone sits in them,
    # one its maker archived or left too: what the cap's sentence tells a
    # maker who wonders why an archived thread still holds a place.
    test "the shared threads ceiling counts a thread its maker archived or left while anyone sits in it" do
      {:ok, entry} = Roster.fetch("max_shared_threads_per_person")
      assert entry.doc =~ "counted while anyone sits in it, whether they archived it or left it"
    end

    # A domain's capacity ceilings: read by the domain that counts the rows
    # at the write, refused stale, 1,000 unset, and 0 removes the ceiling,
    # as the other `max_*` caps read it.
    test "the domains' capacity ceilings are 1,000 unset and 0 removes them" do
      for key <- ~w(max_schedules_per_athanor max_feeds_per_athanor
                    max_external_servers_per_athanor) do
        {:ok, entry} = Roster.fetch(key)

        assert {entry.type, entry.default, entry.group} == {:integer, 1_000, :spaces}
        assert {entry.app, entry.stale} == {:cyfr, :refuse}
        assert entry.variable == "CYFR_" <> String.upcase(key)
        assert entry.doc =~ "unset, 1,000, and 0 removes the ceiling"

        assert entry.validator.(0) == {:ok, 0}
        assert entry.validator.("0") == {:ok, 0}
        assert entry.validator.(1_000_000_000) == {:ok, 1_000_000_000}

        for refused <- [-1, "-1", 1_000_000_001, "many", "1.5", 1.5] do
          assert {:error, "must be" <> _} = entry.validator.(refused), inspect(refused)
        end
      end
    end

    test "zero, a negative and a malformed value are refused" do
      for key <- ~w(identity_freshness_seconds device_cert_seconds clock_skew_seconds
                    confirmation_seconds) do
        {:ok, entry} = Roster.fetch(key)

        for bad <- ["0", "-1", "ten", "1.5", "", 0, -5, :x] do
          assert {:error, "must be" <> _} = entry.validator.(bad), "#{key} took #{inspect(bad)}"
        end

        assert {:ok, 1} = entry.validator.("1")
      end
    end

    # The mint rate is a rate bound, not a capacity cap: unset is the only
    # way it is off, and 0 is refused at the boot like any invalid security
    # value rather than read as off.
    test "the mint rate is a rate limit that refuses 0 and a stale value" do
      {:ok, entry} = Roster.fetch("mint_per_hour")

      assert {entry.app, entry.variable, entry.type, entry.default} ==
               {:sanctum, "CYFR_MINT_PER_HOUR", :integer, nil}

      assert {entry.group, entry.stale} == {:people, :refuse}

      assert entry.doc =~ "Unset, no bound"
      assert entry.doc =~ "0 is refused"

      # The guide row tells operators what a stored value outside the bounds
      # does; the bounds it names are the enforcer's.
      assert Sanctum.Provisioning.mint_per_hour_range() == 1..1_000_000
      assert entry.doc =~ "A stored value outside 1 to 1,000,000 refuses every stranger's mint"
      refute entry.doc =~ "meant off"
      assert entry.doc =~ "operators still mint their own, until the setting is reset"
      refute entry.doc =~ ~r/no cap|turns the cap off|removes the ceiling/

      for {good, value} <- [{1, 1}, {"1", 1}, {1_000_000, 1_000_000}, {"1000000", 1_000_000}] do
        assert entry.validator.(good) == {:ok, value}
      end

      for bad <- [0, "0", -1, "-1", "", "1.5", 1.5, 1_000_001, "1000001", "ten", nil, :x] do
        assert entry.validator.(bad) ==
                 {:error, "must be a whole number of athanors from 1 to 1000000"},
               inspect(bad)
      end

      assert Roster.read(entry, fn "CYFR_MINT_PER_HOUR" -> "0" end) ==
               {:error,
                "CYFR_MINT_PER_HOUR must be a whole number of athanors from 1 to 1000000."}

      assert Roster.read(entry, fn "CYFR_MINT_PER_HOUR" -> nil end) == {:ok, nil}
      assert Roster.read(entry, fn "CYFR_MINT_PER_HOUR" -> "30" end) == {:ok, 30}

      # The bounds are `Sanctum.Provisioning`'s, the mint's own check, and the
      # host's export roster lists the call that reads them.
      provisioning = Cyfr.Boundaries.sanctum_exports()["Sanctum.Provisioning"]
      assert {:mint_per_hour_range, 0} in provisioning
    end

    test "what acts on the whole machine is the operator's: a machine setting, none a platform setting" do
      machine = for %Machine{app: app, key: key} <- Roster.machine(), do: {app, key}

      assert machine == [
               {:logger, :level},
               {:cyfr, :opus_max_concurrent},
               {:cyfr, :opus_max_concurrent_per_tenant},
               {:cyfr, :locus_runtime_watch_poll_ms},
               {:cyfr, :locus_runtime_watch_misses},
               {:cyfr, :locus_backends_lease_ms},
               {:cyfr, :locus_backends_idle_ms},
               {:cyfr, :athanor_program_memory_bytes},
               {:cyfr, :mcp_rate_limit_max},
               {:cyfr, :mcp_rate_limit_window_ms},
               {:cyfr, :api_rate_limit_max},
               {:cyfr, :api_rate_limit_window_ms},
               {:cyfr, :webhook_per_ip_rate_limit_max}
             ]

      for %Machine{key: key, variable: variable, doc: doc} <- Roster.machine() do
        assert Roster.fetch(Atom.to_string(key)) == :error, "#{key} is a platform setting"
        refute variable in Roster.variables()
        assert is_binary(doc) and doc != ""
      end

      # The variable that pinned each is its only source now, with today's
      # default and validator.
      assert %Machine{variable: "CYFR_LOG_LEVEL", default: :info} =
               Roster.machine(:logger, :level)

      assert %Machine{variable: "CYFR_OPUS_MAX_CONCURRENT_PER_TENANT"} =
               Roster.machine(:cyfr, :opus_max_concurrent_per_tenant)

      assert %Machine{default: 30_000} = Roster.machine(:cyfr, :locus_backends_lease_ms)
      assert %Machine{default: nil} = Roster.machine(:cyfr, :athanor_program_memory_bytes)
      assert %Machine{default: 6_000} = Roster.machine(:cyfr, :webhook_per_ip_rate_limit_max)
      assert_raise ArgumentError, fn -> Roster.machine(:cyfr, :session_ttl_hours) end
    end

    test "unset, the API bucket's pair reads the MCP pair's value; each set, its own" do
      keys = ~w(mcp_rate_limit_max mcp_rate_limit_window_ms api_rate_limit_max
                api_rate_limit_window_ms)a

      for key <- keys, do: Prima.Test.Env.delete_app_env(:cyfr, key)

      assert %Machine{default: nil} = Roster.machine(:cyfr, :api_rate_limit_max)
      assert %Machine{default: nil} = Roster.machine(:cyfr, :api_rate_limit_window_ms)
      assert Cyfr.RuntimeConfig.rate_limit(:mcp) == {120, 60_000}
      assert Cyfr.RuntimeConfig.rate_limit(:api) == {120, 60_000}

      Prima.Test.Env.put_app_env(:cyfr, :mcp_rate_limit_max, 240)
      assert Cyfr.RuntimeConfig.rate_limit(:api) == {240, 60_000}

      Prima.Test.Env.put_app_env(:cyfr, :api_rate_limit_max, 30)
      Prima.Test.Env.put_app_env(:cyfr, :api_rate_limit_window_ms, 1_000)
      assert Cyfr.RuntimeConfig.rate_limit(:api) == {30, 1_000}
      assert Cyfr.RuntimeConfig.rate_limit(:mcp) == {240, 60_000}
    end

    test "each machine setting is written under the application its accessor reads it under" do
      reads = lib_reads()
      assert misplaced(Roster.machine(), reads) == []

      slots = Roster.machine(:cyfr, :opus_max_concurrent)

      # The slots under Sanctum would be written where nothing reads them.
      wrong = %{slots | app: :sanctum}

      assert misplaced([wrong], reads) == [
               {"CYFR_OPUS_MAX_CONCURRENT", :sanctum, :opus_max_concurrent}
             ]

      # Configured under a module, the slots are read where the module's
      # configuration is read, under `__MODULE__` or the module's name.
      keyed = %{slots | key: Opus.Planted}
      assert misplaced([keyed], reads) == [{"CYFR_OPUS_MAX_CONCURRENT", :cyfr, Opus.Planted}]

      for read <- [
            "def max, do: Application.get_env(:cyfr, __MODULE__)[:max]",
            "def max, do: Keyword.get(Application.fetch_env!(:cyfr, Opus.Planted), :max)"
          ] do
        planted = [
          {"apps/cyfr/lib/opus/planted.ex", "defmodule Opus.Planted do\n  #{read}\nend\n"}
        ]

        assert misplaced([keyed], lib_reads(planted)) == [], read
      end
    end

    test "no reader takes a live setting from the application environment, under any application" do
      reads =
        env_reads(tree("apps/*/lib/**/*.ex"), ~w(get_env fetch_env!? get_all_env compile_env!?))

      assert reads == [],
             """
             These read a platform setting from the application environment:

             #{Enum.map_join(reads, "\n", fn {path, app, key} -> "  #{path}: :#{app}, :#{key}" end)}

             A live setting is read through `Arca.PlatformSettings.effective/2`,
             which answers the environment's pin, the stored row or the default.
             """

      planted = [
        {"apps/sanctum/lib/planted.ex",
         "Keyword.get(Application.get_env(:sanctum, :caps, []), k)"},
        {"apps/cyfr/lib/planted.ex", "Application.fetch_env!(:cyfr, :frame_invocation_max)"},
        {"apps/arca/lib/planted.ex", "Application.get_env(:arca, :session_ttl_hours)"},
        {"apps/cyfr/lib/slots.ex", "Application.get_env(:cyfr, :opus_max_concurrent)"},
        {"apps/cyfr/lib/opus/planted.ex", "Application.get_env(:cyfr, :program_silence_ms, 0)"},
        # Keyed by a module: indexed, piped, passed, and given as a default.
        {"apps/cyfr/lib/indexed.ex",
         "Application.get_env(:cyfr, Cyfr.RateLimit)[:frame_invocation_max]"},
        {"apps/arca/lib/piped.ex",
         "Application.fetch_env!(:arca, __MODULE__) |> Keyword.get(:session_ttl_hours)"},
        {"apps/cyfr/lib/passed.ex",
         "Keyword.get(Application.get_env(:cyfr, __MODULE__, []), :program_silence_ms, 0)"},
        {"apps/sanctum/lib/default.ex",
         "Application.get_env(:sanctum, Sanctum.Planted, caps: [])"}
      ]

      assert env_reads(planted, ~w(get_env fetch_env!?)) == [
               {"apps/sanctum/lib/planted.ex", "sanctum", "caps"},
               {"apps/cyfr/lib/planted.ex", "cyfr", "frame_invocation_max"},
               {"apps/arca/lib/planted.ex", "arca", "session_ttl_hours"},
               {"apps/cyfr/lib/opus/planted.ex", "cyfr", "program_silence_ms"},
               {"apps/cyfr/lib/indexed.ex", "cyfr", "frame_invocation_max"},
               {"apps/arca/lib/piped.ex", "arca", "session_ttl_hours"},
               {"apps/cyfr/lib/passed.ex", "cyfr", "program_silence_ms"},
               {"apps/sanctum/lib/default.ex", "sanctum", "caps"}
             ]
    end

    test "no test sets a live setting in the application environment" do
      puts =
        env_reads(
          suite_sources(),
          ~w(put_env)
        )

      assert puts == [],
             """
             These set a platform setting in the application environment, where
             no reader reads it:

             #{Enum.map_join(puts, "\n", fn {path, app, key} -> "  #{path}: :#{app}, :#{key}" end)}

             A test sets one through `Cyfr.Test.Settings.put/2` (the Sanctum
             suite, `Sanctum.Test.Settings.put/2`).
             """

      planted = [
        {"apps/arca/test/planted_test.exs", "Application.put_env(:arca, :session_ttl_hours, 1)"},
        {"apps/cyfr/test/keyed_test.exs",
         "Application.put_env(:cyfr, Cyfr.RateLimit, frame_invocation_max: 1)"}
      ]

      assert env_reads(planted, ~w(put_env)) == [
               {"apps/arca/test/planted_test.exs", "arca", "session_ttl_hours"},
               {"apps/cyfr/test/keyed_test.exs", "cyfr", "frame_invocation_max"}
             ]
    end

    test "the Sanctum suite's declaration is the roster's, for the settings Sanctum reads" do
      sanctum = Sanctum.Test.Settings.defaults()

      assert Map.take(Roster.defaults(), Map.keys(sanctum)) == sanctum

      assert Enum.sort(Map.keys(sanctum)) ==
               Enum.sort(for %Entry{app: :sanctum, key: key} <- Roster.entries(), do: key)
    end

    test "a cap or a security window refuses stale; every limit and cache bound serves" do
      assert stale_violations(Roster.entries()) == []

      {:ok, cap} = Roster.fetch("max_athanors")
      {:ok, rate} = Roster.fetch("frame_invocation_max")

      assert stale_violations([%{cap | stale: :serve}, %{rate | stale: :refuse}]) == [
               {"max_athanors", :serve},
               {"frame_invocation_max", :refuse}
             ]
    end

    test "each validator takes the environment's text and a typed value, and names the form" do
      {:ok, rate} = Roster.fetch("frame_invocation_max")
      assert rate.validator.("240") == {:ok, 240}
      assert rate.validator.(240) == {:ok, 240}

      for bad <- ["0", "-1", "ten", "1.5", "60s", "", 0, :x] do
        assert {:error, "must be a whole number of requests from 1 to 1000000000"} =
                 rate.validator.(bad)
      end

      slots = Roster.machine(:cyfr, :opus_max_concurrent)
      assert {:error, _} = slots.validator.("31")
      assert slots.validator.("32") == {:ok, 32}

      {:ok, bytes} = Roster.fetch("athanor_storage_bytes")
      assert bytes.validator.("1099511627776") == {:ok, 1_099_511_627_776}

      level = Roster.machine(:logger, :level)
      assert level.validator.("debug") == {:ok, :debug}
      assert level.validator.(:warning) == {:ok, :warning}
      assert {:error, "must be a Logger level: " <> _} = level.validator.("loud")

      {:ok, label} = Roster.fetch("device_label")
      assert label.validator.(" my-laptop ") == {:ok, "my-laptop"}
      assert {:error, _} = label.validator.(String.duplicate("a", 256))
    end

    test "the installed data is each key's default and stale policy, and the environment's pin" do
      Prima.Test.Env.put_app_env(:cyfr, :deployment_pinned, [])
      defaults = Roster.defaults()

      assert map_size(defaults) == length(Roster.entries())
      assert defaults["max_athanors"] == %{default: 10_000, stale: :refuse}
      assert defaults["device_label"] == %{default: nil, stale: :serve}

      for {_key, declared} <- defaults do
        assert Map.keys(declared) |> Enum.sort() == [:default, :stale]
        refute is_function(declared.default)
      end

      Prima.Test.Env.put_app_env(:cyfr, :deployment_pinned, [{"max_athanors", 5}])

      assert Roster.defaults()["max_athanors"] == %{default: 10_000, stale: :refuse, pinned: 5}
      assert Roster.defaults()["max_feeds_per_athanor"] == %{default: 1_000, stale: :refuse}
    end
  end

  describe "the inventory" do
    test "the compose-only class is the names docker-compose.yml interpolates, cyfr up " <>
           "mints for the tunnel key or the cyfr command reads as its own that no release reads" do
      assert Roster.compose_only() |> Enum.sort() == derived_compose_only()
      assert "CYFR_CPU_LIMIT" in Roster.compose_only()

      # The minting owner's two names are found, and the one the boot
      # reads, the public half, is a deployment variable.
      assert minted_link_names() == ["CYFR_LINK_KEY", "CYFR_LINK_PUBLIC"]
      assert "CYFR_LINK_KEY" in Roster.compose_only()
      assert "CYFR_LINK_PUBLIC" in Roster.deployment()

      # The cyfr command's own name is found, and is compose-only: a
      # hosting machine's .env carries it, and its boot accepts it.
      assert cyfr_names() == ["CYFR_ENTERPRISE"]
      assert "CYFR_ENTERPRISE" in Roster.compose_only()
      assert Roster.unknown(["CYFR_ENTERPRISE"], []) == []

      # Caddy's certificate email is interpolated for Caddy and read by the
      # release, which refuses it with any browser address but `domain`: a
      # deployment variable.
      refute "CADDY_ACME_EMAIL" in Roster.compose_only()
      assert "CADDY_ACME_EMAIL" in Roster.deployment()
    end

    test "every name .env.example documents is declared, under the prefix or not" do
      declared =
        MapSet.new(
          Roster.variables() ++
            machine_variables() ++
            Roster.deployment() ++
            Roster.compose_only() ++
            locus_variables()
        )

      undeclared = Enum.reject(documented(".env.example"), &MapSet.member?(declared, &1))

      assert undeclared == [],
             ".env.example documents names no roster declares: #{inspect(undeclared)}"

      # A variable documented and declared nowhere fails the same check.
      refute "CYFR_PLANTED_KNOB" in declared
    end

    test "every deployment variable is one the boot reads" do
      sources =
        ~w(config/runtime.exs config/config.exs apps/cyfr/lib/cyfr/runtime_config.ex)
        |> Enum.map_join("\n", &File.read!(Path.join(@root, &1)))

      unread = Enum.reject(Roster.deployment(), &(sources =~ ~s|"#{&1}"|))
      assert unread == [], "the deployment list names variables nothing reads: #{inspect(unread)}"
    end

    test "every CYFR_* name the configuration spells is declared" do
      spelled =
        spelled(
          ~w(config/runtime.exs config/config.exs config/dev.exs config/prod.exs config/test.exs
             apps/cyfr/lib/cyfr/runtime_config.ex)
        )
        |> Enum.filter(&String.starts_with?(&1, "CYFR_"))
        |> Enum.uniq()

      assert Roster.unknown([], spelled) == []
    end
  end

  describe "unknown/2" do
    test "the install proof's cache is a foreign process variable" do
      assert Roster.unknown([], ["CYFR_PROOF_CACHE"]) == []
    end

    test "a file may name only the server's variables; the process may name another program's too" do
      assert Roster.unknown(["CYFR_HOST", "CYFR_MAX_ATHANORS", "CYFR_CPU_LIMIT", "PATH"], []) ==
               []

      assert Roster.unknown(["CYFR_RETIRED_KNOB"], []) == ["CYFR_RETIRED_KNOB"]

      assert Roster.unknown([], ["CYFR_TOKEN", "CYFR_TEST_RUN_ROOT", "HOME"]) == []
      assert Roster.unknown([], ["CYFR_NO_INTERACTIVE"]) == []
      assert Roster.unknown(["CYFR_TOKEN"], []) == ["CYFR_TOKEN"]
      assert Roster.unknown(["CYFR_B", "CYFR_A"], ["CYFR_A"]) == ["CYFR_A", "CYFR_B"]

      assert Roster.refusal(["CYFR_A"]) =~ "CYFR_A is not a variable this server reads"
    end

    test "a value a machine still holds for how long the browser ran idle refuses no start" do
      assert Roster.unknown(["CYFR_BROWSER_IDLE_MS"], ["CYFR_BROWSER_IDLE_MS"]) == []
    end

    test "every foreign name says whose it is" do
      assert ownerless(Roster.foreign()) == []
      assert ownerless([{"CYFR_PLANTED", ""} | Roster.foreign()]) == ["CYFR_PLANTED"]

      assert ownerless([{"PLANTED", "the planted program: a name outside the prefix"}]) == [
               "PLANTED"
             ]
    end
  end

  describe "the deployment's sentences" do
    # The image sets no CYFR_DATA_PATH: its storage root is the default
    # under the runtime stage's working directory, which the row names.
    test "CYFR_DATA_PATH's sentence names the root the image runs with" do
      dockerfile = File.read!(Path.join(@root, "Dockerfile"))
      refute dockerfile =~ ~r/^ENV\s+CYFR_DATA_PATH\b/m

      [workdir] =
        ~r/^WORKDIR\s+(\S+)\s*$/m
        |> Regex.scan(dockerfile, capture: :all_but_first)
        |> List.last()

      {:ok, %{base_path: base}} = Cyfr.RuntimeConfig.resolve_paths(fn _name -> nil end)
      default = Path.relative_to_cwd(base)
      {"CYFR_DATA_PATH", sentence} = List.keyfind(Roster.deployment_docs(), "CYFR_DATA_PATH", 0)

      assert sentence =~ "default `#{default}`"
      assert sentence =~ "`#{Path.join(workdir, default)}` in the image"
    end
  end

  describe "the names other programs own" do
    test "each is read by every program its sentence names" do
      assert unread(Roster.foreign()) == []

      assert unread([{"CYFR_PLANTED_KNOB", "the Codex CLI: a name it does not read"}]) == [
               {"CYFR_PLANTED_KNOB", "the Codex CLI"}
             ]

      assert unread([{"CYFR_TOKEN", "the installer: a name it does not read"}]) == [
               {"CYFR_TOKEN", "the installer"}
             ]
    end
  end

  # The programs a foreign row's sentence may name before its colon, each
  # with the files that program is. A name the program reads appears in
  # one of them, quoted for the Codex CLI's Go.
  @readers [
    {"the Codex CLI", {["apps/codex/**/*.go"], :quoted}},
    {"the installer", {["scripts/install.sh"], :bare}},
    {"the image's entrypoint", {["docker-entrypoint.sh"], :bare}},
    {"the test harness", {["apps/*/test/**/*", "tests/**/*", "scripts/**/*"], :bare}}
  ]

  # `{name, program}` for each program a row names that does not read it.
  defp unread(rows) do
    for {name, owner} <- rows,
        [named, _] = String.split(owner, ":", parts: 2),
        {program, files} <- @readers,
        String.contains?(named, program),
        not reads?(files, String.trim_trailing(name, "*")),
        do: {name, program}
  end

  defp reads?({globs, form}, name) do
    needle = if form == :quoted, do: ~s("#{name}), else: name

    globs
    |> Enum.flat_map(&Path.wildcard(Path.join(@root, &1)))
    |> Enum.reject(&(File.dir?(&1) or String.ends_with?(&1, "_test.go")))
    |> Enum.any?(&(&1 |> File.read!() |> String.contains?(needle)))
  end

  # The foreign rows whose name is not under the prefix or whose owner
  # sentence is missing.
  defp ownerless(rows) do
    for {name, owner} <- rows,
        not (String.starts_with?(name, "CYFR_") and is_binary(owner) and String.length(owner) > 10),
        do: name
  end

  describe "the restore's bar" do
    # `cyfr restore` puts its bar's name into the environment of every
    # one-off container it runs (`-e NAME=`), and the boot judges names, not
    # values: the name is the CLI's and the entrypoint's, spelled once in
    # the shared fixture.
    test "is a name the CLI and the image's entrypoint own, spelled as the shared fixture spells it" do
      %{"name" => name} = restore_barrier()

      assert [owner] = for({^name, owner} <- Roster.foreign(), do: owner)
      assert owner =~ "Codex CLI" and owner =~ "entrypoint"
      assert Roster.unknown([], [name]) == []
    end
  end

  defp restore_barrier,
    do: Jason.decode!(File.read!(Path.join(@root, "tests/fixtures/restore_barrier.json")))

  # ---------------------------------------------------------------------------
  # The boot, evaluated
  # ---------------------------------------------------------------------------

  # A server with no browser address, which a release must name.
  defp base_env do
    %{
      "CYFR_SECRET_KEY_BASE" => Base.encode64(:crypto.strong_rand_bytes(48)),
      "CYFR_CRYPTO_KEYRING" =>
        ~s({"primary":"k1","keys":{"k1":"#{Base.encode64(:crypto.strong_rand_bytes(32))}"}}),
      "RELEASE_NAME" => "cyfr",
      "CYFR_BROWSER" => "none"
    }
  end

  defp with_env(overrides, fun) do
    env = Map.merge(base_env(), overrides)
    previous = Map.new(env, fn {k, _} -> {k, System.get_env(k)} end)

    try do
      Enum.each(env, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      fun.()
    after
      Enum.each(previous, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end
  end

  defp read_prod_config! do
    Config.Reader.read!(Path.join(@root, "config/runtime.exs"), env: :prod, imports: :disabled)
  end

  defp refusal!, do: Exception.message(assert_raise(RuntimeError, &read_prod_config!/0))

  # The description the read configuration gives its CYFR
  # (`Cyfr.RuntimeConfig.instance_description/0`): the CYFR's settings,
  # the loopback port and the link as the boot keeps them, put in place for
  # the call alone, over the suite's id, database and storage. A refusal
  # raises, as at an opening.
  defp described!(config) do
    [{:cyfr, :instance_settings}, {:cyfr, :loopback_port}, {:cyfr, :link}]
    |> Enum.reduce(&Cyfr.RuntimeConfig.instance_description/0, fn {app, key}, inner ->
      fn -> Prima.Test.Env.with_app_env(app, key, Keyword.get(config[app], key), inner) end
    end)
    |> then(& &1.())
  end

  defp description_refusal!(config),
    do: Exception.message(assert_raise(RuntimeError, fn -> described!(config) end))

  # An https directory URL exactly `bytes` long.
  defp directory_url_of(bytes) do
    origin = "https://directory.example.com/"
    origin <> String.duplicate("d", bytes - byte_size(origin))
  end

  # The .env files a release sources sit at its RELEASE_ROOT.
  defp with_env_file(lines, fun) do
    dir = Path.join(System.tmp_dir!(), "cyfr-roster-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, ".env"), Enum.join(lines, "\n") <> "\n")

    try do
      with_env(%{"RELEASE_ROOT" => dir}, fun)
    after
      File.rm_rf!(dir)
    end
  end

  describe "config/runtime.exs" do
    test "a set platform setting is recorded as a pin; a set machine setting is written where its accessor reads it" do
      with_env(
        %{
          "CYFR_MCP_RATE_LIMIT_MAX" => "240",
          "CYFR_SESSION_TTL_HOURS" => "0",
          "CYFR_OPUS_MAX_CONCURRENT" => "64",
          "CYFR_LOCUS_BACKENDS_LEASE_MS" => "5000",
          "CYFR_ATHANOR_PROGRAM_MEMORY_BYTES" => "1073741824",
          "CYFR_LOG_LEVEL" => "debug"
        },
        fn ->
          config = read_prod_config!()

          # A platform setting is read through the accessor, which answers the pin.
          assert config[:cyfr][:deployment_pinned] == [{"session_ttl_hours", 0}]
          refute Keyword.has_key?(config[:sanctum] || [], :session_ttl_hours)

          # A machine setting pins nothing: its variable is its only source.
          assert config[:cyfr][:mcp_rate_limit_max] == 240
          assert config[:cyfr][:opus_max_concurrent] == 64
          assert config[:cyfr][:locus_backends_lease_ms] == 5_000
          assert config[:cyfr][:athanor_program_memory_bytes] == 1_073_741_824
          assert config[:logger][:level] == :debug
          refute Keyword.has_key?(config[:cyfr], :locus_runtime_watch_poll_ms)
        end
      )
    end

    test "nothing set pins nothing, and the production log level is info; CYFR_LOG_LEVEL sets it" do
      unset = Map.new(Roster.variables() ++ machine_variables(), &{&1, nil})

      with_env(unset, fn ->
        config = read_prod_config!()

        assert config[:cyfr][:deployment_pinned] == []
        assert config[:logger][:level] == :info
        refute Keyword.has_key?(config[:cyfr], :mcp_rate_limit_max)
      end)

      for level <- ~w(warning debug) do
        with_env(Map.put(unset, "CYFR_LOG_LEVEL", level), fn ->
          config = read_prod_config!()
          assert config[:logger][:level] == String.to_existing_atom(level)
          assert config[:cyfr][:deployment_pinned] == []
        end)
      end
    end

    test "a cap set is a pin, and nothing writes the caps to the application environment" do
      unset = Map.new(Roster.variables(), &{&1, nil})

      with_env(Map.put(unset, "CYFR_MAX_ATHANORS", "5"), fn ->
        config = read_prod_config!()

        assert config[:cyfr][:deployment_pinned] == [{"max_athanors", 5}]
        refute Keyword.has_key?(config[:sanctum] || [], :caps)
      end)
    end

    test "a set value the validator refuses stops the boot naming the variable" do
      for {name, bad} <- [
            {"CYFR_MAX_ATHANORS", "-1"},
            {"CYFR_SESSION_TTL_HOURS", "a day"},
            {"CYFR_LOG_LEVEL", "loud"},
            {"CYFR_MCP_RATE_LIMIT_MAX", "0"},
            {"CYFR_LOCUS_RUNTIME_WATCH_POLL_MS", "10"},
            {"CYFR_OPUS_MAX_CONCURRENT", "31"},
            {"CYFR_WEBHOOK_MAX_SKEW_SECONDS", "0"},
            {"CYFR_ASSET_CREDENTIAL_WINDOW_S", "1h"}
          ] do
        with_env(%{name => bad}, fn ->
          assert refusal!() =~ "[Cyfr] FATAL: #{name} must be"
        end)
      end
    end

    # A secret pasted into the wrong variable reaches no error and no log:
    # each refusal names the variable and the form, never the value.
    test "no setting's refusal shows the value it refuses" do
      marker = "sk-private-#{System.unique_integer([:positive])}"
      entries = Roster.entries() ++ Roster.machine()
      refused = Enum.filter(entries, &match?({:error, _}, Roster.read(&1, fn _ -> marker end)))

      # Every setting but the device label, whose label it would be.
      assert length(refused) == length(entries) - 1

      for %{variable: name} <- refused do
        with_env(%{name => marker}, fn ->
          message = refusal!()
          assert message =~ "[Cyfr] FATAL: #{name} must be"
          refute message =~ marker
        end)
      end
    end

    # A CYFR's keyring is its own: nothing derives one from the key base,
    # so a release's CYFR without it is refused naming it, whether the key
    # base is in the environment or in the .env file, and the refusal shows
    # no secret. The host's boot reads no keyring.
    test "a release's CYFR without CYFR_CRYPTO_KEYRING is refused naming it, the key base set or not" do
      key_base = Base.encode64(:crypto.strong_rand_bytes(48))
      link = Jason.decode!(File.read!(Path.join(@root, "tests/fixtures/link.json")))["names"]
      [%{"key" => link_key, "public" => public} | _] = link

      with_env_file(["CYFR_LINK_PUBLIC=" <> public], fn ->
        with_env(%{"CYFR_CRYPTO_KEYRING" => nil, "CYFR_SECRET_KEY_BASE" => key_base}, fn ->
          message = description_refusal!(read_prod_config!())
          assert message =~ "[Cyfr] FATAL: CYFR_CRYPTO_KEYRING is not set"
          refute message =~ key_base
        end)
      end)

      # A release's .env as an earlier build wrote it: everything but the
      # keyring.
      with_env_file(
        [
          "CYFR_SECRET_KEY_BASE=#{key_base}",
          "CYFR_LINK_KEY=" <> link_key,
          "CYFR_LINK_PUBLIC=" <> public
        ],
        fn ->
          with_env(%{"CYFR_CRYPTO_KEYRING" => nil, "CYFR_SECRET_KEY_BASE" => nil}, fn ->
            message = description_refusal!(read_prod_config!())
            assert message =~ "[Cyfr] FATAL: CYFR_CRYPTO_KEYRING is not set"
            refute message =~ key_base
          end)
        end
      )
    end

    test "the keyring CYFR_CRYPTO_KEYRING names is the one the CYFR seals with, and a malformed one is refused unshown" do
      key = :crypto.strong_rand_bytes(32)
      ring = ~s({"primary":"k1","keys":{"k1":"#{Base.encode64(key)}"}})

      with_env(%{"CYFR_CRYPTO_KEYRING" => ring}, fn ->
        assert described!(read_prod_config!()).keyring.ring ==
                 %{primary: "k1", keys: %{"k1" => key}}
      end)

      short = ~s({"primary":"k1","keys":{"k1":"#{Base.encode64(binary_part(key, 0, 31))}"}})

      with_env(%{"CYFR_CRYPTO_KEYRING" => short}, fn ->
        message = description_refusal!(read_prod_config!())

        assert message =~
                 "[Cyfr] FATAL: every key in CYFR_CRYPTO_KEYRING's keys must be base64 of at least 32 bytes"

        refute message =~ Base.encode64(binary_part(key, 0, 31))
      end)
    end

    test "a CYFR_* name nothing declares stops the boot naming it" do
      with_env(%{"CYFR_NO_SUCH_SETTING" => "64"}, fn ->
        message = refusal!()
        assert message =~ "[Cyfr] FATAL: CYFR_NO_SUCH_SETTING is not a variable"
      end)

      # Another program's name in the shell is not the server's to refuse.
      with_env(%{"CYFR_TOKEN" => "a-session", "CYFR_TEST_ANYTHING" => "1"}, fn ->
        assert is_list(read_prod_config!())
      end)
    end

    test "the cluster's settings, which no server reads, each stop the boot naming it" do
      for name <-
            ~w(CYFR_CLUSTER CYFR_CLUSTER_NODES CYFR_CLUSTER_DNS_QUERY CYFR_CLUSTER_NODE_BASENAME
               CYFR_CELL_COOKIE) do
        with_env(%{name => "on"}, fn ->
          assert refusal!() =~ "[Cyfr] FATAL: #{name} is not a variable this server reads"
        end)

        with_env_file([name <> "=on"], fn ->
          assert refusal!() =~ "[Cyfr] FATAL: #{name} is not a variable this server reads"
        end)
      end

      # The cluster suite's database was the test harness's, and is no name
      # any program reads now.
      with_env(%{"CYFR_CLUSTER_DATABASE_URL" => "postgres://cell"}, fn ->
        assert refusal!() =~ "CYFR_CLUSTER_DATABASE_URL is not a variable this server reads"
      end)
    end

    test "PostgreSQL's settings and the boot's migration switch, which no server reads, each stop the boot naming it" do
      for name <- ~w(CYFR_DATABASE CYFR_DATABASE_URL CYFR_DB_SSL CYFR_AUTO_MIGRATE) do
        with_env(%{name => "x"}, fn ->
          assert refusal!() =~ "[Cyfr] FATAL: #{name} is not a variable this server reads"
        end)

        with_env_file([name <> "=x"], fn ->
          assert refusal!() =~ "[Cyfr] FATAL: #{name} is not a variable this server reads"
        end)
      end
    end

    test "a boot whose environment carries the restore's bar empty, as the restore's offline evals run, is not refused" do
      %{"name" => name} = restore_barrier()

      with_env(%{name => ""}, fn ->
        assert Map.has_key?(System.get_env(), name)
        assert is_list(read_prod_config!())
      end)
    end

    test "a .env file may carry the server's names alone" do
      link = Jason.decode!(File.read!(Path.join(@root, "tests/fixtures/link.json")))["names"]
      [%{"key" => key, "public" => public, "address" => address} | _] = link

      with_env_file(
        [
          "CYFR_MCP_RATE_LIMIT_MAX=240",
          "CYFR_CPU_LIMIT=2",
          "CYFR_LINK_KEY=" <> key,
          "CYFR_LINK_PUBLIC=" <> public
        ],
        fn ->
          config = read_prod_config!()
          assert config[:cyfr][:mcp_rate_limit_max] == 240
          assert described!(config).addresses.private == address
        end
      )

      with_env_file(["CYFR_RETIRED_KNOB=1"], fn ->
        assert refusal!() =~ "CYFR_RETIRED_KNOB is not a variable this server reads"
      end)

      with_env_file(["CYFR_TOKEN=a-session"], fn ->
        assert refusal!() =~ "CYFR_TOKEN is not a variable this server reads"
      end)
    end

    test "the directory URL is read into Sanctum; it is cyfr.run's when unset" do
      with_env(%{"CYFR_DIRECTORY_URL" => nil}, fn ->
        config = read_prod_config!()
        assert config[:sanctum][:directory_url] == "https://cyfr.run"
      end)

      with_env(%{"CYFR_DIRECTORY_URL" => "https://directory.example.com/v1"}, fn ->
        config = read_prod_config!()
        assert config[:sanctum][:directory_url] == "https://directory.example.com/v1"

        # It is no platform setting: nothing pins it.
        assert config[:cyfr][:deployment_pinned] == []
      end)
    end

    test "a restore token is not a variable this server reads" do
      with_env_file(["CYFR_RESTORE_TOKEN=" <> String.duplicate("0f", 32)], fn ->
        assert refusal!() =~ "CYFR_RESTORE_TOKEN is not a variable this server reads"
      end)
    end

    test "one parse of the registry URL sets both applications' copies" do
      with_env(%{"CYFR_REGISTRY_URL" => nil}, fn ->
        config = read_prod_config!()
        assert config[:cyfr][:registry_url] == "cyfr.run"
        assert config[:sanctum][:registry_url] == "cyfr.run"
      end)

      with_env(%{"CYFR_REGISTRY_URL" => "registry.example.com:8443"}, fn ->
        config = read_prod_config!()
        assert config[:cyfr][:registry_url] == "registry.example.com:8443"
        assert config[:sanctum][:registry_url] == "registry.example.com:8443"
        assert config[:cyfr][:oci_registry_url] == "registry.registry.example.com:8443"
      end)
    end

    test "a directory URL as long as a preview can name is read, and one byte more is refused" do
      fits = directory_url_of(Prima.Confirmation.Preview.max_text())
      over = directory_url_of(Prima.Confirmation.Preview.max_text() + 1)

      # Both are directory URLs: the preview's bound alone tells them apart,
      # at boot here and in `Sanctum.Supervisor`, which asks the same check.
      assert Prima.Identity.Encoding.directory_url?(fits)
      assert Prima.Identity.Encoding.directory_url?(over)
      assert Sanctum.enrollment_directory?(fits)
      refute Sanctum.enrollment_directory?(over)

      with_env(%{"CYFR_DIRECTORY_URL" => fits}, fn ->
        assert read_prod_config!()[:sanctum][:directory_url] == fits
      end)
    end

    test "a malformed directory URL stops the boot naming the variable, never the value" do
      for bad <- [
            "http://directory.example.com",
            "https://directory.example.com/",
            "https://user@directory.example.com",
            "https://directory.example.com?next=1",
            "directory.example.com",
            "https://[::1]",
            # A directory URL, one byte longer than an enrollment's preview
            # can name.
            directory_url_of(Prima.Confirmation.Preview.max_text() + 1)
          ] do
        with_env(%{"CYFR_DIRECTORY_URL" => bad}, fn ->
          message = refusal!()
          assert message =~ "[Cyfr] FATAL: CYFR_DIRECTORY_URL must be a directory URL"
          assert message =~ "at most 1024 bytes long, over https, or over http on this machine"
          refute message =~ bad
        end)
      end
    end

    test "the setup token is the CYFR's description's, and a malformed one stops its opening naming the variable, never the value" do
      with_env(%{"CYFR_SETUP_TOKEN" => nil}, fn ->
        assert described!(read_prod_config!()).setup_token == nil
      end)

      token = String.duplicate("5e", 32)

      with_env(%{"CYFR_SETUP_TOKEN" => token}, fn ->
        config = read_prod_config!()
        assert described!(config).setup_token == token
        assert config[:cyfr][:deployment_pinned] == []
      end)

      for bad <- [
            String.duplicate("5E", 32),
            String.duplicate("5e", 31),
            String.duplicate("5e", 33),
            String.duplicate("zz", 32)
          ] do
        with_env(%{"CYFR_SETUP_TOKEN" => bad}, fn ->
          message = description_refusal!(read_prod_config!())

          assert message =~
                   "[Cyfr] FATAL: CYFR_SETUP_TOKEN must be exactly 64 lowercase hexadecimal"

          refute message =~ bad
        end)
      end
    end

    # No CYFR serves accounts: a .env still naming the account service's
    # settings names variables this server does not read, and the boot
    # refuses each by name rather than running without the account service
    # the operator meant to serve.
    test "a .env naming a setting of an account service this CYFR would serve refuses the boot, naming it" do
      for line <-
            ~w(CYFR_DIRECTORY_SERVE=writer CYFR_DIRECTORY_MAX_IDENTITIES=100000
                     CYFR_DIRECTORY_LOG_BYTES=1073741824 CYFR_DIRECTORY_RECOVERY_RESERVE_BYTES=10485760) do
        [name, _value] = String.split(line, "=")

        with_env_file([line], fn ->
          assert refusal!() =~ "#{name} is not a variable this server reads"
        end)
      end
    end

    test "unset, the CORS allowlist is the empty one" do
      with_env(%{"CYFR_CORS_ALLOWED_ORIGINS" => nil}, fn ->
        assert read_prod_config!()[:cyfr][:cors_allowed_origins] == []
      end)
    end
  end

  describe "a setting as a person reads it" do
    alias Cyfr.Platform.Settings

    defp delimited(number) do
      number
      |> Integer.to_string()
      |> String.reverse()
      |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
      |> String.reverse()
    end

    test "every setting has a name, a sentence and a part of the page, and every part holds one" do
      parts = Keyword.keys(Roster.groups())

      for %Entry{} = entry <- Roster.entries() do
        assert is_binary(entry.label) and entry.label != "", "#{entry.key} has no name"
        assert is_binary(entry.help) and entry.help != "", "#{entry.key} has no sentence"
        assert entry.group in parts, "#{entry.key} stands in no part of the page"
        refute entry.label =~ ~r/athanor|_/, "#{entry.key}'s name is not a person's word"
        refute entry.help =~ ~r/athanor|CYFR_|unset/i, "#{entry.key}'s sentence is the guide's"
        PrismWeb.Vocabulary.refute_vocabulary(entry.label <> " " <> entry.help)
      end

      labels = Enum.map(Roster.entries(), & &1.label)
      assert labels == Enum.uniq(labels)

      for part <- parts do
        assert Enum.any?(Roster.entries(), &(&1.group == part)), "the part #{part} is empty"
      end
    end

    # The sentence is checked against the declaration it words: an empty
    # field is the default, written as the page shows it, or no limit
    # where the default is none; and 0 is said wherever it is a value.
    test "every sentence says what an empty field does, by the default, and what 0 does where 0 is taken" do
      for %Entry{type: type} = entry <- Roster.entries(), type != :string do
        # The field's placeholder is the same answer, in a word or a number.
        {_amount, read_in} = Settings.shown(entry, entry.default)
        empty = Settings.empty(entry, read_in)

        # Beside a value read in its stored unit, the default in that unit.
        if is_integer(entry.default) and entry.unit != read_in do
          assert Settings.empty(entry, entry.unit) == delimited(entry.default), entry.key
        end

        case Settings.shown(entry, entry.default) do
          {nil, _unit} ->
            assert entry.help =~ "Empty means no limit", entry.key
            assert empty == "No limit", entry.key

          {amount, nil} ->
            assert entry.help =~ "Empty goes back to #{delimited(amount)}.", entry.key
            assert empty == delimited(amount), entry.key

          {amount, unit} ->
            assert entry.help =~ "Empty goes back to #{delimited(amount)} #{unit}.", entry.key
            assert empty == delimited(amount), entry.key
        end

        if match?({:ok, 0}, entry.validator.(0)) do
          assert entry.help =~ ~r/(?<![\d,])0(?![\d,])/,
                 "#{entry.key} takes 0 and does not say it"
        end
      end

      {:ok, label} = Roster.fetch("device_label")
      assert label.help =~ "Empty uses the machine's own name"
      assert Settings.empty(label, nil) == "The machine's own name"
      {:ok, mint} = Roster.fetch("mint_per_hour")
      assert mint.help =~ "0 is not accepted"
      assert {:error, _} = mint.validator.(0)
    end

    test "a unit a person reads is one the stored unit converts to, and a count has neither" do
      for %Entry{} = entry <- Roster.entries() do
        case {entry.unit, entry.shown} do
          {nil, nil} ->
            :ok

          {unit, unit} ->
            assert Settings.shown(entry, 3) == {3, unit}
            assert Settings.stored(entry, "3", unit) == {:ok, "3"}

          {unit, shown} ->
            assert {:ok, stored} = Settings.stored(entry, "3", shown), entry.key
            assert Settings.shown(entry, stored) == {3, shown}
            assert Settings.stored(entry, "3", unit) == {:ok, "3"}
        end
      end
    end
  end
end
