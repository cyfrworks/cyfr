# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Guides do
  @moduledoc """
  The documentation guides CYFR serves by name, embedded at compile time
  from the repository root: `reagent-guide`, `tincture-guide` and
  `integration-guide`. The `aqua` tool hands them out
  (`Aqua.Providers.Aqua`); nothing reads the files at runtime.
  """

  # Find the repository root by mix.exs and reagent-guide.md for compile-time
  # document embedding. Fail compilation if the root cannot be found.
  # arca:bypass-ok=C — compile-time repo-root discovery.
  project_root_walk =
    Enum.reduce_while(1..10, Path.expand(__DIR__), fn _, dir ->
      if File.exists?(Path.join(dir, "mix.exs")) and
           File.exists?(Path.join(dir, "reagent-guide.md")) do
        {:halt, {:found, dir}}
      else
        {:cont, Path.expand(Path.join(dir, ".."))}
      end
    end)

  @project_root (case project_root_walk do
                   {:found, dir} ->
                     dir

                   _walked_off ->
                     raise "Compendium.Guides: no repo root with " <>
                             "reagent-guide.md found above #{Path.expand(__DIR__)} — " <>
                             "are the guide files present in the build context?"
                 end)

  # Documentation guides (arca:bypass-ok=C — compile-time embed; runtime never reads).
  @external_resource Path.join(@project_root, "reagent-guide.md")
  @external_resource Path.join(@project_root, "tincture-guide.md")
  @external_resource Path.join(@project_root, "integration-guide.md")
  # arca:bypass-ok=C — compile-time embed; runtime never reads these files.
  @reagent_guide File.read!(Path.join(@project_root, "reagent-guide.md"))
  @tincture_guide File.read!(Path.join(@project_root, "tincture-guide.md"))
  @integration_guide File.read!(Path.join(@project_root, "integration-guide.md"))

  @doc "The guide's markdown by its name, or nil for a name that is no guide."
  @spec guide(String.t()) :: String.t() | nil
  def guide("reagent-guide"), do: @reagent_guide
  def guide("tincture-guide"), do: @tincture_guide
  def guide("integration-guide"), do: @integration_guide
  def guide(_name), do: nil
end
