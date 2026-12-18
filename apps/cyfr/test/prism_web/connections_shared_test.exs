# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ConnectionsSharedTest do
  @moduledoc """
  What the connections' pages share with every page after them: the Copy
  button and the fold of what few need.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Phoenix.Component, only: [sigil_H: 2]

  alias PrismWeb.CoreComponents

  describe "the Copy button" do
    test "is quiet, copies its text at a press and names what it copies" do
      html =
        render_component(&CoreComponents.copy_button/1,
          text: "https://cyfr.example/hooks/wh_1",
          what: "the address"
        )

      button = html |> LazyHTML.from_fragment() |> LazyHTML.query("button[data-copy]")
      assert String.trim(LazyHTML.text(button)) == "Copy"
      assert LazyHTML.attribute(button, "aria-label") == ["Copy the address"]
      assert LazyHTML.attribute(button, "type") == ["button"]
      [press] = LazyHTML.attribute(button, "phx-click")
      assert press =~ "phx:clipboard"
      assert press =~ "https://cyfr.example/hooks/wh_1"
      refute hd(LazyHTML.attribute(button, "class")) =~ "bg-accent-primary"
    end
  end

  describe "the fold" do
    test "is closed under its word until opened, and keeps how the person left it" do
      assigns = %{}

      html =
        rendered_to_string(~H"""
        <CoreComponents.details_fold id="key-details">
          <code>vlt_1</code>
        </CoreComponents.details_fold>
        <CoreComponents.details_fold id="more" summary="Advanced" open>
          Port
        </CoreComponents.details_fold>
        """)
        |> LazyHTML.from_fragment()

      closed = LazyHTML.query(html, "details#key-details")
      assert closed |> LazyHTML.query("summary") |> LazyHTML.text() |> String.trim() == "Details"
      assert LazyHTML.attribute(closed, "open") == []
      assert hd(LazyHTML.attribute(closed, "phx-mounted")) =~ "ignore_attrs"
      assert LazyHTML.text(closed) =~ "vlt_1"

      open = LazyHTML.query(html, "details#more")
      assert open |> LazyHTML.query("summary") |> LazyHTML.text() |> String.trim() == "Advanced"
      assert LazyHTML.attribute(open, "open") == [""]
    end
  end
end
