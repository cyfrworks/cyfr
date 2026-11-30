# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.Client do
  @moduledoc """
  High-level OCI Distribution client for Compendium.

  Provides the pull and push operations that integrate with the local
  entry registry, in the entry's OCI layout (`Compendium.OCI.Manifest`).
  """

  require Logger

  alias Compendium.OCI.{Blob, Cache, Errors, Manifest, Reference, Transport}
  alias Compendium.Registry
  alias Sanctum.Context

  # ============================================================================
  # Pull
  # ============================================================================

  @doc """
  Pull an entry from an OCI registry.

  Flow:
  1. Parse OCI ref (its repository `<namespace>/<kind>/<name>`) → GET
     manifest → read its entry layers (`Compendium.OCI.Manifest.entry_layers/1`),
     whose content layer's kind must be the repository's letter
  2. Check cache (skip download if all blobs cached and digest matches)
  3. Download the config blob (cyfr-manifest.json), the content layer
     and, for a reagent, its WIT folder; a README and source tree when
     the manifest carries them. The functions layer is not read: the
     registration derives a reagent's functions from its component and
     WIT folder, as every registration does
  4. Register via Registry with source: "oci", which holds the config's
     blocks to the kind
  5. Return the entry's metadata

  ## Parameters

  - `ctx` - User context
  - `oci_ref` - OCI reference string (e.g., "registry.cyfr.run/alice/r/weather:1.2.0")

  ## Returns

  - `{:ok, result}` with the entry's metadata and digest
  - `{:error, reason}` on failure

  `claim:` in `opts` — a provisioning claim and the member slot it was
  taken under — is handed to the registry's unit commit
  (`Compendium.Registry.publish_bytes/4`, `publish_tincture_archive/4`),
  so a fill's pull publishes only while the fill still holds both.
  """
  @spec pull(Context.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def pull(%Context{} = ctx, oci_ref, opts \\ []) when is_binary(oci_ref) and is_list(opts) do
    with {:ok, ref} <- Reference.parse(oci_ref),
         :ok <- Compendium.RegistryHost.validate_host(ref.registry),
         # Resolve the component ref before any network I/O so a refused
         # namespace costs nothing and, more importantly, can never be
         # reached by a ref shape that skips an earlier check.
         {:ok, component_ref} <- Reference.to_component_ref(ref),
         :ok <- refuse_local_namespace(component_ref),
         {:ok, manifest_json, manifest_digest, manifest_opts} <- fetch_manifest(ctx, ref),
         {:ok, parsed} <- Manifest.parse(manifest_json),
         {:ok, layers} <- Manifest.entry_layers(parsed),
         :ok <- same_kind(component_ref, layers.kind),
         {:ok, config_bytes} <- fetch_blob(ctx, ref, parsed.config["digest"]),
         {:ok, content_bytes} <- fetch_blob(ctx, ref, layers.content["digest"]),
         {:ok, wit_bytes} <- fetch_wit(ctx, ref, layers.wit),
         {:ok, readme_bytes} <- maybe_fetch_layer(ctx, ref, layers.readme),
         {:ok, source_bytes} <- maybe_fetch_layer(ctx, ref, layers.source),
         {:ok, cyfr_manifest} <- parse_config(config_bytes),
         {:ok, component_ref} <- pinned_version(component_ref, ref, cyfr_manifest),
         # The digest fetch_manifest answered is the one the pull stores,
         # whether it came from the registry or the cache; the signature is
         # checked against exactly that manifest, never the tag, which may
         # have moved since.
         {:ok, sig_meta} <- verify_signature(ref, manifest_digest),
         # The WIT folder, README and src/ ride the same unit commit as the
         # artifact and the manifest sentinel: one unit, one outcome — a
         # local write failure fails the pull and rolls the unit back, and
         # the DB row is minted only after the unit is whole. An optional
         # layer the registry does not hold is skipped (maybe_fetch_layer
         # above); a reagent's WIT folder is not optional.
         {:ok, wit_files} <- wit_unit_files(wit_bytes),
         {:ok, source_files} <- source_unit_files(source_bytes),
         unit_files = wit_files ++ source_files ++ readme_unit_files(readme_bytes),
         {:ok, component} <-
           store_component(
             {ctx, Keyword.take(opts, [:claim])},
             component_ref,
             cyfr_manifest,
             content_bytes,
             parsed,
             config_bytes,
             sig_meta,
             unit_files
           ) do
      # Cache manifest for future use, under the same key fetch_manifest
      # reads (a digest-pinned pull must never overwrite a tag entry).
      tag = ref.tag || ref.digest || "latest"
      Cache.put_manifest(ref.registry, ref.repository, tag, manifest_json, manifest_digest)

      result = %{
        status: "pulled",
        entry_ref: Prima.ComponentRef.to_string(component_ref),
        digest: component.digest,
        manifest_digest: manifest_digest,
        size: component.size,
        kind: component.kind,
        source: Compendium.Source.oci()
      }

      result =
        if manifest_opts[:stale] do
          Map.put(
            result,
            :warning,
            "Registry was unreachable during digest check — cached manifest may be stale"
          )
        else
          result
        end

      {:ok, result}
    else
      {:error, %Errors{} = err} ->
        Logger.error(
          "[Compendium.OCI.Client] Pull failed for #{oci_ref}: #{Errors.to_log_string(err)}"
        )

        hint = Errors.actionable_hint(err)
        msg = Errors.to_string(err)
        {:error, if(hint != "", do: "#{msg}. #{hint}", else: msg)}

      {:error, reason} when is_binary(reason) ->
        Logger.error("[Compendium.OCI.Client] Pull failed for #{oci_ref}: #{reason}")
        {:error, reason}

      {:error, reason} ->
        Logger.error("[Compendium.OCI.Client] Pull failed for #{oci_ref}: #{inspect(reason)}")
        # A refusal of the table (a damaged stored credential) answers as
        # itself; anything else is this operation's failure, in words.
        if Prima.Refusal.reason?(reason),
          do: {:error, reason},
          else: {:error, "OCI operation failed: #{failure_text(reason)}"}
    end
  end

  # Pulled code holds zero authority, and `local` is the highest-trust
  # namespace: the tree the scanner indexes, where the seed bundle shows
  # through the overlay. So no remote pull may mint an entry there,
  # whatever the ref looks like on the way in — `local/r/foo:1.0` and
  # `registry.example/local/r/foo:1.0` both resolve to the `local`
  # namespace and both are refused here, at the one point every pull passes
  # through.
  defp refuse_local_namespace(%Prima.ComponentRef{namespace: namespace}),
    do: Compendium.NamespacePolicy.refuse_remote_ingress(namespace)

  # The manifest's content layer is the entry's kind, and the repository
  # it was pulled from names one too: a tincture's bundle under `/r/`, or
  # a reagent's component under `/t/`, is refused before a blob is read.
  defp same_kind(%Prima.ComponentRef{kind: kind}, kind), do: :ok

  defp same_kind(%Prima.ComponentRef{kind: kind}, content_kind) do
    {:error,
     "the manifest's content is a #{kind_word(content_kind)}'s, and its repository " <>
       "names a #{kind_word(kind)} (#{kind}/)"}
  end

  defp kind_word("r"), do: "reagent"
  defp kind_word("t"), do: "tincture"

  # ============================================================================
  # Push
  # ============================================================================

  @doc """
  Push an entry to an OCI registry, in the entry's layout
  (`Compendium.OCI.Manifest`).

  Flow:
  1. Read the local entry: its content (a reagent's component, a
     tincture's tree as tar+gzip), a reagent's functions document and WIT
     folder, and its cyfr-manifest.json
  2. Check blob existence (skip upload if present)
  3. Upload the content, a reagent's functions and WIT folder, the config
     and any README and source tree
  4. Build + PUT OCI manifest with tag
  5. Return OCI reference and digest

  ## Parameters

  - `ctx` - User context
  - `component_ref` - The entry's reference, pinned to a version
  - `registry` - Target registry hostname (e.g., "registry.cyfr.run")

  ## Returns

  - `{:ok, result}` with OCI reference and digest
  - `{:error, reason}` on failure
  """
  @spec push(Context.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def push(%Context{} = ctx, component_ref_str, registry)
      when is_binary(component_ref_str) and is_binary(registry) do
    # Resolve the actual publisher name for "local" namespace so that OCI
    # annotations, config blob, and the returned reference all use the real
    # registry namespace (e.g. "moonmoon69") instead of "local".
    with :ok <- Compendium.RegistryHost.validate_host(registry),
         {:ok, cref} <- Prima.ComponentRef.parse(component_ref_str),
         {:ok, publisher} <- resolve_push_publisher(cref, registry, ctx),
         :ok <- push_token(ctx, registry, publisher) do
      ctx
      |> upload(cref, publisher, component_ref_str, registry)
      |> refused_token(ctx, registry, publisher)
    end
    |> pushed(component_ref_str, registry)
  end

  # A push needs the push token its namespace publishes with: none stored
  # is refused before anything is sent.
  defp push_token(ctx, registry, publisher) do
    case Compendium.OCI.Auth.fetch_credential(registry, publisher, ctx) do
      {:ok, %{token: _token}} -> :ok
      :anonymous -> {:error, :registry_token_missing}
      {:error, :unavailable} -> {:error, {:unavailable, "Registry credentials"}}
      {:error, corrupt} -> {:error, corrupt}
    end
  end

  # A token the registry no longer accepts (a ban or a recovery retired
  # it) is removed and the push refused as missing its token. The token
  # removed is the one the refused request carried: each request reads the
  # stored token afresh, so the stored one is removed only while its key is
  # that request's (`Compendium.OCI.Auth.credential_key/1`), and only while
  # the row still holds it (`Sanctum.RegistryCredentials.delete_push_token/4`).
  # A token a sync stored after that request stays.
  defp refused_token({:error, %Errors{status: 401, credential: sent}}, ctx, registry, publisher) do
    with {:ok, %{token: stored}} <-
           Compendium.OCI.Auth.fetch_credential(registry, publisher, ctx),
         true <- Compendium.OCI.Auth.push_token_key(stored) == sent do
      _ = Sanctum.RegistryCredentials.delete_push_token(ctx, registry, publisher, stored)
    end

    {:error, :registry_token_missing}
  end

  defp refused_token(result, _ctx, _registry, _publisher), do: result

  defp upload(ctx, cref, publisher, component_ref_str, registry) do
    push_cref = %{cref | namespace: publisher}

    with {:ok, component} <- get_local_component(ctx, cref),
         {:ok, content_bytes} <- get_component_content(ctx, component),
         {:ok, described} <- described_layers(ctx, component),
         {:ok, config_json} <- get_full_config(ctx, publisher, cref),
         {:ok, oci_ref} <- Reference.from_component_ref(push_cref, registry),
         {:ok, _content_digest} <-
           Blob.upload(ctx, oci_ref, content_bytes, Manifest.content_media_type(cref.kind)),
         :ok <- upload_described(ctx, oci_ref, described),
         {:ok, _config_digest} <-
           Blob.upload(ctx, oci_ref, config_json, Manifest.config_media_type()),
         readme_result = get_readme_bytes(ctx, cref),
         :ok <- maybe_upload_blob(ctx, oci_ref, readme_result, Manifest.readme_media_type()),
         source_result = get_source_tarball(ctx, cref),
         :ok <- maybe_upload_blob(ctx, oci_ref, source_result, Manifest.source_media_type()),
         annotations =
           Manifest.build_annotations(%{
             name: cref.name,
             version: cref.version,
             description: component[:description],
             license: component[:license]
           }),
         layer_opts = described ++ build_layer_opts(readme_result, source_result),
         {:ok, manifest_json, _config_digest, _content_digest} <-
           Manifest.build(config_json, content_bytes, cref.kind, annotations, layer_opts),
         {:ok, manifest_digest} <- push_manifest(ctx, oci_ref, manifest_json) do
      {:ok,
       %{
         status: "pushed",
         oci_reference: Reference.to_string(oci_ref),
         entry_ref: component_ref_str,
         manifest_digest: manifest_digest,
         registry: registry
       }}
    end
  end

  # A reagent's functions document and WIT folder, the two layers that
  # describe it; a tincture has neither.
  defp described_layers(_ctx, %{kind: "t"}), do: {:ok, []}

  defp described_layers(ctx, %{kind: "r"} = component) do
    wit_dir =
      Compendium.ComponentPath.wit_dir(component.publisher, component.name, component.version)

    with {:ok, functions} <- Jason.encode(component.functions) do
      case collect_arca_files(ctx, wit_dir, wit_dir) do
        [] ->
          {:error, "#{component.name}@#{component.version} has no WIT folder to publish"}

        files ->
          case Compendium.Archive.create_tar_gz(tar_entries(files)) do
            {:ok, wit} -> {:ok, [functions_bytes: functions, wit_bytes: wit]}
            :none -> {:error, "Failed to create the WIT folder's archive"}
          end
      end
    end
  end

  defp upload_described(ctx, oci_ref, described) do
    [
      {described[:functions_bytes], Manifest.functions_media_type()},
      {described[:wit_bytes], Manifest.wit_media_type()}
    ]
    |> Enum.reduce_while(:ok, fn
      {nil, _media_type}, :ok ->
        {:cont, :ok}

      {bytes, media_type}, :ok ->
        case Blob.upload(ctx, oci_ref, bytes, media_type) do
          {:ok, _digest} -> {:cont, :ok}
          {:error, _} = err -> {:halt, err}
        end
    end)
  end

  defp tar_entries(files),
    do: Enum.map(files, fn {rel, content} -> {String.to_charlist(rel), content} end)

  defp pushed({:ok, _pushed} = ok, _component_ref_str, _registry), do: ok

  defp pushed({:error, %Errors{} = err}, component_ref_str, registry) do
    Logger.error(
      "[Compendium.OCI.Client] Push failed for #{component_ref_str} to #{registry}: #{Errors.to_log_string(err)}"
    )

    hint = Errors.actionable_hint(err)
    msg = Errors.to_string(err)
    {:error, if(hint != "", do: "#{msg}. #{hint}", else: msg)}
  end

  defp pushed({:error, reason}, component_ref_str, registry) when is_binary(reason) do
    Logger.error(
      "[Compendium.OCI.Client] Push failed for #{component_ref_str} to #{registry}: #{reason}"
    )

    {:error, reason}
  end

  defp pushed({:error, reason}, component_ref_str, registry) do
    Logger.error(
      "[Compendium.OCI.Client] Push failed for #{component_ref_str} to #{registry}: #{inspect(reason)}"
    )

    # A refusal of the table (a damaged stored credential, a missing push
    # token) answers as itself; anything else is this operation's failure,
    # in words.
    if Prima.Refusal.reason?(reason),
      do: {:error, reason},
      else: {:error, "OCI operation failed: #{failure_text(reason)}"}
  end

  # ============================================================================
  # Private: Manifest Operations
  # ============================================================================

  # A cached manifest is served only under the caller's entitlement
  # (`Compendium.OCI.Cache`). A tag's entry is re-checked by a HEAD under
  # the caller's credential, whose 200 is that entitlement; a pin's is
  # served on the memo, else on the same HEAD. A registry that refuses the
  # caller (401, 403, 404) is never answered from the cache; one that
  # cannot be reached is, for a tag only while the memo stands.
  defp fetch_manifest(ctx, ref) do
    tag = ref.tag || ref.digest || "latest"

    with {:ok, credential} <- Transport.credential_key(ctx, ref) do
      case Cache.get_manifest(ref.registry, ref.repository, tag) do
        {:ok, cached_manifest, cached_digest} ->
          if is_nil(ref.tag) and is_binary(ref.digest),
            do: cached_pin(ctx, ref, credential, cached_manifest),
            else: cached_tag(ctx, ref, tag, credential, cached_manifest, cached_digest)

        :miss ->
          fetch_manifest_remote(ctx, ref, tag, credential)
      end
    end
  end

  # The signature is verified against the recorded digest, so the body the
  # pull parses must hash to it: an entry whose body does not is discarded
  # and refetched, as a pin's is.
  defp cached_tag(ctx, ref, tag, credential, cached_manifest, cached_digest) do
    if Prima.Digest.sha256(cached_manifest) == cached_digest do
      revalidate_tag(ctx, ref, tag, credential, cached_manifest, cached_digest)
    else
      Logger.warning(
        "[Compendium.OCI.Client] Cached manifest for #{ref.registry}/#{ref.repository}" <>
          ":#{tag} does not hash to its recorded digest — discarding and refetching"
      )

      fetch_manifest_remote(ctx, ref, tag, credential)
    end
  end

  defp revalidate_tag(ctx, ref, tag, credential, cached_manifest, cached_digest) do
    case head_manifest(ctx, ref, tag) do
      {:ok, remote_digest} when remote_digest == cached_digest ->
        Cache.entitle(credential, ref.registry, ref.repository)
        {:ok, cached_manifest, cached_digest, []}

      {:ok, _remote_digest} ->
        # Digest changed, re-fetch
        fetch_manifest_remote(ctx, ref, tag, credential)

      {:error, reason} = refused ->
        if unreachable?(reason) and Cache.entitled?(credential, ref.registry, ref.repository) do
          Logger.warning(
            "[Compendium.OCI.Client] Stale cache: registry unreachable for digest check, " <>
              "serving potentially stale manifest for #{ref.registry}/#{ref.repository}:#{tag}"
          )

          {:ok, cached_manifest, cached_digest, [stale: true]}
        else
          refused(refused, credential, ref)
        end
    end
  end

  # A digest-pinned ref must serve exactly the pinned bytes even from
  # cache — recompute from the cached body rather than trust the recorded
  # digest. A mismatch means the entry is corrupt or was written outside
  # the verified path; refetch and let the remote verification decide (a
  # genuine pull then overwrites the entry).
  defp cached_pin(ctx, ref, credential, cached_manifest) do
    if Prima.Digest.sha256(cached_manifest) == ref.digest do
      with :ok <- entitled(ctx, ref, credential), do: {:ok, cached_manifest, ref.digest, []}
    else
      Logger.warning(
        "[Compendium.OCI.Client] Cached manifest for #{ref.registry}/#{ref.repository}" <>
          "@#{ref.digest} does not hash to its pin — discarding and refetching"
      )

      fetch_manifest_remote(ctx, ref, ref.digest, credential)
    end
  end

  # The caller's entitlement to `ref`'s repository: the memo, or a HEAD of
  # the ref's manifest under the caller's credential.
  defp entitled(ctx, ref, credential) do
    if Cache.entitled?(credential, ref.registry, ref.repository) do
      :ok
    else
      case head_manifest(ctx, ref, ref.tag || ref.digest || "latest") do
        {:ok, _digest} ->
          Cache.entitle(credential, ref.registry, ref.repository)

        {:error, _} = refused ->
          refused(refused, credential, ref)
      end
    end
  end

  # A registry that refused the credential takes its memo with it.
  defp refused({:error, %Errors{reason: reason}} = refused, credential, ref)
       when reason in [:unauthorized, :not_found] do
    Cache.forget_entitlement(credential, ref.registry, ref.repository)
    refused
  end

  defp refused(refused, _credential, _ref), do: refused

  # The registry could not be reached or answered with its own failure:
  # not the credential store (which never reached it) and not a refusal.
  defp unreachable?(%Errors{detail: %{credential_store: _}}), do: false
  defp unreachable?(%Errors{reason: :registry_unavailable}), do: true
  defp unreachable?(_), do: false

  # A 200 under the caller's credential is its entitlement as well.
  defp fetch_manifest_remote(ctx, ref, tag, credential) do
    path = "/v2/#{ref.repository}/manifests/#{tag}"

    accept_headers = [
      {"accept", Manifest.manifest_media_type()},
      {"accept", "application/vnd.docker.distribution.manifest.v2+json"}
    ]

    case Transport.request(ctx, :get, path, ref, accept_headers) do
      {:ok, 200, headers, body} ->
        # The manifest digest is the hash of the bytes received — the
        # docker-content-digest header is advisory only; a registry cannot
        # vouch for its own honesty. For a digest-pinned ref the computed
        # hash must equal the pin, or the pull is refused.
        computed = Prima.Digest.sha256(body)
        claimed = get_header(headers, "docker-content-digest")

        if claimed && claimed != computed do
          Logger.warning(
            "[Compendium.OCI.Client] #{ref.registry} sent docker-content-digest #{claimed} " <>
              "but the body hashes to #{computed} — using the computed digest"
          )
        end

        Cache.entitle(credential, ref.registry, ref.repository)

        if ref.digest && computed != ref.digest do
          {:error, Errors.digest_mismatch(ref.digest, computed)}
        else
          {:ok, body, computed, []}
        end

      {:ok, status, _headers, body} ->
        refused({:error, Errors.from_response(status, body, ref.registry)}, credential, ref)

      {:error, _} = error ->
        error
    end
  end

  defp head_manifest(ctx, ref, tag) do
    path = "/v2/#{ref.repository}/manifests/#{tag}"

    accept_headers = [
      {"accept", Manifest.manifest_media_type()},
      {"accept", "application/vnd.docker.distribution.manifest.v2+json"}
    ]

    case Transport.request(ctx, :head, path, ref, accept_headers) do
      {:ok, 200, headers, _body} ->
        digest = get_header(headers, "docker-content-digest")
        {:ok, digest}

      {:ok, status, _headers, body} ->
        {:error, Errors.from_response(status, body, ref.registry)}

      {:error, _} = error ->
        error
    end
  end

  defp push_manifest(ctx, ref, manifest_json) do
    tag = ref.tag || "latest"
    path = "/v2/#{ref.repository}/manifests/#{tag}"

    headers = [
      {"content-type", Manifest.manifest_media_type()}
    ]

    case Transport.request(ctx, :put, path, ref, headers, manifest_json) do
      {:ok, status, resp_headers, _body} when status in [201, 202] ->
        digest =
          get_header(resp_headers, "docker-content-digest") || Prima.Digest.sha256(manifest_json)

        {:ok, digest}

      {:ok, status, _headers, body} ->
        {:error, Errors.from_response(status, body, ref.registry)}

      {:error, _} = error ->
        error
    end
  end

  # ============================================================================
  # Private: Blob Operations
  # ============================================================================

  # A cached blob is shared by digest; serving it to this caller needs
  # the caller's entitlement to `ref`'s repository, which a pull has
  # proven on the manifest path before it asks for a blob. A download is
  # its own proof.
  @spec fetch_blob(Context.t() | nil, Reference.t(), String.t()) ::
          {:ok, binary()} | {:error, term()}
  defp fetch_blob(ctx, %Reference{} = ref, digest) do
    with {:ok, credential} <- Transport.credential_key(ctx, ref) do
      case Cache.get_blob(digest) do
        {:ok, bytes} ->
          with :ok <- entitled(ctx, ref, credential), do: {:ok, bytes}

        :miss ->
          download_blob(ctx, ref, digest, credential)
      end
    end
  end

  defp download_blob(ctx, ref, digest, credential) do
    case Blob.download(ctx, ref, digest) do
      {:ok, bytes} ->
        Cache.entitle(credential, ref.registry, ref.repository)

        case Cache.put_blob(digest, bytes) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "[Compendium.OCI.Client] Failed to cache blob #{digest}: #{inspect(reason)}"
            )
        end

        {:ok, bytes}

      # A blob's 404 says nothing of the repository; a refused credential does.
      {:error, %Errors{reason: :unauthorized}} = refused ->
        refused(refused, credential, ref)

      {:error, _} = error ->
        error
    end
  end

  # ============================================================================
  # Private: Component Storage
  # ============================================================================

  # Verify OCI image signature via cosign. By default a verification failure
  # is not fatal: the component is stored as unverified, and what it may then
  # do is decided at execution time by the same knob —
  # `Opus.Admission` reads the recorded attestation on
  # every path and refuses an unsigned row when signed pulls are required, so
  # a component pulled before the knob was turned on does not keep running.
  # With the knob off, running unsigned is the operator's accepted posture and
  # each such execution emits `[:cyfr, :opus, :execution, :unsigned]`.
  defp verify_signature(%Reference{} = ref, manifest_digest) do
    oci_ref = "#{ref.registry}/#{ref.repository}@#{manifest_digest}"

    case Compendium.Cosign.verify(oci_ref, manifest_digest) do
      {:ok, %{identity: identity, issuer: issuer}} ->
        {:ok, %{verified: true, identity: identity, issuer: issuer}}

      {:error, refusal} ->
        reason = Compendium.Cosign.describe(refusal)

        if Cyfr.RuntimeConfig.require_signed_pulls?() do
          {:error,
           "Signature verification failed for #{oci_ref}: #{reason} — " <>
             "this server requires signed pulls (CYFR_REQUIRE_SIGNED_PULLS)"}
        else
          Logger.warning(
            "[Compendium.OCI.Client] Signature verification failed for #{oci_ref}: #{reason}. " <>
              "Component will be stored as unverified."
          )

          {:ok, %{verified: false, identity: nil, issuer: nil}}
        end
    end
  end

  defp store_component(
         {ctx, claim},
         component_ref,
         cyfr_manifest,
         content_bytes,
         parsed,
         config_bytes,
         sig_meta,
         unit_files
       ) do
    metadata = %{
      name: component_ref.name,
      version: component_ref.version,
      publisher: component_ref.namespace,
      description: cyfr_manifest["description"] || "",
      tags: cyfr_manifest["tags"] || [],
      category: cyfr_manifest["category"],
      license: cyfr_manifest["license"],
      manifest: config_bytes,
      signature_verified: sig_meta[:verified] || false,
      signer_identity: sig_meta[:identity],
      signer_issuer: sig_meta[:issuer]
    }

    # origin: :remote marks these publishes as carrying registry-sourced
    # content, so Registry refuses the local namespace even if a future ref
    # shape slips past refuse_local_namespace/1. The registry records how
    # the bytes arrived: pulled — "oci", whatever the kind.
    case component_ref.kind do
      "t" ->
        Registry.publish_tincture_archive(
          ctx,
          content_bytes,
          metadata,
          [allow_overwrite: true, origin: :remote, unit_files: unit_files] ++ claim
        )

      "r" ->
        Registry.publish_bytes(
          ctx,
          content_bytes,
          metadata,
          [
            allow_overwrite: true,
            origin: :remote,
            unit_files: unit_files
          ] ++ claim
        )
    end
  end

  defp get_local_component(ctx, cref) do
    case Registry.get(ctx, cref.name, cref.version, cref.namespace, cref.kind) do
      {:ok, component} ->
        {:ok, component}

      {:error, :not_found} ->
        {:error, "Entry not found locally: #{Prima.ComponentRef.to_string(cref)}"}

      {:error, reason} ->
        {:error, "Entry lookup failed: #{failure_text(reason)}"}
    end
  end

  defp get_wasm_bytes(ctx, component) do
    digest = component.digest

    case Registry.get_blob(ctx, digest) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _} -> {:error, "Failed to read the reagent's component for digest: #{digest}"}
    end
  end

  defp get_tincture_archive(ctx, component) do
    publisher = Compendium.ComponentPath.normalize_publisher(component[:publisher])

    version_dir =
      Compendium.ComponentPath.version_dir("t", publisher, component[:name], component[:version])

    entries = collect_arca_files(ctx, version_dir, version_dir)

    case entries do
      [] ->
        {:error, "Tincture directory is empty or not found"}

      _ ->
        case Compendium.Archive.create_tar_gz(tar_entries(entries)) do
          {:ok, archive} -> {:ok, archive}
          :none -> {:error, "Failed to create tincture archive"}
        end
    end
  end

  defp get_component_content(ctx, component) do
    case component.kind do
      "t" -> get_tincture_archive(ctx, component)
      "r" -> get_wasm_bytes(ctx, component)
    end
  end

  # Read the full cyfr-manifest.json from the entry's filesystem
  # directory. Every creation path writes it (scaffold, register, pull,
  # tincture publish, fork), so a missing or unreadable manifest fails the
  # push — synthesizing a config from the DB row would publish a second
  # identity for the same artifact, and a transient storage error would do
  # so silently. Its name, version and publisher are written as the
  # repository and tag the push names.
  defp get_full_config(ctx, publisher, cref) do
    manifest_path =
      Compendium.ComponentPath.manifest_path(cref.kind, cref.namespace, cref.name, cref.version)

    with {:ok, content} <- Arca.get(Sanctum.Context.actor(ctx), manifest_path),
         {:ok, manifest} <- Jason.decode(content),
         updated =
           manifest
           |> Map.put("publisher", publisher)
           |> Map.put("name", cref.name)
           |> Map.put("version", cref.version),
         {:ok, json} <- Jason.encode(updated) do
      {:ok, json}
    else
      {:error, reason} ->
        {:error,
         "cannot read #{Compendium.ComponentPath.manifest_name()} for #{cref.name}@#{cref.version}: #{failure_text(reason)}"}
    end
  end

  # Read README.md from the entry's filesystem directory.
  defp get_readme_bytes(ctx, cref) do
    readme_path =
      Compendium.ComponentPath.file_path(
        cref.kind,
        cref.namespace,
        cref.name,
        cref.version,
        "README.md"
      )

    case Arca.get(Sanctum.Context.actor(ctx), readme_path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _} -> :none
    end
  end

  # Create a gzipped tarball of the src/ directory from the entry's filesystem.
  defp get_source_tarball(ctx, cref) do
    src_dir =
      Compendium.ComponentPath.version_dir(cref.kind, cref.namespace, cref.name, cref.version) ++
        ["src"]

    case collect_arca_files(ctx, src_dir, src_dir) do
      [] -> :none
      entries -> Compendium.Archive.create_tar_gz(tar_entries(entries))
    end
  end

  # Recursively collect all files from an Arca directory as {relative_path, content} tuples.
  defp collect_arca_files(ctx, base_path, current_path) do
    case Arca.list(Sanctum.Context.actor(ctx), current_path) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          entry_path = current_path ++ [entry]
          rel_segments = entry_path -- base_path

          case Arca.get(Sanctum.Context.actor(ctx), entry_path) do
            {:ok, content} ->
              [{Path.join(rel_segments), content}]

            {:error, _} ->
              # Likely a directory — recurse into it
              collect_arca_files(ctx, base_path, entry_path)
          end
        end)

      {:error, _} ->
        []
    end
  end

  # Upload a blob only if the data is present (not :none).
  defp maybe_upload_blob(_ctx, _oci_ref, :none, _media_type), do: :ok

  defp maybe_upload_blob(ctx, oci_ref, {:ok, bytes}, media_type) do
    case Blob.upload(ctx, oci_ref, bytes, media_type) do
      {:ok, _digest} -> :ok
      {:error, _} = err -> err
    end
  end

  # Build layer opts for Manifest.build/5 from README and source results.
  defp build_layer_opts(readme_result, source_result) do
    opts = []

    opts =
      case readme_result do
        {:ok, bytes} -> Keyword.put(opts, :readme_bytes, bytes)
        :none -> opts
      end

    case source_result do
      {:ok, bytes} -> Keyword.put(opts, :source_bytes, bytes)
      :none -> opts
    end
  end

  # A digest-pinned ref names no version: the component is stored under the
  # version its own config declares, which the digest covers.
  defp pinned_version(component_ref, %Reference{tag: nil, digest: digest}, cyfr_manifest)
       when is_binary(digest) do
    case cyfr_manifest["version"] do
      version when is_binary(version) -> {:ok, %{component_ref | version: version}}
      _ -> {:error, "Config blob of #{digest} declares no version"}
    end
  end

  defp pinned_version(component_ref, _ref, _cyfr_manifest), do: {:ok, component_ref}

  defp parse_config(config_bytes) do
    case Jason.decode(config_bytes) do
      {:ok, config} when is_map(config) -> {:ok, config}
      {:ok, _} -> {:error, "Config blob is not a JSON object"}
      {:error, reason} -> {:error, "Failed to parse config blob: #{Exception.message(reason)}"}
    end
  end

  # ============================================================================
  # Private: Optional Layer Fetch + Store
  # ============================================================================

  # Fetch an optional layer (a README, a source tree) when the manifest
  # carries one (`Compendium.OCI.Manifest.entry_layers/1`'s descriptor).
  #
  # Only an absent layer is `{:ok, nil}`: none in the manifest, or the
  # registry's 404 for its blob once the caller's entitlement stands. A
  # credential, entitlement or transport failure fails the pull.
  defp maybe_fetch_layer(_ctx, _ref, nil), do: {:ok, nil}

  defp maybe_fetch_layer(ctx, ref, layer) do
    with {:ok, credential} <- Transport.credential_key(ctx, ref),
         :ok <- entitled(ctx, ref, credential) do
      case fetch_blob(ctx, ref, layer["digest"]) do
        {:error, %Errors{reason: :not_found, status: 404}} ->
          Logger.warning("[Compendium.OCI.Client] Optional layer #{layer["digest"]} is absent")
          {:ok, nil}

        fetched ->
          fetched
      end
    end
  end

  # A reagent's WIT folder is not optional: its blob is fetched as the
  # content's is, and a tincture has none.
  defp fetch_wit(_ctx, _ref, nil), do: {:ok, nil}
  defp fetch_wit(ctx, ref, layer), do: fetch_blob(ctx, ref, layer["digest"])

  # A reagent's WIT folder layer, as unit files under `wit/`: its `.wit`
  # files at safe relative paths, inflated under the same ceiling as the
  # source layer. Unlike the source layer, a WIT layer that does not
  # inflate or unpack fails the pull, since it describes the reagent.
  defp wit_unit_files(nil), do: {:ok, []}

  defp wit_unit_files(wit_bytes) do
    ceiling = Registry.tincture_max_decompressed_bytes()

    with {:ok, tar_binary} <- inflate_layer(wit_bytes, ceiling, "WIT"),
         {:ok, entries} <- unpack_layer(tar_binary, "WIT") do
      wit = Compendium.ComponentPath.wit_name()

      Enum.reduce_while(entries, {:ok, []}, fn {segments, content}, {:ok, acc} ->
        cond do
          not String.ends_with?(List.last(segments), ".wit") ->
            {:cont, {:ok, acc}}

          Prima.PathSafety.validate_segments(segments) != :ok ->
            {:halt, {:error, "The WIT layer names an unsafe path: #{Enum.join(segments, "/")}"}}

          true ->
            {:cont, {:ok, [{[wit | segments], content} | acc]}}
        end
      end)
      |> case do
        {:ok, files} -> {:ok, Enum.reverse(files)}
        {:error, _} = refused -> refused
      end
    end
  end

  defp inflate_layer(bytes, ceiling, what) do
    case Compendium.Archive.gunzip_bounded(bytes, ceiling) do
      {:ok, tar_binary} ->
        {:ok, tar_binary}

      {:error, :too_large} ->
        {:error,
         {:invalid_argument,
          "#{what} layer decompresses beyond the allowed limit (#{ceiling} bytes)"}}

      {:error, _reason} ->
        {:error, "The #{what} layer is not a gzip archive"}
    end
  end

  defp unpack_layer(tar_binary, what) do
    # arca:bypass-ok=D — `[:memory]` extraction does no filesystem I/O at
    # all; tagged because the gate matches the call, not the option.
    case :erl_tar.extract({:binary, tar_binary}, [:memory]) do
      {:ok, entries} ->
        {:ok, for({name, content} <- entries, do: {String.split(to_string(name), "/"), content})}

      {:error, _reason} ->
        {:error, "The #{what} layer is not a tar archive"}
    end
  rescue
    _ -> {:error, "The #{what} layer is not a tar archive"}
  end

  # The optional src/ layer, as relative unit files for the commit. Its
  # inflate streams under the version's ceiling
  # (`Compendium.Registry.tincture_max_decompressed_bytes/0`, the bound the
  # archive ingress inflates under): a layer that expands past it refuses
  # the pull at the first inflated chunk that crosses the ceiling, so a
  # small blob is never inflated more than one chunk past it. An
  # unparsable tarball degrades to no src/ (a fetch-side concern, logged) —
  # but once extraction succeeds, the files ride the unit commit and a
  # write failure fails the whole pull.
  defp source_unit_files(nil), do: {:ok, []}

  defp source_unit_files(source_bytes) do
    ceiling = Registry.tincture_max_decompressed_bytes()

    case Compendium.Archive.gunzip_bounded(source_bytes, ceiling) do
      {:ok, tar_binary} ->
        {:ok, source_tar_files(tar_binary)}

      # A refusal of the shared table, which the pull answers as itself.
      {:error, :too_large} ->
        {:error,
         {:invalid_argument,
          "Source layer decompresses beyond the allowed limit (#{ceiling} bytes)"}}

      {:error, reason} ->
        Logger.warning("[Compendium.OCI.Client] Failed to decompress source tarball: #{reason}")
        {:ok, []}
    end
  end

  defp source_tar_files(tar_binary) do
    # arca:bypass-ok=D — `[:memory]` extraction does no filesystem I/O at
    # all; tagged because the gate matches the call, not the option.
    case :erl_tar.extract({:binary, tar_binary}, [:memory]) do
      {:ok, entries} ->
        for {filename, content} <- entries do
          # filename is a charlist from :erl_tar
          {["src" | String.split(to_string(filename), "/")], content}
        end

      {:error, reason} ->
        Logger.warning(
          "[Compendium.OCI.Client] Failed to extract source tarball: #{Prima.LogFilter.inspect_reason(reason)}"
        )

        []
    end
  rescue
    e ->
      Logger.warning(
        "[Compendium.OCI.Client] Failed to extract source tarball: #{Prima.LogFilter.inspect_reason(e)}"
      )

      []
  end

  defp readme_unit_files(nil), do: []
  defp readme_unit_files(readme_bytes), do: [{["README.md"], readme_bytes}]

  # Push tokens are opaque (no embedded publisher name), so the destination
  # namespace is resolved before pushing. An entry developed under the
  # reserved `local` namespace is published under the caller's claimed personal
  # namespace (`r:local.foo:0.1.0` -> `r:alice.foo:0.1.0`). An explicit,
  # non-local namespace in the ref (a publisher membership) is used as-is.
  defp resolve_push_publisher(cref, registry, %Context{} = ctx) do
    # local (and its blank-namespace normalization — ComponentPath's one
    # rule) remaps to the caller's claimed personal namespace; anything
    # else pushes under its own name.
    if Compendium.ComponentPath.local_publisher?(cref.namespace) do
      case Sanctum.Namespace.lookup_status(ctx.user_id) do
        {:ok, slug} ->
          {:ok, slug}

        :not_claimed ->
          {:error,
           "You have no name recorded here yet. Record the name your account holds under " <>
             "Your name in Settings before publishing to #{registry}."}

        {:error, _reason} ->
          {:error,
           "Could not resolve your personal namespace for #{registry} " <>
             "(your account could not be read just now). Please retry."}
      end
    else
      {:ok, cref.namespace}
    end
  end

  defp get_header(headers, name) do
    Enum.find_value(headers, fn
      {k, v} when is_binary(k) ->
        if String.downcase(k) == name, do: v

      _ ->
        nil
    end)
  end

  # A failure as the sentence a caller reads: a registry error in its own
  # words, a decode error as its message, a refusal of the table as its
  # sentence — never an `inspect/1` of the term.
  defp failure_text(%Errors{} = err), do: Errors.to_string(err)
  defp failure_text(reason) when is_binary(reason), do: reason
  defp failure_text(%{__exception__: true} = exception), do: Exception.message(exception)
  defp failure_text(reason), do: Sanctum.Refusals.render(reason)
end
