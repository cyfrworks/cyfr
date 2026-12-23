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
    # The refusal stands under the template, in the fold it opens, and
    # goes when the template changes.
    test "an arguments template that repeats a member or names webhook is refused under " <>
           "its field, in the fold it opens",
         %{view: view, ctx: ctx} do
      render_click(view, "toggle_create")
      refute has_element?(view, "#webhook-form details[open]")

      for {template, said} <- [
            {~s({"trap": false, "trap": true}), "repeated member at /trap"},
            {~s({"webhook": {}}), "may not name webhook"},
            {Jason.encode!(%{"text" => String.duplicate(~s("), 7_000)}),
             "too long to show in full"}
          ] do
        name = "template-#{System.unique_integer([:positive])}"

        fields = %{
          "name" => name,
          "target_ref" => "r:local.hook-target",
          "function" => "api#run",
          "accept_replays" => "on",
          "args_template" => template
        }

        render_submit(view, "submit", fields)

        assert has_element?(
                 view,
                 ~s|#webhook-form details[open] #webhook-template-refusal[role="alert"]|,
                 said
               )

        assert has_element?(
                 view,
                 ~s|details[open] textarea[aria-describedby="webhook-template-refusal"]|
               )

        refute has_element?(view, "#webhook-form-error")
        assert {:error, :not_found} = Sanctum.Webhook.get(ctx, name)

        render_change(view, "form_changed", Map.put(fields, "args_template", "{}"))

        refute has_element?(view, "#webhook-template-refusal")
        assert has_element?(view, ~s|#webhook-form details[open] [name="args_template"]|)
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

      # In the words the form's own boxes carry, under the three choices
      # it is about, which it is tied to.
      said =
        element(view, ~s([data-test="webhook-replays"] #webhook-replays-refusal[role="alert"]))

      assert has_element?(
               view,
               ~s(fieldset[data-test="webhook-replays"][aria-describedby="webhook-replays-refusal"])
             )

      refute has_element?(view, "#webhook-form-error")

      assert said |> render() |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim() ==
               "Nothing was saved. Fill in Timestamp header or Idempotency key header, or tick " <>
                 "Accept replayed deliveries."

      form = view |> element("#webhook-form") |> render()

      for box <- ["Timestamp header", "Idempotency key header", "Accept replayed deliveries"],
          do: assert(Regex.scan(~r/#{box}/, form) |> length() > 1, box)
    end
  end

  describe "the form" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)

      ctx = %{
        Sanctum.TestContext.local()
        | athanor_id: seated_athanor().id,
          user_id: user.user_id
      }

      {:ok, conn: conn, ctx: ctx}
    end

    defp publish!(ctx, name) do
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: name, version: "0.1.0", description: "webhook target"},
          unit_files: @wit
        )
    end

    defp opened!(conn) do
      {view, _html} = mount_athanor(conn, "/webhooks")

      wait_until(
        fn -> not has_element?(view, "#page-content .waits", "Loading…") end,
        2_000,
        "the page"
      )

      render_click(view, "toggle_create")
      view
    end

    defp offered(view, field) do
      view
      |> element(~s(#webhook-form select[name="#{field}"]))
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("option:not([disabled])")
      |> LazyHTML.attribute("value")
      |> Enum.reject(&(&1 == ""))
    end

    # Made through the form as a person fills it, confirmed, and read back.
    defp made!(view, ctx, fields) do
      view |> form("#webhook-form", fields) |> render_submit()

      assert {:ok, [%{ref: ref, operation: "webhook.create"}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

      Sanctum.TestContext.prove!(ctx, ref)
      name = fields["name"]
      wait_until(fn -> match?({:ok, _}, Sanctum.Webhook.get(ctx, name)) end, 2_000, "the create")
      {:ok, hook} = Sanctum.Webhook.get(ctx, name)
      hook
    end

    test "says which way its addresses go, and who reaches one before any is made: this " <>
           "computer alone, a tailnet's devices, or anyone holding it",
         %{conn: conn} do
      view = opened!(conn)

      assert has_element?(
               view,
               "[data-explain]",
               "Addresses other services call to start something here."
             )

      assert has_element?(
               view,
               ~s(#webhook-form [data-test="webhook-reach"] [data-test="webhook-local"]),
               "This address opens only on the computer that runs CYFR: a service elsewhere cannot reach it."
             )

      # With the form closed and nothing listed, the page says it too.
      render_click(view, "toggle_create")
      assert has_element?(view, ~s([data-test="webhooks-none"] [data-test="webhook-local"]))

      Cyfr.Test.SanctumValues.browser!({:tailnet, "https://box.tail0000.ts.net"})
      view = opened!(conn)

      assert has_element?(
               view,
               ~s(#webhook-form [data-test="webhook-reach"] [data-test="webhook-tailnet"])
             )

      refute has_element?(view, ~s([data-test="webhook-local"]))

      Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example.com"})
      view = opened!(conn)

      assert has_element?(
               view,
               ~s(#webhook-form [data-test="webhook-reach"] [data-test="webhook-public"]),
               "Anyone who has the address can send to it."
             )

      render_click(view, "toggle_create")
      assert has_element?(view, ~s([data-test="webhooks-none"] [data-test="webhook-public"]))
    end

    test "offers the installed reagents and the chosen one's functions, and a webhook made by " <>
           "the pickers names the target and function a typed one named",
         %{conn: conn, ctx: ctx} do
      publish!(ctx, "picked-target")
      view = opened!(conn)

      assert [ref] = Enum.filter(offered(view, "target_ref"), &(&1 =~ "picked-target"))
      assert ref == "r:local.picked-target:0.1.0"

      # A reagent reads as its name and version; its reference is the
      # option's value alone.
      assert view
             |> element(~s(#webhook-form select[name="target_ref"] option[value="#{ref}"]))
             |> render() =~ ~r/>\s*picked-target 0\.1\.0\s*</

      # No function is offered until a reagent is chosen: the field is typed.
      assert has_element?(view, ~s(#webhook-form input[name="function"]))

      view |> form("#webhook-form", %{"target_ref" => ref}) |> render_change()
      assert "api#run" in offered(view, "function")
      refute has_element?(view, ~s(#webhook-form input[name="function"]))

      name = "picked-#{System.unique_integer([:positive])}"

      hook =
        made!(view, ctx, %{
          "name" => name,
          "target_ref" => ref,
          "function" => "api#run",
          "accept_replays" => "on"
        })

      assert %{target_ref: ^ref, function: "api#run"} = hook

      # Typed, in the field under Advanced, the same reference: the same
      # two arguments reach the owner.
      typed = "typed-#{System.unique_integer([:positive])}"

      render_click(view, "toggle_create")

      assert has_element?(
               view,
               ~s(#webhook-form details#webhook-advanced input[name="typed_ref"])
             )

      view |> form("#webhook-form", %{"typed_ref" => ref}) |> render_change()
      assert "api#run" in offered(view, "function")

      other =
        made!(view, ctx, %{
          "name" => typed,
          "typed_ref" => ref,
          "function" => "api#run",
          "accept_replays" => "on"
        })

      same =
        &Map.take(&1, [
          :target_ref,
          :function,
          :args_template,
          :signature_header,
          :timestamp_header,
          :idempotency_key_header,
          :rate_limit,
          :description
        ])

      assert same.(other) == same.(hook)
      Cyfr.Test.Sandbox.end_views()
    end

    test "a reference typed with no version reaches the owner as typed, and wins over the one picked",
         %{conn: conn, ctx: ctx} do
      publish!(ctx, "loose-target")
      publish!(ctx, "other-target")
      view = opened!(conn)
      [picked] = Enum.filter(offered(view, "target_ref"), &(&1 =~ "other-target"))
      view |> form("#webhook-form", %{"target_ref" => picked}) |> render_change()

      # The reference typed names the reagent: its functions are offered.
      view |> form("#webhook-form", %{"typed_ref" => "r:local.loose-target"}) |> render_change()
      assert "api#run" in offered(view, "function")

      hook =
        made!(view, ctx, %{
          "name" => "loose-#{System.unique_integer([:positive])}",
          "target_ref" => picked,
          "typed_ref" => "r:local.loose-target",
          "function" => "api#run",
          "accept_replays" => "on"
        })

      assert hook.target_ref == "r:local.loose-target"

      # Edited, a reagent the picker does not list stands in the field
      # that names what it runs, chosen and in words, never hidden in the
      # fold with that field reading empty.
      render_click(view, "edit", %{"id" => hook.name})

      assert view
             |> element(
               ~s(#webhook-form select[name="target_ref"] option[value="r:local.loose-target"][selected])
             )
             |> render() =~ ~r/>\s*loose-target\s*</

      assert has_element?(view, ~s(#webhook-form input[name="typed_ref"][value=""]))
      refute has_element?(view, "#webhook-form details[open]")
      assert offered(view, "function") |> Enum.member?("api#run")
      Cyfr.Test.Sandbox.end_views()
    end

    test "another reagent named lets go of the function, whose choices are that reagent's " <>
           "alone, and a function that is not its own is refused under the field, nothing asked",
         %{conn: conn, ctx: ctx} do
      publish!(ctx, "first-target")
      publish!(ctx, "second-target")
      view = opened!(conn)
      [first] = Enum.filter(offered(view, "target_ref"), &(&1 =~ "first-target"))
      [second] = Enum.filter(offered(view, "target_ref"), &(&1 =~ "second-target"))
      held = fn -> :sys.get_state(view.pid).socket.assigns end

      view |> form("#webhook-form", %{"target_ref" => first}) |> render_change()
      view |> form("#webhook-form", %{"function" => "api#run"}) |> render_change()
      assert held.().form_function == "api#run"

      # Another reagent: nothing is chosen, and what is offered is what that
      # reagent has, read for it, with nothing held over from the one before.
      view |> form("#webhook-form", %{"target_ref" => second}) |> render_change()
      assert held.().form_function == ""

      refute has_element?(
               view,
               ~s|#webhook-form select[name="function"] option[selected]:not([value=""])|
             )

      assert {:read, offered(view, "function")} == held.().functions

      # A function that is not the named reagent's, sent by hand as a page
      # could once send it: refused under the field, and nothing waits to
      # be confirmed.
      render_submit(view, "submit", %{
        "name" => "mismatch-#{System.unique_integer([:positive])}",
        "target_ref" => second,
        "function" => "chat#chat",
        "accept_replays" => "on",
        "args_template" => "{}"
      })

      assert has_element?(
               view,
               ~s(#webhook-function-refusal[role="alert"]),
               "second-target 0.1.0 has no function chat#chat. Choose one of its own."
             )

      refute has_element?(view, "#webhook-form-error")

      assert {:ok, []} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

      # A choice among its own clears the refusal.
      view |> form("#webhook-form", %{"function" => "api#run"}) |> render_change()
      refute has_element?(view, "#webhook-function-refusal")

      # No function chosen, and no reagent named, are each refused under
      # their own field.
      render_submit(view, "submit", %{
        "name" => "none",
        "target_ref" => second,
        "function" => "",
        "accept_replays" => "on",
        "args_template" => "{}"
      })

      assert has_element?(view, "#webhook-function-refusal", "Choose which function it runs.")

      render_submit(view, "submit", %{
        "name" => "none",
        "target_ref" => "",
        "function" => "api#run",
        "accept_replays" => "on",
        "args_template" => "{}"
      })

      assert has_element?(view, ~s(#webhook-target-refusal[role="alert"]), "Choose what it runs.")
      Cyfr.Test.Sandbox.end_views()
    end

    test "an edit that names another reagent sends the function chosen among its own, never the one held",
         %{conn: conn, ctx: ctx} do
      publish!(ctx, "before-target")
      publish!(ctx, "after-target")
      view = opened!(conn)
      [before] = Enum.filter(offered(view, "target_ref"), &(&1 =~ "before-target"))
      [later] = Enum.filter(offered(view, "target_ref"), &(&1 =~ "after-target"))
      view |> form("#webhook-form", %{"target_ref" => before}) |> render_change()

      hook =
        made!(view, ctx, %{
          "name" => "moved-#{System.unique_integer([:positive])}",
          "target_ref" => before,
          "function" => "api#run",
          "accept_replays" => "on"
        })

      send(view.pid, :load_data)
      render(view)
      render_click(view, "edit", %{"id" => hook.name})
      view |> form("#webhook-form", %{"target_ref" => later}) |> render_change()
      assert :sys.get_state(view.pid).socket.assigns.form_function == ""

      # Saved with no function chosen for the new reagent: refused, nothing saved.
      view |> form("#webhook-form", %{"target_ref" => later, "function" => ""}) |> render_submit()
      assert has_element?(view, "#webhook-function-refusal", "Choose which function it runs.")
      assert {:ok, %{target_ref: ^before}} = Sanctum.Webhook.get(ctx, hook.name)

      view
      |> form("#webhook-form", %{"target_ref" => later, "function" => "api#run"})
      |> render_submit()

      assert {:ok, %{target_ref: ^later, function: "api#run"}} =
               Sanctum.Webhook.get(ctx, hook.name)

      Cyfr.Test.Sandbox.end_views()
    end

    test "a corrected choice for a delivery sent twice clears its refusal", %{
      conn: conn,
      ctx: ctx
    } do
      publish!(ctx, "fixed-target")
      view = opened!(conn)
      [ref] = Enum.filter(offered(view, "target_ref"), &(&1 =~ "fixed-target"))
      fields = %{"name" => "fixed", "target_ref" => ref, "function" => "api#run"}
      view |> form("#webhook-form", %{"target_ref" => ref}) |> render_change()
      view |> form("#webhook-form", fields) |> render_submit()
      assert has_element?(view, "#webhook-replays-refusal")

      view |> form("#webhook-form", Map.put(fields, "accept_replays", "on")) |> render_change()
      refute has_element?(view, "#webhook-replays-refusal")

      # And a header filled in does the same. (An unticked box sends no
      # parameter, so the change is sent as the browser sends it.)
      render_change(view, "form_changed", fields)
      render_submit(view, "submit", Map.put(fields, "args_template", "{}"))
      assert has_element?(view, "#webhook-replays-refusal")

      render_change(view, "form_changed", Map.put(fields, "timestamp_header", "X-Sent-At"))

      refute has_element?(view, "#webhook-replays-refusal")
    end

    # The owner's refusal of a reference typed under Advanced is about that
    # field: it stands there, in the fold it opens.
    test "a typed reference the owner refuses is refused under its field, in the fold it opens",
         %{conn: conn, ctx: ctx} do
      publish!(ctx, "listed-target")
      view = opened!(conn)
      refute has_element?(view, "#webhook-form details[open]")
      name = "typed-refused-#{System.unique_integer([:positive])}"

      fields = %{
        "name" => name,
        "typed_ref" => "r:local.not-installed",
        "function" => "api#run",
        "accept_replays" => "on",
        "args_template" => "{}"
      }

      render_submit(view, "submit", fields)

      assert has_element?(
               view,
               ~s|#webhook-form details[open] #webhook-typed-refusal[role="alert"]|,
               "not-installed"
             )

      refute has_element?(view, "#webhook-form-error")
      assert {:error, :not_found} = Sanctum.Webhook.get(ctx, name)

      render_change(view, "form_changed", Map.put(fields, "typed_ref", "r:local.other"))
      refute has_element?(view, "#webhook-typed-refusal")
    end

    test "every label is tied to its field by the shared parts, and the form's own refusal to the form",
         %{conn: conn} do
      source = File.read!(Path.expand("../../../lib/prism_web/live/webhooks_live.ex", __DIR__))

      # No label is written by hand: a field's is `form_field`'s, the tick
      # box's `tick_field`'s.
      refute source =~ ~r/<label\b/
      assert source =~ ~s(<.tick_field\n)

      view = opened!(conn)
      assert has_element?(view, ~s(#webhook-form input#webhook-accept-replays[type="checkbox"]))

      assert has_element?(
               view,
               ~s(#webhook-form label[for="webhook-accept-replays"]),
               "Accept replayed deliveries"
             )

      assert render(view) =~ "Only where the sender sends neither header"

      assert source =~ ~s(aria-describedby={@form_error && "webhook-form-error"})
      assert source =~ ~s(<.field_refusal :if={@form_error} id="webhook-form-error">)
      refute source =~ "offered(@functions"
    end

    test "a reagent read to have no function a webhook can run is refused under Function, whatever is typed",
         %{conn: conn, ctx: ctx} do
      # A reagent registered with no function a JSON caller can call: its
      # functions document, as the registry holds it, lists none.
      publish!(ctx, "no-json-target")
      require Ecto.Query

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.where(Arca.Schemas.Entry, name: "no-json-target"),
          set: [functions: "[]"]
        )

      view = opened!(conn)
      [ref] = Enum.filter(offered(view, "target_ref"), &(&1 =~ "no-json-target"))
      view |> form("#webhook-form", %{"target_ref" => ref}) |> render_change()

      # Its functions were read: none is offered, and the form says so
      # before a press, not that they could not be read.
      none = "no-json-target 0.1.0 has no function a webhook can run. Choose another reagent."
      assert offered(view, "function") == []
      refute has_element?(view, ~s(#webhook-form input[name="function"]))
      assert render(view) =~ none
      refute render(view) =~ "could not be read"

      name = "no-json-#{System.unique_integer([:positive])}"

      render_submit(view, "submit", %{
        "name" => name,
        "target_ref" => ref,
        "function" => "api#wrong",
        "accept_replays" => "on",
        "args_template" => "{}"
      })

      assert has_element?(view, ~s(#webhook-function-refusal[role="alert"]), none)
      refute has_element?(view, "#webhook-form-error")

      assert {:ok, []} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

      assert {:error, :not_found} = Sanctum.Webhook.get(ctx, name)
      Cyfr.Test.Sandbox.end_views()
    end

    test "where a reagent's functions could not be read the form says the page cannot check the one typed",
         %{conn: conn, ctx: ctx} do
      publish!(ctx, "listed-target")
      view = opened!(conn)
      refute render(view) =~ "cannot check"

      # A reference no reagent answers to: its functions cannot be read.
      view |> form("#webhook-form", %{"typed_ref" => "r:local.unread-target"}) |> render_change()
      assert has_element?(view, ~s(#webhook-form input[name="function"]))

      assert render(view) =~
               "Its functions could not be read, so this page cannot check the one you type."

      # The function typed is taken: the page refuses nothing of it, and
      # the owner answers for the reagent.
      render_submit(view, "submit", %{
        "name" => "unread-#{System.unique_integer([:positive])}",
        "typed_ref" => "r:local.unread-target",
        "function" => "api#anything",
        "accept_replays" => "on",
        "args_template" => "{}"
      })

      refute has_element?(view, "#webhook-function-refusal")
      assert has_element?(view, ~s(#webhook-typed-refusal[role="alert"]), "unread-target")
    end

    test "with no reagent to list, a target the owner refuses is refused under the field it was typed in",
         %{conn: conn, ctx: ctx} do
      view = opened!(conn)
      refute has_element?(view, ~s(#webhook-form input[name="typed_ref"]))
      name = "typed-here-#{System.unique_integer([:positive])}"

      fields = %{
        "name" => name,
        "target_ref" => "r:local.not-installed",
        "function" => "api#run",
        "accept_replays" => "on",
        "args_template" => "{}"
      }

      render_submit(view, "submit", fields)

      assert has_element?(view, ~s(#webhook-target-refusal[role="alert"]), "not-installed")
      refute has_element?(view, "#webhook-form-error")
      assert {:error, :not_found} = Sanctum.Webhook.get(ctx, name)

      render_change(view, "form_changed", Map.put(fields, "target_ref", "r:local.other"))
      refute has_element?(view, "#webhook-target-refusal")
    end

    test "with no reagent to list, what it runs and its function are typed", %{conn: conn} do
      view = opened!(conn)
      assert has_element?(view, ~s(#webhook-form input[name="target_ref"][required]))
      assert has_element?(view, ~s(#webhook-form input[name="function"][required]))
      refute has_element?(view, "#webhook-form select")
      assert render(view) =~ "No reagent could be listed."
    end

    test "the choices for a delivery sent twice stand one under the other, each sending what " <>
           "it sent before, and the rest is folded under Advanced",
         %{conn: conn, ctx: ctx} do
      publish!(ctx, "replay-target")
      view = opened!(conn)

      # The three stand in one group, in the order a person reads them, and
      # none is warned about before a press.
      group = view |> element(~s(#webhook-form [data-test="webhook-replays"])) |> render()

      assert [_, _, _] =
               Regex.run(
                 ~r/Timestamp header.*Idempotency key header.*Accept replayed deliveries/s,
                 group
               ) && [1, 2, 3]

      refute has_element?(view, "#webhook-form-error")
      refute has_element?(view, "#webhook-form fieldset .text-status-warning")

      for field <- ~w(signature_header rate_limit description args_template) do
        assert has_element?(view, ~s(#webhook-form details#webhook-advanced [name="#{field}"])),
               field
      end

      for field <-
            ~w(name target_ref function timestamp_header idempotency_key_header accept_replays) do
        refute has_element?(view, ~s(#webhook-form details [name="#{field}"])), field
      end

      ref = "r:local.replay-target:0.1.0"
      base = %{"target_ref" => ref, "function" => "api#run"}

      dated =
        made!(
          view,
          ctx,
          Map.merge(base, %{
            "name" => "dated-#{System.unique_integer([:positive])}",
            "timestamp_header" => "x-sent-at"
          })
        )

      assert %{timestamp_header: "x-sent-at"} = dated
      assert dated[:idempotency_key_header] in [nil, ""]

      render_click(view, "toggle_create")

      numbered =
        made!(
          view,
          ctx,
          Map.merge(base, %{
            "name" => "numbered-#{System.unique_integer([:positive])}",
            "idempotency_key_header" => "x-delivery"
          })
        )

      assert %{idempotency_key_header: "x-delivery"} = numbered
      assert numbered[:timestamp_header] in [nil, ""]
      Cyfr.Test.Sandbox.end_views()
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

    test "a row's address has a Copy that carries it, its headers are folded, and its acts " <>
           "are Edit, Replace secret and Revoke",
         %{view: view, name: name, ctx: ctx} do
      {:ok, %{url: url}} = Sanctum.Webhook.get(ctx, name)
      copy = element(view, ~s(button[data-copy][data-copy-address="#{name}"]))
      [press] = copy |> render() |> LazyHTML.from_fragment() |> LazyHTML.attribute("phx-click")
      assert [["dispatch", %{"detail" => %{"text" => ^url}}]] = Jason.decode!(press)

      assert has_element?(
               view,
               ~s(button[data-copy-address="#{name}"][aria-label="Copy the address"])
             )

      assert has_element?(view, ~s(details [data-test="webhook-headers"]))

      acts =
        view
        |> element(~s([data-test="webhook-actions"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("button")
        |> Enum.map(&String.trim(LazyHTML.text(&1)))

      assert acts == ["Edit", "Replace secret", "Revoke"]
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

      assert ask_card(view) == %{
               title: "Revoke the webhook #{name}?",
               sentence: "Its address stops working, for good.",
               label: "Revoke"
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

      refute render(view) =~ "No webhooks yet"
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

      # N19: a saved Edit says so: the changed webhook is marked where it
      # stands, with no notice.
      assert has_element?(view, ~s([data-test="webhook-name"].made), name)
      refute render(view) =~ "Webhook updated."
      refute has_element?(view, "#flash-info")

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

    test "an open form has one Cancel, beside its solid button, and the header then shows no button",
         %{view: view, name: name} do
      toggles = fn ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#webhooks-page button[phx-click="toggle_create"]))
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      end

      assert toggles.() == ["Create webhook"]
      render_click(view, "toggle_create")
      assert toggles.() == ["Cancel"]
      assert has_element?(view, ~s(#webhook-form button[phx-click="toggle_create"]), "Cancel")

      view |> element(~s(#webhook-form button[phx-click="toggle_create"])) |> render_click()
      refute has_element?(view, "#webhook-form")

      # An Edit's form too.
      render_click(view, "edit", %{"id" => name})
      assert toggles.() == ["Cancel"]
    end

    test "a row names what it runs by the reagent's name and version, the reference under Details",
         %{view: view, name: name} do
      runs = view |> element(~s([data-test="webhook-runs"])) |> render()
      # Its name, and its version where the webhook names one.
      assert runs =~ ~r/>\s*edited-target( \d+\.\d+\.\d+)?\s*</
      refute runs =~ "r:local."

      assert has_element?(
               view,
               ~s(#webhook-details-#{name} [data-test="webhook-reference"]),
               "r:local."
             )
    end

    test "a target that cannot run says why at Save changes, as it does at Create webhook",
         %{view: view, name: name} do
      for target <- ["r:local.not-installed", "no-reference"] do
        render_click(view, "edit", %{"id" => name})

        # The picker offers installed reagents alone, so such a target comes
        # only from a typed field (where nothing could be listed) or the wire.
        render_submit(view, "submit", %{
          "target_ref" => target,
          "function" => "api#run",
          "args_template" => "{}"
        })

        # It is said under the field that names what it runs, not under
        # the form.
        said = view |> element(~s(#webhook-target-refusal[role="alert"])) |> render()
        assert said =~ target
        refute said =~ "Failed to update"
        refute has_element?(view, "#webhook-form-error")
      end
    end

    test "Edit shows the stored reagent where the list could not be read, and a save keeps it",
         %{view: view, name: name, ctx: ctx} do
      # The reagents' list fails while the webhooks' own list is read.
      Arca.Repo.query!("ALTER TABLE entries RENAME TO entries_unavailable")

      try do
        ExUnit.CaptureLog.capture_log(fn ->
          send(view.pid, :load_data)
          render(view)
          render_click(view, "edit", %{"id" => name})
        end)

        # What it runs holds the stored reference, said in words under it;
        # nothing is folded away with the field reading empty.
        refute has_element?(view, "#webhook-form select[name=\"target_ref\"]")

        assert has_element?(
                 view,
                 ~s(#webhook-form input[name="target_ref"][value="r:local.edited-target"])
               )

        assert render(view) =~ "Now edited-target. No reagent could be listed"
        refute has_element?(view, ~s(#webhook-form input[name="typed_ref"]))
      after
        Arca.Repo.query!("ALTER TABLE entries_unavailable RENAME TO entries")
      end

      # Saved as it stands, with another field changed: the stored reagent
      # and function are kept.
      ExUnit.CaptureLog.capture_log(fn ->
        view
        |> form("#webhook-form", %{"description" => "after"})
        |> render_submit()
      end)

      wait_until(
        fn -> match?({:ok, %{description: "after"}}, Sanctum.Webhook.get(ctx, name)) end,
        2_000,
        "the save"
      )

      assert {:ok, %{target_ref: "r:local.edited-target", function: "api#run"}} =
               Sanctum.Webhook.get(ctx, name)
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
               "#webhook-replays-refusal",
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

      assert has_element?(view, "#webhook-replays-refusal", "Accept replayed deliveries")
      assert {:ok, %{description: "before"}} = Sanctum.Webhook.get(ctx, name)
    end
  end
end
