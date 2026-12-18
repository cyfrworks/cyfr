# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.VaultKeyTest do
  @moduledoc "The one builder of a one-value key's `vault.create` arguments."
  use ExUnit.Case, async: true

  alias PrismWeb.VaultKey

  describe "a key of one value" do
    test "is an API key of one field, attached to requests for its hosts over https and handed to no reagent" do
      assert VaultKey.create_args(%{name: " My xAI key ", value: "sk-1", hosts: "API.x.ai"}) == %{
               "name" => "My xAI key",
               "kind" => "api_key",
               "fields" => %{"API_KEY" => "sk-1"},
               "destination" => %{"hosts" => ["api.x.ai"], "scheme" => "https"},
               "disclose" => false
             }
    end

    test "takes its hosts as words or as a list, its field's name and its provider when given" do
      args =
        VaultKey.create_args(%{
          name: "OpenAI",
          value: "sk-2",
          hosts: "api.openai.com, Files.OpenAI.com",
          field: "OPENAI_API_KEY",
          provider_hint: " openai "
        })

      assert args["fields"] == %{"OPENAI_API_KEY" => "sk-2"}
      assert args["destination"]["hosts"] == ["api.openai.com", "files.openai.com"]
      assert args["provider_hint"] == "openai"

      listed = VaultKey.create_args(%{name: "n", value: "v", hosts: ["A.example"], field: " "})
      assert listed["destination"]["hosts"] == ["a.example"]
      assert listed["fields"] == %{VaultKey.default_field() => "v"}
      refute Map.has_key?(listed, "provider_hint")
    end

    test "takes the value without the spaces and line ends a paste brings around it, and keeps those inside it" do
      args = VaultKey.create_args(%{name: "n", value: "  sk-1 with space\n", hosts: "a.example"})
      assert args["fields"] == %{"API_KEY" => "sk-1 with space"}
    end

    test "a credential's name is what was typed without the spaces and line ends around it, for every page" do
      assert VaultKey.name(" work \n") == "work"
      assert VaultKey.name("my work key") == "my work key"
      assert VaultKey.name("   ") == ""

      assert VaultKey.create_args(%{name: " work ", value: "v", hosts: "a.example"})["name"] ==
               VaultKey.name(" work ")
    end

    test "checks nothing: the vault refuses" do
      args = VaultKey.create_args(%{name: "", value: "   ", hosts: ""})
      assert args["name"] == ""
      assert args["fields"] == %{"API_KEY" => ""}
      assert args["destination"]["hosts"] == []
    end
  end
end
