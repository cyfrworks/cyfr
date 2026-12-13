# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.NamespaceTest do
  use ExUnit.Case, async: false

  alias Compendium.Registry.CredentialStore
  alias Sanctum.Namespace

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp person(namespace \\ nil) do
    n = System.unique_integer([:positive])
    id = "github|https://github.com|ns-#{n}"

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: id,
        provider: "github",
        email: "ns#{n}@example.com",
        verified: true
      })

    if is_binary(namespace) do
      # Written straight to the row: the rule is re-checked on read.
      {:ok, _} =
        Arca.Schemas.User
        |> Arca.Repo.get!(user.id)
        |> Ecto.Changeset.change(namespace: namespace)
        |> Arca.Repo.update()
    end

    user.id
  end

  describe "lookup/2" do
    test "returns nil for nil / empty / non-binary input" do
      assert Namespace.lookup(instance(), nil) == nil
      assert Namespace.lookup(instance(), "") == nil
      assert Namespace.lookup(instance(), 123) == nil
      assert Namespace.lookup(instance(), :atom) == nil
    end

    test "returns nil for an unknown person and for one whose row records no namespace" do
      unknown = "github|https://github.com|nobody-#{System.unique_integer()}"
      assert Namespace.lookup(instance(), unknown) == nil

      assert Namespace.lookup(instance(), person()) == nil
    end

    test "returns the slug the users row records — push tokens are not consulted" do
      user_id = person("alice")
      assert Namespace.lookup(instance(), user_id) == "alice"

      # A push-token row under another slug changes nothing: identity is the
      # users row, tokens are for pushing.
      registry = Compendium.RegistryHost.canonical_host()

      person =
        Sanctum.Context.build(
          instance: instance(),
          user_id: user_id,
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      :ok =
        CredentialStore.put_push_token(person, registry, "stripe.com", "cyfr_pt_pub", "member")

      Namespace.invalidate(instance(), user_id)
      assert Namespace.lookup(instance(), user_id) == "alice"

      # And losing every token loses nothing.
      Sanctum.TestContext.drop_registry_credential!(person, registry, "stripe.com")
      Namespace.invalidate(instance(), user_id)
      assert Namespace.lookup(instance(), user_id) == "alice"
    end

    test "rejects a recorded slug that does not satisfy the personal-slug rule (defense-in-depth)" do
      for bad <- ["../../etc-passwd", "Alice", "_system", "foo_bar", "-leading", "trailing-"] do
        assert Namespace.lookup(instance(), person(bad)) == nil,
               "expected lookup to reject malformed slug #{inspect(bad)}"
      end
    end
  end

  describe "lookup_status/2 (transient store error vs unclaimed)" do
    test ":not_claimed for an unknown person, a row without a namespace, and bad input" do
      unknown = "github|https://github.com|none-#{System.unique_integer()}"
      assert Namespace.lookup_status(instance(), unknown) == :not_claimed

      assert Namespace.lookup_status(instance(), person()) == :not_claimed
      assert Namespace.lookup_status(instance(), nil) == :not_claimed
      assert Namespace.lookup_status(instance(), "") == :not_claimed
      assert Namespace.lookup_status(instance(), 123) == :not_claimed
    end

    test "{:ok, slug} when the row records one" do
      assert {:ok, "bob"} = Namespace.lookup_status(instance(), person("bob"))
    end

    # The third outcome — {:error, reason} for a store that cannot answer
    # (distinct from :not_claimed) — cannot be induced under this module's
    # shared sandbox.
  end
end
