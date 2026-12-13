# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SheetTest do
  # Review 1143 round two (7): a sheet holds the keyboard. It is a dialog
  # the browser shows modal (the Sheet hook), so it stands over the shell's
  # bars with everything behind it inert; Tab is kept inside it; its Escape
  # is its own root's; and it stands clear of both bars, a wide sheet too.
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  defp sheet(size) do
    assigns = %{size: size}

    ~H"""
    <PrismWeb.CoreComponents.modal
      id="a-sheet"
      show
      size={@size}
      on_cancel={Phoenix.LiveView.JS.push("close")}
    >
      <button type="button">Submit</button>
    </PrismWeb.CoreComponents.modal>
    """
    |> rendered_to_string()
    |> LazyHTML.from_fragment()
  end

  test "a sheet is a dialog shown modal that keeps Tab inside it and answers its own Escape" do
    for size <- ~w(default wide) do
      html = sheet(size)
      root = LazyHTML.query(html, "dialog#a-sheet")

      assert LazyHTML.attribute(root, "phx-hook") == ["Sheet"], size
      # Its Escape is the dialog's cancel, which the hook answers with the
      # sheet's own cancel; no key binding waits on a root never focused.
      assert LazyHTML.attribute(root, "data-cancel") == [~s([["push",{"event":"close"}]])], size
      assert LazyHTML.attribute(root, "phx-keydown") == [], size

      wrap = LazyHTML.query(html, ~s(dialog#a-sheet [phx-hook="Phoenix.FocusWrap"]))
      assert Enum.count(wrap) == 1, size
      assert Enum.count(LazyHTML.query(wrap, "[data-sheet] button")) == 1, size
    end
  end

  test "a sheet stands clear of both bars, a wide one too" do
    for size <- ~w(default wide) do
      html = sheet(size)
      [class] = html |> LazyHTML.query("dialog#a-sheet") |> LazyHTML.attribute("class")
      assert class =~ "pt-16", size
      assert class =~ "pb-[calc(var(--canvas-shelf-height)+1rem)]", size

      [sheet_class] = html |> LazyHTML.query("[data-sheet]") |> LazyHTML.attribute("class")
      refute sheet_class =~ ~r/max-h-\[80vh\]/, size
      assert sheet_class =~ ~r/max-h-full|max-h-\[min\(80vh,100%\)\]/, size
    end
  end
end
