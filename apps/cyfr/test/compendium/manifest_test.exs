# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ManifestTest do
  @moduledoc """
  The manifest contract as the Compendium composes it: the shared
  validator (`Prima.Manifest.validate/2`) under the storage layer's
  guest-path predicate and the domain's suggested categories.
  """

  use ExUnit.Case, async: true

  alias Prima.Manifest

  defp validate(manifest), do: Manifest.validate(manifest, &Arca.Storage.valid_guest_path?/1)

  describe "keys that went with the kinds" do
    # A manifest's kind is its blocks', so `type` names nothing; what a
    # reagent offers its callers is its own interface, so `contracts`
    # names nothing; and a reagent's inputs are derived from its types, so
    # `schema` names nothing. Each is refused as unknown.
    test "type, contracts and schema are unknown keys" do
      for {key, value} <- [
            {"type", "reagent"},
            {"contracts", ["model/chat@1"]},
            {"schema", %{"input" => %{}}}
          ] do
        refute key in Manifest.known_keys()

        assert {:error, {:invalid_manifest, [{:unknown_manifest_keys, sentence}]}} =
                 validate(%{key => value})

        assert sentence =~ key
      end
    end
  end

  describe "agent" do
    @valid_agent %{
      "agent" => %{
        "brain" => "r:local.openai",
        "model" => "gpt-5"
      }
    }

    test "an agent block declares the kind agent, and never beside a tincture block" do
      assert :ok = validate(@valid_agent)
      assert "agent" in Manifest.known_keys()
      assert {:ok, "agent"} = Manifest.kind(@valid_agent)

      both = Map.put(@valid_agent, "tincture", %{"entry" => "index.html"})
      assert {:error, {:invalid_manifest, [{:invalid_kind, _}]}} = validate(both)
    end

    test "an agent block holds no policy, and its brain is a reagent's name-level ref" do
      # Whether a tool asks first is no part of what an agent is consented
      # for: its tools are its caps.
      policy = put_in(@valid_agent, ["agent", "policy"], %{"auto" => ["http.get"]})
      assert {:error, {:invalid_manifest, [{:invalid_agent, _}]}} = validate(policy)

      for brain <- ["r:local.openai:2.0.0", "t:local.openai", "local.openai"] do
        named = put_in(@valid_agent, ["agent", "brain"], brain)
        assert {:error, {:invalid_manifest, [{:invalid_agent, _}]}} = validate(named), brain
      end
    end
  end

  describe "categories" do
    test "the domain suggests its category vocabulary" do
      names = Enum.map(Compendium.Manifest.known_categories(), & &1.name)
      assert "utilities" in names
      assert names == Enum.uniq(names)
    end
  end
end
