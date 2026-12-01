# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Manifest.EmbedsTest do
  @moduledoc """
  The `embeds` block: its grammar at the one validator, which library may
  be embedded, and the count a composed reagent's bytes prove for its
  pins, read from `tests/wasm/embed/`'s fixtures.
  """
  use ExUnit.Case, async: true

  alias Prima.Manifest
  alias Prima.Manifest.Embeds

  @embed Path.expand("../../../../../tests/wasm/embed", __DIR__)

  @indicators "sha256:" <> String.duplicate("a", 64)
  @stats "sha256:" <> String.duplicate("b", 64)

  defp pin(reference, digest), do: %{"reference" => reference, "digest" => digest}

  defp refused(block),
    do: {:error, {:invalid_embeds, _}} = Embeds.validate(%{"embeds" => block})

  defp sentence(block) do
    {:error, {:invalid_embeds, sentence}} = Embeds.validate(%{"embeds" => block})
    sentence
  end

  describe "validate/1" do
    test "a manifest without the block, and pins of one or two libraries, pass" do
      assert :ok = Embeds.validate(%{})
      assert :ok = Embeds.validate(%{"embeds" => []})
      assert :ok = Embeds.validate(%{"embeds" => [pin("r:local.indicators:0.1.0", @indicators)]})

      assert :ok =
               Embeds.validate(%{
                 "embeds" => [
                   pin("r:local.indicators:0.1.0", @indicators),
                   pin("r:alice.stats:1.2.0", @stats)
                 ]
               })
    end

    test "a third library is refused in the sentence its publisher reads" do
      three = [
        pin("r:local.indicators:0.1.0", @indicators),
        pin("r:alice.stats:1.2.0", @stats),
        pin("r:local.third:0.1.0", "sha256:" <> String.duplicate("c", 64))
      ]

      assert sentence(three) ==
               "embeds names 3 libraries; a reagent embeds at most 2, so name 2 or fewer"

      assert Embeds.max() == 2
    end

    test "each pin is exactly a pinned reagent reference and a sha256 digest, each named once" do
      for {block, why} <- [
            {%{}, "not a list"},
            {["r:local.indicators:0.1.0"], "a pin that is no object"},
            {[Map.put(pin("r:local.indicators:0.1.0", @indicators), "version", "1")],
             "a member besides the two"},
            {[%{"reference" => "r:local.indicators:0.1.0"}], "no digest"},
            {[pin("r:local.indicators", @indicators)], "no version"},
            {[pin("t:local.indicators:0.1.0", @indicators)], "a tincture's"},
            {[pin("local.indicators:0.1.0", @indicators)], "no kind"},
            {[pin("r:local.indicators:0.1.0", String.upcase(@indicators))],
             "a digest in uppercase"},
            {[pin("r:local.indicators:0.1.0", "sha256:abc")], "a short digest"},
            {[
               pin("r:local.indicators:0.1.0", @indicators),
               pin("r:local.indicators:0.1.0", @stats)
             ], "a reference twice"},
            {[
               pin("r:local.indicators:0.1.0", @indicators),
               pin("r:alice.stats:1.2.0", @indicators)
             ], "a digest twice"}
          ] do
        assert refused(block), why
      end

      assert sentence([pin("r:local.indicators", @indicators)]) ==
               "an embeds reference is a reagent's with its version, as r:publisher.name:1.0.0"

      assert sentence([pin("r:local.indicators:0.1.0", "sha256:abc")]) ==
               "embeds pins r:local.indicators:0.1.0 by a digest that is not sha256: and 64 " <>
                 "lowercase hex digits"
    end

    test "a pin's reference is held to the reference grammar, in its owner's reason" do
      {:error, reason} = Prima.EntryRef.validate("r:local.BAD:1.0.0")

      assert sentence([pin("r:local.BAD:1.0.0", @indicators)]) ==
               ~s(embeds pins "r:local.BAD:1.0.0", which is no valid reference: ) <> reason

      assert reason ==
               "name must be lowercase alphanumeric with hyphens, cannot start/end with hyphen"
    end

    # A value with a newline and a terminal escape, a 4,004 character one,
    # the 300 character one a reviewer sent, and a publisher label longer
    # than a label may be: the grammar's reason for each but the name's
    # quotes the reference, or the label and the publisher.
    test "a pin that is no valid reference is named once, printable and bounded, and the " <>
           "words after it hold none of it" do
      short = "probe\n\e[31mred"
      long = String.duplicate("marker-", 572)
      label = String.duplicate("x", 70)

      no_reference =
        "an embeds reference is a reagent's with its version, as r:publisher.name:1.0.0"

      no_publisher =
        "its publisher must be a personal name such as alice, or a domain such as stripe.com"

      for {raw, words} <- [
            {String.duplicate("x", 300), no_reference},
            {short, no_reference},
            {long, no_reference},
            {"reagent:" <> short, no_reference},
            {"r" <> long <> ":local.indicators:0.1.0", no_reference},
            {"r:#{label}.com.indicators:0.1.0", no_publisher},
            {"r:pro\e[31mbe.com.indicators:0.1.0", no_publisher},
            {"r:local.#{long}:0.1.0", "name must be at most 64 characters"}
          ] do
        said = sentence([pin(raw, @indicators)])

        assert said ==
                 "embeds pins #{Manifest.show(raw)}, which is no valid reference: #{words}",
               said

        refute String.contains?(said, ["\n", "\e", String.slice(long, 0, 70), label]), said
      end
    end

    test "a long misspelled pin is named by its length in the manifest's refusal" do
      raw = String.duplicate("x", 300)

      assert {:error, {:invalid_manifest, [failure]}} =
               Manifest.validate(%{"embeds" => [pin(raw, @indicators)]}, fn _ -> true end)

      words = Manifest.words(failure)
      assert words =~ "a string of 300 characters"
      refute String.contains?(words, String.duplicate("x", 65))
    end

    test "a reagent that pins its own reference is refused, at the manifest and at its entry" do
      own = %{
        "name" => "averages",
        "publisher" => "local",
        "version" => "0.1.0",
        "embeds" => [pin("r:local.averages:0.1.0", @indicators)]
      }

      self_pin =
        {:error,
         {:invalid_embeds,
          ~s(embeds pins "r:local.averages:0.1.0", which is this reagent itself; a reagent ) <>
            "embeds other reagents, never itself"}}

      # The manifest declares its own reference.
      assert Embeds.validate(own) == self_pin

      assert Manifest.validate(own, fn _ -> true end) ==
               {:error, {:invalid_manifest, [elem(self_pin, 1)]}}

      # One that does not declare it all is refused against the entry's
      # own, as registration and the build know it: registration through
      # the one manifest validator, given that reference.
      undeclared = Map.delete(own, "publisher")
      assert Embeds.validate(undeclared) == :ok
      assert Embeds.validate(undeclared, "r:local.averages:0.1.0") == self_pin

      assert Manifest.validate(undeclared, fn _ -> true end, reference: "r:local.averages:0.1.0") ==
               {:error, {:invalid_manifest, [elem(self_pin, 1)]}}

      # The entry's reference is the one held to, whatever the manifest
      # declares: published as alice's, local's own reference is another's.
      assert Manifest.validate(own, fn _ -> true end, reference: "r:alice.averages:0.1.0") == :ok

      # Another version of the same reagent is another reagent.
      assert Embeds.validate(Map.put(own, "version", "0.2.0")) == :ok
      assert Embeds.from_manifest(own) == []
    end

    test "the block is a reagent's alone" do
      manifest = %{"tincture" => %{}, "embeds" => [pin("r:local.indicators:0.1.0", @indicators)]}

      assert {:error, {:invalid_embeds, "embeds is only valid on a reagent's manifest"}} =
               Embeds.validate(manifest)
    end

    test "the one manifest validator holds the block, and embeds is a key of its roster" do
      assert "embeds" in Manifest.known_keys()

      assert :ok =
               Manifest.validate(
                 %{"embeds" => [pin("r:local.indicators:0.1.0", @indicators)]},
                 fn _ -> true end
               )

      assert {:error, {:invalid_manifest, [{:invalid_embeds, _}]}} =
               Manifest.validate(%{"embeds" => "r:local.indicators:0.1.0"}, fn _ -> true end)
    end
  end

  test "from_manifest/1 answers the pins in their order, and none for a block that does not read" do
    manifest = %{
      "embeds" => [
        pin("r:local.indicators:0.1.0", @indicators),
        pin("r:alice.stats:1.2.0", @stats)
      ]
    }

    assert Embeds.from_manifest(manifest) == [
             %{reference: "r:local.indicators:0.1.0", digest: @indicators},
             %{reference: "r:alice.stats:1.2.0", digest: @stats}
           ]

    assert Embeds.from_manifest(%{}) == []
    assert Embeds.from_manifest(%{"embeds" => "nope"}) == []
    assert Embeds.from_manifest(nil) == []
  end

  describe "embeddable?/2 and why_not/3" do
    @wasi ["wasi:io/streams@0.2.12", "wasi:cli/environment@0.2.6"]

    test "a reagent that asks for nothing and imports only WASI 0.2 may be embedded" do
      for manifest <- [
            %{},
            %{"name" => "indicators", "description" => "averages", "results" => %{}},
            %{"needs" => %{}, "caps" => %{}, "asks" => [], "provides" => %{}, "embeds" => []},
            %{"caps" => %{"egress" => %{"domains" => []}, "tools" => []}},
            %{"dependencies" => %{"static" => []}}
          ] do
        assert Embeds.embeddable?(manifest, @wasi), inspect(manifest)
        assert Embeds.embeddable?(manifest, [])
      end
    end

    test "a library that asks for something is refused, naming what it declares" do
      need = %{
        "type" => "api_key:example.com",
        "reason" => "to call the API",
        "fields" => ["KEY"],
        "hosts" => ["api.example.com"]
      }

      for {manifest, block} <- [
            {%{"needs" => %{"api_key" => need}}, "needs"},
            {%{"caps" => %{"egress" => %{"domains" => ["api.example.com"]}}}, "caps"},
            {%{"caps" => %{"tools" => ["entry.search"]}}, "caps"},
            {%{"caps" => %{"limits" => %{"timeout" => "3m"}}}, "caps"},
            {%{"asks" => [%{"name" => "delete", "title" => "delete a row"}]}, "asks"},
            {%{"dependencies" => %{"static" => ["r:local.other:0.1.0"]}}, "dependencies"},
            {%{"embeds" => [pin("r:local.inner:0.1.0", @stats)]}, "embeds"}
          ] do
        refute Embeds.embeddable?(manifest, @wasi), block

        assert Embeds.why_not(manifest, @wasi, "r:local.indicators:0.1.0") ==
                 {:error,
                  "r:local.indicators:0.1.0 cannot be embedded: it declares #{block}, and an " <>
                    "embedded library asks for nothing"}
      end
    end

    test "a library that imports beyond WASI 0.2 is refused, naming the import" do
      for import <- [
            "cyfr:host/http@1.0.0",
            "wasi:io/streams@0.3.0",
            "wasi:io/streams",
            "test:stats/api@0.1.0"
          ] do
        refute Embeds.embeddable?(%{}, ["wasi:io/error@0.2.12", import]), import

        assert Embeds.why_not(%{}, ["wasi:io/error@0.2.12", import], "r:local.indicators:0.1.0") ==
                 {:error,
                  "r:local.indicators:0.1.0 cannot be embedded: it imports #{import}, and an " <>
                    "embedded library imports nothing beyond WASI 0.2"}
      end
    end

    test "only a reagent is a library, and what does not read is not embeddable" do
      refute Embeds.embeddable?(%{"tincture" => %{}}, [])
      refute Embeds.embeddable?(%{}, nil)
    end

    test "a library with no manifest asks for nothing, and is embeddable if its imports are" do
      assert Embeds.embeddable?(nil, @wasi)
      assert Embeds.why_not(nil, @wasi, "r:local.indicators:0.1.0") == :ok

      assert Embeds.why_not(nil, ["cyfr:host/http@1.0.0"], "r:local.indicators:0.1.0") ==
               {:error,
                "r:local.indicators:0.1.0 cannot be embedded: it imports cyfr:host/http@1.0.0, " <>
                  "and an embedded library imports nothing beyond WASI 0.2"}
    end

    test "imports or a manifest as stored that do not read are unknown, never none" do
      for imports <- [nil, ~s(["wasi:io/streams@0.2.12"), "not json", [1]] do
        refute Embeds.embeddable?(%{}, imports), inspect(imports)

        assert Embeds.why_not(%{}, imports, "r:local.indicators:0.1.0") ==
                 {:error,
                  "r:local.indicators:0.1.0 cannot be embedded: its imports could not be read; " <>
                    "register it again"}
      end

      refute Embeds.embeddable?("{not json", @wasi)

      assert Embeds.why_not("{not json", @wasi, "r:local.indicators:0.1.0") ==
               {:error,
                "r:local.indicators:0.1.0 cannot be embedded: its manifest could not be read; " <>
                  "register it again"}

      # A manifest stored as its JSON text reads as that manifest.
      assert Embeds.embeddable?(~s({"description": "averages"}), @wasi)
    end
  end

  describe "verify/2 on a composed reagent's bytes" do
    setup do
      {:ok, composed} = Prima.Wasm.validate(File.read!(Path.join(@embed, "embedder.wasm")))

      digest = fn name -> Prima.Digest.sha256(File.read!(Path.join(@embed, name <> ".wasm"))) end

      {:ok,
       composed: composed,
       indicators: pin_of("r:local.indicators:0.1.0", digest.("indicators")),
       stats: pin_of("r:local.stats:0.1.0", digest.("stats"))}
    end

    defp pin_of(reference, digest), do: %{reference: reference, digest: digest}

    test "each pin found by its digest, importing only WASI 0.2, counts", %{composed: c} = ctx do
      assert Embeds.verify(c, [ctx.indicators, ctx.stats]) == {:ok, 2}
      assert Embeds.verify(c, [ctx.stats]) == {:ok, 1}
      assert Embeds.verify(c, []) == {:ok, 0}
    end

    test "a pin the bytes do not hold is refused, and so is a plain reagent's", ctx do
      missing = pin_of("r:local.missing:0.1.0", "sha256:" <> String.duplicate("0", 64))

      assert Embeds.verify(ctx.composed, [ctx.indicators, missing]) ==
               {:error,
                {:invalid_argument,
                 "The reagent does not hold r:local.missing:0.1.0 at #{missing.digest}, which " <>
                   "its embeds pins; build it with the libraries embeds names."}}

      # A library itself holds no copy of itself.
      {:ok, plain} = Prima.Wasm.validate(File.read!(Path.join(@embed, "stats.wasm")))
      assert {:error, {:invalid_argument, _}} = Embeds.verify(plain, [ctx.stats])
    end

    test "a nested component that imports beyond WASI 0.2 is refused, naming its import", ctx do
      # The embedder's own component, nested beside its libraries, imports
      # theirs: pinned, it is no library.
      own = Enum.find(ctx.composed.components, &("test:indicators/api@0.1.0" in &1.imports))
      pinned = pin_of("r:local.embedder:0.1.0", own.digest)

      assert Embeds.verify(ctx.composed, [pinned]) ==
               {:error,
                {:invalid_argument,
                 "r:local.embedder:0.1.0, embedded at #{own.digest}, imports " <>
                   "test:indicators/api@0.1.0, and an embedded library imports nothing beyond " <>
                   "WASI 0.2."}}
    end
  end
end
