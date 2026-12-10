# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Question.LineTest do
  @moduledoc """
  A question's line: each of the six kinds writes its text and reads it
  back; a path's space survives in the last part; any other text, and a
  value that is no line, is refused.
  """

  use ExUnit.Case, async: true

  alias Prima.Question.Line

  @lines [
    {{:http, "api.example.com"}, "http api.example.com"},
    {{:credential, {"api_key", "api.example.com"}}, "credential api_key api.example.com"},
    {{:credential, {"calendar", "google"}}, "credential calendar google"},
    {{:storage, {"write", "data/notes/"}}, "storage write data/notes/"},
    {{:storage, {"read", "*"}}, "storage read *"},
    {{:storage, {"read", "data/my notes.md"}}, "storage read data/my notes.md"},
    {{:secret, "api_key"}, "secret api_key"},
    {{:ask, "send_invoice"}, "ask send_invoice"},
    {{:tool, "vault.read"}, "tool vault.read"}
  ]

  test "each kind writes its text and reads it back" do
    for {line, text} <- @lines do
      assert Line.line?(line)
      assert Line.encode(line) == text
      assert Line.decode(text) == {:ok, line}
    end

    assert Enum.uniq(Enum.map(@lines, fn {{kind, _}, _} -> kind end)) == Line.kinds()
  end

  test "a text outside the six kinds and their parts is refused" do
    for text <- [
          "",
          "http",
          "http ",
          "smtp mail.example.com",
          "HTTP api.example.com",
          "credential api_key",
          "credential  api.example.com",
          "storage write",
          "secret a\nb",
          "tool \u0000"
        ] do
      assert Line.decode(text) == {:error, {:unknown_line, text}}, inspect(text)
    end

    assert Line.decode(nil) == {:error, {:unknown_line, nil}}
  end

  test "a value that is no line is not written" do
    for value <- [
          {:http, ""},
          {:credential, "api_key api.example.com"},
          {:credential, {"api key", "api.example.com"}},
          {:storage, {"write", nil}},
          {:smtp, "mail.example.com"},
          "http api.example.com"
        ] do
      refute Line.line?(value)
      assert_raise ArgumentError, fn -> Line.encode(value) end
    end
  end
end
