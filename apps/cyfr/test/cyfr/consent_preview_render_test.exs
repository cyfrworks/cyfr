# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.ConsentPreviewRenderTest.Host do
  @moduledoc false
  # A page holding the system layer, mounted through the context guard as
  # the shell is, that shows the prompt it is sent.
  use Phoenix.LiveView

  on_mount {CyfrWeb.ContextGuard, :protected}

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def handle_info({:prompt, prompt}, socket) do
    PrismWeb.SystemLayer.show(prompt)
    {:noreply, socket}
  end

  def handle_info(_report, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component module={PrismWeb.SystemLayer} id="system-layer" context={@context} />
    """
  end
end

defmodule Cyfr.ConsentPreviewRenderTest do
  @moduledoc """
  No renderer hides a row kind. One preview holding a row of every kind —
  a tincture's frame, streams and system actions and a desktop's controls
  and acts on a card included, one
  vault entry lent on two edges and one stream under two subjects among
  them (`tests/fixtures/consent_preview.json`) — is rendered by Prism's
  consent sheet and by the system layer's grant prompt, and every row's
  every value is found in each output, in the row drawn for it. The
  head's bindings the preview removes are no row, and
  `Prima.ConsentPreview.kinds/0` omits them, so each output is held to
  them explicitly, each a line of its own. The sheet asks nothing about
  who may start the entry. The command line's rendering is held to
  the same vectors by `apps/codex/cmd/profile_test.go`.
  """

  use PrismWeb.ConnCase, async: false

  alias Prima.ConsentPreview
  alias Sanctum.Context

  @vectors Path.expand("../../../../tests/fixtures/consent_preview.json", __DIR__)
  @ref "t:local.dashboard"

  # The vectors' six credentials, each as its row's sentence.
  @sentences [
    "r:local.weather uses weather-api, an entry of this athanor, for its own calls: " <>
      "an account at weather.example, sent only to https://api.weather.example. " <>
      "CYFR attaches the value and the reagent never holds it.",
    "r:local.maps will use maps, an entry of this athanor, through its 'shared-maps' " <>
      "profile, from r:local.weather for its tiles need: sent only to " <>
      "https://tiles.maps.example, methods GET, paths /v1/tiles. " <>
      "The reagent reads the value itself.",
    "r:local.geo uses weather-api, an entry of this athanor, from " <>
      "r:local.weather, as the account 'Geo account': an account at weather.example, " <>
      "sent only to https://*.weather.example port 8443, methods GET, POST, paths /v2. " <>
      "CYFR attaches the value and the reagent never holds it.",
    "r:local.quotes uses Shared by Terry, a key shared with you, from " <>
      "r:local.weather: an account at market.example, sent only to " <>
      "https://api.market.example, methods GET, paths /v1/. " <>
      "CYFR attaches the value and the reagent never holds it.",
    "r:local.maps uses maps public key, provided by local as public " <>
      "configuration, from r:local.weather for its geocode need: sent only to " <>
      "https://geo.maps.example, paths /geocode. The reagent reads the value itself."
  ]

  # The vectors' removals, each as its line: the need it was bound for (or
  # that it cannot be told, and on a dependency's edge, which), its
  # account or the default, and its entry by name, else id or lender.
  @removals [
    "Removes api_key default: weather-old",
    "Removes api_key account 'Work': weather-work",
    "Removes a binding of r:local.geo from r:local.weather account 'Old geo': " <>
      "vlt_old_geo",
    "Removes a binding of r:local.geo from r:local.weather account 'Old share': " <>
      "Shared by Terry",
    "Removes a binding of r:local.maps from r:local.weather default: " <>
      "the key its 'old-maps' profile lent"
  ]

  defp vectors, do: @vectors |> File.read!() |> Jason.decode!()

  # The preview as `profile.preview` answers it: the document beside the
  # proof a commit presents.
  defp preview do
    document = vectors()["preview"]
    {:ok, _decoded} = ConsentPreview.decode(document)

    %{
      v: document["v"],
      rows: document["rows"],
      commit_digest: document["commit_digest"],
      removed: document["removed"],
      proof: "not-a-proof"
    }
  end

  defp walk(preview) do
    %{
      ref: @ref,
      plan: %{plan_token: "not-read", expected_consent_revision: 0, needs: [], candidates: []},
      preview: preview,
      decisions: %{"ref" => @ref, "bindings" => []}
    }
  end

  # Each row is drawn as one element naming its kind and node, in the
  # preview's order: the n-th element of a kind is the n-th row of it.
  defp assert_every_row(html, preview) do
    doc = LazyHTML.from_fragment(html)

    for kind <- ConsentPreview.kinds() |> Enum.map(&Atom.to_string/1) do
      rows = Enum.filter(preview.rows, &(&1["kind"] == kind))

      drawn =
        doc |> LazyHTML.query(~s([data-test="grant-rows"] [data-row="#{kind}"])) |> Enum.to_list()

      assert rows != [], "the vectors hold no #{kind} row"

      assert length(drawn) == length(rows),
             "#{kind}: #{length(rows)} rows, #{length(drawn)} drawn"

      for {row, element} <- Enum.zip(rows, drawn) do
        assert LazyHTML.attribute(element, "data-node") == [row["node"]]
        text = element |> LazyHTML.text() |> String.replace(~r/\s+/, " ")

        # The person sees which entry of the closure the row is for.
        assert text =~ row["node"], "#{kind} row does not name its node #{row["node"]}: #{text}"

        for {field, value} <- row["values"], want <- expected(row, field, value) do
          assert text =~ want,
                 "#{kind} row of #{row["node"]}: #{field} #{inspect(want)} not in #{text}"
        end

        if row["narrowed"], do: assert(text =~ "narrowed by you")

        # The Geo account's entry field is named apart from the need's.
        if row["values"]["connection"] == "Geo account",
          do: assert(text =~ "Fields: api_key from API key", text)
      end
    end

    # The head's bindings the grant removes, which are no row: each a line
    # of its own, keyed by its binding, in the preview's order.
    removals =
      doc
      |> LazyHTML.query(~s([data-test="grant-removed"] [data-binding]))
      |> Enum.map(fn element ->
        {LazyHTML.attribute(element, "data-binding"),
         element |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()}
      end)

    assert removals ==
             Enum.zip(Enum.map(preview.removed, &[&1["binding_key"]]), @removals)

    # Each credential reads as one sentence, the whole of it in its row.
    sentences =
      doc
      |> LazyHTML.query(~s([data-row="credential"] .consent-sheet__sentence))
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))

    for sentence <- @sentences, do: assert(sentence in sentences, "missing: #{sentence}")

    # An attach-only credential's sentence says CYFR attaches the value and
    # the reagent never holds it; a disclosed one's never says so.
    attached = "CYFR attaches the value and the reagent never holds it."
    credentials = Enum.filter(preview.rows, &(&1["kind"] == "credential"))

    for {row, sentence} <- Enum.zip(credentials, sentences) do
      cond do
        row["values"]["disclosed"] == true ->
          refute sentence =~ attached, "a disclosed row says #{attached}: #{sentence}"

        true ->
          assert sentence =~ attached, "an attach-only row does not say it: #{sentence}"
      end
    end

    assert Enum.any?(credentials, &(&1["values"]["disclosed"] != true))
    assert Enum.any?(credentials, &(&1["values"]["source"] == "own"))
    assert Enum.any?(credentials, &(&1["values"]["source"] == "share"))

    # No control claims more than its methods, and no row says the
    # reagent never holds a value without saying CYFR attaches it.
    text = html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.downcase()

    for claim <- ["read only", "read-only", "attached by cyfr"] do
      refute text =~ claim, "the rendering says #{claim}"
    end

    refute text =~ "the reagent never holds the value"
    refute text =~ "://no host"
  end

  # How a value reads in a row: as the row holds it, or in the renderer's
  # words where it names a relation rather than a resource. A credential
  # is one sentence naming the app or the dependency that uses it.
  defp expected(row, "edge", "@ingress"), do: ["#{row["node"]} uses", "for its own calls"]

  defp expected(row, "edge", edge) do
    case String.split(edge, "|", parts: 2) do
      [dep, need] -> ["#{dep} ", "from #{row["node"]} for its #{need} need"]
      [dep] -> ["#{dep} ", "from #{row["node"]}"]
    end
  end

  defp expected(_row, "subject", "*"), do: ["any subject"]
  defp expected(_row, "tools", ["*"]), do: ["Every tool of the catalog (*)"]
  defp expected(_row, "background", true), do: ["Keeps running in the background"]
  defp expected(_row, "background", false), do: ["Stops when hidden"]

  # Memory is shown in MiB, by the sheet's own rule, beside its label.
  defp expected(_row, "max_memory_bytes", bytes),
    do: ["Memory (MiB): #{Prism.ConsentChoices.mib(bytes)}"]

  defp expected(_row, "rate_limit", %{"requests" => requests, "window" => window}),
    do: ["#{requests} per #{window}"]

  # A credential binding's values, in the renderer's words: whose entry,
  # where it goes, whether the reagent holds it, how long it stands.
  defp expected(_row, "destination", destination) do
    port = if destination["port"], do: ["port #{destination["port"]}"], else: []

    ["#{destination["scheme"]}://"] ++
      destination["hosts"] ++
      Map.get(destination, "methods", []) ++ Map.get(destination, "paths", []) ++ port
  end

  defp expected(_row, "lifetime", %{"kind" => "standing"}), do: ["until revoked"]
  # An until is a time the person's browser shows in their own zone; the
  # page writes it in UTC until it does.
  defp expected(_row, "lifetime", %{"kind" => "until", "until" => until}) do
    {:ok, at, 0} = DateTime.from_iso8601(until)
    ["until #{Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")}"]
  end

  defp expected(_row, "lifetime", %{"kind" => "once"}), do: ["one run"]

  defp expected(_row, "source", "own"), do: ["an entry of this athanor"]

  defp expected(_row, "source", "share"), do: ["a key shared with you"]

  defp expected(row, "source", "provided") do
    {:ok, %{namespace: publisher}} = Prima.EntryRef.parse(row["node"])
    ["provided by #{publisher} as public configuration"]
  end

  defp expected(_row, "label", label), do: ["through its '#{label}' profile"]
  defp expected(_row, "provider", provider), do: ["an account at #{provider}"]
  defp expected(_row, "disclosed", true), do: ["The reagent reads the value itself."]

  defp expected(_row, "disclosed", false),
    do: ["CYFR attaches the value and the reagent never holds it."]

  defp expected(_row, "suggested", true), do: ["Suggested"]
  defp expected(_row, "choice_required", true), do: ["Choose which entry to use"]
  defp expected(_row, field, false) when field in ["suggested", "choice_required"], do: []
  defp expected(_row, "connection", connection), do: ["as the account '#{connection}'"]
  defp expected(_row, "binding_key", key), do: ["Binding: #{key}"]

  # What a grant records of a tool server: its address, and each header
  # with the vault entry it names, a literal by its name alone.
  defp expected(_row, "record", %{"address" => address, "headers" => headers}) do
    ["Address: #{address}" | named_lines("Header", headers)]
  end

  # A program's record: its command as its address, each variable as a
  # header is, and its settings in the person's words (the vectors'
  # program keeps its folder and has a whole-MiB folder bound).
  defp expected(_row, "record", %{"address" => address, "env" => env} = record) do
    ["Address: #{address}" | named_lines("Variable", env)] ++
      [
        "Folder: a folder kept between runs",
        "Hosts: #{Enum.join(record["hosts"], ", ")}",
        "Folder bound: #{div(record["home_max_bytes"], 1_048_576)} MiB"
      ]
  end

  # A credential's field map: each field the reagent reads, from the
  # entry field that answers it, sorted by the reagent's field.
  defp expected(_row, "fields", fields) when map_size(fields) == 0, do: ["Fields: none"]

  defp expected(_row, "fields", %{} = fields) do
    pairs =
      fields
      |> Enum.sort()
      |> Enum.map_join(", ", fn {need, entry} -> "#{need} from #{entry}" end)

    ["Fields: #{pairs}"]
  end

  # A canvas's acts on a card: each one sentence in the sheet's words.
  defp expected(_row, "acts", acts) do
    sentences = %{
      "answer.words" =>
        "Answers a card's question with its choices and with words it sends as your answer",
      "dismiss" => "Dismisses a card: it leaves the canvas with the cards inside it",
      "change.words" => "Changes a card's title, its text or both",
      "change.params" => "Changes what a card holds for this canvas"
    }

    Enum.map(acts, &Map.fetch!(sentences, &1))
  end

  # A desktop's controls: each its label in quotes, the operation it runs,
  # for one with arguments of its own that they are not shown, and, for a
  # pick, its stream, the feed it names and its field.
  defp expected(_row, "controls", controls) do
    Enum.flat_map(controls, fn control ->
      pick = control["pick"] || %{}

      ["“#{control["label"]}” runs #{control["operation"]}"] ++
        if(control["fixed_args"],
          do: ["That control runs with arguments this sheet does not show."],
          else: []
        ) ++
        Enum.flat_map(~w(stream subject field), &List.wrap(pick[&1]))
    end)
  end

  defp expected(_row, _field, values) when is_list(values), do: values
  defp expected(_row, _field, value), do: [to_string(value)]

  test "the vectors' preview holds a row of every kind" do
    kinds = preview().rows |> Enum.map(& &1["kind"]) |> Enum.uniq() |> Enum.sort()
    assert kinds == ConsentPreview.kinds() |> Enum.map(&Atom.to_string/1) |> Enum.sort()
  end

  test "Prism's consent sheet draws every row of every kind and each value, and never asks " <>
         "who may start the entry" do
    preview = preview()

    html =
      render_component(PrismWeb.ConsentSheetComponent,
        id: "render",
        ref: @ref,
        walk: walk(preview),
        context: render_context()
      )

    assert_every_row(html, preview)

    doc = LazyHTML.from_fragment(html)

    for selector <- [
          "input[data-origin]",
          ~s([data-test="grant-origins"]),
          ~s([data-test="grant-admits"])
        ] do
      assert doc |> LazyHTML.query(selector) |> Enum.count() == 0, selector
    end
  end

  test "no limits row is drawn for a canvas's node; another node's limits stand" do
    preview = preview()
    canvas = "t:local.desk"
    limits = Enum.find(preview.rows, &(&1["kind"] == "limits"))
    canvas_limits = %{limits | "node" => canvas}

    drawn = fn rows ->
      render_component(PrismWeb.ConsentSheetComponent,
        id: "render",
        ref: canvas,
        walk: walk(%{preview | rows: rows, removed: []}),
        context: render_context()
      )
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="grant-rows"] [data-row="limits"]))
      |> Enum.flat_map(&LazyHTML.attribute(&1, "data-node"))
    end

    # Beside a reagent, the canvas's limits leave and the reagent's stay.
    assert drawn.(preview.rows ++ [canvas_limits]) == [limits["node"]]

    # A canvas alone draws no limits row.
    own = Enum.filter(preview.rows, &(&1["node"] == canvas))

    assert Enum.any?(
             own,
             &match?(%{"kind" => "frame", "values" => %{"placement" => "canvas"}}, &1)
           )

    assert drawn.(own ++ [canvas_limits]) == []
  end

  test "the system layer's grant prompt draws the same rows", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()

    {:ok, view, _html} =
      live_isolated(conn, Cyfr.ConsentPreviewRenderTest.Host,
        session: PrismWeb.ConnCase.view_session(%{"athanor_id" => athanor.id})
      )

    preview = preview()

    prompt = %{
      id: "render-grant",
      kind: :grant,
      action: :grant,
      subject: Map.put(walk(preview), :athanor_id, athanor.id)
    }

    send(view.pid, {:prompt, prompt})
    render(view)
    html = render(view)

    assert html =~ ~s(data-prompt-id="render-grant")
    dialog = html |> LazyHTML.from_fragment() |> LazyHTML.query("#system-layer-dialog")
    assert Enum.count(dialog) == 1
    assert_every_row(LazyHTML.to_html(dialog), preview)
  end

  defp render_context do
    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: "render_test_user",
      namespace: "render_test_user",
      athanor_id: "ath_test",
      permissions: [:*],
      scope: :athanor,
      auth_method: :session,
      authenticated: true
    )
  end

  defp named_lines(word, values) do
    Enum.map(values, fn
      %{"literal" => true, "name" => name} ->
        "#{word} #{name}: a literal, its value not shown"

      %{"entry" => entry, "scheme" => scheme, "name" => name} ->
        "#{word} #{name}: vault entry #{entry} (#{scheme})"

      %{"entry" => entry, "name" => name} ->
        "#{word} #{name}: vault entry #{entry}"
    end)
  end
end
