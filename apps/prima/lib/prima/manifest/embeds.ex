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
  nothing (`why_not/3`). The build composes each one into the
  reagent's file, where its interface is the reagent's own to call,
  typed; its calls are the reagent's, under the reagent's grant.

  ## The block

  A list of at most `max/0` entries, each exactly a `reference` and a
  `digest`: the reference a reagent's, with its version
  (`r:publisher.name:x.y.z`, `Prima.EntryRef`'s canonical spelling, every
  part of it valid by that grammar), and the digest
  `sha256:` and 64 lowercase hexadecimal digits. No reference and no
  digest is named twice, no reference is the reagent's own, and the block
  is valid only on a reagent's manifest. It is apart from `dependencies`,
  which names what a reagent calls at run time, and the release digest
  covers it (`Compendium.ReleaseDigest`).

  A reagent's own reference is known to the manifest alone only when it
  declares its `publisher`, `name` and `version`. Registration knows it
  from the entry's folder or its publish, and a push from the name it
  publishes under, each holding the block to it through the manifest's
  validator (`Prima.Manifest.validate/3`'s `:reference`); the build knows
  it from the reference it builds (`validate/2`). Each applies this one
  rule.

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
      from, whose release digest admission re-derives from that row's
      digest and manifest first, a root's row and a dynamic child's alike,
      refusing one that does not as the integrity alarm
      (`Opus.Admission`), into the assignment's `reagent.libraries`
      (`Prima.Assignment`), MAC'd with the assign key: absent for none,
      1 or 2 otherwise. A count past `max/0` never signs, and every reader
      refuses one as malformed, as it refuses 0 written.
    * **Trusted** by the runner (`apps/locus/runner`), which holds the
      store to one memory more than the count and every memory to one
      total, the node's `max_memory_bytes`, and refuses a reagent whose
      instantiation would make more memories than that, or whose memories
      it cannot count beforehand, before instantiating it. The count is a
      ceiling, never an exact figure: a reagent holding fewer runs.

  What the bytes prove, at every registration: each pinned library is
  nested in the file, by its digest, and imports only WASI 0.2. What
  they cannot prove: the library's own manifest, and the athanor it came
  from. Those are the build's checks (`why_not/3`, made when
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
  Holds a decoded manifest's `embeds` block to its grammar, a pin of the
  reagent's own reference among what it refuses: the reference the
  manifest declares by its `publisher`, `name` and `version`, when it
  names all three (`validate/2`). A manifest without the key passes.
  Answers the first refusal as `{:invalid_embeds, sentence}`, the form
  `Prima.Manifest`'s other block checks answer.
  """
  @spec validate(map()) :: :ok | {:error, {:invalid_embeds, String.t()}}
  def validate(manifest) when is_map(manifest), do: validate(manifest, declared(manifest))

  @doc """
  `validate/1`, holding the block to `reference`, the reagent's own
  pinned reference as its entry knows it (registration from its folder or
  its publish, a push from the name it publishes under, the build from
  the reference it builds), or to none when `nil`: a reagent is never a
  library of itself.
  """
  @spec validate(map(), String.t() | nil) :: :ok | {:error, {:invalid_embeds, String.t()}}
  def validate(%{"embeds" => block} = manifest, reference) do
    if Prima.Manifest.kind(manifest) == {:ok, "r"},
      do: validate_list(block, reference),
      else: refuse("embeds is only valid on a reagent's manifest")
  end

  def validate(manifest, _reference) when is_map(manifest), do: :ok

  defp validate_list(list, own) when is_list(list) do
    references = Enum.map(list, &member(&1, "reference"))
    digests = Enum.map(list, &member(&1, "digest"))

    cond do
      length(list) > @max ->
        refuse(
          "embeds names #{length(list)} libraries; a reagent embeds at most #{@max}, " <>
            "so name #{@max} or fewer"
        )

      sentence = Enum.find_value(list, &pin_refusal/1) ->
        refuse(sentence)

      references != Enum.uniq(references) ->
        refuse("embeds names #{hd(references -- Enum.uniq(references))} more than once")

      digests != Enum.uniq(digests) ->
        refuse("embeds names the library #{hd(digests -- Enum.uniq(digests))} more than once")

      own != nil and own in references ->
        refuse(
          "embeds pins #{Prima.Manifest.show(own)}, which is this reagent itself; a reagent " <>
            "embeds other reagents, never itself"
        )

      true ->
        :ok
    end
  end

  defp validate_list(_other, _own), do: refuse("embeds must be a list")

  # The reference a manifest declares for itself, when it names all of it.
  defp declared(%{"publisher" => publisher, "name" => name, "version" => version})
       when is_binary(publisher) and is_binary(name) and is_binary(version),
       do: Prima.EntryRef.build("r", publisher, name, version)

  defp declared(_manifest), do: nil

  defp member(%{} = pin, key), do: Map.get(pin, key)
  defp member(_pin, _key), do: nil

  # Why a pin is refused, or nil.
  defp pin_refusal(%{"reference" => reference, "digest" => digest} = pin)
       when map_size(pin) == 2 do
    cond do
      sentence = unpinned(reference) ->
        sentence

      not (is_binary(digest) and Regex.match?(@digest, digest)) ->
        "embeds pins #{reference} by a digest that is not sha256: and 64 lowercase hex digits"

      true ->
        nil
    end
  end

  defp pin_refusal(_pin), do: "each embeds entry is an object of exactly reference and digest"

  @reference_shape "an embeds reference is a reagent's with its version, as r:publisher.name:1.0.0"

  @publisher_shape "its publisher must be a personal name such as alice, or a domain such as " <>
                     "stripe.com"

  # Why `reference` is not a reagent's pinned reference in its one
  # spelling, or nil. Every part of it is held to the reference grammar
  # (`Prima.EntryRef`; the parser holds the kind and the version). The
  # reference is named once, as `Prima.Manifest.show/1` names a value, and
  # the words after it hold none of it: the grammar's reasons for text
  # that does not parse and for a publisher can quote the reference or
  # its labels, so they are told in fixed words, and only a name's
  # reason, which quotes nothing, is passed on.
  defp unpinned(reference) when is_binary(reference) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %Prima.EntryRef{kind: "r", version: version} = parsed} when is_binary(version) ->
        if Prima.EntryRef.to_string(parsed) == reference,
          do: invalid_part(reference, parsed),
          else: @reference_shape

      {:ok, _another_entry_or_every_version} ->
        @reference_shape

      {:error, _reason_quoting_it} ->
        invalid(reference, @reference_shape)
    end
  end

  defp unpinned(_reference), do: @reference_shape

  defp invalid_part(reference, %Prima.EntryRef{namespace: publisher, name: name}) do
    case {Prima.EntryRef.validate_namespace(publisher), Prima.EntryRef.validate_name(name)} do
      {:ok, :ok} -> nil
      {:ok, {:error, reason}} -> invalid(reference, reason)
      {{:error, _reason_quoting_its_labels}, _name} -> invalid(reference, @publisher_shape)
    end
  end

  defp invalid(reference, words),
    do: "embeds pins #{Prima.Manifest.show(reference)}, which is no valid reference: #{words}"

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

  @doc "Whether a library may be embedded: `why_not/3`'s decision, as a boolean."
  @spec embeddable?(term(), term()) :: boolean()
  def embeddable?(manifest, imports), do: why_not(manifest, imports) == :ok

  @doc """
  Whether the library `reference` may be embedded, decided from its
  registry row as stored, `:ok` or the sentence its embedder reads: the
  one decision, made by the build for each pin it resolves and by the
  `embeddable` filter of list and search (`embeddable?/2`).

  A library is a reagent that asks for nothing — no `needs`, `caps`,
  `asks`, static `dependencies`, `provides` or `embeds` — and every name
  it imports is a WASI 0.2 interface. `manifest` is the row's as stored:
  one that is absent asks for nothing, as an empty one does, and one
  that does not decode (`Prima.Manifest.decode_strict/1`) is damage,
  never read as asking for nothing. `imports` is the row's import names,
  known when they are a list of names; anything else is imports that
  could not be read, unknown and never none, and not embeddable.
  """
  @spec why_not(term(), term(), String.t()) :: :ok | {:error, String.t()}
  def why_not(stored_manifest, imports, reference \\ "The library") do
    case Prima.Manifest.decode_strict(stored_manifest) do
      {:ok, manifest} ->
        if is_list(imports) and Enum.all?(imports, &is_binary/1),
          do: decide(manifest, imports, reference),
          else: unread(reference, "imports")

      {:error, :malformed_manifest} ->
        unread(reference, "manifest")
    end
  end

  defp unread(reference, what),
    do:
      {:error,
       "#{reference} cannot be embedded: its #{what} could not be read; register it again"}

  defp decide(manifest, imports, reference) do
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
