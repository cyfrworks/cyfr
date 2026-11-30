# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.ComponentRefTest do
  use ExUnit.Case, async: true

  alias Prima.ComponentRef

  doctest Prima.ComponentRef

  @fixture Path.expand("../../../../tests/fixtures/component_refs.json", __DIR__)

  describe "the shared vector" do
    test "every case reaches its verdict, and a valid one its parts" do
      for case_ <- Jason.decode!(File.read!(@fixture))["cases"] do
        ref = case_["ref"]

        if case_["valid"] do
          assert {:ok, parsed} = ComponentRef.normalize_flexible(ref), ref

          assert %ComponentRef{
                   kind: case_["kind"],
                   namespace: case_["namespace"],
                   name: case_["name"],
                   version: case_["version"]
                 } == parsed,
                 ref

          assert ComponentRef.to_string(parsed) == ref
          if case_["version"], do: assert(:ok == ComponentRef.validate(ref), ref)
        else
          assert {:error, _} = ComponentRef.normalize_flexible(ref), ref
          assert {:error, _} = ComponentRef.validate(ref), ref
        end
      end
    end
  end

  describe "the kind" do
    test "is one letter, r or t" do
      assert ComponentRef.kinds() == ["r", "t"]
      assert {:ok, %ComponentRef{kind: "r"}} = ComponentRef.parse("r:local.files:1.0.0")
      assert {:ok, %ComponentRef{kind: "t"}} = ComponentRef.parse("t:local.canvas")
    end

    test "a long form is refused with the one-letter spelling" do
      for long <- ~w(reagent tincture catalyst formula component) do
        assert {:error, message} = ComponentRef.parse("#{long}:local.x:1.0.0")
        assert message =~ "#{long} is not a kind"
        assert message =~ "(r:local.x:1.0.0)"
      end
    end

    test "the old shorthands are refused" do
      for gone <- ~w(c f R T) do
        assert {:error, message} = ComponentRef.parse("#{gone}:local.x:1.0.0")
        assert message =~ "#{gone} is not a kind"
      end
    end

    test "s: is reserved for scrolls" do
      assert {:error, message} = ComponentRef.parse("s:local.notes")
      assert message =~ "reserved for scrolls"
      assert {:error, _} = ComponentRef.validate("s:local.notes:1.0.0")
    end

    test "a reference without its kind is refused" do
      for kindless <- ["local.x:1.0.0", "local.x", "x", "x:1.0.0"] do
        assert {:error, message} = ComponentRef.parse(kindless), kindless
        assert message =~ "begins with", kindless
      end
    end

    test "an empty reference and a non-string are refused" do
      assert {:error, "a reference cannot be empty"} = ComponentRef.parse("")
      assert {:error, "a reference cannot be empty"} = ComponentRef.parse("   ")
      assert {:error, "a reference must be a string"} = ComponentRef.parse(nil)
      assert {:error, "a reference must be a string"} = ComponentRef.validate(42)
    end

    test "validate_kind/1 takes the letter alone" do
      assert :ok = ComponentRef.validate_kind("r")
      assert :ok = ComponentRef.validate_kind("t")

      for other <- ["reagent", "s", "agent", "", nil, :r] do
        assert {:error, _} = ComponentRef.validate_kind(other), inspect(other)
      end
    end

    test "a reagent and a tincture may share a name" do
      {:ok, reagent} = ComponentRef.parse("r:alice.weather")
      {:ok, tincture} = ComponentRef.parse("t:alice.weather")
      assert {reagent.namespace, reagent.name} == {tincture.namespace, tincture.name}
      refute ComponentRef.to_name_ref(reagent) == ComponentRef.to_name_ref(tincture)
    end
  end

  describe "a grant source" do
    test "an agent ref parses at a name, and is no entry" do
      assert {:ok, %ComponentRef{kind: "agent", namespace: "local", name: "aqua", version: nil}} =
               ComponentRef.normalize_flexible("agent:local.aqua")

      assert ComponentRef.source_kinds() == ["agent"]
      assert ComponentRef.kind_prefix?("agent")
      assert {:error, _} = ComponentRef.validate("agent:local.aqua:1.0.0")
      assert {:error, _} = ComponentRef.normalize_flexible("agent:local.aqua:1.0.0")
    end

    test "kind_prefix?/1 knows the entry kinds and the source kind, nothing else" do
      assert ComponentRef.kind_prefix?("r")
      assert ComponentRef.kind_prefix?("t")
      refute ComponentRef.kind_prefix?("s")
      refute ComponentRef.kind_prefix?("reagent")
      refute ComponentRef.kind_prefix?(nil)
    end
  end

  describe "to_string/1, build/4 and to_name_ref/1" do
    test "write the canonical text" do
      ref = %ComponentRef{kind: "r", namespace: "local", name: "files", version: "1.0.0"}
      assert ComponentRef.to_string(ref) == "r:local.files:1.0.0"
      assert "#{ref}" == "r:local.files:1.0.0"
      assert ComponentRef.to_string(%{ref | version: nil}) == "r:local.files"
      assert ComponentRef.build("t", "stripe.com", "widget") == "t:stripe.com.widget"
      assert ComponentRef.build("r", "local", "files", "1.0.0") == "r:local.files:1.0.0"
      assert ComponentRef.to_name_ref(ref) == "r:local.files"
      assert {:ok, "t:local.canvas"} = ComponentRef.to_name_ref("t:local.canvas:0.7.0")
      assert {:error, _} = ComponentRef.to_name_ref("local.canvas:0.7.0")
    end

    test "parse and to_string round-trip, trimming" do
      for ref <- ~w(r:local.a:1.0.0 t:stripe.com.api:0.1.0-beta.1 r:alice.b t:a.b:1.0.0+build.1) do
        assert {:ok, parsed} = ComponentRef.parse("  #{ref}\n")
        assert ComponentRef.to_string(parsed) == ref
      end
    end
  end

  describe "the version segment" do
    test "'latest' is not a version: the segment is left out instead" do
      assert {:error, message} = ComponentRef.parse("r:local.x:latest")
      assert message =~ "leave the version out"
    end

    test "a pinned reference must be strict semver" do
      assert :ok = ComponentRef.validate("r:local.x:1.0.0-rc.1+build.7")
      assert {:error, _} = ComponentRef.validate("r:local.x:v1.0.0")
      assert {:error, _} = ComponentRef.validate("r:local.x:01.0.0")
      assert {:error, _} = ComponentRef.validate("r:local.x")
    end

    test "normalize_flexible/1 checks the name and namespace of a reference at a name" do
      assert {:error, _} = ComponentRef.normalize_flexible("r:local.-x")
      assert {:error, _} = ComponentRef.normalize_flexible("r:@alice.x")
    end
  end

  describe "validate_name/1" do
    test "accepts valid names" do
      assert :ok = ComponentRef.validate_name("my-tool")
      assert :ok = ComponentRef.validate_name("ab")
      assert :ok = ComponentRef.validate_name("a1")
    end

    test "accepts single alphanumeric char" do
      assert :ok = ComponentRef.validate_name("a")
      assert :ok = ComponentRef.validate_name("1")
    end

    test "rejects uppercase" do
      assert {:error, _} = ComponentRef.validate_name("MY_CAPS")
    end

    test "rejects name starting with hyphen" do
      assert {:error, _} = ComponentRef.validate_name("-invalid")
    end

    test "rejects name ending with hyphen" do
      assert {:error, _} = ComponentRef.validate_name("invalid-")
    end

    test "rejects name over 64 chars" do
      assert {:error, _} = ComponentRef.validate_name(String.duplicate("a", 65))
    end
  end

  # ============================================================================
  # validate_version/1
  # ============================================================================

  describe "validate_version/1" do
    test "accepts valid semver" do
      assert :ok = ComponentRef.validate_version("1.0.0")
      assert :ok = ComponentRef.validate_version("0.1.0")
      assert :ok = ComponentRef.validate_version("1.0.0-beta.1")
      assert :ok = ComponentRef.validate_version("1.0.0+build.123")
    end

    test "rejects nil" do
      assert {:error, _} = ComponentRef.validate_version(nil)
    end

    test "rejects non-semver" do
      assert {:error, _} = ComponentRef.validate_version("not-a-version")
      assert {:error, _} = ComponentRef.validate_version("1.0")
    end
  end

  # ============================================================================
  # validate_namespace/1
  # ============================================================================

  describe "validate_namespace/1" do
    test "accepts valid namespaces" do
      assert :ok = ComponentRef.validate_namespace("local")
      assert :ok = ComponentRef.validate_namespace("cyfr")
      assert :ok = ComponentRef.validate_namespace("my-org")
    end

    test "accepts single alphanumeric char" do
      assert :ok = ComponentRef.validate_namespace("a")
    end

    test "rejects uppercase" do
      assert {:error, _} = ComponentRef.validate_namespace("UPPER")
    end

    test "rejects namespace over 64 chars" do
      assert {:error, _} = ComponentRef.validate_namespace(String.duplicate("a", 65))
    end

    test "rejects namespace starting with hyphen" do
      assert {:error, _} = ComponentRef.validate_namespace("-bad")
    end
  end

  # ============================================================================
  # validate_publisher/1
  # ============================================================================

  describe "validate_publisher/1" do
    test "delegates to validate_namespace" do
      assert :ok = ComponentRef.validate_publisher("local")
      assert {:error, _} = ComponentRef.validate_publisher("UPPER")
    end
  end

  # ============================================================================
  # Round-trip
  # ============================================================================

  describe "validate_namespace/1 — personal shape" do
    test "accepts GitHub-style bare slugs" do
      assert :ok = ComponentRef.validate_namespace("alice")
      assert :ok = ComponentRef.validate_namespace("alice-bob")
      assert :ok = ComponentRef.validate_namespace("alice-123-bob")
      assert :ok = ComponentRef.validate_namespace("a")
      assert :ok = ComponentRef.validate_namespace("0")
    end

    test "rejects leading/trailing hyphen" do
      assert {:error, _} = ComponentRef.validate_namespace("-alice")
      assert {:error, _} = ComponentRef.validate_namespace("alice-")
    end

    test "rejects consecutive hyphens" do
      assert {:error, _} = ComponentRef.validate_namespace("alice--bob")
    end

    test "rejects uppercase" do
      assert {:error, _} = ComponentRef.validate_namespace("Alice")
    end

    test "rejects over 39 chars" do
      too_long = String.duplicate("a", 40)
      assert {:error, msg} = ComponentRef.validate_namespace(too_long)
      assert msg =~ "39"
    end
  end

  describe "validate_namespace/1 — publisher shape (RFC 1035)" do
    test "accepts valid hostnames" do
      assert :ok = ComponentRef.validate_namespace("stripe.com")
      assert :ok = ComponentRef.validate_namespace("api.stripe.com")
      assert :ok = ComponentRef.validate_namespace("a.b")
    end

    test "rejects leading dot" do
      assert {:error, msg} = ComponentRef.validate_namespace(".stripe.com")
      assert msg =~ "leading dot"
    end

    test "rejects trailing dot" do
      assert {:error, msg} = ComponentRef.validate_namespace("stripe.com.")
      assert msg =~ "trailing dot"
    end

    test "rejects empty label (consecutive dots)" do
      assert {:error, msg} = ComponentRef.validate_namespace("stripe..com")
      assert msg =~ "empty labels"
    end

    test "bare 'localhost' is syntactically a personal slug (server-side reserves it if needed)" do
      # Client-side syntactic validation only: `localhost` has no dot, so it
      # is read as a personal slug, never a publisher.
      assert :ok = ComponentRef.validate_namespace("localhost")
    end

    test "rejects IPv4 literal" do
      assert {:error, msg} = ComponentRef.validate_namespace("192.168.1.1")
      assert msg =~ "IP address"
    end

    test "rejects port suffix" do
      assert {:error, msg} = ComponentRef.validate_namespace("stripe.com:8080")
      assert msg =~ "port"
    end

    test "rejects labels exceeding 63 chars" do
      too_long_label = String.duplicate("a", 64)
      assert {:error, _} = ComponentRef.validate_namespace("#{too_long_label}.com")
    end

    test "rejects uppercase (IDN must be punycode)" do
      assert {:error, _} = ComponentRef.validate_namespace("Stripe.com")
    end

    test "accepts punycode IDN labels (xn--)" do
      # Internationalized domain names claim ownership via their ASCII-encoded
      # (punycode) form. The label regex is ASCII-only by construction, so
      # `xn--nxasmq6b` (punycode for a real Chinese domain) passes; DNS TXT
      # verification on the wire enforces real ownership regardless.
      assert :ok = ComponentRef.validate_namespace("xn--nxasmq6b.com")
    end

    test "rejects non-ASCII Unicode labels" do
      # Raw Unicode must not slip through — owners of IDN domains use punycode.
      # The ASCII-only publisher label regex makes this regex-safe by
      # construction; this test pins the behavior.
      assert {:error, _} = ComponentRef.validate_namespace("stripe.中国")
    end

    test "rejects Cyrillic homograph labels" do
      # Visual-confusable attack: Cyrillic `с` (U+0441) vs ASCII `c`. The
      # ASCII-only regex rejects Cyrillic outright, which is the right
      # boundary — homograph defense lives in the validator, not in the UI.
      assert {:error, _} = ComponentRef.validate_namespace("stripe.сom")
    end
  end

  describe "validate_namespace/1 — @ always rejected" do
    test "rejects leading @" do
      assert {:error, msg} = ComponentRef.validate_namespace("@alice")
      assert msg =~ "@"
    end

    test "rejects @ in middle" do
      assert {:error, msg} = ComponentRef.validate_namespace("alice@domain")
      assert msg =~ "@"
    end
  end

  describe "parse/1 — three-shape namespaces round-trip" do
    test "personal: r:alice.foo:0.1.0" do
      assert {:ok, %ComponentRef{namespace: "alice", name: "foo", version: "0.1.0"}} =
               ComponentRef.parse("r:alice.foo:0.1.0")
    end

    test "publisher: r:stripe.com.api:0.1.0 — last-dot split separates namespace and name" do
      assert {:ok, %ComponentRef{namespace: "stripe.com", name: "api", version: "0.1.0"}} =
               ComponentRef.parse("r:stripe.com.api:0.1.0")
    end

    test "publisher multi-label: r:api.stripe.com.widget:1.0.0" do
      assert {:ok, %ComponentRef{namespace: "api.stripe.com", name: "widget", version: "1.0.0"}} =
               ComponentRef.parse("r:api.stripe.com.widget:1.0.0")
    end

    test "reserved: r:local.foo:0.1.0" do
      assert {:ok, %ComponentRef{namespace: "local", name: "foo", version: "0.1.0"}} =
               ComponentRef.parse("r:local.foo:0.1.0")
    end

    test "rejects @ in ref" do
      # `@alice.foo` is a personal namespace `@alice` which is invalid.
      # After parse, namespace="@alice" fails validate_namespace.
      assert {:ok, parsed} = ComponentRef.parse("r:@alice.foo:0.1.0")
      assert {:error, msg} = ComponentRef.validate(ComponentRef.to_string(parsed))
      assert msg =~ "@"
    end

    test "version-first-colon does not leak — publisher.name:version parses correctly" do
      # Split on the last colon to preserve the version segment.
      assert {:ok, %ComponentRef{version: "0.1.0-beta.1"}} =
               ComponentRef.parse("r:stripe.com.api:0.1.0-beta.1")
    end
  end

  describe "valid_personal_slug?/1 — the canonical slug rule" do
    test "accepts GitHub-style slugs" do
      assert ComponentRef.valid_personal_slug?("alice")
      assert ComponentRef.valid_personal_slug?("bob-123")
      assert ComponentRef.valid_personal_slug?(String.duplicate("a", 39))
    end

    test "rejects bad shapes, overlength, and non-binaries" do
      refute ComponentRef.valid_personal_slug?("")
      refute ComponentRef.valid_personal_slug?("-alice")
      refute ComponentRef.valid_personal_slug?("alice-")
      refute ComponentRef.valid_personal_slug?("al--ice")
      refute ComponentRef.valid_personal_slug?("Alice")
      refute ComponentRef.valid_personal_slug?(String.duplicate("a", 40))
      refute ComponentRef.valid_personal_slug?(nil)
      refute ComponentRef.valid_personal_slug?(42)
    end

    test "a trailing newline never validates — these anchor \\A..\\z, not ^..$" do
      # PCRE `$` matches just before a final newline, so "alice\n" passed
      # every grammar regex here — and they are the cross-service SSOT
      # called on untrimmed input (namespace corruption defense, scaffold
      # paths).
      refute ComponentRef.valid_personal_slug?("alice\n")
      assert {:error, _} = ComponentRef.validate_name("tool\n")
      assert {:error, _} = ComponentRef.validate_namespace("acme.com\n")
    end

    test "personal_slug_html_pattern/0 stays browser-parsable and unanchored" do
      # The HTML `pattern` attribute anchors implicitly and cannot parse
      # \A/\z; the server regex wraps this same source in them.
      pattern = ComponentRef.personal_slug_html_pattern()
      assert pattern == "[a-z0-9]+(-[a-z0-9]+)*"
      assert Regex.source(ComponentRef.personal_slug_regex()) == "\\A#{pattern}\\z"
    end
  end
end
