# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayerTest.Relay do
  @moduledoc false
  # The layer as the shell mounts it, and a host that forwards what the
  # layer tells its parent to the test process.
  use Phoenix.Component

  def layer(assigns) do
    ~H"""
    <.live_component module={PrismWeb.SystemLayer} id="system-layer" context={@context} />
    """
  end

  def forward({:prompt, prompt}, socket) do
    Phoenix.LiveView.send_update(PrismWeb.SystemLayer, id: "system-layer", prompt: prompt)
    {:noreply, socket}
  end

  def forward({:notice, notice}, socket) do
    Phoenix.LiveView.send_update(PrismWeb.SystemLayer, id: "system-layer", notice: notice)
    {:noreply, socket}
  end

  # Something the test runs in the view's own process, as the shell does
  # what it holds there (a frame's request, `Cyfr.Requests.open/3`).
  def forward({:run, fun}, socket) when is_function(fun, 1) do
    fun.(socket)
    {:noreply, socket}
  end

  def forward(message, socket) do
    send(socket.assigns.test, {:host, message})
    {:noreply, socket}
  end
end

defmodule PrismWeb.SystemLayerTest.Host do
  @moduledoc false
  # A page mounted through the context guard, as the shell is.
  use Phoenix.LiveView

  on_mount({CyfrWeb.ContextGuard, :protected})

  @impl true
  def mount(_params, session, socket), do: {:ok, assign(socket, :test, session["test"])}

  @impl true
  def handle_info(message, socket), do: PrismWeb.SystemLayerTest.Relay.forward(message, socket)

  @impl true
  def render(assigns), do: PrismWeb.SystemLayerTest.Relay.layer(assigns)
end

defmodule PrismWeb.SystemLayerTest.Asker do
  @moduledoc false
  # A page asking for a sensitive change through its layer, as a console
  # page does (`PrismWeb.SystemLayer.call/5`): `{:ask, tag, tool, args}`
  # dispatches it, a confirmed report repeats it through `call/5` with the
  # same tag, and each answer goes to the test as `{:asker, tag, answer}`.
  use Phoenix.LiveView

  alias PrismWeb.SystemLayer

  on_mount({CyfrWeb.ContextGuard, :protected})

  @impl true
  def mount(_params, session, socket), do: {:ok, assign(socket, :test, session["test"])}

  @impl true
  def handle_info({:ask, tag, tool, args}, socket),
    do: {:noreply, dispatch(socket, tag, tool, args)}

  # An answer the test dispatched itself under this page's context, as a
  # page that dispatches off its process hands it back (`answer/6`).
  def handle_info({:answer, tag, tool, args, result}, socket) do
    {:asked, socket} = SystemLayer.answer(socket, tag, tool, args, result)
    send(socket.assigns.test, {:asker, tag, :asked})
    {:noreply, socket}
  end

  def handle_info({:system_layer, _id, _outcome} = report, socket) do
    case SystemLayer.reported(socket, report) do
      {:repeat, tag, tool, args, socket} -> {:noreply, dispatch(socket, tag, tool, args)}
      {:ok, socket} -> {:noreply, socket}
    end
  end

  def handle_info(message, socket), do: PrismWeb.SystemLayerTest.Relay.forward(message, socket)

  defp dispatch(socket, tag, tool, args) do
    {answer, socket} =
      case SystemLayer.call(socket, tag, tool, args) do
        {:ok, result, socket} -> {{:ok, result}, socket}
        {:error, reason, socket} -> {{:error, reason}, socket}
        {:asked, socket} -> {:asked, socket}
      end

    send(socket.assigns.test, {:asker, tag, answer})
    socket
  end

  @impl true
  def render(assigns), do: PrismWeb.SystemLayerTest.Relay.layer(assigns)
end

defmodule PrismWeb.SystemLayerTest.BareHost do
  @moduledoc false
  # A page holding a context it was handed: a client no session backs.
  use Phoenix.LiveView

  @impl true
  def mount(_params, session, socket),
    do: {:ok, assign(socket, test: session["test"], context: session["context"])}

  @impl true
  def handle_info(message, socket), do: PrismWeb.SystemLayerTest.Relay.forward(message, socket)

  @impl true
  def render(assigns), do: PrismWeb.SystemLayerTest.Relay.layer(assigns)
end

