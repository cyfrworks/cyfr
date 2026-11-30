# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
unless Code.ensure_loaded?(Cyfr.Test.NestedExecution) do
  defmodule Cyfr.Test.NestedExecution do
    @moduledoc """
    Builds real nested runs from the checked-in `nested-probe` reagent
    (`test_wasm/nested_probe/`, `r:local.nested-probe:0.1.0`, its bytes and
    WIT folder `Cyfr.Test.Guests`'s `:nested_probe`), which runs in a real
    runner and answers what CYFR answered each call it made.

    Its two functions (`wit/nested-probe.wit`): `api#echo` answers its
    `input`, a JSON text, calling nothing (`echo/1`); `api#steps` runs its
    steps in order (`steps/1`) and answers one result for each in its JSON
    form (`tests/fixtures/json_form.json`): `{"ok": null}` for a step that
    answers nothing, `{"ok": text}` for a call's answer, the JSON text of
    what CYFR answered (a child's result in its JSON form, its `err` case
    included, or a tool's result), and `{"err": error}` for CYFR's error
    (`{"refused": refusal}`, `{"failed": refusal}` or `{"uncertain":
    operation}`). A step is `{"call": call}`, `{"start": call}`, which
    begins a call a later `{"wait": i}` or `{"drop": i}` names by its
    index, `{"emit": json}`, `{"sleep": ms}` or `"trap"`; a call is
    `run/2`'s child (`cyfr:host/invoke`'s `run`) or `tool/3`'s catalog
    call. A call begun and neither waited for nor dropped is dropped when
    the steps end, and a dropped child is stopped. A nested run is a
    `run/2` whose call is steps of its own.

    `allowed_tools` matters: a probe's catalog calls run under a
    consent-rooted authority, and a tool outside the consented edge is
    denied. `publish_probe!/2` plants the probe, its WIT folder with it,
    in a private seed tree and registers it, with a manifest `caps.tools`
    block that `Sanctum.Consent.Bootstrap` expands into the minted
    consent's ingress edge.
    """

    @probe_ref "r:local.nested-probe:0.1.0"
    @default_allowed_tools ["entry.search"]

    @doc "The probe's reference, pinned at its version."
    def probe_ref, do: @probe_ref

    @doc """
    The files of the WIT folder `dir` as a reagent's unit carries them,
    under `wit/`: `{segments, bytes}` pairs, as
    `Compendium.Registry.publish_bytes/4` takes them in `:unit_files`. For
    a reagent the suite's guests do not hold (`Cyfr.Test.Guests`).
    """
    def wit_unit_files(dir) do
      for path <- Prima.Test.SourceTree.files!(Path.join(dir, "**/*.wit")) do
        {["wit" | Path.split(Path.relative_to(path, dir))], File.read!(path)}
      end
    end

    @doc "The call document of the probe's `api#echo`, which answers `value` as its JSON text."
    def echo(value \\ %{}),
      do: %{"function" => "api#echo", "args" => %{"input" => Jason.encode!(value)}}

    @doc "The call document of the probe's `api#steps`, running `steps` in order."
    def steps(steps) when is_list(steps),
      do: %{"function" => "api#steps", "args" => %{"steps" => steps}}

    @doc """
    The call that runs a child, `invoke.run`'s `child`: the reagent
    `:reference` (default the probe) called with `call`, a call document,
    its args as JSON text, through the need `:need` and the account
    `:connection` when either is given.
    """
    def run(call, opts \\ []) do
      child =
        %{
          "reference" => Keyword.get(opts, :reference, @probe_ref),
          "function" => Map.fetch!(call, "function"),
          "args" => Jason.encode!(Map.fetch!(call, "args"))
        }
        |> put_given("need", Keyword.get(opts, :need))
        |> put_given("connection", Keyword.get(opts, :connection))

      %{"run" => child}
    end

    defp put_given(map, _key, nil), do: map
    defp put_given(map, key, value), do: Map.put(map, key, value)

    @doc "The call of the catalog tool `name` with `action` and `args`, `invoke.tool`'s."
    def tool(name, action, args \\ %{}),
      do: %{"tool" => %{"name" => name, "action" => action, "args" => Jason.encode!(args)}}

    @doc "The one catalog call `held_input/0` makes: `entry.search`, which the probe's consent grants."
    def search, do: tool("entry", "search", %{"query" => "nested-probe"})

    @doc """
    The call document of a probe run that makes one catalog call
    (`search/0`) and answers what CYFR said: a run a test can hold at its
    `tool_call` host call, its guest in the middle of its work.
    """
    def held_input, do: steps([%{"call" => search()}])

    @doc """
    Plant the probe in a private seed tree and register it. Call from a
    setup block that has already pointed `:arca, :base_path` at a temp
    dir and checked out the SQL sandbox; run
    `Sanctum.Consent.Bootstrap.run/1` afterwards to mint the consent
    the probe executes under. Options: `:allowed_tools` (its `caps.tools`),
    `:limits` (its `caps.limits`), `:dependencies` (the references its
    manifest names as static dependencies, each an edge of its consent),
    `:name` (default `nested-probe`: the same binary under another name),
    `:wasm` and `:unit_files` (another reagent's bytes and WIT folder, as
    `Cyfr.Test.Guests` answers them, in place of the probe's) and
    `:isolate` (default true: point `:seed_path` at a fresh private tree
    first; false to plant beside what is there). Answers `:ok`.
    """
    def publish_probe!(ctx, opts \\ []) do
      tools = Keyword.get(opts, :allowed_tools, @default_allowed_tools)
      name = Keyword.get(opts, :name, "nested-probe")
      if Keyword.get(opts, :isolate, true), do: Cyfr.Test.SeedBundle.isolate!()

      caps =
        case Keyword.get(opts, :limits) do
          nil -> %{"tools" => tools}
          limits -> %{"tools" => tools, "limits" => limits}
        end

      manifest =
        %{
          "name" => name,
          "version" => "0.1.0",
          "publisher" => "local",
          "description" => "Nested-run characterization probe",
          "caps" => caps
        }
        |> then(fn manifest ->
          case Keyword.get(opts, :dependencies, []) do
            [] -> manifest
            refs -> Map.put(manifest, "dependencies", %{"static" => refs})
          end
        end)

      unit_files =
        Keyword.get_lazy(opts, :unit_files, fn -> Cyfr.Test.Guests.unit_files(:nested_probe) end)

      wit = for {segments, bytes} <- unit_files, do: {Enum.join(segments, "/"), bytes}

      {:ok, _entry} =
        Arca.Test.UnitFixtures.ship_and_register!(
          ctx,
          "r",
          "local",
          name,
          "0.1.0",
          manifest: manifest,
          wasm: Keyword.get_lazy(opts, :wasm, fn -> Cyfr.Test.Guests.wasm(:nested_probe) end),
          files: wit
        )

      :ok
    end

    @doc """
    Run the probe with `call`, its call document, through the
    consent-rooted path (`Opus.run_root/5`, `opts` its own). Answers
    `{:ok, output, result}`, `output` the run's result in its JSON form
    and `result` what `Opus.run_root/5` answered, or its `{:error,
    reason}`.
    """
    def run_probe(ctx, call, opts \\ []) do
      case Opus.run_root(ctx, :default, @probe_ref, call, opts) do
        {:ok, result} -> {:ok, result.output, result}
        other -> other
      end
    end
  end
end
