# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.VocabularyTest do
  @moduledoc """
  The vocabulary rule's one exception: with one mode every person reads
  the Developer group's page names in Settings' list, and the rule passes
  the list's one entry Registry. It is exact: no other entry of the list,
  and nothing a page says, is passed with it.
  """

  use ExUnit.Case, async: true

  import PrismWeb.Vocabulary, only: [refute_vocabulary: 1]

  defp list(entries) do
    links =
      Enum.map_join(entries, fn {key, label} -> ~s(<a id="settings-icon-#{key}">#{label}</a>) end)

    ~s(<nav id="settings-list">#{links}</nav><p>Your keys are kept here.</p>)
  end

  test "the list's entry Registry is passed" do
    refute_vocabulary(list([{"vault", "Vault"}, {"registry", "Registry"}]))
  end

  test "a kept word in any other entry of the list is still refused" do
    assert_raise ExUnit.AssertionError, ~r/the page says \["Kits"\]/, fn ->
      refute_vocabulary(list([{"registry", "Registry"}, {"kits", "Kits"}]))
    end

    assert_raise ExUnit.AssertionError, ~r/the page says \["Registry"\]/, fn ->
      refute_vocabulary(list([{"vault", "Registry"}]))
    end
  end

  test "the word on the page itself is still refused, beside the list" do
    assert_raise ExUnit.AssertionError, ~r/the page says \["registry"\]/, fn ->
      refute_vocabulary(list([{"registry", "Registry"}]) <> "<p>Ask the registry.</p>")
    end
  end
end
