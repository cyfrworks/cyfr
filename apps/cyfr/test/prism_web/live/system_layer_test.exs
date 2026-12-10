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

  def forward(message, socket) do
    send(socket.assigns.test, {:host, message})
    {:noreply, socket}
  end
end

defmodule PrismWeb.SystemLayerTest.Host do
  @moduledoc false
  # A page mounted through the context guard, as the shell is.
  use Phoenix.LiveView

  on_mount {CyfrWeb.ContextGuard, :protected}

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

  on_mount {CyfrWeb.ContextGuard, :protected}

  @impl true
  def mount(_params, session, socket), do: {:ok, assign(socket, :test, session["test"])}

  @impl true
  def handle_info({:ask, tag, tool, args}, socket),
    do: {:noreply, dispatch(socket, tag, tool, args)}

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

  on_mount {CyfrWeb.ContextGuard, :protected}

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
  same operations the consent sheet and the vault page dispatch through
  the gate, so the operation decides every confirmation that arrives,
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
        authenticated: true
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
  defp other_session!(ctx) do
    {:ok, session} = Sanctum.TestContext.create_session(%{ctx | provider: "github"})

    {:ok, other} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: ctx.athanor_id,
        refresh: false,
        entry: :loopback
      )

    other
  end

  # What the request log and the decision log hold.
  defp logged do
    inspect(
      {Arca.Repo.all(from(l in Arca.Schemas.McpLog, select: {l.input, l.output, l.error})),
       Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, select: {d.reason, d.tool, d.action}))},
      limit: :infinity,
      printable_limit: :infinity
    )
  end

  defp end_views, do: Cyfr.Test.Sandbox.end_views()

  # A credential another session of the person asks for, which waits for
  # its proof and opens its card here from the stream: its ref.
  defp asked_elsewhere!(view, ctx, name) do
    assert {:error, {:confirmation_required, %{id: id}}} =
             PrismWeb.Ops.call_tool(other_session!(ctx), "vault/create", %{
               "name" => "#{name}-#{System.unique_integer([:positive])}",
               "kind" => "api_key",
               "fields" => %{"KEY" => "x"},
               "destination" => %{"hosts" => ["api.example.com"]}
             })

    ref = Prima.Confirmation.ref(id)
    wait_until(fn -> open_prompt(view) == Prompt.confirmation_id(ref) end, 2_000, "opened")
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
      authenticated: true
    )
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  # A grant planned in the athanor of `ctx`, the host's context.
  defp grant(ctx, id, attrs \\ %{}) do
    ref = "t:local.system-layer-probe"

    Map.merge(
      %{
        id: id,
        kind: :grant,
        action: :grant,
        subject: %{
          ref: ref,
          athanor_id: ctx.athanor_id,
          plan: %{plan_token: "not-a-plan-token", expected_consent_revision: 0},
          preview: typed_preview(ref),
          decisions: %{"ref" => ref, "bindings" => []}
        }
      },
      attrs
    )
  end

  # A preview as `profile.preview` answers one: the typed rows and the
  # digest, beside the proof. It carries no sentence.
  defp typed_preview(ref, rows \\ nil) do
    %{
      v: Prima.ConsentPreview.version(),
      rows:
        rows ||
          [
            %{
              "kind" => "egress",
              "node" => ref,
              "narrowed" => false,
              "values" => %{
                "domains" => ["api.example.com"],
                "methods" => ["GET"],
                "schemes" => ["https"],
                "private_ips" => []
              }
            },
            %{
              "kind" => "storage",
              "node" => ref,
              "narrowed" => false,
              "values" => %{"paths" => ["data/probe/"], "actions" => ["read"]}
            }
          ],
      removed: [],
      proof: "not-a-proof",
      commit_digest: "sha256:" <> String.duplicate("0", 64)
    }
  end

  defp credential(id, name),
    do: %{id: id, kind: :credential_entry, action: :credential_entry, subject: %{name: name}}

  # A prompt that reads nothing to be drawn: a credential entry.
  defp plain(id), do: credential(id, "entry-#{id}")

  # A grant's confirm is answered in a later message (the layer asks its
  # sheet for the walk, then commits), so an outcome is waited for.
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

    test "a prompt is a labelled, described modal dialog with real buttons", %{
      view: view,
      ctx: ctx
    } do
      html = prompt(view, grant(ctx, "g1"))

      assert html =~ ~s(role="dialog")
      assert html =~ ~s(aria-modal="true")
      assert html =~ ~s(aria-labelledby="system-layer-title")
      assert html =~ ~s(aria-describedby="system-layer-description")
      assert html =~ ~s(id="system-layer-title")
      assert html =~ ~s(id="system-layer-description")
      assert html =~ ~s(data-open="true")
      assert html =~ "api.example.com"
      assert html =~ "data/probe/"

      # A person's session can confirm: it is told nothing about standing,
      # and no client is shown a rank.
      refute html =~ ~s(data-standing="none")
      refute html =~ ~s(data-needs=)

      assert has_element?(view, ~s(button[type="button"][phx-click="confirm"]), "Grant")
      assert has_element?(view, ~s(button[type="button"][phx-click="dismiss"]), "Cancel")
      assert html =~ "focus-visible:ring-2"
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
      view: view,
      ctx: ctx
    } do
      for action <- Sanctum.Pairing.actions() do
        id = "act-#{action}"
        html = prompt(view, grant(ctx, id, %{action: action}))

        assert has_element?(view, ~s(button[phx-click="confirm"]), "Grant"), inspect(action)
        refute html =~ ~s(data-standing="none")

        view |> element(~s(button[phx-click="dismiss"])) |> render_click()
        assert outcome(id) == :dismissed
      end
    end

    test "a confirmation is decided by the operation it dispatches, not by the layer", %{
      view: view,
      ctx: ctx
    } do
      # A sensitive action: the layer dispatches it like any other, and
      # the commit, not the layer, refuses the stale plan token.
      prompt(view, grant(ctx, "sensitive", %{action: :home_transfer}))

      view |> element(~s(button[phx-click="confirm"])) |> render_click()

      assert {:refused, reason} = outcome("sensitive")
      html = render(view)
      sentence = reason |> PrismWeb.Ops.error_message() |> Phoenix.HTML.html_escape()
      assert html =~ Phoenix.HTML.safe_to_string(sentence)
      assert open_prompt(view) == "sensitive"
    end
  end

  describe "a client with no person behind it" do
    setup :none_client

    test "is shown no confirm control and told where to confirm", %{view: view, ctx: ctx} do
      html = prompt(view, grant(ctx, "n1"))

      refute has_element?(view, ~s([phx-click="confirm"]))
      assert html =~ ~s(data-standing="none")
      assert html =~ "Confirm it from a"
      assert html =~ "signed-in browser."
    end

    test "a confirmation sent anyway is dispatched, and the operation refuses it", %{
      view: view,
      ctx: ctx
    } do
      prompt(view, grant(ctx, "n2"))

      view |> layer() |> render_click("confirm", %{"id" => "n2"})

      assert {:refused, reason} = outcome("n2")
      html = render(view)
      sentence = reason |> PrismWeb.Ops.error_message() |> Phoenix.HTML.html_escape()
      assert html =~ Phoenix.HTML.safe_to_string(sentence)
      assert open_prompt(view) == "n2"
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
      |> render_submit("enter_credential", %{
        "prompt_id" => "n3",
        "secret" => "sk-none",
        "destination_hosts" => "api.example.com"
      })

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

  describe "a confirmation the operation refuses" do
    setup :signed_in

    test "shows the refusal's sentence, reports it, and stays dismissable", %{
      view: view,
      ctx: ctx
    } do
      prompt(view, grant(ctx, "g-refused"))

      view |> element(~s(button[phx-click="confirm"])) |> render_click()

      assert {:refused, reason} = outcome("g-refused")
      html = render(view)
      # The layout holds the connection notice, hidden, as an alert too.
      assert has_element?(view, ~s{[role="alert"]:not([data-test="connection-lost"])})
      sentence = reason |> PrismWeb.Ops.error_message() |> Phoenix.HTML.html_escape()
      assert html =~ Phoenix.HTML.safe_to_string(sentence)
      assert open_prompt(view) == "g-refused"

      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("g-refused") == :dismissed
    end
  end

  # ---------------------------------------------------------------------------
  # Grants
  # ---------------------------------------------------------------------------

  @wasm Cyfr.Test.Guests.wasm(:reagent)

  # A reagent in the person's athanor whose one credential need no
  # grant has bound yet, and a vault entry that can meet it.
  defp needing_key(%{ctx: ctx}) do
    local = %{Sanctum.TestContext.local() | user_id: ctx.user_id, athanor_id: ctx.athanor_id}
    name = "layer-needs-key-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Compendium.Registry.publish_bytes(
        local,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: name,
          version: "0.1.0",
          description: "A reagent that needs a key",
          manifest:
            Jason.encode!(%{
              "needs" => %{
                "api_key" => %{
                  "type" => "api_key:layer.test",
                  "reason" => "to call the service with your key",
                  "fields" => ["LAYER_API_KEY"],
                  "required" => true,
                  "hosts" => ["api.example.com"]
                }
              },
              "caps" => %{"egress" => %{"domains" => ["api.example.com"]}}
            })
        },
        unit_files: @wit
      )

    # The provider the need names; the reagent reads its key itself, so
    # the entry is disclosed.
    params = %{
      name: "layer key #{System.unique_integer([:positive])}",
      kind: "api_key",
      provider_hint: "layer.test",
      fields: %{"LAYER_API_KEY" => "sk-layer-not-shown"},
      destination: %{"hosts" => ["api.example.com"]},
      disclose: true
    }

    entering =
      Sanctum.TestContext.confirmed(local, :credential_entry, %{
        operation: "vault.create",
        arguments: params,
        resource: params.name
      })

    {:ok, entry} = Sanctum.Vault.create(entering, params)

    %{
      local: local,
      name_ref: "r:local.#{name}",
      ref: "r:local.#{name}:0.1.0",
      entry: entry
    }
  end

  # A reagent in the person's athanor asking for egress, storage, every
  # tool and a timeout: what the person narrows.
  defp asking_more(%{ctx: ctx}) do
    local = %{Sanctum.TestContext.local() | user_id: ctx.user_id, athanor_id: ctx.athanor_id}
    name = "layer-asks-#{System.unique_integer([:positive])}"
    publish_asking!(local, name, "0.1.0", ["a.layer.example", "b.layer.example"])

    %{local: local, name: name, name_ref: "r:local.#{name}", ref: "r:local.#{name}"}
  end

  defp publish_asking!(local, name, version, domains) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        local,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: name,
          version: version,
          description: "A reagent that asks for more",
          manifest:
            Jason.encode!(%{
              "caps" => %{
                "egress" => %{"domains" => domains, "methods" => ["GET"]},
                "storage" => %{"paths" => ["data/layer/"], "actions" => ["read", "write"]},
                "tools" => ["*"],
                "limits" => %{"timeout" => "30s"}
              }
            })
        },
        unit_files: @wit
      )
  end

  defp head!(local, name_ref) do
    {:ok, [%{id: profile_id} | _]} = Sanctum.Consent.profiles(local, name_ref)
    {:ok, head} = Sanctum.Consent.head_consent(local, profile_id)
    {:ok, blob} = Prima.Authority.Blob.parse(head.resolved_policy)
    {:ok, ingress} = Prima.Authority.Blob.ingress(blob, name_ref)
    {head, ingress, blob.nodes[name_ref].limits}
  end

  defp click(view, selector) do
    view |> element(selector) |> render_click()
    render(view)
  end

  defp view_context(view), do: :sys.get_state(view.pid).socket.assigns.context

  # A thread pane in its host, Aqua's panel on the desktop, opened and
  # turned to `thread_id` as an approval's destination turns it: answers
  # the panel and the pane once the pane is on the thread.
  defp panel_pane(conn, thread_id) do
    {desktop, _html} = mount_desktop(conn)
    wait_until(fn -> find_live_child(desktop, "aqua-panel") end, 5_000, "the canvas's panel")
    panel = find_live_child(desktop, "aqua-panel")
    panel |> element("#aqua-panel-button") |> render_click()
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

  defp head_refs(local, name_ref) do
    {:ok, [%{id: profile_id} | _]} = Sanctum.Consent.profiles(local, name_ref)
    {:ok, head} = Sanctum.Consent.head_consent(local, profile_id)
    Enum.map(head.vault_refs, & &1.vault_entry_id)
  end

  describe "the grant" do
    setup [:signed_in, :needing_key]

    test "its body is the consent sheet: the suggested entry opens bound, and is committed with it",
         %{view: view, ref: ref, name_ref: name_ref, entry: entry, local: local} do
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-bind", ref)

      # The one entry that meets the required need is the plan's
      # suggestion: the grant opens with it bound, standing, and the
      # preview is of exactly that.
      assert grant.subject.decisions["bindings"] == [
               %{
                 "need" => "api_key",
                 "entry_id" => entry.id,
                 "lifetime" => %{"kind" => "standing"}
               }
             ]

      assert [%{"kind" => "credential", "values" => %{"name" => name}}] =
               Enum.filter(grant.subject.preview.rows, &(&1["kind"] == "credential"))

      assert name == entry.name

      html = prompt(view, grant)

      # The walk as the prompt arrived with it, drawn in the layer: the
      # need, the entry that meets it, pressed, and nothing to change to.
      assert html =~ ~s(data-kind="grant")
      assert has_element?(view, ~s(#system-layer-dialog [data-test="grant-sheet"]))

      # Focus enters at the heading (`firstFocus` in
      # assets/js/system_layer/index.js), so the sheet opens at its top.
      assert has_element?(view, ~s(#system-layer-dialog h2[data-focus-first][tabindex="-1"]))

      assert has_element?(
               view,
               ~s([data-test="grant-needs"]),
               "to call the service with your key"
             )

      assert has_element?(view, ~s([data-test="grant-pick"][aria-pressed="true"]), entry.name)
      refute has_element?(view, ~s([data-test="grant-change"]))
      refute html =~ "sk-layer-not-shown"

      # The binding in one sentence, and its lifetime, until revoked.
      assert has_element?(
               view,
               ~s([data-row="credential"] .consent-sheet__sentence),
               "#{name_ref} uses #{entry.name}, an entry of this athanor, for its own calls"
             )

      assert has_element?(view, ~s([data-lifetime="standing"][aria-pressed="true"]))
      refute has_element?(view, ~s([data-lifetime="once"][aria-pressed="true"]))
      refute has_element?(view, ~s(button[phx-click="confirm"][disabled]))

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-bind") == :confirmed
      assert open_prompt(view) == nil
      assert entry.id in head_refs(local, name_ref)
    end

    test "a suggestion the home refuses to preview opens the grant with nothing bound, and " <>
           "the grant says why",
         %{view: view, ref: ref, entry: entry, local: local} do
      # The suggested entry is revoked between the plan and the preview:
      # when the gate admits the preview of the suggestion, in this
      # process, before its handler reads the entry.
      test = self()
      handler = "revoke-before-preview-#{System.unique_integer([:positive])}"

      revoke = fn
        _event, _measure, %{tool: "profile", action: "preview"}, _config ->
          if self() == test and Process.get(:revoked) == nil do
            Process.put(:revoked, Sanctum.Vault.revoke(local, entry.id))
          end

        _event, _measure, _meta, _config ->
          :ok
      end

      :ok = :telemetry.attach(handler, [:cyfr, :sanctum, :decision, :admitted], revoke, nil)
      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-refused", ref)
      :telemetry.detach(handler)
      assert {:ok, _affected} = Process.get(:revoked)

      # Opened with nothing bound, and the home's sentence for why.
      assert grant.subject.decisions["bindings"] == []
      assert refused = grant.subject[:suggestion_refused]
      assert is_binary(refused) and refused != ""
      refute refused =~ "sk-layer-not-shown"

      html = prompt(view, grant)
      assert html =~ ~s(data-prompt-id="g-refused")

      assert has_element?(
               view,
               ~s([data-test="grant-needs"] [data-test="grant-refusal"][role="alert"]),
               "The suggested entries were not bound"
             )

      [shown] =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-test="grant-needs"] [data-test="grant-refusal"]))
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))

      assert shown ==
               "The suggested entries were not bound: " <>
                 (refused |> String.replace(~r/\s+/, " ") |> String.trim())

      refute has_element?(view, ~s([data-test="grant-pick"][aria-pressed="true"]))
      refute html =~ "sk-layer-not-shown"
    end

    test "a commit the home refuses is planned again, and the next confirmation commits",
         %{view: view, ref: ref, name_ref: name_ref, entry: entry, local: local} do
      ctx = view_context(view)
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(ctx, "g-again", ref)
      prompt(view, grant)

      view
      |> element(~s([data-test="grant-pick"][phx-value-entry_id="#{entry.id}"]))
      |> render_click()

      render(view)

      # The walk's plan token is spent before the person confirms: the
      # commit is refused, and consumed nothing of the person's choice.
      %{current: %{subject: %{plan: %{plan_token: token}}}} = layer_assigns(view)

      _spent =
        Sanctum.Consent.Proof.consume(Arca.Test.SuiteBoot.instance(), token, %{
          kind: :plan,
          commit_digest: "sha256:spent",
          athanor_id: ctx.athanor_id
        })

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert {:refused, _reason} = outcome("g-again")
      # The layout holds the connection notice, hidden, as an alert too.
      assert has_element?(view, ~s{[role="alert"]:not([data-test="connection-lost"])})
      assert open_prompt(view) == "g-again"

      # The sheet planned again, the same entry still bound, and the layer
      # holds the new walk.
      render(view)
      %{current: %{subject: %{plan: %{plan_token: again}}}} = layer_assigns(view)
      assert again != token
      refute has_element?(view, ~s(button[phx-click="confirm"][disabled]))
      assert has_element?(view, ~s([data-test="grant-pick"][aria-pressed="true"]), entry.name)

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-again") == :confirmed
      assert entry.id in head_refs(local, name_ref)
    end

    test "a confirm that arrives with a pick commits the entry the sheet holds then",
         %{view: view, ref: ref, name_ref: name_ref, entry: first, local: local} do
      params = %{
        name: "second key #{System.unique_integer([:positive])}",
        kind: "api_key",
        provider_hint: "layer.test",
        fields: %{"LAYER_API_KEY" => "sk-second-not-shown"},
        destination: %{"hosts" => ["api.example.com"]},
        disclose: true
      }

      entering =
        Sanctum.TestContext.confirmed(local, :credential_entry, %{
          operation: "vault.create",
          arguments: params,
          resource: params.name
        })

      {:ok, second} = Sanctum.Vault.create(entering, params)

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-race", ref)
      prompt(view, grant)

      # The person picks the first entry; it is previewed and shown.
      view
      |> element(~s([data-test="grant-pick"][phx-value-entry_id="#{first.id}"]))
      |> render_click()

      render(view)
      assert has_element?(view, ~s([data-test="grant-pick"][aria-pressed="true"]), first.name)

      # Then changes to the second and confirms before the page answered:
      # both events wait in the view's mailbox, in the order a browser sent
      # them, as the client sends them without waiting for a reply.
      {by_cid, _ids, _next} = :sys.get_state(view.pid).components

      cid_of = fn module ->
        Enum.find_value(by_cid, fn {cid, entry} -> if elem(entry, 0) == module, do: cid end)
      end

      {_ref, topic, proxy} = view.proxy
      join_ref = :sys.get_state(proxy).join_ref

      event = fn ref, cid, name, value ->
        %Phoenix.Socket.Message{
          join_ref: join_ref,
          topic: topic,
          event: "event",
          ref: ref,
          payload: %{"type" => "click", "event" => name, "value" => value, "cid" => cid}
        }
      end

      [_, need] = Regex.run(~r/phx-value-need="([^"]+)"/, render(view))
      :ok = :sys.suspend(view.pid)

      send(
        view.pid,
        event.("990001", cid_of.(PrismWeb.ConsentSheetComponent), "pick_entry", %{
          "need" => need,
          "entry_id" => second.id
        })
      )

      send(
        view.pid,
        event.("990002", cid_of.(PrismWeb.SystemLayer), "confirm", %{"id" => "g-race"})
      )

      :ok = :sys.resume(view.pid)

      assert outcome("g-race") == :confirmed
      refs = head_refs(local, name_ref)

      assert second.id in refs,
             "the sheet held the second entry; the layer committed #{inspect(refs)}"

      refute first.id in refs, "the entry the person changed away from was bound"
    end

    test "a grant planned in another athanor commits nothing and ends", %{view: view, ctx: ctx} do
      elsewhere = grant(%{ctx | athanor_id: "ath_elsewhere"}, "g-elsewhere")
      prompt(view, elsewhere)

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-elsewhere") == :dismissed
      assert open_prompt(view) == nil
      no_outcome("g-elsewhere")
    end

    test "a credential entry a grant raised in another athanor sends nothing and ends, as " <>
           "does one whose grant is gone",
         %{view: view, ctx: ctx} do
      connect = fn id, athanor_id, grant_id ->
        %{
          id: id,
          kind: :credential_entry,
          action: :credential_entry,
          subject: %{
            name: "elsewhere.test",
            field: "API_KEY",
            athanor_id: athanor_id,
            provider: "elsewhere.test",
            hosts: ["api.elsewhere.example"],
            paths: [],
            disclose_needed: false,
            return: %{prompt: grant_id, need: "api_key"}
          }
        }
      end

      typed = fn id ->
        view
        |> layer()
        |> render_submit("enter_credential", %{
          "prompt_id" => id,
          "name" => "elsewhere.test",
          "secret" => "sk-elsewhere",
          "destination_hosts" => "api.elsewhere.example"
        })
      end

      # Raised in another athanor, its grant waiting behind it, submitted
      # before the layer is next handed its context: the grant is placed
      # straight in the layer, so the page does not draw it again first.
      prompt(view, connect.("connect-elsewhere", "ath_elsewhere", "g-here"))

      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: "system-layer",
        prompt: grant(ctx, "g-here")
      )

      render(view)

      assert %{current: %{id: "connect-elsewhere"}, queue: [%{id: "g-here"}]} =
               layer_assigns(view)

      typed.("connect-elsewhere")
      assert outcome("connect-elsewhere") == :dismissed
      assert open_prompt(view) == "g-here"

      # Raised here, for a grant no longer waiting.
      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("g-here") == :dismissed
      prompt(view, connect.("connect-orphan", ctx.athanor_id, "g-gone"))
      assert open_prompt(view) == "connect-orphan"
      typed.("connect-orphan")
      assert outcome("connect-orphan") == :dismissed
      assert open_prompt(view) == nil

      assert {:ok, []} = Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)
      {:ok, entries} = Sanctum.Vault.list(ctx)
      refute Enum.any?(entries, &(&1.provider_hint == "elsewhere.test"))
    end
  end

  describe "a withdrawn prompt" do
    setup [:signed_in]

    test "ends where it waits and reports nothing, as does a credential entry it raised; the " <>
           "prompts still live keep their order",
         %{view: view, ctx: ctx} do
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

      prompt(view, grant(ctx, "g-raised"))

      prompt(view, %{
        id: "connect-raised",
        kind: :credential_entry,
        action: :credential_entry,
        subject: %{
          name: "raised.test",
          field: "API_KEY",
          athanor_id: ctx.athanor_id,
          provider: "raised.test",
          hosts: ["api.raised.example"],
          paths: [],
          disclose_needed: false,
          return: %{prompt: "g-raised", need: "api_key"}
        }
      })

      prompt(view, grant(ctx, "g-other"))
      prompt(view, plain("s-last"))

      assert %{
               current: %{id: "g-raised"},
               queue: [%{id: "connect-raised"}, %{id: "g-other"}, %{id: "s-last"}]
             } = layer_assigns(view)

      # Open, it ends, and so does the credential entry it raised; the
      # next live prompt is drawn.
      withdraw.("g-raised")
      assert %{current: %{id: "g-other"}, queue: [%{id: "s-last"}]} = layer_assigns(view)
      assert open_prompt(view) == "g-other"

      # Waiting, it leaves the queue, and the open prompt stays.
      prompt(view, grant(ctx, "g-waiting"))
      assert %{queue: [%{id: "s-last"}, %{id: "g-waiting"}]} = layer_assigns(view)
      withdraw.("g-waiting")
      assert %{current: %{id: "g-other"}, queue: [%{id: "s-last"}]} = layer_assigns(view)

      # An id neither open nor waiting changes nothing.
      withdraw.("g-raised")
      assert %{current: %{id: "g-other"}, queue: [%{id: "s-last"}]} = layer_assigns(view)

      no_outcome("g-raised")
      no_outcome("connect-raised")
      no_outcome("g-waiting")

      # A prompt that ends any other way is reported, through the same host.
      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("g-other") == :dismissed
      assert open_prompt(view) == "s-last"
    end
  end

  # A reagent in the person's athanor with `manifest`, as `ref`.
  defp publish_reagent!(local, name, manifest) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        local,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: name,
          version: "0.1.0",
          description: "A reagent of the layer's tests",
          manifest: Jason.encode!(manifest)
        },
        unit_files: @wit
      )

    "r:local.#{name}"
  end

  defp entry!(local, params) do
    params =
      Map.merge(
        %{name: "layer entry #{System.unique_integer([:positive])}", kind: "api_key"},
        params
      )

    entering =
      Sanctum.TestContext.confirmed(local, :credential_entry, %{
        operation: "vault.create",
        arguments: params,
        resource: params.name
      })

    {:ok, entry} = Sanctum.Vault.create(entering, params)
    entry
  end

  defp head_rows(local, name_ref) do
    {:ok, [%{id: profile_id} | _]} = Sanctum.Consent.profiles(local, name_ref)
    {:ok, head} = Sanctum.Consent.head_consent(local, profile_id)
    {profile_id, head}
  end

  defp credential_rows(%{rows: rows}), do: Enum.filter(rows, &(&1["kind"] == "credential"))

  describe "each credential's lifetime" do
    setup [:signed_in, :needing_key]

    # A walk that has not previewed yet draws a need's lifetime refusal
    # where it is seen: once a lifetime is chosen the pending block is gone,
    # and there is no preview row to carry it.
    test "a lifetime refused before any preview is said beside the choice, and Grant waits",
         %{view: view, local: local} do
      app =
        asking_methods!(local, "life-refused-#{System.unique_integer([:positive])}", "0.1.0", [
          "GET"
        ])

      a = regrant_key!(local)

      b =
        entry!(local, %{
          name: "Named key",
          provider_hint: "regrant.test",
          fields: %{"old" => "sk-old"},
          destination: %{"hosts" => ["api.regrant.example"]}
        })

      ahead = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)

      {:ok, _} =
        commit_with!(local, app, %{
          bindings: [
            %{
              need: "api_key",
              entry_id: a.id,
              lifetime: %{kind: "until", until: DateTime.to_iso8601(ahead)}
            },
            %{need: "api_key", entry_id: b.id, name: "Work", fields: %{"REGRANT_KEY" => "old"}}
          ]
        })

      # The default's hour has gone by, and the account's entry was rebound
      # to fields of other names: the walk opens with a lifetime to choose
      # and a map to answer, and nothing previewed.
      {_profile, head} = head_rows(local, app)

      {1, _} =
        Arca.Repo.update_all(
          from(r in Arca.Schemas.ConsentVaultRef,
            where:
              r.athanor_id == ^local.athanor_id and r.consent_id == ^head.id and
                r.vault_entry_id == ^a.id
          ),
          set: [expires_at: DateTime.add(DateTime.utc_now(), -60)]
        )

      {1, _} =
        Arca.Repo.update_all(
          from(e in Arca.Schemas.VaultEntry,
            where: e.athanor_id == ^local.athanor_id and e.id == ^b.id
          ),
          set: [field_names: Jason.encode!(["extra", "new"])]
        )

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-life-refused", app)
      prompt(view, grant)
      assert has_element?(view, ~s([data-test="grant-lifetime-pending"]))

      # The account's entry is revoked, then its map answered: the account
      # waits for the default's lifetime, with nothing previewed or refused,
      # and Grant waits.
      {:ok, _} = Sanctum.Vault.revoke(local, b.id)

      view
      |> form(
        ~s([data-test="grant-account"][data-account="Work"] [data-test="grant-map-question"]),
        %{"entry_field" => "new"}
      )
      |> render_change()

      render(view)
      refute has_element?(view, ~s([data-test="grant-refusal"]))
      assert has_element?(view, ~s(button[phx-click="confirm"][disabled]))

      # Choosing the default's lifetime previews both, is refused, and said.
      click(view, ~s([data-test="grant-lifetime-pending"] [data-lifetime="standing"]))
      refute has_element?(view, ~s([data-test="grant-lifetime-pending"]))

      assert has_element?(
               view,
               ~s([data-test="grant-need"][data-need="api_key"] [data-test="grant-refusal"]),
               "entry_unavailable"
             )

      assert has_element?(view, ~s(button[phx-click="confirm"][disabled]))
    end

    test "a lifetime chosen is previewed and committed on its binding's row; this session " <>
           "is the earlier of the session's end and a day on",
         %{view: view, ref: ref, name_ref: name_ref, local: local} do
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-life", ref)

      # The person's session ends: the walk carries when.
      assert {:ok, session_end, 0} = DateTime.from_iso8601(grant.subject.session_expires_at)
      assert DateTime.compare(session_end, DateTime.utc_now()) == :gt

      prompt(view, grant)
      assert has_element?(view, ~s([data-lifetime="session"]), "This session, until")

      click(view, ~s([data-lifetime="1h"]))
      %{current: %{subject: %{decisions: decisions, preview: preview}}} = layer_assigns(view)

      assert [%{"lifetime" => %{"kind" => "until", "until" => until}}] = decisions["bindings"]
      {:ok, at, 0} = DateTime.from_iso8601(until)
      assert_in_delta DateTime.diff(at, DateTime.utc_now()), 3600, 60

      # The preview is of exactly that until, as the commit will be.
      assert [%{"values" => %{"lifetime" => %{"kind" => "until", "until" => ^until}}}] =
               credential_rows(preview)

      # Its Lifetime line shows that until in the person's own zone.
      assert has_element?(
               view,
               ~s([data-row="credential"] div time[data-local][datetime="#{until}"])
             )

      assert has_element?(view, ~s([data-lifetime="1h"][aria-pressed="true"]))

      click(view, ~s([data-lifetime="session"]))
      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)
      assert [%{"lifetime" => %{"kind" => "until", "until" => until}}] = decisions["bindings"]
      {:ok, at, 0} = DateTime.from_iso8601(until)

      held =
        Enum.min_by([session_end, DateTime.add(DateTime.utc_now(), 86_400)], &DateTime.to_unix/1)

      assert_in_delta DateTime.diff(at, held), 0, 60

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-life") == :confirmed

      {_profile, head} = head_rows(local, name_ref)
      assert [%{lifetime_kind: "until", expires_at: expires_at}] = head.vault_refs
      assert DateTime.compare(DateTime.truncate(expires_at, :second), at) == :eq
    end

    test "a once the head's root used is offered to be granted once again, which renews it",
         %{view: view, ref: ref, name_ref: name_ref, entry: entry, local: local} do
      {:ok, _} =
        commit_with!(local, name_ref, %{
          bindings: [%{need: "api_key", entry_id: entry.id, lifetime: %{kind: "once"}}]
        })

      {profile_id, head} = head_rows(local, name_ref)
      [%{binding_key: key}] = head.vault_refs

      :ok =
        Arca.ConsentStorage.consume_once(
          Context.actor(local),
          profile_id,
          head.id,
          key,
          "exec_layer_once"
        )

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-renew", ref)
      assert [%{binding_key: ^key, consumed: true}] = grant.subject.plan.head_bindings

      # A re-grant opens on what the head binds, never wider: the once
      # stays once, not the suggestion's standing, under the head's map.
      assert grant.subject.decisions["bindings"] == [
               %{
                 "need" => "api_key",
                 "entry_id" => entry.id,
                 "lifetime" => %{"kind" => "once"},
                 "fields" => %{"LAYER_API_KEY" => "LAYER_API_KEY"}
               }
             ]

      prompt(view, grant)
      assert has_element?(view, ~s([data-lifetime="once"][aria-pressed="true"]))
      assert has_element?(view, ~s([data-test="grant-renew"][aria-pressed="false"]))

      click(view, ~s([data-test="grant-renew"]))
      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)

      assert decisions["bindings"] == [
               %{
                 "need" => "api_key",
                 "entry_id" => entry.id,
                 "lifetime" => %{"kind" => "once"},
                 "fields" => %{"LAYER_API_KEY" => "LAYER_API_KEY"},
                 "renew" => true
               }
             ]

      assert has_element?(view, ~s([data-test="grant-renew"][aria-pressed="true"]))

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-renew") == :confirmed

      {_profile, head} = head_rows(local, name_ref)
      assert [%{lifetime_kind: "once", consumed_by_root: nil}] = head.vault_refs
    end

    test "a binding the head granted until a time now passed reopens with no lifetime " <>
           "chosen, says why, and is bound again only once the person chooses one",
         %{view: view, ref: ref, name_ref: name_ref, entry: entry, local: local} do
      ahead = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)

      {:ok, _} =
        commit_with!(local, name_ref, %{
          bindings: [
            %{
              need: "api_key",
              entry_id: entry.id,
              lifetime: %{kind: "until", until: DateTime.to_iso8601(ahead)}
            }
          ]
        })

      # The hour has gone by.
      {_profile_id, head} = head_rows(local, name_ref)
      passed = DateTime.add(DateTime.utc_now(), -60, :second)

      {1, _} =
        Arca.Repo.update_all(
          from(r in Arca.Schemas.ConsentVaultRef,
            where: r.athanor_id == ^local.athanor_id and r.consent_id == ^head.id
          ),
          set: [expires_at: passed]
        )

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-passed", ref)
      assert grant.subject.decisions["bindings"] == []

      prompt(view, grant)
      assert has_element?(view, ~s([data-test="grant-lifetime-pending"]), "has passed")
      refute has_element?(view, ~s([data-lifetime][aria-pressed="true"]))
      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)
      assert decisions["bindings"] == []

      click(view, ~s([data-test="grant-lifetime-pending"] [data-lifetime="1h"]))
      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)

      assert [%{"entry_id" => bound, "lifetime" => %{"kind" => "until", "until" => until}}] =
               decisions["bindings"]

      assert bound == entry.id
      {:ok, at, 0} = DateTime.from_iso8601(until)
      assert_in_delta DateTime.diff(at, DateTime.utc_now()), 3600, 60
      refute has_element?(view, ~s([data-test="grant-lifetime-pending"]))

      assert has_element?(
               view,
               ~s([data-test="grant-lifetime"] [data-lifetime="1h"][aria-pressed="true"])
             )

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-passed") == :confirmed

      {_profile, head} = head_rows(local, name_ref)
      assert [%{lifetime_kind: "until", expires_at: expires_at}] = head.vault_refs
      assert DateTime.compare(DateTime.truncate(expires_at, :second), at) == :eq
    end
  end

  describe "each credential's need" do
    setup :signed_in

    defp local_of(ctx),
      do: %{Sanctum.TestContext.local() | user_id: ctx.user_id, athanor_id: ctx.athanor_id}

    test "an optional need's suggestion is a click away, never bound unasked",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      n = System.unique_integer([:positive])

      name_ref =
        publish_reagent!(local, "layer-optional-#{n}", %{
          "needs" => %{
            "api_key" => %{
              "type" => "api_key:optional.test",
              "reason" => "to call the service, if you like",
              "fields" => ["OPTIONAL_KEY"],
              "required" => false,
              "hosts" => ["api.optional.example"]
            }
          },
          "caps" => %{"egress" => %{"domains" => ["api.optional.example"]}}
        })

      entry =
        entry!(local, %{
          provider_hint: "optional.test",
          fields: %{"OPTIONAL_KEY" => "sk-optional"},
          destination: %{"hosts" => ["api.optional.example"]},
          disclose: true
        })

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-opt", name_ref)
      assert grant.subject.decisions["bindings"] == []

      prompt(view, grant)
      assert has_element?(view, ~s([data-test="grant-pick"][aria-pressed="false"]), entry.name)

      click(view, ~s([data-test="grant-pick"][phx-value-entry_id="#{entry.id}"]))
      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)
      assert [%{"entry_id" => id}] = decisions["bindings"]
      assert id == entry.id
    end

    test "a dependency's required need opens on its suggestion, selected with its lifetime",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      n = System.unique_integer([:positive])

      dep =
        publish_reagent!(local, "layer-dep-#{n}", %{
          "needs" => %{
            "api_key" => %{
              "type" => "api_key:dep.test",
              "reason" => "to reach the dependency's service",
              "fields" => ["DEP_KEY"],
              "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"},
              "hosts" => ["api.dep.example"]
            }
          },
          "caps" => %{"egress" => %{"domains" => ["api.dep.example"]}}
        })

      app =
        publish_reagent!(local, "layer-app-#{n}", %{
          "dependencies" => %{"static" => [%{"ref" => dep}]}
        })

      entry =
        entry!(local, %{
          provider_hint: "dep.test",
          fields: %{"DEP_KEY" => "sk-dep"},
          destination: %{"hosts" => ["api.dep.example"]}
        })

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-dep", app)

      assert grant.subject.decisions["selections"] == [
               %{
                 "dep" => dep,
                 "from" => app,
                 "entry_id" => entry.id,
                 "lifetime" => %{"kind" => "standing"}
               }
             ]

      assert [%{"node" => ^app}] = credential_rows(grant.subject.preview)

      prompt(view, grant)

      assert has_element?(
               view,
               ~s([data-dep="#{dep}"] [data-test="grant-pick"][aria-pressed="true"]),
               entry.name
             )

      assert has_element?(
               view,
               ~s([data-row="credential"] .consent-sheet__sentence),
               "#{dep} uses #{entry.name}, an entry of this athanor"
             )

      click(view, ~s([data-row="credential"] [data-lifetime="once"]))
      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)
      assert [%{"lifetime" => %{"kind" => "once"}}] = decisions["selections"]

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-dep") == :confirmed

      {_profile, head} = head_rows(local, app)
      assert [%{vault_entry_id: id, lifetime_kind: "once"}] = head.vault_refs
      assert id == entry.id
    end

    test "a reagent asking for other methods is narrowed to its GET and HEAD, and that is " <>
           "what is granted",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)

      node =
        publish_reagent!(local, "layer-methods-#{System.unique_integer([:positive])}", %{
          "caps" => %{
            "egress" => %{"domains" => ["api.methods.example"], "methods" => ["GET", "POST"]}
          }
        })

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-get", node)
      prompt(view, grant)

      assert has_element?(view, ~s([data-test="grant-get-head-only"]), "GET only")
      refute render(view) |> String.downcase() =~ "read only"

      click(view, ~s([data-test="grant-get-head-only"]))
      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)
      assert decisions["subset"] == %{node => %{"egress" => %{"methods" => ["GET"]}}}

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-get") == :confirmed

      {_head, ingress, _limits} = head!(local, node)
      assert ingress.egress.methods == ["GET"]
    end

    test "Connect raises the credential entry in front of the grant, prefilled from the need; " <>
           "the entry made comes back bound, and is what is granted",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      n = System.unique_integer([:positive])

      name_ref =
        publish_reagent!(local, "layer-connect-#{n}", %{
          "needs" => %{
            "api_key" => %{
              "type" => "api_key:connect.test",
              "reason" => "to call the connected service",
              "fields" => ["CONNECT_KEY"],
              "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"},
              "hosts" => ["api.connect.example"],
              "paths" => ["/v1/"]
            }
          },
          "caps" => %{"egress" => %{"domains" => ["api.connect.example"]}}
        })

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-connect", name_ref)
      assert grant.subject.decisions["bindings"] == []
      prompt(view, grant)

      click(view, ~s([data-test="grant-connect"]))
      id = open_prompt(view)
      assert "connect-" <> _ = id
      html = render(view)
      assert html =~ "Paste your connect.test API key"
      assert html =~ "One more prompt is waiting."

      # Prefilled from the need: the name, its hosts and paths; the need
      # takes an attached key, so disclosure stays off.
      assert has_element?(view, ~s(input[name="name"][value="connect.test"]))
      assert has_element?(view, ~s(input[name="destination_hosts"][value="api.connect.example"]))
      assert has_element?(view, ~s(input[name="destination_paths"][value="/v1/"]))
      refute has_element?(view, ~s(input[name="disclose"][checked]))

      name = "Connected #{n}"

      typed = %{
        "prompt_id" => id,
        "name" => name,
        "secret" => "sk-connect-#{n}",
        "destination_hosts" => "api.connect.example",
        "destination_paths" => "/v1/"
      }

      view |> form("#system-layer-credential", typed) |> render_submit()

      assert {:ok, [%{ref: record}]} =
               Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)

      wait_until(fn -> render(view) =~ ~s(data-ref="#{record}") end, 2_000, "the waiting record")
      Sanctum.TestContext.prove!(ctx, record)
      assert_push_event(view, "system_layer:resubmit", %{form: "system-layer-credential"}, 2_000)
      view |> form("#system-layer-credential", typed) |> render_submit()
      assert outcome(id) == :confirmed

      {:ok, entries} = Sanctum.Vault.list(ctx)
      entry = Enum.find(entries, &(&1.name == name))
      assert entry.provider_hint == "connect.test"

      assert entry.destination == %{
               "hosts" => ["api.connect.example"],
               "paths" => ["/v1/"],
               "scheme" => "https"
             }

      assert entry.attach_only == true

      # The grant is back, planned again, with the new entry bound.
      assert open_prompt(view) == "g-connect"

      wait_until(
        fn ->
          render(view)
          has_element?(view, ~s([data-test="grant-pick"][aria-pressed="true"]), name)
        end,
        2_000,
        "the grant planned again"
      )

      %{current: %{subject: %{decisions: decisions, preview: %{}}}} = layer_assigns(view)
      assert [%{"entry_id" => bound}] = decisions["bindings"]
      assert bound == entry.id

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-connect") == :confirmed
      assert entry.id in head_refs(local, name_ref)
    end

    test "a lifetime the person chose is pressed again when the grant comes back from Connect",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      n = System.unique_integer([:positive])
      attach = %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}

      dep =
        publish_reagent!(local, "layer-back-dep-#{n}", %{
          "needs" => %{
            "api_key" => %{
              "type" => "api_key:back-dep.test",
              "reason" => "to reach the dependency's service",
              "fields" => ["DEP_KEY"],
              "attach" => attach,
              "hosts" => ["api.back-dep.example"]
            }
          },
          "caps" => %{"egress" => %{"domains" => ["api.back-dep.example"]}}
        })

      app =
        publish_reagent!(local, "layer-back-app-#{n}", %{
          "dependencies" => %{"static" => [%{"ref" => dep}]},
          "needs" => %{
            "api_key" => %{
              "type" => "api_key:back.test",
              "reason" => "to call the app's service",
              "fields" => ["APP_KEY"],
              "attach" => attach,
              "hosts" => ["api.back.example"]
            }
          },
          "caps" => %{"egress" => %{"domains" => ["api.back.example"]}}
        })

      entry =
        entry!(local, %{
          provider_hint: "back.test",
          fields: %{"APP_KEY" => "sk-back"},
          destination: %{"hosts" => ["api.back.example"]}
        })

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-back", app)
      prompt(view, grant)
      assert has_element?(view, ~s([data-test="grant-pick"][aria-pressed="true"]), entry.name)

      click(view, ~s([data-row="credential"] [data-lifetime="1h"]))
      %{current: %{subject: %{decisions: before}}} = layer_assigns(view)
      assert [%{"lifetime" => %{"kind" => "until", "until" => until}}] = before["bindings"]

      # The dependency's need has nothing to meet it: Connect, then back.
      click(view, ~s([data-dep="#{dep}"] [data-test="grant-connect"]))
      id = open_prompt(view)
      assert "connect-" <> _ = id
      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome(id) == :dismissed
      assert open_prompt(view) == "g-back"
      render(view)

      # The sheet is drawn again, and presses the lifetime chosen before.
      assert has_element?(
               view,
               ~s([data-row="credential"] [data-lifetime="1h"][aria-pressed="true"])
             )

      refute has_element?(view, ~s([data-lifetime="standing"][aria-pressed="true"]))
      %{current: %{subject: %{decisions: after_back}}} = layer_assigns(view)
      assert [%{"lifetime" => %{"kind" => "until", "until" => ^until}}] = after_back["bindings"]
    end

    # The entry now holds every field the need reads by name, so it has an
    # automatic map, and the head's map names fields it no longer holds.
    for {variant, names, kept, asked} <- [
          {"one", ["MAP_KEY", "MAP_ORG", "Organisation"], %{"MAP_ORG" => "Organisation"},
           ["MAP_KEY"]},
          {"every", ["MAP_KEY", "MAP_ORG", "token"], %{}, ["MAP_KEY", "MAP_ORG"]}
        ] do
      @tag names: names, kept: kept, asked: asked
      test "a re-grant whose held map names #{variant} field the entry no longer holds asks " <>
             "for it again on the sheet, keeps the answers it can and holds Grant",
           %{view: view, ctx: ctx, names: names, kept: kept, asked: asked} do
        local = local_of(ctx)
        n = System.unique_integer([:positive])

        name_ref =
          publish_reagent!(local, "layer-stale-map-#{n}", %{
            "needs" => %{
              "api_key" => %{
                "type" => "api_key:map.test",
                "reason" => "to call the service with the key it reads",
                "fields" => ["MAP_KEY", "MAP_ORG"],
                "required" => true,
                "hosts" => ["api.map.example"]
              }
            },
            "caps" => %{"egress" => %{"domains" => ["api.map.example"]}}
          })

        entry =
          entry!(local, %{
            name: "My map key",
            fields: %{"API key" => "sk-map", "Organisation" => "org-map"},
            destination: %{"hosts" => ["api.map.example"]},
            disclose: true
          })

        {:ok, _} =
          commit_with!(local, name_ref, %{
            bindings: [
              %{
                need: "api_key",
                entry_id: entry.id,
                fields: %{"MAP_KEY" => "API key", "MAP_ORG" => "Organisation"}
              }
            ]
          })

        {1, _} =
          Arca.Repo.update_all(
            from(e in Arca.Schemas.VaultEntry,
              where: e.athanor_id == ^local.athanor_id and e.id == ^entry.id
            ),
            set: [field_names: Jason.encode!(names)]
          )

        {:ok, grant} =
          PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-stale-map", name_ref)

        assert grant.subject.decisions["bindings"] == []
        prompt(view, grant)

        question = &~s([data-test="grant-map-question"][data-field="#{&1}"])

        for need_field <- asked do
          assert has_element?(view, question.(need_field) <> ~s( option[value=""][selected]))
        end

        for {need_field, entry_field} <- kept do
          assert has_element?(
                   view,
                   question.(need_field) <> ~s( option[value="#{entry_field}"][selected])
                 )
        end

        assert has_element?(
                 view,
                 ~s([data-test="grant-map-due"]),
                 "Choose a field for each name before granting."
               )

        assert has_element?(view, ~s(button[phx-click="confirm"][disabled]))
        assert decisions_now(view)["bindings"] == []

        for need_field <- asked do
          view
          |> form(question.(need_field), %{"entry_field" => need_field})
          |> render_change()
        end

        render(view)
        refute has_element?(view, ~s([data-test="grant-map-due"]))
        refute has_element?(view, ~s(button[phx-click="confirm"][disabled]))

        assert [%{"entry_id" => bound, "fields" => fields}] = decisions_now(view)["bindings"]
        assert bound == entry.id
        assert fields == Map.merge(Map.new(asked, &{&1, &1}), kept)
      end
    end

    test "granting with a chosen map commits it", %{view: view, ctx: ctx} do
      local = local_of(ctx)
      n = System.unique_integer([:positive])

      # A need of two fields the entry holds under names of its own: no
      # automatic map, so the person chooses it.
      name_ref =
        publish_reagent!(local, "layer-map-#{n}", %{
          "needs" => %{
            "api_key" => %{
              "type" => "api_key:map.test",
              "reason" => "to call the service with the key it reads",
              "fields" => ["MAP_KEY", "MAP_ORG"],
              "required" => true,
              "hosts" => ["api.map.example"]
            }
          },
          "caps" => %{"egress" => %{"domains" => ["api.map.example"]}}
        })

      entry =
        entry!(local, %{
          name: "My map key",
          fields: %{"API key" => "sk-map", "Organisation" => "org-map"},
          destination: %{"hosts" => ["api.map.example"]},
          disclose: true
        })

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-map", name_ref)
      prompt(view, grant)

      assert has_element?(view, ~s([data-test="grant-held"]), "api.map.example: My map key")
      assert has_element?(view, ~s(button[phx-click="confirm"][disabled]))

      for {need_field, entry_field} <- [{"MAP_KEY", "API key"}, {"MAP_ORG", "Organisation"}] do
        view
        |> form(~s([data-test="grant-map-question"][data-field="#{need_field}"]), %{
          "entry_field" => entry_field
        })
        |> render_change()

        render(view)
      end

      refute has_element?(view, ~s(button[phx-click="confirm"][disabled]))
      map = %{"MAP_KEY" => "API key", "MAP_ORG" => "Organisation"}
      %{current: %{subject: %{decisions: decisions, preview: preview}}} = layer_assigns(view)
      assert [%{"entry_id" => bound, "fields" => ^map}] = decisions["bindings"]
      assert bound == entry.id
      assert [%{"values" => %{"fields" => ^map}}] = credential_rows(preview)

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-map") == :confirmed

      {_profile_id, head} = head_rows(local, name_ref)
      {:ok, blob} = Prima.Authority.Blob.parse(head.resolved_policy)
      {:ok, %{vault: vault}} = Prima.Authority.Blob.ingress(blob, name_ref)
      assert vault.projection == %{fields: map, scopes: []}

      # Granted again, the head's map is what the grant opens with.
      {:ok, again} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-map-2", name_ref)
      assert [%{"entry_id" => ^bound, "fields" => ^map}] = again.subject.decisions["bindings"]
    end

    test "a need the reagent reads itself is connected with disclosure on; dismissed, " <>
           "the grant comes back as it was",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)

      name_ref =
        publish_reagent!(local, "layer-reads-#{System.unique_integer([:positive])}", %{
          "needs" => %{
            "api_key" => %{
              "type" => "api_key:reads.test",
              "reason" => "to call the service with the key it reads",
              "fields" => ["READS_KEY", "READS_ORG"],
              "hosts" => ["api.reads.example"]
            }
          },
          "caps" => %{"egress" => %{"domains" => ["api.reads.example"]}}
        })

      # An attach-only entry for the need's host, which the need cannot take.
      _attached =
        entry!(local, %{
          provider_hint: "reads.test",
          fields: %{"READS_KEY" => "sk-attached"},
          destination: %{"hosts" => ["api.reads.example"]}
        })

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-reads", name_ref)
      prompt(view, grant)
      assert has_element?(view, ~s([data-test="grant-why"]), "attach-only")

      click(view, ~s([data-test="grant-connect"]))
      id = open_prompt(view)
      assert "connect-" <> _ = id

      # The need names two fields, so the key is stored under the default.
      assert has_element?(
               view,
               ~s(label[for="system-layer-secret"]),
               "API_KEY for your reads.test"
             )

      assert has_element?(view, ~s(input[name="disclose"][checked]))
      assert has_element?(view, ~s(input[name="destination_hosts"][value="api.reads.example"]))

      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome(id) == :dismissed
      assert open_prompt(view) == "g-reads"
      render(view)
      assert has_element?(view, ~s([data-test="grant-connect"]))
    end
  end

  # ---------------------------------------------------------------------------
  # Named accounts
  # ---------------------------------------------------------------------------

  describe "named accounts" do
    setup :signed_in

    # A dependency whose need attaches a named.test key, an app calling it
    # with a need of its own of the same provider, an app calling it with
    # none, and three keys that meet both needs, the first the default.
    defp named_world(ctx) do
      local = local_of(ctx)
      n = System.unique_integer([:positive])

      need = fn required ->
        %{
          "api_key" => %{
            "type" => "api_key:named.test",
            "reason" => "to reach the named service",
            "fields" => ["NAMED_KEY"],
            "required" => required,
            "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"},
            "hosts" => ["api.named.example"]
          }
        }
      end

      caps = %{"egress" => %{"domains" => ["api.named.example"]}}

      dep =
        publish_reagent!(local, "layer-named-dep-#{n}", %{"needs" => need.(true), "caps" => caps})

      optional_dep =
        publish_reagent!(local, "layer-named-optional-#{n}", %{
          "needs" => need.(false),
          "caps" => caps
        })

      app =
        publish_reagent!(local, "layer-named-app-#{n}", %{
          "needs" => need.(true),
          "caps" => caps,
          "dependencies" => %{"static" => [%{"ref" => dep}]}
        })

      caller =
        publish_reagent!(local, "layer-named-caller-#{n}", %{
          "dependencies" => %{"static" => [%{"ref" => dep}, %{"ref" => optional_dep}]}
        })

      [first, second, third] =
        for i <- 1..3 do
          entry!(local, %{
            name: "named key #{n}-#{i}",
            provider_hint: "named.test",
            fields: %{"NAMED_KEY" => "sk-named-#{i}"},
            destination: %{"hosts" => ["api.named.example"]}
          })
        end

      %{
        local: local,
        dep: dep,
        optional_dep: optional_dep,
        app: app,
        caller: caller,
        keys: {first, second, third}
      }
    end

    defp decisions_now(view) do
      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)
      decisions
    end

    defp account(edge, name \\ nil) do
      named = if name, do: ~s([data-account="#{name}"]), else: ""
      ~s([data-test="grant-account"][data-edge="#{edge}"]#{named})
    end

    # Name the account the row of `edge` now named `current` stands for.
    defp name_account(view, edge, current, name) do
      view
      |> form(account(edge, current) <> ~s( form[phx-change="name_account"]), %{"name" => name})
      |> render_change()

      render(view)
    end

    test "an account is added, named and removed on the app's own row and on a dependency's " <>
           "row; only a complete one is sent, and each is committed under its name",
         %{view: view, ctx: ctx} do
      %{local: local, app: app, dep: dep, keys: {first, second, third}} = named_world(ctx)

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-accounts", app)
      opened = grant.subject.decisions
      prompt(view, grant)

      # The app's own row: a new account has a name to give, no entry
      # pressed and standing pressed, and is no decision yet.
      click(view, ~s([data-test="grant-add-account"][data-edge="@ingress"]))
      assert has_element?(view, account("@ingress") <> ~s( input[name="name"]))

      refute has_element?(
               view,
               account("@ingress") <> ~s( [aria-pressed="true"][data-test="grant-account-pick"])
             )

      assert has_element?(
               view,
               account("@ingress") <> ~s( [data-lifetime="standing"][aria-pressed="true"])
             )

      assert decisions_now(view) == opened

      # An entry alone is not enough: the account needs its name.
      click(
        view,
        account("@ingress") <>
          ~s( [data-test="grant-account-pick"][phx-value-entry_id="#{second.id}"])
      )

      assert decisions_now(view) == opened

      # A name the binding key cannot carry says why and is not sent.
      name_account(view, "@ingress", "", "has|pipe")
      assert has_element?(view, account("@ingress") <> ~s( [data-test="grant-account-why"]))
      assert decisions_now(view) == opened

      name_account(view, "@ingress", "has|pipe", "Work")
      refute has_element?(view, account("@ingress") <> ~s( [data-test="grant-account-why"]))

      assert %{"need" => "api_key", "entry_id" => id, "name" => "Work"} =
               Enum.find(decisions_now(view)["bindings"], &(&1["name"] == "Work"))

      assert id == second.id

      # The dependency's row takes its own account, the same name allowed.
      click(view, ~s([data-test="grant-add-account"][data-edge="#{dep}"]))

      click(
        view,
        account(dep) <> ~s( [data-test="grant-account-pick"][phx-value-entry_id="#{third.id}"])
      )

      name_account(view, dep, "", "Work")
      click(view, account(dep, "Work") <> ~s( [data-lifetime="once"]))

      assert %{"dep" => ^dep, "from" => ^app, "entry_id" => id, "lifetime" => %{"kind" => "once"}} =
               Enum.find(decisions_now(view)["selections"], &(&1["name"] == "Work"))

      assert id == third.id

      # A second account of one name on one edge is refused in the row.
      click(view, ~s([data-test="grant-add-account"][data-edge="#{dep}"]))
      name_account(view, dep, "", "work")

      assert has_element?(
               view,
               account(dep, "work") <> ~s( [data-test="grant-account-why"]),
               "Another account"
             )

      click(view, account(dep, "work") <> ~s( [data-test="grant-account-remove"]))
      refute has_element?(view, account(dep, "work"))

      # Removed, the app's account is no longer sent.
      click(view, account("@ingress") <> ~s( [data-test="grant-account-remove"]))
      refute has_element?(view, account("@ingress"))
      refute Enum.any?(decisions_now(view)["bindings"], &Map.has_key?(&1, "name"))

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-accounts") == :confirmed

      {_profile, head} = head_rows(local, app)

      assert %{
               "#{app}|@ingress|default" => first.id,
               "#{app}|#{dep}|default" => first.id,
               "#{app}|#{dep}|name:Work" => third.id
             } == Map.new(head.vault_refs, &{&1.binding_key, &1.vault_entry_id})
    end

    test "adding an account beside a lent default first switches the default to the entry " <>
           "its lender lends, under the lender's field map",
         %{view: view, ctx: ctx} do
      %{local: local, caller: caller, dep: dep, keys: {first, _second, _third}} = named_world(ctx)

      # The lender binds its key under a map that renames the field, which
      # the switched default keeps.
      lent =
        entry!(local, %{
          name: "named key renamed",
          provider_hint: "named.test",
          fields: %{"NAMED_KEY" => "sk-named", "ALT_KEY" => "sk-alt"},
          destination: %{"hosts" => ["api.named.example"]}
        })

      {:ok, _} =
        commit_with!(local, dep, %{
          bindings: [%{need: "api_key", entry_id: lent.id, fields: %{"NAMED_KEY" => "ALT_KEY"}}]
        })

      {:ok, _} = commit_with!(local, caller, %{selections: [%{dep: dep, label: "default"}]})

      # Opened for an account, the default is switched before the prompt shows.
      {:ok, for_account} =
        PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-lent-account", caller,
          account: %{name: "Home", dep: dep}
        )

      assert %{"entry_id" => lent_id, "fields" => %{"NAMED_KEY" => "ALT_KEY"}} =
               Enum.find(for_account.subject.decisions["selections"], &is_nil(&1["name"]))

      assert lent_id == lent.id

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-lent", caller)
      assert [%{"label" => "default"}] = grant.subject.decisions["selections"]
      prompt(view, grant)

      click(view, ~s([data-test="grant-add-account"][data-edge="#{dep}"]))

      assert [%{"dep" => ^dep, "entry_id" => lent_id, "fields" => fields}] =
               decisions_now(view)["selections"]

      assert lent_id == lent.id
      assert fields == %{"NAMED_KEY" => "ALT_KEY"}

      assert has_element?(
               view,
               ~s([data-dep="#{dep}"] [data-test="grant-lent-switched"]),
               "not lent by default"
             )

      assert has_element?(view, account(dep))

      click(
        view,
        account(dep) <> ~s( [data-test="grant-account-pick"][phx-value-entry_id="#{first.id}"])
      )

      name_account(view, dep, "", "Home")

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-lent") == :confirmed

      {_profile, head} = head_rows(local, caller)

      assert %{"#{caller}|#{dep}|default" => lent.id, "#{caller}|#{dep}|name:Home" => first.id} ==
               Map.new(head.vault_refs, &{&1.binding_key, &1.vault_entry_id})
    end

    test "a named head binding reopens on its own row with its lifetime; one whose until has " <>
           "passed opens unpressed and is granted again by choosing one",
         %{view: view, ctx: ctx} do
      %{local: local, caller: caller, dep: dep, keys: {first, second, third}} = named_world(ctx)
      later = DateTime.utc_now() |> DateTime.add(7200) |> DateTime.truncate(:second)
      soon = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)

      {:ok, _} =
        commit_with!(local, caller, %{
          selections: [
            %{dep: dep, entry_id: first.id},
            %{
              dep: dep,
              entry_id: second.id,
              name: "Later",
              lifetime: %{kind: "until", until: DateTime.to_iso8601(later)}
            },
            %{
              dep: dep,
              entry_id: third.id,
              name: "Work",
              lifetime: %{kind: "until", until: DateTime.to_iso8601(soon)}
            }
          ]
        })

      # Work's hour has gone by.
      {_profile_id, head} = head_rows(local, caller)

      {1, _} =
        Arca.Repo.update_all(
          from(r in Arca.Schemas.ConsentVaultRef,
            where:
              r.athanor_id == ^local.athanor_id and r.consent_id == ^head.id and
                r.binding_key == ^"#{caller}|#{dep}|name:Work"
          ),
          set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
        )

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-named-head", caller)

      assert Enum.map(grant.subject.decisions["selections"], &{&1["entry_id"], &1["name"]}) ==
               [{first.id, nil}, {second.id, "Later"}]

      prompt(view, grant)

      # Each account reopens on its own row, its name fixed and its entry
      # pressed: Later on its own time, Work with nothing pressed, saying why.
      refute has_element?(view, account(dep, "Later") <> ~s( input[name="name"]))

      assert has_element?(
               view,
               account(dep, "Later") <>
                 ~s( [data-test="grant-account-pick"][aria-pressed="true"][phx-value-entry_id="#{second.id}"])
             )

      assert has_element?(
               view,
               account(dep, "Later") <> ~s( [data-lifetime="kept"][aria-pressed="true"])
             )

      assert has_element?(view, account(dep, "Work"), "has passed")
      refute has_element?(view, account(dep, "Work") <> ~s( [data-lifetime][aria-pressed="true"]))

      click(view, account(dep, "Work") <> ~s( [data-lifetime="1h"]))

      assert %{"entry_id" => id, "lifetime" => %{"kind" => "until", "until" => until}} =
               Enum.find(decisions_now(view)["selections"], &(&1["name"] == "Work"))

      assert id == third.id
      {:ok, at, 0} = DateTime.from_iso8601(until)
      assert_in_delta DateTime.diff(at, DateTime.utc_now()), 3600, 60

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-named-head") == :confirmed

      {_profile, head} = head_rows(local, caller)
      rows = Map.new(head.vault_refs, &{&1.binding_key, &1})

      assert %{lifetime_kind: "until", expires_at: expires_at} =
               rows["#{caller}|#{dep}|name:Work"]

      assert DateTime.compare(DateTime.truncate(expires_at, :second), at) == :eq
      assert %{lifetime_kind: "until"} = rows["#{caller}|#{dep}|name:Later"]
    end

    # The app's own default granted until a time now passed, and a grant
    # asked for an account it has no binding for: the home grants no
    # account beside no default, so the account's pick is kept and waits
    # for the default's lifetime, chosen before or after it, and the grant
    # then binds both.
    for order <- [:pick_first, :lifetime_first] do
      test "an account picked beside a default whose until has passed is kept, waits for the " <>
             "default's lifetime and is granted with it (#{order})",
           %{view: view, ctx: ctx} do
        %{local: local, app: app, dep: dep, keys: {first, second, _third}} = named_world(ctx)
        ahead = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)

        {:ok, %{revision: 1}} =
          commit_with!(local, app, %{
            bindings: [
              %{
                need: "api_key",
                entry_id: first.id,
                lifetime: %{kind: "until", until: DateTime.to_iso8601(ahead)}
              }
            ],
            selections: [%{dep: dep, entry_id: first.id}]
          })

        # The default's hour has gone by.
        {_profile_id, head} = head_rows(local, app)

        {1, _} =
          Arca.Repo.update_all(
            from(r in Arca.Schemas.ConsentVaultRef,
              where:
                r.athanor_id == ^local.athanor_id and r.consent_id == ^head.id and
                  r.binding_key == ^"#{app}|@ingress|default"
            ),
            set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
          )

        id = "g-awaits-#{unquote(order)}"

        {:ok, grant} =
          PrismWeb.SystemLayer.grant_prompt(view_context(view), id, app,
            account: %{name: "Personal"}
          )

        prompt(view, grant)
        assert has_element?(view, ~s([data-test="grant-lifetime-pending"]), "has passed")

        personal = account("@ingress", "Personal")

        picked =
          personal <> ~s( [data-test="grant-account-pick"][phx-value-entry_id="#{second.id}"])

        pick = fn -> click(view, picked) end

        lifetime = fn ->
          click(view, ~s([data-test="grant-lifetime-pending"] [data-lifetime="standing"]))
        end

        if unquote(order) == :pick_first do
          pick.()

          # Kept, refused nowhere, sent nowhere, and Grant waits.
          assert has_element?(view, picked <> ~s([aria-pressed="true"]))
          refute has_element?(view, ~s([data-test="grant-refusal"]))
          refute render(view) =~ "beside no default"
          assert has_element?(view, ~s(button[phx-click="confirm"][disabled]))
          assert decisions_now(view)["bindings"] == []

          lifetime.()
        else
          lifetime.()
          pick.()
        end

        assert has_element?(view, picked <> ~s([aria-pressed="true"]))
        refute has_element?(view, ~s([data-test="grant-refusal"]))
        refute has_element?(view, ~s(button[phx-click="confirm"][disabled]))
        view |> element(~s(button[phx-click="confirm"])) |> render_click()
        assert outcome(id) == :confirmed

        {_profile, head} = head_rows(local, app)
        assert head.revision == 2

        standing = %{
          lifetime_kind: "standing",
          expires_at: nil,
          share_id: nil,
          via_label: nil,
          consumed_by_root: nil
        }

        assert Map.new(head.vault_refs, fn ref ->
                 {ref.binding_key,
                  Map.take(ref, [
                    :vault_entry_id,
                    :lifetime_kind,
                    :expires_at,
                    :share_id,
                    :via_label,
                    :consumed_by_root
                  ])}
               end) == %{
                 "#{app}|@ingress|default" => Map.put(standing, :vault_entry_id, first.id),
                 "#{app}|@ingress|name:Personal" => Map.put(standing, :vault_entry_id, second.id),
                 "#{app}|#{dep}|default" => Map.put(standing, :vault_entry_id, first.id)
               }
      end
    end

    test "a grant asked for an account opens on that account's row: beside a default, a lent " <>
           "default and none, and on the app's own calls",
         %{view: view, ctx: ctx} do
      %{local: local, app: app, caller: caller, dep: dep, optional_dep: optional, keys: keys} =
        named_world(ctx)

      {first, second, _third} = keys

      # Beside a default: the grant opens as it would, with a new row of
      # that name, no entry pressed, standing pressed.
      {:ok, grant} =
        PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-ask-default", caller,
          account: %{name: "Work", dep: dep}
        )

      assert grant.subject.account == %{name: "Work", dep: dep, from: nil, need: nil}
      assert [%{"dep" => ^dep, "entry_id" => default}] = grant.subject.decisions["selections"]
      assert default == first.id

      prompt(view, grant)
      assert has_element?(view, account(dep, "Work"))
      refute has_element?(view, account(dep, "Work") <> ~s( input[name="name"]))

      refute has_element?(
               view,
               account(dep, "Work") <> ~s( [data-test="grant-account-pick"][aria-pressed="true"])
             )

      assert has_element?(
               view,
               account(dep, "Work") <> ~s( [data-lifetime="standing"][aria-pressed="true"])
             )

      click(
        view,
        account(dep, "Work") <>
          ~s( [data-test="grant-account-pick"][phx-value-entry_id="#{second.id}"])
      )

      assert %{"entry_id" => id} =
               Enum.find(decisions_now(view)["selections"], &(&1["name"] == "Work"))

      assert id == second.id
      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("g-ask-default") == :dismissed

      # With no default: an optional need binds none, and the account's row
      # is offered beside it.
      {:ok, grant} =
        PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-ask-none", caller,
          account: %{name: "Work", dep: optional}
        )

      refute Enum.any?(grant.subject.decisions["selections"], &(&1["dep"] == optional))
      prompt(view, grant)
      assert has_element?(view, account(optional, "Work"))
      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("g-ask-none") == :dismissed

      # The app's own calls, its one credential need.
      {:ok, grant} =
        PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-ask-own", app,
          account: %{name: "Work"}
        )

      prompt(view, grant)
      assert has_element?(view, account("@ingress", "Work"))
      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("g-ask-own") == :dismissed

      # An account the plan has no edge for: the grant opens without it,
      # and says why.
      {:ok, grant} =
        PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-ask-nowhere", caller,
          account: %{name: "Work", dep: "r:local.nowhere"}
        )

      prompt(view, grant)
      refute has_element?(view, ~s([data-test="grant-account"][data-account="Work"]))

      assert has_element?(
               view,
               ~s([data-test="grant-needs"] [data-test="grant-refusal"]),
               "r:local.nowhere"
             )

      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("g-ask-nowhere") == :dismissed

      # Beside a lent default: the default is switched to the lender's entry
      # before the grant is previewed, and the row says so.
      {:ok, _} = commit_with!(local, dep, %{bindings: [%{need: "api_key", entry_id: second.id}]})
      {:ok, _} = commit_with!(local, caller, %{selections: [%{dep: dep, label: "default"}]})

      {:ok, grant} =
        PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-ask-lent", caller,
          account: %{name: "Work", dep: dep}
        )

      assert [%{"dep" => ^dep, "entry_id" => lent}] = grant.subject.decisions["selections"]
      assert lent == second.id

      assert [%{"values" => %{"source" => "own"}}] =
               Enum.filter(credential_rows(grant.subject.preview), &(&1["values"]["edge"] == dep))

      prompt(view, grant)
      assert has_element?(view, account(dep, "Work"))

      assert has_element?(
               view,
               ~s([data-dep="#{dep}"] [data-test="grant-lent-switched"]),
               "not lent by default"
             )
    end
  end

  describe "a re-grant's narrowing" do
    # A re-grant opens on the narrowing its head holds (`profile.plan`'s
    # `head_narrowing`), never wider: what the head narrowed off opens
    # off, and so does what the reagent newly asks for. A first grant
    # opens on the ask.
    setup :signed_in

    # A reagent whose own calls take a key, asking for `methods` on its
    # one domain, at `version`.
    defp asking_methods!(local, name, version, methods),
      do: asking!(local, name, version, ["api.regrant.example"], methods)

    # The same reagent asking for `methods` on `domains`.
    defp asking!(local, name, version, domains, methods),
      do:
        asking_caps!(local, name, version, %{
          "egress" => %{"domains" => domains, "methods" => methods}
        })

    # The same reagent asking for `caps`, its manifest naming `extra` too;
    # its key is for the hosts of `caps`' egress domains.
    defp asking_caps!(local, name, version, caps, extra \\ %{}) do
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: name,
            version: version,
            description: "A reagent asking for methods",
            manifest:
              Jason.encode!(
                Map.merge(
                  %{
                    "needs" => %{
                      "api_key" => %{
                        "type" => "api_key:regrant.test",
                        "reason" => "to reach the regrant service",
                        "fields" => ["REGRANT_KEY"],
                        "required" => true,
                        "attach" => %{
                          "in" => "header",
                          "name" => "x-api-key",
                          "template" => "{value}"
                        },
                        "hosts" => caps["egress"]["domains"]
                      }
                    },
                    "caps" => caps
                  },
                  extra
                )
              )
          },
          unit_files: @wit
        )

      "r:local.#{name}"
    end

    # What the head of `app`'s profile grants `node`: its resources, as the
    # node's edge in the stored policy grants them, and its limits.
    defp held(local, app, node) do
      {_profile_id, head} = head_rows(local, app)
      %{"nodes" => nodes} = Jason.decode!(head.resolved_policy)

      %{
        resources: Sanctum.Consent.BlobBuilder.node_resources(nodes, app, node),
        limits: get_in(nodes, [node, "limits"])
      }
    end

    # The checkbox the sheet draws for one value of `node`'s `field`.
    defp value_box(node, field, value),
      do:
        ~s(input[phx-value-node="#{node}"][phx-value-field="#{field}"][phx-value-choice="#{value}"])

    defp regrant_key!(local, hosts \\ ["api.regrant.example"]) do
      entry!(local, %{
        name: "regrant key #{System.unique_integer([:positive])}",
        provider_hint: "regrant.test",
        fields: %{"REGRANT_KEY" => "sk-regrant"},
        destination: %{"hosts" => hosts}
      })
    end

    defp egress_domains(%{rows: rows}) do
      for %{"kind" => "egress", "values" => values} <- rows, do: values["domains"]
    end

    # The checkbox the sheet draws for one egress method.
    defp method_box(method),
      do: ~s(input[phx-value-field="methods"][phx-value-choice="#{method}"])

    defp egress_methods(%{rows: rows}) do
      for %{"kind" => "egress", "values" => values} <- rows, do: values["methods"]
    end

    test "a GET-only grant reopened for an account opens at GET only, and committed " <>
           "unchanged grants GET only",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)

      app =
        asking_methods!(
          local,
          "layer-regrant-#{System.unique_integer([:positive])}",
          "0.1.0",
          ~w(GET POST)
        )

      key = regrant_key!(local)
      get_only = %{app => %{"egress" => %{"methods" => ["GET"]}}}

      {:ok, %{revision: 1}} =
        commit_with!(local, app, %{
          bindings: [%{need: "api_key", entry_id: key.id}],
          subset: get_only
        })

      {_profile_id, granted} = head_rows(local, app)

      {:ok, grant} =
        PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-regrant", app,
          account: %{name: "Work"}
        )

      assert grant.subject.decisions["subset"] == get_only
      assert egress_methods(grant.subject.preview) == [["GET"]]

      prompt(view, grant)
      assert has_element?(view, account("@ingress", "Work"))
      assert has_element?(view, method_box("GET") <> "[checked]")
      assert has_element?(view, method_box("POST"))
      refute has_element?(view, method_box("POST") <> "[checked]")

      # Confirmed as it opened: the head's grant again, whole.
      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-regrant") == :confirmed

      {_profile_id, regranted} = head_rows(local, app)
      assert regranted.revision == 2
      assert regranted.resolved_policy == granted.resolved_policy
      {_head, ingress, _limits} = head!(local, app)
      assert ingress.egress.methods == ["GET"]
    end

    test "a method newly asked for opens off, is listed as what changed, and is granted " <>
           "only when the person widens to it",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      name = "layer-new-method-#{System.unique_integer([:positive])}"
      app = asking_methods!(local, name, "0.1.0", ~w(GET))
      key = regrant_key!(local)

      {:ok, %{revision: 1}} =
        commit_with!(local, app, %{bindings: [%{need: "api_key", entry_id: key.id}]})

      # A release asking for POST too.
      asking_methods!(local, name, "0.2.0", ~w(GET POST))

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-new-method", app)

      assert grant.subject.decisions["subset"] == %{app => %{"egress" => %{"methods" => ["GET"]}}}
      assert egress_methods(grant.subject.preview) == [["GET"]]

      prompt(view, grant)
      assert has_element?(view, method_box("GET") <> "[checked]")
      refute has_element?(view, method_box("POST") <> "[checked]")

      assert has_element?(
               view,
               ~s([data-test="grant-delta"] li),
               "asks for POST, which your grant does not give"
             )

      # Widened by the person, the narrowing drops and the preview grants it.
      click(view, method_box("POST"))
      refute Map.has_key?(decisions_now(view), "subset")
      assert has_element?(view, method_box("POST") <> "[checked]")

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-new-method") == :confirmed
      {_head, ingress, _limits} = head!(local, app)
      assert Enum.sort(ingress.egress.methods) == ["GET", "POST"]
    end

    # A narrowing grants part of the current ask: a domain the head granted
    # and the release no longer asks for opens as nothing, never as a
    # refusal, and the grant is the ask's.
    test "a release dropping a domain the head granted opens on the ask, and commits it",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      name = "layer-dropped-#{System.unique_integer([:positive])}"
      both = ["a.regrant.example", "b.regrant.example"]
      app = asking!(local, name, "0.1.0", both, ~w(GET))
      key = regrant_key!(local, both)

      {:ok, %{revision: 1}} =
        commit_with!(local, app, %{bindings: [%{need: "api_key", entry_id: key.id}]})

      asking!(local, name, "0.2.0", ["a.regrant.example"], ~w(GET))

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-dropped", app)

      assert grant.subject.plan.head_narrowing == %{}
      refute Map.has_key?(grant.subject.decisions, "subset")
      assert egress_domains(grant.subject.preview) == [["a.regrant.example"]]
      refute Map.has_key?(grant.subject, :suggestion_refused)

      prompt(view, grant)
      refute has_element?(view, ~s([data-test="grant-refusal"]))

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-dropped") == :confirmed

      {_head, ingress, _limits} = head!(local, app)
      assert ingress.egress.domains == ["a.regrant.example"]
    end

    test "a GET-only head on a release that drops a domain and adds POST opens on the " <>
           "remaining domain, GET only, with POST off and listed as new",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      name = "layer-changed-#{System.unique_integer([:positive])}"
      both = ["a.regrant.example", "b.regrant.example"]
      app = asking!(local, name, "0.1.0", both, ~w(GET))
      key = regrant_key!(local, both)

      {:ok, %{revision: 1}} =
        commit_with!(local, app, %{bindings: [%{need: "api_key", entry_id: key.id}]})

      asking!(local, name, "0.2.0", ["a.regrant.example"], ~w(GET POST))

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-changed", app)

      get_only = %{app => %{"egress" => %{"methods" => ["GET"]}}}
      assert grant.subject.decisions["subset"] == get_only
      assert egress_domains(grant.subject.preview) == [["a.regrant.example"]]
      assert egress_methods(grant.subject.preview) == [["GET"]]

      prompt(view, grant)
      refute has_element?(view, ~s([data-test="grant-refusal"]))
      assert has_element?(view, method_box("GET") <> "[checked]")
      refute has_element?(view, method_box("POST") <> "[checked]")

      assert has_element?(
               view,
               ~s([data-test="grant-delta"] li),
               "asks for POST, which your grant does not give"
             )

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-changed") == :confirmed

      {_head, ingress, _limits} = head!(local, app)
      assert ingress.egress.domains == ["a.regrant.example"]
      assert ingress.egress.methods == ["GET"]
    end

    test "a first grant opens on the methods asked for", %{view: view, ctx: ctx} do
      local = local_of(ctx)

      app =
        asking_methods!(
          local,
          "layer-first-#{System.unique_integer([:positive])}",
          "0.1.0",
          ~w(GET POST)
        )

      regrant_key!(local)

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-first", app)

      refute Map.has_key?(grant.subject.decisions, "subset")
      assert [methods] = egress_methods(grant.subject.preview)
      assert Enum.sort(methods) == ["GET", "POST"]

      prompt(view, grant)
      assert has_element?(view, method_box("GET") <> "[checked]")
      assert has_element?(view, method_box("POST") <> "[checked]")
    end

    test "a rate limit narrowed on the head reopens as its overlap with a release's ask, and " <>
           "commits no larger a burst and no faster a rate than either",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      name = "layer-rate-#{System.unique_integer([:positive])}"

      caps = fn rate ->
        %{
          "egress" => %{"domains" => ["api.regrant.example"], "methods" => ["GET"]},
          "limits" => %{"rate_limit" => rate}
        }
      end

      app = asking_caps!(local, name, "0.1.0", caps.(%{"requests" => 100, "window" => "1m"}))
      key = regrant_key!(local)

      {:ok, %{revision: 1}} =
        commit_with!(local, app, %{
          bindings: [%{need: "api_key", entry_id: key.id}],
          subset: %{app => %{"limits" => %{"rate_limit" => %{"requests" => 50}}}}
        })

      # 40 per ten seconds is 240 a minute, faster than the head's 50.
      asking_caps!(local, name, "0.2.0", caps.(%{"requests" => 40, "window" => "10s"}))

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-rate", app)

      assert grant.subject.decisions["subset"] == %{
               app => %{"limits" => %{"rate_limit" => %{"window" => "1m"}}}
             }

      assert for(
               %{"kind" => "limits", "values" => values} <- grant.subject.preview.rows,
               do: values["rate_limit"]
             ) == [%{"requests" => 40, "window" => "1m"}]

      prompt(view, grant)
      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-rate") == :confirmed

      assert held(local, app, app).limits["rate_limit"] == %{"requests" => 40, "window" => "1m"}
    end

    test "a dependency a release adds opens granting none of what it asks, and is granted " <>
           "only as the person ticks it",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      n = System.unique_integer([:positive])
      dep = "r:local.layer-added-dep-#{n}"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          @wasm,
          %{
            name: "layer-added-dep-#{n}",
            version: "0.1.0",
            description: "A dependency a release adds",
            manifest:
              Jason.encode!(%{
                "caps" => %{
                  "egress" => %{"domains" => ["api.dep.example"], "methods" => ~w(GET DELETE)}
                }
              })
          },
          unit_files: @wit
        )

      name = "layer-adding-#{n}"
      caps = %{"egress" => %{"domains" => ["api.regrant.example"], "methods" => ~w(GET POST)}}
      app = asking_caps!(local, name, "0.1.0", caps)
      key = regrant_key!(local)
      get_only = %{"egress" => %{"methods" => ["GET"]}}

      {:ok, %{revision: 1}} =
        commit_with!(local, app, %{
          bindings: [%{need: "api_key", entry_id: key.id}],
          subset: %{app => get_only}
        })

      asking_caps!(local, name, "0.2.0", caps, %{
        "dependencies" => %{"static" => [%{"ref" => dep}]}
      })

      none = %{"egress" => %{"domains" => [], "methods" => [], "schemes" => []}}

      # Opened and confirmed as it opens: the dependency is granted nothing.
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-added", app)
      assert grant.subject.decisions["subset"] == %{app => get_only, dep => none}
      prompt(view, grant)

      # Listed after the app's own as a new dependency, with what it asks.
      assert delta_groups(view) == [
               {app, "", ["Network methods: asks for POST, which your grant does not give"]},
               {dep, "New dependency #{dep}",
                [
                  "Network domains: asks for api.dep.example, which your grant does not give",
                  "Network methods: asks for DELETE, GET, which your grant does not give",
                  "Network schemes: asks for https, which your grant does not give"
                ]}
             ]

      for {field, value} <- [
            {"domains", "api.dep.example"},
            {"methods", "GET"},
            {"schemes", "https"}
          ] do
        assert has_element?(view, value_box(dep, field, value))
        refute has_element?(view, value_box(dep, field, value) <> "[checked]")
      end

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-added") == :confirmed

      %{resources: %{"egress" => egress}} = held(local, app, dep)
      assert {egress["domains"], egress["methods"], egress["schemes"]} == {[], [], []}

      # Opened again, the person ticks the dependency's domain, GET and
      # https: that is what it is granted.
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-ticked", app)
      assert grant.subject.decisions["subset"] == %{app => get_only, dep => none}
      prompt(view, grant)

      click(view, value_box(dep, "domains", "api.dep.example"))
      click(view, value_box(dep, "methods", "GET"))
      click(view, value_box(dep, "schemes", "https"))
      assert decisions_now(view)["subset"] == %{app => get_only, dep => get_only}

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-ticked") == :confirmed

      %{resources: %{"egress" => egress}} = held(local, app, dep)
      assert {egress["domains"], egress["methods"]} == {["api.dep.example"], ["GET"]}

      # The dependency's release asks for PATCH too: it opens off, and is
      # listed under the dependency, never as the app's own.
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          @wasm,
          %{
            name: "layer-added-dep-#{n}",
            version: "0.2.0",
            description: "A dependency a release adds",
            manifest:
              Jason.encode!(%{
                "caps" => %{
                  "egress" => %{
                    "domains" => ["api.dep.example"],
                    "methods" => ~w(GET DELETE PATCH)
                  }
                }
              })
          },
          unit_files: @wit
        )

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-patch", app)
      assert grant.subject.decisions["subset"] == %{app => get_only, dep => get_only}
      prompt(view, grant)
      refute has_element?(view, value_box(dep, "methods", "PATCH") <> "[checked]")

      assert delta_groups(view) == [
               {app, "", ["Network methods: asks for POST, which your grant does not give"]},
               {dep, dep,
                ["Network methods: asks for DELETE, PATCH, which your grant does not give"]}
             ]

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-patch") == :confirmed

      # A release of the app that no longer uses the dependency: listed as
      # no longer used, with what the head granted it.
      asking_caps!(local, name, "0.3.0", caps)
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-dropped", app)
      prompt(view, grant)

      assert delta_groups(view) == [
               {app, "", ["Network methods: asks for POST, which your grant does not give"]},
               {dep, "No longer used: #{dep}",
                [
                  "Network domains: no longer asks for api.dep.example",
                  "Network methods: no longer asks for GET",
                  "Network schemes: no longer asks for https"
                ]}
             ]
    end

    # What changed since the grant as the open sheet shows it: each node's
    # group, its heading and its lines.
    defp delta_groups(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="grant-delta"] [data-test="grant-delta-node"]))
      |> Enum.map(fn group ->
        heading = LazyHTML.query(group, ~s([data-test="grant-delta-heading"]))

        {group |> LazyHTML.attribute("data-node") |> List.first(), squish(LazyHTML.text(heading)),
         group |> LazyHTML.query("li") |> Enum.map(&squish(LazyHTML.text(&1)))}
      end)
    end

    defp squish(text), do: text |> String.split() |> Enum.join(" ")

    # A head is read as every head's bytes are: a policy that does not
    # decode, one whose bytes fail their stored digest though they decode
    # and grant more than was committed, and one whose nodes are no nodes
    # under its own digest each leave the narrowing unknown. The person
    # reads the refusal where the grant was asked for: on the thread pane
    # of the turn whose launch named the account.
    test "a grant whose stored policy cannot be read is refused, and the person reads why",
         %{view: view, ctx: ctx, conn: conn, user: user} do
      local = local_of(ctx)

      app =
        asking_methods!(
          local,
          "layer-damaged-#{System.unique_integer([:positive])}",
          "0.1.0",
          ~w(GET POST)
        )

      key = regrant_key!(local)

      {:ok, _} =
        commit_with!(local, app, %{
          bindings: [%{need: "api_key", entry_id: key.id}],
          subset: %{app => %{"egress" => %{"methods" => ["GET"]}}}
        })

      {profile_id, head} = head_rows(local, app)

      widened =
        String.replace(head.resolved_policy, ~s("methods":["GET"]), ~s("methods":["GET","POST"]))

      assert widened != head.resolved_policy
      not_nodes = Jason.encode!(%{"nodes" => %{app => "x"}})

      athanor = seated_athanor()
      conn = log_in_user(conn, user, claim: false, athanor_id: athanor.id)
      {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(local))
      {panel, pane} = panel_pane(conn, thread.id)

      refused =
        "Cannot ask for this grant: The stored profile is damaged and cannot be used."

      for changes <- [
            [resolved_policy: "not a blob"],
            [resolved_policy: widened],
            [resolved_policy: not_nodes, blob_digest: Prima.Digest.sha256(not_nodes)]
          ] do
        :ok = Sanctum.Test.ConsentFixtures.hand_edit_head!(local, profile_id, changes)

        assert PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-damaged", app,
                 account: %{name: "Work"}
               ) == {:error, {:corrupt, {:profile, profile_id}}}

        # A launch naming the account asks for it on the pane.
        render_click(pane, "lv:clear-flash", %{"key" => "error"})
        refute render(pane) =~ refused

        send(pane.pid, %Cyfr.Bus.ThreadEvent{
          athanor_id: athanor.id,
          thread_id: thread.id,
          kind: :consent_required,
          data: %{ref: app, user_id: user.user_id, account: %{name: "Work"}}
        })

        assert render(pane) =~ refused, inspect(changes)
        refute has_element?(panel, ~s(#system-layer-panel-dialog [data-kind="grant"]))
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # The limits form shows a rate as its count; a re-grant whose rate
    # opened as the overlap of the head's and the ask's (a longer window
    # than the ask's) keeps that window when the person lowers another
    # limit, so the commit is never a faster rate than the head allowed.
    test "a re-grant whose rate opened as the overlap keeps it when the person lowers the timeout",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      name = "rate-form-#{System.unique_integer([:positive])}"

      caps = fn rate ->
        %{
          "egress" => %{"domains" => ["api.regrant.example"], "methods" => ["GET"]},
          "limits" => %{"rate_limit" => rate, "timeout" => "1m"}
        }
      end

      app = asking_caps!(local, name, "0.1.0", caps.(%{"requests" => 100, "window" => "1m"}))
      key = regrant_key!(local)

      {:ok, _} =
        commit_with!(local, app, %{
          bindings: [%{need: "api_key", entry_id: key.id}],
          subset: %{app => %{"limits" => %{"rate_limit" => %{"requests" => 50}}}}
        })

      # 40 per ten seconds is 240 a minute; the head allows 50 a minute.
      asking_caps!(local, name, "0.2.0", caps.(%{"requests" => 40, "window" => "10s"}))
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-rate-form", app)
      prompt(view, grant)

      view
      |> form(~s(form[phx-submit="set_limits"]), %{"limits" => %{"timeout" => "30s"}})
      |> render_submit()

      render(view)
      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-rate-form") == :confirmed

      limits = held(local, app, app).limits
      assert limits["rate_limit"] == %{"requests" => 40, "window" => "1m"}
      assert limits["timeout"] == "30s"
    end

    # A release that lands while the sheet is open moves the ask under it:
    # the commit is refused, the sheet plans again, and it opens again on
    # the grant as it stands against the new ask, never carrying the old
    # narrowing onto what the release added.
    test "a method a release asks for while the sheet is open stays off after the sheet plans again",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      name = "moved-method-#{System.unique_integer([:positive])}"
      app = asking_methods!(local, name, "0.1.0", ~w(GET POST))
      key = regrant_key!(local)
      {:ok, _} = commit_with!(local, app, %{bindings: [%{need: "api_key", entry_id: key.id}]})

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-moved-method", app)
      prompt(view, grant)
      refute has_element?(view, ~s([data-test="grant-moved"]))
      asking_methods!(local, name, "0.2.0", ~w(GET POST PATCH))

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert {:refused, _} = outcome("g-moved-method")
      render(view)
      assert has_element?(view, ~s([data-test="grant-moved"]))

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-moved-method") == :confirmed
      assert Enum.sort(held(local, app, app).resources["egress"]["methods"]) == ~w(GET POST)
    end

    # A reagent taking a required key and an optional one the person can
    # connect from the sheet ("Paste your <provider> API key"), asking
    # for `methods` on both domains.
    defp connectable!(local, name, version, methods, extra \\ %{}) do
      attach = fn header -> %{"in" => "header", "name" => header, "template" => "{value}"} end

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: name,
            version: version,
            description: "a reagent with a key to connect",
            manifest:
              Jason.encode!(
                Map.merge(
                  %{
                    "needs" => %{
                      "api_key" => %{
                        "type" => "api_key:regrant.test",
                        "reason" => "to reach the regrant service",
                        "fields" => ["REGRANT_KEY"],
                        "required" => true,
                        "attach" => attach.("x-api-key"),
                        "hosts" => ["api.regrant.example"]
                      },
                      "other_key" => %{
                        "type" => "api_key:other3.test",
                        "reason" => "to reach the other service",
                        "fields" => ["OTHER_KEY"],
                        "required" => false,
                        "attach" => attach.("x-other-key"),
                        "hosts" => ["api.other3.example"]
                      }
                    },
                    "caps" => %{
                      "egress" => %{
                        "domains" => ["api.regrant.example", "api.other3.example"],
                        "methods" => methods
                      }
                    }
                  },
                  extra
                )
              )
          },
          unit_files: @wit
        )

      "r:local.#{name}"
    end

    # Connects the optional key through the layer's credential prompt;
    # `meanwhile` runs while that prompt is open, before the sheet's walk
    # returns with the entry and plans again. Over the same ask and grant
    # the sheet keeps the entry picked (`:picked`); when `meanwhile` moved
    # either, it opens again as a prompt opening now would, which picks no
    # optional need, and says so (`:moved`).
    defp connect_meanwhile!(view, ctx, meanwhile, expect \\ :picked) do
      click(view, ~s([data-test="grant-connect"]))
      id = open_prompt(view)
      assert "connect-" <> _ = id
      meanwhile.()
      name = "Other #{System.unique_integer([:positive])}"

      typed = %{
        "prompt_id" => id,
        "name" => name,
        "secret" => "sk-other",
        "destination_hosts" => "api.other3.example"
      }

      view |> form("#system-layer-credential", typed) |> render_submit()

      {:ok, [%{ref: record} | _]} =
        Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)

      wait_until(fn -> render(view) =~ ~s(data-ref="#{record}") end, 2_000, "the waiting record")
      Sanctum.TestContext.prove!(ctx, record)
      assert_push_event(view, "system_layer:resubmit", %{form: "system-layer-credential"}, 2_000)
      view |> form("#system-layer-credential", typed) |> render_submit()
      assert outcome(id) == :confirmed

      wait_until(
        fn ->
          render(view)

          case expect do
            :picked -> has_element?(view, ~s([data-test="grant-pick"][aria-pressed="true"]), name)
            :moved -> has_element?(view, ~s([data-test="grant-moved"]))
          end
        end,
        2_000,
        "the grant planned again"
      )
    end

    # A release that lands while the credential prompt is open is met as
    # one that lands while the sheet is: the walk that returns with the
    # entry plans again over the moved ask and opens on the grant as it
    # stands, so its first confirm grants nothing the release added.
    test "a method a release asks for while a credential is entered stays off",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      name = "connect-method-#{System.unique_integer([:positive])}"
      app = connectable!(local, name, "0.1.0", ~w(GET POST))
      key = regrant_key!(local)
      {:ok, _} = commit_with!(local, app, %{bindings: [%{need: "api_key", entry_id: key.id}]})

      {:ok, grant} =
        PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-connect-method", app)

      prompt(view, grant)

      connect_meanwhile!(
        view,
        ctx,
        fn -> connectable!(local, name, "0.2.0", ~w(GET POST PATCH)) end,
        :moved
      )

      assert has_element?(view, ~s([data-test="grant-moved"]))
      refute has_element?(view, method_box("PATCH") <> "[checked]")

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-connect-method") == :confirmed
      assert Enum.sort(held(local, app, app).resources["egress"]["methods"]) == ~w(GET POST)
    end

    test "a dependency a release adds while a credential is entered is granted nothing",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      n = System.unique_integer([:positive])
      dep = "r:local.connect-dep-#{n}"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          @wasm,
          %{
            name: "connect-dep-#{n}",
            version: "0.1.0",
            description: "a dependency a release adds",
            manifest:
              Jason.encode!(%{
                "caps" => %{
                  "egress" => %{"domains" => ["api.dep.example"], "methods" => ~w(GET DELETE)}
                }
              })
          },
          unit_files: @wit
        )

      name = "connect-src-#{n}"
      app = connectable!(local, name, "0.1.0", ~w(GET POST))
      key = regrant_key!(local)

      {:ok, _} =
        commit_with!(local, app, %{
          bindings: [%{need: "api_key", entry_id: key.id}],
          subset: %{app => %{"egress" => %{"methods" => ["GET"]}}}
        })

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-connect-dep", app)
      prompt(view, grant)

      connect_meanwhile!(
        view,
        ctx,
        fn ->
          connectable!(local, name, "0.2.0", ~w(GET POST), %{
            "dependencies" => %{"static" => [%{"ref" => dep}]}
          })
        end,
        :moved
      )

      assert has_element?(view, ~s([data-test="grant-moved"]))
      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-connect-dep") == :confirmed
      %{resources: %{"egress" => egress}} = held(local, app, dep)
      assert {egress["domains"], egress["methods"]} == {[], []}
    end

    test "a credential entered over the same ask keeps the person's narrowing",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)

      app =
        connectable!(
          local,
          "connect-same-#{System.unique_integer([:positive])}",
          "0.1.0",
          ~w(GET POST)
        )

      key = regrant_key!(local)
      {:ok, _} = commit_with!(local, app, %{bindings: [%{need: "api_key", entry_id: key.id}]})

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-connect-same", app)
      prompt(view, grant)
      click(view, ~s([data-test="grant-get-head-only"]))
      connect_meanwhile!(view, ctx, fn -> :ok end)

      refute has_element?(view, ~s([data-test="grant-moved"]))
      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-connect-same") == :confirmed
      assert held(local, app, app).resources["egress"]["methods"] == ["GET"]
    end

    test "a dependency a release adds while the sheet is open is granted nothing after the " <>
           "sheet plans again",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      n = System.unique_integer([:positive])
      dep = "r:local.moved-dep-#{n}"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          @wasm,
          %{
            name: "moved-dep-#{n}",
            version: "0.1.0",
            description: "a dependency a release adds",
            manifest:
              Jason.encode!(%{
                "caps" => %{
                  "egress" => %{"domains" => ["api.dep.example"], "methods" => ~w(GET DELETE)}
                }
              })
          },
          unit_files: @wit
        )

      caps = %{"egress" => %{"domains" => ["api.regrant.example"], "methods" => ~w(GET POST)}}
      app = asking_caps!(local, "moved-src-#{n}", "0.1.0", caps)
      key = regrant_key!(local)

      {:ok, _} =
        commit_with!(local, app, %{
          bindings: [%{need: "api_key", entry_id: key.id}],
          subset: %{app => %{"egress" => %{"methods" => ["GET"]}}}
        })

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-moved-dep", app)
      prompt(view, grant)

      asking_caps!(local, "moved-src-#{n}", "0.2.0", caps, %{
        "dependencies" => %{"static" => [%{"ref" => dep}]}
      })

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert {:refused, _} = outcome("g-moved-dep")
      render(view)
      assert has_element?(view, ~s([data-test="grant-moved"]))

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-moved-dep") == :confirmed
      %{resources: %{"egress" => egress}} = held(local, app, dep)
      assert {egress["domains"], egress["methods"], egress["schemes"]} == {[], [], []}
      assert held(local, app, app).resources["egress"]["methods"] == ["GET"]
    end
  end

  describe "a re-grant planned again over a grant that moved" do
    # Another client committed while the sheet was open, over the same ask:
    # the sheet opens again on the grant as it stands, never carrying the
    # old head's narrowing, accounts or lifetimes over it.
    setup :signed_in

    defp held_methods(local, app, node),
      do: Enum.sort(held(local, app, node).resources["egress"]["methods"] || [])

    defp confirm_now(view, id) do
      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      answer = outcome(id)
      render(view)
      answer
    end

    test "a choice refused after a failed re-plan says only its own refusal",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)

      app =
        asking_methods!(local, "h-error-#{System.unique_integer([:positive])}", "0.1.0", ["GET"])

      [a, b, c] = for _ <- 1..3, do: regrant_key!(local)
      {:ok, _} = commit_with!(local, app, %{bindings: [%{need: "api_key", entry_id: a.id}]})
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-h-error", app)
      prompt(view, grant)

      # Another client grants B and revokes it: the re-plan the refused
      # confirm asks for fails on B.
      {:ok, _} = commit_with!(local, app, %{bindings: [%{need: "api_key", entry_id: b.id}]})
      {:ok, _} = Sanctum.Vault.revoke(local, b.id)
      assert {:refused, _} = confirm_now(view, "g-h-error")
      assert has_element?(view, ".consent-sheet__error", "entry_unavailable")

      # C, still offered from the sheet's plan, has moved off the need's
      # host: choosing it is refused, and that refusal alone is said.
      {1, _} =
        Arca.Repo.update_all(
          from(e in Arca.Schemas.VaultEntry,
            where: e.athanor_id == ^local.athanor_id and e.id == ^c.id
          ),
          set: [
            destination:
              Jason.encode!(%{"hosts" => ["other.regrant.example"], "scheme" => "https"})
          ]
        )

      click(view, ~s([data-test="grant-change"]))
      click(view, ~s([data-test="grant-pick"][phx-value-entry_id="#{c.id}"]))

      assert has_element?(
               view,
               ~s([data-test="grant-need"][data-need="api_key"] [data-test="grant-refusal"]),
               "entry_mismatch"
             )

      refute has_element?(view, ".consent-sheet__error")
      refute render(view) =~ "entry_unavailable"
      assert has_element?(view, ~s(button[phx-click="confirm"][disabled]))
    end

    test "a refused commit replans over a head narrowed elsewhere, same ask",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)

      app =
        asking_methods!(local, "h1-#{System.unique_integer([:positive])}", "0.1.0", ~w(GET POST))

      key = regrant_key!(local)
      binding = [%{need: "api_key", entry_id: key.id}]
      {:ok, %{revision: 1}} = commit_with!(local, app, %{bindings: binding})
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-h1", app)
      prompt(view, grant)

      # Another client narrows the grant to GET only, over the same ask.
      {:ok, %{revision: 2}} =
        commit_with!(local, app, %{
          bindings: binding,
          subset: %{app => %{"egress" => %{"methods" => ["GET"]}}}
        })

      assert {:refused, _} = confirm_now(view, "g-h1")
      post_on = has_element?(view, method_box("POST") <> "[checked]")
      second = confirm_now(view, "g-h1")
      after_methods = held_methods(local, app, app)
      assert second == :confirmed
      refute post_on, "the sheet replanned with POST ticked over a GET-only grant"
      assert after_methods == ["GET"], "committed #{inspect(after_methods)} over a GET-only grant"
    end

    test "a credential walk replans over a head narrowed elsewhere, same ask",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      app = connectable!(local, "h2-#{System.unique_integer([:positive])}", "0.1.0", ~w(GET POST))
      key = regrant_key!(local)
      binding = [%{need: "api_key", entry_id: key.id}]
      {:ok, %{revision: 1}} = commit_with!(local, app, %{bindings: binding})
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-h2", app)
      prompt(view, grant)

      connect_meanwhile!(
        view,
        ctx,
        fn ->
          {:ok, %{revision: 2}} =
            commit_with!(local, app, %{
              bindings: binding,
              subset: %{app => %{"egress" => %{"methods" => ["GET"]}}}
            })
        end,
        :moved
      )

      post_on = has_element?(view, method_box("POST") <> "[checked]")
      first = confirm_now(view, "g-h2")
      after_methods = held_methods(local, app, app)
      assert first == :confirmed
      refute post_on, "the sheet replanned with POST ticked over a GET-only grant"
      assert after_methods == ["GET"], "committed #{inspect(after_methods)} over a GET-only grant"
    end

    test "after a moved reopen, a head narrowed elsewhere is never committed over",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      name = "h3-#{System.unique_integer([:positive])}"
      app = asking_methods!(local, name, "0.1.0", ~w(GET POST))
      key = regrant_key!(local)
      binding = [%{need: "api_key", entry_id: key.id}]
      {:ok, _} = commit_with!(local, app, %{bindings: binding})
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-h3", app)
      prompt(view, grant)
      asking_methods!(local, name, "0.2.0", ~w(GET POST PATCH))
      assert {:refused, _} = confirm_now(view, "g-h3")

      {:ok, _} =
        commit_with!(local, app, %{
          bindings: binding,
          subset: %{app => %{"egress" => %{"methods" => ["GET"]}}}
        })

      assert {:refused, _} = confirm_now(view, "g-h3")
      post_on = has_element?(view, method_box("POST") <> "[checked]")

      # The notice is true while it shows: the sheet holds what a prompt
      # opening now opens on.
      assert has_element?(view, ~s([data-test="grant-moved"]))
      {:ok, fresh} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-h3-fresh", app)
      assert decisions_now(view)["subset"] == fresh.subject.decisions["subset"]

      third = confirm_now(view, "g-h3")
      after_methods = held_methods(local, app, app)
      assert third == :confirmed
      refute post_on, "the sheet replanned with POST ticked over a GET-only grant"
      assert after_methods == ["GET"], "committed #{inspect(after_methods)} over a GET-only grant"
    end

    test "a first grant's sheet replans over a grant made elsewhere, same ask",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)

      app =
        asking_methods!(local, "h4-#{System.unique_integer([:positive])}", "0.1.0", ~w(GET POST))

      key = regrant_key!(local)
      binding = [%{need: "api_key", entry_id: key.id}]
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-h4", app)
      prompt(view, grant)

      {:ok, %{revision: 1}} =
        commit_with!(local, app, %{
          bindings: binding,
          subset: %{app => %{"egress" => %{"methods" => ["GET"]}}}
        })

      assert {:refused, _} = confirm_now(view, "g-h4")
      post_on = has_element?(view, method_box("POST") <> "[checked]")
      second = confirm_now(view, "g-h4")
      after_methods = held_methods(local, app, app)
      assert second == :confirmed
      refute post_on, "the sheet replanned with POST ticked over a GET-only grant"
      assert after_methods == ["GET"], "committed #{inspect(after_methods)} over a GET-only grant"
    end

    test "limits narrowed elsewhere, same ask, after a refused commit",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)

      app =
        asking_caps!(local, "h5-#{System.unique_integer([:positive])}", "0.1.0", %{
          "egress" => %{"domains" => ["api.regrant.example"], "methods" => ["GET"]},
          "limits" => %{"rate_limit" => %{"requests" => 100, "window" => "1m"}, "timeout" => "1m"}
        })

      key = regrant_key!(local)
      binding = [%{need: "api_key", entry_id: key.id}]
      {:ok, _} = commit_with!(local, app, %{bindings: binding})
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-h5", app)
      prompt(view, grant)

      {:ok, _} =
        commit_with!(local, app, %{
          bindings: binding,
          subset: %{
            app => %{
              "limits" => %{
                "timeout" => "20s",
                "rate_limit" => %{"requests" => 10, "window" => "1m"}
              }
            }
          }
        })

      before = held(local, app, app).limits
      assert {:refused, _} = confirm_now(view, "g-h5")
      second = confirm_now(view, "g-h5")
      after_limits = held(local, app, app).limits
      assert second == :confirmed
      assert after_limits == before
      assert after_limits["timeout"] == "20s"
      assert after_limits["rate_limit"] == %{"requests" => 10, "window" => "1m"}
    end

    test "a named account removed elsewhere, same ask, after a refused commit",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      app = asking_methods!(local, "h7-#{System.unique_integer([:positive])}", "0.1.0", ~w(GET))
      key = regrant_key!(local)
      work = regrant_key!(local)

      {:ok, _} =
        commit_with!(local, app, %{
          bindings: [
            %{need: "api_key", entry_id: key.id},
            %{need: "api_key", entry_id: work.id, name: "Work"}
          ]
        })

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-h7", app)
      prompt(view, grant)
      {:ok, _} = commit_with!(local, app, %{bindings: [%{need: "api_key", entry_id: key.id}]})
      assert {:refused, _} = confirm_now(view, "g-h7")
      second = confirm_now(view, "g-h7")
      {_p, head} = head_rows(local, app)
      bound = Enum.map(head.vault_refs, &{&1.binding_key, &1.vault_entry_id})
      assert second == :confirmed
      refute Enum.any?(bound, fn {_k, id} -> id == work.id end)
    end

    test "a binding's lifetime narrowed elsewhere to once, same ask, after a refused commit",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      app = asking_methods!(local, "h9-#{System.unique_integer([:positive])}", "0.1.0", ~w(GET))
      key = regrant_key!(local)
      {:ok, _} = commit_with!(local, app, %{bindings: [%{need: "api_key", entry_id: key.id}]})
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-h9", app)
      prompt(view, grant)

      {:ok, _} =
        commit_with!(local, app, %{
          bindings: [%{need: "api_key", entry_id: key.id, lifetime: %{kind: "once"}}]
        })

      assert {:refused, _} = confirm_now(view, "g-h9")
      second = confirm_now(view, "g-h9")
      {_p, head} = head_rows(local, app)
      kinds = Enum.map(head.vault_refs, & &1.lifetime_kind)
      assert second == :confirmed
      assert kinds == ["once"]
    end

    test "a held dependency narrowed elsewhere, same ask, after a refused commit",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)
      n = System.unique_integer([:positive])
      dep = "r:local.h8-dep-#{n}"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          @wasm,
          %{
            name: "h8-dep-#{n}",
            version: "0.1.0",
            description: "a held dependency",
            manifest:
              Jason.encode!(%{
                "caps" => %{
                  "egress" => %{"domains" => ["api.dep.example"], "methods" => ~w(GET DELETE)}
                }
              })
          },
          unit_files: @wit
        )

      app =
        asking_caps!(
          local,
          "h8-src-#{n}",
          "0.1.0",
          %{"egress" => %{"domains" => ["api.regrant.example"], "methods" => ["GET"]}},
          %{"dependencies" => %{"static" => [%{"ref" => dep}]}}
        )

      key = regrant_key!(local)
      binding = [%{need: "api_key", entry_id: key.id}]
      {:ok, _} = commit_with!(local, app, %{bindings: binding})
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-h8", app)
      prompt(view, grant)

      {:ok, _} =
        commit_with!(local, app, %{
          bindings: binding,
          subset: %{dep => %{"egress" => %{"methods" => ["GET"]}}}
        })

      assert {:refused, _} = confirm_now(view, "g-h8")
      second = confirm_now(view, "g-h8")
      after_methods = held_methods(local, app, dep)
      assert second == :confirmed
      assert after_methods == ["GET"]
    end

    @tag :a2g4g
    test "the limits form keeps the integer limits a re-grant's head narrowed",
         %{view: view, ctx: ctx} do
      local = local_of(ctx)

      app =
        asking_caps!(local, "g1-#{System.unique_integer([:positive])}", "0.1.0", %{
          "egress" => %{"domains" => ["api.regrant.example"], "methods" => ["GET"]},
          "limits" => %{"timeout" => "1m", "max_concurrent_tasks" => 10}
        })

      key = regrant_key!(local)

      {:ok, _} =
        commit_with!(local, app, %{
          bindings: [%{need: "api_key", entry_id: key.id}],
          subset: %{
            app => %{"limits" => %{"max_concurrent_tasks" => 4, "max_memory_bytes" => 33_554_432}}
          }
        })

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-g1", app)
      prompt(view, grant)

      view
      |> form(~s(form[phx-submit="set_limits"]), %{"limits" => %{"timeout" => "30s"}})
      |> render_submit()

      render(view)
      first = confirm_now(view, "g-g1")
      after_limits = held(local, app, app).limits
      assert first == :confirmed
      assert after_limits["max_concurrent_tasks"] == 4
      assert after_limits["max_memory_bytes"] == 33_554_432
      assert after_limits["timeout"] == "30s"
    end
  end

  # A wildcard host is narrowed by naming hosts under it: the preview
  # answers whether a named host lies inside the ask, as the commit does,
  # and refuses one outside it beside the network row.
  describe "a host named under a wildcard host" do
    setup [:signed_in]

    setup %{ctx: ctx} do
      local = %{Sanctum.TestContext.local() | user_id: ctx.user_id, athanor_id: ctx.athanor_id}
      name = "layer-wild-#{System.unique_integer([:positive])}"
      publish_asking!(local, name, "0.1.0", ["*.layer.example"])

      # The same ask under another name, granted whole: what the narrowed
      # grant is compared with, every resource but the hosts unchanged.
      twin = "#{name}-whole"
      publish_asking!(local, twin, "0.1.0", ["*.layer.example"])
      {:ok, _} = commit_with!(local, "r:local.#{twin}", %{})

      %{local: local, node: "r:local.#{name}", twin: "r:local.#{twin}"}
    end

    test "is granted in the wildcard's place, and one outside the ask is refused",
         %{view: view, node: node, twin: twin, local: local} do
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-host", node)
      prompt(view, grant)
      %{current: %{subject: %{preview: before}}} = layer_assigns(view)

      add_host(view, "evil.example")

      assert has_element?(
               view,
               ~s([data-row="egress"] [data-test="grant-refusal"][role="alert"]),
               "The narrowing of #{node} names egress domain evil.example, which it does not ask for"
             )

      %{current: %{subject: %{decisions: decisions, preview: after_refusal}}} =
        layer_assigns(view)

      assert decisions == %{"ref" => node, "bindings" => []}
      assert after_refusal == before

      add_host(view, "api.layer.example")
      refute has_element?(view, ~s([data-test="grant-refusal"]))

      click(
        view,
        ~s(input[phx-click="toggle_value"][phx-value-field="domains"][phx-value-choice="*.layer.example"])
      )

      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)

      assert decisions == %{
               "ref" => node,
               "bindings" => [],
               "subset" => %{node => %{"egress" => %{"domains" => ["api.layer.example"]}}}
             }

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-host") == :confirmed
      {_head, ingress, limits} = head!(local, node)
      {_twin_head, whole, whole_limits} = head!(local, twin)

      assert {ingress, limits} ==
               {%{whole | egress: %{whole.egress | domains: ["api.layer.example"]}}, whole_limits}
    end

    # The box is absent where the ask names no wildcard host, and an event
    # sent anyway is refused there: the walk stays exactly as it was.
    test "is refused where the ask names no wildcard host", %{view: view, ctx: ctx} do
      %{ref: ref, name_ref: node} = asking_more(%{ctx: ctx})
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-exact", ref)
      prompt(view, grant)

      assert has_element?(view, ~s([data-row="egress"]))
      refute has_element?(view, ~s([data-test="grant-add-host"]))

      click(
        view,
        ~s(input[phx-click="toggle_value"][phx-value-field="domains"][phx-value-choice="b.layer.example"])
      )

      %{current: %{subject: %{decisions: narrowed, preview: previewed}}} = layer_assigns(view)

      assert narrowed["subset"] == %{
               node => %{"egress" => %{"domains" => ["a.layer.example"]}}
             }

      view
      |> with_target("#consent-sheet-system-layer-grant-g-exact")
      |> render_click("add_host", %{"node" => node, "host" => "b.layer.example"})

      render(view)

      assert %{current: %{subject: %{decisions: ^narrowed, preview: ^previewed}}} =
               layer_assigns(view)
    end

    defp add_host(view, host) do
      view
      |> form(~s([data-row="egress"] form[data-test="grant-add-host"]), %{"host" => host})
      |> render_submit()

      render(view)
    end
  end

  describe "the person's exact choices" do
    setup [:signed_in, :asking_more]

    # The sheet's line above Grant, in its words.
    defp leaves_out(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="grant-leaves-out"]))
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
    end

    # A reagent that asks for every tool, granted with that one box
    # unticked: opened again, the box is marked not in the grant and the
    # line above Grant counts it.
    test "an every-tool box the grant left unticked is marked, and counted above Grant",
         %{view: view, ref: ref, name_ref: node, local: local} do
      {:ok, _} = commit_with!(local, node, %{subset: %{node => %{"tools" => []}}})
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-every", ref)
      prompt(view, grant)

      assert has_element?(view, ~s{input[phx-click="toggle_every_tool"]:not([checked])})

      assert has_element?(
               view,
               ~s([data-row="tools"] [data-test="grant-not-held"]),
               "not in your grant"
             )

      assert leaves_out(view) == [
               "One box marked not in your grant is still unticked: Grant as it stands " <>
                 "leaves it out."
             ]

      click(view, ~s(input[phx-click="toggle_every_tool"]))
      assert leaves_out(view) == []
    end

    # Two values the grant left out, one of them ticked again: both still
    # carry the mark, and the line counts the one still unticked.
    test "the line above Grant counts the marked boxes still unticked",
         %{view: view, ref: ref, name_ref: node, local: local} do
      {:ok, _} =
        commit_with!(local, node, %{subset: %{node => %{"egress" => %{"domains" => []}}}})

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-remaining", ref)
      prompt(view, grant)

      assert leaves_out(view) == [
               "2 boxes marked not in your grant are still unticked: Grant as it stands " <>
                 "leaves them out."
             ]

      domain = ~s(input[phx-click="toggle_value"][phx-value-field="domains"])
      click(view, domain <> ~s([phx-value-choice="b.layer.example"]))

      marked = ~s( ~ [data-test="grant-not-held"])

      assert has_element?(
               view,
               domain <> ~s{[phx-value-choice="b.layer.example"][checked]} <> marked
             )

      assert has_element?(
               view,
               domain <> ~s{[phx-value-choice="a.layer.example"]:not([checked])} <> marked
             )

      assert leaves_out(view) == [
               "One box marked not in your grant is still unticked: Grant as it stands " <>
                 "leaves it out."
             ]
    end

    # A reagent pinned to a release of the reagent that asks for a
    # domain, granted all of it but GET: the gap is read against that
    # release, the one the caller calls, so a newer release that asks for
    # no domain, which it does not call, leaves the gap as it is.
    test "a grant's gap is read against the release its source calls, not a newer one",
         %{local: local, name: name, name_ref: dep} do
      caller = "#{name}-pinned"
      ref = "r:local.#{caller}"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          local,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: caller,
            version: "1.0.0",
            manifest:
              Jason.encode!(%{
                "caps" => %{"tools" => ["execution.run"]},
                "dependencies" => %{"static" => [%{"ref" => "#{dep}:0.1.0"}]}
              })
          },
          unit_files: @wit
        )

      {:ok, _} = commit_with!(local, ref, %{subset: %{dep => %{"egress" => %{"methods" => []}}}})

      assert {:ok, {:narrowed, %{actions: [], parts: [^dep]}}} =
               Aqua.ConsentStatus.state(local, ref)

      publish_asking!(local, name, "0.2.0", [])

      assert {:ok, {:narrowed, %{actions: [], parts: [^dep]}}} =
               Aqua.ConsentStatus.state(local, ref)
    end

    test "narrowing and lowered limits are submitted exactly, and are what is granted",
         %{view: view, ref: ref, name: name, name_ref: node, local: local} do
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-choose", ref)
      prompt(view, grant)

      # A first grant is titled by the reagent's name, its sheet by its
      # kind's word, with the word's sentence beside it.
      assert has_element?(view, "#system-layer-title", "Grant #{name}")
      assert has_element?(view, ".consent-sheet__header h3", "Grant this reagent")

      assert has_element?(
               view,
               ~s(.consent-sheet__header [data-glossary="reagent"]),
               Prima.Glossary.sentence(:reagent)
             )

      refute has_element?(view, ~s(.consent-sheet__header [data-glossary="tincture"]))

      # The wildcard ask is one row, every tool, whole or none.
      assert has_element?(view, ~s([data-row="tools"]), "Every tool of the catalog (*)")

      # A browser sends a checkbox's own value under `value` and none for a
      # box unticked, so no box carries its choice there: the test client
      # sends `phx-value-value` as written, and would hide that loss.
      assert has_element?(view, ~s(input[type="checkbox"][phx-value-choice]))
      refute has_element?(view, ~s(input[type="checkbox"][phx-value-value]))

      click(
        view,
        ~s(input[phx-click="toggle_value"][phx-value-field="domains"][phx-value-choice="b.layer.example"])
      )

      click(
        view,
        ~s(input[phx-click="toggle_value"][phx-value-field="actions"][phx-value-choice="write"])
      )

      click(view, ~s(input[phx-click="toggle_every_tool"]))

      view
      |> form(~s(form[phx-submit="set_limits"]), %{"limits" => %{"timeout" => "10s"}})
      |> render_submit()

      render(view)

      # The layer holds exactly the choices, never a category.
      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)

      assert decisions["subset"] == %{
               node => %{
                 "egress" => %{"domains" => ["a.layer.example"]},
                 "storage" => %{"actions" => ["read"]},
                 "tools" => [],
                 "limits" => %{"timeout" => "10s"}
               }
             }

      assert has_element?(view, ~s([data-row="egress"]), "narrowed by you")

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-choose") == :confirmed

      {_head, ingress, limits} = head!(local, node)
      assert ingress.egress.domains == ["a.layer.example"]
      assert ingress.storage.actions == ["read"]
      assert ingress.tools == []
      assert limits.timeout == "10s"
    end

    test "a narrowing the home refuses keeps every control, and the person can choose again",
         %{view: view, ref: ref, name_ref: node, local: local} do
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-zero", ref)
      prompt(view, grant)
      assert has_element?(view, ~s(form[phx-submit="set_limits"]))

      # Zero bounds nothing a timeout reads: the home refuses it, and says
      # so beside the limits that asked for it.
      view
      |> form(~s(form[phx-submit="set_limits"]), %{"limits" => %{"timeout" => "0s"}})
      |> render_submit()

      render(view)

      assert has_element?(
               view,
               ~s([data-row="limits"] [data-test="grant-refusal"][role="alert"]),
               "name a positive duration"
             )

      # The walk is put back as it last previewed: the controls stay, and
      # the layer holds a preview of exactly its own choices.
      assert has_element?(view, ~s(form[phx-submit="set_limits"]))
      assert has_element?(view, ~s(input[phx-click="toggle_value"]))
      %{current: %{subject: %{decisions: decisions, preview: preview}}} = layer_assigns(view)
      refute Map.has_key?(decisions, "subset")
      assert %{rows: [_ | _]} = preview
      refute has_element?(view, ~s(button[phx-click="confirm"][disabled]))

      # A value the home takes previews, and the refusal goes.
      view
      |> form(~s(form[phx-submit="set_limits"]), %{"limits" => %{"timeout" => "10s"}})
      |> render_submit()

      render(view)
      refute has_element?(view, ~s([data-test="grant-refusal"]))
      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)
      assert decisions["subset"] == %{node => %{"limits" => %{"timeout" => "10s"}}}

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-zero") == :confirmed
      {_head, _ingress, limits} = head!(local, node)
      assert limits.timeout == "10s"
    end

    test "a limit above the ask is not offered, and changes nothing",
         %{view: view, ref: ref} do
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-above", ref)
      prompt(view, grant)
      %{current: %{subject: %{preview: before}}} = layer_assigns(view)

      view
      |> form(~s(form[phx-submit="set_limits"]), %{"limits" => %{"timeout" => "2h"}})
      |> render_submit()

      render(view)

      assert has_element?(
               view,
               ~s([data-row="limits"] [data-test="grant-refusal"]),
               "can be at most 30s"
             )

      %{current: %{subject: %{decisions: decisions, preview: after_refusal}}} =
        layer_assigns(view)

      refute Map.has_key?(decisions, "subset")
      assert after_refusal == before
    end

    test "a value the ask does not name is not a choice, and changes nothing",
         %{view: view, ref: ref, name_ref: node} do
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-forged", ref)
      prompt(view, grant)

      # A forged event naming a domain outside the ask.
      sheet = with_target(view, "#consent-sheet-system-layer-grant-g-forged")

      render_click(sheet, "toggle_value", %{
        "node" => node,
        "kind" => "egress",
        "field" => "domains",
        "choice" => "evil.example"
      })

      render(view)

      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)
      refute Map.has_key?(decisions, "subset")
    end

    test "the sheet never asks who may start the reagent, and commits only what it may reach",
         %{view: view, ref: ref, name_ref: node} do
      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-starts", ref)
      assert grant.subject.decisions == %{"ref" => node, "bindings" => []}
      prompt(view, grant)

      refute has_element?(view, ~s(input[data-origin]))
      refute has_element?(view, ~s([data-test="grant-origins"]))
      refute has_element?(view, ~s([data-test="grant-admits"]))

      click(
        view,
        ~s(input[phx-click="toggle_value"][phx-value-field="actions"][phx-value-choice="write"])
      )

      # What the confirm commits: the ref, the bindings and the narrowing,
      # nothing about who starts a run.
      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)

      assert decisions == %{
               "ref" => node,
               "bindings" => [],
               "subset" => %{node => %{"storage" => %{"actions" => ["read"]}}}
             }

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-starts") == :confirmed
    end

    test "what changed is read against the head as the person narrowed it",
         %{view: view, ref: ref, name: name, name_ref: node, local: local} do
      # The person narrowed b away; the next version asks for c too.
      {:ok, _} =
        commit_with!(local, node, %{
          subset: %{node => %{"egress" => %{"domains" => ["a.layer.example"]}}}
        })

      publish_asking!(local, name, "0.2.0", [
        "a.layer.example",
        "b.layer.example",
        "c.layer.example"
      ])

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-delta", ref)

      assert [%{capability: "egress.domains", added: added}] =
               Enum.filter(grant.subject.plan.shape_diff, &(&1.capability == "egress.domains"))

      assert added == ["b.layer.example", "c.layer.example"]

      html = prompt(view, grant)

      # A grant the athanor holds is reviewed, named by no revision.
      assert has_element?(view, "#system-layer-title", "Grant #{name}")
      assert has_element?(view, ".consent-sheet__header h3", "Review this reagent's grant")
      refute html =~ "consent rev"
      assert has_element?(view, ~s([data-test="grant-delta"]), "which your grant does not give")
      assert has_element?(view, ~s([data-test="grant-delta"]), "c.layer.example")
      refute html =~ "now wants"
    end

    test "a storage path is picked inside the asked folder, in the door's spelling",
         %{view: view, ref: ref, name_ref: node, local: local} do
      {:ok, _} = Arca.Files.write(Sanctum.Context.actor(local), "data/layer/2026/notes.md", "n")

      {:ok, grant} = PrismWeb.SystemLayer.grant_prompt(view_context(view), "g-pick", ref)
      prompt(view, grant)

      click(view, ~s(button[phx-click="open_picker"][phx-value-path="data/layer/"]))
      assert has_element?(view, ~s([data-test="grant-picker"]), "2026/")

      click(view, ~s(button[phx-click="pick_path"][phx-value-path="data/layer/2026/"]))

      %{current: %{subject: %{decisions: decisions}}} = layer_assigns(view)
      assert decisions["subset"] == %{node => %{"storage" => %{"paths" => ["data/layer/2026/"]}}}

      # A folder outside the ask is not offered, whatever an event names.
      sheet = with_target(view, "#consent-sheet-system-layer-grant-g-pick")
      render_click(sheet, "pick_path", %{"node" => node, "path" => "data/other/"})
      render_click(sheet, "open_picker", %{"node" => node, "path" => "data/"})
      render(view)

      %{current: %{subject: %{decisions: again}}} = layer_assigns(view)
      assert again["subset"] == decisions["subset"]
      refute has_element?(view, ~s([data-test="grant-picker"]))

      view |> element(~s(button[phx-click="confirm"])) |> render_click()
      assert outcome("g-pick") == :confirmed
      {_head, ingress, _limits} = head!(local, node)
      assert ingress.storage.paths == ["data/layer/2026/"]
    end
  end

  # A grant committed straight through the walk, as another client would.
  defp commit_with!(local, node, over) do
    {:ok, plan} = Sanctum.Consent.Plan.plan(local, %{ref: node})
    decisions = Map.merge(%{ref: node}, over)
    {:ok, preview} = Sanctum.Consent.Commit.preview(local, decisions)

    Sanctum.Consent.Commit.commit(local, %{
      decisions: decisions,
      plan_token: plan.plan_token,
      proof: preview.proof,
      commit_digest: preview.commit_digest,
      expected_consent_revision: plan.expected_consent_revision
    })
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
        PrismWeb.Ops.call_tool(other, "vault/create", %{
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

    test "is not drawn and is refused as :invalid_prompt", %{view: view, ctx: ctx} do
      malformed = [
        {"m1", %{id: "m1", kind: :grant, action: :grant, subject: %{}}},
        {"m2", %{id: "m2", kind: :teleport, action: nil, subject: %{}}},
        {"m3", %{id: "m3", kind: :pairing, action: :grant, subject: %{}}},
        {"m4", %{id: "m4", kind: :grant, action: :everything, subject: grant(ctx, "x").subject}},
        {"m4a", grant(ctx, "m4a") |> update_in([:subject], &Map.delete(&1, :athanor_id))},
        {"m5", %{id: "m5", kind: :credential_entry, action: :credential_entry, subject: %{}}},
        {"m6", %{id: "m6", kind: :safe_mode, action: nil, subject: %{reason: :crashed}}},
        {"m7", Map.put(plain("m7"), :operation, "vault.delete")},
        {nil, %{kind: :pairing}},
        {nil, "sign in please"}
      ]

      for {id, bad} <- malformed do
        html = prompt(view, bad)
        assert outcome(id) == {:refused, :invalid_prompt}
        assert html =~ ~s(data-open="false")
      end
    end

    test "a grant opens on a typed preview with no summary, and refuses malformed typed rows",
         %{view: view, ctx: ctx} do
      ref = "t:local.system-layer-probe"

      # No sentence at all: the typed rows, the digest and the proof are
      # the whole preview, and the prompt opens on them.
      refute Map.has_key?(grant(ctx, "typed").subject.preview, :summary)
      html = prompt(view, grant(ctx, "typed"))
      assert html =~ ~s(data-prompt-id="typed")

      assert has_element?(
               view,
               ~s([data-test="grant-rows"] [data-row="egress"]),
               "api.example.com"
             )

      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("typed") == :dismissed

      egress = hd(typed_preview(ref).rows)

      credential = %{
        "kind" => "credential",
        "node" => ref,
        "narrowed" => false,
        "values" => %{"name" => "key", "fields" => ["KEY"], "scopes" => []}
      }

      malformed = [
        # The old shape: a sentence and no rows.
        {"p1",
         put_in(grant(ctx, "p1"), [:subject, :preview], %{
           summary: ["Talks to api.example.com"],
           proof: "not-a-proof",
           commit_digest: "sha256:" <> String.duplicate("0", 64)
         })},
        # A row of a kind the preview does not know.
        {"p2",
         put_in(
           grant(ctx, "p2"),
           [:subject, :preview],
           typed_preview(ref, [%{egress | "kind" => "vault_unlock"}])
         )},
        # A credential that names no edge.
        {"p3", put_in(grant(ctx, "p3"), [:subject, :preview], typed_preview(ref, [credential]))},
        # A row carrying a sentence.
        {"p4",
         put_in(
           grant(ctx, "p4"),
           [:subject, :preview],
           typed_preview(ref, [Map.put(egress, "summary", "Talks to api.example.com")])
         )},
        # No proof to commit with.
        {"p5", update_in(grant(ctx, "p5"), [:subject, :preview], &Map.delete(&1, :proof))},
        # No preview for a plan that is not unresolved.
        {"p6", put_in(grant(ctx, "p6"), [:subject, :preview], nil)}
      ]

      for {id, bad} <- malformed do
        html = prompt(view, bad)
        assert outcome(id) == {:refused, :invalid_prompt}, id
        assert html =~ ~s(data-open="false")
      end
    end

    test "a grant's account names exactly its name, dependency, caller and need, and is kept " <>
           "on the subject; anything else is refused",
         %{view: view, ctx: ctx} do
      account = %{name: "Work", dep: "r:local.db", from: nil, need: nil}
      prompt(view, put_in(grant(ctx, "acct"), [:subject, :account], account))
      assert open_prompt(view) == "acct"
      assert %{current: %{subject: %{account: ^account}}} = layer_assigns(view)
      view |> element(~s(button[phx-click="dismiss"])) |> render_click()
      assert outcome("acct") == :dismissed

      malformed = [
        {"a1", Map.delete(account, :from)},
        {"a2", Map.put(account, :entry_id, "vlt_x")},
        {"a3", %{account | name: "has|pipe"}},
        {"a4", %{account | name: ""}},
        {"a5", %{account | dep: ""}},
        {"a6", %{account | need: 7}},
        {"a7", %{account | from: ""}},
        {"a8", "Work"}
      ]

      for {id, bad} <- malformed do
        html = prompt(view, put_in(grant(ctx, id), [:subject, :account], bad))
        assert outcome(id) == {:refused, :invalid_prompt}, id
        assert html =~ ~s(data-open="false")
      end
    end

    test "a grant whose closure is unresolved opens naming what is missing, with nothing to confirm",
         %{view: view, ctx: ctx} do
      unresolved =
        grant(ctx, "unresolved")
        |> put_in([:subject, :preview], nil)
        |> put_in([:subject, :plan, :unresolved], %{
          reason: "unresolvable_dependency",
          missing: "r:local.absent"
        })

      html = prompt(view, unresolved)
      assert html =~ ~s(data-prompt-id="unresolved")
      assert has_element?(view, ~s([data-test="grant-unresolved"]), "r:local.absent")
      refute has_element?(view, ~s([data-test="grant-rows"]))
      assert has_element?(view, ~s(button[phx-click="confirm"][disabled]))
    end
  end

  describe "a second prompt" do
    setup :signed_in

    test "waits behind the open one in arrival order and never replaces it", %{
      view: view,
      ctx: ctx
    } do
      prompt(view, plain("first"))
      prompt(view, grant(ctx, "second"))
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
               ~s(input#system-layer-secret[type="password"][autocomplete="off"][name="secret"])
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
          |> form("#system-layer-credential", %{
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
      refute html =~ id
      refute log =~ id
      refute html =~ secret

      # The asking submission was logged, with the value under its redacted
      # name, and the value nowhere.
      assert log =~ ~s("secret" => "[FILTERED]")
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
          |> form("#system-layer-credential", %{
            "secret" => secret,
            "destination_hosts" => "API.example.com"
          })
          |> render_submit()

          assert outcome("c1") == :confirmed
          render(view)
        end)

      Logger.configure(level: previous)

      # The event was logged, with the value under its redacted name.
      assert log =~ ~s("secret" => "[FILTERED]")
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

      # The secret reached no request-log row or decision.
      refute logged() =~ id
      refute logged() =~ secret
      assert {:ok, []} = Arca.PendingConfirmations.list_open(Context.actor(ctx), ctx.user_id)
    end

    test "a repeat before the proof keeps waiting on the same record", %{view: view, ctx: ctx} do
      name = "system-layer-early-#{System.unique_integer([:positive])}"
      prompt(view, credential("c3", name))

      submit = fn ->
        view
        |> form("#system-layer-credential", %{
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
      |> form("#system-layer-credential", %{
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
      |> form("#system-layer-credential", %{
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
        |> form("#system-layer-credential", %{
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

      html = view |> form("#system-layer-credential", %{"secret" => "   "}) |> render_submit()

      assert html =~ "Enter the credential to save it."
      assert open_prompt(view) == "c2"
      no_outcome("c2")
    end

    test "a value with no host to go to is asked for again and dispatches nothing",
         %{view: view, ctx: ctx} do
      name = "no-host-entry-#{System.unique_integer([:positive])}"
      prompt(view, credential("c5", name))

      html =
        view
        |> form("#system-layer-credential", %{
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

      %{view: view, ctx: person_context(user, athanor), user: user}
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

      Map.merge(made, %{tag: tag, ref: asked!(view, ctx, tag, "share/set_audience", args)})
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

    test "a held request cancelled where the page never heard of it: the next ask is refused " <>
           "as cancelled, the secret leaves the page, and nothing new waits",
         %{view: view, ctx: ctx} do
      %{share: share, first: first, tag: tag, ref: ref} = asked_widening!(view, ctx)

      # Cancelled in the store alone: no fact reaches the page's layer, so
      # the page still holds the request's secret.
      {:ok, _} = Arca.PendingConfirmations.cancel(Context.actor(ctx), ref)

      send(
        view.pid,
        {:ask, tag, "share/set_audience",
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
      %{share: share, first: first} = made_share!(ctx)
      # A thread the person does not sit in.
      elsewhere = ShareFixtures.thread!([Arca.Test.Shares.person!().id])
      tag = {:audience, share.id}

      args = %{
        "share_id" => share.id,
        "audience" => "thread",
        "thread_id" => elsewhere.id,
        "expected" => %{"audience" => "thread", "thread_id" => first.id}
      }

      ref = asked!(view, ctx, tag, "share/set_audience", args)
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

    test "a program's definition is titled in its operation's words, never its operation",
         %{view: view, ctx: ctx} do
      other = other_session!(ctx)
      name = "titled-#{System.unique_integer([:positive])}"

      change = %{
        operation: "mcp_servers.create",
        arguments: %{name: name, transport: "program", command: "npx -y some-program"},
        resource: name
      }

      assert {:error, {:confirmation_required, %{id: id}}} =
               Sanctum.Consent.confirm_program_definition(other, change)

      prompt_id = Prompt.confirmation_id(Prima.Confirmation.ref(id))
      wait_until(fn -> open_prompt(view) == prompt_id end, 2_000, "the opened fact")

      assert has_element?(view, "#system-layer-title", "Add the program #{name}?")
      refute render(view) =~ "Confirm mcp_servers.create"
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

      # Another session of the person asks; it alone holds the secret.
      assert {:error, {:confirmation_required, %{id: id}}} =
               PrismWeb.Ops.call_tool(other, "vault/create", args)

      ref = Prima.Confirmation.ref(id)
      prompt_id = Prompt.confirmation_id(ref)
      wait_until(fn -> open_prompt(view) == prompt_id end, 2_000, "the opened fact")

      # Before any proof: what it would change and where, in its
      # operation's words; this client did not ask.
      html = render(view)
      assert html =~ ~s(data-kind="confirmation")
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
               PrismWeb.Ops.call_tool(other, "vault/create", args, confirmation_id: id)

      wait_until(fn -> open_prompt(view) == nil end, 2_000, "the consumed fact")
      no_outcome(prompt_id)
      end_views()
    end

    test "× puts it away deciding nothing: the record still waits, the layer's next read of " <>
           "what waits passes over it, and the top bar's press draws it again",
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

      # The top bar's press, which every layer's hook on the page hands on.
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
               PrismWeb.Ops.call_tool(other, "vault/create", %{
                 "name" => "kinds-apart-#{System.unique_integer([:positive])}",
                 "kind" => "api_key",
                 "fields" => %{"KEY" => "x"},
                 "destination" => %{"hosts" => ["api.example.com"]}
               })

      ref = Prima.Confirmation.ref(id)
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
               PrismWeb.Ops.call_tool(other, "vault/create", %{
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
               PrismWeb.Ops.call_tool(other, "vault/create", %{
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

    test "is not shown as the layer mounts once it is confirmed: it asks nothing more of the person",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      other = other_session!(person_context(user, athanor))

      # Asked by a client that then went away, and proven before this page
      # mounted: only its asker could complete it.
      assert {:error, {:confirmation_required, %{id: id}}} =
               PrismWeb.Ops.call_tool(other, "vault/create", %{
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

      assert open_prompt(view) == nil
      refute render(view) =~ Prompt.confirmation_id(ref)
      end_views()
    end

    test "put away in this tab, it is put away again when the hook hands its ref to a new layer; " <>
           "the top bar's press draws it",
         %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      other = other_session!(person_context(user, athanor))

      refs =
        for name <- ["away-one", "away-two"] do
          assert {:error, {:confirmation_required, %{id: id}}} =
                   PrismWeb.Ops.call_tool(other, "vault/create", %{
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
               PrismWeb.Ops.call_tool(other, "vault/create", %{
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
    # is held in the page's own process, before the read (`:admitted`, the
    # gate's admission of `confirmation.pending`) or just after its query
    # returned (`:read`). Another client of the person asks meanwhile, and
    # the read goes on only once its record's opened fact is queued behind
    # it: the read finds the record and the fact repeats it, or the read
    # misses it and the fact alone tells of it. Either way, one card.
    for {point, what} <- [admitted: "finds", read: "misses"] do
      test "draws one card when the read #{what} the record whose fact waits behind it",
           %{conn: conn} do
        {view, ref} = race_the_read!(conn, unquote(point))
        prompt_id = Prompt.confirmation_id(ref)

        wait_until(fn -> open_prompt(view) == prompt_id end, 2_000, "the card")
        assert %{current: %{id: ^prompt_id}, queue: queue, panels: panels} = layer_assigns(view)
        refute Enum.any?(queue, &(&1.id == prompt_id))
        assert Map.keys(panels) == [ref]
        assert render(view) =~ ~s(data-status="pending")
        end_views()
      end
    end

    defp race_the_read!(conn, point) do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      other = other_session!(person_context(user, athanor))
      test = self()

      helper =
        spawn_link(fn ->
          receive do
            {:read_held, view_pid} ->
              assert {:error, {:confirmation_required, %{id: id}}} =
                       PrismWeb.Ops.call_tool(other, "vault/create", %{
                         "name" => "raced-#{System.unique_integer([:positive])}",
                         "kind" => "api_key",
                         "fields" => %{"KEY" => "x"},
                         "destination" => %{"hosts" => ["api.example.com"]}
                       })

              ref = Prima.Confirmation.ref(id)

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

      event =
        if point == :admitted,
          do: [:cyfr, :sanctum, :decision, :admitted],
          else: [:arca, :repo, :query]

      :ok = :telemetry.attach(handler, event, &__MODULE__.hold_pending_read/4, {handler, helper})

      {:ok, view, _html} =
        live_isolated(conn, Host,
          session: view_session(%{"athanor_id" => athanor.id, "test" => self()})
        )

      assert_receive {:asked, ref}, 5_000
      {view, ref}
    end
  end

  @doc false
  # Holds the first process that reaches a read of the pending
  # confirmations at the attached event, once: it tells `helper`, and goes
  # on when released. A bound that runs out lets the read go, so the test
  # fails on the missing message rather than hanging.
  def hold_pending_read(event, _measurements, metadata, {handler, helper}) do
    if pending_read?(event, metadata) do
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

  defp pending_read?([:cyfr, :sanctum, :decision, :admitted], metadata),
    do: metadata.tool == "confirmation" and metadata.action == "pending"

  defp pending_read?([:arca, :repo, :query], %{source: "pending_confirmations", query: query}),
    do: String.starts_with?(query, "SELECT")

  defp pending_read?(_event, _metadata), do: false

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
               PrismWeb.Ops.call_tool(other, "vault/create", %{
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
               PrismWeb.Ops.call_tool(other, "confirmation/cancel", %{"ref" => ref})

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
          entry: :loopback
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

    # Markets installed at `versions`, each with the canvas block
    # `desktops` names for it (one that reads nothing unless named),
    # granted as the person would grant its newest, its versions document
    # `fields`.
    defp markets!(ctx, versions, fields, desktops \\ %{}) do
      for version <- versions do
        unit =
          Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "markets", version,
            manifest: %{
              "name" => "markets",
              "version" => version,
              "tincture" => %{
                "entry" => "index.html",
                "canvas" => Map.get(desktops, version, %{})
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

      Sanctum.Test.ConsentFixtures.grant_tincture!(ctx, "t:local.markets")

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

    defp needs_consent!(ctx) do
      :ok =
        Sanctum.Test.ConsentFixtures.seed_head!(
          ctx,
          %{
            id: "prof_markets",
            kind: :owner,
            source_ref: "t:local.markets",
            label: "owner",
            status: :needs_consent
          },
          %{
            id: "cons_markets",
            revision: 1,
            scope: :versionless,
            pinned_version: "",
            invoke_mode: :open_inert,
            shape_digest: "sha256:shape",
            commit_digest: "sha256:commit",
            blob_digest: Prima.Digest.sha256("{}"),
            resolved_policy: "{}",
            activation: %{}
          }
        )
    end

    test "is one line offering to try again and the kept version, beside the prompts and holding no focus",
         %{view: view, ctx: ctx} do
      notice(view, %{id: "fallback-1", fallback: fallback(), standard: :showing})

      assert has_element?(
               view,
               ~s(#system-layer-notice[role="status"][data-notice-id="fallback-1"]),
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
      prompt(view, grant(ctx, "g1"))
      assert open_prompt(view) == "g1"
      assert has_element?(view, "#system-layer-notice")

      # Taken away, it is gone.
      notice(view, nil)
      refute has_element?(view, "#system-layer-notice")
    end

    test "says the standard canvas shows only while it does: waiting for its grant, or none opened, it says that",
         %{view: view} do
      for {standard, said} <- [
            showing: "Your canvas stopped. Showing the standard one.",
            ungranted:
              "Your canvas stopped. The standard one asks for what you have not granted it yet.",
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

    test "a restore that waits on the grant asks for it, and asks the restore again once it is confirmed",
         %{view: view, ctx: ctx} do
      markets!(ctx, ["1.0.0", "1.0.1"], %{working: "1.0.1", kept: "1.0.0"})
      needs_consent!(ctx)

      notice(view, %{id: "fallback-1", fallback: fallback(), standard: :showing})
      view |> offer("kept") |> render_click()

      # The grant is shown, and nothing moved.
      html = render(view)
      assert html =~ ~s(data-kind="grant")
      assert html =~ "Grant markets"
      no_outcome("fallback-1")
      assert %{document: %{working: "1.0.1"}, revision: 1} = versions(ctx)
      grant = open_prompt(view)

      view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()
      assert outcome(grant) == :confirmed

      # Confirmed, the restore is asked again and reported.
      assert outcome("fallback-1") == {:confirmed, :kept}
      assert %{document: %{working: "1.0.0", kept: "1.0.1"}} = versions(ctx)
      assert open_prompt(view) == nil
    end

    test "a kept version whose streams differ from the newest's asks for its own grant, and once it is confirmed the restore passes",
         %{view: view, ctx: ctx} do
      markets!(ctx, ["1.0.0", "1.0.1"], %{working: "1.0.1", kept: "1.0.0"}, %{
        "1.0.1" => %{"data" => ["runs.changes"]}
      })

      # The grant names the newest, 1.0.1; the kept 1.0.0 reads another
      # set of streams.
      notice(view, %{id: "fallback-1", fallback: fallback(), standard: :showing})
      view |> offer("kept") |> render_click()

      html = render(view)
      assert html =~ ~s(data-kind="grant")
      assert html =~ "Grant markets"
      assert html =~ "t:local.markets:1.0.0"
      no_outcome("fallback-1")
      grant = open_prompt(view)

      view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()
      assert outcome(grant) == :confirmed
      assert outcome("fallback-1") == {:confirmed, :kept}
      assert %{document: %{working: "1.0.0", kept: "1.0.1"}} = versions(ctx)
    end

    test "a restore that waits on the grant, dismissed, leaves the notice as it was; one taken away meanwhile is let go",
         %{view: view, ctx: ctx} do
      markets!(ctx, ["1.0.0", "1.0.1"], %{working: "1.0.1", kept: "1.0.0"})
      needs_consent!(ctx)

      notice(view, %{id: "fallback-1", fallback: fallback(), standard: :showing})
      view |> offer("kept") |> render_click()
      grant = open_prompt(view)

      view |> element(~s(#system-layer-dialog button[phx-click="dismiss"])) |> render_click()
      assert outcome(grant) == :dismissed
      assert open_prompt(view) == nil
      assert has_element?(view, ~s(#system-layer-notice[data-notice-id="fallback-1"]))
      assert %{document: %{working: "1.0.1", kept: "1.0.0"}} = versions(ctx)

      # Asked again, then the notice goes before the grant is confirmed:
      # the confirmation restores nothing.
      view |> offer("kept") |> render_click()
      again = open_prompt(view)
      notice(view, nil)
      view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()
      assert outcome(again) == :confirmed
      no_outcome("fallback-1")
      assert %{document: %{working: "1.0.1", kept: "1.0.0"}} = versions(ctx)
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

    test "a thread pane's grant is asked in Aqua's panel's layer, and its outcome goes back to " <>
           "the pane",
         %{conn: conn, user: user, athanor: athanor, local: local} do
      app =
        asking_methods!(local, "hook-relay-#{System.unique_integer([:positive])}", "0.1.0", [
          "GET"
        ])

      regrant_key!(local)
      {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(local))
      {panel, pane} = panel_pane(conn, thread.id)

      send(pane.pid, %Cyfr.Bus.ThreadEvent{
        athanor_id: athanor.id,
        thread_id: thread.id,
        kind: :consent_required,
        data: %{ref: app, user_id: user.user_id}
      })

      render(pane)
      render(panel)
      assert has_element?(panel, ~s(#system-layer-panel-dialog [data-kind="grant"]))

      # The panel placed the pane's prompt in its own layer and holds where
      # the outcome goes.
      assert %{grant_prompt: prompt_id} = :sys.get_state(pane.pid).socket.assigns
      assert is_binary(prompt_id)

      assert %{^prompt_id => pane_pid} =
               :sys.get_state(panel.pid).socket.assigns.system_layer_relays

      assert pane_pid == pane.pid

      panel
      |> element(~s(#system-layer-panel-dialog button[phx-click="confirm"]))
      |> render_click()

      wait_until(
        fn -> :sys.get_state(pane.pid).socket.assigns.grant_prompt == nil end,
        5_000,
        "the pane to hear its grant"
      )

      # The grant was made, and the panel let go of the ended prompt.
      assert {:ok, [_profile | _]} = Sanctum.Consent.profiles(local, app)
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

    test "a webhook the page asked for is made once its confirmation is proven, with no grant " <>
           "prompt",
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
      profile_id = Sanctum.Test.ConsentFixtures.bindable_profile(local, ref)
      {view, _html} = mount_athanor(conn, "/webhooks")
      name = "hook-layer-#{System.unique_integer([:positive])}"

      render_click(view, "toggle_create")

      render_submit(view, "submit", %{
        "name" => name,
        "target_ref" => ref,
        "profile_id" => profile_id,
        "accept_replays" => "on",
        "function" => "api#run",
        "args_template" => "{}"
      })

      render(view)
      refute has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))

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
          tool: "schedule/update",
          args: %{"schedule_id" => "sch_1", "name" => "renamed"},
          preview: Prima.Confirmation.Preview.encode(preview),
          asker: %{name: "Planner", ref: "t:local.planner"},
          request: Prima.UUID7.request_id(),
          frame_thread: :unbound,
          frame_ref: %{publisher: "local", name: "planner", version: "1.0.0"}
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
    defp every_kind(ctx) do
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
          preview: %{
            "publisher" => "local",
            "name" => "tables",
            "release_digest" => "sha256:" <> String.duplicate("0", 64),
            "action" => "delete_table",
            "title" => "delete a table",
            "summary" => "Drop the table users",
            "operation" => "DROP TABLE users;",
            "caller" => "person",
            "deadline" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 300)),
            "masked" => false
          }
        })

      %{
        grant: {grant(ctx, "k-grant"), "Approve what this tincture may use and reach"},
        credential_entry:
          {credential("k-credential", "probe"), "The value goes straight to your vault"},
        share:
          {%{
             id: "k-share",
             kind: :share,
             action: :credential_sharing,
             subject: %{entry_id: "vlt_k", name: "probe", threads: []}
           },
           "Offer this key to everyone on this CYFR or to one of your threads. They grant it " <>
             "to what they run, and confirming it here is a fresh confirmation."},
        pairing:
          {%{id: "k-pairing", kind: :pairing, action: :pairing_revocation, subject: %{}},
           "Remove a device from this CYFR"},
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
            {"a tool that is not the operation's", put_in(valid.subject.tool, "schedule/delete")},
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

    test "every prompt kind's description begins with the prompt's own text",
         %{view: view, ctx: ctx} do
      prompts = every_kind(ctx)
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
          if kind in [:confirmation, :question, :request],
            do: "Put away, and decide later",
            else: "Close"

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

  describe "the Devices list" do
    # This CYFR owns only its own bindings: each row removes its client
    # here, a removed device is allowed again beside it, and the list names
    # the two removals apart: from this CYFR, and its key from the account.
    test "names this CYFR's removal by each row's kind apart from removing the key everywhere" do
      device = %{
        client_id: "pcl_device",
        standing: "active",
        source: "device_cert",
        display_name: "cyfr on mira-laptop",
        paired_at: "2026-11-07T09:00:00Z"
      }

      removed = %{
        client_id: "pcl_removed",
        standing: "removed",
        source: "device_cert",
        display_name: "old box",
        paired_at: "2026-11-06T09:00:00Z"
      }

      passkey = %{
        client_id: "pcl_passkey",
        standing: "active",
        source: "passkey",
        paired_at: "2026-11-07T09:00:00Z"
      }

      html =
        render_component(&PrismWeb.SystemLayer.Pairing.devices/1,
          prompt_id: "pairing-1",
          pairing: %{clients: {:ok, [device, removed, passkey]}},
          myself: nil,
          button_class: ""
        )

      doc = LazyHTML.from_fragment(html)

      controls =
        for row <- Enum.to_list(LazyHTML.query(doc, ~s([data-test="pairing-client"]))) do
          [id] = LazyHTML.attribute(row, "data-client")

          buttons =
            for button <- Enum.to_list(LazyHTML.query(row, "button")),
                do:
                  {hd(LazyHTML.attribute(button, "phx-click")),
                   String.trim(LazyHTML.text(button))}

          {id, buttons}
        end

      assert controls == [
               {"pcl_device", [{"pairing_remove", "Remove from this CYFR"}]},
               {"pcl_removed", [{"pairing_allow_again", "Allow again"}]},
               {"pcl_passkey", [{"pairing_remove", "Sign out this passkey"}]}
             ]

      [scope] =
        doc
        |> LazyHTML.query(~s([data-client="pcl_removed"] [data-test="pairing-scope"]))
        |> Enum.to_list()

      assert String.trim(LazyHTML.text(scope)) ==
               "Removed from this CYFR: its key cannot connect here until you allow it again. " <>
                 "Your passkey still signs you in here on that device."

      assert doc
             |> LazyHTML.query(~s([data-test="pairing-account"]))
             |> LazyHTML.text()
             |> String.replace(~r/\s+/, " ")
             |> String.trim() ==
               "Removing a device from this CYFR keeps that device's key out of this CYFR " <>
                 "alone, until you allow it again. It signs no one out of your account: the " <>
                 "key stays on it, and on that device your passkey still signs you in here. A " <>
                 "device that was offline is first told this CYFR no longer takes it, and at " <>
                 "its next unlock that it was removed here. Removing its key from your account " <>
                 "ends it everywhere: Keys on your account, in Settings, links to your account " <>
                 "page, where you do that."

      refute html =~ "Revoke"
      PrismWeb.Vocabulary.refute_vocabulary(html)
    end

    # A passkey a browser offered for the account asks to be added with its
    # code. The box's own screen approves it on its shell's page, which it
    # opens with the request's public ref alone; any other surface says to
    # approve it in Your devices, in the CYFR app or on the box, in the
    # sign-in page's words.
    test "a passkey a browser offered asks to be added, approved on the box's shell by its ref" do
      waiting = %{
        ref: "ref-1",
        code: "90536cacfa867215",
        key: %{"kid" => "sha256:90536cacfa8672157599f6dd36c2c3dce193843adce2d895e6ae0a6b59dde141"},
        asked_at: "2026-11-14T09:00:00Z"
      }

      for shell <- [true, false] do
        html =
          render_component(&PrismWeb.SystemLayer.Pairing.devices/1,
            prompt_id: "pairing-1",
            pairing: %{clients: {:ok, []}, waiting: {:ok, [waiting]}},
            shell: shell,
            myself: nil,
            button_class: ""
          )

        doc = LazyHTML.from_fragment(html)
        [offer] = Enum.to_list(LazyHTML.query(doc, ~s([data-test="pairing-waiting"])))
        text = offer |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()

        assert LazyHTML.attribute(offer, "data-ref") == ["ref-1"]

        approve = LazyHTML.query(offer, ~s([data-test="pairing-approve"]))

        if shell do
          assert LazyHTML.attribute(approve, "href") == [
                   "http://127.0.0.1:7340/passkey?ref=ref-1"
                 ]

          assert LazyHTML.attribute(approve, "target") == ["_blank"]

          assert text ==
                   "A browser asks to add a passkey Its code is 90536cacfa867215. Approve it " <>
                     "only if a browser in front of you shows this same code. If you did not ask " <>
                     "for it, leave it: it is forgotten five minutes after it was asked, and " <>
                     "nothing is added. Asked " <>
                     "2026-11-14 09:00 UTC Approve"
        else
          assert Enum.empty?(approve)

          assert text ==
                   "A browser asks to add a passkey Its code is 90536cacfa867215. Approve it " <>
                     "only if a browser in front of you shows this same code. If you did not ask " <>
                     "for it, leave it: it is forgotten five minutes after it was asked, and " <>
                     "nothing is added. Asked " <>
                     "2026-11-14 09:00 UTC Approve it in Your devices, in the CYFR app or on " <>
                     "your CYFR box's screen."
        end

        PrismWeb.Vocabulary.refute_vocabulary(html)
      end
    end

    test "the times are the browser's to show in its own time zone, a passkey's says it is its first " <>
           "sign-in, and an unencrypted device is told what to do" do
      device = %{
        client_id: "pcl_box",
        standing: "active",
        source: "device_cert",
        display_name: "CYFR box",
        holder_kind: "chip",
        paired_at: "2026-11-07T09:00:00Z",
        certificate_expires_at: "2026-11-08T09:00:00Z",
        storage: %{root: "unencrypted", data: "encrypted"}
      }

      # A passkey's row is written at its first sign-in here and never
      # again, so its time is that sign-in's, and the row says so.
      passkey = %{
        client_id: "pcl_passkey",
        standing: "active",
        source: "passkey",
        paired_at: "2026-11-06T22:15:00Z"
      }

      html =
        render_component(&PrismWeb.SystemLayer.Pairing.devices/1,
          prompt_id: "pairing-1",
          pairing: %{clients: {:ok, [device, passkey]}, waiting: {:ok, []}},
          myself: nil,
          button_class: ""
        )

      doc = LazyHTML.from_fragment(html)
      times = LazyHTML.query(doc, "time[data-local]")

      assert LazyHTML.attribute(times, "datetime") == [
               "2026-11-07T09:00:00Z",
               "2026-11-08T09:00:00Z",
               "2026-11-06T22:15:00Z"
             ]

      [_device, passkey_row] =
        Enum.to_list(LazyHTML.query(doc, ~s([data-test="pairing-client"])))

      assert passkey_row |> LazyHTML.text() |> String.replace(~r/\s+/, " ") =~
               "First signed in here 2026-11-06 22:15 UTC"

      [storage] = Enum.to_list(LazyHTML.query(doc, ~s([data-test="pairing-storage"])))

      assert storage |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim() ==
               "This device keeps its data unencrypted, whoever takes it reads everything " <>
                 "(system disk). Keep the device where only people you trust can reach it, or " <>
                 "install Ubuntu again with disk encryption turned on."

      assert Enum.empty?(LazyHTML.query(doc, ~s([data-test="pairing-waiting"])))
    end
  end
end
