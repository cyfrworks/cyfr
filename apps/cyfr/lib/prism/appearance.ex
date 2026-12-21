# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.Appearance do
  @moduledoc """
  How Prism's screen looks, as a desktop is told it and as a desktop's
  chrome changes it.

  ## What a desktop is told

  A desktop's handshake carries the screen's appearance (`block/1`): its
  `mode`, `light` or `dark` as the person's screen shows Prism: their own
  choice (`choice/1`, Preferences' Appearance, kept in `users.prefs`'
  `appearance`), or, where they left it to the system, what their browser
  says the system shows (`scheme`), dark where it says nothing that
  reads; its `accent`, a fill that carries white text in that mode
  (`accent/1`); and the `locale`, `time_zone` and
  `safe_areas` the person's browser reports when the view connects
  (`assets/js/app.js`), the zone held to CYFR's one definition of a zone
  (`Opus.Browser.zone?/1`), since a canvas cannot say a time in one its
  formatter does not know, the others to the wire's grammar
  (`Prima.TinctureWire`), and each its default where the report holds none
  that reads. It carries the person by their display name alone
  (`person_name/1`), never an email, a handle or an id.

  ## The chrome

  A desktop's chrome declaration is read at publish into tokens
  (`Prima.Manifest.Chrome`), which the listing keeps on the version's
  card. While that desktop is the visible canvas the shell has the canvas
  hook apply them (`chrome/2`) as Prism's own variables on the page's
  root, and Prism's default theme stands otherwise. The colours applied
  are the desktop's set for Prism's mode, and its other set where it
  declares only that one: a desktop made dark stays dark. A texture or a font is named by
  its path in the version, served under the frame's asset credential;
  nothing of the file itself, and no CSS the version wrote, reaches the
  page. The system layer's prompts take none of it.
  """

  alias Prima.TinctureWire

  @modes ~w(light dark)
  # The teal of what is chosen (`--color-border-focus` in
  # `assets/css/app.css`), and in dark the same teal deep enough for white
  # to be read on it: never Prism's solid button, which is near white in
  # dark.
  @accents %{"light" => "#0b655f", "dark" => "#187d75"}
  @locale "en"
  @time_zone "UTC"
  @sides ~w(top right bottom left)

  @typedoc "The screen's appearance, as a desktop's handshake carries it."
  @type block :: %{String.t() => term()}

  @typedoc "A desktop's chrome as the canvas hook applies it, or nil for Prism's default."
  @type chrome :: %{String.t() => term()} | nil

  @doc "What Preferences' Appearance offers: the system's setting, or one of the two."
  @spec choices() :: [String.t()]
  def choices, do: ["system" | @modes]

  @doc """
  The person's own choice of light or dark as their preferences hold it
  (`users.prefs`), or nil where they left it to the system.
  """
  @spec choice(map()) :: String.t() | nil
  def choice(%{"appearance" => mode}) when mode in @modes, do: mode
  def choice(_prefs), do: nil

  @doc "The mode a screen shows: the person's `choice`, else the browser's `scheme`, else dark."
  @spec mode(String.t() | nil, term()) :: String.t()
  def mode(choice, _scheme) when choice in @modes, do: choice
  def mode(_choice, scheme) when scheme in @modes, do: scheme
  def mode(_choice, _scheme), do: "dark"

  @doc "The accent a canvas is told in `mode`: white on it measures 4.5 or better."
  @spec accent(String.t()) :: String.t()
  def accent(mode) when mode in @modes, do: Map.fetch!(@accents, mode)

  @doc """
  The appearance block for a screen in `mode` (`mode/2`), from what the
  person's browser reported when the view connected (`report`, the
  connect parameters, string-keyed): `locale`, `time_zone` and
  `safe_areas` (`top`, `right`, `bottom`, `left`, whole CSS pixels), each
  its default (`en`, `UTC`, 0) where the report holds none that is
  taken.
  """
  @spec block(map(), String.t()) :: block()
  def block(report, mode) when is_map(report) and mode in @modes do
    locale = Map.get(report, "locale")
    zone = Map.get(report, "time_zone")

    %{
      "mode" => mode,
      "accent" => accent(mode),
      "locale" => if(TinctureWire.locale?(locale), do: locale, else: @locale),
      "time_zone" => if(Opus.Browser.zone?(zone), do: zone, else: @time_zone),
      "safe_areas" => safe_areas(Map.get(report, "safe_areas"))
    }
  end

  defp safe_areas(%{} = areas) do
    Map.new(@sides, fn side ->
      case Map.get(areas, side) do
        inset when is_integer(inset) and inset >= 0 ->
          {side, min(inset, TinctureWire.max_safe_area())}

        inset when is_float(inset) and inset >= 0 ->
          {side, min(round(inset), TinctureWire.max_safe_area())}

        _none ->
          {side, 0}
      end
    end)
  end

  defp safe_areas(_report), do: Map.new(@sides, &{&1, 0})

  @doc """
  The person's display name as a desktop is told it, or nil: never their
  email, handle or id, and nil for a name outside the wire's bound.
  """
  @spec person_name(Prima.Instance.t(), String.t() | nil) :: String.t() | nil
  def person_name(%Prima.Instance{} = instance, user_id) when is_binary(user_id) do
    with {:ok, %{display_name: name}} when is_binary(name) <-
           Sanctum.Tenancy.Users.get(instance, user_id),
         name = String.trim(name),
         true <- name != "" and length(String.codepoints(name)) <= TinctureWire.max_person_name(),
         true <- String.valid?(name) and not String.match?(name, ~r/[\x{0}-\x{1F}\x{7F}-\x{9F}]/u) do
      name
    else
      _none -> nil
    end
  end

  def person_name(_instance, _user_id), do: nil

  @doc """
  The chrome `tokens` (`Prima.Manifest.Chrome.tokens/0`, as the version's
  card holds them) as the canvas hook applies them, `url` turning a path
  in the version into the address it is served at: `colours` (`ground`,
  `surface`, `ink`, `accent`) for `mode`, `lengths` (`radius`,
  `border`, `edge`, `title-height`, whole pixels), `keywords`
  (`controls`, `title-align`, `glyphs`), `font` (`family` and `src`, or
  absent for the system font) and `textures` (`title`, `shelf`), each
  only where the declaration holds it. Tokens that declare nothing apply
  nothing: nil.
  """
  @spec chrome(map() | nil, (String.t() -> String.t()), String.t()) :: chrome()
  def chrome(nil, _url, _mode), do: nil

  def chrome(%{} = tokens, url, mode) when is_function(url, 1) and mode in @modes do
    [other] = @modes -- [mode]

    applied =
      %{}
      |> present("colours", tokens[mode] || tokens[other])
      |> present("lengths", Map.take(tokens, ~w(radius border edge title-height)))
      |> present("keywords", Map.take(tokens, ~w(controls title-align glyphs)))
      |> present("font", font(tokens, url))
      |> present("textures", textures(tokens, url))

    if applied == %{}, do: nil, else: applied
  end

  defp font(%{"font" => family, "fonts" => fonts}, url)
       when is_binary(family) and family != "system" do
    case Enum.find(fonts, &(&1["family"] == family)) do
      %{"src" => src} -> %{"family" => family, "src" => url.(src)}
      nil -> nil
    end
  end

  defp font(_tokens, _url), do: nil

  defp textures(tokens, url) do
    for {key, side} <- [{"texture-title", "title"}, {"texture-shelf", "shelf"}],
        path = tokens[key],
        is_binary(path),
        into: %{},
        do: {side, url.(path)}
  end

  defp present(map, _key, nil), do: map
  defp present(map, _key, empty) when empty == %{}, do: map
  defp present(map, key, value), do: Map.put(map, key, value)
end
