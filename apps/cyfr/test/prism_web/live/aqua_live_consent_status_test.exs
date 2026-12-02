# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLiveConsentStatusTest do
  @moduledoc """
  What the Aqua page says about consent: a row and a Grant again per
  source whose consent no longer answers or leaves out actions it asks
  for, nothing when none does, and — when the status could not be read —
  one line that says so and offers nothing to press. An outage never
  reads as "all consents current".
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias PrismWeb.AquaLive

  test "an unreadable status is one line, with no Grant again" do
    for refused <- [:unavailable, :corrupt, :forbidden] do
      html = render_component(&AquaLive.consent_status/1, stale_consents: {:error, refused})

      assert html =~ "Consent status unavailable"
      assert [_one] = Regex.scan(~r/role="status"/, html)
      refute html =~ "Grant again"
      refute html =~ "open_consent"
    end
  end

  # A row as `Aqua.stale_consent_refs/1` gives it.
  defp row(ref, state, gaps, profile_id \\ "prof-test") do
    %{
      ref: ref,
      state: state,
      gaps: Map.merge(%{actions: [], parts: [], hands: %{}}, gaps),
      profile_id: profile_id
    }
  end

  defp warning(ref, state, gaps) do
    html =
      render_component(&AquaLive.consent_status/1, stale_consents: {:ok, [row(ref, state, gaps)]})

    {html, texts(html, ~s([id="aqua-consent-drift-#{ref}"] p))}
  end

  # A source whose ask moved since its consent, a seed upgrade among the
  # ways, reads as changed and cannot run; its Grant again names the grant
  # it compared.
  test "a stale source is a row saying what it uses changed, with its own Grant again" do
    {html, sentence} = warning("r:local.uses-remote", :stale, %{})

    assert sentence == [
             "What uses-remote uses changed since this athanor consented — a capability, the " <>
               "model it runs on or a reagent it calls — so it cannot run until you consent again."
           ]

    button =
      ~s(button[phx-click="open_consent"][phx-value-ref="r:local.uses-remote"]) <>
        ~s([phx-value-profile="prof-test"])

    assert texts(html, button) == ["Grant again"]
    refute html =~ "Consent status unavailable"
  end

  # The status lists a local entry that declares dependencies or tools
  # whatever its kind (`Compendium.local_source_refs/1`): each is named
  # by its name.
  test "a stale local entry of either kind is named by its name" do
    for ref <- ["r:local.uses-remote", "t:local.uses-remote"] do
      {html, sentence} = warning(ref, :stale, %{})

      assert [~s(What uses-remote uses changed since this athanor consented) <> _] = sentence

      button = ~s(button[phx-click="open_consent"][phx-value-ref="#{ref}"])
      assert texts(html, button) == ["Grant again"]
    end
  end

  # A grant that answers for its source but left actions out says which,
  # in the words each is declared with, that a call to one is refused, and
  # how to add them: the boxes the sheet marks; never that the athanor
  # consented to an older source.
  test "a narrowed grant is a row naming what it leaves out and how to add it" do
    {html, sentence} = warning("agent:local.aqua", :narrowed, %{actions: ["notes.keep"]})

    assert sentence == [
             "Your grant for Aqua leaves out one action it asks for " <>
               "(#{Aqua.action_title("notes", "keep")}), so a call to it is refused. " <>
               "To allow it, press Grant again and tick the box marked not in your grant."
           ]

    button = ~s(button[phx-click="open_consent"][phx-value-ref="agent:local.aqua"])
    assert texts(html, button) == ["Grant again"]
    refute html =~ "older"
    refute html =~ "notes.keep"
  end

  test "a narrowed grant past four actions names four, counts the rest, and names a reagent " <>
         "by its name" do
    missing = ~w(notes.keep notes.pin notes.list notes.read notes.forget notes.search)
    {_html, sentence} = warning("r:local.keeper", :narrowed, %{actions: missing})

    shown =
      missing
      |> Enum.take(4)
      |> Enum.map_join(", ", &apply(Aqua, :action_title, String.split(&1, ".")))

    assert sentence == [
             "Your grant for keeper leaves out 6 actions it asks for (#{shown} and 2 more), " <>
               "so a call to one is refused. To allow them, press Grant again and tick the " <>
               "boxes marked not in your grant."
           ]
  end

  # The provider's own search left out is not refused: a turn never asks
  # the model for it (`Aqua.Loop.Request.native_search?/2`), so the row
  # says it is not used.
  test "a grant that leaves out Search says it is not used, alone or beside actions" do
    {_html, alone} = warning("agent:local.aqua", :narrowed, %{actions: ["native_search"]})

    assert alone == [
             "Your grant for Aqua leaves out Search, so Aqua does not use it. To allow it, " <>
               "press Grant again and tick the box marked not in your grant."
           ]

    refute hd(alone) =~ "refused"

    {_html, beside} =
      warning("agent:local.aqua", :narrowed, %{actions: ["native_search", "notes.keep"]})

    assert beside == [
             "Your grant for Aqua leaves out one action it asks for " <>
               "(#{Aqua.action_title("notes", "keep")}), so a call to it is refused. It also " <>
               "leaves out Search, so Aqua does not use it. To allow them, press Grant again " <>
               "and tick the boxes marked not in your grant."
           ]
  end

  # A reagent the source runs on whose grant leaves out what it asks
  # for is named beside the actions, or alone: its folders and actions are
  # boxes of their own on the sheet.
  test "a narrowed grant names each reagent it runs on that its grant leaves part of out" do
    {_html, beside} =
      warning("agent:local.aqua", :narrowed, %{
        actions: ["notes.keep"],
        parts: ["r:local.files"]
      })

    assert beside == [
             "Your grant for Aqua leaves out one action it asks for " <>
               "(#{Aqua.action_title("notes", "keep")}), so a call to it is refused. It also " <>
               "leaves out part of what its reagent files asks for, so a call that needs it " <>
               "is refused. To allow them, press Grant again and tick the boxes marked not in " <>
               "your grant."
           ]

    {_html, one} = warning("agent:local.aqua", :narrowed, %{parts: ["r:local.files"]})

    assert one == [
             "Your grant for Aqua leaves out part of what its reagent files asks for, so a " <>
               "call that needs it is refused. To allow it, press Grant again and tick the " <>
               "boxes marked not in your grant."
           ]

    {_html, two} =
      warning("r:local.fetcher", :narrowed, %{
        parts: ["r:local.files", "r:local.http"]
      })

    assert two == [
             "Your grant for fetcher leaves out part of what its reagents files and http " <>
               "ask for, so a call that needs them is refused. To allow them, press Grant " <>
               "again and tick the boxes marked not in your grant."
           ]
  end

  test "nothing stale renders nothing" do
    html = render_component(&AquaLive.consent_status/1, stale_consents: {:ok, []})

    refute html =~ "Grant again"
    refute html =~ "Consent status unavailable"
  end

  defp texts(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
  end
end

defmodule PrismWeb.AquaLiveConsentStatusTest.GrantTest do
  @moduledoc """
  The consent the Aqua page asks for (`open_consent`, which its
  consent status rows and its setup's steps both send) opens on the plan's
  suggestion: the model's one key is bound before the person does
  anything, and that is what the grant commits.
  """

  use PrismWeb.ConnCase, async: false

  setup %{conn: conn} do
    test_path = Path.join(System.tmp_dir!(), "aqua_consent_#{:rand.uniform(1_000_000)}")
    original = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf(test_path)

      if original,
        do: Application.put_env(:arca, :test_storage, original),
        else: Application.delete_env(:arca, :test_storage)
    end)

    # Stop restoration-created work before the base path moves.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
    {:ok, conn: conn, ctx: ctx}
  end

  # Seat the soul on a crew member of its own that names `ref`, and put
  # it back afterwards: Aqua runs on the brain of the member it names.
  defp soul_names_brain!(ctx, ref) do
    {:ok, soul} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => "aqua"})
    was = soul["member"]

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "create",
        "name" => "brain",
        "title" => "Brain",
        "brain_ref" => ref
      })

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => "brain"})

    on_exit(fn ->
      assert {:ok, _} =
               Cyfr.Test.AquaTool.call(ctx, %{
                 "action" => "update",
                 "name" => "aqua",
                 "member" => was
               })

      assert {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "delete", "name" => "brain"})

      assert {:ok, restored} =
               Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => "aqua"})

      assert restored["member"] == was
    end)

    # Stop live readers before restoring the soul they read.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    :ok
  end

  test "the page's consent opens with the model's key bound, and grants it",
       %{conn: conn, ctx: ctx} do
    ref = "r:local.openai"
    :ok = soul_names_brain!(ctx, ref)

    # A brain is one of Aqua's fixed list (`Aqua.Models.brains/0`): the
    # chat fixture published under one of its names.
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:chat_fixture),
        %{
          name: "openai",
          version: "0.1.0",
          description: "A model reagent",
          manifest:
            Jason.encode!(%{
              "needs" => %{
                "api_key" => %{
                  "type" => "api_key:status.test",
                  "reason" => "to call the model with your key",
                  "fields" => ["STATUS_API_KEY"],
                  "required" => true,
                  "hosts" => ["api.status.example"]
                }
              },
              "caps" => %{"egress" => %{"domains" => ["api.status.example"]}}
            })
        },
        unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
      )

    # The model reads its key itself, so the entry is disclosed.
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "status key",
        kind: "api_key",
        provider_hint: "status.test",
        fields: %{"STATUS_API_KEY" => "sk-status"},
        destination: %{"hosts" => ["api.status.example"]},
        disclose: true
      })

    {view, _html} = mount_athanor(conn, "/aqua?setup=1")

    view |> element("#aqua-setup-brain-openai input") |> render_click()
    view |> element("#aqua-setup-step-openai button", "Enter the key") |> render_click()

    # Nothing picked: the plan's suggestion is already the binding.
    assert has_element?(
             view,
             ~s(#system-layer-dialog [data-test="grant-pick"][aria-pressed="true"]),
             entry.name
           )

    view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()

    Prima.Test.Wait.wait_until(
      fn -> render(view) =~ "Asking openai" end,
      5_000,
      "the grant"
    )

    {:ok, [%{id: profile_id} | _]} = Sanctum.Consent.profiles(ctx, ref)
    {:ok, head} = Sanctum.Consent.head_consent(ctx, profile_id)
    assert Enum.any?(head.vault_refs, &(&1.vault_entry_id == entry.id))
    Cyfr.Test.Sandbox.end_views()
  end
end
