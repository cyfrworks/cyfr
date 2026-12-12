# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Pull do
  @moduledoc """
  Pull published entries — and what they depend on — into an athanor.

  An entry's reference (`r:moonmoon69.weather`, with or without a version)
  becomes an OCI reference on the canonical registry (`oci_reference_for/2`,
  taking the newest release the registry holds eligible when no version is
  given) and is pulled
  through `Compendium.OCI.Client.pull/2`, which registers the entry in
  the caller's athanor. `ensure_published_deps/2` walks a set of refs and
  every static dependency of what it pulled, so a seeded athanor holds the
  whole closure its bundle needs. A `local` ref names the server's own
  shipped media: `pull_shipped/2` copies it from the seed tree instead.

  The pull credential is the caller's (`Compendium.OCI.Auth` selects it by
  `ctx.user_id`); a server-internal context pulls anonymously, which is
  enough for public entries.
  """

  require Logger

  alias Compendium.DependencyResolver
  alias Compendium.OCI.{Client, Reference}
  alias Sanctum.Context

  @type outcome :: %{pulled: [String.t()], failed: [{String.t(), term()}], present: [String.t()]}

  @type progress :: :pulling | :pulled | {:failed, term()}

  @doc """
  Make sure every ref in `refs`, and everything those pull depend on, is
  registered in the caller's athanor. Refs already present are left alone.

  `on_progress: fn ref, progress -> _ end` is told about every ref this
  walk pulls (`:pulling`, then `:pulled` or `{:failed, reason}`) — the
  register/pull tools relay it to the console and the CLI.

  `claim:` — `%{owner: owner, fence: fence, slot: slot}`, the
  provisioning claim a fill holds and the member slot it was taken
  under — makes every pull's unit commit the fill's
  (`Compendium.OCI.Client.pull/3`): published only while that claim and
  slot are still the fill's, and failed `:not_owner` otherwise. A
  person's pull names none and commits as the member stands.
  """
  @spec ensure_published_deps(Context.t(), [String.t()], keyword()) :: outcome()
  def ensure_published_deps(%Context{} = ctx, refs, opts \\ []) when is_list(refs) do
    on_progress = Keyword.get(opts, :on_progress, fn _ref, _progress -> :ok end)
    claim = Keyword.take(opts, [:claim])

    {outcome, _visited} =
      Enum.reduce(refs, {%{pulled: [], failed: [], present: []}, MapSet.new()}, fn ref, acc ->
        walk(ctx, ref, acc, {on_progress, claim})
      end)

    %{
      pulled: Enum.reverse(outcome.pulled),
      failed: Enum.reverse(outcome.failed),
      present: Enum.reverse(outcome.present)
    }
  end

  @doc """
  Copy a shipped entry into the caller's athanor and register it: a
  `local` ref names what the server ships, so the pull is from the seed
  tree, never a registry. A versionless ref takes the newest shipped
  version. Its baseline consent is `Compendium.Provisioning.install_shipped/2`'s
  to mint, as the first fill did for what shipped then.

  The copy lands beside what the athanor holds, never over it: a version
  the athanor already holds anything of — registered, an unbuilt draft,
  edited or not — is refused `{:error, :exists}` by the write itself
  (`Arca.Overlay.pull_shipped/3`'s `if_absent: true`), with nothing
  written. Reset is the one way back to the shipped bytes.

  `{:error, :not_shipped}` when the seed carries no such version;
  `{:error, :not_local}` for a ref outside the `local` namespace.

  `claim:` in `opts` — `%{owner: owner, fence: fence, slot: slot}` — is
  the provisioning claim a caller holding the athanor runs under, and the
  member slot it was taken under: the copy then publishes only while that
  claim and slot are still the caller's (`Arca.Overlay.pull_shipped/3`),
  and answers `{:error, :not_owner}` otherwise. Without it the copy is
  the member's as it stands.
  """
  @spec pull_shipped(Context.t(), String.t(), keyword()) ::
          {:ok, %{status: String.t(), entry_ref: String.t()}} | {:error, term()}
  def pull_shipped(%Context{} = ctx, reference, opts \\ [])
      when is_binary(reference) and is_list(opts) do
    with {:ok, %Prima.EntryRef{} = cref} <- Prima.EntryRef.parse(reference),
         :ok <- local_ref(cref),
         {:ok, version} <- shipped_version(ctx.instance, cref),
         unit =
           Compendium.EntryPath.version_dir(cref.kind, cref.namespace, cref.name, version),
         :ok <-
           Arca.Overlay.pull_shipped(
             Sanctum.Context.actor(ctx),
             unit,
             [if_absent: true] ++ Keyword.take(opts, [:claim])
           ),
         {:ok, _} <- Compendium.Registry.register_from_arca(ctx, unit) do
      pulled = %Prima.EntryRef{cref | version: version}
      {:ok, %{status: "pulled", entry_ref: Prima.EntryRef.to_string(pulled)}}
    end
  end

  defp local_ref(%Prima.EntryRef{namespace: namespace}) do
    if Compendium.EntryPath.local_publisher?(namespace), do: :ok, else: {:error, :not_local}
  end

  # The version the seed ships for the ref: the named one when it does,
  # else the newest.
  defp shipped_version(instance, %Prima.EntryRef{} = cref) do
    with {:ok, versions} <- Compendium.Provenance.shipped_versions(instance, cref.kind, cref.name) do
      cond do
        is_nil(cref.version) and versions != [] -> {:ok, hd(versions)}
        cref.version in versions -> {:ok, cref.version}
        true -> {:error, :not_shipped}
      end
    end
  end

  @doc """
  The static dependencies of a registered entry's manifest that are
  not present in the caller's athanor, as ref strings: `{:ok, refs}`. The
  required ones by default; `include: :all` adds the optional ones, and
  `include: :optional` names the optional ones alone. A stored manifest
  that does not decode, or a dependency block that does not parse, is
  damage and the error, never "nothing missing".
  """
  @spec missing_deps(Context.t(), map(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def missing_deps(%Context{} = ctx, entry, opts \\ []) when is_map(entry) do
    with {:ok, manifest} <- Prima.Manifest.decode_strict(Map.get(entry, :manifest)),
         {:ok, deps} <-
           DependencyResolver.extract_from_manifest(manifest, entry_id(entry)) do
      %{missing: missing, optional_missing: optional} =
        DependencyResolver.classify_availability(ctx, deps)

      wanted =
        case Keyword.get(opts, :include, :required) do
          :all -> missing ++ optional
          :required -> missing
          :optional -> optional
        end

      {:ok, Enum.map(wanted, & &1.dependency_ref)}
    end
  end

  @doc """
  The OCI reference (as a string) an entry's reference pulls from: the
  canonical registry, and when the reference names no version the newest
  release the registry holds eligible, asked under `ctx`'s credential so
  a private entry's own releases are counted.
  """
  @spec oci_reference_for(Context.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def oci_reference_for(%Context{} = ctx, reference) when is_binary(reference) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %Prima.EntryRef{namespace: ns} = cref} ->
        case Compendium.NamespacePolicy.refuse_remote_ingress(ns) do
          :ok -> to_oci_ref(ctx, cref)
          {:error, _message} = refused -> refused
        end

      {:error, reason} ->
        {:error, "Invalid reference: #{reason}"}
    end
  end

  # ---- internal --------------------------------------------------------------

  defp walk(ctx, ref, {outcome, visited}, {on_progress, claim} = walker) do
    cond do
      MapSet.member?(visited, ref) ->
        {outcome, visited}

      present?(ctx, ref) ->
        {%{outcome | present: [ref | outcome.present]}, MapSet.put(visited, ref)}

      true ->
        visited = MapSet.put(visited, ref)
        on_progress.(ref, :pulling)

        case pull(ctx, ref, claim) do
          {:ok, entry} ->
            on_progress.(ref, :pulled)
            outcome = %{outcome | pulled: [ref | outcome.pulled]}

            # A pulled release whose dependencies do not read leaves its
            # closure unknown, which is a failure, never an empty closure.
            case missing_deps(ctx, entry) do
              {:ok, deps} ->
                Enum.reduce(deps, {outcome, visited}, fn dep, acc ->
                  walk(ctx, dep, acc, walker)
                end)

              {:error, reason} ->
                Logger.warning("[Compendium.Pull] #{ref}: its dependencies do not read")
                on_progress.(ref, {:failed, {:dependencies, reason}})
                {%{outcome | failed: [{ref, {:dependencies, reason}} | outcome.failed]}, visited}
            end

          {:error, reason} ->
            Logger.warning("[Compendium.Pull] #{ref}: #{Prima.Refusal.log_text(reason)}")
            on_progress.(ref, {:failed, reason})
            {%{outcome | failed: [{ref, reason} | outcome.failed]}, visited}
        end
    end
  end

  defp present?(ctx, ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, cref} ->
        dep = %{
          dep_name: cref.name,
          dep_version: cref.version,
          dep_namespace: cref.namespace,
          dep_kind: cref.kind
        }

        DependencyResolver.classify_availability(ctx, [dep]).all_satisfied

      _ ->
        false
    end
  end

  defp pull(ctx, ref, claim) do
    with {:ok, oci_ref} <- oci_reference_for(ctx, ref),
         {:ok, %{entry_ref: pulled_ref}} <- Client.pull(ctx, oci_ref, claim),
         {:ok, entry, _} <- Compendium.Entry.resolve_entry(ctx, pulled_ref) do
      {:ok, entry}
    end
  end

  defp entry_id(%{id: id}) when is_binary(id), do: id
  defp entry_id(entry), do: to_string(entry[:name] || "entry")

  defp to_oci_ref(ctx, %Prima.EntryRef{version: nil} = cref) do
    with {:ok, version} <- latest_release(ctx, cref) do
      to_oci_ref(ctx, %{cref | version: version})
    end
  end

  defp to_oci_ref(_ctx, %Prima.EntryRef{} = cref) do
    registry = Compendium.RegistryHost.canonical_host()

    with {:ok, oci_ref} <- Reference.from_entry_ref(cref, registry) do
      {:ok, Reference.to_string(oci_ref)}
    end
  end

  # The registry's own answer for a ref with no version: the newest
  # release it holds eligible, never a yanked one, whose tag the OCI
  # store keeps for pinned pulls. No answer pulls nothing: a guess from
  # the tag list could take a yanked release.
  defp latest_release(ctx, %Prima.EntryRef{} = cref) do
    answer =
      Compendium.Registry.Client.get_latest_entry(ctx, cref.kind, cref.namespace, cref.name)

    case answer do
      {:ok, %{"version" => version} = entry} ->
        case Prima.EntryRef.validate_version(version) do
          :ok -> {:ok, version}
          {:error, _} -> unreadable(entry)
        end

      {:ok, entry} ->
        unreadable(entry)

      {:error, %Compendium.OCI.Errors{reason: :not_found}} ->
        {:error, {:not_found, "Release", Prima.EntryRef.to_string(cref)}}

      {:error, %Compendium.OCI.Errors{} = err} ->
        {:error, Compendium.Providers.Shared.refusal(err)}

      {:error, {:corrupt, :registry_credential}} = corrupt ->
        corrupt
    end
  end

  # An answer that names no version is a registry answer this CYFR cannot
  # read, refused as one (`Compendium.OCI.Errors.parse_error/2`), never a
  # tag to ask for.
  defp unreadable(entry) do
    {:error,
     Compendium.Providers.Shared.refusal(
       Compendium.OCI.Errors.parse_error("get_latest_entry", entry)
     )}
  end
end
