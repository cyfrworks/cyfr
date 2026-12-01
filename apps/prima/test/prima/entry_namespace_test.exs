# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.EntryNamespaceTest do
  use ExUnit.Case, async: true

  alias Prima.EntryNamespace

  doctest Prima.EntryNamespace

  test "only the local publisher's units take a write" do
    assert :ok = EntryNamespace.require_local_guest_write("local")
    assert :ok = EntryNamespace.require_local_guest_write(nil)

    for publisher <- ["acme", "cyfr", "Local-ish"] do
      assert {:error, :not_local_namespace} =
               EntryNamespace.require_local_guest_write(publisher)
    end
  end

  test "the refusal names the publisher and the fork path" do
    assert EntryNamespace.message(:not_local_namespace, "acme") ==
             "Entries under 'acme/' are pulled from the registry and " <>
               "never modified in place — fork into local/ to make changes."
  end
end
