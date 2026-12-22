# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayerDocumentTest do
  @moduledoc """
  Two layers in one document: the desktop's (`listen: :own`) beside the
  page's, which draws the person's confirmations. The desktop's layer opens
  no prompt for a record its own changes did not ask for. A record the
  desktop's own change waits on, which both draw, is
  `PrismWeb.ShellPromptsTest`'s.
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  alias PrismWeb.SystemLayer
  alias Sanctum.Context

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()

    ctx =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: athanor.id,
        permissions: Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, conn: conn, ctx: ctx}
  end

  # Another session of the person asks for a change that waits on a fresh
  # confirmation; it alone holds the secret.
  defp asked_elsewhere!(ctx) do
    {:ok, session} = Sanctum.TestContext.create_session(%{ctx | provider: "github"})

    {:ok, other} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: ctx.athanor_id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    assert {:error, {:confirmation_required, %{id: id}}} =
             PrismWeb.Ops.call_tool(other, "vault.create", %{
               "name" => "asked-elsewhere-#{System.unique_integer([:positive])}",
               "kind" => "api_key",
               "fields" => %{"KEY" => "sk-elsewhere"},
               "destination" => %{"hosts" => ["api.example.com"]}
             })

    Prima.Confirmation.ref(id)
  end

  defp open_prompt(view, layer) do
    case Regex.run(~r/data-prompt-id="([^"]+)"/, view |> element("#" <> layer) |> render()) do
      [_, id] -> id
      nil -> nil
    end
  end

  defp prompt_text(view, layer),
    do: view |> element("#" <> layer) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

  # The Vault drop: an entry asked for on Vault, the page left, the
  # request confirmed from the desktop page. The secret and the value
  # went with Vault's page, so nothing can be saved: the desktop page says
  # so, naming the change, and the record is cancelled, never left
  # confirmed for nobody.
  test "a Vault entry confirmed after its page was left says nothing was changed, naming it",
       %{conn: conn, ctx: ctx} do
    {vault, _html} = mount_athanor(conn, "/vault")
    render_click(vault, "show_add", %{"mode" => "fields"})

    vault
    |> typed_form("#vault-create-form", %{
      "name" => "left-behind",
      "kind" => "api_key",
      "fields" => "KEY=sk-left-behind",
      "destination_hosts" => "api.example.com"
    })
    |> render_submit()

    assert {:ok, [%{ref: ref, operation: "vault.create"}]} =
             Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)

    {:ok, page, _html} = live(conn, "/")
    prompt_id = SystemLayer.Prompt.confirmation_id(ref)

    wait_until(
      fn -> open_prompt(page, SystemLayer.layer_id()) == prompt_id end,
      2_000,
      "the desktop page's layer drawing Vault's request"
    )

    # Vault is left before the proof: its view ends as a move away ends it.
    Process.flag(:trap_exit, true)
    watched = Process.monitor(vault.pid)
    GenServer.stop(vault.pid, {:shutdown, :left})
    assert_receive {:DOWN, ^watched, :process, _, _}, 2_000

    Sanctum.TestContext.prove!(ctx, ref)

    wait_until(
      fn ->
        prompt_text(page, SystemLayer.layer_id()) =~
          "Nothing was changed: the page that asked to add the credential left-behind was " <>
            "closed or lost its connection. Ask for it again."
      end,
      2_000,
      "the desktop page saying nothing was saved"
    )

    wait_until(
      fn ->
        {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)
        row.state == "cancelled"
      end,
      2_000,
      "the record cancelled"
    )

    {:ok, entries} = Sanctum.Vault.list(ctx)
    refute Enum.any?(entries, &(&1.name == "left-behind"))
    Cyfr.Test.Sandbox.end_views()
  end

  test "the desktop page's layer draws another client's request, and the desktop's own layer does not",
       %{conn: conn, ctx: ctx} do
    {desktop, _html} = mount_desktop(conn)
    {:ok, page, _html} = live(conn, "/")
    ref = asked_elsewhere!(ctx)
    prompt_id = SystemLayer.Prompt.confirmation_id(ref)

    wait_until(
      fn -> open_prompt(page, SystemLayer.layer_id()) == prompt_id end,
      2_000,
      "the page's layer drawing the record"
    )

    refute open_prompt(desktop, SystemLayer.desktop_layer_id())
    assert render(desktop) =~ ~s(id="#{SystemLayer.desktop_layer_id()}")
    Cyfr.Test.Sandbox.end_views()
  end
end
