# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.Manifest do
  @moduledoc """
  The OCI image manifest of an entry: how CYFR lays one out to push it,
  and how it reads one it pulls.

  - `artifactType` is `application/vnd.cyfr.entry.v1`.
  - The config blob is the entry's `cyfr-manifest.json`
    (`application/vnd.cyfr.manifest.v1+json`). It names no kind: its
    blocks declare one (`Prima.Manifest.kind/1`).
  - The layers, in order:
    1. exactly one content layer, whose media type is the entry's kind:
       a reagent's component (`application/vnd.cyfr.reagent.v1+wasm`)
       or a tincture's tree as tar+gzip
       (`application/vnd.cyfr.tincture.v1.tar+gzip`);
    2. a reagent's alone, exactly one each: its functions document
       (`application/vnd.cyfr.functions.v1+json`, `Prima.JsonForm`) and
       its WIT folder as tar+gzip (`application/vnd.cyfr.wit.v1.tar+gzip`);
    3. at most one README (`application/vnd.cyfr.readme.v1+markdown`) and
       one source tree (`application/vnd.cyfr.source.v1.tar+gzip`).
  - Annotations are OCI's own (title, version, description, licenses),
    written from the config for OCI tools to show and read by nothing.

  A reader tells a reagent from a tincture by its content layer's media
  type, which the repository's letter (`Compendium.OCI.Reference`) and
  the config's blocks must agree with; `entry_layers/2` refuses a
  manifest of any other shape, or of the other kind than its repository's
  letter. `tests/fixtures/registry_wire.json`'s `oci` section is this
  layout's vector, shared with cyfr.run's gateway and indexer.
  """

  @manifest_media_type "application/vnd.oci.image.manifest.v1+json"
  @config_media_type "application/vnd.cyfr.manifest.v1+json"
  @artifact_type "application/vnd.cyfr.entry.v1"

  @functions_media_type "application/vnd.cyfr.functions.v1+json"
  @wit_media_type "application/vnd.cyfr.wit.v1.tar+gzip"
  @readme_media_type "application/vnd.cyfr.readme.v1+markdown"
  @source_media_type "application/vnd.cyfr.source.v1.tar+gzip"

  # The content layer's media type is the entry's kind.
  @content_media_types %{
    "r" => "application/vnd.cyfr.reagent.v1+wasm",
    "t" => "application/vnd.cyfr.tincture.v1.tar+gzip"
  }

  @kinds_by_content_type Map.new(@content_media_types, fn {kind, type} -> {type, kind} end)

  @doc "OCI Image Manifest media type."
  def manifest_media_type, do: @manifest_media_type

  @doc "CYFR config blob media type."
  def config_media_type, do: @config_media_type

  @doc "An entry's `artifactType`."
  def artifact_type, do: @artifact_type

  @doc "A reagent's functions document layer media type."
  def functions_media_type, do: @functions_media_type

  @doc "A reagent's WIT folder layer media type."
  def wit_media_type, do: @wit_media_type

  @doc "CYFR README layer media type."
  def readme_media_type, do: @readme_media_type

  @doc "CYFR source tarball layer media type."
  def source_media_type, do: @source_media_type

  @doc """
  The content layer's media type for an entry kind's letter.

      iex> Compendium.OCI.Manifest.content_media_type("r")
      "application/vnd.cyfr.reagent.v1+wasm"
  """
  @spec content_media_type(String.t()) :: String.t()
  def content_media_type(kind), do: Map.fetch!(@content_media_types, kind)

  @doc """
  Build an entry's OCI Image Manifest.

  ## Parameters

  - `config_json` - The cyfr-manifest.json content as a map or JSON string
  - `content_bytes` - A reagent's component, or a tincture's tar+gzip tree
  - `kind` - The entry's kind, its letter
  - `annotations` - The manifest's annotations (`build_annotations/1`)
  - `opts`:
    - `:functions_bytes` and `:wit_bytes` - a reagent's functions
      document and WIT folder (tar+gzip), each required for a reagent and
      refused for a tincture
    - `:readme_bytes` - README.md content (adds a README layer)
    - `:source_bytes` - src.tar.gz content (adds a source layer)

  ## Returns

  `{:ok, manifest_json, config_digest, content_digest}` where
  manifest_json is the JSON-encoded OCI Image Manifest.
  """
  @spec build(map() | String.t(), binary(), String.t(), map(), keyword()) ::
          {:ok, String.t(), String.t(), String.t()} | {:error, String.t()}
  def build(config_json, content_bytes, kind, annotations \\ %{}, opts \\ []) do
    with {:ok, config_bytes} <- encode_config_json(config_json),
         {:ok, described} <- described_layers(kind, opts) do
      config_digest = Prima.Digest.sha256(config_bytes)
      content_digest = Prima.Digest.sha256(content_bytes)

      layers =
        [descriptor(content_media_type(kind), content_bytes) | described] ++
          optional_layers(opts)

      manifest = %{
        "schemaVersion" => 2,
        "mediaType" => @manifest_media_type,
        "artifactType" => @artifact_type,
        "config" => descriptor(@config_media_type, config_bytes),
        "layers" => layers,
        "annotations" => annotations
      }

      case Jason.encode(manifest) do
        {:ok, manifest_json} -> {:ok, manifest_json, config_digest, content_digest}
        {:error, reason} -> {:error, "Failed to encode manifest: #{Exception.message(reason)}"}
      end
    end
  end

  # A reagent's two describing layers, which a tincture never carries.
  defp described_layers("r", opts) do
    case {Keyword.get(opts, :functions_bytes), Keyword.get(opts, :wit_bytes)} do
      {functions, wit} when is_binary(functions) and is_binary(wit) ->
        {:ok, [descriptor(@functions_media_type, functions), descriptor(@wit_media_type, wit)]}

      _missing ->
        {:error, "a reagent's manifest carries its functions and its WIT folder"}
    end
  end

  defp described_layers("t", opts) do
    if Keyword.has_key?(opts, :functions_bytes) or Keyword.has_key?(opts, :wit_bytes),
      do: {:error, "a tincture's manifest carries no functions or WIT folder"},
      else: {:ok, []}
  end

  defp optional_layers(opts) do
    for {key, media_type} <- [readme_bytes: @readme_media_type, source_bytes: @source_media_type],
        bytes = Keyword.get(opts, key),
        is_binary(bytes),
        do: descriptor(media_type, bytes)
  end

  defp descriptor(media_type, bytes) do
    %{
      "mediaType" => media_type,
      "size" => byte_size(bytes),
      "digest" => Prima.Digest.sha256(bytes)
    }
  end

  @doc """
  Parse an OCI Image Manifest JSON into its descriptors.

  Returns `{:ok, parsed}` where parsed contains:
  - `:config` - Config descriptor map
  - `:layers` - List of layer descriptor maps
  - `:annotations` - Annotations map
  - `:artifact_type` - The artifactType field
  """
  @spec parse(String.t()) :: {:ok, map()} | {:error, String.t()}
  def parse(manifest_json) when is_binary(manifest_json) do
    case Jason.decode(manifest_json) do
      {:ok, %{"schemaVersion" => 2} = manifest} ->
        config = manifest["config"]
        layers = manifest["layers"] || []
        annotations = manifest["annotations"] || %{}
        artifact_type = manifest["artifactType"]

        # Validate descriptor digests before using them in request paths
        # or cache filenames.
        with :ok <- validate_descriptor_digests(config, layers) do
          {:ok,
           %{
             config: config,
             layers: layers,
             annotations: annotations,
             artifact_type: artifact_type,
             media_type: manifest["mediaType"],
             raw: manifest
           }}
        end

      {:ok, %{"schemaVersion" => v}} ->
        {:error, "Unsupported manifest schema version: #{v}"}

      {:ok, _} ->
        {:error, "Manifest missing schemaVersion"}

      {:error, reason} ->
        {:error, "Invalid manifest JSON: #{Exception.message(reason)}"}
    end
  end

  # A descriptor with no digest is left to the caller that needs one (the
  # config descriptor is optional in some artifact shapes); a descriptor that
  # *has* one must spell it correctly.
  defp validate_descriptor_digests(config, layers) do
    [config | layers]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce_while(:ok, fn descriptor, :ok ->
      case descriptor do
        %{"digest" => digest} ->
          if Compendium.OCI.Reference.valid_digest?(digest) do
            {:cont, :ok}
          else
            {:halt,
             {:error,
              "Manifest descriptor digest must be sha256:<64 hex chars>, got: " <> inspect(digest)}}
          end

        _ ->
          {:cont, :ok}
      end
    end)
  end

  @doc """
  An entry's layers from a parsed manifest pulled from the repository of
  kind `repository_kind` (its letter), and its kind: `{:ok, layers}` with
  `:kind` (the content layer's), `:content`, and `:functions` and `:wit`
  (a reagent's, `nil` for a tincture), `:readme` and `:source` (each a
  descriptor or `nil`). Refused, as a sentence, in this order: no
  content layer or two, a reagent without its functions or WIT layer, a
  tincture with either, two of an optional layer, and content of the
  other kind than the repository's letter. A layer of any other type is
  not an entry's and is left alone.
  """
  @spec entry_layers(map(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def entry_layers(%{layers: layers}, repository_kind) do
    by_type = Enum.group_by(layers, &(&1["mediaType"] || ""))

    with {:ok, content, kind} <- content_layer(layers),
         {:ok, functions} <- at_most_one(by_type, @functions_media_type),
         {:ok, wit} <- at_most_one(by_type, @wit_media_type),
         :ok <- described(kind, functions, wit),
         {:ok, readme} <- at_most_one(by_type, @readme_media_type),
         {:ok, source} <- at_most_one(by_type, @source_media_type),
         :ok <- repository_kind(kind, repository_kind) do
      {:ok,
       %{
         kind: kind,
         content: content,
         functions: functions,
         wit: wit,
         readme: readme,
         source: source
       }}
    end
  end

  defp content_layer(layers) do
    case Enum.filter(layers, &Map.has_key?(@kinds_by_content_type, &1["mediaType"])) do
      [layer] -> {:ok, layer, Map.fetch!(@kinds_by_content_type, layer["mediaType"])}
      [] -> {:error, "the manifest carries no entry's content layer"}
      _several -> {:error, "the manifest carries more than one content layer"}
    end
  end

  defp at_most_one(by_type, media_type) do
    case Map.get(by_type, media_type, []) do
      [] -> {:ok, nil}
      [layer] -> {:ok, layer}
      _several -> {:error, "the manifest carries more than one #{media_type} layer"}
    end
  end

  defp described("r", functions, wit) when is_map(functions) and is_map(wit), do: :ok

  defp described("r", _functions, _wit),
    do: {:error, "a reagent's manifest lacks its functions or WIT layer"}

  defp described("t", nil, nil), do: :ok

  defp described("t", _functions, _wit),
    do: {:error, "a tincture's manifest carries a reagent's layer"}

  # The repository a manifest was pulled from names a kind too: a
  # tincture's tree under `/r/`, or a reagent's component under `/t/`, is
  # refused before a blob is read.
  defp repository_kind(kind, kind), do: :ok

  defp repository_kind(content_kind, kind) do
    {:error,
     "the manifest's content is a #{kind_word(content_kind)}'s, and its repository " <>
       "names a #{kind_word(kind)} (#{kind}/)"}
  end

  defp kind_word("r"), do: "reagent"
  defp kind_word("t"), do: "tincture"

  @doc """
  The annotations an entry's manifest carries: OCI's own, from the
  entry's config, for OCI tools to show. Nothing reads them back.
  """
  @spec build_annotations(map()) :: map()
  def build_annotations(metadata) do
    %{
      "org.opencontainers.image.title" => metadata.name,
      "org.opencontainers.image.version" => metadata.version
    }
    |> Prima.MapUtil.put_present("org.opencontainers.image.description", metadata[:description])
    |> Prima.MapUtil.put_present("org.opencontainers.image.licenses", metadata[:license])
  end

  defp encode_config_json(s) when is_binary(s), do: {:ok, s}

  defp encode_config_json(m) when is_map(m) do
    case Jason.encode(m) do
      {:ok, json} -> {:ok, json}
      {:error, reason} -> {:error, "Failed to encode config: #{Exception.message(reason)}"}
    end
  end
end
