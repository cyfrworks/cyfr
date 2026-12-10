# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Compendium.OCILocalNamespaceTest do
  # The filesystem-registration exemption depends on ingress, never the publisher string.
  use ExUnit.Case, async: false

  alias Compendium.OCI

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  # Every spelling resolves to the `local` namespace. The first skips the
  # entry tool's friendly check because it contains a "/"; the others
  # additionally name the canonical registry host, one for each kind.
  defp refused do
    host = Compendium.RegistryHost.canonical_host()

    [
      "local/r/sneaky:1.0.0",
      "#{host}/local/r/sneaky:1.0.0",
      "#{host}/local/t/sneaky:0.1.0"
    ]
  end

  describe "pull refusal" do
    test "every local-namespace ref is refused", %{ctx: ctx} do
      for ref <- refused() do
        assert {:error, message} = OCI.Client.pull(ctx, ref)

        assert message =~ "local namespace",
               "#{ref} was not refused for its namespace: #{inspect(message)}"
      end
    end

    test "the refusal precedes any network I/O", %{ctx: ctx} do
      # A registry host that cannot resolve: if the pull reached the network
      # it would fail with a transport error instead. Refusing first is the
      # point — a rejected namespace must cost nothing and must not depend
      # on what a remote registry says.
      assert {:error, message} =
               OCI.Client.pull(
                 ctx,
                 "#{Compendium.RegistryHost.canonical_host()}/local/r/sneaky:1.0.0"
               )

      assert message =~ "local namespace"
      refute message =~ "Failed"
      refute message =~ "connect"
    end

    test "a non-local namespace is not caught by the gate" do
      # Pure check on the same predicate the gate applies — no network.
      {:ok, ref} =
        OCI.Reference.parse(
          "#{Compendium.RegistryHost.canonical_host()}/moonmoon69/r/thing:1.0.0"
        )

      {:ok, entry_ref} = OCI.Reference.to_entry_ref(ref)

      assert entry_ref.namespace == "moonmoon69"
      refute Compendium.EntryPath.local_publisher?(entry_ref.namespace)
    end

    test "every refused spelling really does resolve to the local namespace" do
      for spelling <- refused() do
        {:ok, ref} = OCI.Reference.parse(spelling)
        {:ok, entry_ref} = OCI.Reference.to_entry_ref(ref)

        assert entry_ref.namespace == "local",
               "#{spelling} did not resolve to the local namespace — the gate would be moot"
      end
    end
  end

  describe "the entry tool's early check" do
    test "refuses a bare local ref with an actionable message", %{ctx: ctx} do
      assert {:error, message} =
               Compendium.Providers.Entry.handle(ctx, %{
                 "action" => "pull",
                 "reference" => "r:local.thing:1.0.0"
               })

      assert message =~ "not a version the server ships"
      assert message =~ "a local entry comes from your tree, never pulled"
      refute message =~ "register"
    end
  end

  describe "local_publisher?/1" do
    test "is the single source of truth for the namespace distinction" do
      assert Compendium.EntryPath.local_publisher?("local")
      # An absent publisher normalizes to local — so it is local, and a pull
      # naming no publisher must not slip through as "not local".
      assert Compendium.EntryPath.local_publisher?(nil)
      assert Compendium.EntryPath.local_publisher?("")
      refute Compendium.EntryPath.local_publisher?("moonmoon69")
      refute Compendium.EntryPath.local_publisher?("Local")
    end
  end
end
