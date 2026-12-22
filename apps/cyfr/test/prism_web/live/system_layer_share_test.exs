# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayerShareTest.Host do
  @moduledoc false
  use Phoenix.LiveView

  on_mount {CyfrWeb.ContextGuard, :protected}

  @impl true
  def mount(_params, session, socket), do: {:ok, assign(socket, test: session["test"])}

  @impl true
  def handle_info(message, socket) do
    send(socket.assigns.test, {:host, message})
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component module={PrismWeb.SystemLayer} id="system-layer" context={@context} />
    """
  end
end

defmodule PrismWeb.SystemLayerShareTest do
  @moduledoc """
  The sharing sheet (`PrismWeb.SystemLayer.Share`): what it offers, what
  it says the caps mean, and the `share.create` arguments it holds a
  submission to before anything is dispatched; and a tincture's sheet in
  the layer, whose confirm is the share and whose card is the share's
  own confirmation. A key's sheet in the layer, its confirmation and the
  share it makes are the Vault page's tests (`PrismWeb.VaultLiveTest`,
  "sharing a key").
  """
  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait, only: [wait_until: 3]

  alias PrismWeb.SystemLayer.Share
  alias PrismWeb.SystemLayerShareTest.Host

  @threads [%{id: "sth_traders", name: "Traders"}, %{id: "sth_pair", name: "Alice"}]
  @subject %{entry_id: "vlt_1", name: "market key", threads: @threads}
  @prompt %{id: "share-vlt_1", kind: :share, action: :credential_sharing, subject: @subject}

  defp sheet(administrator, prompt \\ @prompt, choice \\ %{}),
    do:
      render_component(&Share.sheet/1,
        id: "system-layer",
        prompt: prompt,
        administrator: administrator,
        myself: nil,
        choice: choice
      )

  defp text(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
  end

  describe "the sheet" do
    test "offers everyone and the person's threads, a pair by its name, and no list of people" do
      html = sheet(false)

      assert text(html, ~s([data-test="share-audience"] label)) ==
               ["Everyone on this CYFR", "Traders", "Alice"]

      values =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(input[name="audience"]))
        |> Enum.flat_map(&LazyHTML.attribute(&1, "value"))

      assert values == ["everyone", "shared_thread:sth_traders", "shared_thread:sth_pair"]
      refute html =~ ~s(type="checkbox")
      refute html =~ "checked"
    end

    test "warns before any audience is chosen, including for an entry holding no key" do
      for name <- ["market key", "Claude Code sign-in"], administrator <- [true, false] do
        prompt = put_in(@prompt, [:subject, :name], name)
        html = sheet(administrator, prompt)

        assert text(html, ~s([data-test="share-warning"] p)) == [
                 "You are responsible for following the provider's terms when sharing this entry.",
                 "What recipients send reaches the provider as you.",
                 "Recipients use your provider limits up to the caps you set and never see the credential. You can revoke the share at any time."
               ]

        refute html =~ "checked"
        refute html =~ "CYFR attaches it"
      end
    end

    test "starts with both caps empty and says what empty, 0 and a number mean" do
      html = sheet(false)

      caps =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(input[type="number"]))

      assert Enum.flat_map(caps, &LazyHTML.attribute(&1, "name")) ==
               ["person_daily", "total_daily"]

      assert Enum.flat_map(caps, &LazyHTML.attribute(&1, "value")) == []

      assert text(html, ~s([data-test="share-caps-meaning"])) == [
               "An empty cap is no limit. 0 admits no use. A number is the most requests " <>
                 "that day; a day ends at midnight UTC."
             ]
    end

    test "says what a share to everyone means only while everyone is chosen, each fact " <>
           "while it is true, for a person and for the platform administrator" do
      uncapped = "Shared with everyone and no cap, anyone on this CYFR may use it without limit."

      newcomers =
        "You administer this CYFR, so a key you share with everyone is also what each new " <>
          "person's Aqua uses when it fits"

      none = %{"person_daily" => "", "total_daily" => ""}
      everyone = Map.put(none, "audience", "everyone")
      thread = Map.put(none, "audience", "shared_thread:sth_traders")

      states = [
        {"nothing chosen yet", %{}, [], []},
        {"nothing chosen, the caps touched", none, [], []},
        {"everyone and no cap", everyone, [uncapped],
         [uncapped <> " " <> newcomers <> ", with no limit unless you set one."]},
        {"everyone, the caps blank", %{everyone | "person_daily" => "  "}, [uncapped],
         [uncapped <> " " <> newcomers <> ", with no limit unless you set one."]},
        {"everyone and a cap per person", %{everyone | "person_daily" => "5"}, [],
         [newcomers <> "."]},
        {"everyone and a cap together", %{everyone | "total_daily" => "0"}, [],
         [newcomers <> "."]},
        {"everyone and a cap that is not a count", %{everyone | "total_daily" => "many"}, [],
         [newcomers <> "."]},
        {"a thread and no cap", thread, [], []},
        {"a thread and a cap", %{thread | "person_daily" => "5"}, [], []}
      ]

      for {state, choice, person, administrator} <- states do
        assert text(sheet(false, @prompt, choice), ~s([data-test="share-everyone"])) == person,
               "a person: " <> state

        assert text(sheet(true, @prompt, choice), ~s([data-test="share-everyone"])) ==
                 administrator,
               "the administrator: " <> state
      end
    end

    test "draws the choice it was given" do
      html =
        sheet(false, @prompt, %{
          "audience" => "shared_thread:sth_pair",
          "person_daily" => "5",
          "total_daily" => ""
        })

      checked =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(input[name="audience"][checked]))
        |> Enum.flat_map(&LazyHTML.attribute(&1, "value"))

      assert checked == ["shared_thread:sth_pair"]

      values =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(input[type="number"]))
        |> Enum.map(&{LazyHTML.attribute(&1, "name"), LazyHTML.attribute(&1, "value")})

      assert values == [{["person_daily"], ["5"]}, {["total_daily"], [""]}]
    end

    test "asks for no value and offers no reagent policy" do
      html = sheet(true)
      refute html =~ ~s(type="password")
      refute html =~ ~s(name="fields")
      refute html =~ "policy"
    end

    test "never names the words a person does not read" do
      words = ~w(home hub cell node door glass)

      for administrator <- [true, false],
          word <- words,
          do: refute(sheet(administrator) =~ ~r/\b#{word}\b/i, word)
    end
  end

  describe "choice/2" do
    test "keeps the audience the sheet offers and the caps as typed, and nothing else" do
      assert Share.choice(
               %{
                 "audience" => "shared_thread:sth_pair",
                 "person_daily" => "5",
                 "total_daily" => "",
                 "prompt_id" => "share-vlt_1",
                 "_target" => ["person_daily"]
               },
               @subject
             ) ==
               {:ok,
                %{
                  "audience" => "shared_thread:sth_pair",
                  "person_daily" => "5",
                  "total_daily" => ""
                }}

      assert Share.choice(%{"prompt_id" => "share-vlt_1"}, @subject) == {:ok, %{}}
    end

    test "refuses a change the form could not have sent" do
      for change <- [
            %{"audience" => "shared_thread:sth_elsewhere"},
            %{"audience" => "listed"},
            %{"audience" => %{"x" => "bad"}},
            %{"audience" => "everyone", "person_daily" => %{"x" => "bad"}},
            %{"audience" => "everyone", "total_daily" => ["1"]},
            %{"audience" => "everyone", "person_daily" => 5},
            %{"audience" => "everyone", "person_daily" => String.duplicate("9", 33)}
          ] do
        assert Share.choice(change, @subject) == :error, inspect(change)
      end
    end

    test "a share prompt carries no preset but the administrator's setup's, everyone or a " <>
           "thread's, which only starts the choice drawn" do
      for preset <- [:anyone, "setup", "everyone", %{"audience" => "everyone"}, nil] do
        prompt = put_in(@prompt, [:subject, :preset], preset)

        assert PrismWeb.SystemLayer.Prompt.validate(prompt) == {:error, :invalid_prompt},
               inspect(preset)
      end

      assert {:ok, prompt} =
               PrismWeb.SystemLayer.Prompt.validate(
                 Share.prompt(%{id: "vlt_1", name: "market key"}, @threads, :setup)
               )

      assert Share.drawn(prompt) == %{
               "audience" => "everyone",
               "person_daily" => "50",
               "total_daily" => ""
             }

      # Everyone's starts the choice at everyone, with the caps empty.
      assert {:ok, everyone} =
               PrismWeb.SystemLayer.Prompt.validate(
                 Share.prompt(%{tincture: "t:local.atlas", name: "atlas"}, @threads, :everyone)
               )

      assert Share.drawn(everyone) == %{"audience" => "everyone"}

      # A change the person made replaces it; no preset, nothing chosen.
      chosen = %{"audience" => "shared_thread:sth_pair"}
      assert Share.drawn(Map.put(prompt, :choice, chosen)) == chosen
      assert Share.drawn(@prompt) == %{}

      # A thread's starts the choice at that thread while the sheet offers
      # it, and at none otherwise.
      for {thread, drawn} <- [
            {"sth_pair", %{"audience" => "shared_thread:sth_pair"}},
            {"sth_gone", %{}}
          ] do
        assert {:ok, prompt} =
                 PrismWeb.SystemLayer.Prompt.validate(
                   Share.prompt(%{id: "vlt_1", name: "market key"}, @threads, {:thread, thread})
                 )

        assert Share.drawn(prompt) == drawn
      end

      # The events take no preset: a change naming one keeps the form's
      # fields alone.
      assert Share.choice(%{"preset" => "setup", "audience" => "everyone"}, @subject) ==
               {:ok, %{"audience" => "everyone"}}
    end

    test "an arriving prompt that carries a choice is refused" do
      assert PrismWeb.SystemLayer.Prompt.validate(
               Map.put(@prompt, :choice, %{"audience" => "everyone"})
             ) == {:error, :invalid_prompt}

      assert {:ok, prompt} = PrismWeb.SystemLayer.Prompt.validate(@prompt)
      refute Map.has_key?(prompt, :choice)
    end
  end

  describe "args/2" do
    test "an audience of everyone, or of one of the prompt's threads" do
      assert Share.args(@subject, %{"audience" => "everyone"}) ==
               {:ok, %{"entry_id" => "vlt_1", "audience" => "everyone"}}

      assert Share.args(@subject, %{"audience" => "shared_thread:sth_pair"}) ==
               {:ok, %{"entry_id" => "vlt_1", "audience" => "thread", "thread_id" => "sth_pair"}}

      for chosen <- [
            nil,
            "",
            "shared_thread:sth_elsewhere",
            "shared_thread:",
            "group:sth_traders",
            "listed",
            "sth_traders"
          ] do
        assert {:error, "Choose who it is shared with" <> _} =
                 Share.args(@subject, %{"audience" => chosen}),
               inspect(chosen)
      end
    end

    test "an empty cap is absent, which is no limit; 0 and a number are sent as counts" do
      assert Share.args(@subject, %{
               "audience" => "everyone",
               "person_daily" => " ",
               "total_daily" => ""
             }) == {:ok, %{"entry_id" => "vlt_1", "audience" => "everyone"}}

      assert Share.args(@subject, %{
               "audience" => "everyone",
               "person_daily" => "0",
               "total_daily" => " 25 "
             }) ==
               {:ok,
                %{
                  "entry_id" => "vlt_1",
                  "audience" => "everyone",
                  "person_daily" => 0,
                  "total_daily" => 25
                }}

      for cap <- ["-1", "1.5", "ten", "3 a day", "0x10"] do
        assert {:error, "A cap is a whole number" <> _} =
                 Share.args(@subject, %{"audience" => "everyone", "person_daily" => cap}),
               cap
      end
    end
  end

  describe "caps/1 and audience_value/1" do
    test "both caps are named, an empty one nil" do
      assert Share.caps(%{"person_daily" => "", "total_daily" => "4"}) ==
               {:ok, %{"person_daily" => nil, "total_daily" => 4}}

      assert Share.caps(%{}) == {:ok, %{"person_daily" => nil, "total_daily" => nil}}
    end

    test "an audience reads back as the choice that names it" do
      for audience <- [
            %{"audience" => "everyone"},
            %{"audience" => "thread", "thread_id" => "sth_traders"}
          ] do
        assert {:ok, ^audience} = Share.audience(Share.audience_value(audience), @threads)
      end
    end
  end

  describe "a tincture's sheet" do
    @tincture %{tincture: "t:local.atlas", name: "atlas"}

    test "says what a visit is, and while a thread is chosen that the chat will show it; " <>
           "no key's words, and no newcomers' words to an administrator" do
      prompt = Share.prompt(@tincture, @threads)

      for administrator <- [true, false] do
        html = sheet(administrator, prompt)

        assert text(html, ~s([data-test="share-warning"] p)) == [
                 "Whoever visits it runs it as you, in your athanor, on your answers, keys and budget.",
                 "You can revoke the share at any time."
               ]

        assert text(html, ~s([data-test="share-chat"])) == []

        assert text(
                 sheet(administrator, prompt, %{"audience" => "shared_thread:sth_traders"}),
                 ~s([data-test="share-chat"])
               ) == ["The chat will show it: a line there carries its link."]

        everyone = %{"audience" => "everyone", "person_daily" => "", "total_daily" => ""}

        assert text(sheet(administrator, prompt, everyone), ~s([data-test="share-everyone"])) ==
                 [
                   "Shared with everyone and no cap, anyone on this CYFR may use it without limit."
                 ]

        refute html =~ "provider"
      end

      # A key's sheet says nothing of a chat.
      refute sheet(false, @prompt, %{"audience" => "shared_thread:sth_traders"}) =~
               "The chat will show it"
    end

    test "holds the tincture to share.create's arguments, and a prompt's id names its chat, " <>
           "so sheets of one tincture for two chats are two prompts" do
      prompt = Share.prompt(@tincture, @threads)
      assert {:ok, %{subject: subject}} = PrismWeb.SystemLayer.Prompt.validate(prompt)

      assert Share.args(subject, %{"audience" => "shared_thread:sth_pair"}) ==
               {:ok,
                %{
                  "tincture" => "t:local.atlas",
                  "audience" => "thread",
                  "thread_id" => "sth_pair"
                }}

      ids =
        for thread <- ["sth_traders", "sth_pair"] do
          prompt = Share.prompt(@tincture, @threads, {:thread, thread})
          assert {:ok, ^prompt} = PrismWeb.SystemLayer.Prompt.validate(prompt)
          assert Share.drawn(prompt) == %{"audience" => "shared_thread:" <> thread}
          prompt.id
        end

      # Two chats are two prompts, one chat asked again is the same one, and
      # the sheet with no chat is a third.
      assert [traders, pair] = ids
      assert Enum.uniq([traders, pair, prompt.id]) == [traders, pair, prompt.id]
      assert Share.prompt(@tincture, @threads, {:thread, "sth_pair"}).id == pair

      # One source alone, and a tincture's reference with no version.
      for subject <- [
            Map.put(@subject, :tincture, "t:local.atlas"),
            %{tincture: "t:local.atlas:1.0.0", name: "atlas", threads: @threads},
            %{tincture: "r:local.atlas", name: "atlas", threads: @threads},
            %{tincture: "atlas", name: "atlas", threads: @threads}
          ] do
        assert PrismWeb.SystemLayer.Prompt.validate(%{prompt | subject: subject}) ==
                 {:error, :invalid_prompt},
               inspect(subject)
      end
    end

    test "opens for a tincture whose reference is as long as a reference may be, alone or " <>
           "preset with a chat" do
      # A publisher of 253 bytes, the longest a hostname may be, and a name of 64.
      labels = [String.duplicate("a", 63), String.duplicate("b", 63), String.duplicate("c", 63)]
      publisher = Enum.join(labels ++ [String.duplicate("d", 61)], ".")
      name = String.duplicate("n", 64)
      reference = Prima.EntryRef.build("t", publisher, name)
      assert {:ok, _} = Prima.EntryRef.parse(reference)

      tincture = %{tincture: reference, name: name}
      thread = Prima.UUID7.generate_id("sth")
      threads = [%{id: thread, name: "Plans"}]

      for prompt <- [
            Share.prompt(tincture, []),
            Share.prompt(tincture, threads, {:thread, thread})
          ] do
        assert {:ok, ^prompt} = PrismWeb.SystemLayer.Prompt.validate(prompt)
      end
    end
  end

  describe "a tincture's sheet in the layer" do
    @secret "sk-sheet-sentinel"

    setup %{conn: conn} do
      user = test_user(%{name: "Terry"})
      conn = log_in_user(conn, user)
      ctx = person(user, seated_athanor())
      {:ok, plans} = Sanctum.SharedThreads.create(ctx.instance, user.user_id, "Plans")
      {:ok, market} = Sanctum.SharedThreads.create(ctx.instance, user.user_id, "Market")
      {:ok, view, _html} = live_isolated(conn, Host, session: view_session(%{"test" => self()}))
      threads = [%{id: plans.id, name: "Plans"}, %{id: market.id, name: "Market"}]
      {:ok, conn: conn, ctx: ctx, view: view, plans: plans, market: market, threads: threads}
    end

    @sheet "#system-layer-share"

    defp card_of(ref),
      do: ~s([data-test="confirmation"][data-ref="#{ref}"] [data-test="confirmation-preview"])

    # The sheet of the person's tincture atlas, preset to everyone.
    defp owner_sheet!(ctx, view, threads) do
      prompt =
        Share.prompt(%{tincture: tincture!(ctx, "atlas"), name: "atlas"}, threads, :everyone)

      show!(view, prompt)
      wait_until(fn -> has_element?(view, @sheet) end, 3_000, "the sheet")
      prompt
    end

    defp change_to(plans),
      do: %{
        "audience" => "shared_thread:#{plans.id}",
        "person_daily" => "7",
        "total_daily" => "11"
      }

    test "while a share's proof waits, a change or a second submit sent to the layer replaces " <>
           "nothing: the sheet shows what was sent and the proof shares it",
         %{ctx: ctx, view: view, plans: plans, threads: threads} do
      prompt = owner_sheet!(ctx, view, threads)
      view |> form(@sheet) |> render_submit()
      assert {:ok, [%{ref: ref}]} = pending(ctx)
      target = with_target(view, "#system-layer")
      event = Map.put(change_to(plans), "prompt_id", prompt.id)
      render_change(target, "share_change", event)
      assert has_element?(view, @sheet <> ~s( input[value="everyone"][checked]))
      render_submit(target, "share_create", event)
      assert {:ok, [%{ref: ^ref}]} = pending(ctx)
      assert has_element?(view, @sheet <> ~s( input[value="everyone"][checked]))
      assert facts(view, card_of(ref))["Shared with"] == "everyone on this CYFR"
      assert shares(ctx) == []
      Sanctum.TestContext.prove!(ctx, ref)
      wait_until(fn -> shares(ctx) != [] end, 3_000, "the share confirmed")
      assert [%{audience: "everyone", person_daily: nil, total_daily: nil}] = shares(ctx)
      assert lines(ctx, plans) == []
    end

    # The review's L, its second way in: a repeat of the layer's own
    # change that the operation refuses ends its record, so the proof it
    # used never stays behind confirmed for nobody.
    test "a share's repeat refused after its proof cancels its record",
         %{ctx: ctx, view: view, threads: threads} do
      entry = key!(ctx)
      show!(view, Share.prompt(%{id: entry.id, name: entry.name}, threads, :setup))
      wait_until(fn -> has_element?(view, @sheet) end, 3_000, "the sheet")
      view |> form(@sheet, %{"audience" => "everyone"}) |> render_submit()
      assert {:ok, [%{ref: ref}]} = pending(ctx)

      # The same share made meanwhile: the repeat is refused before it
      # spends the proof.
      _made = Arca.Test.Shares.share!(Sanctum.Context.actor(ctx), entry.id)
      Sanctum.TestContext.prove!(ctx, ref)

      wait_until(
        fn ->
          {:ok, row} = Arca.PendingConfirmations.get(Sanctum.Context.actor(ctx), ref)
          row.state == "cancelled"
        end,
        3_000,
        "the record cancelled"
      )
    end

    test "a share made before is said in plain words on the sheet, and asks no confirmation",
         %{ctx: ctx, view: view, threads: threads} do
      entry = key!(ctx)
      _made = Arca.Test.Shares.share!(Sanctum.Context.actor(ctx), entry.id)
      show!(view, Share.prompt(%{id: entry.id, name: entry.name}, threads, :setup))
      wait_until(fn -> has_element?(view, @sheet) end, 3_000, "the sheet")
      view |> form(@sheet, %{"audience" => "everyone"}) |> render_submit()

      said = view |> element("#system-layer-dialog [role=alert]") |> render()
      words = said |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split()
      assert Enum.join(words, " ") == "Not done: It is already shared with everyone on this CYFR."
      assert {:ok, []} = pending(ctx)
    end

    test "while a share's proof waits, the audience and both caps cannot be changed",
         %{ctx: ctx, view: view, threads: threads} do
      owner_sheet!(ctx, view, threads)
      view |> form(@sheet, %{"person_daily" => "8", "total_daily" => "19"}) |> render_submit()
      assert {:ok, [%{ref: _ref}]} = pending(ctx)
      assert has_element?(view, @sheet <> ~s( fieldset[data-test="share-caps"][disabled]))
      assert has_element?(view, @sheet <> ~s( fieldset[data-test="share-audience"][disabled]))
    end

    test "what was submitted is the sheet's choice, though no change said it first",
         %{ctx: ctx, view: view, threads: threads, plans: plans} do
      owner_sheet!(ctx, view, threads)
      view |> form(@sheet, change_to(plans)) |> render_submit()
      assert {:ok, [%{ref: ref}]} = pending(ctx)
      assert facts(view, card_of(ref))["The chat"] == "Plans, made #{day(plans)}"
      assert has_element?(view, @sheet <> ~s( input[data-thread="#{plans.id}"][checked]))
      assert has_element?(view, @sheet <> ~s( input[name="person_daily"][value="7"]))
      assert has_element?(view, @sheet <> ~s( input[name="total_daily"][value="11"]))
      refute has_element?(view, @sheet <> ~s( input[value="everyone"][checked]))
    end

    test "a share with everyone names everyone on this CYFR in the confirmation's open part, " <>
           "before the passkey, on the screen that asked it and on another",
         %{conn: conn, ctx: ctx, view: view, threads: threads} do
      reference = tincture!(ctx, "atlas")
      show!(view, Share.prompt(%{tincture: reference, name: "atlas"}, threads, :everyone))
      sheet = ~s(#system-layer-dialog [data-kind="share"] form#system-layer-share)
      wait_until(fn -> has_element?(view, sheet) end, 2_000, "the sheet")
      assert has_element?(view, sheet <> ~s( input[name="audience"][value="everyone"][checked]))
      view |> form(sheet) |> render_submit()
      assert {:ok, [%{ref: ref, operation: "share.create"}]} = pending(ctx)
      other = elsewhere!(conn, ref)

      preview =
        ~s([data-test="confirmation"][data-ref="#{ref}"] [data-test="confirmation-preview"])

      wait_until(fn -> has_element?(view, preview) end, 2_000, "the owner's card")

      for screen <- [view, other] do
        open = facts(screen, preview)
        assert open["Shared with"] == "everyone on this CYFR"
        assert length(open["Before you share"]) == 4
        refute Map.has_key?(details(screen, preview), "Shared with")
      end
    end

    test "a key's prompt preset to everyone is refused: that preset is a tincture's share's alone" do
      prompt = put_in(@prompt, [:subject, :preset], :everyone)
      assert PrismWeb.SystemLayer.Prompt.validate(prompt) == {:error, :invalid_prompt}
    end

    test "a share's confirmation is headed in one set of words on the screen that asked it " <>
           "and on another, naming the tincture or the key shared and no other kind",
         %{conn: conn, ctx: ctx, view: view, plans: plans, threads: threads} do
      reference = tincture!(ctx, "atlas")
      key = key!(ctx)
      sheet = ~s(#system-layer-dialog [data-kind="share"] form#system-layer-share)

      for {source, name, audience} <- [
            {%{tincture: reference, name: "atlas"}, "atlas", "shared_thread:#{plans.id}"},
            {%{id: key.id, name: key.name}, "weather key", "everyone"}
          ] do
        show!(view, Share.prompt(source, threads))
        wait_until(fn -> has_element?(view, sheet) end, 2_000, "the sheet for #{name}")
        chosen = %{"audience" => audience, "person_daily" => "", "total_daily" => ""}
        view |> form(sheet, chosen) |> render_submit()
        assert {:ok, [%{ref: ref}]} = pending(ctx)

        other = elsewhere!(conn, ref)
        assert {title(view), title(other)} == {"Share #{name}", "Share #{name}?"}

        Sanctum.TestContext.prove!(ctx, ref)
        wait_until(fn -> pending(ctx) == {:ok, []} end, 2_000, "the share made")
      end

      [share] = for share <- shares(ctx), share.tincture == reference, do: share

      widen = %{
        "action" => "set_audience",
        "share_id" => share.id,
        "audience" => "everyone",
        "expected" => %{"audience" => "thread", "thread_id" => plans.id}
      }

      assert {:error, {:confirmation_required, _}} =
               Sanctum.Gate.call_external("share", ctx, widen)

      assert {:ok, [%{ref: ref, operation: "share.set_audience"}]} = pending(ctx)
      assert title(elsewhere!(conn, ref)) == "Change who may use atlas?"
    end

    test "the owner's sheet shares a tincture with a chat: its card shows the audience, " <>
           "answers by kind, every one of 64 addresses, the later always, no secret",
         %{ctx: ctx, view: view, plans: plans, threads: threads} do
      key = key!(ctx)
      reference = tincture!(ctx, "atlas", ["r:acme.weather"])
      weather!(ctx)
      for n <- 1..63, do: answered!(ctx, %{line: "http host#{100 + n}.example"})
      answered!(ctx, %{line: "http ads.example", effect: "deny"})

      answered!(ctx, %{
        line: "credential weather_key api.weather.example",
        vault_entry_id: key.id
      })

      show!(view, Share.prompt(%{tincture: reference, name: "atlas"}, threads))
      sheet = ~s(#system-layer-dialog [data-kind="share"] form#system-layer-share)
      assert has_element?(view, "#system-layer-title", "Share atlas")
      refute has_element?(view, ~s([data-test="share-chat"]))

      chosen = %{
        "audience" => "shared_thread:#{plans.id}",
        "person_daily" => "",
        "total_daily" => ""
      }

      view |> form(sheet, chosen) |> render_change()
      assert has_element?(view, ~s([data-test="share-chat"]), "The chat will show it")
      view |> form(sheet, chosen) |> render_submit()

      # The sheet asked the share's own confirmation; nothing is shared yet.
      assert {:ok, [%{ref: ref, operation: "share.create"}]} = pending(ctx)
      assert shares(ctx) == []

      preview =
        ~s([data-test="confirmation"][data-ref="#{ref}"] [data-test="confirmation-preview"])

      wait_until(fn -> has_element?(view, preview) end, 2_000, "the share's card")
      card = details(view, preview)
      open = facts(view, preview)

      assert card["Reagents it runs"] == "r:acme.weather"
      assert length(String.split(card["Addresses it may reach"], ", ")) == 64
      assert card["Keys it may use"] == "weather_key for api.weather.example: " <> key.name

      # Read before the passkey, with Details closed: the chat and every
      # "Before you share" line, its state's among them.
      assert Map.take(card, ["Shared with", "The chat", "Before you share"]) == %{}
      assert open["The chat"] == "Plans, made #{day(plans)}"
      refute Map.has_key?(open, "Shared with")

      assert open["Before you share"] == [
               "Whoever visits it runs it as you, in your athanor, on your answers, keys and budget.",
               "An always you give later serves every visitor too.",
               "Its state, used by your window alone until now, opens to its visitors: they see it, change it and see who wrote each key.",
               "You can revoke the share at any time."
             ]

      refute render(view) =~ @secret

      Sanctum.TestContext.prove!(ctx, ref)
      wait_until(fn -> shares(ctx) != [] end, 2_000, "the share made once confirmed")

      assert [%{tincture: ^reference, audience: "thread", thread_id: thread_id}] = shares(ctx)
      assert thread_id == plans.id
      assert lines(ctx, plans) == [owner(ctx) <> " shared atlas here: " <> link(ctx, shares(ctx))]
    end

    test "a share too long to show whole asks nothing, and its sheet says so and where to shorten it",
         %{ctx: ctx, view: view, threads: threads} do
      reference = tincture!(ctx, "atlas", ["r:acme.weather"])
      weather!(ctx)
      for n <- 1..65, do: answered!(ctx, %{line: "http host#{100 + n}.example"})

      show!(view, Share.prompt(%{tincture: reference, name: "atlas"}, threads))
      sheet = ~s(#system-layer-dialog [data-kind="share"] form#system-layer-share)

      view
      |> form(sheet, %{"audience" => "everyone", "person_daily" => "1", "total_daily" => "1"})
      |> render_submit()

      said = "too long to show in full where it is confirmed, so it is not asked"
      wait_until(fn -> render(view) =~ said end, 2_000, "the refusal on the sheet")
      assert render(view) =~ "under Permissions, then share it again."
      assert {:ok, []} = pending(ctx)
      assert shares(ctx) == []
    end

    test "two sheets of one tincture for two chats each show their chat before the " <>
           "confirm, and each confirm shares with that chat alone",
         %{ctx: ctx, view: view, plans: plans, market: market, threads: threads} do
      reference = tincture!(ctx, "atlas")

      prompts =
        for thread <- [plans, market],
            do: Share.prompt(%{tincture: reference, name: "atlas"}, threads, {:thread, thread.id})

      Enum.each(prompts, &show!(view, &1))
      sheet = ~s(#system-layer-dialog [data-kind="share"] form#system-layer-share)

      for {thread, prompt, made} <- [{plans, hd(prompts), 1}, {market, List.last(prompts), 2}] do
        id = prompt.id

        wait_until(
          fn -> has_element?(view, sheet <> ~s( input[name="prompt_id"][value="#{id}"])) end,
          2_000,
          "the sheet for #{thread.title}"
        )

        assert has_element?(
                 view,
                 sheet <> ~s( input[name="audience"][value="shared_thread:#{thread.id}"][checked])
               )

        assert has_element?(view, ~s([data-test="share-chat"]))

        view |> form(sheet) |> render_submit()
        assert {:ok, [%{ref: ref}]} = pending(ctx)
        Sanctum.TestContext.prove!(ctx, ref)
        assert_receive {:host, {:system_layer, ^id, :confirmed}}, 2_000
        assert length(shares(ctx)) == made
      end

      assert Enum.sort(for share <- shares(ctx), do: {share.tincture, share.thread_id}) ==
               Enum.sort([{reference, plans.id}, {reference, market.id}])

      for thread <- [plans, market] do
        assert [line] = lines(ctx, thread)
        assert line =~ owner(ctx) <> " shared atlas here: "
      end
    end

    # Two chats of one title read apart where the chat is picked and
    # where the share is confirmed, each by the same name.
    test "two chats of one title with different people read apart on the sheet and on the " <>
           "card, each by one name",
         %{ctx: ctx, view: view} do
      reference = tincture!(ctx, "atlas")
      mira = test_user(%{name: "Mira"})
      pell = test_user(%{name: "Pell"})

      studios =
        for person <- [mira, pell] do
          {:ok, studio} = Sanctum.SharedThreads.create(ctx.instance, ctx.user_id, "Studio")

          {:ok, :added} =
            Sanctum.SharedThreads.add(ctx.instance, ctx.user_id, studio.id,
              user_id: person.user_id
            )

          studio
        end

      names = ["Studio, with Mira, made ", "Studio, with Pell, made "]

      threads = Share.threads(%Phoenix.LiveView.Socket{assigns: %{context: ctx}})
      named = Map.new(threads, &{&1.id, &1.name})

      for {studio, name} <- Enum.zip(studios, names),
          do: assert(named[studio.id] == name <> day(studio))

      sheet = ~s(#system-layer-dialog [data-kind="share"] form#system-layer-share)

      for studio <- studios do
        prompt =
          Share.prompt(%{tincture: reference, name: "atlas"}, threads, {:thread, studio.id})

        show!(view, prompt)

        wait_until(
          fn ->
            has_element?(view, sheet <> ~s( input[name="prompt_id"][value="#{prompt.id}"]))
          end,
          2_000,
          "the sheet for #{studio.id}"
        )

        picked = ~s(#{sheet} input[name="audience"][value="shared_thread:#{studio.id}"])
        assert label_of(view, picked) == named[studio.id]

        view |> form(sheet) |> render_submit()
        assert {:ok, [%{ref: ref}]} = pending(ctx)

        preview =
          ~s([data-test="confirmation"][data-ref="#{ref}"] [data-test="confirmation-preview"])

        wait_until(fn -> has_element?(view, preview) end, 2_000, "the share's card")
        assert facts(view, preview)["The chat"] == named[studio.id]

        Sanctum.TestContext.prove!(ctx, ref)
        assert_receive {:host, {:system_layer, _id, :confirmed}}, 2_000
      end
    end
  end

  defp show!(view, prompt),
    do:
      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: "system-layer",
        prompt: prompt
      )

  # Another screen of the same person, showing the open confirmation `ref`.
  defp elsewhere!(conn, ref) do
    {:ok, other, _html} = live_isolated(conn, Host, session: view_session(%{"test" => self()}))
    preview = ~s([data-test="confirmation"][data-ref="#{ref}"] [data-test="confirmation-preview"])
    wait_until(fn -> has_element?(other, preview) end, 2_000, "the other screen's confirmation")
    other
  end

  defp title(view),
    do: view |> element("#system-layer-title") |> render() |> LazyHTML.from_fragment() |> clean()

  defp person(user, athanor) do
    Sanctum.Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user.user_id,
      athanor_id: athanor.id,
      permissions: Sanctum.Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end

  # A tincture of the person's own athanor, `t:local.<name>`, its manifest
  # naming `reagents`, as the registry holds one installed.
  defp tincture!(ctx, name, reagents \\ []) do
    install!(ctx, "t", "local", name, %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html"},
      "dependencies" => %{"static" => reagents}
    })

    "t:local." <> name
  end

  # `r:acme.weather`, needing the weather key for api.weather.example: what
  # a visit's run decides its lines against.
  defp weather!(ctx) do
    install!(ctx, "r", "acme", "weather", %{
      "name" => "weather",
      "version" => "1.0.0",
      "publisher" => "acme",
      "caps" => %{"egress" => %{"domains" => ["api.weather.example"]}},
      "needs" => %{
        "weather_key" => %{
          "type" => "api_key:weather.example",
          "reason" => "read the weather",
          "hosts" => ["api.weather.example"],
          "fields" => ["KEY"],
          "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}
        }
      }
    })
  end

  # An entry of the person's athanor, registered as the Compendium
  # registers one.
  defp install!(ctx, kind, publisher, name, manifest) do
    actor = Sanctum.Context.actor(ctx)
    now = DateTime.utc_now()

    {:ok, _row} =
      Arca.EntryStorage.put_entry(actor, %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: "1.0.0",
        kind: kind,
        description: name,
        tags: "[]",
        digest: "sha256:" <> String.duplicate("d", 64),
        release_digest: "sha256:" <> String.duplicate("e", 64),
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: publisher,
        publisher_id: "local|local|sheet",
        source: "filesystem",
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    :ok
  end

  # An attach-only key of the person's own, holding the secret no card shows.
  defp key!(ctx) do
    {:ok, view} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "weather key",
        kind: "api_key",
        provider_hint: "weather.example",
        fields: %{"KEY" => @secret},
        destination: %{
          "hosts" => ["api.weather.example"],
          "methods" => ["GET"],
          "paths" => ["/v1/"]
        }
      })

    view
  end

  # A standing answer of the person's for `r:acme.weather` as a visit's
  # run of atlas reads one: for its caller exactly, under its line's digest.
  defp answered!(ctx, answer) do
    {:ok, _row} =
      Arca.Questions.put_standing(
        Sanctum.Context.actor(ctx),
        Map.merge(
          %{
            publisher: "acme",
            kind: "r",
            name: "weather",
            declaration_digest: Sanctum.Questions.line_digest(answer.line),
            caller: "tincture:local.atlas",
            effect: "allow",
            until: nil
          },
          answer
        ),
        verify: fn -> :ok end
      )

    :ok
  end

  defp pending(ctx),
    do: Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

  defp shares(ctx) do
    {:ok, shares} = Sanctum.Shares.list(ctx)
    shares
  end

  defp link(ctx, [share]), do: Sanctum.Shares.link(ctx.instance, share.id)

  defp owner(ctx), do: Sanctum.Tenancy.Users.public_name(ctx.instance, ctx.user_id)

  defp lines(ctx, thread) do
    {:ok, lines} = Sanctum.SharedThreads.messages(ctx.instance, ctx.user_id, thread.id)
    for %{content: content} <- lines, content =~ ~r/ shared \S+ here: /, do: content
  end

  # The day a chat was made, as its name says it.
  defp day(thread), do: Calendar.strftime(thread.created_at, "%-d %B")

  # The words of the label holding the input `selector`.
  defp label_of(view, selector),
    do:
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.parent_node()
      |> clean()

  # A card's facts drawn open, outside Details, each by its label: a list
  # by its lines.
  defp facts(view, selector) do
    nodes = view |> element(selector) |> render() |> LazyHTML.from_fragment()
    rows = LazyHTML.query(nodes, ~s([data-test="confirmation-facts"] > *))

    rows
    |> Enum.chunk_every(2)
    |> Map.new(fn [dt, dd] ->
      lines = dd |> LazyHTML.query("bdi.block") |> Enum.map(&clean/1)
      {clean(dt), if(length(lines) > 1, do: lines, else: clean(dd))}
    end)
  end

  # A card's details, each by its label, as the layer draws them: a
  # value of several lines, each its own isolated element, read as one
  # line joined by commas.
  defp details(view, selector) do
    nodes = view |> element(selector) |> render() |> LazyHTML.from_fragment()
    labels = nodes |> LazyHTML.query("details dt") |> Enum.map(&clean/1)

    values =
      nodes
      |> LazyHTML.query("details dd")
      |> Enum.map(fn dd ->
        case dd |> LazyHTML.query("bdi.block") |> Enum.map(&clean/1) do
          [_, _ | _] = lines -> Enum.join(lines, ", ")
          _one -> clean(dd)
        end
      end)

    Map.new(Enum.zip(labels, values))
  end

  defp clean(node), do: node |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()
end
