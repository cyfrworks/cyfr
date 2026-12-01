# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ManifestNeedsCapsTest do
  # The registration block below runs the sandbox in shared mode and points
  # the storage roots at its own directory — both are global, so this module
  # cannot run beside others.
  use ExUnit.Case, async: false

  alias Prima.Manifest.Needs

  # The caps grammar under the storage layer's guest-path predicate — the
  # composition every write boundary validates with.
  defmodule Caps do
    @moduledoc false
    def validate(manifest),
      do: Prima.Manifest.Caps.validate(manifest, &Arca.Storage.valid_guest_path?/1)

    def from_manifest(manifest),
      do: Prima.Manifest.Caps.from_manifest(manifest, &Arca.Storage.valid_guest_path?/1)
  end

  # The one validator as a write boundary runs it, its first failure
  # unwrapped.
  defmodule Manifest do
    @moduledoc false
    def validate(manifest) do
      case Prima.Manifest.validate(manifest, &Arca.Storage.valid_guest_path?/1) do
        :ok -> :ok
        {:error, {:invalid_manifest, [failure]}} -> {:error, failure}
      end
    end
  end

  @good_needs %{
    "needs" => %{
      "api_key" => %{
        "type" => "api_key:anthropic.com",
        "reason" => "to call the Anthropic API with your key",
        "fields" => ["ANTHROPIC_API_KEY"],
        "required" => true,
        "hosts" => ["api.anthropic.com"]
      },
      "google" => %{
        "type" => "oauth:google",
        "reason" => "to read your Gmail inbox",
        "scopes" => ["https://www.googleapis.com/auth/gmail.readonly"],
        "hosts" => ["gmail.googleapis.com"]
      }
    }
  }

  @good_caps %{
    "caps" => %{
      "egress" => %{
        "domains" => ["api.anthropic.com", "gmail.googleapis.com"],
        "methods" => ["GET", "POST"],
        "schemes" => ["https"],
        "private_ips" => []
      },
      "storage" => %{"paths" => ["data/"], "actions" => ["read", "write"]},
      "tools" => ["execution.run", "entry.*"],
      "limits" => %{
        "timeout" => "3m",
        "max_memory_bytes" => 67_108_864,
        "rate_limit" => %{"requests" => 100, "window" => "1m"}
      }
    }
  }

  describe "Needs.validate/1" do
    test "absent, nil, and well-formed all pass" do
      assert :ok = Needs.validate(nil)
      assert :ok = Needs.validate(%{"name" => "x"})
      assert :ok = Needs.validate(@good_needs)
    end

    test "the name is the slot key, so the edge-key grammar constrains it" do
      for bad <- ["@ingress", "has|pipe", "Upper", "", "0start", String.duplicate("a", 33)] do
        manifest = %{
          "needs" => %{bad => %{"type" => "api_key:x.com", "reason" => "r", "hosts" => ["x.com"]}}
        }

        assert {:error, {:invalid_needs, {:invalid_name, ^bad}}} = Needs.validate(manifest)
      end
    end

    test "type must be kind:qualifier over the closed kind set" do
      for bad <- ["api_key", "wrench:acme.com", "oauth:", ":acme", 7, nil] do
        manifest = %{"needs" => %{"n" => %{"type" => bad, "reason" => "r"}}}
        assert {:error, {:invalid_needs, {:invalid_type, "n", _}}} = Needs.validate(manifest)
      end

      # A credential need names its hosts; a reagent-typed one takes none.
      for {good, extra} <- [
            {"api_key:anthropic.com", %{"hosts" => ["api.anthropic.com"]}},
            {"oauth:google", %{"hosts" => ["gmail.googleapis.com"]}},
            {"bundle:supabase.com", %{"hosts" => ["*.supabase.co"]}},
            {"reagent:db", %{}}
          ] do
        manifest = %{"needs" => %{"n" => Map.merge(%{"type" => good, "reason" => "r"}, extra)}}
        assert :ok = Needs.validate(manifest)
      end
    end

    test "reason is required prose — the operator sees it instead of key names" do
      for bad <- [nil, "", "   "] do
        manifest = %{
          "needs" => %{"n" => %{"type" => "api_key:x.com", "reason" => bad, "hosts" => ["x.com"]}}
        }

        assert {:error, {:invalid_needs, {:reason_required, "n"}}} = Needs.validate(manifest)
      end
    end

    test "scopes only make sense on oauth kinds" do
      manifest = %{
        "needs" => %{
          "n" => %{
            "type" => "api_key:x.com",
            "reason" => "r",
            "scopes" => ["a"],
            "hosts" => ["x.com"]
          }
        }
      }

      assert {:error, {:invalid_needs, {:scopes_on_non_oauth, "n"}}} = Needs.validate(manifest)
    end

    test "unknown keys are rejected" do
      manifest = %{
        "needs" => %{
          "n" => %{
            "type" => "api_key:x.com",
            "reason" => "r",
            "hosts" => ["x.com"],
            "secret_name" => "LEAK"
          }
        }
      }

      assert {:error, {:invalid_needs, {:unknown_keys, "n", ["secret_name"]}}} =
               Needs.validate(manifest)
    end

    test "from_manifest normalizes into sorted rows" do
      assert [api_key, google] = Needs.from_manifest(@good_needs)
      assert api_key.name == "api_key"
      assert api_key.kind == "api_key"
      assert api_key.qualifier == "anthropic.com"
      assert api_key.fields == ["ANTHROPIC_API_KEY"]
      assert api_key.required
      assert google.kind == "oauth"
      assert google.scopes == ["https://www.googleapis.com/auth/gmail.readonly"]
      assert Needs.from_manifest(%{"name" => "x"}) == nil
    end
  end

  describe "Caps.validate/1" do
    test "absent, nil, and well-formed all pass" do
      assert :ok = Caps.validate(nil)
      assert :ok = Caps.validate(%{"name" => "x"})
      assert :ok = Caps.validate(@good_caps)
    end

    test "unknown keys are rejected at every level" do
      assert {:error, {:invalid_caps, {:unknown_keys, :caps, ["policy"]}}} =
               Caps.validate(%{"caps" => %{"policy" => %{}}})

      assert {:error, {:invalid_caps, {:unknown_keys, :egress, ["ports"]}}} =
               Caps.validate(%{"caps" => %{"egress" => %{"ports" => [80]}}})

      assert {:error, {:invalid_caps, {:unknown_keys, :limits, ["cpu"]}}} =
               Caps.validate(%{"caps" => %{"limits" => %{"cpu" => 2}}})
    end

    test "tools speak the ToolPattern grammar" do
      assert {:error, {:invalid_caps, {:invalid_tool_pattern, "read*"}}} =
               Caps.validate(%{"caps" => %{"tools" => ["read*"]}})

      assert :ok = Caps.validate(%{"caps" => %{"tools" => ["*"]}})
    end

    test "storage paths speak the guest vocabulary — out-of-scope grants fail at parse" do
      assert :ok = Caps.validate(%{"caps" => %{"storage" => %{"paths" => ["data/"]}}})

      assert :ok =
               Caps.validate(%{
                 "caps" => %{"storage" => %{"paths" => ["data/notes", "entries/", "*"]}}
               })

      # A grant no runtime would honor — the host scopes are not guest
      # vocabulary — is refused here, not three layers later at dispatch.
      assert {:error, {:invalid_caps, {:invalid_storage_path, "aqua/"}}} =
               Caps.validate(%{"caps" => %{"storage" => %{"paths" => ["data/", "aqua/"]}}})

      assert {:error, {:invalid_caps, {:invalid_storage_path, "threads/"}}} =
               Caps.validate(%{"caps" => %{"storage" => %{"paths" => ["threads/"]}}})

      assert {:error, {:invalid_caps, {:invalid_storage_path, "guest/"}}} =
               Caps.validate(%{"caps" => %{"storage" => %{"paths" => ["guest/"]}}})
    end

    test "limits carry the Prima.Limits vocabulary with strict durations" do
      assert {:error, {:invalid_caps, {:invalid_limit, "timeout", "5min"}}} =
               Caps.validate(%{"caps" => %{"limits" => %{"timeout" => "5min"}}})

      assert {:error, {:invalid_caps, {:invalid_limit, "max_memory_bytes", "lots"}}} =
               Caps.validate(%{"caps" => %{"limits" => %{"max_memory_bytes" => "lots"}}})

      assert {:error, {:invalid_caps, {:invalid_limit, "rate_limit", _}}} =
               Caps.validate(%{"caps" => %{"limits" => %{"rate_limit" => %{"requests" => 5}}}})
    end

    test "from_manifest sorts and dedupes string sets and atomizes limits" do
      caps =
        Caps.from_manifest(%{
          "caps" => %{
            "egress" => %{"domains" => ["b.example", "a.example", "b.example"]},
            "limits" => %{"timeout" => "3m", "rate_limit" => %{"requests" => 9, "window" => "1m"}}
          }
        })

      assert caps.egress.domains == ["a.example", "b.example"]
      assert caps.egress.schemes == []
      assert caps.storage.paths == []
      assert caps.limits == %{timeout: "3m", rate_limit: %{requests: 9, window: "1m"}}
      assert Caps.from_manifest(%{"name" => "x"}) == nil
    end
  end

  describe "release digest coverage" do
    test "a caps or needs edit changes the release digest" do
      {:ok, bare} = Compendium.ReleaseDigest.compute("sha256:abc", %{"name" => "x"})
      {:ok, with_caps} = Compendium.ReleaseDigest.compute("sha256:abc", @good_caps)
      {:ok, with_needs} = Compendium.ReleaseDigest.compute("sha256:abc", @good_needs)

      assert bare != with_caps
      assert bare != with_needs
      assert with_caps != with_needs
    end
  end

  describe "registration refuses malformed blocks" do
    setup tags do
      Arca.Cache.init()
      Cyfr.Test.Sandbox.setup!(tags)

      test_path = Path.join(System.tmp_dir!(), "needs_caps_#{:rand.uniform(1_000_000)}")
      original = Application.get_env(:arca, :base_path)
      Application.put_env(:arca, :base_path, test_path)

      on_exit(fn ->
        File.rm_rf!(test_path)

        if original,
          do: Application.put_env(:arca, :base_path, original),
          else: Application.delete_env(:arca, :base_path)
      end)

      wasm = Cyfr.Test.Guests.wasm(:reagent)
      {:ok, ctx: Sanctum.TestContext.local(), wasm: wasm}
    end

    test "publish_bytes refuses a malformed needs block", %{ctx: ctx, wasm: wasm} do
      manifest =
        Jason.encode!(%{
          "name" => "bad-needs",
          "version" => "1.0.0",
          "needs" => %{
            "@ingress" => %{"type" => "api_key:x.com", "reason" => "r", "hosts" => ["x.com"]}
          }
        })

      assert {:error, {:invalid_manifest, [{:invalid_needs, _}]}} =
               Compendium.Registry.publish_bytes(ctx, wasm, %{
                 name: "bad-needs",
                 version: "1.0.0",
                 manifest: manifest
               })
    end

    test "publish_bytes refuses a manifest whose caps hold flows, in words naming the key",
         %{ctx: ctx, wasm: wasm} do
      manifest =
        Jason.encode!(%{
          "name" => "caps-flows",
          "version" => "1.0.0",
          "caps" => %{"flows" => %{"outside" => ["api.example.com"]}}
        })

      assert {:error, reason} =
               Compendium.Registry.publish_bytes(ctx, wasm, %{
                 name: "caps-flows",
                 version: "1.0.0",
                 manifest: manifest
               })

      assert reason == {:invalid_manifest, [{:invalid_caps, {:unknown_keys, :caps, ["flows"]}}]}

      assert %Prima.Refusal{
               class: :invalid_argument,
               message:
                 "The manifest is refused: caps has no key flows; its keys are egress, storage, tools, limits."
             } = Sanctum.Refusals.classify(reason)
    end

    test "publish_bytes refuses a manifest with an unknown top-level key", %{ctx: ctx, wasm: wasm} do
      manifest =
        Jason.encode!(%{
          "name" => "unknown-key",
          "version" => "1.0.0",
          "setup" => %{"policy" => %{"allowed_domains" => ["a.example"]}}
        })

      assert {:error, {:invalid_manifest, [{:unknown_manifest_keys, msg}]}} =
               Compendium.Registry.publish_bytes(ctx, wasm, %{
                 name: "unknown-key",
                 version: "1.0.0",
                 manifest: manifest
               })

      assert msg =~ "setup is no manifest key"
    end

    test "publish_bytes accepts well-formed needs and caps", %{ctx: ctx, wasm: wasm} do
      manifest =
        Jason.encode!(
          Map.merge(
            %{"name" => "good-blocks", "version" => "1.0.0"},
            Map.merge(@good_needs, @good_caps)
          )
        )

      assert {:ok, entry} =
               Compendium.Registry.publish_bytes(
                 ctx,
                 wasm,
                 %{name: "good-blocks", version: "1.0.0", manifest: manifest},
                 unit_files: Cyfr.Test.Guests.unit_files(:reagent)
               )

      assert is_binary(entry.release_digest)
    end
  end

  describe "the limits roster stays bound to Prima.Limits" do
    test "the limit keys Caps admits are exactly the fields Limits clamps" do
      # Caps holds a string-keyed copy (the manifest is JSON; Caps is
      # Apache, Limits is FSL) — this pin is what makes the copy safe. A
      # new clamped limit must be admitted at publish, or manifests
      # declaring it are refused while every downstream reader accepts it;
      # a key Caps admits that Limits does not clamp is accepted at publish
      # and raises when the manifest is derived (`limit_key/1`). Caps
      # exposes no roster, so the admitted set is read from the one place
      # it is spelled: the `only_keys/3` call `validate_limits/1` makes.
      assert Enum.sort(caps_limit_keys()) ==
               Prima.Limits.fields() |> Enum.map(&Atom.to_string/1) |> Enum.sort()
    end

    test "Caps admits every field Limits clamps, and refuses a field it does not" do
      # Each field is asked of Caps itself, under each value form a limit
      # takes.
      forms = [1, "30s", %{"requests" => 1, "window" => "1m"}]

      for field <- Prima.Limits.fields() do
        key = Atom.to_string(field)

        assert Enum.any?(forms, fn value ->
                 Caps.validate(%{"caps" => %{"limits" => %{key => value}}}) == :ok
               end),
               "Caps refuses the clamped limit #{key} under every value form"
      end

      assert {:error, {:invalid_caps, {:unknown_keys, :limits, ["max_disk_bytes"]}}} =
               Caps.validate(%{"caps" => %{"limits" => %{"max_disk_bytes" => 1}}})
    end

    test "one duration grammar: unit-suffixed and bare integer seconds both parse" do
      # Match duration parsing at publish and runtime, including rejection of trailing newlines.
      for {value, ok?} <- [
            {"30s", true},
            {"500ms", true},
            {"5m", true},
            {"1h", true},
            {"30", true},
            {"30s\n", false},
            {"", false},
            {"abc", false}
          ] do
        manifest = %{
          "caps" => %{"limits" => %{"timeout" => value}}
        }

        result = Caps.validate(manifest)

        limits_ok? = match?({:ok, _}, Prima.Limits.parse_duration(value))

        assert result == :ok == ok?,
               "Caps disagrees on #{inspect(value)}: got #{inspect(result)}"

        assert limits_ok? == ok?,
               "Limits disagrees on #{inspect(value)}: parse_duration says #{limits_ok?}"
      end
    end
  end

  describe "tincture and dependencies blocks refuse at the one validator" do
    test "a non-map tincture block refuses instead of raising at the CSP builder" do
      assert {:error, {:invalid_tincture, _}} = Manifest.validate(%{"tincture" => "oops"})
    end

    test "connect entries are held to the CSP domain grammar at publish" do
      good = %{"tincture" => %{"connect" => ["api.example.com", "*.example.org"]}}
      assert :ok = Manifest.validate(good)

      # Each refused entry is named in quotes, a newline as a question mark.
      for {bad, named} <- [
            {"*", ~s("*")},
            {"https://x.com", ~s("https://x.com")},
            {"1.2.3.4", ~s("1.2.3.4")},
            {"x.com/path", ~s("x.com/path")},
            {"x.com:8080", ~s("x.com:8080")},
            {"evil.com\n", ~s("evil.com?")}
          ] do
        assert {:error, {:invalid_tincture, msg}} =
                 Manifest.validate(%{"tincture" => %{"connect" => [bad]}}),
               "#{inspect(bad)} must refuse"

        assert msg ==
                 "tincture.connect names #{named}; each entry is a bare domain such as " <>
                   "api.example.com or *.example.com, with no scheme, port, path, IP address " <>
                   "or bare wildcard"
      end
    end

    test "static deps must be ref strings or ref objects; dynamic stays a descriptor" do
      assert :ok =
               Manifest.validate(%{
                 "dependencies" => %{
                   "static" => ["r:local.files", %{"ref" => "t:local.http"}],
                   "dynamic" => %{"discovery" => "entry.search"}
                 }
               })

      assert {:error, {:invalid_dependencies, _}} =
               Manifest.validate(%{"dependencies" => %{"static" => [%{"nope" => true}]}})

      # A ref the activation cannot name is refused at the write, in the
      # parse's own sentence.
      assert {:error,
              {:invalid_dependencies, "dependencies.static entry 1 names \"x:local.files\"" <> _}} =
               Manifest.validate(%{"dependencies" => %{"static" => ["x:local.files"]}})

      assert {:error, {:invalid_dependencies, _}} =
               Manifest.validate(%{"dependencies" => %{"static" => "x:local.files"}})

      assert {:error, {:invalid_dependencies, _}} =
               Manifest.validate(%{"dependencies" => ["x:local.files"]})
    end
  end

  @caps_source Path.expand("../../../prima/lib/prima/manifest/caps.ex", __DIR__)

  # The limit keys `Prima.Manifest.Caps.validate_limits/1` admits, read from
  # its `only_keys(limits, keys, :limits)` call with each module attribute
  # it names resolved from the source's own definition.
  defp caps_limit_keys do
    ast = Prima.Test.SourceTree.quoted(@caps_source)

    {_ast, attributes} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [{:sigil_w, _, [{:<<>>, _, [words]}, []]}]}]} = node, acc ->
          {node, Map.put(acc, name, String.split(words))}

        node, acc ->
          {node, acc}
      end)

    {_ast, keys} =
      Macro.prewalk(ast, [], fn
        {:only_keys, _, [_limits, expression, :limits]} = node, acc ->
          {node, [resolve_keys(expression, attributes) | acc]}

        node, acc ->
          {node, acc}
      end)

    assert [admitted] = keys, "Caps' source no longer names its limit keys in one only_keys call"
    admitted
  end

  defp resolve_keys({:++, _, [left, right]}, attributes),
    do: resolve_keys(left, attributes) ++ resolve_keys(right, attributes)

  defp resolve_keys({:@, _, [{name, _, nil}]}, attributes), do: Map.fetch!(attributes, name)

  defp resolve_keys(list, _attributes) when is_list(list) do
    assert Enum.all?(list, &is_binary/1)
    list
  end
end
