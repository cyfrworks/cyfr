# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ConnCase do
  @moduledoc """
  Test case for the Prism (LiveView) surface.

  Starts the SQL sandbox (`Cyfr.Test.Sandbox`: shared for sync tests, so
  LiveView processes and supervised tasks can hit the repo), imports
  `Phoenix.LiveViewTest`, and provides helpers to sign a test user in the
  way the browser does — a `Sanctum.Session` row, a claimed personal
  namespace, their own athanor — and mount authenticated LiveViews.
  """

  use ExUnit.CaseTemplate

  # The Plug session key that carries the Sanctum session token — the one
  # the auth callback writes on the one endpoint.
  @session_key "sanctum_session_token"

  using do
    quote do
      @endpoint CyfrWeb.Endpoint

      use PrismWeb, :verified_routes

      import Plug.Conn
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      import PrismWeb.ConnCase
    end
  end

  # The case's conn comes in by the loopback listener, as a request on the
  # server's own machine does (`CyfrWeb.Ingress`): a LiveView mounted on it,
  # isolated or routed, reads that listener's tag from its connect info.
  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, conn: Sanctum.ClientIp.put_ingress(Phoenix.ConnTest.build_conn(), :loopback)}
  end

  @doc """
  Make `athanor_id` an athanor a turn can run in: the shipped tree and the
  reagents the soul runs on (its brain `r:local.openai`, and the files and
  http reagents), laid in a seed of the test's own
  (`Cyfr.Test.SeedBundle.lay!/1`), copied in and indexed, as a fill
  leaves them, and a key entered for the openai reagent, which its runs
  unseal when they attach.
  `user_id` is the athanor's person. The context it answers is that
  person in Prism, so its origin is `interactive`, as a turn sent from
  the console is.
  """
  def ready_athanor!(athanor_id, user_id) do
    Cyfr.Test.SeedBundle.lay!(~w(openai files http))
    ctx = %{Sanctum.TestContext.local(:prism) | user_id: user_id, athanor_id: athanor_id}
    :ok = Sanctum.TestContext.shipped!(athanor_id)
    # A sign-in before the bundle was laid (`log_in_user/3`) copied in the
    # suite's own seed, whose Aqua runs on no crew member; the athanor
    # takes the bundle's, which runs on one (`Cyfr.Test.SeedBundle.seat!/2`).
    :ok =
      Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())

    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)

    Sanctum.TestContext.key!(ctx, "r:local.openai", %{
      "OPENAI_API_KEY" => "sk-test"
    })

    ctx
  end

  @doc """
  Dispatch this test's runs to the scripted worker service, scripting the
  bundled openai reagent, the soul's brain: starting it puts its endpoint ahead of the
  configured worker services, which are restored on exit. Answers the
  scripted worker service's pid.
  """
  def script_model!(items \\ []) do
    previous = Application.get_env(:cyfr, :locus_runtime_workers)

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:cyfr, :locus_runtime_workers, previous)
    end)

    ExUnit.Callbacks.start_supervised!(
      {Cyfr.Test.ScriptedWorker, ref: "r:local.openai", script: items}
    )
  end

  @doc "A chat reply in `Prima.Model`'s grammar with `text` alone."
  def model_reply(text) do
    %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }
  end

  @doc "A chat reply in `Prima.Model`'s grammar with one tool call."
  def model_call(id, name, args) do
    %{
      "content" => [%{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}],
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }
  end

  @chat "model:chat/chat@1.0.0#chat"

  @doc """
  The chat requests the scripted model answered, oldest first: each
  `model:chat`'s `request` in its JSON form.
  """
  def model_requests do
    for %{input: %{"function" => @chat, "args" => %{"request" => request}}} <-
          Cyfr.Test.ScriptedWorker.calls(),
        do: request
  end

  @doc """
  The text of every block of every message of a chat request: a text
  block's text and a tool result's content.
  """
  def request_text(request) do
    request["messages"]
    |> Enum.flat_map(& &1["content"])
    |> Enum.map(&(&1["text"] || get_in(&1, ["tool-result", "content"]) || ""))
    |> Enum.join("\n")
  end

  @doc "The Plug session key the harness writes the Sanctum session token under."
  def session_key, do: @session_key

  @doc """
  A distinct test person: `user_id` is their own id (the person is made
  here, `Sanctum.Test.People.linked/1`), `identity` the sign-in method's key
  linked to them,
  plus an email and a personal namespace slug. Every call yields a new
  person.
  """
  def test_user(attrs \\ %{}) do
    n = System.unique_integer([:positive])
    attrs = Map.new(attrs)
    identity = Map.get(attrs, :identity, "github|https://github.com|#{n}")
    email = Map.get(attrs, :email, "user#{n}@example.com")

    {:ok, row} =
      Sanctum.Test.People.linked(%{
        id: identity,
        provider: "github",
        email: email,
        verified: true,
        name: Map.get(attrs, :name)
      })

    Map.merge(
      %{user_id: row.id, identity: identity, email: email, namespace: "testns#{n}"},
      Map.drop(attrs, [:identity, :name])
    )
  end

  @doc """
  Record a claimed personal namespace for `user` on their users row, the
  way the registry's answer to a handle claim does.
  """
  def record_namespace!(%{user_id: user_id, namespace: slug}) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, row} = Sanctum.Tenancy.Users.get(instance, user_id)
    {:ok, _} = Sanctum.Tenancy.Users.set_namespace(instance, row, slug)
    :ok
  end

  @doc """
  Sign `user` in: claim their namespace (unless `claim: false`), focus them
  on their own athanor (or `opts[:athanor_id]`), create a `Sanctum.Session`
  made at `opts[:address]` (the private address, the loopback listener's,
  by default), and put the token in the Plug session. Returns the conn.

  The athanor is the person's own, as it is in production — no athanor is
  shared, so two signed-in test users are strangers to each other. The
  athanor is remembered for this test process so `athanor_path/2` and
  `mount_athanor/3` name the same one.

  A conn on the loopback listener, the case's own, is admitted for the
  CYFR the person signs in at (`CyfrWeb.ConnCase.admitted/2`), so a view
  the test mounts itself (`live_isolated/3`, past the endpoint and its
  seam) has it as a routed request's view does. One a test put on the
  proxy listener (`CyfrWeb.ConnCase.at/2`) is left to the seam, which
  admits it for the CYFR its host routes to.
  """
  def log_in_user(conn, user, opts \\ []) do
    instance = Keyword.get_lazy(opts, :instance, &Arca.Test.SuiteBoot.instance/0)
    if Keyword.get(opts, :claim, true), do: record_namespace!(user)

    athanor_id = Keyword.get_lazy(opts, :athanor_id, fn -> own_athanor!(instance, user).id end)
    Process.put(:prism_test_athanor_id, athanor_id)

    # The athanor holds what the server ships, as a fill leaves it.
    :ok = Sanctum.TestContext.shipped!(athanor_id)

    ctx =
      Sanctum.Context.build(
        instance: instance,
        user_id: user.user_id,
        email: user.email,
        # `provider: "unlock"` is the CYFR app's own screen
        # (`PrismWeb.DeviceUnlockController.shell?/1`).
        provider: Keyword.get(opts, :provider, "github"),
        namespace: user.namespace,
        athanor_id: athanor_id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} =
      Sanctum.TestContext.create_session(
        ctx,
        Keyword.get_lazy(opts, :address, fn -> Sanctum.private_address(instance) end)
      )

    conn =
      if Sanctum.ClientIp.ingress(conn),
        do: conn,
        else: Sanctum.ClientIp.put_ingress(conn, :loopback)

    conn =
      if Sanctum.ClientIp.ingress(conn) == :loopback,
        do: CyfrWeb.ConnCase.admitted(conn, instance),
        else: conn

    # The cookie names the CYFR that issued it, as sign-in writes it
    # (`CyfrWeb.SessionCookie.put/3`).
    Plug.Test.init_test_session(conn, %{@session_key => session.token, instance: instance.id})
  end

  # The person's own athanor, minted the way admission does: one per owner,
  # slugged from their namespace. Idempotent, so repeated sign-ins in one
  # test reuse it. Signed in on an athanor that is set up, which is what a
  # console test is about; filling one is `Sanctum.Provisioning`'s own suite.
  defp own_athanor!(instance, user) do
    case Sanctum.Tenancy.Athanors.get_by_owner(instance, user.user_id) do
      {:ok, %{provisioned_at: nil} = athanor} ->
        {:ok, provisioned} = Sanctum.TestContext.mark_provisioned(athanor)
        provisioned

      {:ok, athanor} ->
        athanor

      {:error, :not_found} ->
        name = user[:namespace] || user.user_id
        {:ok, slug} = Sanctum.Tenancy.Athanors.person_slug(instance, user[:namespace], name)

        {:ok, athanor} =
          Sanctum.Tenancy.Athanors.create(instance, %{
            name: name,
            slug: slug,
            owner_user_id: user.user_id,
            created_by: user.user_id
          })

        # Signed in on an athanor that is set up, which is what a console
        # test is about; filling one is `Sanctum.Provisioning`'s own suite.
        {:ok, provisioned} = Sanctum.TestContext.mark_provisioned(athanor)
        provisioned
    end
  end

  @doc """
  The athanor `log_in_user/3` focused this test's person on — the athanor the
  page helpers name by default.
  """
  def seated_athanor do
    id =
      Process.get(:prism_test_athanor_id) ||
        raise "no athanor in focus — call log_in_user/3 first, or pass one explicitly"

    {:ok, athanor} = Sanctum.Tenancy.Athanors.get(Arca.Test.SuiteBoot.instance(), id)
    athanor
  end

  @doc """
  The page path for an athanor: `/a/<route>` + `suffix`. Takes an athanor, a
  route string (for a test that names one no one owns), or
  nothing — which is the athanor `log_in_user/3` focused this test's person
  on. The empty suffix is the athanor's desktop (`PrismWeb.DesktopLive`).
  """
  def athanor_path(suffix, athanor \\ nil)

  def athanor_path(suffix, nil), do: athanor_path(suffix, seated_athanor())

  def athanor_path(suffix, route) when is_binary(route), do: PrismWeb.Focus.path(route, suffix)

  def athanor_path(suffix, athanor),
    do: athanor_path(suffix, Sanctum.Tenancy.Athanors.route_slug(athanor))

  @doc """
  `conn` as the browser that shows `view` joins again after that page's
  connection dropped: what the page still drawn names is what the browser
  sends with the join (`assets/js/join_params.js`). The page itself is ended.
  """
  @spec dropped!(Plug.Conn.t(), Phoenix.LiveViewTest.View.t()) :: Plug.Conn.t()
  def dropped!(conn, view) do
    drawn = view |> Phoenix.LiveViewTest.render() |> LazyHTML.from_fragment()
    named = drawn |> LazyHTML.query("[data-signing-in]") |> LazyHTML.attribute("data-signing-in")
    GenServer.stop(view.pid, :normal)
    params = for session <- named, into: %{}, do: {"_signing_in", session}
    Phoenix.LiveViewTest.put_connect_params(conn, params)
  end

  @doc """
  Mount `suffix` under the athanor in focus (the seated one by default); returns
  `{view, html}` where `html` is the settled page — rendered after the
  paint-then-load views' `:load` message has been served.
  """
  defmacro mount_athanor(conn, suffix, athanor \\ nil) do
    quote do
      {:ok, view, _mount_html} =
        live(unquote(conn), PrismWeb.ConnCase.athanor_path(unquote(suffix), unquote(athanor)))

      {view, PrismWeb.ConnCase.settled_render(view)}
    end
  end

  @doc """
  The session of a view a test mounts itself (`live_isolated/3`):
  `session` naming the CYFR the view is rendered for, as every console
  session names it (`CyfrWeb.ContextGuard.view_session/1`), the suite's
  unless `instance` is given.
  """
  @spec view_session(map(), Prima.Instance.t()) :: map()
  def view_session(session \\ %{}, instance \\ Arca.Test.SuiteBoot.instance()),
    do: Map.merge(session, CyfrWeb.ContextGuard.view_session(instance))

  @doc """
  The press of the button `selector` finds as the page draws it now, for a
  test to send later: the event, its values and its component as a browser
  holds them, though the server has drawn the page again since.
  """
  def drawn_press(view, selector) do
    [button] =
      view
      |> Phoenix.LiveViewTest.element(selector)
      |> Phoenix.LiveViewTest.render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attributes()

    button = Map.new(button)
    values = for {"phx-value-" <> name, value} <- button, into: %{}, do: {name, value}

    at =
      case button do
        %{"phx-target" => cid} ->
          Phoenix.LiveViewTest.with_target(view, ~s([data-phx-component="#{cid}"]))

        _page ->
          view
      end

    fn -> Phoenix.LiveViewTest.render_click(at, button["phx-click"], values) end
  end

  @doc """
  `Phoenix.LiveViewTest.form/3` for a form that asks for a secret: each of
  `params` the form takes in a marked control is sent as the console's
  socket sends it, a token for a value held for this page
  (`CyfrWeb.TypedSecrets`), where the test client, which has no
  serializer, would send the value itself. So is a box left as it was
  drawn, with the text it shows. A token opens once, so each submit takes
  a form of its own. An empty value is sent empty.
  """
  def typed_form(view, selector, params) do
    # By its id: the browser sends again the form it is told to, and none
    # when that one is gone.
    [form] =
      view
      |> Phoenix.LiveViewTest.element(selector)
      |> Phoenix.LiveViewTest.render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("form")
      |> LazyHTML.attribute("id")

    again = fn -> view |> typed_form(selector, params) |> Phoenix.LiveViewTest.render_submit() end

    marked =
      view
      |> Phoenix.LiveViewTest.element(selector)
      |> Phoenix.LiveViewTest.render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([name^="typed_secret["]))
      |> Map.new(fn control ->
        [name] = LazyHTML.attribute(control, "name")
        {String.slice(name, 13..-2//1), LazyHTML.text(control)}
      end)

    {typed, rest} = Map.split(params, Map.keys(marked))
    # A box the person leaves as it was drawn is sent with what it shows.
    typed = Map.merge(Map.reject(marked, fn {_field, shown} -> shown == "" end), typed)

    # What the person typed stays in their browser (`resubmitted?/1`).
    Process.put({__MODULE__, :typed, view.id}, {form, again})
    params = if typed == %{}, do: rest, else: Map.merge(rest, sent_secrets(view, typed))
    Phoenix.LiveViewTest.form(view, selector, params)
  end

  @doc """
  A submit of `event` no form on the page makes, by its parameters: `beside`
  as they are and `typed` as the socket sends a marked control's. Kept for
  `resubmitted?/1`, as `typed_form/3` keeps a form.
  """
  def typed_submit(view, event, beside, typed) do
    submit = fn ->
      params = Map.merge(beside, sent_secrets(view, typed))
      Phoenix.LiveViewTest.render_submit(view, event, params)
    end

    Process.put({__MODULE__, :typed, view.id}, {nil, submit})
    submit.()
  end

  @doc """
  What a browser does when the system layer asks for a confirmed form
  again (`system_layer:resubmit`): submit the form of the id it is told,
  as it was last typed (`typed_form/3`), or as it is drawn when another
  was typed last; and nothing when no such form is on the page. Whether it
  submitted one.
  """
  def resubmitted?(%Phoenix.LiveViewTest.View{proxy: {ref, _topic, _socket}} = view) do
    receive do
      {^ref, {:push_event, "system_layer:resubmit", %{form: form}}} ->
        {typed, again} = Process.get({__MODULE__, :typed, view.id})

        cond do
          not Phoenix.LiveViewTest.has_element?(view, "##{form}") ->
            false

          typed in [nil, form] ->
            again.() && true

          true ->
            view |> typed_form("##{form}", %{}) |> Phoenix.LiveViewTest.render_submit() && true
        end
    after
      0 -> false
    end
  end

  @doc "The parameters a submit of the secrets `typed` reaches `view` with, as `typed_form/3` sends them."
  def sent_secrets(%Phoenix.LiveViewTest.View{id: id, proxy: {_ref, _topic, socket}}, typed) do
    tokens =
      Map.new(typed, fn
        {field, ""} -> {field, ""}
        {field, value} -> {field, CyfrWeb.TypedSecrets.hold(socket, "lv:" <> id, value)}
      end)

    %{"typed_secret" => tokens}
  end

  @doc """
  Mount the person's desktop (`PrismWeb.ShellLive`), which no route serves:
  the `:athanor` session's root layout renders it beside every page, so a
  test mounts it on its own, under the session `conn` carries, focused on
  the person's own athanor as the layout's does. Its panel is told the
  screen a browser's page would tell it (`tell_screen!/3`), a desk the person
  looks at, or the `posture` given; nil tells it nothing. Returns
  `{view, html}`, `html` the settled render.
  """
  defmacro mount_desktop(conn, posture \\ "desk") do
    quote do
      {:ok, view, _mount_html} =
        live_isolated(unquote(conn), PrismWeb.ShellLive,
          session: PrismWeb.ConnCase.view_session()
        )

      PrismWeb.ConnCase.tell_screen!(view, unquote(posture))
      {view, PrismWeb.ConnCase.settled_render(view)}
    end
  end

  @doc """
  Tell Aqua's panel of the desktop `view` what the page is to the person,
  as its hook does (`assets/js/aqua_panel/`): its posture, and whether
  their browser shows it. A nil posture is a page that has said nothing.
  """
  def tell_screen!(view, posture, shown \\ true)
  def tell_screen!(_view, nil, _shown), do: :ok

  def tell_screen!(view, posture, shown) do
    Prima.Test.Wait.wait_until(fn ->
      Phoenix.LiveViewTest.render(view)
      Phoenix.LiveViewTest.find_live_child(view, "aqua-panel") != nil
    end)

    view
    |> Phoenix.LiveViewTest.find_live_child("aqua-panel")
    |> Phoenix.LiveViewTest.render_hook("screen", %{"posture" => posture, "shown" => shown})
  end

  @doc """
  The ask card (`PrismWeb.SystemLayer.ask/3`) the layer `layer` of `view`
  shows: its `title`, `sentence` (nil when the card draws none) and act's
  `label`, or nil when it shows none.
  """
  def ask_card(view, layer \\ "system-layer") do
    if Phoenix.LiveViewTest.has_element?(view, "##{layer} [data-kind=ask]") do
      %{
        title: text_of(view, "##{layer}-title"),
        sentence:
          if(Phoenix.LiveViewTest.has_element?(view, "##{layer}-description"),
            do: text_of(view, "##{layer}-description")
          ),
        label: text_of(view, "##{layer} [data-test=ask-act]")
      }
    end
  end

  @doc """
  What a card of the system layer lists in the element `selector` of
  `view`: the text of each part it draws there, white space and all.
  """
  def lines_of(view, selector) do
    view
    |> Phoenix.LiveViewTest.render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector <> " > *")
    |> Enum.map(&LazyHTML.text/1)
  end

  @doc """
  The page's yes: the act of the ask card the layer `layer` of `view`
  shows, pressed. The act reaches the asker as a message after the press,
  so the view is rendered once more: an act of `view` itself has run when
  this returns; one relayed to another process (a thread pane) has not.
  """
  def answer_ask(view, layer \\ "system-layer") do
    view
    |> Phoenix.LiveViewTest.element("##{layer} [data-test=ask-act]")
    |> Phoenix.LiveViewTest.render_click()

    Phoenix.LiveViewTest.render(view)
  end

  defp text_of(view, selector) do
    view
    |> Phoenix.LiveViewTest.element(selector)
    |> Phoenix.LiveViewTest.render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  @doc "The Set up window's own assigns, as its component (`PrismWeb.SetUpComponent`) holds them."
  def set_up_assigns(view) do
    %{components: {components, _ids, _cids}} = :sys.get_state(view.pid)

    for {_cid, {PrismWeb.SetUpComponent, "set-up", assigns, _private, _prints}} <- components,
        do: assigns
  end

  @doc """
  Render the settled page: data-heavy views paint a frame and load in a
  `:load` message, which may queue the reads it needs behind itself. A
  render call is served after the messages queued before it, so the second
  of two is behind the load and what it queued: what this returns is the
  page a person actually sees, and no load is still mid-query when the test
  exits (a LiveView killed mid-query poisons the shared SQLite sandbox
  connection for the next test).
  """
  def settled_render(view) do
    Phoenix.LiveViewTest.render(view)
    Phoenix.LiveViewTest.render(view)
  end

  @doc """
  The page's whole text, as a person reads it: a name that wraps after its
  marks is one name here, where the markup holds its parts.
  """
  def page_text(view) do
    view
    |> Phoenix.LiveViewTest.render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
  end

  @doc """
  Every update `view` sends its page while `told` runs, whole: what is
  drawn again and the events beside it, as they go over the socket. The
  page's session is held fresh as in a running CYFR, since each reading of
  it draws the page again and the suite reads it at every message.
  """
  def updates_sent(%{pid: pid} = view, told) do
    Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 600_000)
    _ = Phoenix.LiveViewTest.render(view)
    1 = :erlang.trace(pid, true, [:send])
    told.()
    _ = Phoenix.LiveViewTest.render(view)
    1 = :erlang.trace(pid, false, [:send])
    delivered = :erlang.trace_delivered(pid)
    receive do: ({:trace_delivered, ^pid, ^delivered} -> updates_heard(pid))
  end

  defp updates_heard(pid) do
    receive do
      {:trace, ^pid, :send, %Phoenix.Socket.Message{event: "diff", payload: update}, _to} ->
        [update | updates_heard(pid)]

      {:trace, ^pid, :send, _other, _to} ->
        updates_heard(pid)
    after
      0 -> []
    end
  end

  @doc """
  Reload the tincture registry's rows of `athanor_id` against the database
  as it now stands. The registry is one server-wide process, so it is
  allowed the test's checkout while the test holds one; from an `on_exit`
  callback, after the test's own checkout is gone, its reload runs on a
  checkout lent to it alone, and an athanor gone with the test's checkout
  leaves no rows.
  """
  def reload_registry(athanor_id, instance \\ Arca.Test.SuiteBoot.instance()) do
    registry = Process.whereis(Prism.TinctureRegistry)
    {:ok, pool} = Arca.Instance.pool(instance)

    case Ecto.Adapters.SQL.Sandbox.checkout(pool) do
      :ok ->
        try do
          Ecto.Adapters.SQL.Sandbox.allow(pool, self(), registry)
          :ok = Prism.TinctureRegistry.reload_athanor(instance, athanor_id)
        after
          Ecto.Adapters.SQL.Sandbox.checkin(pool)
        end

      {:already, _} ->
        Ecto.Adapters.SQL.Sandbox.allow(pool, self(), registry)
        :ok = Prism.TinctureRegistry.reload_athanor(instance, athanor_id)
    end
  end
end
