# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.EntryRowTest do
  use ExUnit.Case, async: true

  alias Prima.EntryRow

  doctest Prima.EntryRow

  test "a row is read by its atom keys alone" do
    row = %{kind: "r", publisher: nil, name: "files"}
    assert EntryRow.node_key(row) == "r:local.files"

    decoded = %{"kind" => "r", "publisher" => nil, "name" => "files"}
    refute EntryRow.node_key(decoded) == "r:local.files"
  end

  test "the semver-latest row wins, inserted_at breaking a tie" do
    early = ~U[2026-10-01 00:00:00Z]
    late = ~U[2026-10-02 00:00:00Z]

    rows = [
      %{version: "1.2.0", inserted_at: early},
      %{version: "1.10.0", inserted_at: early},
      %{version: "1.10.0", inserted_at: late, tag: :latest}
    ]

    assert %{version: "1.10.0", tag: :latest} = EntryRow.latest_of(rows)
    assert EntryRow.latest_of([]) == nil
  end
end
