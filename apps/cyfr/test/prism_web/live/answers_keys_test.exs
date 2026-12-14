# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AnswersKeysTest do
  @moduledoc """
  The pages that read a completed write of the keys and sign-in tools read
  it by what its entry requires: handed the least answer the declaration
  allows (`Cyfr.Test.LeastAnswers`), each still shows the act done. The
  keys, webhooks and vault pages, the settings page's name, and the system
  layer's pairing.
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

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
      |> LazyHTML.query("button[phx-click*='phx:clipboard']")
      |> LazyHTML.attribute("phx-click")

    [["dispatch", %{"detail" => %{"text" => value}}]] = Jason.decode!(data)
    value
  end

  defp shown_secret(view) do
    [shown] =
      Regex.run(~r/text-green-400 font-mono break-all">\s*([^<]*?)\s*<\/code>/, render(view),
        capture: :all_but_first
      )

    shown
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
          "replay_protection" => "none",
          "args_template" => ""
        })
      end)

      assert %{name: ^name} = assigns(view).new_secret
      assert has_element?(view, "code.text-blue-300", least("webhook", "create", "created").url)
      assert shown_secret(view) == secret
    end

    test "a secret rotated, answered its least answer, shows the secret and its address",
         %{view: view} do
      %{secret: secret, url: url} = least("webhook", "rotate", "rotated")
      serve(fn -> render_click(view, "rotate", %{"id" => "least"}) end)
      assert shown_secret(view) == secret

      assert has_element?(view, ~s([data-test="old-secret"]))
      assert clipboard(view) == secret

      assert [^url] =
               Regex.run(
                 ~r/text-blue-300 font-mono break-all">\s*([^<]*?)\s*<\/code>/,
                 render(view),
                 capture: :all_but_first
               )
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
      {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/settings")
      %{name: name} = least("session", "name", "name")
      serve(fn -> render_click(view, "identity_name", %{"name" => "least"}) end)
      assert view |> element(~s([data-test="identity-name"])) |> render() =~ ">@#{name}</p>"
      # A recorded name hides the form its error is shown in, so the error is
      # held where the page keeps it.
      assert assigns(view).name_error == nil
    end
  end

  describe "the system layer's pairing" do
    test "a code resolved, answered its least answer, shows the check to compare",
         %{conn: conn} do
      conn = log_in_user(conn, test_user())
      athanor = seated_athanor()

      {:ok, view, _html} =
        live_isolated(conn, __MODULE__.Host,
          session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
        )

      %{check: check, request: request} = least("pairing", "resolve", "request")

      serve(fn ->
        send(
          view.pid,
          {:prompt, %{id: "pairing-1", kind: :pairing, action: :pairing_revocation, subject: %{}}}
        )

        wait_until(
          fn -> has_element?(view, ~s([data-test="pairing-install"])) end,
          2_000,
          "Devices"
        )

        view
        |> element(~s([data-test="pairing-install"]))
        |> render_submit(%{"prompt" => "pairing-1", "entry" => "not-a-request"})
      end)

      assert view |> element(~s([data-test="pairing-install-check-value"])) |> render() =~ check

      assert has_element?(
               view,
               ~s([data-test="pairing-install-approve"][phx-value-request="#{request}"])
             )
    end
  end
end

defmodule PrismWeb.AnswersKeysTest.Host do
  @moduledoc false
  # A page mounted through the context guard, holding the system layer as
  # the shell does, and showing the prompts it is sent.
  use Phoenix.LiveView

  on_mount {CyfrWeb.ContextGuard, :protected}

  @impl true
  def mount(_params, session, socket), do: {:ok, assign(socket, test: session["test"])}

  @impl true
  def handle_info({:prompt, prompt}, socket) do
    PrismWeb.SystemLayer.show("system-layer", prompt)
    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component module={PrismWeb.SystemLayer} id="system-layer" context={@context} listen />
    """
  end
end
