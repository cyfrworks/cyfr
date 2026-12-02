# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.EmbedsTest.LibraryReads do
  @moduledoc false
  # A store that reads no byte of the units the test names: each read of
  # one of their files is told to the test, and refused, so a build that
  # read a library before its bound allowed it answers that refusal. Or,
  # configured `{:grown, name, extra}`, one whose `.wit` files of the unit
  # `name` read with `extra` after their bytes, while their usage is what
  # they hold: a file that grew after it was measured.
  use Arca.Storage.TestDouble

  def get(actor, path) do
    case Application.get_env(:cyfr, __MODULE__) do
      {test, names} when is_pid(test) ->
        if Enum.any?(names, &(&1 in path)) do
          send(test, {:library_read, path})
          {:error, :eacces}
        else
          Arca.Adapters.Local.get(actor, path)
        end

      {:grown, name, extra} ->
        with {:ok, bytes} <- Arca.Adapters.Local.get(actor, path) do
          if name in path and String.ends_with?(List.last(path), ".wit"),
            do: {:ok, bytes <> extra},
            else: {:ok, bytes}
        end

      nil ->
        Arca.Adapters.Local.get(actor, path)
    end
  end
end

defmodule Compendium.EmbedsTest do
  @moduledoc """
  Embedding without a Rust toolchain, through the public tools: the pins
  a build resolves under its caller, in the caller's own athanor, and
  every refusal a person meets before anything is built, each in its
  sentence; what registration proves of a composed reagent from its bytes
  alone, and that the count it proves, and only that count, reaches the
  runner; and the `embeddable` filter of search and list.

  The libraries and the composed reagent are `tests/wasm/embed/`'s,
  published as a pull publishes a reagent; the reagent a build would
  compose is scaffolded as an author scaffolds one, and every build here
  is refused before its request is sent. `Cyfr.Integration.Locus.EmbedTest`
  builds and runs one for real.
  """
  use ExUnit.Case, async: false

  alias Compendium.Builds.Provider, as: Build
  alias Compendium.{EntryPath, Registry, ReleaseDigest}
  alias Cyfr.Test.LocusService

  require Ecto.Query

  @moduletag timeout: 120_000

  @embed Path.expand("../../../../tests/wasm/embed", __DIR__)
  @probe Path.expand("../../../../tests/wasm/probe", __DIR__)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    dir = Path.join(System.tmp_dir!(), "embeds_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, dir})

    ctx = %{Sanctum.TestContext.local(:api) | athanor_id: Prima.UUID7.generate_id("ath")}
    other = %{Sanctum.TestContext.local(:api) | athanor_id: Prima.UUID7.generate_id("ath")}

    for athanor <- [ctx, other] do
      Arca.Test.Actor.athanor!(athanor.athanor_id)
      :ok = Arca.ensure_roots(Sanctum.Context.actor(athanor))
    end

    Cyfr.Test.SeedBundle.isolate!()

    on_exit(fn ->
      for athanor <- [ctx, other],
          do:
            Prima.Test.Slots.clear_unreaped(
              Opus.Slots,
              Opus.Attempt.slot_key(athanor.instance, athanor.athanor_id)
            )

      File.rm_rf!(dir)
    end)

    # Registered after the restore, so it runs before it.
    Cyfr.Test.Sandbox.stop_work_on_exit()
    LocusService.configure!()

    for athanor <- [ctx, other], do: Sanctum.TestContext.ready!(athanor.athanor_id)

    {:ok, ctx: ctx, other: other}
  end

  # ---------------------------------------------------------------------------
  # The fixtures
  # ---------------------------------------------------------------------------

  defp bytes(name), do: File.read!(Path.join(@embed, name <> ".wasm"))
  defp digest(name), do: Prima.Digest.sha256(bytes(name))
  defp wit(crate), do: File.read!(Path.join([@embed, crate, "wit", crate <> ".wit"]))

  defp pin(reference, digest), do: %{"reference" => reference, "digest" => digest}

  # Publish `wasm` as `name` at 0.1.0, with `wit` as its WIT folder and
  # `manifest` beside its identity.
  defp publish(ctx, name, wasm, wit, manifest \\ %{}) do
    manifest =
      Map.merge(manifest, %{"name" => name, "version" => "0.1.0", "description" => name})

    Registry.publish_bytes(
      ctx,
      wasm,
      %{name: name, version: "0.1.0", description: name, manifest: Jason.encode!(manifest)},
      unit_files: wit
    )
  end

  defp libraries!(ctx) do
    {:ok, _} =
      publish(ctx, "indicators", bytes("indicators"), [
        {["wit", "indicators.wit"], wit("indicators")}
      ])

    {:ok, _} = publish(ctx, "stats", bytes("stats"), [{["wit", "stats.wit"], wit("stats")}])
    :ok
  end

  # The composed reagent's WIT folder, as its build leaves it.
  defp embedder_wit do
    [
      {["wit", "embedder.wit"], wit("embedder")},
      {["wit", "deps", "embeds-1", "indicators.wit"], wit("indicators")},
      {["wit", "deps", "embeds-2", "stats.wit"], wit("stats")}
    ]
  end

  defp two_pins,
    do: [
      pin("r:local.indicators:0.1.0", digest("indicators")),
      pin("r:local.stats:0.1.0", digest("stats"))
    ]

  # A reagent scaffolded as an author scaffolds one, its manifest then
  # naming `embeds` beside the identity keys `declared` it keeps, and
  # compiled with the build tool.
  defp compile_embedding(ctx, embeds, extra_sources, declared) do
    reference = "r:local.averages:0.1.0"
    base = EntryPath.version_dir("r", "local", "averages", "0.1.0")
    actor = Sanctum.Context.actor(ctx)

    if Arca.get(actor, base ++ ["src", "src", "lib.rs"]) == {:error, :not_found},
      do: {:ok, _} = Compendium.Scaffold.create(ctx, "averages", "r", "0.1.0")

    manifest =
      %{"name" => "averages", "version" => "0.1.0", "publisher" => "local"}
      |> Map.take(declared)
      |> Map.merge(%{"description" => "Averages through its libraries", "embeds" => embeds})

    :ok =
      Arca.put(
        actor,
        EntryPath.manifest_path("r", "local", "averages", "0.1.0"),
        Jason.encode!(manifest)
      )

    for {path, content} <- extra_sources,
        do: :ok = Arca.put(actor, base ++ ["src" | path], content)

    Build.handle("build", ctx, %{"action" => "compile", "reference" => reference})
  end

  defp refusal(ctx, embeds, extra_sources \\ [], declared \\ ~w(name version publisher)) do
    assert {:error, reason} = compile_embedding(ctx, embeds, extra_sources, declared)
    Sanctum.Refusals.render(reason)
  end

  # From here on, a read of any file of the units `names` is refused and
  # told to the test as `{:library_read, path}`.
  defp observe_library_reads!(names) do
    Prima.Test.Env.put_app_env(:cyfr, Compendium.EmbedsTest.LibraryReads, {self(), names})
    Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Compendium.EmbedsTest.LibraryReads)
  end

  # What a library is charged against a build's input bound: its bytes and
  # its WIT.
  defp charged(name), do: byte_size(bytes(name)) + byte_size(wit(name))

  @over_bound ~r/^The sources \((\d+) bytes\) and the libraries r:local\.indicators:0\.1\.0 \((\d+) bytes of WASM and WIT\) and r:local\.stats:0\.1\.0 \((\d+) bytes of WASM and WIT\) come to (\d+) bytes, and a build reads at most 1048576 bytes \(1 MiB\) of sources and libraries together; embed a smaller library or fewer, or make the sources smaller\.$/

  defp run(ctx, reference, function, args) do
    Opus.Provider.handle("execution", ctx, %{
      "action" => "run",
      "reference" => reference,
      "function" => function,
      "args" => args
    })
  end

  # ---------------------------------------------------------------------------
  # Resolution at the build
  # ---------------------------------------------------------------------------

  test "a pin on another athanor's library is refused as one that exists nowhere",
       %{ctx: ctx, other: other} do
    :ok = libraries!(ctx)

    theirs = refusal(other, [pin("r:local.indicators:0.1.0", digest("indicators"))])
    nowhere = refusal(other, [pin("r:local.nowhere:0.1.0", digest("indicators"))])

    assert theirs ==
             "embeds pins r:local.indicators:0.1.0, which is not in this athanor's Compendium."

    # The sentence says nothing of whether the library exists elsewhere.
    assert nowhere == String.replace(theirs, "indicators", "nowhere")
  end

  test "each refusal a person meets before a build is sent, in its sentence", %{ctx: ctx} do
    :ok = libraries!(ctx)

    need = %{
      "type" => "api_key:example.com",
      "reason" => "to call the example API",
      "fields" => ["EXAMPLE_KEY"],
      "hosts" => ["api.example.com"]
    }

    {:ok, _} =
      publish(
        ctx,
        "asking",
        bytes("indicators"),
        [{["wit", "indicators.wit"], wit("indicators")}],
        %{
          "needs" => %{"api_key" => need},
          "caps" => %{"egress" => %{"domains" => ["api.example.com"]}}
        }
      )

    {:ok, caller} =
      publish(
        ctx,
        "caller",
        File.read!(Path.join(@probe, "probe.wasm")),
        probe_wit()
      )

    third = pin("r:local.third:0.1.0", "sha256:" <> String.duplicate("c", 64))

    assert refusal(ctx, two_pins() ++ [third]) ==
             "The manifest is refused: embeds names 3 libraries; a reagent embeds at most 2, " <>
               "so name 2 or fewer."

    assert refusal(ctx, [pin("r:local.indicators:0.1.0", digest("stats"))]) ==
             "embeds pins r:local.indicators:0.1.0 at #{digest("stats")}, and this athanor's " <>
               "r:local.indicators:0.1.0 is #{digest("indicators")}; pin the digest it holds, or " <>
               "the version that has the bytes you want."

    assert refusal(ctx, [pin("r:local.asking:0.1.0", digest("indicators"))]) ==
             "r:local.asking:0.1.0 cannot be embedded: it declares needs, and an embedded " <>
               "library asks for nothing."

    first_host =
      caller.imports |> Jason.decode!() |> Enum.find(&(not String.starts_with?(&1, "wasi:")))

    assert first_host =~ ~r/^cyfr:host\//

    assert refusal(ctx, [pin("r:local.caller:0.1.0", caller.digest)]) ==
             "r:local.caller:0.1.0 cannot be embedded: it imports #{first_host}, and an " <>
               "embedded library imports nothing beyond WASI 0.2."

    # The sources and the libraries share the build's one input bound, each
    # library charged its bytes and its WIT.
    filler = String.duplicate("/", 1_048_576 - 64_000)
    sentence = refusal(ctx, two_pins(), [{["src", "filler.rs"], filler}])

    assert sentence =~ @over_bound

    [sources, indicators, stats, total] =
      @over_bound
      |> Regex.run(sentence, capture: :all_but_first)
      |> Enum.map(&String.to_integer/1)

    assert {indicators, stats} == {charged("indicators"), charged("stats")}
    assert total == sources + indicators + stats
    assert sources <= 1_048_576
  end

  test "sources that fill the allowance are refused before a byte of any library is read",
       %{ctx: ctx} do
    :ok = libraries!(ctx)
    observe_library_reads!(~w(indicators stats))

    filler = String.duplicate("/", 1_048_576)
    sentence = refusal(ctx, two_pins(), [{["src", "filler.rs"], filler}])

    assert sentence =~ @over_bound

    [sources, indicators, stats, total] =
      @over_bound
      |> Regex.run(sentence, capture: :all_but_first)
      |> Enum.map(&String.to_integer/1)

    assert {indicators, stats} == {charged("indicators"), charged("stats")}
    assert total == sources + indicators + stats

    # Neither library's bytes nor its WIT was read: the bound was checked on
    # what their files measure.
    refute_received {:library_read, _path}
  end

  test "a library's WIT file that grew after it was measured is refused, and nothing is sent",
       %{ctx: ctx} do
    :ok = libraries!(ctx)
    test = self()
    handler = "embeds-test-progress-#{System.unique_integer([:positive])}"

    # A build the builder was sent reports its progress; one refused
    # before it was sent reports none.
    :telemetry.attach(
      handler,
      [:cyfr, :locus, :build, :progress],
      fn _event, _measurements, meta, _config ->
        if meta.athanor_id == ctx.athanor_id, do: send(test, {:progress, meta.phase})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    extra = "// grown after it was measured\n"

    Prima.Test.Env.put_app_env(
      :cyfr,
      Compendium.EmbedsTest.LibraryReads,
      {:grown, "indicators", extra}
    )

    Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Compendium.EmbedsTest.LibraryReads)

    measured = byte_size(wit("indicators"))

    assert refusal(ctx, two_pins()) ==
             "r:local.indicators:0.1.0 changed while the build was reading it: its " <>
               "wit/indicators.wit held #{measured} bytes, then " <>
               "#{measured + byte_size(extra)}; build again."

    refute_received {:progress, _phase}
  end

  test "a library of more WIT files than a build sends is refused before anything is sent",
       %{ctx: ctx} do
    parts = for n <- 1..64, do: {["wit", "part-#{n}.wit"], "// part #{n} of the package\n"}

    {:ok, _} =
      publish(ctx, "wide", bytes("indicators"), [
        {["wit", "indicators.wit"], wit("indicators")} | parts
      ])

    assert refusal(ctx, [pin("r:local.wide:0.1.0", digest("indicators"))]) ==
             "r:local.wide:0.1.0 has 65 WIT files at the top of its wit/ folder, and a build " <>
               "sends at most 64 of one library; put its package in 64 files or fewer."
  end

  test "a reagent that pins its own reference is refused at registration and at the build",
       %{ctx: ctx, other: other} do
    sentence = fn reference ->
      ~s(The manifest is refused: embeds pins "#{reference}", which is this reagent itself; ) <>
        "a reagent embeds other reagents, never itself."
    end

    # The composed bytes hold indicators: its own reference pinned at that
    # genuine nested digest. The manifest names no publisher, so the
    # manifest alone does not say the pin is its own; registration does,
    # from the reference it registers.
    own = pin("r:local.embedder:0.1.0", digest("indicators"))

    assert {:error, reason} =
             publish(other, "embedder", bytes("embedder"), embedder_wit(), %{"embeds" => [own]})

    assert Sanctum.Refusals.render(reason) == sentence.("r:local.embedder:0.1.0")

    # Declaring its publisher too, the manifest check refuses it the same.
    assert {:error, reason} =
             publish(other, "embedder", bytes("embedder"), embedder_wit(), %{
               "publisher" => "local",
               "embeds" => [own]
             })

    assert Sanctum.Refusals.render(reason) == sentence.("r:local.embedder:0.1.0")
    assert {:error, :not_found} = Registry.get(other, "embedder", "0.1.0", "local", "r")

    # The build refuses it before any pin is resolved, from the reference it
    # builds, the manifest naming no publisher.
    :ok = libraries!(ctx)
    self_pin = [pin("r:local.averages:0.1.0", digest("indicators"))]

    assert refusal(ctx, self_pin, [], ~w(name version)) == sentence.("r:local.averages:0.1.0")
    assert refusal(ctx, self_pin) == sentence.("r:local.averages:0.1.0")
  end

  # ---------------------------------------------------------------------------
  # What registration proves from the bytes
  # ---------------------------------------------------------------------------

  test "a composed reagent registered from its bytes alone gets the count they prove, and runs",
       %{other: other} do
    # No library is in this athanor: the bytes alone carry them.
    manifest = %{"embeds" => two_pins()}
    assert {:ok, row} = publish(other, "embedder", bytes("embedder"), embedder_wit(), manifest)

    assert row.digest == digest("embedder")
    stored = Jason.decode!(row.manifest)
    assert Prima.Manifest.Embeds.from_manifest(stored) |> length() == 2

    # The release digest covers the pins: the same bytes without them are
    # another release.
    assert {:ok, row.release_digest} == ReleaseDigest.compute(row.digest, stored)
    assert {:ok, bare} = ReleaseDigest.compute(row.digest, Map.delete(stored, "embeds"))
    refute bare == row.release_digest

    :ok = grant!(other, "r:local.embedder")

    # Three memories, one each: the run holds them because the count
    # reached its runner, signed.
    assert {:ok, mean} =
             run(other, "r:local.embedder:0.1.0", "api#mean", %{"series" => [1, 2, 3, 6]})

    assert output(mean) == 3.0

    assert {:ok, ema} =
             run(other, "r:local.embedder:0.1.0", "api#ema", %{"series" => [1, 3], "period" => 1})

    assert output(ema) == [1.0, 3.0]
  end

  test "the same bytes registered without their pins hold no count, and their run is refused",
       %{other: other} do
    assert {:ok, row} = publish(other, "unpinned", bytes("embedder"), embedder_wit())
    assert Prima.Manifest.Embeds.from_manifest(Jason.decode!(row.manifest)) == []

    :ok = grant!(other, "r:local.unpinned")

    assert {:error, reason} = run(other, "r:local.unpinned:0.1.0", "api#mean", %{"series" => [1]})

    assert Sanctum.Refusals.render(reason) ==
             "The reagent r:local.unpinned:0.1.0 holds 3 memories, and the 0 libraries CYFR " <>
               "verified in it allow at most 1."
  end

  test "a pin the bytes do not hold, and a nested component that imports CYFR, are refused",
       %{other: other} do
    missing = pin("r:local.missing:0.1.0", "sha256:" <> String.duplicate("0", 64))

    assert {:error, {:invalid_argument, sentence}} =
             publish(other, "embedder", bytes("embedder"), embedder_wit(), %{
               "embeds" => [hd(two_pins()), missing]
             })

    assert sentence ==
             "The reagent does not hold r:local.missing:0.1.0 at #{missing["digest"]}, which " <>
               "its embeds pins; build it with the libraries embeds names."

    # A component nesting the probe, which imports cyfr:host: pinned as a
    # library, it is refused for its import.
    probe = File.read!(Path.join(@probe, "probe.wasm"))

    nesting =
      <<0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00, 0x04>> <> leb(byte_size(probe)) <> probe

    probe_digest = Prima.Digest.sha256(probe)
    {:ok, %{imports: [first_host | _]}} = probe_imports(probe)

    assert {:error, {:invalid_argument, sentence}} =
             publish(other, "nesting", nesting, [], %{
               "embeds" => [pin("r:local.probe:0.1.0", probe_digest)]
             })

    assert sentence ==
             "r:local.probe:0.1.0, embedded at #{probe_digest}, imports #{first_host}, and an " <>
               "embedded library imports nothing beyond WASI 0.2."

    assert {:error, :not_found} = Registry.get(other, "nesting", "0.1.0", "local", "r")
  end

  # ---------------------------------------------------------------------------
  # Search and list
  # ---------------------------------------------------------------------------

  test "search and list answer only what may be embedded when asked, derived on read",
       %{ctx: ctx} do
    :ok = libraries!(ctx)

    {:ok, _} =
      publish(ctx, "embedder", bytes("embedder"), embedder_wit(), %{"embeds" => two_pins()})

    {:ok, _} =
      publish(
        ctx,
        "caller",
        File.read!(Path.join(@probe, "probe.wasm")),
        probe_wit()
      )

    names = fn {:ok, %{entries: entries}} -> entries |> Enum.map(& &1.name) |> Enum.sort() end

    assert names.(
             Compendium.Providers.Entry.handle(ctx, %{"action" => "list", "embeddable" => true})
           ) ==
             ["indicators", "stats"]

    assert names.(
             Compendium.Providers.Entry.handle(ctx, %{
               "action" => "search",
               "query" => "",
               "embeddable" => true
             })
           ) == ["indicators", "stats"]

    assert names.(Compendium.Providers.Entry.handle(ctx, %{"action" => "list"})) ==
             ["caller", "embedder", "indicators", "stats"]
  end

  @tag :capture_log
  test "a library with no manifest is listed by its imports, and one whose imports do not read is not",
       %{ctx: ctx} do
    # Published without a manifest: its row holds none.
    {:ok, _} =
      Registry.publish_bytes(
        ctx,
        bytes("indicators"),
        %{name: "bare", version: "0.1.0", description: "bare"},
        unit_files: [{["wit", "indicators.wit"], wit("indicators")}]
      )

    assert {:ok, %{manifest: nil}} = Registry.get(ctx, "bare", "0.1.0", "local", "r")

    # A library whose stored imports are damaged: unknown, never none.
    {:ok, _} = publish(ctx, "stats", bytes("stats"), [{["wit", "stats.wit"], wit("stats")}])

    {1, _} =
      Ecto.Query.from(e in Arca.Schemas.Entry,
        where: e.athanor_id == ^ctx.athanor_id and e.name == "stats"
      )
      |> Arca.Repo.update_all(set: [imports: "not json"])

    names = fn {:ok, %{entries: entries}} -> entries |> Enum.map(& &1.name) |> Enum.sort() end

    assert names.(
             Compendium.Providers.Entry.handle(ctx, %{"action" => "list", "embeddable" => true})
           ) == ["bare"]

    assert names.(
             Compendium.Providers.Entry.handle(ctx, %{
               "action" => "search",
               "query" => "",
               "embeddable" => true
             })
           ) == ["bare"]

    assert names.(Compendium.Providers.Entry.handle(ctx, %{"action" => "list"})) ==
             ["bare", "stats"]
  end

  # The probe's WIT folder, CYFR's host package among its deps.
  defp probe_wit do
    dir = Path.join(@probe, "wit")

    for path <- Path.wildcard(Path.join(dir, "**/*.wit")),
        do: {["wit" | Path.split(Path.relative_to(path, dir))], File.read!(path)}
  end

  # `ref`'s owner grant through the consent walk, as a person makes it.
  defp grant!(ctx, ref) do
    person = %{Sanctum.TestContext.local(:prism) | athanor_id: ctx.athanor_id}
    decisions = %{ref: ref}
    {:ok, plan} = Sanctum.Consent.Plan.plan(person, %{ref: ref})
    {:ok, preview} = Sanctum.Consent.Commit.preview(person, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(person, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })

    :ok
  end

  defp probe_imports(probe) do
    {:ok, validation} = Prima.Wasm.validate(probe)
    {:ok, %{imports: Enum.reject(validation.imports, &String.starts_with?(&1, "wasi:"))}}
  end

  defp leb(n) when n < 0x80, do: <<n>>
  defp leb(n), do: <<Bitwise.bor(Bitwise.band(n, 0x7F), 0x80)>> <> leb(Bitwise.bsr(n, 7))

  # A run's result, as the execution tool answers it.
  defp output(%{output: output}) when is_binary(output), do: Jason.decode!(output)
  defp output(%{output: output}), do: output
  defp output(%{result: result}), do: output(%{output: result})
end
