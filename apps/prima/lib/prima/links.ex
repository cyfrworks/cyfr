# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Links do
  @moduledoc """
  The one grammar of a link in prose: which words of a text are web
  addresses, and what an address is to this CYFR.

  `places/1` splits a text into words at Unicode's `White_Space` characters
  (U+FEFF is not one) and at a backslash, which a browser reads as a slash,
  so a link ends where one stands and its authority reads one way. A word loses a leading run of `(`, `[`, `<`, `"`
  and `'` and a trailing run of `.`, `,`, `;`, `:`, `!`, `?`, `)`, `]`,
  `>`, `"` and `'`; what remains is a link when it begins `http://` or
  `https://` in any case, passes `address?/1`, and holds no userinfo, so
  no authority reads two ways. Links come in order, a
  repeated one at each place, each with its place in the text, counted in
  UTF-16 code units as a page's JavaScript counts a string; `of/1` is
  their addresses alone.

  `kind/2` reads a link `of/1` found against this CYFR's origins: a visit
  of a share, an address of the web, or neither: another address of this
  CYFR, or one whose origin cannot be read as a browser reads it.

  The shell opens a card's link only when this grammar finds it in the
  card's stored text (`Prima.TinctureWire`'s `open`); the SDK's
  `cyfr.links/1` finds links for a canvas to draw, with their places as
  `places/1` answers them, and both answer the vector
  `tests/fixtures/prose_links.json`; the shell's check is this module's
  alone.
  """

  # A word: a run of characters outside Unicode's White_Space property,
  # every character of which is named here; U+FEFF, the byte order mark,
  # is not one.
  @word ~r/[^\x{0009}-\x{000D}\x{0020}\x{0085}\x{00A0}\x{1680}\x{2000}-\x{200A}\x{2028}\x{2029}\x{202F}\x{205F}\x{3000}]+/u
  @leading ~r/\A[(\[<"']+/
  # A backslash ends a link and never starts one: a word is cut at its
  # first, after its leading punctuation is stripped.
  @after_backslash ~r/\\.*\z/s
  @trailing ~r/[.,;:!?)\]>"']+\z/
  @scheme ~r/\Ahttps?:\/\//i
  # A host and port, after any userinfo, that read one way: a host,
  # bracketed or not, and perhaps a port of digits alone.
  @authority ~r/\A(?:\[[^\]\/]*\]|[^:\[\]\/]*)(?::[0-9]*)?\z/
  # What a browser reads otherwise than `URI` does: a backslash as a
  # slash, and a space or control character as nothing.
  @unreadable ~r/[\\\x00-\x20\x7F]/
  # What no host holds once decoded: what is not plain ASCII, a control
  # character, and the code points the URL standard forbids in a domain.
  @forbidden_host ~r/[^\x21-\x7E]|[#%\/:<>?@\[\\\]^|]/
  @default_ports %{"http" => 80, "https" => 443}
  @unreserved ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
  @visit "/visit/"

  @typedoc """
  A link of a text and its place: the text's slice from `start` to `end`,
  in UTF-16 code units, is `url`.
  """
  @type place :: %{url: String.t(), start: non_neg_integer(), end: non_neg_integer()}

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
  def of(text) when is_binary(text), do: Enum.map(places(text), & &1.url)

  @doc """
  The links of `text` as `of/1` finds them, each with its place: `start`
  and `end` count UTF-16 code units from the text's start, the end
  exclusive, as a page's JavaScript slices a string.

      iex> Prima.Links.places("label=https://a.example then https://a.example")
      [%{url: "https://a.example", start: 29, end: 46}]
  """
  @spec places(String.t()) :: [place()]
  def places(text) when is_binary(text) do
    if String.valid?(text) do
      {places, _byte, _unit} =
        @word
        |> Regex.scan(text, return: :index)
        |> Enum.reduce({[], 0, 0}, fn [{at, length}], {places, byte, unit} ->
          word = binary_part(text, at, length)
          rest = Regex.replace(@leading, word, "")
          link = Regex.replace(@trailing, Regex.replace(@after_backslash, rest, ""), "")
          start = at + byte_size(word) - byte_size(rest)
          unit = unit + units(binary_part(text, byte, start - byte))

          if link?(link),
            do: {[%{url: link, start: unit, end: unit + units(link)} | places], start, unit},
            else: {places, start, unit}
        end)

      Enum.reverse(places)
    else
      []
    end
  end

  # A text's length in UTF-16 code units: two for a character outside the
  # Basic Multilingual Plane, one for any other.
  defp units(text) do
    for <<char::utf8 <- text>>, reduce: 0 do
      count -> count + if(char > 0xFFFF, do: 2, else: 1)
    end
  end

  defp link?(word) do
    Regex.match?(@scheme, word) and address?(word) and URI.parse(word).userinfo == nil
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
  by the origin a browser reaches: the userinfo before the authority's
  last `@` dropped, the host percent-decoded, lower-cased and stripped of
  one trailing dot (a bracketed IPv6 host in its canonical spelling), a
  scheme's default port dropped; and the path with a percent-escape of an
  unreserved character decoded and dot segments removed. An address
  whose origin cannot be read so, its host not plain ASCII once decoded,
  holding a character no host may, a number other than a dotted quad's
  canonical spelling or a port past 65535, or the address holding a
  backslash, a space or a control character, is no address of the web.
  `{:visit, share}` for an address of one of `origins` whose path is
  exactly `/visit/` and a share's id (`shr_`), with no query and no
  fragment; `:web` for a readable address of another origin; `:none` for
  any other. An origin of `origins` that cannot be read so raises: the
  CYFR's own addresses are refused where it opens (`Sanctum.open/2`),
  never dropped here.

      iex> Prima.Links.kind("https://cyfr.example/visit/shr_01936f43-8c2a-7b3e-9d4f-0a1b2c3d4e5f", ["https://cyfr.example"])
      {:visit, "shr_01936f43-8c2a-7b3e-9d4f-0a1b2c3d4e5f"}

      iex> Prima.Links.kind("https://cyfr.example/vault", ["https://cyfr.example"])
      :none

      iex> Prima.Links.kind("https://example.com/", ["https://cyfr.example"])
      :web
  """
  @spec kind(String.t(), [String.t()]) :: kind()
  def kind(link, origins) when is_binary(link) and is_list(origins) do
    case normalise(link) do
      {:ok, origin, uri} ->
        if origin in Enum.map(origins, &own_origin!/1), do: visit(uri), else: :web

      :error ->
        :none
    end
  end

  # An origin of this CYFR is never dropped: one that cannot be read is
  # refused where the CYFR opens (`Sanctum.open/2`), so meeting one here
  # is a caller's error.
  defp own_origin!(text) do
    case origin(text) do
      {:ok, origin} -> origin
      :error -> raise ArgumentError, "an origin of this CYFR that a browser reads as another"
    end
  end

  @doc """
  The origin a browser reaches for `address`, `{scheme, host, port}`, read
  as `kind/2` reads a link's, or `:error` for an address whose origin
  cannot be read so. Two spellings of one origin answer the same.

      iex> Prima.Links.origin("HTTPS://Cyfr.Example:443")
      {:ok, {"https", "cyfr.example", 443}}

      iex> Prima.Links.origin("http://127.1")
      :error
  """
  @spec origin(term()) :: {:ok, {String.t(), String.t(), 0..65_535}} | :error
  def origin(address) when is_binary(address) do
    case normalise(address) do
      {:ok, origin, _uri} -> {:ok, origin}
      :error -> :error
    end
  end

  def origin(_other), do: :error

  # The origin, `{scheme, host, port}`, a browser reaches, and the address
  # with its path normalised; `:error` for an address whose origin cannot
  # be read as a browser reads it.
  defp normalise(text) do
    with false <- Regex.match?(@unreadable, text),
         %URI{scheme: scheme, host: host, authority: authority} = uri
         when scheme in ["http", "https"] and is_binary(host) and host != "" <- URI.parse(text),
         host_port = authority |> String.split("@") |> List.last(),
         true <- Regex.match?(@authority, host_port),
         {:ok, host} <- host(host_port, host),
         {:ok, port} <- port(host_port, scheme) do
      {:ok, {scheme, host, port}, %{uri | path: path(uri.path)}}
    else
      _other -> :error
    end
  end

  # A bracketed host is an IPv6 address, read in its canonical spelling.
  # Any other is percent-decoded, plain ASCII, lower-cased and stripped of
  # one trailing dot; one that ends in a number is an IPv4 address, read
  # only in a dotted quad's canonical spelling, since a browser reads its
  # other spellings (hex, octal, fewer parts) as the same address.
  defp host("[" <> _rest, host) do
    with {:ok, address} <- :inet.parse_ipv6strict_address(String.to_charlist(host)),
         do: {:ok, address |> :inet.ntoa() |> to_string()}
  end

  defp host(_host_port, host) do
    with {:ok, decoded} <- percent_decode(host),
         false <- Regex.match?(@forbidden_host, decoded),
         host = decoded |> String.downcase() |> String.replace_suffix(".", ""),
         true <- host != "" and (not number?(host) or canonical_ipv4?(host)) do
      {:ok, host}
    else
      _other -> :error
    end
  end

  defp percent_decode(host) do
    {:ok, URI.decode(host)}
  rescue
    ArgumentError -> :error
  end

  defp number?(host), do: Regex.match?(~r/(?:\A|\.)(?:[0-9]+|0x[0-9a-f]*)\z/, host)

  defp canonical_ipv4?(host) do
    case :inet.parse_ipv4strict_address(String.to_charlist(host)) do
      {:ok, address} -> address |> :inet.ntoa() |> to_string() == host
      {:error, _reason} -> false
    end
  end

  defp port(host_port, scheme) do
    case Regex.run(~r/:([0-9]*)\z/, String.replace(host_port, ~r/\A\[[^\]]*\]/, "")) do
      [_, ""] -> {:ok, Map.fetch!(@default_ports, scheme)}
      [_, digits] -> port_number(String.to_integer(digits))
      nil -> {:ok, Map.fetch!(@default_ports, scheme)}
    end
  end

  defp port_number(port) when port <= 65_535, do: {:ok, port}
  defp port_number(_port), do: :error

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
