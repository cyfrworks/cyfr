# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.NoBrowserBoxTest do
  @moduledoc """
  No page of the console asks its person a yes or no in the browser's own
  box: a page's yes or no is the system layer's card
  (`PrismWeb.SystemLayer.ask/3`). The console's pages and components are
  read for LiveView's `data-confirm`, and its scripts for the browser's
  `confirm(`.
  """

  use ExUnit.Case, async: true

  defp root, do: Path.expand("../../../..", __DIR__)

  defp pages, do: Path.wildcard(Path.join(root(), "apps/cyfr/lib/**/*.{ex,heex}"))
  defp scripts, do: Path.wildcard(Path.join(root(), "apps/cyfr/assets/js/**/*.js"))

  defp page_box?(text), do: String.contains?(text, "data-confirm")
  defp script_box?(text), do: Regex.match?(~r/(?<![\w.$])(window\.)?confirm\s*\(/, text)

  defp asking(paths, box?),
    do: for(path <- paths, box?.(File.read!(path)), do: Path.relative_to(path, root()))

  test "no page or script of the console asks a yes or no in the browser's own box" do
    # The positive control: each form is found where it is planted, and
    # the scan reads the pages and scripts that drew the boxes before.
    assert page_box?(~s(<.button phx-click="delete" data-confirm="Delete it?">))
    assert script_box?(~s|if (window.confirm("Delete it?")) go()|)
    assert script_box?(~s|if (confirm("Delete it?")) go()|)
    refute script_box?(~s|layer.confirm(prompt)|)
    assert Path.join(root(), "apps/cyfr/lib/prism_web/live/files_live.ex") in pages()
    assert Path.join(root(), "apps/cyfr/assets/js/app.js") in scripts()

    assert asking(pages(), &page_box?/1) == []
    assert asking(scripts(), &script_box?/1) == []
  end
end
