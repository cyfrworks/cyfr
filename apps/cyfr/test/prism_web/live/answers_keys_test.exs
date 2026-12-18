# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AnswersKeysTest do
  @moduledoc """
  The pages that read a completed write of the keys and sign-in tools read
  it by what its entry requires: handed the least answer the declaration
  allows (`Cyfr.Test.LeastAnswers`), each still shows the act done. The
  keys, webhooks and vault pages, Settings' name and Devices.
  """

  use PrismWeb.ConnCase, async: false

  # The least answer `tool.action` declares for its entry `entry`.
  defp least(tool, action, entry) do
    [declared] = Enum.filter(Sanctum.Provider.tools(), &(&1.name == tool))
    op = Enum.find(declared.operations, &(&1.action == action))
    Prima.Operation.example_answer(op, entry, :least)
  end

  defp serve(fun), do: Cyfr.Test.LeastAnswers.serve(Sanctum.Provider, fun)

  defp assigns(%Phoenix.LiveViewTest.View{pid: pid}), do: :sys.get_state(pid).socket.assigns

  # The secret the page's card shows to copy, as the code block holds it.
  defp clipboard(view) do
    [data] =
      render(view)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("button[phx-click*='phx:clipboard']:not([aria-label='Copy the address'])")
      |> LazyHTML.attribute("phx-click")

    [["dispatch", %{"detail" => %{"text" => value}}]] = Jason.decode!(data)
    value
  end

  defp shown_secret(view) do
    render(view)
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(code[data-test="shown-secret"]))
    |> LazyHTML.text()
    |> String.trim()
  end

  describe "the API keys page" do
    setup %{conn: conn} do
      {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/api-keys")
      {:ok, view: view}
    end

    test "a key made, answered its least answer, shows the secret it answered",
         %{view: view} do
      %{api_key: made} = least("key", "create", "created")
      serve(fn -> render_click(view, "create", %{"name" => "least", "tools" => ""}) end)
      assert shown_secret(view) == made
      assert clipboard(view) == made
    end

    # On a page that made no key, so only the rotation can show a secret.
    test "a key rotated, answered its least answer, shows the secret it answered",
         %{view: view} do
      refute render(view) =~ "text-green-400 font-mono break-all"
      %{api_key: rotated} = least("key", "rotate", "rotated")
      serve(fn -> render_click(view, "rotate", %{"id" => "least"}) end)
      assert shown_secret(view) == rotated
      assert clipboard(view) == rotated
    end

    test "a key revoked, answered its least receipt, says what went", %{view: view} do
      %{message: message} = least("key", "revoke", "receipt")
      serve(fn -> render_click(view, "revoke", %{"id" => "least", "key_id" => "key_least"}) end)
      assert has_element?(view, "#flash-info span", message)
    end
  end

  describe "the webhooks page" do
    setup %{conn: conn} do
      {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/webhooks")
      {:ok, view: view}
    end

    test "a webhook made, answered its least answer, shows the secret it answered",
         %{view: view} do
      %{name: name, secret: secret} = least("webhook", "create", "created")

      serve(fn ->
        render_click(view, "submit", %{
          "name" => "least",
          "target_ref" => "r:local.least",
          "function" => "api#on-push",
          "accept_replays" => "on",
          "args_template" => ""
        })
      end)

      assert %{name: ^name} = assigns(view).new_secret

      assert has_element?(
               view,
               ~s(code[data-test="shown-address"]),
               least("webhook", "create", "created").url
             )

      assert shown_secret(view) == secret
    end

    test "a secret rotated, answered its least answer, shows the secret and its address",
         %{view: view} do
      %{secret: secret, url: url} = least("webhook", "rotate", "rotated")
      serve(fn -> render_click(view, "rotate", %{"id" => "least"}) end)
      assert shown_secret(view) == secret

      assert has_element?(view, ~s([data-test="old-secret"]))
      assert clipboard(view) == secret

      assert view
             |> element(~s(code[data-test="shown-address"]))
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.text()
             |> String.trim() == url
    end

    test "a webhook revoked, answered its least receipt, says what went", %{view: view} do
      %{message: message} = least("webhook", "revoke", "receipt")
      serve(fn -> render_click(view, "revoke", %{"id" => "least"}) end)
      assert has_element?(view, "#flash-info span", message)
    end
  end

  describe "the vault page" do
    test "a grant begun, answered its least answer, sends the person to the address it answered",
         %{conn: conn} do
      {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/vault")
      %{url: url} = least("vault", "authorize", "grant")

      serve(fn ->
        render_click(view, "authorize_new", %{
          "name" => "least",
          "provider" => "google",
          "scopes" => "gmail.readonly",
          "destination_hosts" => "gmail.googleapis.com"
        })
      end)

      assert view |> element(~s(a[target="_blank"][href="#{url}"])) |> has_element?()
    end
  end

  describe "the settings page" do
    test "a name recorded, answered its least answer, shows the name it answered",
         %{conn: conn} do
      {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/settings/account")
      %{name: name} = least("session", "name", "name")
      serve(fn -> render_click(view, "identity_name", %{"name" => "least"}) end)
      assert view |> element(~s([data-test="identity-name"])) |> render() =~ ">@#{name}</p>"
      # A recorded name hides the form its error is shown in, so the error is
      # held where the page keeps it.
      assert assigns(view).name_error == nil
    end
  end

  describe "the Devices page" do
    test "a code resolved, answered its least answer, shows the check to compare",
         %{conn: conn} do
      {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/settings/devices")
      %{check: check, request: request} = least("pairing", "resolve", "request")

      serve(fn ->
        view
        |> element(~s([data-test="pairing-install"]))
        |> render_submit(%{"entry" => "not-a-request"})
      end)

      assert view |> element(~s([data-test="pairing-install-check-value"])) |> render() =~ check

      assert has_element?(
               view,
               ~s([data-test="pairing-install-approve"][phx-value-request="#{request}"])
             )
    end
  end
end
