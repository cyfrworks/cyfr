# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Fork do
  @moduledoc """
  Fork a published entry into the local namespace — how a remote entry
  becomes a user-owned local line of the same kind.

  Copies the source code, manifest, compiled artifact, and README from a
  published entry into `entries/local/{kind}/{name}/{version}/`, making
  it fully editable, and stamps `forked_from` into the manifest so
  the fork's upstream line stays queryable
  (`Compendium.Provenance.upstream_status/2`).

  The first guard REFUSES a `local` source (`Compendium.NamespacePolicy`
  — a local entry has nothing to cross; use scaffold for a fresh one).
  Requires source code (`src/` directory) to be present in the source
  entry's storage — an entry must be pulled locally first.
  """

  alias Prima.ComponentRef
  alias Sanctum.Context
  alias Compendium.ComponentPath

  @spec fork(Context.t(), ComponentRef.t(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def fork(%Context{} = ctx, %ComponentRef{} = source_ref, opts \\ []) do
    target_name = Keyword.get(opts, :name, source_ref.name)
    target_version = Keyword.get(opts, :version, source_ref.version)

    source_base =
      ComponentPath.version_dir(
        source_ref.kind,
        source_ref.namespace,
        source_ref.name,
        source_ref.version
      )

    target_base =
      ComponentPath.version_dir(
        source_ref.kind,
        ComponentPath.default_publisher(),
        target_name,
        target_version
      )

    source_ref_str = ComponentRef.to_string(source_ref)

    target_ref_str =
      ComponentRef.to_string(%ComponentRef{
        kind: source_ref.kind,
        namespace: ComponentPath.default_publisher(),
        name: target_name,
        version: target_version
      })

    with :ok <- refuse_local_source(source_ref),
         :ok <- validate_name(target_name),
         :ok <- validate_version(target_version),
         :ok <- check_source_exists(ctx, source_base, source_ref_str),
         :ok <- check_target_not_exists(ctx, target_base, target_ref_str),
         :ok <- check_source_available(ctx, source_base, source_ref_str) do
      case do_fork(ctx, source_base, target_base, target_name, target_version, source_ref_str) do
        {:ok, files} ->
          {:ok,
           %{
             status: "forked",
             reference: target_ref_str,
             forked_from: source_ref_str,
             files: files,
             next_steps: next_steps(source_ref.kind, target_base, target_ref_str, files)
           }}

        {:error, :not_owner} = refused ->
          refused

        {:error, reason} ->
          {:error, "Fork failed: #{failure_text(reason)}"}
      end
    end
  end

  # The guard lives here, not in the MCP caller, so a direct call cannot
  # fork what the tool refuses; the rule and its message are
  # `Compendium.NamespacePolicy`'s.
  defp refuse_local_source(%ComponentRef{namespace: namespace}),
    do: Compendium.NamespacePolicy.refuse_local_fork_source(namespace)

  # ============================================================================
  # Validation
  # ============================================================================

  defp validate_name(name) do
    case ComponentRef.validate_name(name) do
      :ok -> :ok
      {:error, reason} -> {:error, "Invalid fork target name: #{reason}"}
    end
  end

  defp validate_version(version) do
    case ComponentRef.validate_version(version) do
      :ok -> :ok
      {:error, reason} -> {:error, "Invalid fork target version: #{reason}"}
    end
  end

  defp check_source_exists(ctx, source_base, source_ref_str) do
    case Arca.get(Sanctum.Context.actor(ctx), source_base ++ [ComponentPath.manifest_name()]) do
      {:ok, _} ->
        :ok

      {:error, _} ->
        {:error,
         "Entry not found locally: #{source_ref_str}. Pull it first: cyfr pull #{source_ref_str}"}
    end
  end

  defp check_target_not_exists(ctx, target_base, target_ref_str) do
    case Arca.get(Sanctum.Context.actor(ctx), target_base ++ [ComponentPath.manifest_name()]) do
      {:ok, _} ->
        {:error, "Target already exists: #{target_ref_str}"}

      {:error, :not_found} ->
        :ok

      # A storage fault must not read as "the target is free" — the fork
      # would then commit over an entry this check could not see. The
      # check-then-act window that remains is closed by the commit: it
      # holds the unit's draft while it stages, and its pointer
      # compare-and-set refuses a revision another writer landed first.
      {:error, reason} ->
        {:error, "Could not check the fork target: #{failure_text(reason)}"}
    end
  end

  defp check_source_available(ctx, source_base, source_ref_str) do
    case Arca.list(Sanctum.Context.actor(ctx), source_base ++ ["src"]) do
      {:ok, entries} when entries != [] ->
        :ok

      _ ->
        {:error,
         "No source code available for #{source_ref_str}: it was published without a " <>
           "src/ folder, which is the source a fork copies and the only source a push " <>
           "publishes."}
    end
  end

  # ============================================================================
  # Copy Logic
  # ============================================================================

  # One unit commit: the source tree streams over (one file in memory at
  # a time, build droppings excluded — a pulled tree can carry them; the
  # seed never does), and the re-stamped manifest is the commit's
  # sentinel, landing LAST. Rollback on failure is the commit's own — a
  # fork that dies mid-copy leaves nothing behind. Fork moves pulled or
  # operator-shipped bytes into the athanor's own name, so it stays
  # cap-exempt (the `Sanctum.Tenancy.Caps` roster).
  defp do_fork(ctx, source_base, target_base, target_name, target_version, source_ref_str) do
    with {:ok, source_manifest} <-
           Arca.get(Sanctum.Context.actor(ctx), source_base ++ [ComponentPath.manifest_name()]),
         {:ok, sentinel} <-
           rewrite_manifest(source_manifest, target_name, target_version, source_ref_str),
         {:ok, written} <-
           Arca.Overlay.commit_unit(
             Sanctum.Context.actor(ctx),
             target_base,
             {:tree, source_base, exclude: &Arca.Storage.build_dropping?/1},
             cap: :exempt,
             sentinel: sentinel
           ) do
      {:ok, written |> Enum.map(&Path.join(target_base ++ &1)) |> Enum.sort()}
    end
  end

  # ============================================================================
  # Manifest Rewrite
  # ============================================================================

  # A fork must record its own name, version and forked_from metadata.
  # Reject a malformed manifest rather than copying the source identity.
  defp rewrite_manifest(manifest_json, name, version, forked_from) do
    case Jason.decode(manifest_json) do
      {:ok, manifest} when is_map(manifest) ->
        {:ok,
         manifest
         |> Map.put("publisher", ComponentPath.default_publisher())
         |> Map.put("name", name)
         |> Map.put("version", version)
         |> Map.put("forked_from", forked_from)
         |> Jason.encode!(pretty: true)}

      _ ->
        {:error,
         {:invalid_manifest,
          "the source's #{ComponentPath.manifest_name()} is not a JSON object — " <>
            "a fork cannot be renamed into one that will not parse"}}
    end
  end

  # ============================================================================
  # Next Steps
  # ============================================================================

  # A tincture's last step is the one Builds takes for its files: compile
  # one with a package manifest, register a vanilla one
  # (`Compendium.Builds.package_manifest/1`).
  defp next_steps("t", base, reference, files) do
    last =
      if Path.join(Compendium.Builds.package_manifest(base)) in files,
        do: Compendium.Scaffold.compile_step(reference),
        else: Compendium.Scaffold.register_step()

    [
      Compendium.Scaffold.where_to_edit(base),
      "Edit the files under src/ to customize the tincture",
      last
    ]
  end

  defp next_steps("r", base, reference, _files) do
    [
      Compendium.Scaffold.where_to_edit(base),
      "Edit src/src/lib.rs to change what the reagent does, and src/wit/ for what it exports",
      Compendium.Scaffold.compile_step(reference)
    ]
  end

  # A fork's own refusal in its words; any other as the table's sentence.
  defp failure_text({:invalid_manifest, sentence}) when is_binary(sentence), do: sentence
  defp failure_text(reason), do: Sanctum.Refusals.render(reason)
end
