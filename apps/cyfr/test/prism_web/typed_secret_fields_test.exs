# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.TypedSecretFieldsTest do
  @moduledoc """
  Every control of the console that takes a secret is
  `PrismWeb.CoreComponents.secret_field/1`, whose marked name the socket
  takes out of the event (`CyfrWeb.TypedSecrets`); and each page that has
  one says so under it when what was typed did not arrive.

  The walk reads every template for a control that hides what is typed, or
  is named as the redaction vocabulary names a secret
  (`Prima.Sanitizer.sensitive_key?/1`), or has a name the template
  computes. Each such control is the component or stands in `@others` with
  why it takes no secret. A secret asked for in a box named as nothing the
  vocabulary knows is not found by it: the two there are stand under
  `@not_yet`.
  """

  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.AquaPage, only: [tree!: 0]
  import Prima.Test.Wait

  alias CyfrWeb.TypedSecrets
  alias PrismWeb.{SetUpComponent, SystemLayer}

  # Each control by its file and its name as the template writes it.
  @others %{
    {"live/webhooks_live.ex", "signature_header"} => "the name of a header, never its value",
    {"live/vault_live.ex", "token_url"} => "a provider's address",
    {"live/vault_live.ex", "{name}"} => "a share's caps, which are numbers",
    {"live/programs_live.ex", "{field}"} => "a browser's definition, sent back as it was drawn",
    {"live/settings_live/platform_live.ex", ~S|{"value[#{@setting.key}]"}|} =>
      "a setting whose value the page shows as it stands",
    {"live/settings_live/canvases_component.ex", "key"} => "the name of a thread",
    {"live/components/report_component.ex", ~S|{"acknowledgements[#{key}]"}|} =>
      "a tick beside a finding",
    {"live/aqua_live/agents_component.ex", "{@name}"} =>
      "an option its program declares, one of a list, a number or plain text",
    {"live/aqua_live/agents_component.ex", ~S|{"options[" <> option["name"] <> "]"}|} =>
      "the same option, passed to the control that draws it",
    {"controllers/device_unlock_controller.ex", "_csrf_token"} =>
      "a request's own form, posted to a controller and no page's event",
    {"controllers/device_unlock_controller.ex", "ticket"} =>
      "a request's own form, posted to a controller and no page's event"
  }

  # Boxes a secret can be typed into as plain text, whose page still keeps
  # what is typed as it is typed. Each also takes a `vault:` reference.
  @not_yet %{
    {"live/mcp_servers_live.ex", "headers"} => "a connection's headers",
    {"live/programs_live.ex", "env"} => "a program's environment"
  }

  @prism Path.expand("../../lib/prism_web", __DIR__)

  defp templates do
    for path <- Prima.Test.SourceTree.files!(Path.join(@prism, "**/*.{ex,heex}")),
        template <- sigils(path, File.read!(path)),
        do: {Path.relative_to(path, @prism), template}
  end

  defp sigils(path, source) do
    if Path.extname(path) == ".heex",
      do: [source],
      else:
        Regex.scan(~r/~H"""\n(.*?)\n\s*"""|~H"([^"\n]*)"|<!doctype html>.*?"""/s, source)
        |> Enum.map(&List.last/1)
  end

  # The controls of a template, each with its name and type as written. An
  # opening tag ends at the first `>` outside a quoted or braced value.
  defp controls(template) do
    ~r/<(input|textarea|select|\.[a-z_]*(?:input|textarea|select|field)[a-z_]*)(?=[\s>\/])/
    |> Regex.scan(template, return: :index)
    |> Enum.map(fn [{start, length} | _] ->
      tag = binary_part(template, start, length) |> String.trim_leading("<")
      attributes = template |> from(start + length) |> opening("", 0, false)
      {tag, written(attributes, "name"), written(attributes, "type")}
    end)
  end

  defp from(text, at), do: binary_part(text, at, byte_size(text) - at)

  defp opening("", read, _depth, _quoted), do: read
  defp opening(">" <> _rest, read, 0, false), do: read

  defp opening("\"" <> rest, read, depth, quoted),
    do: opening(rest, read <> "\"", depth, not quoted)

  defp opening("{" <> rest, read, depth, false), do: opening(rest, read <> "{", depth + 1, false)
  defp opening("}" <> rest, read, depth, false), do: opening(rest, read <> "}", depth - 1, false)

  defp opening(<<char::utf8, rest::binary>>, read, depth, quoted),
    do: opening(rest, <<read::binary, char::utf8>>, depth, quoted)

  defp written(attributes, name) do
    case Regex.run(~r/(?:^|\s)#{name}=(?:"([^"]*)"|(\{(?:[^{}]|\{[^{}]*\})*\}))/, attributes) do
      nil -> nil
      found -> List.last(found)
    end
  end

  # The controls that may take a secret without the component.
  defp unmarked(templates) do
    for {file, template} <- templates,
        {tag, name, type} <- controls(template),
        tag != ".secret_field",
        type == "password" or suspect?(name),
        uniq: true,
        do: {file, name}
  end

  defp suspect?(nil), do: false
  defp suspect?("{" <> _computed), do: true
  defp suspect?(name), do: Prima.Sanitizer.sensitive_key?(name) or TypedSecrets.marked?(name)

  defp named(templates) do
    for {file, template} <- templates,
        {_tag, name, _} <- controls(template),
        name,
        do: {file, name}
  end

  describe "the walk" do
    test "finds a control that hides its value, is named as a secret or has a computed name" do
      for template <- [
            ~s(<input type="password" name="plain" />),
            ~s(<.input id="a" name="word"\n  class={if @a > 1, do: "x"} type="password" />),
            ~s(<textarea name="client_secret"></textarea>),
            ~s(<.textarea name="fields" />),
            ~s(<input name={@name} />),
            ~s(<input name="typed_secret[value]" />)
          ] do
        assert [_found] = unmarked([{"a.ex", template}]), template
      end

      for template <- [
            ~s(<.secret_field id="a" field="value" />),
            ~s(<input name="name" /><p class="secret">password</p>),
            ~s(<.form_field label="Key" for="a"><input name="name" /></.form_field>)
          ] do
        assert unmarked([{"a.ex", template}]) == [], template
      end
    end

    test "reads every template" do
      source =
        for path <- Prima.Test.SourceTree.files!(Path.join(@prism, "**/*.{ex,heex}")),
            into: "",
            do: File.read!(path)

      # The controls of the source whole, its one component's own among them.
      whole =
        Regex.scan(~r/<(?:input|textarea|select|\.input|\.textarea|\.secret_field)[\s>]/, source)

      read = Enum.flat_map(templates(), fn {_file, template} -> controls(template) end)
      assert length(read) >= length(whole)
      assert length(whole) > 200
    end

    test "every control that may take a secret is the component, or is listed with why not" do
      # The component names its own control, from its field.
      component = {"components/core_components.ex", "{@name}"}
      found = unmarked(templates()) |> Enum.uniq() |> List.delete(component)
      listed = Map.keys(@others)

      assert found -- listed == [],
             "draw each of these with <.secret_field>, or list it in @others with why it takes " <>
               "no secret: " <> inspect(found -- listed)

      assert listed -- found == [],
             "no such control stands any more, so drop it from @others: " <>
               inspect(listed -- found)

      assert Map.keys(@not_yet) -- named(templates()) == []
    end
  end

  # ————— what did not arrive —————

  @said "What you typed did not arrive. Send it again."

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: seated_athanor().id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    %{conn: conn, ctx: ctx}
  end

  # The parameters of a submit whose value is not held: a token of no one's.
  defp lost(field), do: %{"typed_secret" => %{field => "never-held"}}

  defp under(view, id), do: view |> element("#" <> id) |> render() |> then(&(&1 =~ @said))

  defp open_asks(ctx) do
    {:ok, open} = Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)
    open
  end

  # The record the last submit asked for, confirmed by the person.
  defp proven!(view, ctx, form) do
    assert [%{ref: ref}] = open_asks(ctx)
    Sanctum.TestContext.prove!(ctx, ref)
    assert_push_event(view, "system_layer:resubmit", %{form: ^form}, 2_000)
    ref
  end

  defp state(ctx, ref) do
    {:ok, row} = Arca.PendingConfirmations.get(Sanctum.Context.actor(ctx), ref)
    row.state
  end

  defp page_state(view),
    do: inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)

  defp entry!(ctx, fields) do
    {:ok, %{id: id}} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "held-#{System.unique_integer([:positive])}",
        kind: if(map_size(fields) == 1, do: "api_key", else: "bundle"),
        fields: fields,
        destination: %{"hosts" => ["api.example.com"], "scheme" => "https"},
        disclose: false
      })

    id
  end

  describe "a secret that did not arrive is said under its field, its confirmation let go:" do
    for {field, typed} <- [{"value", "sk-new"}, {"fields", "KEY=sk-new"}] do
      test "a new key's #{field}", %{conn: conn, ctx: ctx} do
        {view, _html} = mount_athanor(conn, "/vault")
        render_click(view, "show_add", %{"mode" => "fields"})

        beside = %{
          "kind" => "api_key",
          "name" => "lost",
          "destination_hosts" => "api.example.com"
        }

        view
        |> typed_form("#vault-create-form", Map.put(beside, unquote(field), unquote(typed)))
        |> render_submit()

        ref = proven!(view, ctx, "vault-create-form")

        view
        |> form("#vault-create-form", Map.merge(beside, lost(unquote(field))))
        |> render_submit()

        assert under(view, "vault-create-#{unquote(field)}-refusal")
        assert state(ctx, ref) == "cancelled"
        refute page_state(view) =~ "cnf_"
        assert {:ok, []} = Sanctum.Vault.list(ctx)

        # The refusal goes as the field changes, which names it as marked.
        render_change(view, "edited", %{
          "form" => "create",
          "_target" => ["typed_secret", unquote(field)]
        })

        refute has_element?(view, "#vault-create-#{unquote(field)}-refusal")
      end
    end

    for {field, held, typed} <- [
          {"value", %{"KEY" => "old"}, "sk-new"},
          {"fields", %{"ONE" => "1", "TWO" => "2"}, "ONE=1\nTWO=sk-new"}
        ] do
      test "a key's new #{field}", %{conn: conn, ctx: ctx} do
        id = entry!(ctx, unquote(Macro.escape(held)))
        {view, _html} = mount_athanor(conn, "/vault")
        render_click(view, "manage", %{"id" => id})
        render_click(view, "show_rotate", %{"id" => id})
        rotate = "vault-rotate-form-" <> id

        view
        |> typed_form("#" <> rotate, %{unquote(field) => unquote(typed)})
        |> render_submit()

        ref = proven!(view, ctx, rotate)
        view |> form("#" <> rotate, lost(unquote(field))) |> render_submit()

        assert under(view, "#{rotate}-#{unquote(field)}-refusal")
        assert state(ctx, ref) == "cancelled"
        refute page_state(view) =~ "cnf_"
      end
    end

    test "a sign-in app's secret", %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/vault")
      render_click(view, "show_add", %{"mode" => "client"})
      beside = %{"provider" => "google", "client_id" => "an-id"}

      view
      |> typed_form("#vault-client-form", Map.put(beside, "client_secret", "sk-app"))
      |> render_submit()

      ref = proven!(view, ctx, "vault-client-form")

      view
      |> form("#vault-client-form", Map.merge(beside, lost("client_secret")))
      |> render_submit()

      assert under(view, "vault-client-secret-refusal")
      assert state(ctx, ref) == "cancelled"
      refute page_state(view) =~ "cnf_"
    end

    test "a credential an app asks for, which the person then enters", %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/vault")
      name = "asked-#{System.unique_integer([:positive])}"

      Phoenix.LiveView.send_update(view.pid, SystemLayer,
        id: SystemLayer.layer_id(),
        prompt: %{
          id: "c1",
          kind: :credential_entry,
          action: :credential_entry,
          subject: %{name: name}
        }
      )

      render(view)
      form = "system-layer-credential"
      beside = %{"destination_hosts" => "api.example.com"}

      submit =
        &(view |> typed_form("#" <> form, Map.put(beside, "secret", &1)) |> render_submit())

      submit.("sk-asked")
      ref = proven!(view, ctx, form)
      view |> form("#" <> form, Map.merge(beside, lost("secret"))) |> render_submit()

      assert under(view, "system-layer-secret-refusal")
      assert state(ctx, ref) == "cancelled"
      refute page_state(view) =~ "cnf_"

      # The card stays, and what is typed next is asked for afresh.
      submit.("sk-asked")
      refute has_element?(view, "#system-layer-secret-refusal")
      assert proven!(view, ctx, form) != ref
      submit.("sk-asked")
      {:ok, entries} = Sanctum.Vault.list(ctx)
      assert Enum.any?(entries, &(&1.name == name))
    end

    test "a key pasted on Aqua's page", %{conn: conn, ctx: ctx} do
      tree!()
      Cyfr.Test.SeedBundle.lay!(["openai"])
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      opener = ~s(#aqua-key-openai [data-test="paste-key"])
      wait_until(fn -> has_element?(view, opener) end, 5_000, "the key's row")
      view |> element(opener) |> render_click()
      form = "aqua-key-form-openai"

      view |> typed_form("#" <> form, %{"key" => "sk-pasted"}) |> render_submit()
      ref = proven!(view, ctx, form)
      view |> form("#" <> form, lost("key")) |> render_submit()

      assert under(view, "aqua-key-input-openai-refusal")
      assert state(ctx, ref) == "cancelled"
      refute page_state(view) =~ "cnf_"
      Cyfr.Test.Sandbox.end_views()
    end

    test "the words after a program's command", %{conn: conn, ctx: ctx} do
      program!(ctx, "claude", "terminal")
      {view, _html} = mount_athanor(conn, "/programs")
      view |> element(~s(tr[data-name="claude"] [data-test="settings"])) |> render_click()
      render_async(view, 5_000)

      view |> form("form#open-claude", lost("terminal_args")) |> render_submit()
      render_async(view, 5_000)

      assert under(view, "terminal-args-claude-refusal")
      # Said there alone, and gone with the next press.
      assert view |> render() |> String.split(@said) |> length() == 2
      view |> form("form#open-claude", %{}) |> render_submit()
      refute has_element?(view, "#terminal-args-claude-refusal")
      render_async(view, 5_000)
    end

    test "words after a command that do not parse are refused in the program's row, and not " <>
           "said to have been lost",
         %{conn: conn, ctx: ctx} do
      program!(ctx, "claude", "terminal")
      {view, _html} = mount_athanor(conn, "/programs")
      view |> element(~s(tr[data-name="claude"] [data-test="settings"])) |> render_click()
      render_async(view, 5_000)

      unclosed = %{"terminal_args" => ~s(login --note "unclosed)}
      view |> typed_form("form#open-claude", unclosed) |> render_submit()
      html = render_async(view, 5_000)

      assert html =~ "The words after the command do not read."
      refute html =~ "unclosed"
      refute html =~ @said
    end

    test "a sign-in's code, whose page stays to take it again", %{conn: conn, ctx: ctx} do
      program!(ctx, "claude-code", "brain")
      {view, _html} = mount_athanor(conn, "/programs")
      render_click(view, "set_up", %{"program" => "claude-code"})
      page = %{way: "link_code", link: "https://example.com/a", host: "example.com", code: nil}

      Phoenix.LiveView.send_update(view.pid, SetUpComponent,
        id: "set-up",
        install: {:done, "1.0.0"},
        sign_in: {:waiting, page}
      )

      view |> form("#set-up-code", lost("code")) |> render_submit()

      wait_until(
        fn -> has_element?(view, "#set-up-code-field-refusal", @said) end,
        5_000,
        "the refusal under the code"
      )

      assert has_element?(view, ~s|#set-up-code [data-test="set-up-finish"]:not([disabled])|)

      # Nothing pasted sends nothing.
      view |> form("#set-up-code", %{}) |> render_submit()
      assert has_element?(view, "#set-up-code-field-refusal", @said)
    end
  end

  defp program!(ctx, name, talk) do
    brain = talk == "brain" && Opus.Programs.Definition.brain(name)

    {:ok, _row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        talk: talk,
        home: "kept",
        command: if(brain, do: brain.command, else: "npx -y @example/#{name}"),
        env: %{}
      })
  end
end