defmodule PrismWeb.SystemLayerTest.QuietHost do
  @moduledoc false
  # A nested view's own layer beside a page's, as the person's panel
  # mounts it: an id of its own, and no stream.
  use Phoenix.LiveView

  on_mount({CyfrWeb.ContextGuard, :protected})

  @impl true
  def mount(_params, session, socket), do: {:ok, assign(socket, :test, session["test"])}

  @impl true
  def handle_info({:prompt, prompt}, socket) do
    PrismWeb.SystemLayer.show("system-layer-panel", prompt)
    {:noreply, socket}
  end

  def handle_info(message, socket), do: PrismWeb.SystemLayerTest.Relay.forward(message, socket)

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={PrismWeb.SystemLayer}
      id="system-layer-panel"
      context={@context}
      listen={false}
    />
    """
  end
end

defmodule PrismWeb.SystemLayerTest do
  @moduledoc """
  The system layer presents a prompt and never decides it: it shows no
  confirm control to a client with no person behind it, dispatches the
  same operations the vault page dispatches through the gate, so the
  operation decides every confirmation that arrives,
  reports each outcome to its parent, a refusal as its sentence, queues
  a second prompt behind the open one, keeps a typed credential out of
  the page, the socket and the logs, and draws the fallback's one line
  beside the prompts, offering its ways back.

  A change that needs a fresh confirmation waits on its record: the
  asking layer keeps the signal's secret in its process and never
  renders it, shows the home's preview and the client that asked, takes
  a passkey's proof by the record's ref, and repeats the change once the
  record reads confirmed on `prompt.changes`. Another client of the
  person, listening on the same stream, shows the same record before any
  proof and confirms it by its ref.

  Each test mounts the layer the way the shell does, in a small host view
  that forwards what the layer tells its parent to the test.
  """

  use PrismWeb.ConnCase, async: false

  # The test guest's WIT folder, as a publish carries it beside the binary.
  @wit Cyfr.Test.Guests.unit_files(:reagent)

  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Cyfr.Test.ShareFixtures
  alias PrismWeb.SystemLayer.Prompt
  alias PrismWeb.SystemLayerTest.{BareHost, Host, QuietHost}
  alias Sanctum.Context
  alias Sanctum.TestContext.Authenticator

  # The deployment's directory, whose account pages a passkey's proof
  # hops to.
  setup do
    Sanctum.Test.Newcomers.directory!()
    :ok
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp signed_in(%{conn: conn}) do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()

    {:ok, view, _html} =
      live_isolated(conn, Host,
        session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
      )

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

    %{view: view, ctx: ctx, user: user}
  end

  # A tincture's context entered onto the guest plane: a client with no
  # person behind it who can give a proof.
  defp none_client(%{conn: conn}) do
    ctx =
      [
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: [:*],
        scope: :athanor,
        auth_method: :tincture,
        via: :frame,
        authenticated: true
      ]
      |> Context.build()
      |> Context.enter_guest()

    refute Sanctum.Pairing.can_confirm?(ctx)

    {:ok, view, _html} =
      live_isolated(conn, BareHost, session: view_session(%{"context" => ctx, "test" => self()}))

    %{view: view, ctx: ctx}
  end

  # The host answers `{:prompt, _}` with `send_update/3`, which the view
  # takes as a message of its own: the first render is behind the prompt,
  # the second behind the update.
  defp prompt(view, prompt) do
    send(view.pid, {:prompt, prompt})
    render(view)
    render(view)
  end

  defp layer(view), do: with_target(view, "#system-layer")

  # The secret the layer holds for the change it asked for: in its process
  # alone, read here from the view's state.
  defp held_secret(view) do
    state = inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)
    [secret] = Regex.run(~r/cnf_[A-Za-z0-9_-]{43}/, state)
    secret
  end

  # A passkey's proof given from this client: the layer opens the account
  # pages in a new tab with the record's `confirm` request, the person's
  # passkey of their account answers it there, and the answer returns to
  # `/login` in that tab, which takes it under this browser's session.
  defp prove_here!(view, ref, authenticator) do
    view |> element(~s([data-test="confirm-passkey"][phx-value-ref="#{ref}"])) |> render_click()

    # The hop names the layer that asks for it: every hook on a page
    # hears every push.
    assert_push_event(view, "system_layer:hop", %{layer: "system-layer", url: url})

    # The prompt says where its passkey step went.
    assert has_element?(
             view,
             ~s([data-test="confirmation-status"]),
             "its step opened in a new tab"
           )

    [_page, fragment] = String.split(url, "#", parts: 2)
    {:ok, request} = fragment |> Prima.SignIn.parse_fragment() |> elem(1) |> Prima.SignIn.decode()
    ctx = view_context(view)
    account = Sanctum.TestContext.account!(ctx.user_id)
    answer = Authenticator.answer(authenticator, request, account.identifier)

    assert {:ok, %{purpose: :confirm, ref: ^ref}} =
             Sanctum.SignIn.answer(
               Arca.Test.SuiteBoot.instance(),
               answer,
               {:session, ctx.session_token_hash},
               entry: :loopback
             )
  end

  # Another session of the same person, in the same athanor.
  defp other_session!(ctx, provider \\ "github") do
    {:ok, session} = Sanctum.TestContext.create_session(%{ctx | provider: provider})

    {:ok, other} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: ctx.athanor_id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    other
  end

  # What the call log and the decision log hold.
  defp logged do
    inspect(
      {Arca.Repo.all(from(l in Arca.Schemas.CallLog, select: {l.input, l.output, l.error})),
       Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, select: {d.reason, d.tool, d.action}))},
      limit: :infinity,
      printable_limit: :infinity
    )
  end

  defp end_views, do: Cyfr.Test.Sandbox.end_views()

  # A credential another session of the person asks for, which waits for
  # its proof and opens its card here from the stream: its ref.
  defp asked_elsewhere!(view, ctx, name, provider \\ "github") do
    assert {:error, {:confirmation_required, %{id: id}}} =
             PrismWeb.Ops.call_tool(other_session!(ctx, provider), "vault.create", %{
               "name" => "#{name}-#{System.unique_integer([:positive])}",
               "kind" => "api_key",
               "fields" => %{"KEY" => "x"},
               "destination" => %{"hosts" => ["api.example.com"]}
             })

    ref = asking!(id)
    wait_until(fn -> open_prompt(view) == Prompt.confirmation_id(ref) end, 2_000, "opened")
    ref
  end

  # The page of another client of the person, which holds the secret `id`
  # its request was answered, as a page that asked does while it lives
  # (`PrismWeb.SystemLayer`'s askers): the test process stands for it.
  defp asking!(id) do
    ref = Prima.Confirmation.ref(id)
    :ok = PrismWeb.SystemLayer.Askers.hold(ref)
    ref
  end

  defp person_context(user, athanor) do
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
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  defp credential(id, name),
    do: %{id: id, kind: :credential_entry, action: :credential_entry, subject: %{name: name}}

  # A prompt that reads nothing to be drawn: a credential entry.
  defp plain(id), do: credential(id, "entry-#{id}")

  # A credential entry's value submitted with a port the vault refuses: the
  # layer dispatches it, and the operation refuses it before any record.
  defp submit_refused_port!(view) do
    view
    |> typed_form("#system-layer-credential", %{
      "secret" => "sk-refused-port",
      "destination_hosts" => "api.example.com",
      "destination_port" => "eighty"
    })
    |> render_submit()
  end

  # An outcome may be reported in a later message than the event that
  # ends the prompt, so it is waited for.
  defp outcome(id) do
    assert_receive {:host, {:system_layer, ^id, outcome}}, 2_000
    outcome
  end

  defp no_outcome(id), do: refute_received({:host, {:system_layer, ^id, _outcome}})

  defp open_prompt(view) do
    html = render(view)

    case Regex.run(~r/data-prompt-id="([^"]+)"/, html) do
      [_, id] -> id
      nil -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Presentation
  # ---------------------------------------------------------------------------

  describe "presentation" do
    setup :signed_in

    test "a prompt is a labelled, described modal dialog with real buttons", %{view: view} do
      html = prompt(view, credential("p1", "presented-entry"))

      assert html =~ ~s(role="dialog")
      assert html =~ ~s(aria-modal="true")
      assert html =~ ~s(aria-labelledby="system-layer-title")
      assert html =~ ~s(aria-describedby="system-layer-description")
      assert html =~ ~s(id="system-layer-title")
      assert html =~ ~s(id="system-layer-description")
      assert html =~ ~s(data-open="true")

      assert has_element?(
               view,
               ~s(label[for="system-layer-secret"]),
               "API_KEY for presented-entry"
             )

      # A person's session can confirm: it is told nothing about standing,
      # and no client is shown a rank.
      refute html =~ ~s(data-standing="none")
      refute html =~ ~s(data-needs=)

      assert has_element?(
               view,
               ~s(button[type="submit"][form="system-layer-credential"]),
               "Save to vault"
             )

      assert has_element?(view, ~s(button[type="button"][phx-click="dismiss"]), "Cancel")
    end

    test "with no prompt nothing is drawn", %{view: view} do
      html = render(view)
      assert html =~ ~s(data-open="false")
      refute html =~ ~s(id="system-layer-title")
    end
  end

  # ---------------------------------------------------------------------------
  # Standing
  # ---------------------------------------------------------------------------

  describe "a person's session" do
    setup :signed_in

    test "is offered the control for every action of the table; no action names a rank", %{
      view: view
    } do
      for action <- Sanctum.Pairing.actions() do
        id = "act-#{action}"
        html = prompt(view, %{plain(id) | action: action})

        assert has_element?(view, ~s([data-test="credential-submit"]), "Save to vault"),
               inspect(action)

        refute html =~ ~s(data-standing="none")

        view |> element(~s(button[phx-click="dismiss"])) |> render_click()
        assert outcome(id) == :dismissed
      end
    end

    test "a confirmation is decided by the operation it dispatches, not by the layer", %{
      view: view
    } do
      # A sensitive action: the layer dispatches it like any other, and
      # the operation, not the layer, refuses the port it names.
      prompt(view, %{plain("sensitive") | action: :home_transfer})
      submit_refused_port!(view)

      assert {:refused, reason} = outcome("sensitive")
      html = render(view)
      sentence = reason |> PrismWeb.Ops.error_message() |> Phoenix.HTML.html_escape()
      assert html =~ Phoenix.HTML.safe_to_string(sentence)
      assert open_prompt(view) == "sensitive"
    end
  end

  describe "a client with no person behind it" do
    setup :none_client

    test "is shown no confirm control and told where to confirm", %{view: view} do
      html = prompt(view, credential("n1", "none-client-told"))

      refute has_element?(view, ~s([data-test="credential-submit"]), "Save to vault")
      assert html =~ ~s(data-standing="none")
      assert html =~ "Confirm it from a"
      assert html =~ "signed-in browser."
    end

    test "is offered a request for confirmation in place of saving, and the vault refuses it", %{
      view: view,
      ctx: ctx
    } do
      name = "none-client-entry-#{System.unique_integer([:positive])}"
      prompt(view, credential("n3", name))

      assert has_element?(view, ~s([data-test="credential-submit"]), "Request confirmation")
      refute has_element?(view, ~s([data-test="credential-submit"]), "Save to vault")

      view
      |> layer()
      |> render_submit(
        "enter_credential",
        Map.merge(
          %{"prompt_id" => "n3", "destination_hosts" => "api.example.com"},
          sent_secrets(view, %{"secret" => "sk-none"})
        )
      )

      assert {:refused, _reason} = outcome("n3")
      refute render(view) =~ "sk-none"

      # Nothing reached the vault under the person the context names.
      person = %{ctx | plane: :external, auth_method: :session}
      {:ok, entries} = Sanctum.Vault.list(person)
      refute Enum.any?(entries, &(&1.name == name))
    end
  end

  describe "the confirmation signal" do
    test "a confirmation the operation answers with it reads as its sentence, never naming its secret" do
      # What a refused dispatch shows (`PrismWeb.Ops.error_message/1`): the
      # signal is neither a denial nor an unknown term, and names the
      # change the person confirms in Prism; its id is the asking
      # request's secret, which no page shows.
      signal =
        {:confirmation_required,
         %{
           id: "confirmation-7f3a",
           operation: "vault.create",
           expires_at: ~U[2026-09-30 12:05:00Z]
         }}

      sentence = PrismWeb.Ops.error_message(signal)
      refute sentence =~ "confirmation-7f3a"
      assert sentence =~ "vault.create"
      assert sentence == Prima.ConsentSignal.message(signal)
    end
  end

  # ---------------------------------------------------------------------------
  # Confirmations
  # ---------------------------------------------------------------------------

  # A waiting confirmation names its operation by the one name
  # (`Prima.OperationName`): a record whose operation has a hyphen, a
  # double underscore or a trailing underscore is not drawn.
  test "a confirmation naming what is not an operation's name is not drawn" do
    ref = Prima.Confirmation.ref("cnf_" <> String.duplicate("a", 43))
    entry = %{ref: ref, operation: "vault.create", expires_at: DateTime.utc_now()}
    assert {:ok, _prompt} = Prompt.confirmation(entry, false)

    for name <- ~w(a-b.c a__b.c a_.c) do
      assert Prompt.confirmation(%{entry | operation: name}, false) == {:error, :invalid_prompt},
             name
    end
  end

  describe "a confirmation the operation refuses" do
    setup :signed_in

    test "shows the refusal's sentence, reports it, and stays dismissable", %{view: view} do
      prompt(view, plain("c-refused"))
      submit_refused_port!(view)

      assert {:refused, reason} = outcome("c-refused")
      html = render(view)
      # The layout holds the connection notice, hidden, as an alert too.
      assert has_element?(view, ~s{[role="alert"]:not([data-test="connection-lost"])})
      sentence = reason |> PrismWeb.Ops.error_message() |> Phoenix.HTML.html_escape()
      assert html =~ Phoenix.HTML.safe_to_string(sentence)
      assert open_prompt(view) == "c-refused"

      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("c-refused") == :dismissed
    end
  end

  defp view_context(view), do: :sys.get_state(view.pid).socket.assigns.context

  # A thread pane in its host, Aqua's panel on the desktop, opened and
  # turned to `thread_id` as an approval's destination turns it: answers
  # the panel and the pane once the pane is on the thread.
  defp panel_pane(conn, thread_id) do
    {desktop, _html} = mount_desktop(conn)
    wait_until(fn -> find_live_child(desktop, "aqua-panel") end, 5_000, "the canvas's panel")
    panel = find_live_child(desktop, "aqua-panel")
    send(panel.pid, {:open, :aqua, thread_id})

    wait_until(
      fn ->
        pane = find_live_child(panel, "aqua-panel-pane")
        pane && match?(%{id: ^thread_id}, :sys.get_state(pane.pid).socket.assigns.thread)
      end,
      5_000,
      "the panel's pane on the thread"
    )

    {panel, find_live_child(panel, "aqua-panel-pane")}
  end

  # The assigns of the layer `id` holds in the view's process.
  defp layer_assigns(view, id \\ "system-layer") do
    {by_cid, _ids, _next} = :sys.get_state(view.pid).components

    Enum.find_value(by_cid, fn {_cid, entry} ->
      if elem(entry, 0) == PrismWeb.SystemLayer and elem(entry, 1) == id, do: elem(entry, 2)
    end)
  end

  describe "a withdrawn prompt" do
    setup [:signed_in]

    test "ends where it waits and reports nothing; the prompts still live keep their order",
         %{view: view} do
      # Each withdraw, then whatever the layer reported for it, is handled
      # before the second render answers.
      withdraw = fn id ->
        Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
          id: "system-layer",
          withdraw: id
        )

        render(view)
        render(view)
      end

      prompt(view, plain("w-open"))
      prompt(view, plain("w-other"))
      prompt(view, plain("w-last"))

      assert %{current: %{id: "w-open"}, queue: [%{id: "w-other"}, %{id: "w-last"}]} =
               layer_assigns(view)

      # Open, it ends; the next live prompt is drawn.
      withdraw.("w-open")
      assert %{current: %{id: "w-other"}, queue: [%{id: "w-last"}]} = layer_assigns(view)
      assert open_prompt(view) == "w-other"

      # Waiting, it leaves the queue, and the open prompt stays.
      prompt(view, plain("w-waiting"))
      assert %{queue: [%{id: "w-last"}, %{id: "w-waiting"}]} = layer_assigns(view)
      withdraw.("w-waiting")
      assert %{current: %{id: "w-other"}, queue: [%{id: "w-last"}]} = layer_assigns(view)

      # An id neither open nor waiting changes nothing.
      withdraw.("w-open")
      assert %{current: %{id: "w-other"}, queue: [%{id: "w-last"}]} = layer_assigns(view)

      no_outcome("w-open")
      no_outcome("w-waiting")

      # A prompt that ends any other way is reported, through the same host.
      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("w-other") == :dismissed
      assert open_prompt(view) == "w-last"
    end
  end

  describe "a nested view's own layer" do
    test "has its own id, opens no stream, and draws what it is shown", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      ctx = person_context(user, athanor)
      other = other_session!(ctx)

      # A record already waiting, and one asked once the layer is up: a
      # listening layer shows both; this one shows neither.
      ask = fn ->
        PrismWeb.Ops.call_tool(other, "vault.create", %{
          "name" => "quiet-#{System.unique_integer([:positive])}",
          "kind" => "api_key",
          "fields" => %{"KEY" => "sk-quiet"},
          "destination" => %{"hosts" => ["api.example.com"]}
        })
      end

      assert {:error, {:confirmation_required, _}} = ask.()

      {:ok, view, html} =
        live_isolated(conn, QuietHost,
          session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
        )

      assert html =~ ~s(id="system-layer-panel")
      assert html =~ ~s(id="system-layer-panel-dialog")
      refute html =~ ~s(id="system-layer")
      assert {:error, {:confirmation_required, _}} = ask.()
      render(view)
      assert open_prompt(view) == nil

      assert %{listen: false, listening: nil} = layer_assigns(view, "system-layer-panel")

      # What it is shown, it draws and reports, under its own id.
      prompt(view, plain("quiet-entry"))
      assert has_element?(view, ~s(#system-layer-panel-dialog [data-kind="credential_entry"]))
      view |> element(~s(#system-layer-panel button[phx-click="dismiss"])) |> render_click()
      assert outcome("quiet-entry") == :dismissed
      end_views()
    end
  end

  describe "a malformed prompt" do
    setup :signed_in

    test "is not drawn and is refused as :invalid_prompt", %{view: view} do
      malformed = [
        {"m2", %{id: "m2", kind: :teleport, action: nil, subject: %{}}},
        {"m3", %{id: "m3", kind: :share, action: :grant, subject: %{}}},
        {"m4", %{plain("m4") | action: :everything}},
        {"m5", %{id: "m5", kind: :credential_entry, action: :credential_entry, subject: %{}}},
        {"m6", %{id: "m6", kind: :safe_mode, action: nil, subject: %{reason: :crashed}}},
        {"m7", Map.put(plain("m7"), :operation, "vault.delete")},
        {nil, %{kind: :share}},
        {nil, "sign in please"}
      ]

      for {id, bad} <- malformed do
        html = prompt(view, bad)
        assert outcome(id) == {:refused, :invalid_prompt}
        assert html =~ ~s(data-open="false")
      end
    end
  end

  describe "a second prompt" do
    setup :signed_in

    test "waits behind the open one in arrival order and never replaces it", %{view: view} do
      prompt(view, plain("first"))
      prompt(view, plain("second"))
      html = prompt(view, credential("third", "queued-entry"))

      assert open_prompt(view) == "first"
      assert html =~ "2 more prompts are waiting."

      # A dismissal meant for a waiting prompt does not act on the open one.
      view |> layer() |> render_click("dismiss", %{"id" => "second"})
      assert open_prompt(view) == "first"
      no_outcome("second")

      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("first") == :dismissed
      assert open_prompt(view) == "second"

      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("second") == :dismissed
      assert open_prompt(view) == "third"
    end

    test "the same prompt sent twice is taken once", %{view: view} do
      prompt(view, plain("once"))
      html = prompt(view, plain("once"))

      refute html =~ "waiting"
      no_outcome("once")
    end
  end

  # ---------------------------------------------------------------------------
  # Credential entry
  # ---------------------------------------------------------------------------

  describe "credential entry" do
    setup :signed_in

    # Entering a credential is a sensitive change: the entry waits on its
    # record, the person proves it with a passkey here, the browser types
    # the value again once the record reads confirmed, and the value goes
    # to the vault and nowhere else.
    test "the value goes to the vault and nowhere else, once its record is confirmed",
         %{view: view, ctx: ctx, user: user} do
      authenticator = Sanctum.TestContext.passkey!(user.user_id)
      name = "system-layer-#{System.unique_integer([:positive])}"
      secret = "sk-system-layer-#{System.unique_integer([:positive])}-sentinel"

      html = prompt(view, credential("c1", name))

      assert has_element?(
               view,
               ~s(input#system-layer-secret[type="password"][autocomplete="off"][name="typed_secret[secret]"])
             )

      assert has_element?(view, ~s(label[for="system-layer-secret"]), "API_KEY for #{name}")
      assert has_element?(view, ~s(button[type="submit"][form="system-layer-credential"]))
      refute html =~ secret

      # Where the value may go is asked, with nothing prefilled, and the
      # app reading it is off until the person turns it on.
      assert has_element?(view, ~s(input[name="destination_hosts"][required]))
      refute has_element?(view, ~s(input[name="destination_hosts"][value]))
      assert has_element?(view, ~s(input[type="checkbox"][name="disclose"]))
      refute has_element?(view, ~s(input[type="checkbox"][name="disclose"][checked]))

      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)

      {id, log} =
        with_log([level: :debug], fn ->
          view
          |> typed_form("#system-layer-credential", %{
            "secret" => secret,
            "destination_hosts" => "API.example.com"
          })
          |> render_submit()

          # The prompt stays, waiting on its record, and reports nothing.
          no_outcome("c1")
          assert open_prompt(view) == "c1"
          held_secret(view)
        end)

      # The page shows the change waiting, with the home's preview, never
      # the request's secret or the value.
      html = render(view)
      assert html =~ ~s(data-status="waiting")
      assert html =~ ~s(data-own="true")
      assert has_element?(view, ~s([data-test="confirmation-preview"]), name)

      # Where the key may be sent, what it is stored as and whether
      # reagents may read it are read before it is confirmed, not under
      # Details.
      for {label, value} <- [
            {"May be sent to", "api.example.com"},
            {"Stored as", PrismWeb.VaultKey.default_field()},
            {"Reagents may read it", "no"}
          ] do
        assert has_element?(view, ~s([data-test="confirmation-facts"] dt), label)
        assert has_element?(view, ~s([data-test="confirmation-facts"] dd), value)
        refute has_element?(view, ~s([data-test="prompt-details"] dt), label)
      end

      refute html =~ id
      refute log =~ id
      refute html =~ secret

      # The asking submission was logged, with the value under its redacted
      # name, and the value nowhere.
      assert log =~ ~s("typed_secret" => "[FILTERED]")
      refute log =~ secret

      refute inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity) =~
               secret

      # Nothing sealed; the open record binds the change by its keyed
      # digest and names the entry, never the value.
      {:ok, entries} = Sanctum.Vault.list(ctx)
      refute Enum.any?(entries, &(&1.name == name))

      assert {:ok, [%{ref: ref} = record]} =
               Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)

      assert ref == Prima.Confirmation.ref(id)
      refute inspect(record, limit: :infinity, printable_limit: :infinity) =~ secret
      refute inspect(record, limit: :infinity, printable_limit: :infinity) =~ id

      # The person proves it here with a passkey, over the record's digest,
      # naming it by its ref.
      prove_here!(view, ref, authenticator)

      # The record reads confirmed: approved, and the browser is asked to
      # type the value again, which it still holds.
      assert_push_event(view, "system_layer:resubmit", %{form: "system-layer-credential"}, 2_000)
      assert render(view) =~ ~s(data-status="approved")

      # A fact delivered again repeats nothing: the change is made once.
      {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)
      Sanctum.Consent.Authz.announce(Arca.Test.SuiteBoot.instance(), :confirmed, row)
      refute_push_event(view, "system_layer:resubmit", _again, 200)

      log =
        capture_log([level: :debug], fn ->
          view
          |> typed_form("#system-layer-credential", %{
            "secret" => secret,
            "destination_hosts" => "API.example.com"
          })
          |> render_submit()

          assert outcome("c1") == :confirmed
          render(view)
        end)

      Logger.configure(level: previous)

      # The event was logged, with the value under its redacted name.
      assert log =~ ~s("typed_secret" => "[FILTERED]")
      refute log =~ secret
      refute log =~ id
      assert open_prompt(view) == nil
      refute render(view) =~ secret

      {:ok, entries} = Sanctum.Vault.list(ctx)
      assert %{field_names: ["API_KEY"]} = entry = Enum.find(entries, &(&1.name == name))

      # Bound where the person said, and attach-only: they did not let the
      # app read it.
      assert entry.destination == %{"hosts" => ["api.example.com"], "scheme" => "https"}
      assert entry.attach_only == true

      # The secret reached no call row or decision.
      refute logged() =~ id
      refute logged() =~ secret
      assert {:ok, []} = Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)
    end

    test "a repeat before the proof keeps waiting on the same record", %{view: view, ctx: ctx} do
      name = "system-layer-early-#{System.unique_integer([:positive])}"
      prompt(view, credential("c3", name))

      submit = fn ->
        view
        |> typed_form("#system-layer-credential", %{
          "secret" => "sk-early",
          "destination_hosts" => "api.example.com"
        })
        |> render_submit()
      end

      submit.()
      id = held_secret(view)

      # Submitted again before anyone proved it: the same record, still
      # waiting, and nothing new opened.
      submit.()
      assert held_secret(view) == id
      assert render(view) =~ ~s(data-status="waiting")

      assert {:ok, [_one]} = Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)
      no_outcome("c3")
    end

    test "a request cancelled by its card's left button ends the wait and the card, and the " <>
           "frame hears it dismissed",
         %{view: view, ctx: ctx} do
      prompt(view, credential("c4", "system-layer-cancel-#{System.unique_integer([:positive])}"))

      view
      |> typed_form("#system-layer-credential", %{
        "secret" => "sk-cancel",
        "destination_hosts" => "api.example.com"
      })
      |> render_submit()

      ref = Prima.Confirmation.ref(held_secret(view))

      view |> element(~s([data-test="prompt-dismiss"]), "Cancel") |> render_click()

      assert open_prompt(view) == nil
      assert outcome("c4") == :dismissed
      assert {:ok, %{state: "cancelled"}} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)
      end_views()
    end

    test "its × cancels a credential entry whose record waits, as its left button does: the " <>
           "value lives only in the form, which a card put away no longer draws",
         %{view: view, ctx: ctx} do
      prompt(view, credential("c5", "system-layer-close-#{System.unique_integer([:positive])}"))

      view
      |> typed_form("#system-layer-credential", %{
        "secret" => "sk-close",
        "destination_hosts" => "api.example.com"
      })
      |> render_submit()

      ref = Prima.Confirmation.ref(held_secret(view))
      assert has_element?(view, ~s([data-test="prompt-close"][aria-label="Cancel"]))

      view |> element(~s([data-test="prompt-close"])) |> render_click()

      assert open_prompt(view) == nil
      assert outcome("c5") == :dismissed
      assert {:ok, %{state: "cancelled"}} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)
      end_views()
    end

    test "a request cancelled where this layer never heard of it is refused as cancelled on " <>
           "the next submit, and nothing new waits",
         %{view: view, ctx: ctx} do
      prompt(view, credential("c5", "system-layer-unheard-#{System.unique_integer([:positive])}"))

      submit = fn ->
        view
        |> typed_form("#system-layer-credential", %{
          "secret" => "sk-unheard",
          "destination_hosts" => "api.example.com"
        })
        |> render_submit()
      end

      submit.()
      ref = Prima.Confirmation.ref(held_secret(view))

      # Cancelled in the store alone: no fact reaches this layer.
      {:ok, _} = Arca.PendingConfirmations.cancel(Context.actor(ctx), ref)
      submit.()

      cancelled = Sanctum.Consent.Authz.cancelled()
      assert {:refused, ^cancelled} = outcome("c5")
      assert render(view) =~ escaped(Sanctum.Consent.Authz.message(cancelled))
      refute page_state(view) =~ "cnf_"
      assert {:ok, []} = Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)
    end

    test "an empty value is asked for again and dispatches nothing", %{view: view} do
      prompt(view, credential("c2", "empty-entry"))

      html =
        view |> typed_form("#system-layer-credential", %{"secret" => "   "}) |> render_submit()

      assert html =~ "Enter the credential to save it."
      assert open_prompt(view) == "c2"
      no_outcome("c2")
    end

    test "the name and the value are asked without the spaces around them, under the " <>
           "builder's own field",
         %{view: view, ctx: ctx} do
      name = "work-#{System.unique_integer([:positive])}"
      prompt(view, credential("c8", " #{name} "))

      view
      |> typed_form("#system-layer-credential", %{
        "secret" => "  sk-work\n",
        "destination_hosts" => "api.example.com"
      })
      |> render_submit()

      # The change waiting on its confirmation is the builder's: the name
      # trimmed, stored under the field a key has when none is named.
      assert {:ok, [%{preview: stored}]} =
               Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)

      preview = Jason.decode!(stored)
      assert preview["resource"] == name
      assert preview["details"]["field_names"] == [PrismWeb.VaultKey.default_field()]

      assert {:ok, change} =
               Sanctum.Vault.create_change(%{
                 name: name,
                 kind: "api_key",
                 fields: %{PrismWeb.VaultKey.default_field() => "sk-work"},
                 destination: %{"hosts" => ["api.example.com"], "scheme" => "https"},
                 disclose: false
               })

      assert preview["details"] == change.details
    end

    test "a value with no host to go to is asked for again and dispatches nothing",
         %{view: view, ctx: ctx} do
      name = "no-host-entry-#{System.unique_integer([:positive])}"
      prompt(view, credential("c5", name))

      html =
        view
        |> typed_form("#system-layer-credential", %{
          "secret" => "sk-nowhere",
          "destination_hosts" => " "
        })
        |> render_submit()

      assert html =~ "Name the host the credential may be sent to."
      refute html =~ "sk-nowhere"
      assert open_prompt(view) == "c5"
      no_outcome("c5")
      assert {:ok, []} = Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)
    end

    test "the form's destination is what the person typed, and disclosure only an explicit yes" do
      assert PrismWeb.SystemLayer.destination_params(%{
               "destination_hosts" => "API.example.com, *.cdn.example.com\nother.example",
               "destination_scheme" => "http",
               "destination_port" => " 8443 ",
               "destination_methods" => "get post",
               "destination_paths" => "/v1/ /v2/"
             }) == %{
               "hosts" => ["api.example.com", "*.cdn.example.com", "other.example"],
               "scheme" => "http",
               "port" => 8443,
               "methods" => ["GET", "POST"],
               "paths" => ["/v1/", "/v2/"]
             }

      # Nothing named is nothing sent, and https unless http is chosen; a
      # port that is not a number goes as typed, for the vault to refuse.
      assert PrismWeb.SystemLayer.destination_params(%{}) == %{"hosts" => [], "scheme" => "https"}

      assert %{"port" => "eighty"} =
               PrismWeb.SystemLayer.destination_params(%{
                 "destination_hosts" => "api.example.com",
                 "destination_port" => "eighty"
               })

      assert PrismWeb.SystemLayer.disclose_param(%{"disclose" => "true"})
      assert PrismWeb.SystemLayer.disclose_param(%{"disclose" => "on"})
      refute PrismWeb.SystemLayer.disclose_param(%{"disclose" => "false"})
      refute PrismWeb.SystemLayer.disclose_param(%{})
    end
  end

  # ---------------------------------------------------------------------------
  # Where the proof is given elsewhere than the card
  # ---------------------------------------------------------------------------

  describe "a page's own request proven elsewhere than its card" do
    # A page asking for changes (`Asker`), its own context, and the
    # program definition it asks for through it, marked known or not as
    # the deciding site marks it.
    defp asker(conn, athanor) do
      {:ok, view, _html} =
        live_isolated(conn, PrismWeb.SystemLayerTest.Asker,
          session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
        )

      %{socket: %{assigns: %{context: page}}} = :sys.get_state(view.pid)
      {view, page}
    end

    defp install!(view, page, known) do
      args = %{"name" => "claude-code", "n" => System.unique_integer([:positive])}

      result =
        Sanctum.Consent.confirm_program_definition(page, %{
          operation: "programs.create",
          arguments: args,
          resource: "claude-code",
          known: known
        })

      assert {:error, {:confirmation_required, %{id: id}}} = result
      send(view.pid, {:answer, :install, "programs.create", args, result})
      assert_receive {:asker, :install, :asked}, 2_000
      render(view)
      render(view)
      Prima.Confirmation.ref(id)
    end

    defp card_shown?(view), do: has_element?(view, ~s(#system-layer [data-test="confirmation"]))

    test "in a browser, the person's own press on a change CYFR ships opens the passkey's page " <>
           "at once and draws no card; a tab the browser refused brings the card back",
         %{conn: conn} do
      conn = log_in_user(conn, test_user())
      {view, page} = asker(conn, seated_athanor())

      ref = install!(view, page, true)
      assert_push_event(view, "system_layer:hop", %{layer: "system-layer", url: url, ref: ^ref})
      assert url =~ "/account/sign#"
      refute card_shown?(view)

      view |> layer() |> render_hook("not_opened", %{"ref" => ref})
      assert card_shown?(view)
      assert has_element?(view, ~s([data-test="confirm-passkey"][phx-value-ref="#{ref}"]))

      # A change CYFR does not ship is shown first, its one button the proof.
      other = install!(view, page, false)
      refute_push_event(view, "system_layer:hop", %{ref: ^other})
    end

    test "on the CYFR app or a box's screen, the device's own window confirms and the page " <>
           "draws no card; a change CYFR ships asks for its one step",
         %{conn: conn} do
      # The page's session, as the device's unlock made it (`shell?/1`).
      conn = log_in_user(conn, test_user(), provider: "unlock")
      {view, page} = asker(conn, seated_athanor())

      ref = install!(view, page, false)

      assert_push_event(view, "system_layer:confirm_here", %{
        layer: "system-layer",
        url: "http://127.0.0.1:7340/confirm?ref=" <> ^ref
      })

      refute card_shown?(view)

      shipped = install!(view, page, true)
      one = "http://127.0.0.1:7340/confirm?ref=#{shipped}&one=1"
      assert_push_event(view, "system_layer:confirm_here", %{url: ^one})
      refute_push_event(view, "system_layer:hop", %{})
      refute card_shown?(view)

      # The device refused to open its window: the card comes back, saying
      # why, its button the way to open the window again.
      view |> layer() |> render_hook("not_opened", %{"ref" => shipped})
      assert card_shown?(view)

      assert view |> element(~s([data-test="confirmation-status"])) |> render() =~
               "confirmation window could not be opened. Confirm on this device opens it again."
    end
  end

  # ---------------------------------------------------------------------------
  # A change the layer asked for, its page gone or its repeat refused
  # ---------------------------------------------------------------------------

  describe "the layer's own change" do
    # A person, their athanor and a way to mount a page holding the layer.
    defp layer_pages(%{conn: conn}) do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()

      mount = fn ->
        {:ok, view, _html} =
          live_isolated(conn, Host,
            session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
          )

        view
      end

      %{mount: mount, ctx: person_context(user, athanor)}
    end

    setup :layer_pages

    # A credential the layer asks for under the prompt `id`: its secret.
    defp credential_asked!(view, id, name) do
      prompt(view, credential(id, name))

      view
      |> typed_form("#system-layer-credential", %{
        "secret" => "sk-layer-change",
        "destination_hosts" => "api.example.com"
      })
      |> render_submit()

      held_secret(view)
    end

    defp state_of(ctx, ref) do
      {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)
      row.state
    end

    # The review's L: a credential the layer asked for, its page gone
    # before the proof. Another page of the person that hears the record
    # confirmed finds nobody who asked for it, cancels it and says so,
    # naming the change; nothing is saved, and the record is not left
    # confirmed for nobody.
    test "proven after its page was gone is cancelled by the page that hears it, which says so",
         %{mount: mount, ctx: ctx} do
      name = "layer-left-#{System.unique_integer([:positive])}"
      first = mount.()
      ref = first |> credential_asked!("ra", name) |> Prima.Confirmation.ref()
      other = mount.()

      Process.flag(:trap_exit, true)
      watched = Process.monitor(first.pid)
      GenServer.stop(first.pid, {:shutdown, :left})
      assert_receive {:DOWN, ^watched, :process, _, _}, 2_000

      Sanctum.TestContext.prove!(ctx, ref)

      wait_until(
        fn ->
          render(other) =~
            "Nothing was changed: the page that asked to add the credential #{name} was closed " <>
              "or lost its connection. Ask for it again."
        end,
        2_000,
        "the other page saying nothing was changed"
      )

      wait_until(fn -> state_of(ctx, ref) == "cancelled" end, 2_000, "the record cancelled")
      {:ok, entries} = Sanctum.Vault.list(ctx)
      refute Enum.any?(entries, &(&1.name == name))
    end

    # While the page that asked lives, another page that hears its record
    # confirmed leaves it to that page, which makes the change.
    test "proven while its page lives is made by that page, and no other page cancels it",
         %{mount: mount, ctx: ctx} do
      name = "layer-lives-#{System.unique_integer([:positive])}"
      asking = mount.()
      ref = asking |> credential_asked!("rl", name) |> Prima.Confirmation.ref()
      other = mount.()

      Sanctum.TestContext.prove!(ctx, ref)

      assert_push_event(
        asking,
        "system_layer:resubmit",
        %{form: "system-layer-credential"},
        2_000
      )

      asking
      |> typed_form("#system-layer-credential", %{
        "secret" => "sk-layer-change",
        "destination_hosts" => "api.example.com"
      })
      |> render_submit()

      wait_until(fn -> state_of(ctx, ref) == "consumed" end, 2_000, "the change made")
      refute render(other) =~ "Nothing was changed"
    end

    # The review's D (round 2): another page that handles the proof only
    # after the page that asked made the change and let go finds nobody
    # registered, but its cancel is refused, since the record was used: it
    # says nothing of a page left behind, and its card follows the record.
    test "proven, made, then heard late by another page, which does not say nothing was changed",
         %{mount: mount, ctx: ctx} do
      name = "layer-late-#{System.unique_integer([:positive])}"
      asking = mount.()
      ref = asking |> credential_asked!("rd", name) |> Prima.Confirmation.ref()
      other = mount.()
      wait_until(fn -> render(other) =~ name end, 2_000, "the other page drawing the record")
      :ok = :sys.suspend(other.pid)

      Sanctum.TestContext.prove!(ctx, ref)

      assert_push_event(
        asking,
        "system_layer:resubmit",
        %{form: "system-layer-credential"},
        2_000
      )

      asking
      |> typed_form("#system-layer-credential", %{
        "secret" => "sk-layer-change",
        "destination_hosts" => "api.example.com"
      })
      |> render_submit()

      wait_until(fn -> state_of(ctx, ref) == "consumed" end, 2_000, "the change made")
      :ok = :sys.resume(other.pid)

      wait_until(
        fn -> not (render(other) =~ ~s(data-ref="#{ref}")) end,
        2_000,
        "the other page's card for the record gone"
      )

      refute render(other) =~ "Nothing was changed"
      assert state_of(ctx, ref) == "consumed"
      {:ok, entries} = Sanctum.Vault.list(ctx)
      assert Enum.any?(entries, &(&1.name == name))
    end
  end

  # ---------------------------------------------------------------------------
  # A frame's request never the one step
  # ---------------------------------------------------------------------------

  describe "a frame's request the person approves" do
    # A programs controller against the scripted backends service, its
    # control plane put back however the test ends.
    defp backends! do
      on_exit(fn ->
        Arca.ControlPlane.forget_generation(Arca.Test.SuiteBoot.instance())
        Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
      end)

      root = :crypto.strong_rand_bytes(32)
      fake = Cyfr.Test.ScriptedBackends.start(self(), root)

      Cyfr.Test.ScriptedBackends.supervise_controller(
        url: fake.url,
        root: root,
        tick_ms: 3_600_000
      )

      assert_receive {:control, "reconcile", _reconcile, _fields}, 2_000
      fake
    end

    # The review's F2 relative: an approved frame's request runs under the
    # page's own session, through the screen, naming the frame
    # (`request_run`). Adding exactly the brain CYFR ships that way is
    # asked as any change is: its record is not `known`, so no client
    # takes it in one step.
    test "to add a program exactly as CYFR ships it opens a record that is not the one step",
         %{conn: conn} do
      _fake = backends!()
      conn = log_in_user(conn, test_user())
      athanor = seated_athanor()

      {:ok, view, _html} =
        live_isolated(conn, Host,
          session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
        )

      %{socket: %{assigns: %{context: page}}} = :sys.get_state(view.pid)

      args = %{
        "name" => "claude-code",
        "config" => Opus.Programs.Definition.brain_config("claude-code")
      }

      request = Prima.UUID7.request_id()
      test = self()

      send(
        view.pid,
        {:run,
         fn socket ->
           send(
             test,
             {:opened, Cyfr.Requests.open(socket.assigns.context, request, "programs.create")}
           )
         end}
      )

      assert_receive {:opened, :ok}, 2_000

      {:ok, preview} =
        Sanctum.Consent.Authz.request_preview(page, "programs.create", args, "claude-code")

      prompt(view, %{
        id: "frame-request",
        kind: :request,
        action: :approval,
        subject: %{
          operation: "programs.create",
          args: args,
          preview: Prima.Confirmation.Preview.encode(preview),
          asker: %{name: "Planner", ref: "t:local.planner"},
          request: request,
          frame_thread: :unbound,
          frame_ref: %{publisher: "local", name: "planner", version: "1.0.0"},
          bound: [],
          described: %{},
          sentence: nil
        }
      })

      view |> layer() |> render_hook("request_approve", %{"id" => "frame-request"})

      wait_until(
        fn ->
          match?(
            {:ok, [_]},
            Arca.PendingConfirmations.list_open(Context.actor(page), page.user_id)
          )
        end,
        2_000,
        "the frame's request asking for its confirmation"
      )

      {:ok, [record]} = Arca.PendingConfirmations.list_open(Context.actor(page), page.user_id)
      assert record.operation == "programs.create"
      refute Map.has_key?(Jason.decode!(record.preview), "known")

      {:ok, %{confirmations: [entry]}} =
        PrismWeb.Ops.call_tool(page, "confirmation.pending", %{"request" => record.ref})

      refute entry.one_step
    end
  end

  # ---------------------------------------------------------------------------
  # A page's repeat the operation refuses
  # ---------------------------------------------------------------------------

  describe "a page's repeat the operation refuses" do
    setup :asking_person

    @withdraw_failed "The approval could not be withdrawn; it ends at its expiry."

    # A person on a page that asks for changes through its layer and
    # repeats each once confirmed (`Asker`), in their own athanor.
    defp asking_person(%{conn: conn}) do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()

      {:ok, view, _html} =
        live_isolated(conn, PrismWeb.SystemLayerTest.Asker,
          session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
        )

      %{view: view, ctx: person_context(user, athanor), user: user, signed: conn}
    end

    # A key of the person's own athanor shared with a thread they sit in
    # (`first`), and a second thread of theirs (`second`).
    defp made_share!(ctx) do
      actor = Context.actor(ctx)
      [first, second] = for _thread <- 1..2, do: ShareFixtures.thread!([ctx.user_id])
      entry = Arca.Test.Shares.entry!(actor)
      share = Arca.Test.Shares.share!(actor, entry.id, %{audience: "thread", thread_id: first.id})
      %{share: share, first: first, second: second}
    end

    # The share's stored audience moved to its second thread, as another
    # session of the person moves it, with no record of this page's.
    defp moved!(ctx, %{share: share, first: first, second: second}) do
      {:ok, _moved} =
        Arca.Shares.set_audience(
          Context.actor(ctx),
          share.id,
          %{audience: "thread", thread_id: first.id},
          %{audience: "thread", thread_id: second.id}
        )

      :ok
    end

    defp open_records(ctx) do
      {:ok, open} = Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)
      open
    end

    defp record_state(ctx, ref) do
      {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)
      row.state
    end

    defp page_state(view),
      do: inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)

    # The page asks for `args` under `tag`; the change needs a proof, and
    # the page holds its request once its layer has heard of it.
    defp asked!(view, ctx, tag, tool, args) do
      send(view.pid, {:ask, tag, tool, args})
      assert_receive {:asker, ^tag, :asked}, 2_000
      assert [%{ref: ref}] = open_records(ctx)
      wait_until(fn -> page_state(view) =~ "confirmation-" <> ref end, 2_000, "the ask held")
      render(view)
      ref
    end

    # The record proven while the page is held still, `break!` done before
    # the page hears of the proof and repeats.
    defp proven_with!(view, ctx, ref, break!) do
      :sys.suspend(view.pid)
      Sanctum.TestContext.prove!(ctx, ref)
      break!.()
      :sys.resume(view.pid)
    end

    # A widening of a share's audience to everyone, which the page asks
    # for and holds, its share made first.
    defp asked_widening!(view, ctx) do
      made = made_share!(ctx)
      tag = {:audience, made.share.id}

      args = %{
        "share_id" => made.share.id,
        "audience" => "everyone",
        "expected" => %{"audience" => "thread", "thread_id" => made.first.id}
      }

      Map.merge(made, %{tag: tag, ref: asked!(view, ctx, tag, "share.set_audience", args)})
    end

    # A widening of a share's audience, asked by the page and proven, whose
    # stored audience moves before the page repeats it: the repeat is
    # refused before the operation asks for its proof.
    defp refused_widening_repeat!(view, ctx, also \\ fn -> :ok end) do
      %{tag: tag, ref: ref} = made = asked_widening!(view, ctx)

      proven_with!(view, ctx, ref, fn ->
        moved!(ctx, made)
        also.()
      end)

      # The page's answer is the operation's own, whatever became of the
      # record: the audience it was decided against moved.
      assert_receive {:asker, ^tag, {:error, {:conflict, _sentence} = reason}}, 3_000
      %{ref: ref, sentence: escaped(PrismWeb.Ops.error_message(reason))}
    end

    defp escaped(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

    # The first message waiting in `pid`'s mailbox that `match` accepts, or
    # nil: the stream's fact for a record (`fact_for/2`), or the outcome a
    # release told the layer (`outcome_for/1`).
    defp queued(pid, match) do
      {:messages, messages} = Process.info(pid, :messages)
      Enum.find(messages, match)
    end

    defp fact_for(ref, kind) do
      fn
        {:phoenix, :send_update,
         {_target, %{fact: %{"kind" => :confirmation, "ref" => ^ref, "fact" => happened}}}} ->
          to_string(happened) == kind

        _other ->
          false
      end
    end

    defp outcome_for(ref) do
      fn
        {:phoenix, :send_update, {_target, %{outcome: {^ref, _outcome}}}} -> true
        _other -> false
      end
    end

    # The cancel a release makes runs in the page's process, and the
    # stream's cancelled fact is queued there while it runs. With
    # `:fact_first` the fact stays ahead of the outcome the release sends
    # once the cancel answers; with `:outcome_first` it is taken out and
    # sent again once the outcome is queued or taken. The test is told
    # `{:ordered, order, ref}` once the order holds: `:telemetry` swallows
    # a handler's failure, so a bound that ran out shows as the missing
    # message, never as a pass.
    defp order_the_release!(view_pid, order) do
      test_pid = self()
      handler = "layer-release-order-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :sanctum, :confirmation, :cancelled],
          fn _event, _measure, %{ref: ref}, _config ->
            if self() == view_pid do
              wait_until(
                fn -> queued(self(), fact_for(ref, "cancelled")) end,
                2_000,
                "the cancelled fact queued"
              )

              case order do
                :fact_first ->
                  send(test_pid, {:ordered, order, ref})

                :outcome_first ->
                  fact = queued(self(), fact_for(ref, "cancelled"))

                  receive do
                    ^fact -> :ok
                  after
                    0 -> raise "the fact left the mailbox"
                  end

                  spawn(fn ->
                    wait_until(
                      fn ->
                        queued(view_pid, outcome_for(ref)) != nil or
                          match?({:refused, _}, panel_status(view_pid, ref))
                      end,
                      2_000,
                      "the outcome queued"
                    )

                    send(view_pid, fact)
                    send(test_pid, {:ordered, order, ref})
                  end)
              end
            end
          end,
          nil
        )

      handler
    end

    # The status of the page layer's panel for `ref`, as the layer holds it.
    defp panel_status(pid, ref) do
      {by_cid, _ids, _next} = :sys.get_state(pid).components

      Enum.find_value(by_cid, fn {_cid, entry} ->
        if elem(entry, 0) == PrismWeb.SystemLayer and elem(entry, 1) == "system-layer",
          do: get_in(elem(entry, 2), [:panels, ref, :status])
      end)
    end

    # A change the page asked for, proven and completed, is asked for
    # again by the same page in the same session: its record was spent,
    # so a new one is opened, which waits for a proof of its own.
    test "a change completed and asked for again opens a new record that needs a new proof",
         %{view: view, ctx: ctx} do
      args = %{"name" => "asked-twice-#{System.unique_integer([:positive])}"}
      first = asked!(view, ctx, :key, "key.create", args)
      Sanctum.TestContext.prove!(ctx, first)
      assert_receive {:asker, :key, {:ok, _made}}, 3_000
      assert record_state(ctx, first) == "consumed"

      send(view.pid, {:ask, :key, "key.create", args})
      assert_receive {:asker, :key, :asked}, 2_000
      assert [%{ref: second, state: "pending"}] = open_records(ctx)
      refute second == first
    end

    test "the record is cancelled, the prompt shows the refusal, the secret leaves the page, " <>
           "and the page's answer is the operation's",
         %{view: view, ctx: ctx} do
      %{ref: ref, sentence: sentence} = refused_widening_repeat!(view, ctx)

      wait_until(fn -> record_state(ctx, ref) == "cancelled" end, 2_000, "the record cancelled")
      refute page_state(view) =~ "cnf_", "the page still holds the secret of a refused repeat"

      render(view)
      html = render(view)
      assert html =~ "Refused: " <> sentence
      refute html =~ "could not be withdrawn"
      refute html =~ "Approved. Completing the change."
      refute html =~ "Cancelled. Nothing was changed."
    end

    # The review's D, at a refused repeat: the page that asked cancels its
    # record before it lets go of it, and another page that hears the
    # proof only after that finds the record ended. It says nothing of a
    # page left behind: its own cancel was refused, and its card follows
    # the record's own end.
    test "another page that hears the proof only after the refusal says nothing of a page left",
         %{view: view, ctx: ctx, signed: signed} do
      {:ok, other, _html} =
        live_isolated(signed, Host,
          session: view_session(%{"athanor_id" => ctx.athanor_id, "test" => self()})
        )

      %{tag: tag, ref: ref} = made = asked_widening!(view, ctx)

      wait_until(
        fn -> render(other) =~ ~s(data-ref="#{ref}") end,
        2_000,
        "the other page drawing the record"
      )

      :ok = :sys.suspend(other.pid)
      proven_with!(view, ctx, ref, fn -> moved!(ctx, made) end)

      assert_receive {:asker, ^tag, {:error, {:conflict, _sentence}}}, 3_000
      wait_until(fn -> record_state(ctx, ref) == "cancelled" end, 2_000, "the record cancelled")
      :ok = :sys.resume(other.pid)

      wait_until(
        fn -> not (render(other) =~ ~s(data-ref="#{ref}")) end,
        2_000,
        "the other page's card for the record gone"
      )

      refute render(other) =~ "Nothing was changed"
    end

    test "a held request cancelled where the page never heard of it: the next ask is refused " <>
           "as cancelled, the secret leaves the page, and nothing new waits",
         %{view: view, ctx: ctx} do
      %{share: share, first: first, tag: tag, ref: ref} = asked_widening!(view, ctx)

      # Cancelled in the store alone: no fact reaches the page's layer, so
      # the page still holds the request's secret.
      {:ok, _} = Arca.PendingConfirmations.cancel(Context.actor(ctx), ref)

      send(
        view.pid,
        {:ask, tag, "share.set_audience",
         %{
           "share_id" => share.id,
           "audience" => "everyone",
           "expected" => %{"audience" => "thread", "thread_id" => first.id}
         }}
      )

      assert_receive {:asker, ^tag, {:error, reason}}, 3_000
      sentence = Sanctum.Consent.Authz.message(Sanctum.Consent.Authz.cancelled())
      assert PrismWeb.Ops.error_message(reason) =~ sentence
      assert open_records(ctx) == []
      refute page_state(view) =~ "cnf_"

      render(view)
      html = render(view)
      assert html =~ "Refused: " <> escaped(sentence)
      refute html =~ "could not be withdrawn"
    end

    test "a cancel answered not_pending, the record spent before the refusal, shows the " <>
           "refusal alone",
         %{view: view, ctx: ctx} do
      %{share: share, first: first, second: second} = made_share!(ctx)
      tag = {:audience, share.id}

      args = %{
        "share_id" => share.id,
        "audience" => "thread",
        "thread_id" => second.id,
        "expected" => %{"audience" => "thread", "thread_id" => first.id}
      }

      ref = asked!(view, ctx, tag, "share.set_audience", args)

      # The thread is closed between the ask and its proof: the card named
      # it, and the store no longer admits a share there.
      Arca.Test.SharedThreads.close!(second.id)
      Sanctum.TestContext.prove!(ctx, ref)

      # The proof is spent by the widening, which the store then refuses:
      # no record is left waiting to be withdrawn.
      assert_receive {:asker, ^tag, {:error, reason}}, 3_000
      assert record_state(ctx, ref) == "consumed"
      refute page_state(view) =~ "cnf_"

      render(view)
      html = render(view)
      assert html =~ "Refused: " <> escaped(PrismWeb.Ops.error_message(reason))
      assert html =~ "not_member"
      refute html =~ "could not be withdrawn"
    end

    test "a cancel that fails otherwise shows the refusal and then that the approval ends at " <>
           "its expiry; the page's answer is unchanged",
         %{view: view, ctx: ctx} do
      %{ref: ref, sentence: sentence} =
        refused_widening_repeat!(view, ctx, &hide_confirmations!/0)

      wait_until(
        fn -> render(view) =~ @withdraw_failed end,
        3_000,
        "the prompt told the approval's fate"
      )

      html = render(view)
      holds = page_state(view) =~ "cnf_"
      restore_confirmations!()

      refute holds, "the page still holds the secret of a refused repeat"
      assert html =~ ~r/Refused: #{Regex.escape(sentence)}\.? #{Regex.escape(@withdraw_failed)}/
      assert record_state(ctx, ref) == "confirmed"
    end

    for order <- [:fact_first, :outcome_first] do
      test "the prompt ends on the release's outcome when the record's cancelled fact " <>
             "arrives #{if order == :fact_first, do: "before", else: "after"} it",
           %{view: view, ctx: ctx} do
        order = unquote(order)
        view_pid = view.pid
        handler = order_the_release!(view_pid, order)
        on_exit(fn -> :telemetry.detach(handler) end)

        %{ref: ref, sentence: sentence} = refused_widening_repeat!(view, ctx)
        assert_receive {:ordered, ^order, ^ref}, 5_000
        :ok = :telemetry.detach(handler)

        # Both have reached the layer: the fact, which the stream delivers
        # to the page's process, and the outcome.
        wait_until(
          fn ->
            is_nil(queued(view_pid, fact_for(ref, "cancelled"))) and
              is_nil(queued(view_pid, outcome_for(ref)))
          end,
          2_000,
          "both delivered"
        )

        render(view)
        html = render(view)
        assert record_state(ctx, ref) == "cancelled"
        assert html =~ "Refused: " <> sentence
        refute html =~ "Cancelled. Nothing was changed."
        assert html =~ ~s(data-status="refused")
      end
    end

    # The stream's fact that the record `row` was cancelled, as the layer's
    # listener hands it to the layer: the payload on the person's topic,
    # projected to the fields the stream's grant names, under the tag of
    # the page's own context. Built before it is needed, since the page may
    # be held still when it is sent.
    defp cancelled_fact(view, row) do
      ctx = view_context(view)
      {:ok, grant} = Sanctum.Gate.open_stream(ctx, "prompt.changes", nil)

      fact =
        Cyfr.Bus.Prompt.new(Context.actor(ctx), :confirmation, :cancelled,
          ref: row.ref,
          expires_at: row.expires_at
        )

      [
        id: "system-layer",
        fact: Prima.StreamGrant.project(grant, Map.from_struct(fact)),
        tag: CyfrWeb.ContextGuard.capture(ctx)
      ]
    end

    defp deliver!(view, update),
      do: Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer, update)

    defp hide_confirmations!,
      do:
        Arca.Repo.query!("ALTER TABLE pending_confirmations RENAME TO pending_confirmations_gone")

    defp restore_confirmations!,
      do:
        Arca.Repo.query!("ALTER TABLE pending_confirmations_gone RENAME TO pending_confirmations")

    # A widening the page asks for and holds, with its record's row.
    defp held_widening!(view, ctx) do
      %{ref: ref} = made = asked_widening!(view, ctx)
      {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)
      Map.put(made, :row, row)
    end

    test "a release whose cancel failed never replaces the cancelled fact the prompt already " <>
           "shows",
         %{view: view, ctx: ctx} do
      %{tag: tag, ref: ref, row: row} = made = held_widening!(view, ctx)
      cancelled = cancelled_fact(view, row)

      # Held still, the page is proven; the stream's confirmed fact is
      # queued for it, and then the record's cancelled fact behind it. The
      # share's audience moves, so the repeat is refused, and the store's
      # records go, so the release's cancel fails, and not as `not_pending`.
      :sys.suspend(view.pid)
      Sanctum.TestContext.prove!(ctx, ref)

      wait_until(
        fn -> queued(view.pid, fact_for(ref, "confirmed")) != nil end,
        2_000,
        "the confirmed fact queued"
      )

      moved!(ctx, made)
      hide_confirmations!()
      deliver!(view, cancelled)
      :sys.resume(view.pid)

      # The page repeats once approved; the repeat is refused, and its
      # release's outcome reaches the prompt after the cancelled fact did.
      assert_receive {:asker, ^tag, {:error, {:conflict, _sentence}}}, 3_000

      wait_until(
        fn -> is_nil(queued(view.pid, outcome_for(ref))) end,
        2_000,
        "the release's outcome taken"
      )

      render(view)
      html = render(view)
      holds = page_state(view) =~ "cnf_"
      restore_confirmations!()

      refute holds, "the page still holds the secret of a refused repeat"
      assert html =~ "Cancelled. Nothing was changed."
      assert html =~ ~s(data-status="cancelled")
      refute html =~ "could not be withdrawn"
    end

    test "a record's cancelled fact heard after a release whose cancel failed replaces what " <>
           "the prompt says",
         %{view: view, ctx: ctx} do
      %{tag: tag, ref: ref, row: row} = made = held_widening!(view, ctx)
      cancelled = cancelled_fact(view, row)

      proven_with!(view, ctx, ref, fn ->
        moved!(ctx, made)
        hide_confirmations!()
      end)

      # The repeat is refused and its cancel fails: the prompt says the
      # approval ends at its expiry.
      assert_receive {:asker, ^tag, {:error, {:conflict, _sentence}}}, 3_000

      wait_until(
        fn -> render(view) =~ @withdraw_failed end,
        3_000,
        "the prompt told the approval's fate"
      )

      # Then the record is cancelled after all, and its fact arrives.
      deliver!(view, cancelled)

      wait_until(
        fn -> render(view) =~ "Cancelled. Nothing was changed." end,
        3_000,
        "the prompt told the record was cancelled"
      )

      html = render(view)
      restore_confirmations!()

      assert html =~ ~s(data-status="cancelled")
      refute html =~ @withdraw_failed
    end
  end

  # ---------------------------------------------------------------------------
  # A card the page's own press asked for
  # ---------------------------------------------------------------------------

  describe "a card the page's own press asked for" do
    setup :asking_person

    # A widening of a share's audience, the page's change that needs a
    # proof: its tag and its arguments, as its button dispatches it.
    defp widening!(ctx) do
      made = made_share!(ctx)

      args = %{
        "share_id" => made.share.id,
        "audience" => "everyone",
        "expected" => %{"audience" => "thread", "thread_id" => made.first.id}
      }

      {{:audience, made.share.id}, "share.set_audience", args}
    end

    defp put_away!(view) do
      view |> element(~s([data-test="prompt-close"])) |> render_click()
      assert open_prompt(view) == nil
    end

    defp pressed_again!(view, {tag, tool, args}) do
      send(view.pid, {:ask, tag, tool, args})
      assert_receive {:asker, ^tag, :asked}, 2_000
      render(view)
    end

    test "put away, it is drawn again when the press that asked for it is pressed again, " <>
           "with no second record",
         %{view: view, ctx: ctx} do
      {tag, tool, args} = change = widening!(ctx)
      ref = asked!(view, ctx, tag, tool, args)
      assert open_prompt(view) == Prompt.confirmation_id(ref)

      put_away!(view)
      pressed_again!(view, change)

      assert open_prompt(view) == Prompt.confirmation_id(ref)
      assert render(view) =~ ~s(data-status="waiting")
      assert [%{ref: ^ref}] = open_records(ctx)
    end

    test "put away and run out, it goes unread, and the press asks afresh",
         %{view: view, ctx: ctx} do
      {tag, tool, args} = change = widening!(ctx)
      ref = asked!(view, ctx, tag, tool, args)
      prompt_id = Prompt.confirmation_id(ref)
      put_away!(view)

      # Its record's time runs out, and the layer's own timer says so.
      past = DateTime.add(DateTime.utc_now(), -1)

      from(p in Arca.Schemas.PendingConfirmation,
        where: p.athanor_id == ^ctx.athanor_id and p.ref == ^ref
      )
      |> Arca.Repo.update_all(set: [expires_at: past])

      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: "system-layer",
        expire: ref
      )

      # Nothing of it is held to be brought back or read: neither the
      # page's ask, which its expiry let go, nor the layer's card.
      wait_until(fn -> not (page_state(view) =~ prompt_id) end, 2_000, "the card gone")
      view |> layer() |> render_click("bring_back", %{})
      assert open_prompt(view) == nil
      refute render(view) =~ "expired"

      # The press asks for a fresh record, and its card is drawn.
      pressed_again!(view, change)
      assert [fresh] = Enum.reject(open_records(ctx), &(&1.ref == ref))
      assert open_prompt(view) == Prompt.confirmation_id(fresh.ref)
    end

    test "run out while it is on the screen, it says so", %{view: view, ctx: ctx} do
      {tag, tool, args} = widening!(ctx)
      ref = asked!(view, ctx, tag, tool, args)

      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: "system-layer",
        expire: ref
      )

      wait_until(fn -> render(view) =~ ~s(data-status="expired") end, 2_000, "said expired")
      assert open_prompt(view) == Prompt.confirmation_id(ref)
    end
  end

  # ---------------------------------------------------------------------------
  # Where a credential goes, and the sharing sheet's shape
  # ---------------------------------------------------------------------------

  describe "a credential entry's prompt" do
    test "goes to the person's own vault alone: a prompt naming any other target is none" do
      vault = %{
        id: "v",
        kind: :credential_entry,
        action: :credential_entry,
        subject: %{name: "n"}
      }

      assert {:ok, %{subject: %{name: "n", field: "API_KEY"} = subject}} = Prompt.validate(vault)
      refute Map.has_key?(subject, :target)

      elsewhere = %{
        target: :elsewhere,
        operation: :create,
        arguments: %{"name" => "n", "provider_hint" => "openai.com"}
      }

      for subject <- [
            Map.merge(vault.subject, elsewhere),
            Map.put(vault.subject, :target, :elsewhere),
            Map.put(vault.subject, :target, :vault)
          ] do
        assert {:error, :invalid_prompt} = Prompt.validate(%{vault | subject: subject}),
               inspect(subject)
      end
    end
  end

  describe "the sharing sheet's prompt" do
    @share %{
      id: "share-vlt_1",
      kind: :share,
      action: :credential_sharing,
      subject: %{
        entry_id: "vlt_1",
        name: "market key",
        threads: [%{id: "sth_t", name: "Traders"}]
      }
    }

    test "names the entry and the person's threads, under credential_sharing alone" do
      assert {:ok, @share} = Prompt.validate(@share)
      assert {:ok, _} = Prompt.validate(put_in(@share.subject.threads, []))

      for prompt <- [
            %{@share | action: :credential_entry},
            %{@share | action: nil},
            put_in(@share.subject[:value], "sk-1"),
            put_in(@share.subject[:audience], "everyone"),
            put_in(@share.subject.threads, [%{id: "sth_t"}]),
            put_in(@share.subject.threads, [%{id: "", name: "Traders"}]),
            put_in(@share.subject.entry_id, ""),
            update_in(@share.subject, &Map.delete(&1, :name))
          ] do
        assert {:error, :invalid_prompt} = Prompt.validate(prompt), inspect(prompt)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # A confirmation another client asked for
  # ---------------------------------------------------------------------------

  describe "a confirmation another client of the person asked for" do
    setup :signed_in

    # The command line that asked prints the record's ref and says the
    # card names the key or client asking: the card names both.
    test "names the API key that asked and the record's ref, before any proof",
         %{view: view, ctx: ctx} do
      name = "asking-key-#{System.unique_integer([:positive])}"
      opts = %{name: name, scope: ["admin"]}

      issuing =
        Sanctum.TestContext.confirmed(
          other_session!(ctx),
          :credential_issuance,
          Sanctum.TestContext.key_creation(opts)
        )

      {:ok, %{api_key: raw}} = Sanctum.ApiKey.create(issuing, opts)

      {:ok, key_ctx} =
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), {:api_key, raw}, via: :mcp)

      assert {:error, {:confirmation_required, %{id: id}}} =
               Sanctum.ApiKey.create(key_ctx, %{
                 name: "minted-#{System.unique_integer([:positive])}"
               })

      ref = Prima.Confirmation.ref(id)
      wait_until(fn -> open_prompt(view) == Prompt.confirmation_id(ref) end, 2_000, "opened")

      assert has_element?(
               view,
               ~s([data-test="confirmation-preview"] [data-test="confirmation-asker"]),
               "the API key #{name}"
             )

      # The record's ref is no word of the person's: the card shows who
      # asked instead.
      refute has_element?(view, ~s([data-test="confirmation-ref"]))
      refute render(view) =~ id
      end_views()
    end

    # A record stored before its preview carried labels still says every
    # detail, by the detail's own name.
    test "draws a record stored without labels by its details' own names",
         %{conn: conn, view: view, ctx: ctx, user: user} do
      import Ecto.Query

      assert {:error, {:confirmation_required, %{id: id}}} =
               Sanctum.ApiKey.create(other_session!(ctx), %{
                 name: "unlabelled-#{System.unique_integer([:positive])}",
                 tools: ["r:local.ship"]
               })

      ref = Prima.Confirmation.ref(id)
      card = Prompt.confirmation_id(ref)
      wait_until(fn -> open_prompt(view) == card end, 2_000, "opened")
      details = ~s([data-test="confirmation-preview"] [data-test="prompt-details"] dt)
      assert has_element?(view, details, "Reagents it may run")

      row = Arca.Repo.get!(Arca.Schemas.PendingConfirmation, ref)
      unlabelled = row.preview |> Jason.decode!() |> Map.delete("labels") |> Jason.encode!()

      {1, _} =
        Arca.Repo.update_all(
          from(c in Arca.Schemas.PendingConfirmation, where: c.ref == ^ref),
          set: [preview: unlabelled]
        )

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live_isolated(Host,
          session: view_session(%{"athanor_id" => ctx.athanor_id, "test" => self()})
        )

      wait_until(fn -> open_prompt(view) == card end, 2_000, "opened again")
      assert has_element?(view, details, "scope")
      assert has_element?(view, details, "tools")
      refute has_element?(view, details, "Reagents it may run")
      end_views()
    end

    # I12: a session is named by how it signed in, in the person's words,
    # never its provider's name: the CYFR app's own is the CYFR app.
    test "names the session that asked by how it signed in", %{view: view, ctx: ctx} do
      asker = ~s([data-test="confirmation-preview"] [data-test="confirmation-asker"])

      for {provider, words} <- [
            {"unlock", "the CYFR app"},
            {"passkey", "a browser signed in with a passkey"},
            {"device", "a browser signed in with a device of your account"},
            {"github", "a signed-in browser"}
          ] do
        asked_elsewhere!(view, ctx, "asked-by-#{provider}", provider)
        said = view |> element(asker) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
        assert String.trim(said) == words
        view |> element(~s([data-test="prompt-dismiss"])) |> render_click()
        assert open_prompt(view) == nil
      end

      end_views()
    end

    test "a program's definition is titled in its operation's words, never its operation",
         %{view: view, ctx: ctx} do
      other = other_session!(ctx)
      name = "titled-#{System.unique_integer([:positive])}"

      change = %{
        operation: "programs.create",
        arguments: %{name: name, talk: "mcp", command: "npx -y some-program"},
        resource: name
      }

      assert {:error, {:confirmation_required, %{id: id}}} =
               Sanctum.Consent.confirm_program_definition(other, change)

      prompt_id = Prompt.confirmation_id(Prima.Confirmation.ref(id))
      wait_until(fn -> open_prompt(view) == prompt_id end, 2_000, "the opened fact")

      assert has_element?(view, "#system-layer-title", "Add the program #{name}?")
      refute render(view) =~ "Confirm programs.create"
      # Its operation declares no sentence: the list says it.
      refute has_element?(view, "#system-layer-description")
      refute has_element?(view, "#system-layer-dialog[aria-describedby]")
    end

    test "opens on every client from the stream, shows the preview in its operation's words before the proof, and is confirmed by its ref",
         %{view: view, ctx: ctx, user: user} do
      authenticator = Sanctum.TestContext.passkey!(user.user_id)
      other = other_session!(ctx)
      name = "asked-elsewhere-#{System.unique_integer([:positive])}"

      args = %{
        "name" => name,
        "kind" => "api_key",
        "fields" => %{"KEY" => "sk-elsewhere"},
        "destination" => %{"hosts" => ["api.example.com"]}
      }

      # Another session of the person asks; its page alone holds the secret.
      assert {:error, {:confirmation_required, %{id: id}}} =
               PrismWeb.Ops.call_tool(other, "vault.create", args)

      asking!(id)

      ref = Prima.Confirmation.ref(id)
      prompt_id = Prompt.confirmation_id(ref)
      wait_until(fn -> open_prompt(view) == prompt_id end, 2_000, "the opened fact")

      # Before any proof: what it would change and where, in its
      # operation's words; this client did not ask.
      html = render(view)
      assert html =~ ~s(data-kind="confirmation")
      # Where a person gives their authority, nothing but CYFR's words.
      refute html =~ ~s(class="peek")
      assert html =~ ~s(data-own="false")
      # Titled in the words its operation is declared with.
      assert has_element?(view, "#system-layer-title", "Add the credential #{name}?")
      refute html =~ "vault.create"
      assert has_element?(view, ~s([data-test="confirmation-preview"]), name)
      assert has_element?(view, ~s([data-test="confirm-passkey"]))
      refute html =~ id
      refute html =~ "sk-elsewhere"

      prove_here!(view, ref, authenticator)
      wait_until(fn -> render(view) =~ ~s(data-status="confirmed") end, 2_000, "confirmed")

      # The asker repeats under its secret; the record is consumed and the
      # prompt here goes.
      assert {:ok, _entry} =
               PrismWeb.Ops.call_tool(other, "vault.create", args, confirmation_id: id)

      wait_until(fn -> open_prompt(view) == nil end, 2_000, "the consumed fact")
      no_outcome(prompt_id)
      end_views()
    end

    test "× puts it away deciding nothing: the record still waits, the layer's next read of " <>
           "what waits passes over it, and the dock's press draws it again",
         %{view: view, ctx: ctx} do
      ref = asked_elsewhere!(view, ctx, "put-away")
      prompt_id = Prompt.confirmation_id(ref)

      view |> element(~s([data-test="prompt-close"])) |> render_click()
      assert open_prompt(view) == nil
      assert {:ok, %{state: "pending"}} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)

      # The layer reads what waits again, as at its grant's deadline: the
      # card put away is passed over.
      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: "system-layer",
        listen: :ended
      )

      assert open_prompt(view) == nil

      # The dock's press, which every layer's hook on the page hands on.
      view |> layer() |> render_click("bring_back", %{})
      assert open_prompt(view) == prompt_id
      assert render(view) =~ ~s(data-status="pending")
      assert has_element?(view, ~s([data-test="confirm-passkey"]))
      no_outcome(prompt_id)
      end_views()
    end

    test "its footer's left button cancels it, though another client asked", %{
      view: view,
      ctx: ctx
    } do
      ref = asked_elsewhere!(view, ctx, "said-no")

      assert has_element?(view, ~s([data-test="prompt-dismiss"]), "Cancel")
      view |> element(~s([data-test="prompt-dismiss"])) |> render_click()
      assert open_prompt(view) == nil
      assert {:ok, %{state: "cancelled"}} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)
      end_views()
    end

    test "is followed by its own kind's facts alone: another kind's under its ref ends nothing",
         %{view: view, ctx: ctx} do
      other = other_session!(ctx)

      assert {:error, {:confirmation_required, %{id: id}}} =
               PrismWeb.Ops.call_tool(other, "vault.create", %{
                 "name" => "kinds-apart-#{System.unique_integer([:positive])}",
                 "kind" => "api_key",
                 "fields" => %{"KEY" => "x"},
                 "destination" => %{"hosts" => ["api.example.com"]}
               })

      ref = asking!(id)
      prompt_id = Prompt.confirmation_id(ref)
      wait_until(fn -> open_prompt(view) == prompt_id end, 2_000, "opened")

      held = view_context(view)
      actor = Context.actor(held)
      topic = Cyfr.Bus.prompts(actor, held.user_id)

      # A question's ending facts under the same ref, then the
      # confirmation's own `confirmed`: the stream keeps their order, so
      # had the layer taken the question's for the confirmation's, the
      # prompt would be gone before `confirmed` reached it.
      for fact <- [:expired, :withdrawn] do
        :ok =
          Cyfr.Bus.broadcast(actor, topic, Cyfr.Bus.Prompt.new(actor, :question, fact, ref: ref))
      end

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          topic,
          Cyfr.Bus.Prompt.new(actor, :confirmation, :confirmed, ref: ref)
        )

      wait_until(fn -> render(view) =~ ~s(data-status="confirmed") end, 2_000, "confirmed")
      assert open_prompt(view) == prompt_id
      end_views()
    end

    test "an answer that does not prove the record confirms nothing, and the prompt still waits",
         %{view: view, ctx: ctx} do
      other = other_session!(ctx)

      assert {:error, {:confirmation_required, %{id: id}}} =
               PrismWeb.Ops.call_tool(other, "vault.create", %{
                 "name" => "ref-alone-#{System.unique_integer([:positive])}",
                 "kind" => "api_key",
                 "fields" => %{"KEY" => "x"},
                 "destination" => %{"hosts" => ["api.example.com"]}
               })

      ref = Prima.Confirmation.ref(id)
      wait_until(fn -> open_prompt(view) == Prompt.confirmation_id(ref) end, 2_000, "opened")

      # The layer opens the account pages with the record's request; an
      # answer by a passkey the person's account does not list, returned
      # under this browser's session, confirms nothing.
      view |> element(~s([data-test="confirm-passkey"][phx-value-ref="#{ref}"])) |> render_click()
      assert_push_event(view, "system_layer:hop", %{layer: "system-layer", url: url})
      [_page, fragment] = String.split(url, "#", parts: 2)

      {:ok, request} =
        fragment |> Prima.SignIn.parse_fragment() |> elem(1) |> Prima.SignIn.decode()

      held = view_context(view)
      account = Sanctum.TestContext.account!(held.user_id)
      stranger = Authenticator.new("stranger-#{System.unique_integer([:positive])}")
      answer = Authenticator.answer(stranger, request, account.identifier)

      assert {:error, :answer_refused} =
               Sanctum.SignIn.answer(
                 Arca.Test.SuiteBoot.instance(),
                 answer,
                 {:session, held.session_token_hash},
                 entry: :loopback
               )

      assert render(view) =~ ~s(data-status="pending")
      assert {:ok, %{state: "pending"}} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)
      end_views()
    end
  end

  describe "a record pending before the layer listened" do
    test "is shown as the layer mounts, with its preview",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      other = other_session!(person_context(user, athanor))
      name = "asked-before-#{System.unique_integer([:positive])}"

      # Asked, and announced, before any layer of this person listened.
      assert {:error, {:confirmation_required, %{id: id}}} =
               PrismWeb.Ops.call_tool(other, "vault.create", %{
                 "name" => name,
                 "kind" => "api_key",
                 "fields" => %{"KEY" => "sk-before"},
                 "destination" => %{"hosts" => ["api.example.com"]}
               })

      {:ok, view, _html} =
        live_isolated(conn, Host,
          session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
        )

      ref = Prima.Confirmation.ref(id)
      assert open_prompt(view) == Prompt.confirmation_id(ref)
      html = render(view)
      assert html =~ ~s(data-own="false")
      assert html =~ ~s(data-status="pending")
      assert has_element?(view, ~s([data-test="confirmation-preview"]), name)
      refute html =~ id
      end_views()
    end

    # A confirmed record whose asking page is gone: the page that opens
    # finds nobody to repeat it, cancels it and says so (the review's N2,
    # by #4923's third ruling).
    test "once it is confirmed and its page gone, the layer that mounts cancels it and says so",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      other = other_session!(person_context(user, athanor))

      # Asked by a client that then went away, and proven before this page
      # mounted: only its asker could complete it.
      assert {:error, {:confirmation_required, %{id: id}}} =
               PrismWeb.Ops.call_tool(other, "vault.create", %{
                 "name" => "asked-and-left-#{System.unique_integer([:positive])}",
                 "kind" => "api_key",
                 "fields" => %{"KEY" => "sk-left"},
                 "destination" => %{"hosts" => ["api.example.com"]}
               })

      ref = Prima.Confirmation.ref(id)
      Sanctum.TestContext.prove!(other, ref)

      {:ok, view, _html} =
        live_isolated(conn, Host,
          session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
        )

      assert open_prompt(view) == Prompt.confirmation_id(ref)
      assert render(view) =~ "was closed or lost its connection. Ask for it again."
      {:ok, row} = Arca.PendingConfirmations.get(Context.actor(other), ref)
      assert row.state == "cancelled"
      end_views()
    end

    test "put away in this tab, it is put away again when the hook hands its ref to a new layer; " <>
           "the dock's press draws it",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      other = other_session!(person_context(user, athanor))

      refs =
        for name <- ["away-one", "away-two"] do
          assert {:error, {:confirmation_required, %{id: id}}} =
                   PrismWeb.Ops.call_tool(other, "vault.create", %{
                     "name" => "#{name}-#{System.unique_integer([:positive])}",
                     "kind" => "api_key",
                     "fields" => %{"KEY" => "x"},
                     "destination" => %{"hosts" => ["api.example.com"]}
                   })

          Prima.Confirmation.ref(id)
        end

      # The new page's layer draws again what waits.
      {:ok, view, _html} =
        live_isolated(conn, Host,
          session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
        )

      assert open_prompt(view) in Enum.map(refs, &Prompt.confirmation_id/1)

      # The tab's set, as the hook keeps it: both records, and one that
      # has ended since.
      view |> layer() |> render_click("hold_away", %{"refs" => ["ended-ref" | refs]})

      held_away = fn ->
        [_, away] = Regex.run(~r/data-away="([^"]*)"/, render(view))
        Enum.sort(String.split(away))
      end

      assert open_prompt(view) == nil
      assert held_away.() == Enum.sort(refs)

      for ref <- refs do
        assert {:ok, %{state: "pending"}} =
                 Arca.PendingConfirmations.get(Context.actor(other), ref)
      end

      view |> layer() |> render_click("bring_back", %{})
      assert open_prompt(view) in Enum.map(refs, &Prompt.confirmation_id/1)
      assert held_away.() == []
      end_views()
    end
  end

  describe "a request its asker withdrew" do
    test "leaves the page it showed on, and no page that mounts after shows it", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      other = other_session!(person_context(user, athanor))
      session = %{"athanor_id" => athanor.id, "test" => self()}

      {:ok, view, _html} = live_isolated(conn, Host, session: view_session(session))

      assert {:error, {:confirmation_required, %{id: id}}} =
               PrismWeb.Ops.call_tool(other, "vault.create", %{
                 "name" => "withdrawn-#{System.unique_integer([:positive])}",
                 "kind" => "api_key",
                 "fields" => %{"KEY" => "sk-withdrawn"},
                 "destination" => %{"hosts" => ["api.example.com"]}
               })

      prompt_id = Prompt.confirmation_id(Prima.Confirmation.ref(id))
      wait_until(fn -> open_prompt(view) == prompt_id end, 2_000, "the opened fact")

      # The asker leaves its wait, as the terminal's Ctrl-C does.
      assert {:error, {:conflict, _cancelled}} =
               Sanctum.Consent.withdraw(%{other | confirmation_id: id})

      wait_until(fn -> open_prompt(view) == nil end, 2_000, "the cancelled fact")

      {:ok, again, _html} = live_isolated(conn, Host, session: view_session(session))
      assert open_prompt(again) == nil
      end_views()
    end
  end

  describe "a fact that races the layer's read of what waits" do
    # The page mounts while its layer's first read of the pending records
    # is held in the page's own process, just after its query returned.
    # Another client of the person asked before it (`:finds`), its opened
    # fact announced only now, or asks now (`:misses`), and the read goes on
    # only once that fact is queued behind it: the read found the record
    # and the fact repeats it, or the read missed it and the fact alone
    # tells of it. Either way, one card.
    for what <- [:finds, :misses] do
      test "draws one card when the read #{what} the record whose fact waits behind it",
           %{conn: conn} do
        {view, ref} = race_the_read!(conn, unquote(what))
        prompt_id = Prompt.confirmation_id(ref)

        wait_until(fn -> open_prompt(view) == prompt_id end, 2_000, "the card")
        assert %{current: %{id: ^prompt_id}, queue: queue, panels: panels} = layer_assigns(view)
        refute Enum.any?(queue, &(&1.id == prompt_id))
        assert Map.keys(panels) == [ref]
        assert render(view) =~ ~s(data-status="pending")
        end_views()
      end
    end

    defp race_the_read!(conn, what) do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      other = other_session!(person_context(user, athanor))
      test = self()

      ask = fn ->
        assert {:error, {:confirmation_required, %{id: id}}} =
                 PrismWeb.Ops.call_tool(other, "vault.create", %{
                   "name" => "raced-#{System.unique_integer([:positive])}",
                   "kind" => "api_key",
                   "fields" => %{"KEY" => "x"},
                   "destination" => %{"hosts" => ["api.example.com"]}
                 })

        Prima.Confirmation.ref(id)
      end

      found = if what == :finds, do: ask.()

      helper =
        spawn_link(fn ->
          receive do
            {:read_held, view_pid} ->
              ref = if found, do: announced_again(other, found), else: ask.()

              wait_until(
                fn -> queued(view_pid, fact_for(ref, "opened")) end,
                2_000,
                "the opened fact queued behind the read"
              )

              send(test, {:asked, ref})
              send(view_pid, :release_read)
          end
        end)

      handler = "layer-read-held-#{System.unique_integer([:positive])}"
      on_exit(fn -> :telemetry.detach(handler) end)

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          &__MODULE__.hold_pending_read/4,
          {handler, helper}
        )

      {:ok, view, _html} =
        live_isolated(conn, Host,
          session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
        )

      assert_receive {:asked, ref}, 5_000
      {view, ref}
    end

    defp announced_again(ctx, ref) do
      {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)
      Sanctum.Consent.Authz.announce(ctx.instance, :opened, row)
      ref
    end
  end

  @doc false
  # Holds the first process whose read of the pending confirmations
  # returned, once: it tells `helper`, and goes
  # on when released. A bound that runs out lets the read go, so the test
  # fails on the missing message rather than hanging.
  def hold_pending_read(_event, _measurements, metadata, {handler, helper}) do
    if pending_read?(metadata) do
      :telemetry.detach(handler)
      send(helper, {:read_held, self()})

      receive do
        :release_read -> :ok
      after
        5_000 -> :ok
      end
    end

    :ok
  end

  defp pending_read?(%{source: "pending_confirmations", query: query}),
    do: String.starts_with?(query, "SELECT")

  defp pending_read?(_metadata), do: false

  describe "a page that disconnects while a record waits" do
    test "shows it again when it mounts again, and follows it there", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      other = other_session!(person_context(user, athanor))
      name = "remounted-#{System.unique_integer([:positive])}"
      session = %{"athanor_id" => athanor.id, "test" => self()}

      {:ok, view, _html} = live_isolated(conn, Host, session: view_session(session))

      assert {:error, {:confirmation_required, %{id: id}}} =
               PrismWeb.Ops.call_tool(other, "vault.create", %{
                 "name" => name,
                 "kind" => "api_key",
                 "fields" => %{"KEY" => "sk-remounted"},
                 "destination" => %{"hosts" => ["api.example.com"]}
               })

      ref = Prima.Confirmation.ref(id)
      prompt_id = Prompt.confirmation_id(ref)
      wait_until(fn -> open_prompt(view) == prompt_id end, 2_000, "the opened fact")

      # The page's socket closes, as a browser that leaves closes it.
      {_ref, _topic, proxy} = view.proxy
      Process.unlink(proxy)
      page = Process.monitor(view.pid)
      GenServer.stop(view.pid, {:shutdown, :closed})
      assert_receive {:DOWN, ^page, :process, _pid, {:shutdown, :closed}}, 2_000

      # No fact announces the record again: the new page reads it.
      {:ok, again, _html} = live_isolated(conn, Host, session: view_session(session))
      assert open_prompt(again) == prompt_id
      assert render(again) =~ ~s(data-status="pending")
      assert has_element?(again, ~s([data-test="confirmation-preview"]), name)

      # And hears it: the asker's cancel ends the card on the new page.
      assert {:ok, %{state: "cancelled"}} =
               PrismWeb.Ops.call_tool(other, "confirmation.cancel", %{"ref" => ref})

      wait_until(fn -> open_prompt(again) == nil end, 2_000, "the cancelled fact")
      end_views()
    end
  end

  # The listener stands in the view's place on the bus: the test process is
  # its view here, so the updates it sends the layer arrive in the mailbox.
  describe "the layer's listener" do
    setup :signed_in

    test "hands the layer only the grant's keys of the granted struct, under its tag",
         %{view: view} do
      ctx = view_context(view)
      tag = CyfrWeb.ContextGuard.capture(ctx)
      layer = "listener-probe"
      {:ok, grant} = Sanctum.Gate.open_stream(ctx, "prompt.changes", nil)
      {:ok, pid} = PrismWeb.SystemLayer.Listener.start(self(), layer, ctx, grant, tag)
      expires_at = DateTime.utc_now()

      fact =
        Cyfr.Bus.Prompt.new(Context.actor(ctx), :confirmation, :opened,
          ref: "rcf_listener_probe",
          expires_at: expires_at
        )

      send(pid, Cyfr.Bus.Ping.new("listener-probe"))
      send(pid, fact)

      assert_receive {:phoenix, :send_update,
                      {{PrismWeb.SystemLayer, ^layer}, %{id: ^layer, fact: projected, tag: ^tag}}},
                     2_000

      # The grant's fields alone: the payload's athanor never leaves.
      assert projected == %{
               "kind" => :confirmation,
               "ref" => "rcf_listener_probe",
               "fact" => :opened,
               "expires_at" => expires_at
             }

      assert Enum.sort(Map.keys(projected)) == Enum.sort(grant.projection)

      # Sent ahead of the fact, so already here had it been handed on.
      refute_received {:phoenix, :send_update, {{PrismWeb.SystemLayer, ^layer}, %{fact: _}}}

      monitor = Process.monitor(pid)
      :ok = PrismWeb.SystemLayer.Listener.stop(pid)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
      end_views()
    end

    # What a question's card offers may change with a vault entry or a
    # share: the layer is told so under its tag, and nothing of the change.
    test "tells the layer a vault entry or a share changed, and nothing of either",
         %{view: view} do
      ctx = view_context(view)
      tag = CyfrWeb.ContextGuard.capture(ctx)
      layer = "listener-stale"
      {:ok, grant} = Sanctum.Gate.open_stream(ctx, "prompt.changes", nil)
      {:ok, pid} = PrismWeb.SystemLayer.Listener.start(self(), layer, ctx, grant, tag)
      actor = Context.actor(ctx)

      for {topic, changed, publish} <- [
            {:vault_changed,
             Cyfr.Bus.VaultEntryChanged.new(actor, :delete, entry_id: "vlt_stale", name: "gone"),
             &Cyfr.Bus.broadcast(actor, Cyfr.Bus.vault_changed(actor), &1)},
            {:shares, Cyfr.Bus.ShareChanged.new(:revoked, "shr_stale"),
             &Cyfr.Bus.broadcast_global(actor.instance, Cyfr.Bus.shares(), &1)}
          ] do
        :ok = publish.(changed)

        assert_receive {:phoenix, :send_update, {{PrismWeb.SystemLayer, ^layer}, update}},
                       2_000,
                       "#{topic} reached the layer"

        assert update == %{id: layer, stale: :questions, tag: tag}
      end

      monitor = Process.monitor(pid)
      :ok = PrismWeb.SystemLayer.Listener.stop(pid)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
      end_views()
    end

    test "ends at its grant's deadline, telling the layer, when nothing was published",
         %{view: view} do
      ctx = view_context(view)
      tag = CyfrWeb.ContextGuard.capture(ctx)
      layer = "listener-deadline"
      {:ok, grant} = Sanctum.Gate.open_stream(ctx, "prompt.changes", nil)
      due = %{grant | deadline: DateTime.add(DateTime.utc_now(), 300, :millisecond)}
      {:ok, pid} = PrismWeb.SystemLayer.Listener.start(self(), layer, ctx, due, tag)
      monitor = Process.monitor(pid)

      # Its own timer ends it, at the deadline and not before.
      refute_receive {:phoenix, :send_update,
                      {{PrismWeb.SystemLayer, ^layer}, %{listen: :ended}}},
                     100

      assert_receive {:phoenix, :send_update,
                      {{PrismWeb.SystemLayer, ^layer}, %{id: ^layer, listen: :ended}}},
                     2_000

      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 2_000
      end_views()
    end

    test "ends on overflow, telling the layer, and hands on no fact it fell behind on",
         %{view: view} do
      ctx = view_context(view)
      tag = CyfrWeb.ContextGuard.capture(ctx)
      layer = "listener-overflow"
      {:ok, grant} = Sanctum.Gate.open_stream(ctx, "prompt.changes", nil)
      {:ok, pid} = PrismWeb.SystemLayer.Listener.start(self(), layer, ctx, grant, tag)
      monitor = Process.monitor(pid)

      fact =
        Cyfr.Bus.Prompt.new(Context.actor(ctx), :confirmation, :opened,
          ref: "rcf_listener_overflow",
          expires_at: DateTime.utc_now()
        )

      # Held while its mailbox fills past the bound, so the first fact it
      # reads finds more than 1,000 behind it.
      :erlang.suspend_process(pid)
      for _ <- 1..1_002, do: send(pid, fact)
      :erlang.resume_process(pid)

      assert_receive {:phoenix, :send_update,
                      {{PrismWeb.SystemLayer, ^layer}, %{id: ^layer, listen: :ended}}},
                     2_000

      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 2_000
      refute_received {:phoenix, :send_update, {{PrismWeb.SystemLayer, ^layer}, %{fact: _}}}
      end_views()
    end
  end

  describe "while the store cannot answer" do
    test "the fallback's notice is drawn, and trying again is reported", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      built = person_context(user, athanor)
      {:ok, session} = Sanctum.TestContext.create_session(%{built | provider: "github"})

      {:ok, ctx} =
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
          focus: athanor.id,
          refresh: false,
          entry: :loopback,
          via: :screen
        )

      fallback =
        Prism.Fallback.enter(:gone, %{
          canvas: "daily",
          tincture: "t:local.markets",
          kept: nil
        })

      {:ok, view, _html} =
        live_isolated(conn, BareHost,
          session: view_session(%{"context" => ctx, "test" => self()})
        )

      # Every context is revalidated, and the sessions it is read from are
      # gone for the moment.
      bound = Application.get_env(:sanctum, :caller_memo_ttl_ms)
      Application.put_env(:sanctum, :caller_memo_ttl_ms, 0)
      on_exit(fn -> restore_env(:sanctum, :caller_memo_ttl_ms, bound) end)
      Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")
      assert CyfrWeb.ContextGuard.check(ctx) == {:error, :unavailable}

      send(view.pid, {:notice, %{id: "fallback-outage", fallback: fallback, standard: :showing}})
      render(view)
      assert has_element?(view, "#system-layer-notice", "Your canvas stopped.")

      view |> element(~s(#system-layer-notice button[phx-value-offer="retry"])) |> render_click()
      assert outcome("fallback-outage") == {:confirmed, :retry}
    end
  end

  describe "a confirmation prompt on a client with no person behind it" do
    setup :none_client

    test "shows the record and no confirm control", %{view: view} do
      ref = Prima.Confirmation.ref("cnf_" <> String.duplicate("A", 43))

      {:ok, confirmation} =
        Prompt.confirmation(
          %{
            ref: ref,
            operation: "vault.create",
            action: "credential_entry",
            preview: %{
              "home" => "https://home.example",
              "athanor" => "Home",
              "operation" => "vault.create"
            },
            asker: %{"kind" => "session", "name" => "github"},
            expires_at: DateTime.add(DateTime.utc_now(), 300),
            methods: ["passkey"]
          },
          false
        )

      html = prompt(view, confirmation)

      assert html =~ ~s(data-kind="confirmation")
      assert html =~ ~s(data-standing="none")

      assert has_element?(
               view,
               ~s([data-test="confirmation-preview"]),
               "Home at https://home.example"
             )

      refute has_element?(view, ~s([data-test="confirm-passkey"]))
    end

    # A client that asked but could not read the list holds the record's
    # ref, operation and expiry alone: its operation's declared words
    # still title it.
    test "titles a record read without its entry in its operation's words", %{view: view} do
      {:ok, confirmation} =
        Prompt.confirmation(
          %{
            ref: Prima.Confirmation.ref("cnf_" <> String.duplicate("C", 43)),
            operation: "key.create",
            expires_at: DateTime.add(DateTime.utc_now(), 300)
          },
          true
        )

      prompt(view, confirmation)

      assert has_element?(view, "#system-layer-title", "Make the API key?")
      refute has_element?(view, "#system-layer-title", "Confirm a change")
    end
  end

  # ---------------------------------------------------------------------------
  # The fallback's notice
  # ---------------------------------------------------------------------------

  describe "the fallback's notice" do
    setup :signed_in

    # The daily thread's canvas, markets, fallen back, keeping `kept`.
    defp fallback(kept \\ "1.0.0") do
      Prism.Fallback.enter(:gone, %{
        canvas: "daily",
        tincture: "t:local.markets",
        kept: kept
      })
    end

    defp notice(view, notice) do
      send(view.pid, {:notice, notice})
      render(view)
      render(view)
    end

    defp offer(view, offer),
      do: element(view, ~s(#system-layer-notice button[phx-value-offer="#{offer}"]))

    # Markets installed at `versions`, each a canvas that reads nothing,
    # its versions document `fields`.
    defp markets!(ctx, versions, fields) do
      for version <- versions do
        unit =
          Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "markets", version,
            manifest: %{
              "name" => "markets",
              "version" => version,
              "tincture" => %{
                "entry" => "index.html",
                "canvas" => %{}
              }
            },
            files: [{"index.html", "<html><head></head><body>markets #{version}</body></html>"}]
          )

        {:ok, _} =
          Compendium.Registry.register_from_arca(
            ctx,
            Compendium.EntryPath.version_dir("t", "local", "markets", version)
          )

        unit
      end

      {:ok, _} =
        Arca.CanvasVersions.publish(
          Context.actor(ctx),
          Prima.EntryRef.canvas_key("local", "markets"),
          Map.merge(Arca.CanvasVersions.empty(), fields),
          0
        )
    end

    defp versions(ctx) do
      {:ok, stored} =
        Arca.CanvasVersions.get(
          Context.actor(ctx),
          Prima.EntryRef.canvas_key("local", "markets")
        )

      stored
    end

    test "is one line offering to try again and the kept version, beside the prompts and holding no focus",
         %{view: view} do
      notice(view, %{id: "fallback-1", fallback: fallback(), standard: :showing})

      assert has_element?(
               view,
               ~s(#system-layer-notice[popover][data-reason="gone"][data-notice-id="fallback-1"]),
               "Your canvas stopped. Showing the standard one."
             )

      assert has_element?(
               view,
               ~s(#system-layer-notice button[phx-value-offer="retry"]),
               "Try again"
             )

      assert has_element?(
               view,
               ~s(#system-layer-notice button[phx-value-offer="kept"]),
               "Restore the last working one"
             )

      refute has_element?(view, ~s(#system-layer-notice button[phx-value-offer="shipped"]))
      refute render(view) =~ ~r/safe mode/i

      # It is no prompt: none is open, and one that arrives opens at once.
      assert open_prompt(view) == nil
      prompt(view, plain("p1"))
      assert open_prompt(view) == "p1"
      assert has_element?(view, "#system-layer-notice")

      # Taken away, it is gone.
      notice(view, nil)
      refute has_element?(view, "#system-layer-notice")
    end

    test "says the standard canvas shows only while it does: none opened, it says that",
         %{view: view} do
      for {standard, said} <- [
            showing: "Your canvas stopped. Showing the standard one.",
            none: "Your canvas stopped. The standard one cannot be opened."
          ] do
        notice(view, %{id: "fallback-1", fallback: fallback(), standard: standard})
        assert has_element?(view, "#system-layer-notice", said)
        if standard != :showing, do: refute(has_element?(view, "#system-layer-notice", "Showing"))
      end
    end

    test "with no kept version offers trying again alone, and a kept version of any publisher's " <>
           "canvas is offered",
         %{view: view} do
      for {fields, id, kept?} <- [
            {%{kept: nil}, "f-1", false},
            {%{tincture: "t:acme.markets"}, "f-2", true}
          ] do
        fallback =
          Prism.Fallback.enter(:not_ready, Map.merge(Map.from_struct(fallback()), fields))

        notice(view, %{id: id, fallback: fallback, standard: :showing})
        assert has_element?(view, ~s(#system-layer-notice button[phx-value-offer="retry"]))

        assert has_element?(view, ~s(#system-layer-notice button[phx-value-offer="kept"])) ==
                 kept?
      end
    end

    test "trying again is reported and reads nothing; a click meant for a notice gone acts on nothing",
         %{view: view} do
      notice(view, %{id: "fallback-1", fallback: fallback(), standard: :showing})
      view |> offer("retry") |> render_click()
      assert outcome("fallback-1") == {:confirmed, :retry}

      notice(view, %{id: "fallback-2", fallback: fallback(), standard: :showing})

      view
      |> with_target("#system-layer")
      |> render_click("notice_choose", %{"id" => "fallback-1", "offer" => "retry"})

      no_outcome("fallback-1")
      no_outcome("fallback-2")
    end

    test "the kept version restores through canvas.restore", %{view: view, ctx: ctx} do
      markets!(ctx, ["1.0.0", "1.0.1"], %{working: "1.0.1", kept: "1.0.0"})
      notice(view, %{id: "fallback-1", fallback: fallback(), standard: :showing})

      view |> offer("kept") |> render_click()

      assert outcome("fallback-1") == {:confirmed, :kept}
      assert %{document: %{working: "1.0.0", kept: "1.0.1"}, revision: 2} = versions(ctx)
    end

    test "versions published since the canvas fell back are said on the line, and nothing is merged",
         %{view: view, ctx: ctx} do
      markets!(ctx, ["1.0.0", "1.0.1"], %{working: "1.0.1", kept: "1.0.0"})
      notice(view, %{id: "fallback-1", fallback: fallback(), standard: :showing})
      hold_after_read!(view.pid)

      # The restore reads the versions; another glass publishes them before
      # it writes.
      choosing = Task.async(fn -> view |> offer("kept") |> render_click() end)

      assert_receive {:read_versions, reader}, 5_000
      stored = versions(ctx)

      {:ok, _} =
        Arca.CanvasVersions.publish(
          Context.actor(ctx),
          Prima.EntryRef.canvas_key("local", "markets"),
          %{
            stored.document
            | failed: %{version: "1.0.1", outcome: "died", at: "2026-10-09T12:00:00Z"}
          },
          stored.revision
        )

      send(reader, :go)
      Task.await(choosing, 10_000)

      no_outcome("fallback-1")

      assert has_element?(
               view,
               ~s(#system-layer-notice [role="alert"]),
               "versions changed since it stopped, so nothing was changed."
             )

      assert %{document: %{working: "1.0.1", kept: "1.0.0"}, revision: 2} = versions(ctx)

      view |> offer("retry") |> render_click()
      assert outcome("fallback-1") == {:confirmed, :retry}
    end
  end

  # ---- holding a read ---------------------------------------------------

  # The view `pid` stops once, right after its read of markets' versions
  # document, and says so; it goes on when it is told to. The read is
  # observed, never waited out.
  defp hold_after_read!(pid) do
    id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(id, [:arca, :repo, :query], &__MODULE__.held_read/4, %{
        test: self(),
        pid: pid,
        key: Arca.CanvasVersions.key(Prima.EntryRef.canvas_key("local", "markets"))
      })

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def held_read(_event, _measurements, %{source: "fenced_documents", params: params}, config) do
    if self() == config.pid and config.key in params and not Arca.Repo.in_transaction?() and
         Process.get({__MODULE__, :held}) != true do
      Process.put({__MODULE__, :held}, true)
      send(config.test, {:read_versions, self()})

      receive do
        :go -> :ok
      after
        30_000 -> :ok
      end
    end
  end

  def held_read(_event, _measurements, _metadata, _config), do: :ok

  describe "the hook a page mounts" do
    # Each page that embeds the layer mounts `PrismWeb.SystemLayer.Hook`,
    # which takes every report the layer sends the page: a prompt placed
    # for a nested view goes back to it, a prompt the page placed and
    # follows is the page's own, and a change the page asked for that was
    # confirmed is made again. These run the routed pages themselves.
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      local = %{Sanctum.TestContext.local() | athanor_id: athanor.id, user_id: user.user_id}
      %{conn: conn, user: user, athanor: athanor, local: local}
    end

    test "a thread pane's own yes or no is asked in Aqua's panel's layer, and its outcome " <>
           "goes back to the pane",
         %{conn: conn, local: local} do
      actor = Sanctum.Context.actor(local)
      {:ok, thread} = Arca.Test.Days.thread(actor)
      {panel, pane} = panel_pane(conn, thread.id)

      render_click(pane, "ask_delete", %{"thread" => thread.id})
      render(panel)
      assert has_element?(panel, ~s(#system-layer-panel-dialog [data-kind="ask"]))

      # The panel placed the pane's prompt in its own layer and holds where
      # the outcome goes.
      assert [{_prompt_id, pane_pid}] =
               Map.to_list(:sys.get_state(panel.pid).socket.assigns.system_layer_relays)

      assert pane_pid == pane.pid

      answer_ask(panel, "system-layer-panel")
      render(pane)

      # The pane did its act, and the panel let go of the ended prompt.
      wait_until(
        fn -> Arca.ThreadStorage.get(actor, thread.id) == {:error, :not_found} end,
        5_000,
        "the pane to delete its thread"
      )

      assert :sys.get_state(panel.pid).socket.assigns.system_layer_relays == %{}
      Cyfr.Test.Sandbox.end_views()
    end

    test "an API key the page asked for is minted once its confirmation is proven, and once only",
         %{conn: conn, local: local} do
      {view, _html} = mount_athanor(conn, "/api-keys")
      name = "hook-key-#{System.unique_integer([:positive])}"

      render_submit(view, "create", %{"name" => name})

      assert {:ok, [%{ref: ref, operation: "key.create"}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(local), local.user_id)

      refute :sys.get_state(view.pid).socket.assigns.new_key
      refute Enum.any?(api_keys(local), &(&1.name == name))

      # Confirmed: the hook hands the page its repeat, which mints the key.
      Sanctum.TestContext.prove!(local, ref)

      wait_until(
        fn -> :sys.get_state(view.pid).socket.assigns.new_key != nil end,
        2_000,
        "the minted key"
      )

      assert Enum.count(api_keys(local), &(&1.name == name)) == 1

      # The held ask was settled by the repeat: nothing waits, and nothing
      # is held to send again.
      assert {:ok, []} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(local), local.user_id)

      assert Map.get(:sys.get_state(view.pid).socket.assigns, :system_layer_asks, %{}) == %{}
      Cyfr.Test.Sandbox.end_views()
    end

    # A person's page in the program `agent` names, the CYFR app's own by
    # default, and an API key asked for on it.
    defp key_asked(user, agent, opts \\ [provider: "unlock"]) do
      {view, _html} =
        Phoenix.ConnTest.build_conn()
        |> Plug.Conn.put_req_header("user-agent", agent)
        |> log_in_user(user, opts)
        |> mount_athanor("/api-keys")

      name = "app-key-#{System.unique_integer([:positive])}"
      render_submit(view, "create", %{"name" => name})
      {view, name}
    end

    defp agent(product),
      do:
        "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) " <>
          "#{product}Chrome/156.0.8078.129 Safari/537.36"

    test "an app too old to show a confirmation is told to update and offered no window, " <>
           "and its device's answer is taken as any is",
         %{user: user, local: local} do
      {view, name} = key_asked(user, agent("CYFR/0.6.0-alpha.9 "))

      told = fn ->
        refute_push_event(view, "system_layer:confirm_here", %{})
        refute has_element?(view, ~s([data-test="confirm-device"]))
        refute has_element?(view, ~s([data-test="confirm-passkey"]))
        assert has_element?(view, ~s([data-test="prompt-dismiss"]), "Cancel")

        assert view
               |> element(~s([data-test="confirmation-status"]))
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.text()
               |> String.split()
               |> Enum.join(" ") ==
                 "This CYFR app is older than this CYFR and cannot confirm this change. " <>
                   "To update it, choose Update CYFR in the menu at the app's lower " <>
                   "left, then do this again. Or do it in a browser signed in to this CYFR, " <>
                   "where your passkey confirms it."
      end

      told.()

      # Asked again while it waits, the same card, and no window.
      render_submit(view, "create", %{"name" => name})
      told.()

      # What the app calls itself decides nothing: its device's answer to
      # the record's own request confirms it, and the page makes the key.
      assert {:ok, [%{ref: ref, operation: "key.create"}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(local), local.user_id)

      %{ctx: device, key: key} = Sanctum.Test.Devices.paired!(user.user_id)
      Sanctum.TestContext.account!(user.user_id, device: elem(key, 0))

      confirmation = fn action, args ->
        Sanctum.Providers.Confirmation.handle(
          device,
          Map.merge(args, %{"action" => action, "ref" => ref})
        )
      end

      {:ok, %{request: encoded}} = confirmation.("request", %{})
      {:ok, request} = Prima.SignIn.decode(encoded)

      answer =
        request |> Sanctum.Test.Devices.answer(key) |> Prima.SignIn.DeviceAnswer.encode()

      assert {:ok, %{state: "confirmed"}} = confirmation.("confirm", %{"answer" => answer})

      wait_until(
        fn -> :sys.get_state(view.pid).socket.assigns.new_key != nil end,
        2_000,
        "the minted key"
      )

      assert Enum.count(api_keys(local), &(&1.name == name)) == 1
      Cyfr.Test.Sandbox.end_views()
    end

    test "an older app's first render with a pending confirmation offers only the update" do
      user = test_user()
      older_agent = agent("CYFR/0.6.0-alpha.9 ")
      {_asking, _name} = key_asked(user, older_agent)

      conn =
        Phoenix.ConnTest.build_conn()
        |> Plug.Conn.put_req_header("user-agent", older_agent)
        |> log_in_user(user, provider: "unlock")

      {:ok, view, first_html} = live(conn, athanor_path("/api-keys"))

      first = LazyHTML.from_document(first_html)
      drawn = &(first |> LazyHTML.query(~s([data-test="#{&1}"])) |> LazyHTML.text())

      assert drawn.("confirmation-status") =~ "older than this CYFR"
      assert drawn.("confirm-device") == ""
      refute_push_event(view, "system_layer:confirm_here", %{})
      Cyfr.Test.Sandbox.end_views()
    end

    test "an app that can show a confirmation, one of this CYFR's own release, " <>
           "and one of no release, open the device's window" do
      for product <- [
            "CYFR/#{Prima.Confirmation.first_app()} ",
            "CYFR/#{Prima.Version.current()} ",
            "CYFR/0.0.0-ci ",
            ""
          ] do
        {view, _name} = key_asked(test_user(), agent(product))
        assert_push_event(view, "system_layer:confirm_here", %{url: url})
        assert url =~ "http://127.0.0.1:7340/confirm?ref=cnr_"
        refute has_element?(view, ~s([data-test="confirmation-status"])), product
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a browser is offered its passkey, whatever it calls itself" do
      for product <- ["", "CYFR/0.6.0-alpha.9 "] do
        {view, _name} = key_asked(test_user(), agent(product), [])
        assert has_element?(view, ~s([data-test="confirm-passkey"])), product

        refute has_element?(
                 view,
                 ~s([data-test="confirmation-status"]),
                 "older than this CYFR"
               )
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a webhook the page asked for is made once its confirmation is proven",
         %{conn: conn, local: local} do
      wasm = Cyfr.Test.Guests.wasm(:reagent)

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          wasm,
          %{
            name: "hook-layer-target",
            version: "0.1.0",
            description: "webhook target"
          },
          unit_files: @wit
        )

      ref = "r:local.hook-layer-target"
      {view, _html} = mount_athanor(conn, "/webhooks")
      name = "hook-layer-#{System.unique_integer([:positive])}"

      render_click(view, "toggle_create")

      render_submit(view, "submit", %{
        "name" => name,
        "target_ref" => ref,
        "accept_replays" => "on",
        "function" => "api#run",
        "args_template" => "{}"
      })

      render(view)

      # The create asks straight for the webhook's own confirmation, and,
      # proven, the hook hands the page its repeat, which makes the webhook.
      assert {:ok, [%{ref: confirmation, operation: "webhook.create"}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(local), local.user_id)

      assert {:error, :not_found} = Sanctum.Webhook.get(local, name)
      Sanctum.TestContext.prove!(local, confirmation)

      wait_until(
        fn -> match?({:ok, _}, Sanctum.Webhook.get(local, name)) end,
        2_000,
        "the webhook"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    defp api_keys(local) do
      {:ok, keys} = Sanctum.ApiKey.list(local)
      keys
    end
  end

  # ---------------------------------------------------------------------------
  # A page whose connection was lost
  # ---------------------------------------------------------------------------

  describe "a page that lost its connection while its change waits" do
    # A phone drops the page behind the passkey's tab, and takes it up again
    # as another process once that tab closes. The page is the same by what
    # it joins with, which `CyfrWeb.LiveSerializer` makes of its secret.
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      ctx = person_context(user, seated_athanor())
      # Not a wait of these tests, which end or bring back each page: the
      # time a page still away has.
      Prima.Test.Env.put_app_env(:cyfr, :asker_comes_back_ms, 60_000)
      %{conn: conn, ctx: ctx}
    end

    defp page!(conn, page, path) do
      {view, _html} =
        conn
        |> Phoenix.LiveViewTest.put_connect_params(%{"page_secret" => page})
        |> mount_athanor(path)

      view
    end

    defp ends!(view, how) do
      Process.flag(:trap_exit, true)
      watched = Process.monitor(view.pid)
      GenServer.stop(view.pid, {:shutdown, how})
      assert_receive {:DOWN, ^watched, :process, _, _}, 2_000
    end

    defp key_asked_on!(view) do
      name = "away-key-#{System.unique_integer([:positive])}"
      render_submit(view, "create", %{"name" => name})
      name
    end

    defp asked_ref!(ctx) do
      {:ok, [%{ref: ref}]} =
        Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)

      ref
    end

    defp record!(ctx, ref) do
      {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), ref)
      row.state
    end

    defp keys_named(ctx, name) do
      {:ok, keys} = Sanctum.ApiKey.list(ctx)
      Enum.count(keys, &(&1.name == name))
    end

    @nothing_changed "was closed or lost its connection. Ask for it again."

    test "confirmed while it was away, it makes the change as it comes back, once, and no " <>
           "other page takes it for gone",
         %{conn: conn, ctx: ctx} do
      other = page!(conn, "page-b", "/webhooks")
      asking = page!(conn, "page-a", "/api-keys")
      name = key_asked_on!(asking)
      ref = asked_ref!(ctx)

      ends!(asking, :closed)
      Sanctum.TestContext.prove!(ctx, ref)
      render(other)
      assert record!(ctx, ref) == "confirmed"

      back = page!(conn, "page-a", "/api-keys")

      wait_until(fn -> keys_named(ctx, name) == 1 end, 2_000, "the key made by the page back")
      assert :sys.get_state(back.pid).socket.assigns.new_key
      assert record!(ctx, ref) == "consumed"
      refute render(other) =~ @nothing_changed
      end_views()
    end

    test "back before the confirmation, its card stands as it was left, and the change is made " <>
           "once confirmed",
         %{conn: conn, ctx: ctx} do
      asking = page!(conn, "page-a", "/api-keys")
      name = key_asked_on!(asking)
      ref = asked_ref!(ctx)
      ends!(asking, :closed)

      back = page!(conn, "page-a", "/api-keys")

      wait_until(
        fn -> has_element?(back, ~s([data-ref="#{ref}"][data-own="true"])) end,
        2_000,
        "the card its own again"
      )

      assert keys_named(ctx, name) == 0
      Sanctum.TestContext.prove!(ctx, ref)
      wait_until(fn -> keys_named(ctx, name) == 1 end, 2_000, "the key made")
      end_views()
    end

    # The lost connection is noticed late: the page is back while its old
    # process still lives, which nothing is taken from.
    test "back while its old process lives, it is handed the change once that process is gone",
         %{conn: conn, ctx: ctx} do
      old = page!(conn, "page-a", "/api-keys")
      name = key_asked_on!(old)
      ref = asked_ref!(ctx)
      back = page!(conn, "page-a", "/api-keys")
      render(back)
      refute has_element?(back, ~s([data-ref="#{ref}"][data-own="true"]))
      assert has_element?(old, ~s([data-ref="#{ref}"][data-own="true"]))

      ends!(old, :closed)
      own? = fn -> has_element?(back, ~s([data-ref="#{ref}"][data-own="true"])) end
      wait_until(own?, 2_000, "the card its own again")
      Sanctum.TestContext.prove!(ctx, ref)
      wait_until(fn -> keys_named(ctx, name) == 1 end, 2_000, "the key made")
      assert :sys.get_state(back.pid).socket.assigns.new_key
      end_views()
    end

    test "confirmed while the page that asked stands, the change is that page's, whatever " <>
           "joined as it",
         %{conn: conn, ctx: ctx} do
      asking = page!(conn, "page-a", "/api-keys")
      name = key_asked_on!(asking)
      second = page!(conn, "page-a", "/api-keys")
      Sanctum.TestContext.prove!(ctx, asked_ref!(ctx))

      wait_until(fn -> keys_named(ctx, name) == 1 end, 2_000, "the key made")
      new_key = &:sys.get_state(&1.pid).socket.assigns.new_key
      wait_until(fn -> new_key.(asking) != nil end, 2_000, "it shown where it was asked")
      refute new_key.(second)
      end_views()
    end

    # What a page is known by is its person's and their athanor's: the same
    # page of another is not it.
    test "neither another person nor another athanor is handed its change",
         %{conn: conn, ctx: ctx} do
      asking = page!(conn, "page-a", "/api-keys")
      _name = key_asked_on!(asking)
      id = PrismWeb.SystemLayer.Prompt.confirmation_id(asked_ref!(ctx))
      view = :sys.get_state(asking.pid).socket.view
      ends!(asking, :closed)
      Process.put({PrismWeb.SystemLayer.Hook, :page_mark}, "page-a")

      handed = fn context ->
        %Phoenix.LiveView.Socket{view: view}
        |> Phoenix.Component.assign(:context, context)
        |> PrismWeb.SystemLayer.returned()
        |> then(&Map.keys(&1.assigns[:system_layer_asks] || %{}))
      end

      assert handed.(%{ctx | user_id: test_user().user_id}) == []
      assert handed.(%{ctx | athanor_id: "ath_another"}) == []
      assert handed.(ctx) == [id]
      end_views()
    end

    # The form that held a typed secret is gone with its page's process, so
    # its change waits for nobody: the page is told as soon as it is back.
    test "a change that carries a typed secret is never handed to the page that comes back, " <>
           "which is told what is so",
         %{conn: conn, ctx: ctx} do
      asking = page!(conn, "page-a", "/vault")
      told_and_unmade!(conn, ctx, asking, typed_on!(asking))
    end

    defp typed_on!(asking) do
      name = "typed-#{System.unique_integer([:positive])}"
      render_click(asking, "show_add", %{"mode" => "fields"})

      render_submit(
        asking,
        "create",
        Map.merge(
          %{
            "form" => "create",
            "kind" => "api_key",
            "name" => name,
            "destination_hosts" => "api.example.com"
          },
          sent_secrets(asking, %{"value" => "sk-typed"})
        )
      )

      name
    end

    # The server may hold a lost connection open for a minute: a secret typed
    # there and confirmed meanwhile is made by nobody.
    for back <- [:before, :after] do
      test "one confirmed before its lost connection is noticed is told of once it is, by a page " <>
             "back #{back} the confirmation",
           %{conn: conn, ctx: ctx} do
        Prima.Test.Env.put_app_env(:cyfr, :asker_comes_back_ms, 50)
        asking = page!(conn, "page-a", "/vault")
        name = typed_on!(asking)
        ref = asked_ref!(ctx)
        early = if unquote(back) == :before, do: page!(conn, "page-a", "/vault")
        Sanctum.TestContext.prove!(ctx, ref)
        back = early || page!(conn, "page-a", "/vault")

        # sleep-ok: several looks pass while the old connection stands, and change nothing
        Process.sleep(250)
        refute render(back) =~ @nothing_changed
        assert record!(ctx, ref) == "confirmed"

        ends!(asking, :closed)
        wait_until(fn -> render(back) =~ @nothing_changed end, 2_000, "the page saying so")
        assert record!(ctx, ref) == "cancelled"
        {:ok, entries} = Sanctum.Vault.list(ctx)
        refute Enum.any?(entries, &(&1.name == name))
        end_views()
      end
    end

    test "nor is one typed into the layer's own card", %{conn: conn, ctx: ctx} do
      asking = page!(conn, "page-a", "/vault")
      name = "typed-#{System.unique_integer([:positive])}"
      send_layer(asking, credential("c1", name))

      asking
      |> layer()
      |> render_submit(
        "enter_credential",
        Map.merge(
          %{"prompt_id" => "c1", "destination_hosts" => "api.example.com"},
          sent_secrets(asking, %{"secret" => "sk-typed"})
        )
      )

      told_and_unmade!(conn, ctx, asking, name)
    end

    # The page dropped, back, and its change confirmed after: the sentence,
    # and nothing in the vault.
    defp told_and_unmade!(conn, ctx, asking, name) do
      ref = asked_ref!(ctx)
      ends!(asking, :closed)
      back = page!(conn, "page-a", "/vault")
      Sanctum.TestContext.prove!(ctx, ref)

      wait_until(fn -> render(back) =~ @nothing_changed end, 2_000, "the page saying so")
      assert record!(ctx, ref) == "cancelled"
      {:ok, entries} = Sanctum.Vault.list(ctx)
      refute Enum.any?(entries, &(&1.name == name))
      end_views()
    end

    test "another page of the person never takes its change", %{conn: conn, ctx: ctx} do
      asking = page!(conn, "page-a", "/api-keys")
      name = key_asked_on!(asking)
      ref = asked_ref!(ctx)
      ends!(asking, :closed)
      Sanctum.TestContext.prove!(ctx, ref)

      another = page!(conn, "page-b", "/api-keys")
      render(another)
      assert keys_named(ctx, name) == 0
      assert record!(ctx, ref) == "confirmed"
      end_views()
    end

    test "not back in its time, it is gone: the record is cancelled and the person is told where " <>
           "they are",
         %{conn: conn, ctx: ctx} do
      Prima.Test.Env.put_app_env(:cyfr, :asker_comes_back_ms, 100)
      other = page!(conn, "page-b", "/webhooks")
      asking = page!(conn, "page-a", "/api-keys")
      name = key_asked_on!(asking)
      ref = asked_ref!(ctx)
      ends!(asking, :closed)
      Sanctum.TestContext.prove!(ctx, ref)

      wait_until(fn -> render(other) =~ @nothing_changed end, 2_000, "the other page saying so")
      assert record!(ctx, ref) == "cancelled"

      # Back after all, it finds its change over and makes nothing.
      back = page!(conn, "page-a", "/api-keys")
      render(back)
      assert keys_named(ctx, name) == 0
      end_views()
    end

    # A press to another page is no lost connection. The sentence is the one
    # word the person gets, so it is drawn though they had put the card away.
    test "left for another page, it is told of there, in front, though its card was put away",
         %{conn: conn, ctx: ctx} do
      asking = page!(conn, "page-a", "/api-keys")
      _name = key_asked_on!(asking)
      ref = asked_ref!(ctx)
      ends!(asking, :left)

      now = page!(conn, "page-a", "/webhooks")
      wait_until(fn -> has_element?(now, ~s([data-ref="#{ref}"])) end, 2_000, "its card")
      now |> element(~s([data-test="prompt-close"])) |> render_click()
      refute has_element?(now, ~s([data-ref="#{ref}"]))

      Sanctum.TestContext.prove!(ctx, ref)
      wait_until(fn -> render(now) =~ @nothing_changed end, 2_000, "the page saying so")
      assert record!(ctx, ref) == "cancelled"
      end_views()
    end

    # The sheet's change is the layer's own, which comes back with its page.
    test "a share its sheet asked for is made as the page comes back, and said",
         %{conn: conn, ctx: ctx} do
      entry = Arca.Test.Shares.entry!(Context.actor(ctx))
      asking = page!(conn, "page-a", "/api-keys")

      PrismWeb.SystemLayer.Share.prompt(%{id: entry.id, name: "market key"}, [])
      |> then(&send_layer(asking, &1))

      asking
      |> form("#system-layer-share", %{"audience" => "everyone"})
      |> render_submit()

      ref = asked_ref!(ctx)
      ends!(asking, :closed)
      Sanctum.TestContext.prove!(ctx, ref)

      back = page!(conn, "page-a", "/api-keys")
      wait_until(fn -> render(back) =~ "Shared." end, 2_000, "the share said")
      assert {:ok, [%{audience: "everyone"}]} = Sanctum.Shares.list(ctx)
      end_views()
    end

    defp send_layer(view, prompt) do
      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: PrismWeb.SystemLayer.layer_id(),
        prompt: prompt
      )

      render(view)
    end
  end

  # ---------------------------------------------------------------------------
  # A prompt's description
  # ---------------------------------------------------------------------------

  describe "a prompt's description" do
    setup :signed_in

    defp request_prompt(id) do
      {:ok, preview} =
        Prima.Confirmation.Preview.new(
          home: "https://cyfr.example",
          athanor: "home",
          operation: "schedule.update",
          details: %{"schedule_id" => "sch_1", "name" => "renamed"}
        )

      %{
        id: id,
        kind: :request,
        action: :approval,
        subject: %{
          operation: "schedule.update",
          args: %{"schedule_id" => "sch_1", "name" => "renamed"},
          preview: Prima.Confirmation.Preview.encode(preview),
          asker: %{name: "Planner", ref: "t:local.planner"},
          request: Prima.UUID7.request_id(),
          frame_thread: :unbound,
          frame_ref: %{publisher: "local", name: "planner", version: "1.0.0"},
          bound: [],
          described: %{},
          sentence: nil
        }
      }
    end

    # The text of the open prompt's description, the element the dialog's
    # `aria-describedby` names, as assistive technology reads it.
    defp described(view) do
      view
      |> element("#system-layer-description")
      |> render()
      |> String.replace(~r/<[^>]+>/, " ")
      |> String.split()
      |> Enum.join(" ")
    end

    # One prompt of every kind the layer draws, with the words its own
    # description begins with.
    defp every_kind do
      secret = "cnf_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      {:ok, confirmation} =
        Prompt.confirmation(
          %{
            ref: Prima.Confirmation.ref(secret),
            operation: "key.create",
            expires_at: DateTime.add(DateTime.utc_now(), 300)
          },
          false
        )

      {:ok, question} =
        Prompt.question(%{
          ref: "q_kinds",
          state: "open",
          entries: [],
          preview: %{
            "publisher" => "local",
            "name" => "tables",
            "release_digest" => "sha256:" <> String.duplicate("0", 64),
            "line" => "ask delete_table",
            "title" => "delete a table",
            "summary" => "Drop the table users",
            "operation" => "DROP TABLE users;",
            "caller" => "person",
            "deadline" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 300)),
            "masked" => false,
            "visitor" => nil,
            "shared" => false
          }
        })

      {:ok, schedule_answer} =
        Prompt.schedule_answer(%{
          answer_id: "occ_kinds",
          schedule_id: "sch_kinds",
          name: "Checks",
          due_at: DateTime.to_iso8601(DateTime.utc_now()),
          ran_at: DateTime.to_iso8601(DateTime.utc_now()),
          ended: "answer",
          text: "red on main"
        })

      %{
        schedule_answer: {schedule_answer, nil},
        credential_entry:
          {credential("k-credential", "probe"), "The value goes straight to your vault"},
        share:
          {%{
             id: "k-share",
             kind: :share,
             action: :credential_sharing,
             subject: %{entry_id: "vlt_k", name: "probe", threads: []}
           },
           "Offer this key to everyone on this CYFR or to one of your threads. They allow it " <>
             "to what they run, and confirming it here is a fresh confirmation."},
        request: {request_prompt("k-request"), "Nothing runs until you approve."},
        # A confirmation's sentence is its operation's declared one.
        confirmation: {confirmation, "Whoever holds it acts as you, within its scope"},
        # A question's card says what it asks in its heading alone.
        question: {question, nil},
        # A page's yes or no says the page's own sentence.
        ask: {page_ask(self()), "The file is removed for everyone in this athanor."}
      }
    end

    test "a request prompt names exactly its call, CYFR's preview of it, the frame that asked and its thread and tincture" do
      valid = request_prompt("r-1")
      assert {:ok, ^valid} = Prompt.validate(valid)

      for {why, broken} <- [
            {"another action", %{valid | action: :grant}},
            {"the operation named a second time",
             put_in(valid.subject[:tool], "schedule/update")},
            {"an operation in the slash spelling",
             put_in(valid.subject.operation, "schedule/update")},
            {"an outside server's tool", put_in(valid.subject.operation, "srv:update")},
            {"a name that does not parse", put_in(valid.subject.operation, "schedule.update.x")},
            {"a preview of another operation",
             put_in(valid.subject.preview["operation"], "schedule.delete")},
            {"a preview that is not one", put_in(valid.subject.preview, %{"operation" => "x"})},
            {"an asker without its reference", put_in(valid.subject.asker, %{name: "Planner"})},
            {"an asker naming a reagent", put_in(valid.subject.asker.ref, "r:local.markets")},
            {"a field of its own", put_in(valid.subject[:label], "Rename it")},
            {"no request", %{valid | subject: Map.delete(valid.subject, :request)}},
            {"a request that is no request id", put_in(valid.subject.request, "sch_1")},
            {"no frame",
             %{valid | subject: Map.drop(valid.subject, [:frame_thread, :frame_ref])}},
            {"a frame's thread without its tincture",
             %{valid | subject: Map.delete(valid.subject, :frame_ref)}},
            {"a frame's tincture without its thread",
             %{valid | subject: Map.delete(valid.subject, :frame_thread)}},
            {"a frame's thread that is none", put_in(valid.subject.frame_thread, nil)}
          ] do
        assert Prompt.validate(broken) == {:error, :invalid_prompt}, why
      end
    end

    test "a credential prompt a frame raised names exactly the frame that asked" do
      asker = %{name: "Planner", ref: "t:local.planner"}

      valid = %{
        id: "c-1",
        kind: :credential_entry,
        action: :credential_entry,
        subject: %{name: "market key", asker: asker}
      }

      assert {:ok, %{subject: %{asker: ^asker}}} = Prompt.validate(valid)

      for {why, broken} <- [
            {"an asker without its reference", put_in(valid.subject.asker, %{name: "Planner"})},
            {"an asker naming a reagent", put_in(valid.subject.asker.ref, "r:local.markets")},
            {"an asker with no name", put_in(valid.subject.asker.name, "")},
            {"an asker's name past 128 characters",
             put_in(valid.subject.asker.name, String.duplicate("a", 129))},
            {"an asker with a field of its own", put_in(valid.subject.asker[:label], "Planner")},
            {"an asker that is no map", put_in(valid.subject.asker, "Planner")}
          ] do
        assert Prompt.validate(broken) == {:error, :invalid_prompt}, why
      end
    end

    test "a question card's entry says, each as a boolean, whether it is allowed, suggested " <>
           "and the one its run named" do
      question = fn entry ->
        Prompt.question(%{
          ref: "q_entry",
          state: "open",
          entries: [entry],
          preview: %{
            "publisher" => "local",
            "name" => "mailer",
            "line" => "credential key api.example.com",
            "title" => "credential",
            "summary" => "",
            "operation" => "GET https://api.example.com/",
            "caller" => "person",
            "deadline" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 300)),
            "masked" => false,
            "visitor" => nil,
            "shared" => false
          }
        })
      end

      valid = %{
        name: "first",
        vault_entry_id: "vlt_first",
        allowed: false,
        suggested: true,
        named: true
      }

      assert {:ok, %{subject: %{entries: [^valid]}}} = question.(valid)

      for field <- [:allowed, :suggested, :named],
          {why, broken} <- [
            {"not a boolean", Map.put(valid, field, "true")},
            {"missing", Map.delete(valid, field)}
          ] do
        assert question.(broken) == {:error, :invalid_prompt}, "#{field} #{why}"
      end
    end

    test "a request's card draws who said each line apart from its words, so a break or a name " <>
           "written in them never passes for the next speaker",
         %{view: view} do
      drawn = fn id, lines ->
        prompt =
          id
          |> request_prompt()
          |> put_in([:subject, :operation], "thread.aloud")
          |> put_in([:subject, :preview, "operation"], "thread.aloud")
          |> put_in([:subject, :preview, "details"], %{})
          |> put_in([:subject, :args], %{})
          |> put_in([:subject, :described], %{"lines" => lines, "chat" => "Trip"})

        prompt(view, prompt)
        assert open_prompt(view) == id
        said = lines_of(view, ~s{#system-layer dd:has([data-test="said-by"])})
        view |> element(~s(#system-layer [data-test="prompt-close"])) |> render_click()
        said
      end

      assert drawn.("k-one", [{:said, "Alice", "one\nAqua: two"}, {:said, "Alice", "three"}]) ==
               ["Alice", "one\nAqua: two", "Alice", "three"]

      assert drawn.("k-two", [{:said, "Alice", "one"}, {:said, "Aqua", "two\nAlice: three"}]) ==
               ["Alice", "one", "Aqua", "two\nAlice: three"]
    end

    test "every prompt kind's description begins with the prompt's own text", %{view: view} do
      prompts = every_kind()
      assert Enum.sort(Map.keys(prompts)) == Enum.sort(Prompt.kinds())

      for {kind, {prompt, opening}} <- prompts do
        prompt(view, prompt)
        assert open_prompt(view) == prompt.id, inspect(kind)

        if opening do
          text = described(view)
          assert String.starts_with?(text, opening), "#{kind}: #{text}"
        else
          refute has_element?(view, "#system-layer-description"), inspect(kind)
          refute render(view) =~ "aria-describedby=\"system-layer-description\"", inspect(kind)
        end

        # Every card draws the × in its header, named for what it does, and
        # its no on its footer's left; here each is closed by its ×, which
        # puts away what still waits.
        away =
          case kind do
            :schedule_answer -> "Put away, and read it later"
            kind when kind in [:confirmation, :question, :request] -> "Put away, and decide later"
            _kind -> "Close"
          end

        assert has_element?(
                 view,
                 ~s([data-test="prompt-close"][aria-label="#{away}"][title="#{away}"])
               ),
               inspect(kind)

        assert has_element?(view, ~s([data-test="prompt-dismiss"], [data-test="request-refuse"])),
               inspect(kind)

        view |> element(~s([data-test="prompt-close"])) |> render_click()
        assert open_prompt(view) == nil, inspect(kind)
      end
    end
  end

  describe "a page's yes or no" do
    setup :signed_in

    test "the card says the page's words and asks no passkey, and its act sends the page exactly the event it named",
         %{view: view} do
      prompt = page_ask(view.pid)
      prompt(view, prompt)

      assert open_prompt(view) == prompt.id
      assert has_element?(view, ~s(#system-layer [data-kind="ask"]))
      assert has_element?(view, "#system-layer-title", "Delete notes/q3-plan.md?")

      assert has_element?(
               view,
               "#system-layer-description",
               "The file is removed for everyone in this athanor."
             )

      assert has_element?(view, ~s([data-test="prompt-dismiss"]), "Cancel")
      assert has_element?(view, ~s([data-test="ask-act"]), "Delete file")
      refute has_element?(view, ~s([data-test="confirm-passkey"]))
      refute has_element?(view, ~s([data-standing="none"]))
      # Its buttons hold as every card's do (`state.js`), named by what it offers.
      assert has_element?(view, ~s(#system-layer[data-acts="Cancel|ask|"]))
      # What its act sends back is the layer's alone: nothing of it is drawn.
      refute render(view) =~ ~s(phx-click="delete")

      view |> element(~s([data-test="ask-act"])) |> render_click()
      assert_receive {:host, {:system_layer_ask, "delete", %{"path" => "notes/q3-plan.md"}}}
      id = prompt.id
      assert_receive {:host, {:system_layer, ^id, :confirmed}}
      assert open_prompt(view) == nil
    end

    test "Cancel and × close it, and send the page nothing", %{view: view} do
      for close <- ["prompt-dismiss", "prompt-close"] do
        prompt = page_ask(view.pid)
        prompt(view, prompt)
        view |> element(~s([data-test="#{close}"])) |> render_click()
        assert open_prompt(view) == nil, close
        refute_received {:host, {:system_layer_ask, _event, _params}}, close
      end
    end

    test "a forged answer runs only the act the shown card named", %{view: view} do
      shown = page_ask(view.pid)

      behind =
        page_ask(view.pid, %{
          title: "Revoke the API key ci?",
          label: "Revoke key",
          event: "revoke",
          params: %{"id" => "ci"}
        })

      prompt(view, shown)
      prompt(view, behind)
      assert open_prompt(view) == shown.id

      # A card no layer holds, and one waiting behind the shown one: nothing runs.
      render_click(layer(view), "confirm", %{"id" => "ask-forged"})
      render_click(layer(view), "confirm", %{"id" => behind.id})
      refute_received {:host, {:system_layer_ask, _event, _params}}
      assert open_prompt(view) == shown.id

      # The shown card's answer naming another event and another row runs
      # the card's own act, once.
      render_click(layer(view), "confirm", %{
        "id" => shown.id,
        "event" => "revoke",
        "params" => %{"id" => "ci"},
        "path" => "/"
      })

      assert_receive {:host, {:system_layer_ask, "delete", %{"path" => "notes/q3-plan.md"}}}
      refute_received {:host, {:system_layer_ask, _event, _params}}
      assert open_prompt(view) == behind.id
    end

    test "an ask is answered in the socket that asked it and in no other", %{conn: conn} do
      conn = log_in_user(conn, test_user())
      session = view_session(%{"athanor_id" => seated_athanor().id, "test" => self()})
      {:ok, asking, _html} = live_isolated(conn, Host, session: session)
      {:ok, other, _html} = live_isolated(conn, Host, session: session)

      prompt = page_ask(asking.pid)
      prompt(asking, prompt)
      assert open_prompt(asking) == prompt.id
      assert open_prompt(other) == nil

      # The other tab answering the asking tab's card runs nothing.
      render_click(layer(other), "confirm", %{"id" => prompt.id})
      refute_received {:host, {:system_layer_ask, _event, _params}}
      assert open_prompt(asking) == prompt.id

      asking |> element(~s([data-test="ask-act"])) |> render_click()
      assert_receive {:host, {:system_layer_ask, "delete", %{"path" => "notes/q3-plan.md"}}}
    end

    test "an ask with no words, no event or no page to answer is malformed" do
      valid = page_ask(self())
      assert {:ok, ^valid} = Prompt.validate(valid)

      for {why, broken} <- [
            {"no label", put_in(valid.subject.label, "")},
            {"no title", update_in(valid.subject, &Map.delete(&1, :title))},
            {"an event that is no name", put_in(valid.subject.event, :delete)},
            {"params keyed by atoms", put_in(valid.subject.params, %{path: "a"})},
            {"no page to answer", put_in(valid.subject.to, "a page")},
            {"an action", %{valid | action: :approval}},
            {"a key more", put_in(valid, [:subject, :url], "/files")}
          ] do
        assert Prompt.validate(broken) == {:error, :invalid_prompt}, why
      end
    end
  end

  # A page's yes or no as a page raises it (`PrismWeb.SystemLayer.ask/3`),
  # answered to `to`.
  defp page_ask(to, words \\ %{}) do
    {:ok, prompt} =
      Prompt.ask(
        Map.merge(
          %{
            title: "Delete notes/q3-plan.md?",
            sentence: "The file is removed for everyone in this athanor.",
            label: "Delete file",
            event: "delete",
            params: %{"path" => "notes/q3-plan.md"}
          },
          words
        ),
        to
      )

    prompt
  end
end
