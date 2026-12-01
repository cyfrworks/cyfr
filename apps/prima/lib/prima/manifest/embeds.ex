# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Manifest.Embeds do
  @moduledoc """
  A reagent manifest's `embeds` block: the libraries composed into the
  reagent when it is built, each pinned by its reference and its digest.

      "embeds": [
        {"reference": "r:local.indicators:0.1.0", "digest": "sha256:…"},
        {"reference": "r:alice.stats:1.2.0", "digest": "sha256:…"}
      ]

  A library is a reagent of the embedder's own athanor that asks for
  nothing (`embeddable?/2`). The build composes each one into the
  reagent's file, where its interface is the reagent's own to call,
  typed; its calls are the reagent's, under the reagent's grant.

  ## The block

  A list of at most `max/0` entries, each exactly a `reference` and a
  `digest`: the reference a reagent's, with its version
  (`r:publisher.name:x.y.z`, `Prima.EntryRef`'s canonical spelling), and
  the digest `sha256:` and 64 lowercase hexadecimal digits. No reference
  and no digest is named twice, and the block is valid only on a
  reagent's manifest. It is apart from `dependencies`, which names what a
  reagent calls at run time, and the release digest covers it
  (`Compendium.ReleaseDigest`).

  ## The count: who computes it, where it rests, who signs and trusts it

  A run's memories are at most one plus the count of its reagent's
  libraries, under one total bound, so the count is an authority the
  runner trusts. It travels one way:

    * **Computed** by registration, from the bytes, at every registration
      of a reagent whatever its ingress (a publish, a pull, a fill, a
      directory registration, a same-version rebuild's included):
      `verify/2` finds each pin among the artifact's nested components by
      its digest, read whole and importing nothing beyond WASI 0.2, and
      the count is the number of pins, all found. A pin not found refuses
      the registration.
    * **Rests** in the registry row's manifest, written in the same row as
      the artifact's digest those bytes hash to and the release digest that
      covers the pins (`Compendium.ReleaseDigest`); no other write sets a
      row's manifest, and a run's consent loads only rows whose release
      digest their digest and manifest still make (`Compendium.Activation`'s
      verified activation, refused as an integrity alarm otherwise).
      A manifest file changed in the unit changes no row until it is
      registered again, and so proved again.
    * **Signed** by admission, read from the row the run's digest comes
      from (`Opus.Admission`), into the assignment's `reagent.libraries`
      (`Prima.Assignment`), MAC'd with the assign key: absent for none,
      1 or 2 otherwise. A count past `max/0` never signs, and every reader
      refuses one as malformed, as it refuses 0 written.
    * **Trusted** by the runner (`apps/locus/runner`), which holds the
      store to one memory more than the count and every memory to one
      total, the node's `max_memory_bytes`, and refuses bytes that define
      more memories than that before instantiating them. The count is a
      ceiling, never an exact figure: a reagent holding fewer runs.

  What the bytes prove, at every registration: each pinned library is
  nested in the file, by its digest, and imports only WASI 0.2. What
  they cannot prove: the library's own manifest, and the athanor it came
  from. Those are the build's checks (`embeddable?/2`, made when
  `Compendium.Builds` resolves each pin under the caller, in the caller's
  own athanor, which answers a pin on another athanor's library as one
  that does not exist). A reagent pulled already composed carries only
  what its bytes prove.
  """

  @max 2

  @digest ~r/\Asha256:[0-9a-f]{64}\z/

  # The blocks a library may not declare: each asks for something.
  @asking_blocks ~w(needs caps asks dependencies provides embeds)

  # A WASI 0.2 interface, at any patch: `wasi:<package>/<interface>@0.2.N`.
  @wasi_02 ~r/\Awasi:[a-z][a-z0-9-]*\/[a-z][a-z0-9-]*@0\.2\.(0|[1-9][0-9]*)\z/

  @typedoc "One pin: a library's reference and the digest of its bytes."
  @type pin :: %{reference: String.t(), digest: String.t()}

  @typedoc "A nested component's digest and import names (`Prima.Wasm.validate/1`)."
  @type nested :: %{digest: String.t(), imports: [String.t()], complete: boolean()}

  @doc "The most libraries a reagent embeds."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc """
  Holds a decoded manifest's `embeds` block to its grammar. A manifest
  without the key passes. Answers the first refusal as
  `{:invalid_embeds, sentence}`, the form `Prima.Manifest`'s other block
  checks answer.
  """
  @spec validate(map()) :: :ok | {:error, {:invalid_embeds, String.t()}}
  def validate(%{"embeds" => block} = manifest) do
    if Prima.Manifest.kind(manifest) == {:ok, "r"},
      do: validate_list(block),
      else: refuse("embeds is only valid on a reagent's manifest")
  end

  def validate(manifest) when is_map(manifest), do: :ok

  defp validate_list(list) when is_list(list) do
    references = Enum.map(list, &member(&1, "reference"))
    digests = Enum.map(list, &member(&1, "digest"))

    cond do
      length(list) > @max ->
        refuse(
          "embeds names #{length(list)} libraries; a reagent embeds at most #{@max}, " <>
            "so name #{@max} or fewer"
        )

      not Enum.all?(list, &pin?/1) ->
        refuse(list |> Enum.reject(&pin?/1) |> hd() |> pin_sentence())

      references != Enum.uniq(references) ->
        refuse("embeds names #{hd(references -- Enum.uniq(references))} more than once")

      digests != Enum.uniq(digests) ->
        refuse("embeds names the library #{hd(digests -- Enum.uniq(digests))} more than once")

      true ->
        :ok
    end
  end

  defp validate_list(_other), do: refuse("embeds must be a list")

  defp member(%{} = pin, key), do: Map.get(pin, key)
  defp member(_pin, _key), do: nil

  defp pin?(%{"reference" => reference, "digest" => digest} = pin) when map_size(pin) == 2,
    do: pinned_reagent?(reference) and is_binary(digest) and Regex.match?(@digest, digest)

  defp pin?(_pin), do: false

  defp pinned_reagent?(reference) when is_binary(reference) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %Prima.EntryRef{kind: "r", version: version} = parsed} when is_binary(version) ->
        Prima.EntryRef.to_string(parsed) == reference

      _ ->
        false
    end
  end

  defp pinned_reagent?(_reference), do: false

  defp pin_sentence(%{"reference" => reference, "digest" => _} = pin) when map_size(pin) == 2 do
    if pinned_reagent?(reference),
      do: "embeds pins #{reference} by a digest that is not sha256: and 64 lowercase hex digits",
      else: "an embeds reference is a reagent's with its version, as r:publisher.name:1.0.0"
  end

  defp pin_sentence(_pin), do: "each embeds entry is an object of exactly reference and digest"

  @doc """
  The pins a manifest names, in its order. An absent block names none,
  and so does one that does not validate: every stored manifest was
  validated at its write.
  """
  @spec from_manifest(term()) :: [pin()]
  def from_manifest(%{"embeds" => list} = manifest) do
    case validate(manifest) do
      :ok -> Enum.map(list, &%{reference: &1["reference"], digest: &1["digest"]})
      {:error, _refused} -> []
    end
  end

  def from_manifest(_manifest), do: []

  @doc """
  Whether a library may be embedded, derived from its stored manifest and
  its stored imports (the registry's row): it is a reagent that asks for
  nothing — no `needs`, `caps`, `asks`, static `dependencies`, `provides`
  or `embeds` — and every name it imports is a WASI 0.2 interface. A
  manifest that does not read, or imports not read whole, are not
  embeddable.
  """
  @spec embeddable?(term(), term()) :: boolean()
  def embeddable?(manifest, imports) when is_map(manifest) and is_list(imports),
    do: why_not(manifest, imports) == :ok

  def embeddable?(_manifest, _imports), do: false

  @doc """
  Why the library `reference` may not be embedded, as the sentence its
  embedder reads, or `:ok`: what `embeddable?/2` decides, the first
  reason found.
  """
  @spec why_not(map(), [String.t()], String.t()) :: :ok | {:error, String.t()}
  def why_not(manifest, imports, reference \\ "The library")

  def why_not(manifest, imports, reference) when is_map(manifest) and is_list(imports) do
    cond do
      Prima.Manifest.kind(manifest) != {:ok, "r"} ->
        {:error, "#{reference} cannot be embedded: only a reagent is a library"}

      block = Enum.find(@asking_blocks, &asks?(manifest, &1)) ->
        {:error,
         "#{reference} cannot be embedded: it declares #{block}, and an embedded library " <>
           "asks for nothing"}

      import = Enum.find(imports, &(not wasi_02?(&1))) ->
        {:error,
         "#{reference} cannot be embedded: it imports #{import}, and an embedded library " <>
           "imports nothing beyond WASI 0.2"}

      true ->
        :ok
    end
  end

  # Whether the manifest asks for something in `block`. An empty block,
  # like an absent one, asks for nothing; so do caps that are all empty,
  # and dependencies naming no static one.
  defp asks?(manifest, "caps") do
    Map.has_key?(manifest, "caps") and
      Prima.Manifest.Caps.from_manifest(manifest, fn _path -> true end) !=
        Prima.Manifest.Caps.empty()
  end

  defp asks?(manifest, "dependencies"), do: Prima.Manifest.declares_dependencies?(manifest)
  defp asks?(manifest, block), do: Map.get(manifest, block) not in [nil, %{}, []]

  @doc "Whether `name` is an import name of a WASI 0.2 interface."
  @spec wasi_02?(term()) :: boolean()
  def wasi_02?(name) when is_binary(name), do: Regex.match?(@wasi_02, name)
  def wasi_02?(_name), do: false

  @doc """
  The count a reagent's bytes prove for its pins: `{:ok, count}` when
  every pin is one of the artifact's nested components by its digest
  (`Prima.Wasm.validate/1`'s `components`), each of them read whole and
  importing nothing beyond WASI 0.2, and the count is the number of pins.
  Otherwise the first refusal, as the sentence the publisher reads.
  """
  @spec verify(%{required(:components) => [nested()], optional(atom()) => term()}, [pin()]) ::
          {:ok, non_neg_integer()} | {:error, {:invalid_argument, String.t()}}
  def verify(%{components: components}, pins) when is_list(pins) do
    held = Map.new(components, &{&1.digest, &1})

    Enum.reduce_while(pins, {:ok, 0}, fn pin, {:ok, count} ->
      case Map.fetch(held, pin.digest) do
        :error ->
          {:halt,
           refused(
             "The reagent does not hold #{pin.reference} at #{pin.digest}, which its embeds " <>
               "pins; build it with the libraries embeds names"
           )}

        {:ok, %{complete: false}} ->
          {:halt,
           refused(
             "#{pin.reference}, embedded at #{pin.digest}, names its imports in a form that " <>
               "cannot be read"
           )}

        {:ok, %{imports: imports}} ->
          case Enum.find(imports, &(not wasi_02?(&1))) do
            nil ->
              {:cont, {:ok, count + 1}}

            import ->
              {:halt,
               refused(
                 "#{pin.reference}, embedded at #{pin.digest}, imports #{import}, and an " <>
                   "embedded library imports nothing beyond WASI 0.2"
               )}
          end
      end
    end)
  end

  defp refused(sentence), do: {:error, {:invalid_argument, sentence <> "."}}
  defp refuse(sentence), do: {:error, {:invalid_embeds, sentence}}
end
