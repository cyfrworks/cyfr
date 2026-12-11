# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Links do
  @moduledoc """
  The one grammar of a link in prose: which words of a text are web
  addresses, and what an address is to this CYFR.

  `of/1` splits a text into words at Unicode's `White_Space` characters
  (U+FEFF is not one). A word loses a leading run of `(`, `[`, `<`, `"`
  and `'` and a trailing run of `.`, `,`, `;`, `:`, `!`, `?`, `)`, `]`,
  `>`, `"` and `'`; what remains is a link when it begins `http://` or
  `https://` in any case, passes `address?/1`, and holds no userinfo and
  no backslash, so no authority reads two ways. Links come in order, a
  repeated one at each place.

  `kind/2` reads a link `of/1` found against this CYFR's origins: a visit
  of a share, another address of this CYFR, or an address of the web.

  The shell opens a card's link only when this grammar finds it in the
  card's stored text (`Prima.TinctureWire`'s `open`); the SDK's
  `cyfr.links/1` finds links for a canvas to draw, and no vector ties the
  two, since the shell's check is this module's alone.
  """

  # Unicode's White_Space property, every character of it: U+FEFF, the
  # byte order mark, is not one.
  @white_space ~r/[\x{0009}-\x{000D}\x{0020}\x{0085}\x{00A0}\x{1680}\x{2000}-\x{200A}\x{2028}\x{2029}\x{202F}\x{205F}\x{3000}]+/u
  @leading ~r/\A[(\[<"']+/
  @trailing ~r/[.,;:!?)\]>"']+\z/
  @scheme ~r/\Ahttps?:\/\//i
  # An authority that reads one way: a host, bracketed or not, and
  # perhaps a port of digits alone.
  @authority ~r/\A(?:\[[^\]\/]*\]|[^:\[\]\/]*)(?::[0-9]*)?\z/
  @default_ports %{"http" => 80, "https" => 443}
  @unreserved ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
  @visit "/visit/"

  @typedoc "What a link is to this CYFR (`kind/2`)."
  @type kind :: {:visit, String.t()} | :none | :web

  @doc """
  The links of `text`, in order, each as the text spells it once its
  word's surrounding punctuation is stripped; a repeated link at each
  place.

      iex> Prima.Links.of("See (https://example.com/a), then https://example.com/a.")
      ["https://example.com/a", "https://example.com/a"]

      iex> Prima.Links.of("javascript:alert(1) https://a@b.example")
      []
  """
  @spec of(String.t()) :: [String.t()]
  def of(text) when is_binary(text) do
    if String.valid?(text) do
      for word <- String.split(text, @white_space, trim: true),
          link <- [strip(word)],
          link?(link),
          do: link
    else
      []
    end
  end

  defp strip(word) do
    Regex.replace(@trailing, Regex.replace(@leading, word, ""), "")
  end

  defp link?(word) do
    Regex.match?(@scheme, word) and address?(word) and not String.contains?(word, "\\") and
      URI.parse(word).userinfo == nil
  end

  @doc """
  Whether `url` is an address a link may carry: an `http` or `https`
  address with a host. Anything else (`javascript:`, `data:`) is not one.
  """
  @spec address?(term()) :: boolean()
  def address?(url) when is_binary(url) do
    %URI{scheme: scheme, host: host} = URI.parse(url)
    scheme in ["http", "https"] and is_binary(host) and host != ""
  end

  def address?(_url), do: false

  @doc """
  What `link`, a link `of/1` found, is to this CYFR, whose origins are
  `origins` (`"https://host"` or `"http://host:port"`). Both are read
  normalised: scheme and host lower-cased, a scheme's default port
  dropped, a percent-escape of an unreserved character decoded and dot
  segments removed. `{:visit, share}` for an address of one of
  `origins` whose path is exactly `/visit/` and a share's id (`shr_`),
  with no query and no fragment; `:none` for any other address of
  `origins`; `:web` for an address of another origin.

      iex> Prima.Links.kind("https://cyfr.example/visit/shr_01936f43-8c2a-7b3e-9d4f-0a1b2c3d4e5f", ["https://cyfr.example"])
      {:visit, "shr_01936f43-8c2a-7b3e-9d4f-0a1b2c3d4e5f"}

      iex> Prima.Links.kind("https://cyfr.example/vault", ["https://cyfr.example"])
      :none

      iex> Prima.Links.kind("https://example.com/", ["https://cyfr.example"])
      :web
  """
  @spec kind(String.t(), [String.t()]) :: kind()
  def kind(link, origins) when is_binary(link) and is_list(origins) do
    with {:ok, origin, uri} <- normalise(link),
         true <- origin in Enum.flat_map(origins, &origin/1) do
      visit(uri)
    else
      _other -> :web
    end
  end

  defp origin(text) when is_binary(text) do
    case normalise(text) do
      {:ok, origin, _uri} -> [origin]
      :error -> []
    end
  end

  defp origin(_other), do: []

  # The origin, `{scheme, host, port}`, and the address with its path
  # normalised, or `:error` for an address whose authority reads two ways.
  defp normalise(text) do
    with %URI{scheme: scheme, host: host, authority: authority} = uri
         when scheme in ["http", "https"] and is_binary(host) and host != "" <- URI.parse(text),
         true <- Regex.match?(@authority, authority),
         {:ok, port} <- port(authority, scheme) do
      {:ok, {scheme, String.downcase(host), port}, %{uri | path: path(uri.path)}}
    else
      _other -> :error
    end
  end

  defp port(authority, scheme) do
    case Regex.run(~r/:([0-9]*)\z/, String.replace(authority, ~r/\A\[[^\]]*\]/, "")) do
      [_, ""] -> {:ok, Map.fetch!(@default_ports, scheme)}
      [_, digits] -> {:ok, String.to_integer(digits)}
      nil -> {:ok, Map.fetch!(@default_ports, scheme)}
    end
  end

  defp visit(%URI{path: @visit <> id, query: nil, fragment: nil}) do
    if Prima.UUID7.id?(id, "shr"), do: {:visit, id}, else: :none
  end

  defp visit(%URI{}), do: :none

  defp path(nil), do: "/"
  defp path(""), do: "/"
  defp path(path), do: path |> decode_unreserved() |> remove_dot_segments()

  defp decode_unreserved(path) do
    Regex.replace(~r/%([0-9A-Fa-f]{2})/, path, fn escape, hex ->
      <<byte>> = Base.decode16!(hex, case: :mixed)
      if byte in @unreserved, do: <<byte>>, else: String.upcase(escape)
    end)
  end

  # RFC 3986 §5.2.4, on a path that begins with `/`.
  defp remove_dot_segments(path) do
    {segments, last} =
      path
      |> String.split("/")
      |> tl()
      |> Enum.reduce({[], nil}, fn
        ".", {acc, _last} -> {acc, :dot}
        "..", {acc, _last} -> {Enum.drop(acc, 1), :dot}
        segment, {acc, _last} -> {[segment | acc], nil}
      end)

    segments = if last == :dot, do: ["" | segments], else: segments
    "/" <> (segments |> Enum.reverse() |> Enum.join("/"))
  end
end
