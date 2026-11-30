# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Component do
  @moduledoc """
  Public API for an entry: inspection, a reagent's bytes, and its setup
  plan — direct calls for internal callers (the runtime's admission among
  them) and the `entry` tool's inspect and setup_plan alike.
  """

  alias Sanctum.{Context, Refusals}
  alias Compendium.Registry

  require Logger

  @doc """
  Inspect an entry by reference.

  Resolves the reference, reads the entry's row, names its canonical
  reference, and adds its dependencies.

  Returns `{:ok, entry}`, the row string-keyed, where the map includes:
  - `"entry_ref"` — the canonical reference, its kind's letter first
  - `"kind"` — the kind's letter (`Prima.ComponentRef.kinds/0`), or
    `agent` for a grant source
  - `"resolved_from"` — the reference asked for, when it was resolved
    (e.g., versionless)
  - `"functions"` — a reagent's functions document (`Prima.JsonForm`),
    each function with its `"schema"`: the JSON Schemas of its arguments
    and result (`%{"args" => schema, "result" => schema | nil}`), or nil
    for a function whose types have no JSON form; nil for a tincture
  - dependency info when applicable

  A stored manifest that does not decode, the entry's own or an installed
  dependency's, refuses the inspection as `{:corrupt, {:manifest, ref}}`;
  a dependency the store cannot read refuses it with the store's own
  error.
  """
  @spec inspect_component(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def inspect_component(%Context{} = ctx, reference) when is_binary(reference) do
    case resolve_component(ctx, reference) do
      {:ok, component, ref} ->
        canonical = canonical_ref(ref)

        # ONE key type on the way out. The registry row arrives atom-keyed
        # while the enrichment below adds string keys, so the row is
        # string-keyed first: every reader of the answer reads one key
        # shape (`["signature_verified"]` among them).
        result =
          component
          |> Map.new(fn {k, v} -> {to_string(k), v} end)
          |> Map.put("entry_ref", canonical)
          |> Map.put("kind", ref.kind)
          |> Map.update("functions", nil, &with_schemas/1)

        result =
          if canonical != reference do
            Map.put(result, "resolved_from", reference)
          else
            result
          end

        if ref.kind == Prima.AgentRef.type(),
          do: {:ok, result},
          else: maybe_enrich_with_dependencies(ctx, component, result)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Get a reagent's raw WASM bytes by content digest.

  Returns raw binary bytes (no base64 encoding).
  """
  @spec get_blob(Context.t(), String.t()) ::
          {:ok, binary()} | {:error, :blob_not_found | term()}
  def get_blob(%Context{} = ctx, digest) when is_binary(digest) do
    # Typed reasons stay typed until a wire renders them — flattening to
    # prose here left internal callers nothing to branch on.
    Registry.get_blob(ctx, digest)
  end

  @doc """
  Generate a setup plan for an entry.

  Returns `entry_ref`, the entry's `kind` and `description`, its declared
  needs, its dependencies, the consent section (when a profile exists),
  and overall readiness.
  """
  @spec setup_plan(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def setup_plan(%Context{} = ctx, reference) when is_binary(reference) do
    case resolve_component(ctx, reference) do
      {:ok, component, ref} ->
        canonical_ref = canonical_ref(ref)

        with {:ok, manifest} <- decode_manifest(component.manifest, canonical_ref),
             do: setup_plan(ctx, component, ref, canonical_ref, manifest)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp setup_plan(ctx, component, ref, canonical_ref, manifest) do
    needs = declared_needs(manifest)
    deps = extract_dependency_refs(manifest)

    description = component.description || manifest["description"]

    # An entry answers "ready" from its consent, as a run would stand
    # on it (`Compendium.ConsentSetupPlan`).
    consent = Compendium.ConsentSetupPlan.section(ctx, canonical_ref, component)

    {:ok,
     %{
       entry_ref: canonical_ref,
       description: description,
       kind: ref.kind,
       needs: needs,
       dependencies: deps,
       consent: consent,
       ready: consent.ready
     }}
  end

  # ============================================================================
  # Entry Resolution — the one owner
  # ============================================================================

  @doc """
  Resolve an entry's reference string into its registry row and a ref map
  carrying the actually-resolved version — one registry lookup of the
  reference's kind, whether the ref is pinned (`Registry.get/5`) or
  versionless (`Registry.get_latest/4`, whose row already carries the
  manifest). An entry the registry does not hold is
  `{:error, {:not_found, {:component, reference}}}`; a registry whose
  index has not caught up with its files is the declared refusal
  `{:error, :projection_unavailable}` (`Compendium.ProjectionReconciler`),
  passed on as itself so every reader answers it as unavailable; a
  malformed reference or another storage fault is a human-readable
  `{:error, binary}`. Nothing raises.

  The one resolver: the MCP tool modules call it directly and
  `Compendium.Resolver` is its string-in adapter, so no caller and no
  surface can drift.
  """
  @spec resolve_component(Context.t(), term()) ::
          {:ok, map(), map()}
          | {:error,
             {:not_found, {:component, String.t()}} | :projection_unavailable | String.t()}
  def resolve_component(%Context{} = ctx, reference) do
    case parse_reference(reference) do
      {:ok, namespace, name, version, kind} ->
        # One lookup either way: `get_latest/4` reads full rows (manifest
        # included), so a versionless ref needs no re-fetch.
        result =
          if version == nil do
            Registry.get_latest(ctx, name, namespace, kind)
          else
            Registry.get(ctx, name, version, namespace, kind)
          end

        case result do
          {:ok, component} ->
            {:ok, component,
             %{namespace: namespace, name: name, version: component.version, kind: kind}}

          {:error, :not_found} ->
            {:error, {:not_found, {:component, reference}}}

          {:error, :projection_unavailable} = refused ->
            refused

          {:error, reason} ->
            {:error, "#{named(name, version)} could not be read: #{Refusals.render(reason)}"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # An entry as a person names it: its name and the version asked for.
  defp named(name, nil), do: "#{name} (latest)"
  defp named(name, version), do: "#{name} #{version}"

  # Parse an entry's reference (`kind:namespace.name[:version]`, the kind
  # its letter) into `{:ok, namespace, name, version, kind}` for registry
  # lookup. The one grammar for every resolver
  # (`Prima.ComponentRef.normalize_flexible/1`, fields validated); the
  # namespace doubles as the publisher filter, and version may be nil.
  @spec parse_reference(term()) ::
          {:ok, String.t(), String.t(), String.t() | nil, String.t() | nil}
          | {:error, String.t()}
  defp parse_reference(reference) when is_binary(reference) do
    case Prima.ComponentRef.normalize_flexible(reference) do
      {:ok, %Prima.ComponentRef{kind: kind, namespace: namespace, name: name, version: version}} ->
        {:ok, namespace, name, version, kind}

      {:error, reason} ->
        {:error, "Invalid reference format: #{reference}. #{reason}"}
    end
  end

  defp parse_reference(_), do: {:error, "Reference must be a string"}

  # An agent's one version is its file as it stands, which its row records
  # as "": its canonical ref is the versionless form.
  defp canonical_ref(ref) do
    Prima.ComponentRef.to_string(%Prima.ComponentRef{
      kind: ref.kind,
      namespace: ref.namespace,
      name: ref.name,
      version: if(ref.version == "", do: nil, else: ref.version)
    })
  end

  # Each function of a reagent's functions document with the JSON Schemas
  # of its arguments and result (`Prima.JsonForm.schema/1`), nil for one
  # whose types have no JSON form: a JSON caller cannot call it, a reagent
  # that embeds it can. A tincture's row has no functions.
  defp with_schemas(functions) when is_list(functions) do
    Enum.map(functions, fn function ->
      case Prima.JsonForm.schema(function) do
        {:ok, schema} -> Map.put(function, "schema", schema)
        {:error, :no_json_form} -> Map.put(function, "schema", nil)
      end
    end)
  end

  defp with_schemas(nil), do: nil

  # ============================================================================
  # Private — Dependency Enrichment
  # ============================================================================

  defp maybe_enrich_with_dependencies(ctx, component, result) do
    with {:ok, manifest} <- decode_manifest(component.manifest, result["entry_ref"]),
         do: enrich_with_dependencies(ctx, component.id, manifest, result)
  end

  defp enrich_with_dependencies(ctx, component_id, manifest, result) do
    static_deps = get_in(manifest, ["dependencies", "static"]) || []
    has_dynamic = Compendium.DependencyResolver.has_dynamic_deps?(manifest)

    if static_deps == [] and not has_dynamic do
      {:ok, result}
    else
      case Compendium.DependencyResolver.resolve_tree(ctx, component_id, manifest) do
        {:ok, tree} ->
          flat_deps = flatten_dep_tree(tree)
          availability = Compendium.DependencyResolver.classify_availability(ctx, flat_deps)

          {:ok,
           result
           |> Map.put("dependencies", tree)
           |> Map.put("has_dynamic", has_dynamic)
           |> Map.put("all_satisfied", availability.all_satisfied)
           |> Map.put("missing", Enum.map(availability.missing, & &1[:dependency_ref]))
           |> Map.put(
             "optional_missing",
             Enum.map(availability.optional_missing, & &1[:dependency_ref])
           )}

        {:error, reason} ->
          {:error, tree_refusal(reason)}
      end
    end
  end

  # What keeps the dependency tree from being read, as the inspection
  # refuses it: an installed dependency whose stored manifest does not
  # decode is that damaged manifest, named as its dependent declares it,
  # and one the store could not read is the store's own error. A
  # dependency block that does not parse answers its grammar's sentence.
  defp tree_refusal({:dependency_unreadable, ref, :malformed_manifest}),
    do: {:corrupt, {:manifest, ref}}

  defp tree_refusal({:dependency_unreadable, _ref, reason}), do: reason
  defp tree_refusal(reason), do: reason

  defp flatten_dep_tree(tree) when is_list(tree) do
    Enum.flat_map(tree, fn node ->
      children = Map.get(node, :children, [])
      base = Map.drop(node, [:children, :cycle])
      [base | flatten_dep_tree(children)]
    end)
  end

  # A stored manifest that does not decode is damage: the read refuses it
  # rather than read an entry that declares nothing. The line names the
  # entry, never the manifest's bytes.
  defp decode_manifest(value, ref) do
    case Prima.Manifest.decode_strict(value) do
      {:ok, manifest} ->
        {:ok, manifest}

      {:error, :malformed_manifest} ->
        Logger.warning("[Compendium.Component] manifest malformed: #{ref}")
        {:error, {:corrupt, {:manifest, ref}}}
    end
  end

  # ============================================================================
  # Private — Setup Plan Helpers
  # ============================================================================

  defp declared_needs(manifest) do
    Prima.Manifest.Needs.from_manifest(manifest) || []
  end

  # The decoded manifest's `dependencies.static` entries: a ref string, or
  # an object naming its ref (`Prima.Manifest`'s grammar).
  defp extract_dependency_refs(manifest) do
    manifest
    |> get_in(["dependencies", "static"])
    |> List.wrap()
    |> Enum.map(fn
      dep when is_binary(dep) ->
        %{ref: dep, optional: false, reason: nil}

      dep ->
        %{ref: dep["ref"], optional: dep["optional"] || false, reason: dep["reason"]}
    end)
  end
end
