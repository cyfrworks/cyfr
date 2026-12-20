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

  describe "a tick-box row" do
    test "ties its label to the box, and its refusal stands under the label in place of the help" do
      assigns = %{refusal: nil}

      row = fn assigns ->
        ~H"""
        <CoreComponents.tick_field
          label="Let reagents read it"
          for="reads"
          hint="Off unless you say."
          refusal={@refusal}
        >
          <input id="reads" type="checkbox" name="reads" />
        </CoreComponents.tick_field>
        """
      end

      plain = assigns |> row.() |> rendered_to_string() |> LazyHTML.from_fragment()

      assert plain |> LazyHTML.query(~s(label[for="reads"])) |> LazyHTML.text() ==
               "Let reagents read it"

      assert plain |> LazyHTML.query(~s(input#reads[type="checkbox"])) |> Enum.count() == 1
      assert LazyHTML.text(plain) =~ "Off unless you say."
      assert plain |> LazyHTML.query("#reads-refusal") |> Enum.count() == 0

      refused =
        %{refusal: "Not for this kind."}
        |> row.()
        |> rendered_to_string()
        |> LazyHTML.from_fragment()

      assert refused |> LazyHTML.query(~s(#reads-refusal[role="alert"])) |> LazyHTML.text() =~
               "Not for this kind."

      refute LazyHTML.text(refused) =~ "Off unless you say."
    end
  end

  describe "the Copy button" do
    test "is quiet, copies its text at a press and names what it copies" do
      html =
        render_component(&CoreComponents.copy_button/1,
          text: "https://cyfr.example/hooks/wh_1",
          what: "the address"
        )

      button = html |> LazyHTML.from_fragment() |> LazyHTML.query("button[data-copy]")
      assert String.trim(LazyHTML.text(button)) == "Copy"

      # What the browser's answer is written into: the words, and a status
      # a reader hears, empty until a press.
      assert button |> LazyHTML.query("[data-copy-label]") |> LazyHTML.text() == "Copy"
      said = LazyHTML.query(button, ~s([data-copy-said][role="status"][aria-live="polite"]))
      assert LazyHTML.text(said) == ""
      assert hd(LazyHTML.attribute(button, "phx-mounted")) =~ "data-copied"
      assert LazyHTML.attribute(button, "aria-label") == ["Copy the address"]
      assert LazyHTML.attribute(button, "type") == ["button"]
      [press] = LazyHTML.attribute(button, "phx-click")
      assert press =~ "phx:clipboard"
      assert press =~ "https://cyfr.example/hooks/wh_1"
      refute hd(LazyHTML.attribute(button, "class")) =~ "bg-accent-primary"
    end

    test "with no text copies what its page's script writes: marked to answer, with no press of its own" do
      button =
        render_component(&CoreComponents.copy_button/1, label: "Copy QR code")
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("button[data-copy]")

      assert button |> LazyHTML.query("[data-copy-label]") |> LazyHTML.text() == "Copy QR code"
      assert LazyHTML.attribute(button, "phx-click") == []
    end

    # A button of a page's own that copies is drawn without what the browser
    # answers into, and a press of it says nothing.
    test "is the one way a page copies: no other dispatches the copy" do
      lib = Path.expand("../../lib", __DIR__)

      copying =
        for path <- Prima.Test.SourceTree.files!(Path.join(lib, "**/*.{ex,heex}")),
            Prima.Test.SourceTree.read(path) =~ "phx:clipboard",
            do: Path.relative_to(path, lib)

      assert copying == ["prism_web/components/core_components.ex"]
    end
  end

  describe "a row's answer" do
    test "draws a refusal as one, and what was done as plain lines, each by itself" do
      refused =
        render_component(&CoreComponents.row_answer/1,
          answer: %{kind: :refused, lines: ["Test notion: no answer", "It was disabled."]}
        )
        |> LazyHTML.from_fragment()

      assert refused
             |> LazyHTML.query(~s([data-test="row-answer"][data-kind="refused"]))
             |> Enum.count() == 1

      assert refused |> LazyHTML.query("[role=alert]") |> LazyHTML.text() |> String.trim() ==
               "Test notion: no answer"

      assert refused |> LazyHTML.query("[role=status]") |> LazyHTML.text() |> String.trim() ==
               "It was disabled."

      said =
        render_component(&CoreComponents.row_answer/1,
          answer: %{kind: :said, lines: ["Refreshed notion."]}
        )
        |> LazyHTML.from_fragment()

      assert said |> LazyHTML.query("[role=alert]") |> Enum.count() == 0

      assert said |> LazyHTML.query("[role=status]") |> LazyHTML.text() |> String.trim() ==
               "Refreshed notion."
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
