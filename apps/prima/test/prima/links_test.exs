# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.LinksTest do
  @moduledoc """
  The one grammar of a link in prose (`Prima.Links`): the shell opens a
  card's link only when this finds it in the card's stored text, so a word
  it takes for a link that a browser reads another way would open an
  address the card never held.
  """

  use ExUnit.Case, async: true

  alias Prima.Links

  doctest Prima.Links

  @origins ["https://cyfr.example"]

  # Links in prose and their places, which the SDK's cyfr.links answers too.
  @vector "../../../../tests/fixtures/prose_links.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()
  @external_resource Path.expand("../../../../tests/fixtures/prose_links.json", __DIR__)

  defp cp(code), do: <<code::utf8>>

  defp share, do: Prima.UUID7.generate_id("shr")

  describe "places/1" do
    test "answers every text of the shared vector with its links and their places" do
      for %{"text" => text, "links" => links} <- @vector["texts"] do
        expected =
          for %{"url" => url, "start" => start, "end" => stop} <- links,
              do: %{url: url, start: start, end: stop}

        assert Links.places(text) == expected, text
        assert Links.of(text) == Enum.map(expected, & &1.url), text
      end
    end
  end

  describe "of/1" do
    test "finds a text's links in order, stripped of the punctuation around them" do
      text =
        "Read (https://example.com/a), then \"https://example.org/b?q=1#top\"! " <>
          "<http://example.net/c>; and 'https://example.com/a'."

      assert Links.of(text) == [
               "https://example.com/a",
               "https://example.org/b?q=1#top",
               "http://example.net/c",
               "https://example.com/a"
             ]
    end

    test "a repeated link is found at each place, and the scheme's case is any" do
      assert Links.of("HTTPS://Example.com/x and https://example.com/x https://example.com/x") ==
               ["HTTPS://Example.com/x", "https://example.com/x", "https://example.com/x"]
    end

    test "every White_Space character separates two links, and U+FEFF separates nothing" do
      for separator <- ["\t", cp(0x00A0), cp(0x0085), cp(0x2028), cp(0x3000)] do
        assert Links.of("https://a.example" <> separator <> "https://b.example") ==
                 ["https://a.example", "https://b.example"],
               "U+#{separator |> String.to_charlist() |> hd() |> Integer.to_string(16)}"
      end

      assert Links.of("https://a.example" <> cp(0xFEFF) <> "https://b.example") ==
               ["https://a.example" <> cp(0xFEFF) <> "https://b.example"]
    end

    test "an authority that reads two ways is no link" do
      for ambiguous <- [
            "https://a@b.example",
            "https:/b.example",
            "https:///b.example"
          ] do
        assert Links.of("see " <> ambiguous <> " now") == [], ambiguous
      end
    end

    # A browser reads a backslash as a slash, so what stands before it is
    # the host a browser goes to; what follows is text.
    test "a backslash ends a link, so a stray escaped line break leaves the link standing" do
      assert Links.of("see https://b.example\\@c now") == ["https://b.example"]
      assert Links.of("see https://a.example\\b.example now") == ["https://a.example"]
      assert Links.of("https://c.example/visit/abc\\n\\nPell") == ["https://c.example/visit/abc"]
    end

    test "a javascript: address and a word that only resembles an address stay text" do
      for text <- [
            "javascript:alert(1)",
            "JavaScript://example.com/%0aalert(1)",
            "hxxps://example.com",
            "https//example.com",
            "www.example.com",
            "data:text/html,hi"
          ] do
        assert Links.of(text) == [], text
      end
    end

    test "a visit at a question's end is the visit followed by a question mark" do
      id = share()
      link = "https://cyfr.example/visit/" <> id

      assert Links.of("Did you open " <> link <> "?") == [link]
      assert Links.kind(link, @origins) == {:visit, id}
    end
  end

  describe "kind/2" do
    test "a visit of this CYFR is read in its canonical spelling and every look-alike of it" do
      id = share()
      "shr_" <> rest = id

      for link <- [
            "https://cyfr.example/visit/" <> id,
            "HTTPS://CYFR.Example/visit/" <> id,
            "https://cyfr.example:443/visit/" <> id,
            "https://cyfr.example/a/../visit/" <> id,
            "https://cyfr.example/./visit/%73hr_" <> rest,
            "https://cyfr.example/%76isit/" <> id
          ] do
        assert Links.kind(link, @origins) == {:visit, id}, link
      end
    end

    test "another address of this CYFR is none: a query, a fragment, a trailing slash or another path" do
      id = share()
      visit = "https://cyfr.example/visit/" <> id

      for link <- [
            visit <> "?",
            visit <> "?a=1",
            visit <> "#",
            visit <> "#top",
            visit <> "/",
            "https://cyfr.example/visit/" <> id <> "/.",
            "https://cyfr.example/visit/shr_x",
            "https://cyfr.example/visit/shr_plans",
            "https://cyfr.example/vault",
            "https://cyfr.example./vault",
            "https://cyfr.example"
          ] do
        assert Links.kind(link, @origins) == :none, link
      end
    end

    test "an address of another origin is the web's: another host, scheme or port" do
      id = share()

      for link <- [
            "https://example.com/visit/" <> id,
            "http://cyfr.example/visit/" <> id,
            "https://cyfr.example:8443/visit/" <> id,
            "https://cyfr.example.evil/visit/" <> id
          ] do
        assert Links.kind(link, @origins) == :web, link
      end

      assert Links.kind("http://localhost:4000/visit/" <> id, ["http://localhost:4000"]) ==
               {:visit, id}
    end

    test "every spelling a browser reads as this CYFR's origin gets the canonical spelling's decision, and an origin that cannot be read is never the web's" do
      id = share()

      for path <- ["/visit/" <> id, "/vault"],
          canonical = Links.kind("https://cyfr.example" <> path, @origins),
          origin <- [
            "https://cyfr%2Eexample",
            "https://%63%79%66%72.%65xample",
            "https://cyfr.example.",
            "https://CYFR.EXAMPLE",
            "https://u@cyfr.example",
            "https://u:p@cyfr.example",
            "https://evil.example@cyfr.example",
            "https://cyfr.example:443",
            "https://CYFR%2eExample.:443"
          ] do
        assert Links.kind(origin <> path, @origins) == canonical, origin <> path
        assert Links.kind("https://cyfr.example" <> path, [origin]) == canonical, origin
      end

      assert Links.kind("http://[::1]:4000/vault", ["http://[0:0::1]:4000"]) == :none
      assert Links.kind("https://cyfr.example:443@evil.example/", @origins) == :web

      for unreadable <- [
            "https://cyfr.example\\@evil.example/",
            "https://cyfr%zz.example/",
            "https://cyfr%2Fexample/",
            "https://./notes",
            "https://cyfr%00.example/",
            "https://ｃｙｆｒ.example/",
            "https://%EF%BD%83yfr.example/",
            "https://0x7f.1/",
            "https://127.000.0.1/",
            "https://cyfr.example:99999/",
            "https://[::1/"
          ] do
        assert Links.kind(unreadable, @origins) == :none, unreadable
      end
    end
  end

  describe "address?/1" do
    test "is an http or https address with a host, and nothing else" do
      assert Links.address?("https://example.com")
      assert Links.address?("http://example.com/a")

      refute Links.address?("javascript:alert(1)")
      refute Links.address?("data:text/html,hi")
      refute Links.address?("https://")
      refute Links.address?("ftp://example.com")
      refute Links.address?(nil)
    end
  end
end
