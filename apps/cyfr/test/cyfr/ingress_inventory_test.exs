# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.IngressInventoryTest do
  @moduledoc """
  Inventories execution entry points to verify their credential checks.

  A runtime registry of ingresses would be architecture invented for a
  test. Instead the code is scanned for callers of the run family and
  compared against a literal allowlist — so a NEW ingress fails here
  until someone classifies it, which is the fail-closed direction. The
  second arm (`Opus.CredentialedIngressGateTest`) proves each
  classified ingress roots its run on its reagent's manifest, holding a
  credential only through a need that manifest declares.
  """

  use ExUnit.Case, async: true

  # Every non-test module that may start an execution, and what it is.
  # Adding a row is a deliberate act: it means "this is an ingress, and
  # the credential gate covers it".
  @allowed %{
    # Where execution is defined: the run family, and the dispatch every
    # run goes through.
    "apps/cyfr/lib/opus.ex" => :internal,
    "apps/cyfr/lib/opus/dispatch.ex" => :internal,
    # Ingresses proper.
    "apps/cyfr/lib/opus/provider.ex" => :mcp,
    "apps/cyfr/lib/opus/schedules/scheduler.ex" => :cron,
    "apps/cyfr/lib/emissary/web/controllers/webhook_controller.ex" => :webhook,
    # A tincture's invocation, behind the declared `tincture` operations
    # every surface reaches through the gate (the HTTP controller, the
    # console shell and `/mcp` render its outcomes; none calls run_root).
    "apps/cyfr/lib/opus/tincture.ex" => :tincture,
    # A press of a feed's action (`feed.press`), behind the gate call that
    # asked for it, rooted at its reagent's own manifest.
    "apps/cyfr/lib/opus/feeds.ex" => :feed,
    # A reagent's children run under the authority CYFR holds for the parent's
    # attempt, never their own, admitted for the parent's runner.
    "apps/cyfr/lib/opus/host/children.ex" => :in_chain,
    # A turn's runs: a model's call, a step's reagent and a launch, each a
    # root on its reagent's own manifest that names the turn (`Opus.run_root/4`).
    "apps/cyfr/lib/aqua/harness/api.ex" => :turn,
    "apps/cyfr/lib/aqua/loop/binding.ex" => :turn,
    "apps/cyfr/lib/aqua/loop/turn.ex" => :turn,
    # The console's listing of a brain's models, a root on the brain's own
    # manifest run as Aqua (`Opus.run_root/4` with `:aqua`), so the standing
    # answer that covers a turn's model call covers it.
    "apps/cyfr/lib/aqua/models.ex" => :aqua
  }

  @patterns [
    "Opus.run_root(",
    "Opus.run_root_edge(",
    "Opus.run_child(",
    "&Opus.run_child/",
    "Opus.admit_child(",
    "&Opus.admit_child/",
    "Admission.step_invoke(",
    "Admission.admit(",
    "Dispatch.run(",
    "Dispatch.claim("
  ]

  defp root, do: Path.expand("../../../..", __DIR__)

  defp code(path) do
    path |> Prima.Test.SourceTree.read() |> Prima.Test.CodeLines.lines() |> Enum.join("\n")
  end

  test "every execution entry point is a classified ingress" do
    found =
      Prima.Test.SourceTree.files!(Path.join(root(), "apps/*/lib/**/*.ex"))
      |> Enum.filter(fn path ->
        code = code(path)
        Enum.any?(@patterns, &String.contains?(code, &1))
      end)
      |> Enum.map(&Path.relative_to(&1, root()))
      |> MapSet.new()

    known = MapSet.new(Map.keys(@allowed))

    unclassified = MapSet.difference(found, known)
    stale = MapSet.difference(known, found)

    assert MapSet.size(unclassified) == 0, """
    A new execution entry point appeared and is not classified as an ingress:

      #{unclassified |> MapSet.to_list() |> Enum.sort() |> Enum.join("\n  ")}

    Every ingress must run under the authority its manifest builds. Add it to
    @allowed here AND to the per-ingress credential gate in
    apps/cyfr/test/opus/credentialed_ingress_gate_test.exs.
    """

    assert MapSet.size(stale) == 0, """
    These files no longer start executions — drop them from @allowed:

      #{stale |> MapSet.to_list() |> Enum.sort() |> Enum.join("\n  ")}
    """
  end

  # The ingresses proper. Each starts its root through `Opus`,
  # which builds the authority a run is admitted under from its reagent's
  # manifest; admitting or dispatching directly would skip that.
  @ingress_files ~w(
    apps/cyfr/lib/opus/provider.ex
    apps/cyfr/lib/opus/schedules/scheduler.ex
    apps/cyfr/lib/emissary/web/controllers/webhook_controller.ex
    apps/cyfr/lib/opus/tincture.ex
    apps/cyfr/lib/opus/feeds.ex
  )

  # Where execution is defined, and where a reagent's children are
  # admitted under their parent's authority.
  @engine_internals ~w(
    apps/cyfr/lib/opus.ex
    apps/cyfr/lib/opus/dispatch.ex
    apps/cyfr/lib/opus/host/children.ex
  )

  test "every ingress starts its root through Opus" do
    direct =
      Enum.filter(@ingress_files, fn file ->
        root()
        |> Path.join(file)
        |> code()
        |> String.match?(~r/\b(Admission\.(admit|step_invoke)|Dispatch\.(run|claim))\(/)
      end)

    assert direct == [],
           """
           These ingresses admit or dispatch a run directly instead of
           starting it through Opus:

             #{Enum.join(direct, "\n  ")}

           A run started that way is admitted under an authority no manifest
           built.
           """
  end

  test "the ingress roster and the engine internals do not overlap" do
    assert MapSet.disjoint?(MapSet.new(@ingress_files), MapSet.new(@engine_internals))

    for file <- @ingress_files ++ @engine_internals do
      assert Map.has_key?(@allowed, file),
             "#{file} is named here but missing from @allowed — the two rosters must agree"
    end
  end
end
