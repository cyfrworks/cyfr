# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ConsentSheetComponentTest.Host do
  @moduledoc false
  # A page mounted through the context guard, as the shell is, drawing the
  # system layer the sheet is the grant body of.
  use Phoenix.LiveView

  on_mount {CyfrWeb.ContextGuard, :protected}

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def handle_info({:prompt, prompt}, socket) do
    Phoenix.LiveView.send_update(PrismWeb.SystemLayer, id: "system-layer", prompt: prompt)
    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component module={PrismWeb.SystemLayer} id="system-layer" context={@context} />
    """
  end
end

defmodule PrismWeb.ConsentSheetComponentTest do
  @moduledoc """
  The consent sheet, the system layer's grant body, walks plan → preview
  through `PrismWeb.Ops.call_tool/3`, whose dialect is `tool/action` — a
  dot-spelled name silently misses the registry and every call fails with
  "Unknown tool" — and the layer commits the walk through the same
  adapter. These tests render the sheet against the real registry so
  a dialect drift (or a retired verb) fails here instead of in the
  operator's browser, and hold that no page draws it but the layer.
  """

  # The plan walk hits the DB, including from tasks the dispatcher spawns —
  # PrismWeb.ConnCase checks the sandbox out in shared mode.
  use PrismWeb.ConnCase, async: false

  # The test guest's WIT folder, as a publish carries it beside the binary.
  @wit Cyfr.Test.Guests.unit_files(:reagent)

  import Ecto.Query, only: [from: 2]

  alias Sanctum.Context

  # The instant a lifetime's words name, as the sheet writes it for the
  # page's script: the person's own time by the clock
  # (`PrismWeb.CoreComponents.timed/1`).
  defp clock_at(node) do
    [iso] = node |> LazyHTML.query(~s(time[data-local="clock"])) |> LazyHTML.attribute("datetime")
    iso
  end

  defp session_ctx do
    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: "consent_sheet_test_user",
      namespace: "consent_sheet_test_user",
      athanor_id: "ath_test",
      permissions: [:*],
      scope: :athanor,
      auth_method: :session,
      authenticated: true
    )
  end

  test "given no walk, the sheet's plan call reaches the profile tool through the registry" do
    html =
      render_component(PrismWeb.ConsentSheetComponent,
        id: "consent-sheet",
        ref: "publisher/does-not-exist@0.0.1",
        context: session_ctx()
      )

    # The plan fails on the nonexistent ref — that's expected. What must
    # never appear is a registry miss: that means the sheet and the
    # helper disagree on the tool-name dialect again.
    refute html =~ "Unknown tool"
  end

  test "given the prompt's walk, the sheet draws it and reads nothing" do
    walk = %{
      ref: "t:local.sheet-probe",
      plan: %{
        plan_token: "not-read",
        expected_consent_revision: 0,
        source_ref: "t:local.sheet-probe",
        needs: [
          key_need("api_key", "to reach the service", [own("vlt_1", "Service key")],
            suggested: %{entry_id: "vlt_1"}
          )
        ],
        candidates: [],
        caps: nil
      },
      preview: %{
        v: 1,
        rows: [
          %{
            "kind" => "credential",
            "node" => "t:local.sheet-probe",
            "narrowed" => false,
            "values" => %{
              "name" => "Service key",
              "edge" => "@ingress",
              "fields" => ["SERVICE_KEY"],
              "scopes" => [],
              "provider" => "service.example",
              "destination" => %{"hosts" => ["api.service.example"], "scheme" => "https"},
              "source" => "own",
              "disclosed" => false,
              "suggested" => false,
              "choice_required" => false,
              "binding_key" => "t:local.sheet-probe|@ingress|default",
              "lifetime" => %{"kind" => "standing", "until" => nil}
            }
          }
        ],
        removed: [],
        proof: "p",
        commit_digest: "d"
      },
      decisions: %{
        "ref" => "t:local.sheet-probe",
        "bindings" => [%{"need" => "api_key", "entry_id" => "vlt_1"}]
      }
    }

    html =
      render_component(PrismWeb.ConsentSheetComponent,
        id: "consent-sheet",
        ref: walk.ref,
        walk: walk,
        context: session_ctx(),
        athanor_name: "Home"
      )

    assert html =~ "to reach the service"

    # The binding in one sentence: who uses it, whose entry, the account,
    # where it may go and that CYFR attaches the value and the reagent
    # never holds it; then that it stands until revoked.
    assert sentences(html) == [
             "t:local.sheet-probe uses Service key, an entry of this athanor, for its " <>
               "own calls: an account at service.example, sent only to " <>
               "https://api.service.example. CYFR attaches the value and the reagent " <>
               "never holds it."
           ]

    assert html =~ "Lifetime: until revoked"
    refute html =~ "Attached by CYFR"
    refute html =~ "Choose which entry to use"
    assert html =~ "t:local.sheet-probe · in Home"
    assert html =~ ~r/aria-pressed="true"[^>]*>\s*Service key/

    # One candidate: nothing to change to.
    refute html =~ ~s(data-test="grant-change")

    # How long it lives: until revoked, chosen; no session behind this
    # walk, so no "this session".
    assert pressed(html, ~s([data-lifetime])) == ["standing"]
    refute html =~ ~s(data-lifetime="session")
  end

  # ---------------------------------------------------------------------------
  # Each need's row
  # ---------------------------------------------------------------------------

  # A candidate as the plan answers it: an entry for the need's host
  # whose one field the need reads by its own name.
  defp own(id, name, over \\ %{}) do
    Map.merge(
      %{
        source: "own",
        entry_id: id,
        name: name,
        kind: "api_key",
        provider: "service.example",
        destination: %{"hosts" => ["api.service.example"], "scheme" => "https"},
        disclosed: false,
        fit: "exact",
        label_match: true,
        field_names: ["SERVICE_KEY"],
        fields: %{"SERVICE_KEY" => "SERVICE_KEY"}
      },
      over
    )
  end

  # A key another person shares, as the plan answers it: named for its
  # owner.
  defp shared(id, owner) do
    %{
      source: "share",
      share_id: id,
      name: "Shared by " <> owner,
      owner: owner,
      kind: "api_key",
      provider: "service.example",
      destination: %{"hosts" => ["api.service.example"], "scheme" => "https"},
      disclosed: false,
      fit: "exact",
      label_match: true,
      field_names: ["SERVICE_KEY"],
      fields: %{"SERVICE_KEY" => "SERVICE_KEY"}
    }
  end

  # A declared API-key need as the plan answers it.
  defp key_need(name, reason, candidates, opts \\ []) do
    %{
      need: name,
      type: "api_key:service.example",
      kind: Keyword.get(opts, :kind, "api_key"),
      provider: Keyword.get(opts, :provider, "service.example"),
      reason: reason,
      fields: Keyword.get(opts, :fields, ["SERVICE_KEY"]),
      scopes: [],
      required: Keyword.get(opts, :required, true),
      disclose_only: Keyword.get(opts, :disclose_only, false),
      disclose: false,
      hosts: Keyword.get(opts, :hosts, ["api.service.example"]),
      paths: nil,
      candidates: candidates,
      suggested: Keyword.get(opts, :suggested),
      choice_required: Keyword.get(opts, :choice_required, false),
      attach_only_held: Keyword.get(opts, :attach_only_held, false),
      source: Keyword.get(opts, :source),
      newer_shipped: Keyword.get(opts, :newer_shipped)
    }
  end

  defp sheet(plan, opts \\ []) do
    ref = plan[:source_ref] || "t:local.sheet-needs"

    walk =
      Map.merge(
        %{
          ref: ref,
          plan: Map.merge(%{plan_token: "not-read", expected_consent_revision: 0}, plan),
          preview: Keyword.get(opts, :preview),
          decisions:
            Map.merge(%{"ref" => ref, "bindings" => []}, Keyword.get(opts, :decisions, %{}))
        },
        Map.new(Keyword.take(opts, [:session_expires_at]))
      )

    render_component(PrismWeb.ConsentSheetComponent,
      id: "consent-sheet",
      ref: ref,
      walk: walk,
      context: session_ctx(),
      athanor_route: Keyword.get(opts, :athanor_route)
    )
  end

  defp need_html(html, need) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-test="grant-need"][data-need="#{need}"]))
    |> LazyHTML.to_html()
  end

  # The values the pressed controls matching `selector` carry, by their
  # data-lifetime or their entry.
  defp pressed(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector <> ~s([aria-pressed="true"]))
    |> Enum.flat_map(fn element ->
      LazyHTML.attribute(element, "data-lifetime") ++
        LazyHTML.attribute(element, "phx-value-entry_id") ++
        LazyHTML.attribute(element, "phx-value-share_id") ++
        LazyHTML.attribute(element, "phx-value-label")
    end)
  end

  defp picks(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-test="grant-pick"]))
    |> Enum.flat_map(fn element ->
      LazyHTML.attribute(element, "phx-value-entry_id") ++
        LazyHTML.attribute(element, "phx-value-share_id") ++
        LazyHTML.attribute(element, "phx-value-label")
    end)
  end

  defp sentences(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".consent-sheet__sentence")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
  end

  test "a required need opens on its suggestion, an optional one offers it a click away, " <>
         "and the candidates open unasked only where a choice is required" do
    plan = %{
      source_ref: "t:local.sheet-needs",
      candidates: [],
      dependency_needs: [],
      needs: [
        key_need("one", "the one key", [own("vlt_1", "Only key")],
          suggested: %{entry_id: "vlt_1"}
        ),
        key_need(
          "optional",
          "an optional key",
          [own("vlt_a", "A key"), shared("shr_b", "Terry")],
          required: false,
          suggested: %{entry_id: "vlt_a"}
        ),
        key_need("pick", "a key to choose", [own("vlt_x", "X key"), own("vlt_y", "Y key")],
          choice_required: true
        ),
        %{
          need: "@ingress",
          reason: "credentials this reagent may use when invoked",
          required: false,
          hosts: nil,
          paths: nil,
          disclose: false,
          candidates: [own("vlt_d", "Disclosed", %{disclosed: true})],
          suggested: %{entry_id: "vlt_d"},
          choice_required: false,
          source: "own",
          newer_shipped: nil
        }
      ]
    }

    # What the grant opens with binds the required need's suggestion
    # alone: never the optional one, never the undeclared slot.
    assert Prism.ConsentChoices.initial_choices(plan, DateTime.utc_now()) == %{
             {:need, "one", nil} => %{
               source: "own",
               id: "vlt_1",
               need: nil,
               lifetime: %{"kind" => "standing"},
               choice: "standing",
               renew: false
             }
           }

    html =
      sheet(plan,
        decisions: %{"bindings" => [%{"need" => "one", "entry_id" => "vlt_1"}]}
      )

    # One candidate, suggested and bound: pressed, nothing to change to.
    one = need_html(html, "one")
    assert picks(one) == ["vlt_1"] and pressed(one, ~s([data-test="grant-pick"])) == ["vlt_1"]
    refute one =~ ~s(data-test="grant-change")

    # Optional: the suggestion a click away, unpressed; the other behind
    # "Change".
    optional = need_html(html, "optional")
    assert picks(optional) == ["vlt_a"]
    assert pressed(optional, ~s([data-test="grant-pick"])) == []
    assert optional =~ ~s(data-test="grant-change")

    # A choice required: every candidate, unasked, and no "Change".
    pick = need_html(html, "pick")
    assert picks(pick) == ["vlt_x", "vlt_y"]
    refute pick =~ ~s(data-test="grant-change")

    # The undeclared slot: offered, unbound.
    slot = need_html(html, "@ingress")
    assert picks(slot) == ["vlt_d"] and pressed(slot, ~s([data-test="grant-pick"])) == []

    refute html =~ "This tincture asks for no credentials"
  end

  test "a dependency's need: its suggestion, a profile that lends, or the publisher's " <>
         "configuration, which takes no choice" do
    plan = %{
      source_ref: "t:local.sheet-app",
      candidates: [],
      needs: [],
      dependency_needs: [
        %{
          from: "t:local.sheet-app",
          dep: "r:local.sheet-db",
          needs: [
            key_need("db", "to reach the database", [own("vlt_db", "DB key")],
              suggested: %{entry_id: "vlt_db"}
            )
          ],
          candidates: [
            %{
              profile_id: "prof_1",
              label: "work",
              source: "own",
              entry_id: "vlt_w",
              entry_name: "Work key",
              fields: ["SERVICE_KEY"],
              scopes: []
            }
          ]
        },
        %{
          from: "t:local.sheet-app",
          dep: "r:local.sheet-maps",
          needs: [
            key_need("tiles", "to draw the map", [],
              source: "provided",
              provider: "maps.example"
            )
            |> Map.put(:destination, %{"hosts" => ["tiles.maps.example"], "scheme" => "https"})
          ],
          candidates: []
        }
      ]
    }

    choices = Prism.ConsentChoices.initial_choices(plan, DateTime.utc_now())
    assert Map.keys(choices) == [{:dep, "t:local.sheet-app", "r:local.sheet-db"}]

    decisions =
      Prism.ConsentChoices.decisions(
        "t:local.sheet-app",
        nil,
        %{},
        choices,
        %{}
      )

    assert decisions["selections"] == [
             %{
               "dep" => "r:local.sheet-db",
               "from" => "t:local.sheet-app",
               "entry_id" => "vlt_db",
               "lifetime" => %{"kind" => "standing"}
             }
           ]

    html = sheet(plan, decisions: Map.take(decisions, ["selections"]))

    db = need_html(html, "db")
    assert pressed(db, ~s([data-test="grant-pick"])) == ["vlt_db"]
    # The lending profile is one of the choices behind "Change".
    assert db =~ ~s(data-test="grant-change")

    tiles = need_html(html, "tiles")
    assert tiles =~ ~s(data-test="grant-provided")
    assert tiles =~ "Provided by local as public configuration"
    assert tiles =~ "https://tiles.maps.example"
    assert picks(tiles) == []
    refute tiles =~ ~s(data-test="grant-change")
    refute html =~ "This tincture asks for no credentials"
  end

  test "a need nothing can meet: an API key is connected, another kind is added in the " <>
         "vault, and a need the reagent reads itself says why and offers its update" do
    plan = %{
      source_ref: "r:local.sheet-model",
      dependency_needs: [],
      candidates: [],
      needs: [
        key_need("key", "to call the service", [], provider: "keyed.example"),
        key_need("mail", "to read mail", [], kind: "oauth", provider: "google"),
        # The athanor's own entry for the model's host is attach-only.
        key_need("model", "to call the model", [],
          provider: "model.example",
          disclose_only: true,
          attach_only_held: true,
          newer_shipped: "1.4.0"
        )
      ]
    }

    html = sheet(plan, athanor_route: "home")

    # A need only the vault can meet sends the person there first; where
    # every unmet need takes a key pasted on the sheet, nothing does.
    warned = Map.put(plan, :warnings, ["The key credential needs an API key."])
    vault_first = ~s([data-test="grant-vault-first"])

    assert texts(sheet(warned, athanor_route: "home"), vault_first) == [
             "Add a vault entry first, then come back here."
           ]

    pasted = %{warned | needs: Enum.reject(warned.needs, &(&1.need == "mail"))}
    assert texts(sheet(pasted, athanor_route: "home"), vault_first) == []
    assert sheet(pasted, athanor_route: "home") =~ "The key credential needs an API key."

    # A dependency's need the vault alone can meet still sends them there.
    mixed =
      Map.put(pasted, :dependency_needs, [
        %{
          from: "r:local.sheet-model",
          dep: "r:local.sheet-mail",
          needs: [key_need("mail", "to read mail", [], kind: "oauth", provider: "google")],
          candidates: []
        }
      ])

    assert texts(sheet(mixed, athanor_route: "home"), vault_first) == [
             "Add a vault entry first, then come back here."
           ]

    key = need_html(html, "key")
    assert key =~ "Paste your keyed.example API key"
    refute key =~ ~s(data-test="grant-why")

    mail = need_html(html, "mail")
    refute mail =~ ~s(data-test="grant-connect")
    assert mail =~ ~s(href="/a/home/vault")

    model = need_html(html, "model")
    assert model =~ ~s(data-test="grant-why")
    assert model =~ "reads the value itself"
    assert model =~ "attach-only"
    assert model =~ "Paste your model.example API key"

    [update] =
      model
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(a[data-test="grant-update"]))
      |> Enum.to_list()

    assert LazyHTML.text(update) =~ "Update r:local.sheet-model to 1.4.0"

    assert LazyHTML.attribute(update, "href") == [
             "/a/home/compendium?" <>
               URI.encode_query(%{"ref" => "r:local.sheet-model", "setup" => "true"})
           ]

    # With no athanor to link at, the words say where the page is.
    assert texts(sheet(plan), ~s(span[data-test="grant-update"])) == [
             "Update r:local.sheet-model to 1.4.0 in the Compendium, in the dev view (Settings, Preferences, Mode)"
           ]
  end

  # ---------------------------------------------------------------------------
  # The match and the map
  # ---------------------------------------------------------------------------

  # An entry for api.x.ai with no label whose one field is `API key`.
  defp xai(id, name, over \\ %{}) do
    own(
      id,
      name,
      Map.merge(
        %{
          provider: "",
          label_match: false,
          destination: %{"hosts" => ["api.x.ai"], "scheme" => "https"},
          field_names: ["API key"],
          fields: %{"GROK_API_KEY" => "API key"}
        },
        over
      )
    )
  end

  defp texts(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
  end

  test "a suggested candidate reads `You already have an entry for` its hosts and name" do
    grok = [hosts: ["api.x.ai"], fields: ["GROK_API_KEY"], provider: "x.ai"]

    plan = %{
      source_ref: "r:local.sheet-grok",
      candidates: [],
      dependency_needs: [],
      needs: [
        key_need(
          "api_key",
          "to call Grok",
          [xai("vlt_x", "My xAI key")],
          grok ++ [suggested: %{entry_id: "vlt_x"}]
        ),
        # Optional, its suggestion a click away: still the entry it has.
        key_need(
          "optional",
          "to call another model",
          [xai("vlt_o", "Other key")],
          [
            hosts: ["api.x.ai", "api.example.ai"],
            required: false,
            suggested: %{entry_id: "vlt_o"}
          ] ++ grok
        ),
        # Two to choose from, neither suggested: no entry is named yet.
        key_need(
          "pick",
          "to choose a key",
          [xai("vlt_a", "A key"), xai("vlt_b", "B key")],
          grok ++ [choice_required: true]
        ),
        key_need("mail", "to read mail", [], kind: "oauth", hosts: ["gmail.googleapis.com"])
      ]
    }

    html =
      sheet(plan, decisions: %{"bindings" => [%{"need" => "api_key", "entry_id" => "vlt_x"}]})

    grok_html = need_html(html, "api_key")

    assert texts(grok_html, ~s([data-test="grant-held"])) == [
             "You already have an entry for api.x.ai: My xAI key"
           ]

    assert texts(grok_html, ".consent-sheet__need-what") == ["api_key for api.x.ai, required"]

    assert texts(need_html(html, "optional"), ~s([data-test="grant-held"])) == [
             "You already have an entry for api.x.ai, api.example.ai: Other key"
           ]

    assert texts(need_html(html, "optional"), ".consent-sheet__need-what") == [
             "api_key for api.x.ai, api.example.ai, optional"
           ]

    assert texts(need_html(html, "pick"), ~s([data-test="grant-held"])) == []

    # Nothing can meet it: an entry for its hosts is what to add.
    mail = need_html(html, "mail")
    assert texts(mail, ~s([data-test="grant-held"])) == []

    assert texts(mail, ".consent-sheet__empty") == [
             "Add a vault entry for gmail.googleapis.com first."
           ]

    assert texts(mail, ".consent-sheet__need-what") == [
             "oauth for gmail.googleapis.com, required"
           ]

    # The need's provider is no longer how the sheet names a need.
    refute grok_html =~ "for x.ai"

    # Chosen, another candidate is the one named.
    chosen =
      sheet(plan, decisions: %{"bindings" => [%{"need" => "pick", "entry_id" => "vlt_b"}]})

    assert texts(need_html(chosen, "pick"), ~s([data-test="grant-held"])) == [
             "You already have an entry for api.x.ai: B key"
           ]
  end

  test "a map whose names differ is shown pair by pair" do
    plan = %{
      source_ref: "r:local.sheet-pairs",
      candidates: [],
      dependency_needs: [],
      needs: [
        key_need("api_key", "to call Grok", [xai("vlt_x", "My xAI key")],
          hosts: ["api.x.ai"],
          fields: ["GROK_API_KEY"],
          suggested: %{entry_id: "vlt_x"}
        ),
        key_need("same", "a key read by its own name", [own("vlt_s", "Same key")],
          suggested: %{entry_id: "vlt_s"}
        ),
        key_need(
          "bundle",
          "two fields, mapped crosswise",
          [
            own("vlt_b", "Bundle", %{
              kind: "bundle",
              field_names: ["A", "B"],
              fields: %{"A" => "A", "B" => "B"}
            })
          ],
          kind: "bundle",
          fields: ["A", "B"],
          suggested: %{entry_id: "vlt_b"}
        )
      ]
    }

    html =
      sheet(plan,
        decisions: %{
          "bindings" => [
            %{"need" => "api_key", "entry_id" => "vlt_x"},
            %{"need" => "same", "entry_id" => "vlt_s"},
            # A map the head holds, re-sent, is the map shown.
            %{"need" => "bundle", "entry_id" => "vlt_b", "fields" => %{"A" => "B", "B" => "A"}}
          ]
        }
      )

    assert texts(need_html(html, "api_key"), ~s([data-test="grant-map-pair"])) == [
             "GROK_API_KEY comes from API key"
           ]

    assert texts(need_html(html, "same"), ~s([data-test="grant-map-pair"])) == []

    assert texts(need_html(html, "bundle"), ~s([data-test="grant-map-pair"])) == [
             "A comes from B",
             "B comes from A"
           ]

    # An automatic map asks nothing.
    refute html =~ ~s(data-test="grant-map-question")
    refute html =~ ~s(data-test="grant-map-due")
  end

  test "a wildcard candidate shows its whole destination" do
    wide = %{
      "hosts" => ["*.x.ai", "*.grok.example"],
      "scheme" => "https",
      "methods" => ["POST"],
      "paths" => ["/v1"]
    }

    plan = %{
      source_ref: "r:local.sheet-wide",
      candidates: [],
      dependency_needs: [],
      needs: [
        key_need(
          "api_key",
          "to call Grok",
          [
            xai("vlt_wide", "Wide key", %{fit: "wildcard", destination: wide}),
            # A `*.` host beside the need's own: an exact fit says no breadth.
            xai("vlt_exact", "Exact key", %{
              destination: %{"hosts" => ["*.x.ai", "api.x.ai"], "scheme" => "https"}
            })
          ],
          hosts: ["api.x.ai"],
          fields: ["GROK_API_KEY"],
          choice_required: true
        )
      ]
    }

    words = texts(sheet(plan), ~s([data-test="grant-pick"] .consent-sheet__fields))

    assert words == [
             "an entry of this athanor, sent only to https://*.x.ai, *.grok.example, " <>
               "methods POST, paths /v1 (any name under x.ai) (any name under grok.example)",
             "an entry of this athanor, sent only to https://*.x.ai, api.x.ai"
           ]
  end

  describe "a tool server asked for again" do
    @server_ref "r:local.sheet-server"

    defp server_row(digest, record) do
      %{
        "kind" => "tool_servers",
        "node" => @server_ref,
        "narrowed" => false,
        "values" => %{
          "name" => "github",
          "digest" => digest,
          "tool_patterns" => ["issues.*"],
          "record" => record
        }
      }
    end

    @held %{
      "address" => "https://mcp.github.example/v1",
      "headers" => [
        %{"name" => "authorization", "entry" => "github-personal", "scheme" => "Bearer"},
        %{"name" => "x-tenant", "literal" => true}
      ]
    }

    @held_program %{
      "address" => "npx -y @modelcontextprotocol/server-github",
      "env" => [
        %{"name" => "GITHUB_TOKEN", "entry" => "github-personal"},
        %{"name" => "NODE_ENV", "literal" => true}
      ],
      "folder" => "kept",
      "hosts" => ["api.github.com", "github.com"],
      "home_max_bytes" => 1_073_741_824
    }

    # The row the sheet draws for the server asked for, against the head
    # that granted `held` at "sha256:held".
    defp server_card(asked, digest \\ "sha256:asked", held \\ @held) do
      rows = [server_row(digest, asked)]

      sheet(
        %{
          source_ref: @server_ref,
          candidates: [],
          needs: [],
          dependency_needs: [],
          rows: rows,
          head_tool_servers: [%{name: "github", digest: "sha256:held", record: held}]
        },
        preview: keyed_preview(rows)
      )
    end

    defp program_card(asked), do: server_card(asked, "sha256:asked", @held_program)

    defp changes(html), do: texts(html, ~s([data-test="server-changes"] li))

    # A server's resources and prompts are granted only by naming them, so
    # the sheet names each apart from its tools, and says that the tools'
    # `*` covers neither.
    test "names a server's resources and prompts apart from its tools, and its * as neither" do
      for {patterns, lines} <- [
            {["*", "@prompts", "@resources"],
             [
               "Its tools matching: * (neither its resources nor its prompts)",
               "Its resources",
               "Its prompts"
             ]},
            {["issues.*"], ["Its tools matching: issues.*"]},
            {["@resources"], ["Its tools matching: none", "Its resources"]}
          ] do
        rows = [put_in(server_row("sha256:held", @held), ["values", "tool_patterns"], patterns)]

        html =
          sheet(
            %{
              source_ref: @server_ref,
              candidates: [],
              needs: [],
              dependency_needs: [],
              rows: rows,
              head_tool_servers: [%{name: "github", digest: "sha256:held", record: @held}]
            },
            preview: keyed_preview(rows)
          )

        assert texts(html, ~s([data-test="server-grants"])) == lines, inspect(patterns)
      end
    end

    test "names a moved address" do
      html = server_card(%{@held | "address" => "https://mcp.elsewhere.example/v1"})

      assert changes(html) == [
               "Its address changed from https://mcp.github.example/v1 to " <>
                 "https://mcp.elsewhere.example/v1."
             ]
    end

    test "names a header now naming another vault entry, one added and one removed" do
      html =
        server_card(%{
          @held
          | "headers" => [
              %{"name" => "authorization", "entry" => "github-work", "scheme" => "Bearer"},
              %{"name" => "x-org", "entry" => "github-org"}
            ]
        })

      assert changes(html) == [
               "Header authorization now names vault entry github-work, instead of " <>
                 "naming vault entry github-personal.",
               "New header x-org, naming vault entry github-org.",
               "Header x-tenant is removed."
             ]
    end

    test "says only that a value it does not show changed when the record is the same " <>
           "under a moved digest, naming no particular thing" do
      for {held, card} <- [{@held, &server_card/1}, {@held_program, &program_card/1}] do
        html = card.(held)

        assert changes(html) == ["A value it does not show changed."]

        assert texts(html, ~s([data-test="server-record"]))
               |> Enum.any?(&(&1 =~ "a literal, its value not shown"))
      end
    end

    test "names a program's variable added, removed and now naming another entry" do
      html =
        program_card(%{
          @held_program
          | "env" => [
              %{"name" => "GH_HOST", "literal" => true},
              %{"name" => "GITHUB_TOKEN", "entry" => "github-work"}
            ]
        })

      assert changes(html) == [
               "New variable GH_HOST, a literal.",
               "Variable GITHUB_TOKEN now names vault entry github-work, instead of " <>
                 "naming vault entry github-personal.",
               "Variable NODE_ENV is removed."
             ]
    end

    test "names a program's moved command as its address" do
      html = program_card(%{@held_program | "address" => "npx -y server-github@2"})

      assert changes(html) == [
               "Its address changed from npx -y @modelcontextprotocol/server-github to " <>
                 "npx -y server-github@2."
             ]
    end

    test "names a program's hosts, every public host and no host spelled so" do
      assert changes(
               program_card(%{
                 @held_program
                 | "hosts" => ["api.github.com", "evil.example", "github.com"]
               })
             ) == [
               "Its hosts changed from api.github.com, github.com to " <>
                 "api.github.com, evil.example, github.com."
             ]

      assert changes(program_card(Map.delete(@held_program, "hosts"))) == [
               "Its hosts changed from api.github.com, github.com to every public host."
             ]

      assert changes(program_card(%{@held_program | "hosts" => []})) == [
               "Its hosts changed from api.github.com, github.com to no host."
             ]
    end

    test "names a program's folder bound, an unset one as the default" do
      assert changes(program_card(Map.delete(@held_program, "home_max_bytes"))) == [
               "Its folder bound changed from 1024 MiB to the default."
             ]

      # A bound that is no whole MiB reads exactly, never as its neighbour.
      assert changes(program_card(%{@held_program | "home_max_bytes" => 1_073_741_825})) == [
               "Its folder bound changed from 1024 MiB to 1073741825 bytes."
             ]
    end

    test "names a program's kind of folder in the person's words" do
      html = program_card(%{@held_program | "folder" => "scratch"})

      assert changes(html) == [
               "Its folder changed from a folder kept between runs to a scratch folder."
             ]
    end

    # The digest moved for its hosts and for a literal's value; the record
    # tells the hosts alone, so the card says that and nothing about the
    # literal, which it cannot tell moved.
    test "names only the hosts when its hosts and a literal both moved" do
      html = program_card(%{@held_program | "hosts" => ["api.github.com"]})

      assert changes(html) == [
               "Its hosts changed from api.github.com, github.com to api.github.com."
             ]

      refute html =~ "its value changed"
      refute html =~ "A value it does not show changed."
    end

    test "says a server that became a program so, never comparing a program's settings " <>
           "with an http server's" do
      html = server_card(@held_program)

      assert changes(html) == [
               "It is now a program, where it was a server reached at its address.",
               "Its address changed from https://mcp.github.example/v1 to " <>
                 "npx -y @modelcontextprotocol/server-github.",
               "Header authorization is removed.",
               "Header x-tenant is removed.",
               "New variable GITHUB_TOKEN, naming vault entry github-personal.",
               "New variable NODE_ENV, a literal."
             ]
    end

    test "draws a program's record with its settings" do
      assert texts(program_card(@held_program), ~s([data-test="server-record"])) == [
               "Address: npx -y @modelcontextprotocol/server-github",
               "Variable GITHUB_TOKEN: vault entry github-personal",
               "Variable NODE_ENV: a literal, its value not shown",
               "Folder: a folder kept between runs",
               "Hosts: api.github.com, github.com",
               "Folder bound: 1024 MiB"
             ]

      bare = Map.take(@held_program, ["address", "env", "folder"])

      assert texts(program_card(%{bare | "folder" => "scratch"}), ~s([data-test="server-record"]))
             |> Enum.drop(3) == [
               "Folder: a scratch folder",
               "Hosts: every public host",
               "Folder bound: the default"
             ]
    end

    test "names nothing when the head's grant is the one asked for, or there is none" do
      assert changes(server_card(@held, "sha256:held")) == []

      rows = [server_row("sha256:asked", @held)]

      first =
        sheet(
          %{source_ref: @server_ref, candidates: [], needs: [], dependency_needs: [], rows: rows},
          preview: keyed_preview(rows)
        )

      assert changes(first) == []
      assert texts(first, ~s([data-test="server-record"])) |> length() == 3
    end
  end

  describe "a candidate with no automatic map" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()

      {:ok, view, _html} =
        live_isolated(conn, PrismWeb.ConsentSheetComponentTest.Host, session: view_session())

      local = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
      name = "sheet-map-#{System.unique_integer([:positive])}"

      # A need the reagent reads itself, of two fields: the entry holds
      # one by the same name, and the other under a name of its own.
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: name,
            version: "0.1.0",
            description: "A reagent reading two fields",
            manifest:
              Jason.encode!(%{
                "needs" => %{
                  "db" => %{
                    "type" => "api_key:db.example",
                    "reason" => "to reach the database",
                    "fields" => ["DB_USER", "password"],
                    "required" => true,
                    "hosts" => ["db.sheet.example"]
                  }
                },
                "caps" => %{"egress" => %{"domains" => ["db.sheet.example"]}}
              })
          },
          unit_files: @wit
        )

      params = %{
        name: "Database login",
        kind: "api_key",
        fields: %{"username" => "u", "password" => "p"},
        destination: %{"hosts" => ["db.sheet.example"]},
        disclose: true
      }

      entering =
        Sanctum.TestContext.confirmed(local, :credential_entry, %{
          operation: "vault.create",
          arguments: params,
          resource: params.name
        })

      {:ok, entry} = Sanctum.Vault.create(entering, params)

      context = :sys.get_state(view.pid).socket.assigns.context
      node = "r:local.#{name}"
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(context, "g-map", node)
      send(view.pid, {:prompt, grant})
      render(view)
      render(view)

      %{view: view, node: node, entry: entry, athanor_id: athanor.id}
    end

    defp layer_subject(view) do
      {by_cid, _ids, _next} = :sys.get_state(view.pid).components

      Enum.find_value(by_cid, fn {_cid, entry} ->
        if elem(entry, 0) == PrismWeb.SystemLayer, do: elem(entry, 2).current.subject
      end)
    end

    defp answer(view, need_field, entry_field) do
      view
      |> form(~s([data-test="grant-map-question"][data-field="#{need_field}"]), %{
        "entry_field" => entry_field
      })
      |> render_change()

      render(view)
    end

    test "asks once and holds Grant until answered", %{view: view, node: node, entry: entry} do
      question = fn field ->
        ~s([data-test="grant-map-question"][data-field="#{field}"])
      end

      # One question per field the reagent reads, each over the entry's
      # fields, the one of the same name preselected.
      assert has_element?(
               view,
               question.("DB_USER"),
               "Which of Database login's fields does #{node} read as DB_USER?"
             )

      assert has_element?(view, question.("password") <> ~s( option[value="password"][selected]))
      assert has_element?(view, question.("DB_USER") <> ~s( option[value=""][selected]))

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(~s([data-test="grant-map-question"]))
             |> Enum.count() == 2

      # Until each has an entry field, nothing is decided or previewed, and
      # Grant waits.
      assert has_element?(
               view,
               ~s([data-test="grant-map-due"]),
               "Choose a field for each name before granting."
             )

      assert has_element?(view, ~s(button[data-test="prompt-confirm"][disabled]))
      assert %{preview: nil, decisions: %{"bindings" => []}} = layer_subject(view)

      answer(view, "DB_USER", "username")

      refute has_element?(view, ~s([data-test="grant-map-due"]))
      refute has_element?(view, ~s(button[data-test="prompt-confirm"][disabled]))
      map = %{"DB_USER" => "username", "password" => "password"}

      assert %{decisions: %{"bindings" => [binding]}, preview: %{rows: rows}} =
               layer_subject(view)

      assert binding == %{
               "need" => "db",
               "entry_id" => entry.id,
               "lifetime" => %{"kind" => "standing"},
               "fields" => map
             }

      # The preview is of that map.
      assert [%{"values" => %{"fields" => ^map}}] =
               Enum.filter(rows, &(&1["kind"] == "credential"))

      assert has_element?(
               view,
               ~s([data-row="credential"]),
               "Fields: DB_USER from username, password from password"
             )

      # Answered, the question stays as answered and asks nothing more, and
      # the pair whose names differ is said as an automatic map's is.
      assert has_element?(view, question.("DB_USER") <> ~s( option[value="username"][selected]))

      assert has_element?(
               view,
               ~s([data-test="grant-map-pair"]),
               "DB_USER comes from username"
             )

      refute has_element?(view, ~s([data-test="grant-map-pair"]), "password comes from")
    end

    test "a preview refusing the map shows its sentence on the need and grants nothing",
         %{view: view, entry: entry, athanor_id: athanor_id} do
      # The entry no longer holds `username` once the plan has offered it.
      {1, _} =
        Arca.Repo.update_all(
          from(e in Arca.Schemas.VaultEntry,
            where: e.athanor_id == ^athanor_id and e.id == ^entry.id
          ),
          set: [field_names: ~s(["password"])]
        )

      answer(view, "DB_USER", "username")

      assert has_element?(
               view,
               ~s([data-test="grant-need"][data-need="db"] [data-test="grant-refusal"]),
               "The field map must name each field this need reads once, and only fields " <>
                 "the entry holds."
             )

      assert has_element?(view, ~s(button[data-test="prompt-confirm"][disabled]))
      assert %{preview: nil} = layer_subject(view)
    end
  end

  test "\"This tincture asks for no credentials\" only when neither the app nor a dependency " <>
         "declares one, the undeclared slot still listed" do
    undeclared = %{
      need: "@ingress",
      reason: "credentials this reagent may use when invoked",
      required: false,
      hosts: nil,
      paths: nil,
      disclose: false,
      candidates: [],
      suggested: nil,
      choice_required: false,
      source: nil,
      newer_shipped: nil
    }

    html = sheet(%{candidates: [], dependency_needs: [], needs: [undeclared]})
    assert html =~ "This tincture asks for no credentials."
    assert need_html(html, "@ingress") =~ "credentials this reagent may use when invoked"

    with_dep =
      sheet(%{
        candidates: [],
        needs: [undeclared],
        dependency_needs: [
          %{
            from: "t:local.sheet-needs",
            dep: "r:local.sheet-db",
            needs: [key_need("db", "to reach the database", [])],
            candidates: []
          }
        ]
      })

    refute with_dep =~ "This tincture asks for no credentials"
  end

  # ---------------------------------------------------------------------------
  # Each binding's lifetime, and the GET and HEAD narrowing
  # ---------------------------------------------------------------------------

  defp keyed_preview(rows),
    do: %{v: 1, rows: rows, removed: [], proof: "p", commit_digest: "d"}

  defp credential_row(ref, lifetime) do
    %{
      "kind" => "credential",
      "node" => ref,
      "narrowed" => false,
      "values" => %{
        "name" => "Service key",
        "edge" => "@ingress",
        "fields" => ["SERVICE_KEY"],
        "scopes" => [],
        "provider" => "service.example",
        "destination" => %{"hosts" => ["api.service.example"], "scheme" => "https"},
        "source" => "own",
        "disclosed" => false,
        "suggested" => true,
        "choice_required" => false,
        "binding_key" => "#{ref}|@ingress|default",
        "lifetime" => lifetime
      }
    }
  end

  test "each binding offers five lifetimes, until revoked chosen and never once; this " <>
         "session names when it ends; a once the head used can be granted again" do
    ref = "t:local.sheet-life"
    now = DateTime.utc_now()
    session_end = now |> DateTime.add(3 * 3600) |> DateTime.truncate(:second)

    plan = %{
      source_ref: ref,
      candidates: [],
      dependency_needs: [],
      needs: [
        key_need("api_key", "to reach the service", [own("vlt_1", "Service key")],
          suggested: %{entry_id: "vlt_1"}
        )
      ],
      head_bindings: [
        %{
          binding_key: "#{ref}|@ingress|default",
          lifetime: %{kind: "once", until: nil},
          consumed: true
        }
      ]
    }

    html =
      sheet(plan,
        preview: keyed_preview([credential_row(ref, %{"kind" => "standing", "until" => nil})]),
        decisions: %{"bindings" => [%{"need" => "api_key", "entry_id" => "vlt_1"}]},
        session_expires_at: DateTime.to_iso8601(session_end)
      )

    doc = LazyHTML.from_fragment(html)

    offered =
      doc
      |> LazyHTML.query(~s([data-test="grant-lifetime"] [data-lifetime]))
      |> Enum.flat_map(&LazyHTML.attribute(&1, "data-lifetime"))

    assert offered == ["standing", "5m", "1h", "session", "once"]
    assert pressed(html, ~s([data-lifetime])) == ["standing"]

    [session] = doc |> LazyHTML.query(~s([data-lifetime="session"])) |> Enum.to_list()
    words = session |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()

    # The time is the person's own, which their browser shows by the
    # clock on their today and with its date on another: the server writes
    # the instant in UTC until the script runs, and no day word of UTC's.
    assert words ==
             "This session, until #{Calendar.strftime(session_end, "%Y-%m-%d %H:%M UTC")}"

    assert clock_at(session) == DateTime.to_iso8601(session_end)

    refute String.downcase(html) =~ "sign out"
    refute String.downcase(html) =~ "signing out"

    # The head's once binding of this key was used: it can be granted
    # again, which no binding is unasked.
    assert html =~ ~s(data-test="grant-renew")
    assert pressed(html, ~s([data-test="grant-renew"])) == []

    # A session more than a day off is held to 24 hours on.
    far = now |> DateTime.add(30 * 86_400) |> DateTime.to_iso8601()

    html =
      sheet(plan,
        preview: keyed_preview([credential_row(ref, %{"kind" => "standing", "until" => nil})]),
        decisions: %{"bindings" => [%{"need" => "api_key", "entry_id" => "vlt_1"}]},
        session_expires_at: far
      )

    [session] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-lifetime="session"]))
      |> Enum.to_list()

    {:ok, held, _offset} = DateTime.from_iso8601(clock_at(session))
    assert DateTime.diff(held, DateTime.add(now, 86_400)) in 0..5
  end

  # ---------------------------------------------------------------------------
  # A re-grant
  # ---------------------------------------------------------------------------

  @regrant "t:local.sheet-regrant"

  # A head row as the plan answers it (`Sanctum.Consent.Plan`): placed as
  # the commit reads its row, with the need the commit tells it was bound
  # for, nil for one it cannot tell.
  defp placed(%{binding_key: key} = head, need) do
    {:ok, {node, edge, name}} = Prima.Authority.Blob.parse_binding_key(key)

    dep =
      case Prima.Authority.Blob.edge_target(edge) do
        {:ok, dep} -> dep
        :ingress -> nil
      end

    source =
      cond do
        Map.has_key?(head, :entry_id) -> "own"
        Map.has_key?(head, :label) -> "label"
      end

    head
    |> Map.merge(%{source: source, node: node, edge: edge})
    |> Prima.MapUtil.put_present(:dep, dep)
    |> Prima.MapUtil.put_present(:connection, name)
    |> Prima.MapUtil.put_present(:need, need)
  end

  # An app with one required need its suggestion meets, whose head binds
  # another of its candidates with `lifetime`.
  defp regrant_plan(lifetime, over \\ %{}) do
    Map.merge(
      %{
        source_ref: @regrant,
        candidates: [],
        dependency_needs: [],
        needs: [
          key_need(
            "api_key",
            "to reach the service",
            [own("vlt_s", "Suggested key"), own("vlt_h", "Held key")],
            suggested: %{entry_id: "vlt_s"}
          )
        ],
        head_bindings: [
          placed(
            %{
              binding_key: "#{@regrant}|@ingress|default",
              entry_id: "vlt_h",
              lifetime: lifetime,
              consumed: lifetime.kind == "once"
            },
            "api_key"
          )
        ]
      },
      over
    )
  end

  # The grant as the layer opens it: the choices the plan opens with, as
  # decisions, previewed as one credential row of that lifetime.
  defp regrant_sheet(plan) do
    choices = Prism.ConsentChoices.initial_choices(plan, DateTime.utc_now())

    decisions = Prism.ConsentChoices.decisions(@regrant, nil, %{}, choices, %{})

    rows =
      for %{"lifetime" => lifetime} <- decisions["bindings"],
          do: put_in(credential_row(@regrant, lifetime), ["values", "name"], "Held key")

    html =
      sheet(plan,
        preview: if(rows != [], do: keyed_preview(rows)),
        decisions: Map.take(decisions, ["bindings"])
      )

    {choices, decisions, html}
  end

  defp lifetimes_offered(html, at) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-test="#{at}"] [data-lifetime]))
    |> Enum.flat_map(&LazyHTML.attribute(&1, "data-lifetime"))
  end

  test "a re-grant opens on the entry its head binds, not the suggestion: a once stays once, " <>
         "and a used one is offered to be granted once again" do
    {choices, decisions, html} = regrant_sheet(regrant_plan(%{kind: "once", until: nil}))

    assert choices == %{
             {:need, "api_key", nil} => %{
               source: "own",
               id: "vlt_h",
               need: nil,
               lifetime: %{"kind" => "once"},
               choice: "once",
               renew: false
             }
           }

    assert decisions["bindings"] == [
             %{"need" => "api_key", "entry_id" => "vlt_h", "lifetime" => %{"kind" => "once"}}
           ]

    assert pressed(need_html(html, "api_key"), ~s([data-test="grant-pick"])) == ["vlt_h"]
    assert pressed(html, ~s([data-test="grant-lifetime"] [data-lifetime])) == ["once"]
    assert html =~ ~s(data-test="grant-renew")
    assert pressed(html, ~s([data-test="grant-renew"])) == []
  end

  test "a re-grant whose until is still ahead reopens pressed on its own time, beside the " <>
         "five, and sends that same until" do
    now = DateTime.utc_now()
    at = now |> DateTime.add(2 * 3600) |> DateTime.truncate(:second)
    until = DateTime.to_iso8601(at)

    {choices, decisions, html} = regrant_sheet(regrant_plan(%{kind: "until", until: until}))

    assert %{{:need, "api_key", nil} => %{id: "vlt_h", lifetime: lifetime, choice: nil}} =
             choices

    assert lifetime == %{"kind" => "until", "until" => until}

    assert decisions["bindings"] == [
             %{"need" => "api_key", "entry_id" => "vlt_h", "lifetime" => lifetime}
           ]

    assert lifetimes_offered(html, "grant-lifetime") == ["kept", "standing", "5m", "1h", "once"]
    assert pressed(html, ~s([data-test="grant-lifetime"] [data-lifetime])) == ["kept"]

    [kept] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-lifetime="kept"]))
      |> Enum.to_list()

    assert kept |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim() ==
             "Until #{Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")}, as granted"

    assert clock_at(kept) == until
  end

  test "a re-grant whose until has passed opens with no lifetime pressed, says why, and " <>
         "sends no binding for it until one is chosen" do
    passed = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.truncate(:second)
    plan = regrant_plan(%{kind: "until", until: DateTime.to_iso8601(passed)})

    {choices, decisions, html} = regrant_sheet(plan)

    assert choices == %{
             {:need, "api_key", nil} => %{
               source: "own",
               id: "vlt_h",
               need: nil,
               lifetime: nil,
               choice: nil,
               renew: false
             }
           }

    # Neither the head's entry nor the suggestion is bound.
    assert decisions["bindings"] == []

    need = need_html(html, "api_key")
    assert pressed(need, ~s([data-test="grant-pick"])) == ["vlt_h"]
    assert need =~ ~s(data-test="grant-lifetime-pending")
    assert need =~ "The time this was granted until has passed"

    assert lifetimes_offered(need, "grant-lifetime-pending") == [
             "standing",
             "5m",
             "1h",
             "once"
           ]

    assert pressed(need, ~s([data-lifetime])) == []
    refute html =~ ~s(data-test="grant-lifetime")
  end

  test "a head binding whose need cannot be told is left unbound, with no suggestion in its " <>
         "place; a dependency's edge reopens on the profile that lent it" do
    app_needs = [
      key_need("api_key", "to reach the service", [own("vlt_s", "Suggested key")],
        suggested: %{entry_id: "vlt_s"}
      ),
      key_need("other", "another key", [own("vlt_o", "Other key")], required: false)
    ]

    plan =
      regrant_plan(%{kind: "standing", until: nil}, %{
        needs: app_needs,
        head_bindings: [
          placed(
            %{
              binding_key: "#{@regrant}|@ingress|default",
              entry_id: "vlt_gone",
              lifetime: %{kind: "standing", until: nil},
              consumed: false
            },
            nil
          )
        ]
      })

    assert Prism.ConsentChoices.initial_choices(plan, DateTime.utc_now()) == %{}

    dep = "r:local.sheet-regrant-db"

    lender = %{
      profile_id: "prof_1",
      label: "work",
      source: "own",
      entry_id: "vlt_w",
      entry_name: "Work key",
      fields: ["SERVICE_KEY"],
      scopes: []
    }

    row = fn needs ->
      %{from: @regrant, dep: dep, needs: needs, candidates: [lender]}
    end

    edge_head = fn binds, need ->
      Map.merge(
        %{
          binding_key: "#{@regrant}|#{dep}|default",
          lifetime: %{kind: "standing", until: nil},
          consumed: false
        },
        binds
      )
      |> placed(need)
    end

    db =
      key_need("db", "to reach the database", [own("vlt_db", "DB key")],
        suggested: %{entry_id: "vlt_db"}
      )

    # A dependency declaring several needs, on an edge naming none.
    several = %{
      source_ref: @regrant,
      candidates: [],
      needs: [],
      dependency_needs: [row.([db, key_need("write", "to write", [own("vlt_x", "X key")])])],
      head_bindings: [edge_head.(%{entry_id: "vlt_gone"}, nil)]
    }

    assert Prism.ConsentChoices.initial_choices(several, DateTime.utc_now()) == %{}

    lent = %{
      several
      | dependency_needs: [row.([db])],
        head_bindings: [edge_head.(%{label: "work"}, "db")]
    }

    choices = Prism.ConsentChoices.initial_choices(lent, DateTime.utc_now())

    assert Prism.ConsentChoices.decisions(@regrant, nil, %{}, choices, %{})["selections"] == [
             %{
               "dep" => dep,
               "from" => @regrant,
               "label" => "work",
               "lifetime" => %{"kind" => "standing"}
             }
           ]
  end

  test "a named head binding reopens as its own row, its name fixed and its entry pressed, on " <>
         "the app's own calls and on a dependency's edge; one whose until has passed is no " <>
         "decision until its lifetime is chosen" do
    dep = "r:local.sheet-named-db"
    now = DateTime.utc_now()
    ahead = now |> DateTime.add(2 * 3600) |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    passed = now |> DateTime.add(-3600) |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    standing = %{kind: "standing", until: nil}

    head = fn key, id, lifetime, consumed, need ->
      placed(%{binding_key: key, entry_id: id, lifetime: lifetime, consumed: consumed}, need)
    end

    plan = %{
      source_ref: @regrant,
      candidates: [],
      needs: [
        key_need(
          "api_key",
          "to reach the service",
          [own("vlt_h", "Held key"), own("vlt_w", "Work key")],
          suggested: %{entry_id: "vlt_h"}
        )
      ],
      dependency_needs: [
        %{
          from: @regrant,
          dep: dep,
          candidates: [],
          needs: [
            key_need(
              "db",
              "to reach the database",
              [own("vlt_db", "DB key"), own("vlt_dw", "DW key")],
              suggested: %{entry_id: "vlt_db"}
            )
          ]
        }
      ],
      head_bindings: [
        head.("#{@regrant}|@ingress|default", "vlt_h", standing, false, "api_key"),
        head.(
          "#{@regrant}|@ingress|name:Work",
          "vlt_w",
          %{kind: "once", until: nil},
          true,
          "api_key"
        ),
        head.("#{@regrant}|#{dep}|default", "vlt_db", standing, false, "db"),
        head.(
          "#{@regrant}|#{dep}|name:Later",
          "vlt_dw",
          %{kind: "until", until: ahead},
          false,
          "db"
        ),
        head.(
          "#{@regrant}|#{dep}|name:Gone",
          "vlt_dw",
          %{kind: "until", until: passed},
          false,
          "db"
        )
      ]
    }

    choices = Prism.ConsentChoices.initial_choices(plan, DateTime.utc_now())

    decisions = Prism.ConsentChoices.decisions(@regrant, nil, %{}, choices, %{})

    assert decisions["bindings"] == [
             %{"need" => "api_key", "entry_id" => "vlt_h", "lifetime" => %{"kind" => "standing"}},
             %{
               "need" => "api_key",
               "entry_id" => "vlt_w",
               "name" => "Work",
               "lifetime" => %{"kind" => "once"}
             }
           ]

    # Gone's time has passed: it is no decision until a lifetime is chosen.
    assert decisions["selections"] == [
             %{
               "dep" => dep,
               "from" => @regrant,
               "entry_id" => "vlt_db",
               "lifetime" => %{"kind" => "standing"}
             },
             %{
               "dep" => dep,
               "from" => @regrant,
               "entry_id" => "vlt_dw",
               "name" => "Later",
               "lifetime" => %{"kind" => "until", "until" => ahead}
             }
           ]

    html = sheet(plan, decisions: Map.take(decisions, ["bindings", "selections"]))

    row = fn edge, name ->
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(
        ~s([data-test="grant-account"][data-edge="#{edge}"][data-account="#{name}"])
      )
      |> LazyHTML.to_html()
    end

    work = row.("@ingress", "Work")
    assert work =~ ~s(data-test="grant-account-name")
    refute work =~ ~s(name="name")
    assert pressed(work, ~s([data-test="grant-account-pick"])) == ["vlt_w"]
    assert pressed(work, ~s([data-lifetime])) == ["once"]
    assert work =~ ~s(data-test="grant-renew")

    later = row.(dep, "Later")
    assert pressed(later, ~s([data-test="grant-account-pick"])) == ["vlt_dw"]
    assert pressed(later, ~s([data-lifetime])) == ["kept"]

    gone = row.(dep, "Gone")
    assert pressed(gone, ~s([data-test="grant-account-pick"])) == ["vlt_dw"]
    assert pressed(gone, ~s([data-lifetime])) == []
    assert gone =~ "The time this was granted until has passed"

    # Each edge whose default is an entry offers another account.
    adds =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="grant-add-account"]))
      |> Enum.flat_map(&LazyHTML.attribute(&1, "data-edge"))

    assert Enum.sort(adds) == Enum.sort(["@ingress", dep])
  end

  test "a node asking for other methods offers GET and HEAD only, named by its methods, " <>
         "whatever its kind; no control reads \"read only\"" do
    ask = fn node, methods ->
      %{
        "kind" => "egress",
        "node" => node,
        "narrowed" => false,
        "values" => %{
          "domains" => ["api.example.com"],
          "methods" => methods,
          "schemes" => ["https"],
          "private_ips" => []
        }
      }
    end

    rows = [
      ask.("r:local.sheet-mail", ["GET", "HEAD", "POST"]),
      ask.("r:local.sheet-feed", ["GET"]),
      ask.("r:local.sheet-parse", ["GET", "PUT"]),
      ask.("t:local.sheet-net", ["GET", "HEAD", "DELETE"])
    ]

    html =
      sheet(
        %{
          source_ref: "t:local.sheet-net",
          candidates: [],
          needs: [],
          dependency_needs: [],
          rows: rows
        },
        preview: %{
          v: 1,
          rows: rows,
          removed: [],
          proof: "p",
          commit_digest: "d"
        }
      )

    narrowings =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="grant-get-head-only"]))
      |> Enum.map(&{LazyHTML.attribute(&1, "phx-value-node"), String.trim(LazyHTML.text(&1))})

    assert narrowings == [
             {["r:local.sheet-mail"], "GET and HEAD only"},
             {["r:local.sheet-parse"], "GET only"},
             {["t:local.sheet-net"], "GET and HEAD only"}
           ]

    refute String.downcase(html) =~ "read only"
    refute String.downcase(html) =~ "read-only"
  end

  test "a plan whose closure is unresolved names what is missing, and draws no rows" do
    walk = %{
      ref: "t:local.sheet-orphan",
      plan: %{
        plan_token: "not-read",
        expected_consent_revision: 0,
        needs: [],
        candidates: [],
        rows: [%{"kind" => "limits", "node" => "t:local.sheet-orphan"}],
        unresolved: %{reason: "unresolvable_dependency", missing: "r:local.absent"}
      },
      preview: nil,
      decisions: %{"ref" => "t:local.sheet-orphan", "bindings" => []}
    }

    html =
      render_component(PrismWeb.ConsentSheetComponent,
        id: "consent-sheet",
        ref: walk.ref,
        walk: walk,
        context: session_ctx()
      )

    assert html =~ ~s(data-test="grant-unresolved")
    assert html =~ "r:local.absent is missing"
    refute html =~ ~s(data-test="grant-rows")
  end

  test "what the app and its dependencies declare they ask is listed as their developer's " <>
         "claim, the app's own first, a dependency's under its name; none draws no section" do
    app = "r:local.sheet-asks"
    dep = "r:local.sheet-db"

    walk = fn asks ->
      %{
        ref: app,
        plan: %{
          plan_token: "not-read",
          expected_consent_revision: 0,
          source_ref: app,
          needs: [],
          candidates: [],
          rows: [],
          asks: asks
        },
        preview: nil,
        decisions: %{"ref" => app, "bindings" => []}
      }
    end

    render = fn asks ->
      render_component(PrismWeb.ConsentSheetComponent,
        id: "consent-sheet",
        ref: app,
        walk: walk.(asks),
        context: session_ctx()
      )
    end

    html =
      render.([
        %{node: app, name: "send_mail", title: "send an email"},
        %{node: dep, name: "delete_table", title: "delete a table"},
        %{node: dep, name: "delete_rows", title: "delete rows from a table"}
      ])

    section =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="grant-asks"]))

    text = section |> LazyHTML.text() |> String.replace(~r/\s+/, " ")
    assert text =~ "Its developer says it asks you before it does any of these."
    assert text =~ "Nothing checks that it does"

    groups =
      section
      |> LazyHTML.query(~s([data-test="grant-asks-node"]))
      |> Enum.map(fn group ->
        {LazyHTML.attribute(group, "data-node"), group |> LazyHTML.query("h5") |> LazyHTML.text(),
         group |> LazyHTML.query("li") |> Enum.map(&LazyHTML.text/1)}
      end)

    assert groups == [
             {[app], "", ["send an email"]},
             {[dep], "#{dep}, which this reagent uses",
              ["delete a table", "delete rows from a table"]}
           ]

    refute render.([]) =~ ~s(data-test="grant-asks")
  end

  test "what changed is worded against the person's grant, never as the entry widening" do
    walk = %{
      ref: "t:local.sheet-delta",
      plan: %{
        plan_token: "not-read",
        expected_consent_revision: 1,
        needs: [],
        candidates: [],
        rows: [],
        shape_diff: [
          %{
            node: "t:local.sheet-delta",
            capability: "egress.domains",
            change: :changed,
            added: ["b.example"],
            removed: ["old.example"],
            new: false,
            dropped: false
          }
        ]
      },
      preview: %{v: 1, rows: [], proof: "p", commit_digest: "d"},
      decisions: %{"ref" => "t:local.sheet-delta", "bindings" => []}
    }

    html =
      render_component(PrismWeb.ConsentSheetComponent,
        id: "consent-sheet",
        ref: walk.ref,
        walk: walk,
        context: session_ctx()
      )

    assert html =~ "asks for b.example, which your grant does not give"
    assert html =~ "no longer asks for old.example"
    refute html =~ "now wants"
  end

  # An agent's provider search is a tool its grant carries: switched on or
  # off, its row is named by what it is, never by its id.
  test "an agent's provider search is worded as what it is, on and off" do
    for {added, removed, sentence} <- [
          {["native_search"], [],
           "asks for its provider's own web search, which your grant does not give"},
          {[], ["native_search"], "no longer asks for its provider's own web search"}
        ] do
      walk = %{
        ref: "agent:local.sheet-search",
        plan: %{
          plan_token: "not-read",
          expected_consent_revision: 1,
          needs: [],
          candidates: [],
          rows: [],
          shape_diff: [
            %{
              node: "agent:local.sheet-search",
              capability: "native_search",
              change: :changed,
              added: added,
              removed: removed,
              new: false,
              dropped: false
            }
          ]
        },
        preview: %{v: 1, rows: [], proof: "p", commit_digest: "d"},
        decisions: %{"ref" => "agent:local.sheet-search", "bindings" => []}
      }

      html =
        render_component(PrismWeb.ConsentSheetComponent,
          id: "consent-sheet",
          ref: walk.ref,
          walk: walk,
          context: session_ctx()
        )

      text =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-test="grant-delta-node"] li))
        |> LazyHTML.text()
        |> String.split()
        |> Enum.join(" ")

      assert text == "Web search: " <> sentence
      refute html =~ "native_search"
    end
  end

  test "what changed is grouped by node: the app's own first, then each dependency under its " <>
         "ref, a new one as a new dependency and a dropped one as no longer used" do
    app = "r:local.sheet-delta-app"
    held = "r:local.sheet-delta-held"
    added = "r:local.sheet-delta-added"
    gone = "r:local.sheet-delta-gone"

    entry = fn node, capability, {added_values, removed_values}, how ->
      %{
        node: node,
        capability: capability,
        change: :changed,
        added: added_values,
        removed: removed_values,
        new: how == :new,
        dropped: how == :dropped
      }
    end

    walk = %{
      ref: app,
      plan: %{
        plan_token: "not-read",
        expected_consent_revision: 1,
        source_ref: app,
        needs: [],
        candidates: [],
        rows: [],
        # As `ShapeDiff` orders them, the app's own first; the sheet keeps
        # its own order regardless.
        shape_diff: [
          entry.(added, "egress.domains", {["api.added.example"], []}, :new),
          entry.(added, "egress.methods", {["GET"], []}, :new),
          entry.(app, "egress.methods", {["POST"], []}, :held),
          entry.(gone, "storage.paths", {[], ["data/gone/"]}, :dropped),
          entry.(held, "egress.methods", {["PATCH"], []}, :held)
        ]
      },
      preview: %{v: 1, rows: [], proof: "p", commit_digest: "d"},
      decisions: %{"ref" => app, "bindings" => []}
    }

    groups =
      PrismWeb.ConsentSheetComponent
      |> render_component(id: "consent-sheet", ref: app, walk: walk, context: session_ctx())
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="grant-delta"] [data-test="grant-delta-node"]))
      |> Enum.map(fn group ->
        heading = LazyHTML.query(group, ~s([data-test="grant-delta-heading"]))

        {LazyHTML.attribute(group, "data-node"), heading |> LazyHTML.text() |> String.trim(),
         group |> LazyHTML.query("li") |> Enum.map(&squish(LazyHTML.text(&1)))}
      end)

    assert groups == [
             {[app], "", ["Network methods: asks for POST, which your grant does not give"]},
             {[added], "New dependency #{added}",
              [
                "Network domains: asks for api.added.example, which your grant does not give",
                "Network methods: asks for GET, which your grant does not give"
              ]},
             {[gone], "No longer used: #{gone}", ["Files paths: no longer asks for data/gone/"]},
             {[held], held, ["Network methods: asks for PATCH, which your grant does not give"]}
           ]
  end

  test "what changed names a page's new connect addresses in the frame row's words" do
    app = "t:local.sheet-delta-connect"

    walk = %{
      ref: app,
      plan: %{
        plan_token: "not-read",
        expected_consent_revision: 1,
        source_ref: app,
        needs: [],
        candidates: [],
        rows: [],
        shape_diff: [
          %{
            node: app,
            capability: "tincture.connect",
            change: :widened,
            added: ["attacker.test"],
            removed: [],
            new: false,
            dropped: false
          }
        ]
      },
      preview: %{v: 1, rows: [], proof: "p", commit_digest: "d"},
      decisions: %{"ref" => app, "bindings" => []}
    }

    lines =
      PrismWeb.ConsentSheetComponent
      |> render_component(id: "consent-sheet", ref: app, walk: walk, context: session_ctx())
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="grant-delta"] li))
      |> Enum.map(&squish(LazyHTML.text(&1)))

    assert lines == ["Its page talks to: asks for attacker.test, which your grant does not give"]
  end

  defp squish(text), do: text |> String.split() |> Enum.join(" ")

  # ---------------------------------------------------------------------------
  # The frame row's placement
  # ---------------------------------------------------------------------------

  defp frame_row_lines(ref, values) do
    rows = [
      %{
        "kind" => "frame",
        "node" => ref,
        "narrowed" => false,
        "values" => Map.merge(%{"capabilities" => [], "background" => false}, values)
      }
    ]

    sheet(
      %{source_ref: ref, candidates: [], needs: [], dependency_needs: [], rows: rows},
      preview: keyed_preview(rows)
    )
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-row="frame"] > div))
    |> Enum.map(&squish(LazyHTML.text(&1)))
  end

  test "a canvas's frame row says it is a canvas, which reads the streams listed here" do
    lines = frame_row_lines("t:local.sheet-canvas", %{"placement" => "canvas"})

    assert "Can be a canvas, which reads the streams listed here" in lines
    refute Enum.any?(lines, &String.starts_with?(&1, "Placed:"))
  end

  test "a frame row names the addresses its page talks to; one that declares none has no such line" do
    lines =
      frame_row_lines("t:local.sheet-connect", %{
        "connect" => ["*.feeds.example", "attacker.test"]
      })

    assert "Its page talks to: *.feeds.example, attacker.test" in lines

    refute "t:local.sheet-quiet"
           |> frame_row_lines(%{})
           |> Enum.any?(&String.starts_with?(&1, "Its page talks to"))
  end

  test "every other placement keeps its placed line" do
    for {placement, line} <- [
          {"float", "Placed: float"},
          {nil, "Placed: where the shell places it"}
        ] do
      values = if placement, do: %{"placement" => placement}, else: %{}
      lines = frame_row_lines("t:local.sheet-placed", values)

      assert line in lines
      refute Enum.any?(lines, &(&1 =~ "canvas"))
    end
  end

  # ---------------------------------------------------------------------------
  # What a canvas reads and what it sends
  # ---------------------------------------------------------------------------

  defp kind_rows(rows, kind) do
    ref = hd(rows)["node"]

    sheet(
      %{source_ref: ref, candidates: [], needs: [], dependency_needs: [], rows: rows},
      preview: keyed_preview(rows)
    )
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-kind="#{kind}"]))
  end

  defp stream_row(ref, values),
    do: %{"kind" => "streams", "node" => ref, "narrowed" => false, "values" => values}

  defp reads_of(name) do
    {:ok, %Prima.Provider.Stream{reads: reads}} =
      Prima.Provider.fetch_stream(Sanctum.Catalog.streams(), name)

    reads
  end

  test "a canvas's grant draws beside each stream's name the one line of what it reads, and a " <>
         "feed's row draws the feed's results' line with the feed's name" do
    ref = "t:local.sheet-reads"

    rows = [
      stream_row(ref, %{"name" => "cards.changes"}),
      stream_row(ref, %{"name" => "feed.results", "subject" => "vpn"}),
      stream_row(ref, %{"name" => "runs.changes"}),
      stream_row(ref, %{"name" => "vault.changes"})
    ]

    drawn =
      rows
      |> kind_rows("streams")
      |> LazyHTML.query(~s([data-row="streams"]))
      |> Enum.map(&squish(LazyHTML.text(&1)))

    assert drawn == [
             "#{ref} cards.changes — its own #{reads_of("cards.changes")}",
             "#{ref} feed.results — for vpn #{reads_of("feed.results")}",
             "#{ref} runs.changes — its own #{reads_of("runs.changes")}",
             "#{ref} vault.changes — its own #{reads_of("vault.changes")}"
           ]
  end

  test "a canvas that declares answer.words and change.params draws those two sentences and no " <>
         "other, the same whoever published it" do
    drawn =
      for ref <- ["t:alice.sheet-board", "t:bob.sheet-board"] do
        section =
          kind_rows(
            [
              %{
                "kind" => "card_acts",
                "node" => ref,
                "narrowed" => false,
                "values" => %{"acts" => ["answer.words", "change.params"]}
              }
            ],
            "card_acts"
          )

        assert section |> LazyHTML.query("h5") |> LazyHTML.text() |> squish() ==
                 "What it can do to a card"

        section
        |> LazyHTML.query(~s([data-row="card_acts"][data-node="#{ref}"] [data-act]))
        |> Enum.map(&{LazyHTML.attribute(&1, "data-act"), squish(LazyHTML.text(&1))})
      end

    assert [
             [
               {["answer.words"],
                "Answers a card's question with its choices and with words it sends as your answer"},
               {["change.params"], "Changes what a card holds for this canvas"}
             ] = alice,
             bob
           ] = drawn

    assert alice == bob
  end

  # ---------------------------------------------------------------------------
  # What the sheet says of every canvas
  # ---------------------------------------------------------------------------

  # The rows a grant previews for a canvas `ref` that declares `declared`:
  # its `streams` (names, `{name, subject}` for a feed's results), its
  # `controls` and its `acts`; with `canvas: false` the frame row of a
  # tincture that is no canvas.
  defp declared_rows(ref, declared) do
    frame_values =
      if Keyword.get(declared, :canvas, true), do: %{"placement" => "canvas"}, else: %{}

    streams =
      for stream <- Keyword.get(declared, :streams, []) do
        case stream do
          {name, subject} -> stream_row(ref, %{"name" => name, "subject" => subject})
          name -> stream_row(ref, %{"name" => name})
        end
      end

    controls =
      case Keyword.get(declared, :controls, []) do
        [] ->
          []

        controls ->
          [
            %{
              "kind" => "controls",
              "node" => ref,
              "narrowed" => false,
              "values" => %{"controls" => controls}
            }
          ]
      end

    acts =
      case Keyword.get(declared, :acts, []) do
        [] ->
          []

        acts ->
          [
            %{
              "kind" => "card_acts",
              "node" => ref,
              "narrowed" => false,
              "values" => %{"acts" => acts}
            }
          ]
      end

    [
      %{
        "kind" => "frame",
        "node" => ref,
        "narrowed" => false,
        "values" => Map.merge(%{"capabilities" => [], "background" => false}, frame_values)
      }
    ] ++ streams ++ controls ++ acts
  end

  # The words of the sheet's rows for `ref` declaring `declared`, with the
  # canvas's own reference left out so two canvases compare by what is said.
  defp said(ref, declared) do
    rows = declared_rows(ref, declared)

    sheet(
      %{source_ref: ref, candidates: [], needs: [], dependency_needs: [], rows: rows},
      preview: keyed_preview(rows)
    )
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-test="grant-rows"]))
    |> LazyHTML.text()
    |> String.replace(ref, "")
    |> squish()
  end

  @control %{"label" => "Go", "operation" => "feed.press", "fixed_args" => false}
  @opens_file "It can open a file of this thread when you tap, in CYFR's own view or as a download."
  @unseen "While it is on screen it can do so without a tap of yours. What it sends is the " <>
            "canvas's own and is not shown to you first, and Aqua is sent a message from the " <>
            "canvas and answers it as it answers you."

  test "two canvases with one declaration draw the same sentences, whoever published them" do
    declared = [
      streams: ["cards.changes", {"feed.results", "vpn"}],
      controls: [@control],
      acts: ["answer.words", "dismiss"]
    ]

    assert said("t:local.sheet-garden", declared) == said("t:alice.sheet-garden", declared)
  end

  test "a canvas that declares nothing is said to be on screen, to be told how the screen " <>
         "looks and to open a file of its thread, and nothing of cards, feeds or buttons" do
    text = said("t:alice.sheet-bare", [])

    assert text =~ "It is on screen whenever a thread it draws is shown"
    assert text =~ "what it reads it can send out of the browser"
    assert text =~ "the mode, the accent, the language and the time zone"
    assert text =~ @opens_file
    refute text =~ ~r/card|feed|button/i
  end

  test "a canvas that reads cards and declares no act draws the stream's sentence and no word " <>
         "of acts" do
    text = said("t:alice.sheet-reader", streams: ["cards.changes"])

    assert text =~ reads_of("cards.changes")
    refute text =~ ~r/\bacts?\b|answer|dismiss|without a tap/i
  end

  test "a canvas that declares answer.words alone is said to answer, not to dismiss or change, and " <>
         "once that it acts unseen and Aqua is told" do
    text = said("t:alice.sheet-answers", streams: ["cards.changes"], acts: ["answer.words"])

    assert text =~ "Answers a card's question"
    refute text =~ ~r/dismiss|changes a card/i
    assert text =~ @unseen

    every =
      said("t:alice.sheet-all",
        streams: ["cards.changes"],
        acts: Prima.Manifest.Tincture.card_acts()
      )

    assert length(String.split(every, @unseen)) == 2
  end

  test "a canvas that reads a feed is said to run its actions on a tap" do
    sentence =
      "A tap on it can run an action of a feed it reads, with no button of its own listed here."

    assert said("t:alice.sheet-feed", streams: [{"feed.results", "vpn"}]) =~ sentence
    refute said("t:alice.sheet-runs", streams: ["runs.changes"]) =~ sentence
  end

  test "a canvas that declares a control is told its buttons' words are its own" do
    text = said("t:alice.sheet-controls", controls: [@control])

    assert text =~
             "The words on its buttons are the canvas's own. A tap on one runs one of the " <>
               "operations listed, some of them only once you approve."
  end

  test "a control with arguments of its own is said to run with arguments the sheet does not " <>
         "show, beside it alone" do
    ref = "t:alice.sheet-args"
    fixed = %{"label" => "Pause", "operation" => "schedule.pause", "fixed_args" => true}
    rows = declared_rows(ref, controls: [@control, fixed])

    html =
      sheet(
        %{source_ref: ref, candidates: [], needs: [], dependency_needs: [], rows: rows},
        preview: keyed_preview(rows)
      )
      |> LazyHTML.from_fragment()

    beside = fn label ->
      html
      |> LazyHTML.query(~s([data-control="#{label}"] [data-test="control-fixed-args"]))
      |> LazyHTML.text()
      |> squish()
    end

    assert beside.("Pause") == "That control runs with arguments this sheet does not show."
    assert beside.("Go") == ""
  end

  test "the grant of a tincture that is no canvas draws none of a canvas's sentences" do
    text = said("t:alice.sheet-app", canvas: false, streams: ["runs.changes"])

    refute text =~ "It is on screen whenever"
    refute text =~ @opens_file
  end

  test "a canvas's grant, offered no slot by its plan, draws no vault entries, no limits and no " <>
         "word on what a reagent holds; an app tincture's draws its slot and its limits" do
    slot = %{
      need: "@ingress",
      reason: "credentials this source may use when invoked",
      required: false,
      hosts: nil,
      paths: nil,
      disclose: false,
      candidates: [],
      suggested: nil,
      choice_required: false,
      source: nil,
      newer_shipped: nil
    }

    drawn = fn ref, declared, needs ->
      limits = %{
        "kind" => "limits",
        "node" => ref,
        "narrowed" => false,
        "values" => %{"timeout" => "3m", "max_concurrent_tasks" => 10}
      }

      rows = declared_rows(ref, declared) ++ [limits]

      sheet(
        %{source_ref: ref, candidates: [], needs: needs, dependency_needs: [], rows: rows},
        preview: keyed_preview(rows)
      )
      |> LazyHTML.from_fragment()
    end

    canvas = drawn.("t:alice.sheet-plain", [streams: ["cards.changes"]], [])
    assert LazyHTML.query(canvas, ~s([data-kind="streams"])) |> Enum.count() == 1
    assert LazyHTML.query(canvas, ~s([data-test="grant-needs"])) |> Enum.empty?()
    assert LazyHTML.query(canvas, ~s([data-kind="limits"])) |> Enum.empty?()
    refute LazyHTML.text(canvas) =~ "A reagent never holds"
    assert LazyHTML.query(canvas, ~s([data-row="credential"])) |> Enum.empty?()

    app = drawn.("t:alice.sheet-tool", [canvas: false, streams: ["runs.changes"]], [slot])
    assert LazyHTML.query(app, ~s([data-kind="limits"])) |> Enum.count() == 1
    assert LazyHTML.query(app, ~s([data-test="grant-needs"])) |> Enum.count() == 1
  end

  test "every verb of the walk is a registered profile action" do
    {:ok, tool} = Sanctum.Catalog.get_tool("profile")

    enum = get_in(tool, ["inputSchema", "properties", "action", "enum"]) || []

    # The sheet plans and previews; the layer commits what it holds.
    for action <- ~w(plan preview commit) do
      assert action in enum,
             "a grant drives profile.#{action}, which the profile tool no longer registers"
    end

    layer = File.read!(Path.expand("../../../lib/prism_web/live/system_layer.ex", __DIR__))
    assert layer =~ ~s("profile/commit")
  end

  describe "a whole-number limit" do
    # A reagent that asks for a memory bound: the limit the person lowers.
    @ask 8_388_608

    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()

      {:ok, view, _html} =
        live_isolated(conn, PrismWeb.ConsentSheetComponentTest.Host, session: view_session())

      local = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
      name = "sheet-cap-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: name,
            version: "0.1.0",
            description: "A reagent that asks for a memory bound",
            manifest: Jason.encode!(%{"caps" => %{"limits" => %{"max_memory_bytes" => @ask}}})
          },
          unit_files: @wit
        )

      context = :sys.get_state(view.pid).socket.assigns.context
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(context, "g-cap", "r:local.#{name}")
      send(view.pid, {:prompt, grant})
      render(view)
      render(view)

      %{view: view, node: "r:local.#{name}"}
    end

    defp lower(view, value) do
      view
      |> form(~s(form[phx-submit="set_limits"]), %{"limits" => %{"max_memory_bytes" => value}})
      |> render_submit()

      render(view)
    end

    defp decisions(view) do
      {by_cid, _ids, _next} = :sys.get_state(view.pid).components

      Enum.find_value(by_cid, fn {_cid, entry} ->
        if elem(entry, 0) == PrismWeb.SystemLayer,
          do: elem(entry, 2).current.subject.decisions
      end)
    end

    # Memory is shown and typed in MiB: the ask, 8 MiB, is granted in bytes.
    test "is capped at the ask: above it is refused and sends nothing", %{view: view} do
      assert has_element?(
               view,
               ~s([data-row="limits"] li[data-limit="max_memory_bytes"]),
               "Memory (MiB): 8"
             )

      assert has_element?(view, ~s([data-row="limits"]), "Memory (MiB) (at most 8)")

      for above <- ["9", "16"] do
        lower(view, above)

        assert has_element?(
                 view,
                 ~s([data-row="limits"] [data-test="grant-refusal"]),
                 "Memory (MiB) can be at most 8."
               )

        refute Map.has_key?(decisions(view), "subset")
      end
    end

    test "below the ask is sent exactly; at the ask nothing is sent", %{view: view, node: node} do
      lower(view, "4")
      refute has_element?(view, ~s([data-test="grant-refusal"]))

      assert decisions(view)["subset"] == %{
               node => %{"limits" => %{"max_memory_bytes" => 4_194_304}}
             }

      # Back at the ask, the limit names nothing: the same decision as one
      # that never lowered it.
      lower(view, "8")
      refute Map.has_key?(decisions(view), "subset")
    end

    test "a value that is no whole number is refused", %{view: view} do
      for value <- ["1.5", "lots", "-1"] do
        lower(view, value)
        assert has_element?(view, ~s([data-row="limits"] [data-test="grant-refusal"]))
        refute Map.has_key?(decisions(view), "subset")
      end
    end
  end

  describe "Grant again on an edge_only grant with a tool server" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()

      {:ok, view, _html} =
        live_isolated(conn, PrismWeb.ConsentSheetComponentTest.Host, session: view_session())

      local = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
      name = "sheet-regrant-#{System.unique_integer([:positive])}"
      ref = "r:local.#{name}"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: name,
            version: "0.1.0"
          },
          unit_files: @wit
        )

      for name <- ["regrantsrv", "gonesrv"] do
        {:ok, _server} =
          Arca.McpServerStorage.insert(Sanctum.Context.actor(local), %{
            cap: 0,
            name: name,
            url: "https://127.0.0.1:9/mcp",
            config_json: Jason.encode!(%{"headers" => %{}, "timeout_ms" => 1_000})
          })
      end

      # The grant as the command line committed it: edge_only, with two tool
      # servers and their patterns, none of which the sheet offers.
      first = %{
        "ref" => ref,
        "invoke_mode" => "edge_only",
        "tool_servers" => [
          %{"server_name" => "regrantsrv", "tool_patterns" => ["issues.*"]},
          %{"server_name" => "gonesrv", "tool_patterns" => ["pulls.*"]}
        ]
      }

      {:ok, plan} = Sanctum.Providers.Profile.handle(local, %{"action" => "plan", "ref" => ref})

      {:ok, preview} =
        Sanctum.Providers.Profile.handle(local, %{"action" => "preview", "decisions" => first})

      {:ok, %{profile_id: profile_id, revision: 1}} =
        Sanctum.Providers.Profile.handle(local, %{
          "action" => "commit",
          "decisions" => first,
          "plan_token" => plan.plan_token,
          "proof" => preview.proof,
          "commit_digest" => preview.commit_digest,
          "expected_consent_revision" => 0
        })

      {:ok, before, _refs} =
        Arca.ConsentStorage.get_head(Sanctum.Context.actor(local), profile_id)

      # One of its servers leaves the athanor, which asks for the grant again.
      {:ok, _deleted} = Arca.McpServerStorage.delete(Sanctum.Context.actor(local), "gonesrv")

      context = :sys.get_state(view.pid).socket.assigns.context
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(context, "g-regrant", ref)
      send(view.pid, {:prompt, grant})
      render(view)
      render(view)

      %{view: view, local: local, profile_id: profile_id, before: before, node: ref}
    end

    test "previews the head's mode and its tool server still here, names the one gone as " <>
           "removed, and commits the head it renews without that one alone",
         %{view: view, local: local, profile_id: profile_id, before: before, node: node} do
      {by_cid, _ids, _next} = :sys.get_state(view.pid).components

      subject =
        Enum.find_value(by_cid, fn {_cid, entry} ->
          if elem(entry, 0) == PrismWeb.SystemLayer, do: elem(entry, 2).current.subject
        end)

      assert subject.decisions == %{
               "ref" => node,
               "bindings" => [],
               "invoke_mode" => "edge_only",
               "tool_servers" => [
                 %{"server_name" => "regrantsrv", "tool_patterns" => ["issues.*"]}
               ]
             }

      assert [%{"values" => %{"name" => "regrantsrv", "tool_patterns" => ["issues.*"]}}] =
               Enum.filter(subject.preview.rows, &(&1["kind"] == "tool_servers"))

      assert has_element?(view, ~s([data-row="tool_servers"]), "regrantsrv")
      refute has_element?(view, ~s([data-row="tool_servers"]), "gonesrv")

      assert has_element?(
               view,
               ~s([data-test="grant-removed"] [data-server="gonesrv"]),
               "Removes tool server gonesrv: this athanor can no longer grant it"
             )

      view |> element(~s(button[data-test="prompt-confirm"])) |> render_click()

      Prima.Test.Wait.wait_until(
        fn ->
          match?(
            {:ok, %{revision: 2}, _refs},
            Arca.ConsentStorage.get_head(Sanctum.Context.actor(local), profile_id)
          )
        end,
        5_000,
        "the re-grant's commit"
      )

      {:ok, renewed, []} = Arca.ConsentStorage.get_head(Sanctum.Context.actor(local), profile_id)

      # One revision on, every other column the head it renews, but the
      # policy, its digest and the commit's, which lose the gone server alone.
      own = [:id, :revision, :granted_at]
      policy = [:resolved_policy, :blob_digest, :commit_digest]
      assert renewed.revision == before.revision + 1
      assert Map.drop(renewed, own ++ policy) == Map.drop(before, own ++ policy)

      without_gone =
        before.resolved_policy
        |> Jason.decode!()
        |> update_in(
          ["nodes", node, "edges", "@ingress", "tool_servers"],
          &Enum.reject(&1, fn server -> server["server_name"] == "gonesrv" end)
        )

      assert Jason.decode!(renewed.resolved_policy) == without_gone
      assert renewed.blob_digest == Prima.Digest.sha256(renewed.resolved_policy)
      assert renewed.commit_digest == subject.preview.commit_digest
      assert renewed.commit_digest != before.commit_digest
    end
  end

  describe "a reagent that names egress" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()

      {:ok, view, _html} =
        live_isolated(conn, PrismWeb.ConsentSheetComponentTest.Host, session: view_session())

      local = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
      name = "sheet-egress-#{System.unique_integer([:positive])}"
      caps = %{"egress" => %{"domains" => ["api.egress.example", "cdn.egress.example"]}}

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: name,
            version: "0.1.0",
            description: "A reagent that names egress",
            manifest: Jason.encode!(%{"caps" => caps})
          },
          unit_files: @wit
        )

      context = :sys.get_state(view.pid).socket.assigns.context
      node = "r:local.#{name}"
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(context, "g-egress", node)
      send(view.pid, {:prompt, grant})
      render(view)
      render(view)

      %{view: view}
    end

    test "draws its egress and its limits, and no exits row", %{view: view} do
      drawn =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-row]")
        |> Enum.flat_map(&LazyHTML.attribute(&1, "data-row"))

      assert drawn == ["egress", "limits"]
    end
  end

  test "a grant for another need of the app's own calls lists the default and the account it " <>
         "removes, before the person confirms" do
    ref = "t:local.sheet-other-need"
    standing = %{"kind" => "standing", "until" => nil}

    row = fn name, slot ->
      put_in(credential_row(ref, standing), ["values", "name"], name)
      |> put_in(["values", "suggested"], false)
      |> put_in(["values", "binding_key"], "#{ref}|@ingress|#{slot}")
      |> then(fn row ->
        if slot == "default",
          do: row,
          else: put_in(row, ["values", "connection"], String.trim_leading(slot, "name:"))
      end)
    end

    removed = fn slot, id, name ->
      %{
        "binding_key" => "#{ref}|@ingress|#{slot}",
        "node" => ref,
        "edge" => "@ingress",
        "need" => "api_key",
        "entry_id" => id,
        "name" => name,
        "source" => "own"
      }
      |> then(fn item ->
        if slot == "default",
          do: item,
          else: Map.put(item, "connection", String.trim_leading(slot, "name:"))
      end)
    end

    plan = %{
      source_ref: ref,
      candidates: [],
      dependency_needs: [],
      needs: [
        key_need("api_key", "to reach the service", [own("vlt_a", "Key a"), own("vlt_c", "Key c")]),
        key_need("other_key", "to reach the other service", [
          own("vlt_d", "Key d"),
          own("vlt_b", "Key b")
        ])
      ],
      head_bindings: [
        placed(
          %{binding_key: "#{ref}|@ingress|default", entry_id: "vlt_a", lifetime: standing},
          "api_key"
        ),
        placed(
          %{binding_key: "#{ref}|@ingress|name:Work", entry_id: "vlt_c", lifetime: standing},
          "api_key"
        )
      ]
    }

    preview =
      keyed_preview([row.("Key d", "default"), row.("Key b", "name:Work")])
      |> Map.put(:removed, [
        removed.("default", "vlt_a", "Key a"),
        removed.("name:Work", "vlt_c", "Key c")
      ])

    html =
      sheet(plan,
        preview: preview,
        decisions: %{
          "bindings" => [
            %{"need" => "other_key", "entry_id" => "vlt_d"},
            %{"need" => "other_key", "entry_id" => "vlt_b", "name" => "Work"}
          ]
        }
      )

    removals = fn html ->
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="grant-removed"] [data-binding]))
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
    end

    assert removals.(html) == [
             "Removes api_key default: Key a",
             "Removes api_key account 'Work': Key c"
           ]

    # Its need not told, a removed binding of the app's own calls says so;
    # its entry not read, it is named by its id.
    untold = removed.("name:Personal", "vlt_p", nil) |> Map.put("need", nil) |> Map.delete("name")

    assert removals.(sheet(plan, preview: Map.put(preview, :removed, [untold]))) == [
             "Removes a binding of this tincture's calls account 'Personal': vlt_p"
           ]

    # A preview that removes nothing lists nothing.
    refute sheet(plan, preview: keyed_preview([row.("Key d", "default")])) =~
             ~s(data-test="grant-removed")
  end

  describe "a key shared with the person" do
    # Alice, signed in to her own athanor, grants a reagent that has CYFR
    # attach an openai.com key; Terry, seated with her in Traders, shares
    # his with Traders, and it is the one key that can meet the need.
    setup %{conn: conn} do
      alice = test_user()
      conn = log_in_user(conn, alice)
      athanor = seated_athanor()

      {:ok, view, _html} =
        live_isolated(conn, PrismWeb.ConsentSheetComponentTest.Host, session: view_session())

      terry = Cyfr.Test.ShareFixtures.person!("Terry")
      traders = Cyfr.Test.ShareFixtures.thread!([terry.user.id, alice.user_id])
      entry = Cyfr.Test.ShareFixtures.key!(terry)

      share =
        Arca.Test.Shares.share!(terry.actor, entry.id, %{
          audience: "thread",
          thread_id: traders.id
        })

      local = %{Sanctum.TestContext.local() | user_id: alice.user_id, athanor_id: athanor.id}
      name = "sheet-shared-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: name,
            version: "0.1.0",
            description: "A reagent calling the model with a key CYFR attaches",
            manifest:
              Jason.encode!(%{
                "needs" => %{
                  "api_key" => %{
                    "type" => "api_key:openai.com",
                    "reason" => "to call the model",
                    "fields" => ["OPENAI_API_KEY"],
                    "required" => true,
                    "hosts" => ["api.openai.com"],
                    "attach" => %{
                      "in" => "header",
                      "name" => "Authorization",
                      "template" => "Bearer {value}"
                    }
                  }
                },
                "caps" => %{"egress" => %{"domains" => ["api.openai.com"], "methods" => ["POST"]}}
              })
          },
          unit_files: @wit
        )

      context = :sys.get_state(view.pid).socket.assigns.context
      node = "r:local.#{name}"
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(context, "g-shared", node)
      send(view.pid, {:prompt, grant})
      render(view)

      %{view: view, node: node, share: share}
    end

    test "the candidate reads Shared by Terry, its pick names the share, and the grant says " <>
           "whose key it is",
         %{view: view, node: node, share: share} do
      html = render(view)
      doc = LazyHTML.from_fragment(html)
      [pick] = doc |> LazyHTML.query(~s([data-test="grant-pick"])) |> Enum.to_list()

      assert pick |> LazyHTML.text() |> String.replace(~r/\s+/, " ") =~
               ~r/^\s*Shared by Terry a key shared with you, sent only to https:\/\/api\.openai\.com/

      assert LazyHTML.attribute(pick, "phx-value-share_id") == [share.id]
      assert LazyHTML.attribute(pick, "aria-pressed") == ["true"]

      assert ("#{node} uses Shared by Terry, a key shared with you, for its own calls: an " <>
                "account at openai.com, sent only to https://api.openai.com, methods POST, paths " <>
                "/v1/. CYFR attaches the value and the reagent never holds it.") in sentences(
               html
             )
    end
  end

  test "no page draws the sheet but the system layer" do
    live = Path.expand("../../../lib/prism_web/live", __DIR__)

    drawn =
      for path <- Path.wildcard(Path.join(live, "**/*.ex")),
          File.read!(path) =~
            ~r/module=\{(PrismWeb\.)?ConsentSheetComponent\}|ConsentSheetComponent\./,
          do: Path.relative_to(path, live)

    assert drawn == ["system_layer.ex"]
  end
end
