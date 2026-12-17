# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.WebhooksLiveTest do
  @moduledoc """
  The route is wired and gated, and the create form can express the
  replay-protection decision `Sanctum.Webhook.create/2` requires.

  The form must submit an explicit replay-protection choice when
  neither replay header is configured. Minting the webhook's secret is
  a sensitive change: the page asks through its system layer, nothing is
  minted until the person confirms the record, and the page then creates
  the webhook once.
  """

  use PrismWeb.ConnCase, async: false

  # The test guest's WIT folder, as a publish carries it beside the binary.
  @wit Cyfr.Test.Guests.unit_files(:reagent)

  import Phoenix.LiveViewTest
  import Prima.Test.Wait

  describe "GET /webhooks (unauthenticated)" do
    test "redirects to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/login"}}} =
               live(conn, athanor_path("/webhooks", "@nobody"))
    end
  end

  describe "the create form and the replay decision" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)

      ctx = %{
        Sanctum.TestContext.local()
        | athanor_id: seated_athanor().id,
          user_id: user.user_id
      }

      wasm = Cyfr.Test.Guests.wasm(:reagent)

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          wasm,
          %{
            name: "hook-target",
            version: "0.1.0",
            description: "webhook target"
          },
          unit_files: @wit
        )

      {view, _html} = mount_athanor(conn, "/webhooks")
      {:ok, view: view, ctx: ctx}
    end

    test "ticking the box creates a webhook that names neither header",
         %{view: view, ctx: ctx} do
      name = "console-hook-#{System.unique_integer([:positive])}"

      render_click(view, "toggle_create")

      # The form names the target reagent and its function, and no profile.
      refute has_element?(view, ~s(#webhook-form [name="profile_id"]))

      # N10: an empty replay header's box says it is empty, its grey words
      # never read as a header already in it.
      for header <- ~w(timestamp_header idempotency_key_header) do
        [placeholder] =
          view
          |> element(~s(#webhook-form input[name="#{header}"]))
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("input")
          |> LazyHTML.attribute("placeholder")

        assert placeholder =~ ~r/^None set, for example X-Cyfr-/
      end

      render_submit(view, "submit", %{
        "name" => name,
        "target_ref" => "r:local.hook-target",
        "accept_replays" => "on",
        "function" => "api#run",
        "args_template" => "{}"
      })

      # Past the replay decision, the create waits on its record, shown as
      # this page's own; nothing is minted and no error is written.
      refute :sys.get_state(view.pid).socket.assigns.form_error

      assert {:ok, [%{ref: ref, operation: "webhook.create"}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

      wait_until(fn -> render(view) =~ ~s(data-ref="#{ref}") end, 2_000, "the page's prompt")
      refute render(view) =~ "cnf_"
      assert {:error, :not_found} = Sanctum.Webhook.get(ctx, name)

      # Confirmed: the page creates it, once.
      Sanctum.TestContext.prove!(ctx, ref)
      wait_until(fn -> match?({:ok, _}, Sanctum.Webhook.get(ctx, name)) end, 2_000, "the create")

      refute :sys.get_state(view.pid).socket.assigns.form_error
      assert {:ok, %{name: ^name}} = Sanctum.Webhook.get(ctx, name)

      # Completed, the page's prompt closes, so nothing sits over the new
      # secret; a new webhook has no old secret to speak of.
      wait_until(
        fn -> not (render(view) =~ ~s(data-ref="#{ref}")) end,
        2_000,
        "the closed prompt"
      )

      assert render(view) =~ "not be shown again"
      refute has_element?(view, ~s([data-test="old-secret"]))
      # I2: its URL is at the private address, and the card says so.
      assert has_element?(view, ~s([data-test="webhook-local"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # The template's text first enters CYFR here, as raw text: a repeated
    # member is refused with its path, and a template naming `webhook`,
    # the parameter a delivery fills, is refused; nothing is asked or made.
    test "an arguments template that repeats a member or names webhook is refused",
         %{view: view, ctx: ctx} do
      render_click(view, "toggle_create")

      for {template, said} <- [
            {~s({"trap": false, "trap": true}), "repeated member at /trap"},
            {~s({"webhook": {}}), "may not name webhook"}
          ] do
        name = "template-#{System.unique_integer([:positive])}"

        render_submit(view, "submit", %{
          "name" => name,
          "target_ref" => "r:local.hook-target",
          "function" => "api#run",
          "accept_replays" => "on",
          "args_template" => template
        })

        assert :sys.get_state(view.pid).socket.assigns.form_error =~ said
        assert {:error, :not_found} = Sanctum.Webhook.get(ctx, name)
      end

      assert {:ok, []} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)
    end

    test "leaving it unticked refuses, and says which decision is missing",
         %{view: view} do
      render_click(view, "toggle_create")

      render_submit(view, "submit", %{
        "name" => "console-hook-refused-#{System.unique_integer([:positive])}",
        "target_ref" => "r:local.hook-target",
        "function" => "api#run",
        "args_template" => "{}"
      })

      # In the words the form's own boxes carry, right above its button.
      said = element(view, "#webhook-form-error")
      assert has_element?(view, ~s(#webhook-form-error + button[type="submit"]))

      assert said |> render() |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim() ==
               "Nothing was saved. Fill in Timestamp header or Idempotency key header, or tick " <>
                 "Accept replayed deliveries."

      form = view |> element("#webhook-form") |> render()

      for box <- ["Timestamp header", "Idempotency key header", "Accept replayed deliveries"],
          do: assert(Regex.scan(~r/#{box}/, form) |> length() > 1, box)
    end
  end

  describe "the list" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)

      ctx = %{
        Sanctum.TestContext.local()
        | athanor_id: seated_athanor().id,
          user_id: user.user_id
      }

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "listed-target",
            version: "0.1.0",
            description: "webhook target"
          },
          unit_files: @wit
        )

      name = "listed-hook-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Sanctum.TestContext.create_webhook(ctx, %{
          name: name,
          target_ref: "r:local.listed-target",
          function: "api#run",
          timestamp_header: "x-cyfr-timestamp",
          idempotency_key_header: "x-cyfr-delivery"
        })

      {view, _html} = mount_athanor(conn, "/webhooks")

      wait_until(
        fn -> has_element?(view, ~s([data-test="webhook-headers"])) end,
        2_000,
        "the list"
      )

      {:ok, view: view, name: name, ctx: ctx, conn: conn}
    end

    # I2: a CYFR with no browser address hands out its private address,
    # which no outside sender reaches; the page says so and names the way.
    test "a URL at the private address says nothing elsewhere reaches it, and a browser " <>
           "address's says nothing",
         %{view: view, conn: conn} do
      assert view |> element(~s([data-test="webhook-local"])) |> render() =~ "cyfr access"

      Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example.com"})
      {view, _html} = mount_athanor(conn, "/webhooks")
      wait_until(fn -> render(view) =~ "https://cyfr.example.com/hooks/" end, 2_000, "the list")
      refute has_element?(view, ~s([data-test="webhook-local"]))
    end

    # Review 3079, note 2: a tailnet browser address is reached by the
    # tailnet's devices alone, which the page says beside the URL.
    test "a URL at a tailnet address says only that tailnet's devices reach it",
         %{conn: conn} do
      Cyfr.Test.SanctumValues.browser!({:tailnet, "https://box.tail0000.ts.net"})
      {view, _html} = mount_athanor(conn, "/webhooks")

      wait_until(
        fn -> render(view) =~ "https://box.tail0000.ts.net/hooks/" end,
        2_000,
        "the list"
      )

      assert view |> element(~s([data-test="webhook-tailnet"])) |> render() =~
               "Only devices on this CYFR&#39;s tailnet reach this address"

      refute has_element?(view, ~s([data-test="webhook-local"]))
    end

    test "names every header a delivery is checked by, beside the signature header",
         %{view: view} do
      headers =
        view
        |> element(~s([data-test="webhook-headers"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("div div")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))

      assert headers == [
               "Signature: #{Prima.Webhook.default_signature_header()}",
               "Timestamp: x-cyfr-timestamp",
               "Idempotency key: x-cyfr-delivery"
             ]
    end

    test "Revoke asks in the owner's words and says what the owner answers, and the actions " <>
           "stack at phone width",
         %{view: view, name: name, ctx: ctx} do
      view
      |> element(~s(button[phx-click="ask_revoke"][phx-value-id="#{name}"]))
      |> render_click()

      %{title: title, sentence: sentence} = Sanctum.Catalog.words("webhook.revoke")

      assert ask_card(view) == %{
               title: "#{title} #{name}?",
               sentence: sentence,
               label: "Revoke webhook"
             }

      assert has_element?(view, ~s([data-test="webhook-actions"].flex-col))

      html = answer_ask(view)
      assert html =~ "The webhook #{name} is revoked."
      refute html =~ "Webhook revoked."
      assert {:ok, hooks} = Sanctum.Webhook.list(ctx)
      refute Enum.any?(hooks, &(&1.name == name))
    end

    test "revoking the webhook being edited closes its form, and another's stays open",
         %{view: view, name: name, ctx: ctx} do
      {:ok, _} =
        Sanctum.TestContext.create_webhook(ctx, %{
          name: "kept-hook",
          target_ref: "r:local.listed-target",
          function: "api#run",
          replay_protection: "none"
        })

      send(view.pid, :load_data)
      render_click(view, "edit", %{"id" => "kept-hook"})
      render_click(view, "ask_revoke", %{"id" => name})
      answer_ask(view)
      assert has_element?(view, "#webhook-form")

      render_click(view, "ask_revoke", %{"id" => "kept-hook"})
      answer_ask(view)
      refute has_element?(view, "#webhook-form")
    end

    test "a refused Revoke reads the list again: a webhook revoked meanwhile offers no Revoke",
         %{view: view, name: name, ctx: ctx} do
      render_click(view, "ask_revoke", %{"id" => name})
      :ok = Sanctum.Webhook.revoke(ctx, name)

      html = answer_ask(view)
      refute html =~ "Failed to revoke:"
      assert html =~ "not found"
      refute has_element?(view, ~s(button[phx-click="ask_revoke"][phx-value-id="#{name}"]))
    end

    test "an edit that empties a replay header clears it, and sends nothing it did not change",
         %{view: view, name: name, ctx: ctx} do
      render_click(view, "edit", %{"id" => name})

      view
      |> form("#webhook-form", %{"idempotency_key_header" => ""})
      |> render_submit()

      refute :sys.get_state(view.pid).socket.assigns.form_error
      assert {:ok, hook} = Sanctum.Webhook.get(ctx, name)
      assert hook.idempotency_key_header in [nil, ""]
      assert hook.timestamp_header == "x-cyfr-timestamp"
      assert hook.function == "api#run"
    end

    test "a list that could not be read says so with the refusal's sentence, never that there are none",
         %{view: view} do
      Arca.Repo.query!("ALTER TABLE webhooks RENAME TO webhooks_unavailable")

      # The page reads its list again; its process answers the render
      # only after that read.
      ExUnit.CaptureLog.capture_log(fn ->
        send(view.pid, :load_data)
        render(view)
      end)

      assert has_element?(
               view,
               ~s([data-test="webhooks-unread"]),
               "Your webhooks could not be read: "
             )

      refute render(view) =~ "No webhooks created"
    end
  end

  describe "an edit sends what the person changed, as they wrote it" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)

      ctx = %{
        Sanctum.TestContext.local()
        | athanor_id: seated_athanor().id,
          user_id: user.user_id
      }

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: "edited-target", version: "0.1.0", description: "webhook target"},
          unit_files: @wit
        )

      name = "edited-hook-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Sanctum.TestContext.create_webhook(ctx, %{
          name: name,
          target_ref: "r:local.edited-target",
          function: "api#run",
          timestamp_header: "x-cyfr-timestamp",
          idempotency_key_header: "x-cyfr-delivery",
          description: "before",
          rate_limit: "100/1m",
          args_template: %{"n" => 1}
        })

      {view, _html} = mount_athanor(conn, "/webhooks")

      wait_until(
        fn -> has_element?(view, ~s([data-test="webhook-headers"])) end,
        2_000,
        "the list"
      )

      {:ok, view: view, name: name, ctx: ctx}
    end

    test "a template's 1 written as 1.0 is a change, and lands as written",
         %{view: view, ctx: ctx, name: name} do
      render_click(view, "edit", %{"id" => name})

      view
      |> form("#webhook-form", %{"args_template" => ~s({"n":1.0}), "description" => "after"})
      |> render_submit()

      # N19: a saved Edit says so.
      assert render(view) =~ "Webhook updated."

      {:ok, hook} = Sanctum.Webhook.get(ctx, name)
      assert hook.description == "after"
      assert hook.args_template === %{"n" => 1.0}
    end

    test "fields changed elsewhere since the form opened are left as they now stand",
         %{view: view, ctx: ctx, name: name} do
      render_click(view, "edit", %{"id" => name})

      {:ok, _} =
        Sanctum.Webhook.update(ctx, name, %{
          timestamp_header: "x-time",
          rate_limit: "20/1m",
          args_template: %{"other" => 2}
        })

      view |> form("#webhook-form", %{"description" => ""}) |> render_submit()

      {:ok, hook} = Sanctum.Webhook.get(ctx, name)

      assert {hook.description, hook.timestamp_header, hook.rate_limit, hook.args_template} ==
               {"", "x-time", "20/1m", %{"other" => 2}}
    end

    test "accept replays, ticked when the form opened and left so, stays out of a description edit",
         %{view: view, ctx: ctx, name: name} do
      {:ok, _} =
        Sanctum.Webhook.update(ctx, name, %{
          timestamp_header: "",
          idempotency_key_header: "",
          replay_protection: "none"
        })

      send(view.pid, :load_data)
      render(view)
      render_click(view, "edit", %{"id" => name})
      assert has_element?(view, "#webhook-form [name=accept_replays][checked]")

      view |> form("#webhook-form", %{"description" => "only-this"}) |> render_submit()

      assert {:ok, %{description: "only-this"}} = Sanctum.Webhook.get(ctx, name)

      [input] =
        for row <- Arca.Repo.all(Arca.Schemas.CallLog),
            row.tool == "webhook" and row.action == "update",
            do: row.input

      refute input =~ "replay_protection"
    end

    test "accept replays ticked while both headers are cleared is sent, and the webhook saved",
         %{view: view, ctx: ctx, name: name} do
      render_click(view, "edit", %{"id" => name})
      refute has_element?(view, "#webhook-form [name=accept_replays][checked]")

      view
      |> form("#webhook-form", %{
        "timestamp_header" => "",
        "idempotency_key_header" => "",
        "accept_replays" => "on"
      })
      |> render_submit()

      refute :sys.get_state(view.pid).socket.assigns.form_error
      assert {:ok, hook} = Sanctum.Webhook.get(ctx, name)
      assert hook.timestamp_header in [nil, ""] and hook.idempotency_key_header in [nil, ""]
    end

    test "a target that cannot run says why at Save changes, as it does at Create webhook",
         %{view: view, name: name} do
      for target <- ["r:local.not-installed", "no-reference"] do
        render_click(view, "edit", %{"id" => name})
        view |> form("#webhook-form", %{"target_ref" => target}) |> render_submit()
        said = :sys.get_state(view.pid).socket.assigns.form_error
        assert said =~ target
        refute said =~ "Failed to update"
      end
    end

    test "emptying the only replay header with the box unticked is refused at Save changes in " <>
           "the form's own words, and nothing is saved",
         %{view: view, ctx: ctx, name: name} do
      {:ok, _} = Sanctum.Webhook.update(ctx, name, %{idempotency_key_header: ""})
      send(view.pid, :load_data)
      render_click(view, "edit", %{"id" => name})
      view |> form("#webhook-form", %{"timestamp_header" => ""}) |> render_submit()

      assert has_element?(
               view,
               "#webhook-form-error",
               "Nothing was saved. Fill in Timestamp header or Idempotency key header, or tick " <>
                 "Accept replayed deliveries."
             )

      assert {:ok, %{timestamp_header: "x-cyfr-timestamp"}} = Sanctum.Webhook.get(ctx, name)
    end

    test "accept replays unticked beside a description edit is a change: with no header to " <>
           "refuse replays by, the form says so and saves nothing",
         %{view: view, ctx: ctx, name: name} do
      {:ok, _} =
        Sanctum.Webhook.update(ctx, name, %{
          timestamp_header: "",
          idempotency_key_header: "",
          replay_protection: "none"
        })

      send(view.pid, :load_data)
      render(view)
      render_click(view, "edit", %{"id" => name})
      assert has_element?(view, "#webhook-form [name=accept_replays][checked]")

      params = %{
        "description" => "new description",
        "args_template" => ~s({"n":1}),
        "target_ref" => "r:local.edited-target",
        "function" => "api#run",
        "rate_limit" => "100/1m",
        "timestamp_header" => "",
        "idempotency_key_header" => ""
      }

      render_change(view, "form_changed", params)
      refute has_element?(view, "#webhook-form [name=accept_replays][checked]")
      render_submit(view, "submit", params)

      assert has_element?(view, "#webhook-form-error", "Accept replayed deliveries")
      assert {:ok, %{description: "before"}} = Sanctum.Webhook.get(ctx, name)
    end
  end
end
