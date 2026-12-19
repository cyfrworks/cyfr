# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsDevicesTest do
  @moduledoc """
  Settings' Devices page, kept as it stands open: a device
  removed from this CYFR there stays listed as removed with **Allow
  again** beside it, each change confirmed by a passkey of the person's
  account, and the device is out of this CYFR until it is allowed again.
  """

  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Sanctum.TestContext.Authenticator

  setup do
    Sanctum.Test.Newcomers.directory!()
    :ok
  end

  # A passkey's proof given from this client, as the account pages return
  # it to this browser's session.
  defp prove_here!(view, ref, authenticator) do
    view |> element(~s([data-test="confirm-passkey"][phx-value-ref="#{ref}"])) |> render_click()
    assert_push_event(view, "system_layer:hop", %{layer: "system-layer", url: url})
    [_page, fragment] = String.split(url, "#", parts: 2)
    {:ok, request} = fragment |> Prima.SignIn.parse_fragment() |> elem(1) |> Prima.SignIn.decode()
    ctx = :sys.get_state(view.pid).socket.assigns.context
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

  # A device of the person's account paired here, as its hello writes it.
  defp device!(athanor_id, user_id) do
    key = :crypto.strong_rand_bytes(32)
    now = DateTime.utc_now()
    id = Prima.UUID7.generate_id("pcl")

    {1, _} =
      Arca.Repo.insert_all(Arca.Schemas.PairedClient, [
        %{
          id: id,
          athanor_id: athanor_id,
          user_id: user_id,
          source_kind: "device_cert",
          source_id: id,
          device_public_key: key,
          holder_kind: "chip",
          display_name: "Kitchen box",
          standing: "active",
          inserted_at: now,
          updated_at: now
        }
      ])

    id
  end

  defp standing(id), do: Arca.Repo.get!(Arca.Schemas.PairedClient, id).standing

  defp pending(user_id, operation) do
    Arca.Repo.all(
      from(c in "pending_confirmations",
        where: c.user_id == ^user_id and c.operation == ^operation and c.state == "pending",
        select: %{ref: c.ref, action: c.action}
      )
    )
  end

  defp control(client_id),
    do: ~s([data-test="pairing-client"][data-client="#{client_id}"] button)

  defp devices!(%{conn: conn}) do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    authenticator = Sanctum.TestContext.passkey!(user.user_id)
    client_id = device!(athanor.id, user.user_id)

    {view, _html} = mount_athanor(conn, "/settings/devices", athanor)

    wait_until(
      fn -> has_element?(view, ~s([data-test="pairing-client"][data-client="#{client_id}"])) end,
      2_000,
      "the Devices list"
    )

    %{view: view, user: user, authenticator: authenticator, client_id: client_id}
  end

  # Reads of the list, as the operation's own calls count them.
  defp reads(view) do
    ctx = :sys.get_state(view.pid).socket.assigns.context

    Arca.Repo.aggregate(
      from(d in Arca.Schemas.DecisionLog,
        where: d.tool == "pairing" and d.action == "list" and d.athanor_id == ^ctx.athanor_id
      ),
      :count
    )
  end

  describe "the list left open" do
    setup :devices!

    test "is read again for its own person's sign-in, and for nobody else's",
         %{conn: conn, view: view, user: user} do
      ctx = :sys.get_state(view.pid).socket.assigns.context
      before = reads(view)
      for _ <- 1..3, do: log_in_user(conn, test_user())
      mine = device!(ctx.athanor_id, user.user_id)
      log_in_user(conn, user)
      wait_until(fn -> has_element?(view, control(mine)) end, 2_000, "the device that came")
      assert reads(view) == before + 1
      Cyfr.Test.Sandbox.end_views()
    end

    # L4: a device's lock retires its session (`Sanctum.DeviceUnlock.lock/2`),
    # and the list left open on another screen follows, as it does a sign-in.
    test "is read again as a session of its person's ends", %{view: view, user: user} do
      other = log_in_user(build_conn(), user)
      hash = other |> Plug.Conn.get_session(session_key()) |> Sanctum.Session.token_hash()
      wait_until(fn -> reads(view) > 0 end, 2_000, "the list")
      before = reads(view)

      Arca.Repo.delete_all(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash))

      :ok =
        Sanctum.Session.announce_revoked(
          Arca.Test.SuiteBoot.instance(),
          user.user_id,
          [hash],
          :signed_out
        )

      wait_until(fn -> reads(view) == before + 1 end, 2_000, "the list read again")
      assert render(view) =~ "Devices"
      Cyfr.Test.Sandbox.end_views()
    end

    # An installation allowed here connects, and another device pairs: each
    # begins a session, which is all this CYFR announces of it.
    test "shows a device that connects and one that comes, with one read for a notice, and " <>
           "keeps what is typed",
         %{view: view, user: user} do
      instance = Arca.Test.SuiteBoot.instance()
      ctx = :sys.get_state(view.pid).socket.assigns.context
      key = :crypto.strong_rand_bytes(32)
      peer = Base.encode16(key, case: :lower)

      {:ok, %{id: install}} =
        Arca.PairedClients.record_install(Sanctum.Context.actor(ctx), %{
          user_id: user.user_id,
          tunnel_key: key
        })

      path = ~s([data-client="#{install}"] [data-test="pairing-path"])
      announce = fn -> Sanctum.Telemetry.session_created(instance, user.user_id) end
      announce.()
      wait_until(fn -> has_element?(view, path, "Not connected") end, 2_000, "the installation")

      :ok = Sanctum.Link.channel_open(instance, "cyfr://link/test")
      :ok = Sanctum.Link.reconcile(instance, %{peer => "direct"})

      view
      |> element(~s([data-test="pairing-install"]))
      |> render_change(%{"entry" => "2af8 76a8"})

      came = device!(ctx.athanor_id, user.user_id)
      before = reads(view)
      announce.()

      wait_until(
        fn -> has_element?(view, path, "Connected directly through the link.") end,
        2_000,
        "the connected installation"
      )

      assert has_element?(view, ~s([data-test="pairing-client"][data-client="#{came}"]))
      assert reads(view) == before + 1
      assert has_element?(view, ~s([data-test="pairing-install-entry"][value="2af8 76a8"]))
      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "a press answered where it was made" do
    setup :devices!

    defp entered(view, entry) do
      view |> form(~s([data-test="pairing-install"]), %{"entry" => entry}) |> render_submit()
    end

    test "a code not entered, and one that names nothing, are refused under the field with no notice",
         %{view: view} do
      under = ~s(#pairing-install #pairing-install-entry-refusal[role="alert"])
      # The field names its refusal, so a reader hears it with the field.
      assert has_element?(
               view,
               ~s(#pairing-install-entry[aria-describedby="pairing-install-entry-refusal"])
             )

      refute has_element?(view, under)

      entered(view, "   ")
      assert has_element?(view, under, "Enter the code first.")
      refute has_element?(view, "#flash-error")

      # What was refused is no longer said once the field changes.
      view |> form(~s([data-test="pairing-install"]), %{"entry" => "0"}) |> render_change()
      refute has_element?(view, under)

      entered(view, "0000000000000000")
      refusal = view |> element(under) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
      assert String.trim(refusal) != ""
      refute refusal =~ "Enter the code first."
      refute has_element?(view, "#flash-error")
      refute has_element?(view, ~s([data-test="pairing-install-check"]))
    end

    test "an act refused is said in its row, with no notice, until the next press",
         %{view: view, client_id: client_id} do
      row = ~s([data-test="pairing-client"][data-client="#{client_id}"])
      refute has_element?(view, row <> ~s( [data-test="row-answer"]))

      # A hand-made press: the device was never removed, so nothing allows it again.
      render_click(view, "pairing_allow_again", %{"client" => client_id})

      assert has_element?(
               view,
               row <> ~s( [data-test="row-answer"][data-kind="refused"] [role="alert"])
             )

      refute has_element?(view, "#flash-error")
      assert standing(client_id) == "active"

      entered(view, " ")
      refute has_element?(view, row <> ~s( [data-test="row-answer"]))
    end
  end

  describe "a device removed from this CYFR" do
    setup :devices!

    test "stays listed as removed with Allow again, and allowing it again lets it back in",
         %{view: view, user: user, authenticator: authenticator, client_id: client_id} do
      assert has_element?(view, control(client_id), "Remove from this CYFR")

      view |> element(control(client_id), "Remove from this CYFR") |> render_click()

      assert [%{ref: ref, action: "pairing_revocation"}] = pending(user.user_id, "pairing.remove")
      prove_here!(view, ref, authenticator)

      wait_until(
        fn -> has_element?(view, control(client_id), "Allow again") end,
        2_000,
        "the removed device's Allow again"
      )

      assert standing(client_id) == "removed"
      refute has_element?(view, control(client_id), "Remove from this CYFR")

      assert has_element?(
               view,
               ~s([data-client="#{client_id}"] [data-test="pairing-scope"]),
               "this device cannot connect here until you allow it again"
             )

      view |> element(control(client_id), "Allow again") |> render_click()

      assert [%{ref: again, action: "pairing_readmission"}] =
               pending(user.user_id, "pairing.allow_again")

      # Nothing moves before the person's key confirms it.
      assert standing(client_id) == "removed"
      prove_here!(view, again, authenticator)

      wait_until(
        fn ->
          not has_element?(view, ~s([data-test="pairing-client"][data-client="#{client_id}"]))
        end,
        2_000,
        "the device allowed again"
      )

      # Revoked, so its next hello pairs it anew as a new client.
      assert standing(client_id) == "revoked"
      Cyfr.Test.Sandbox.end_views()
    end

    test "a removal put away while its proof waits is completed by a proof given elsewhere, " <>
           "and its card drawn again",
         %{view: view, user: user, client_id: client_id} do
      view |> element(control(client_id), "Remove from this CYFR") |> render_click()
      assert [%{ref: ref}] = pending(user.user_id, "pairing.remove")

      view |> element(~s([data-test="prompt-close"])) |> render_click()
      refute render(view) =~ ~s(data-open="true")
      assert standing(client_id) == "active"
      assert [%{ref: ^ref}] = pending(user.user_id, "pairing.remove")

      ctx = :sys.get_state(view.pid).socket.assigns.context
      Sanctum.TestContext.prove!(ctx, ref)

      wait_until(
        fn -> has_element?(view, control(client_id), "Allow again") end,
        2_000,
        "the removal completed and its card drawn again"
      )

      assert standing(client_id) == "removed"
      Cyfr.Test.Sandbox.end_views()
    end

    test "a removal the person dismisses changes nothing",
         %{view: view, user: user, client_id: client_id} do
      view |> element(control(client_id), "Remove from this CYFR") |> render_click()
      assert [%{ref: _ref}] = pending(user.user_id, "pairing.remove")
      view |> element(~s([data-test="prompt-dismiss"])) |> render_click()
      assert standing(client_id) == "active"
      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "what a removal ends, said before the press" do
    @installation "Ends the sign-ins made through this installation and the certificates it gave " <>
                    "your devices, and keeps it out of this CYFR until you allow it again. A device " <>
                    "that connects only through it is removed with it."

    @installation_removed "Removed from this CYFR: this installation cannot connect until you " <>
                            "allow it again and then allow its request. That brings back none of " <>
                            "the sign-ins or certificates that ended with it."

    @device "Ends this device's sign-ins and certificates at this CYFR, through every " <>
              "installation, and keeps it out until you allow it again. A passkey made on this " <>
              "device still signs you in here."

    # The person's installation, recorded as an approval writes it.
    defp install!(athanor_id, user_id) do
      {:ok, row} =
        Arca.PairedClients.record_install(
          Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), athanor_id),
          %{user_id: user_id, tunnel_key: :crypto.strong_rand_bytes(32)}
        )

      row.id
    end

    # The person's Devices page with the rows `made` wrote before it opened.
    defp listed!(conn, made) do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      authenticator = Sanctum.TestContext.passkey!(user.user_id)
      ids = made.(athanor.id, user.user_id)
      {view, _html} = mount_athanor(conn, "/settings/devices", athanor)

      wait_until(
        fn -> Enum.all?(ids, &has_element?(view, ~s([data-client="#{&1}"]))) end,
        2_000,
        "the Devices list"
      )

      %{view: view, user: user, authenticator: authenticator, ids: ids}
    end

    # The sentence beside a client's act.
    defp beside(view, id) do
      view
      |> element(~s([data-client="#{id}"] [data-test="pairing-scope"]))
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()
    end

    # What the confirmation the page asks says, as its card reads.
    defp asked(view) do
      view
      |> element("#system-layer")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")
    end

    defp removed!(view, user, authenticator, id) do
      view |> element(control(id), "Remove from this CYFR") |> render_click()
      asked = asked(view)
      assert [%{ref: ref}] = pending(user.user_id, "pairing.remove")
      prove_here!(view, ref, authenticator)

      wait_until(
        fn -> has_element?(view, control(id), "Allow again") end,
        2_000,
        "the removed row's Allow again"
      )

      asked
    end

    test "one installation of two: what goes with it is beside its act, and the other stands",
         %{conn: conn} do
      %{view: view, user: user, authenticator: authenticator, ids: [one, other]} =
        listed!(conn, fn athanor, user -> [install!(athanor, user), install!(athanor, user)] end)

      assert beside(view, one) == @installation
      assert beside(view, other) == @installation

      removed!(view, user, authenticator, one)

      assert beside(view, one) == @installation_removed
      assert {standing(one), standing(other)} == {"removed", "active"}
      assert beside(view, other) == @installation
      assert has_element?(view, control(other), "Remove from this CYFR")
    end

    test "the last installation: its act says the device that goes with it, its confirmation " <>
           "says nothing untrue of it, and its removed row says what does not come back",
         %{conn: conn} do
      %{view: view, user: user, authenticator: authenticator, ids: [last]} =
        listed!(conn, fn athanor, user -> [install!(athanor, user)] end)

      assert beside(view, last) =~ "A device that connects only through it is removed with it."

      asked = removed!(view, user, authenticator, last)

      # The confirmation is its one sentence, true of every kind; what
      # the removal ends stands beside the act just pressed.
      assert asked =~
               "It is signed out of this CYFR now. A device or an installation stays out unless you " <>
                 "allow it again; a passkey can sign in again at once."

      assert beside(view, last) == @installation_removed

      view |> element(control(last), "Allow again") |> render_click()
      assert [%{ref: _again}] = pending(user.user_id, "pairing.allow_again")
      assert standing(last) == "removed"
    end

    test "a device: its act says its passkey still signs in, before the press",
         %{conn: conn} do
      %{view: view, user: user, ids: [device]} =
        listed!(conn, fn athanor, user -> [device!(athanor, user)] end)

      assert beside(view, device) == @device

      view |> element(control(device), "Remove from this CYFR") |> render_click()
      assert [%{ref: _ref}] = pending(user.user_id, "pairing.remove")

      assert asked(view) =~
               "It is signed out of this CYFR now. A device or an installation stays out unless you " <>
                 "allow it again; a passkey can sign in again at once."

      assert standing(device) == "active"
    end
  end

  describe "the Devices list" do
    # This CYFR owns only its own bindings: each row removes its client
    # here, a removed device is allowed again beside it, and the list names
    # the two removals apart: from this CYFR, and its key from the account.
    test "names this CYFR's removal by each row's kind apart from removing the key everywhere" do
      device = %{
        client_id: "pcl_device",
        kid: nil,
        standing: "active",
        source: "device_cert",
        display_name: "cyfr on mira-laptop",
        paired_at: "2026-11-07T09:00:00Z"
      }

      removed = %{
        client_id: "pcl_removed",
        kid: nil,
        standing: "removed",
        source: "device_cert",
        display_name: "old box",
        paired_at: "2026-11-06T09:00:00Z"
      }

      passkey = %{
        client_id: "pcl_passkey",
        kid: "sha256:passkey",
        standing: "active",
        source: "passkey",
        paired_at: "2026-11-07T09:00:00Z"
      }

      html =
        render_component(&PrismWeb.SettingsLive.DevicesLive.devices/1,
          keys: {:ok, []},
          clients: {:ok, [device, removed, passkey]},
          waiting: {:ok, []}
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
               {"pcl_passkey", [{"pairing_remove", "Sign out this passkey here"}]}
             ]

      # Each act has its one sentence beside it, saying what it ends and
      # what brings it back.
      beside = fn id ->
        doc
        |> LazyHTML.query(~s([data-client="#{id}"] [data-test="pairing-scope"]))
        |> LazyHTML.text()
        |> String.replace(~r/\s+/, " ")
        |> String.trim()
      end

      assert beside.("pcl_device") ==
               "Ends this device's sign-ins and certificates at this CYFR, through every " <>
                 "installation, and keeps it out until you allow it again. A passkey made on " <>
                 "this device still signs you in here."

      assert beside.("pcl_passkey") ==
               "Ends its sign-ins at this CYFR. It stays a passkey of your account, and signing " <>
                 "in with it again brings it back."

      [scope] =
        doc
        |> LazyHTML.query(~s([data-client="pcl_removed"] [data-test="pairing-scope"]))
        |> Enum.to_list()

      assert String.trim(LazyHTML.text(scope)) ==
               "Removed from this CYFR: this device cannot connect here until you allow it again. " <>
                 "It is then paired anew, and none of its earlier connections come back. " <>
                 "Your passkey still signs you in here on it."

      # No paragraph stands over the list: what it said is beside each act.
      # The list says what it is for, what an installation is, which the
      # page calls nothing else, and why one computer can have two rows.
      assert Enum.empty?(LazyHTML.query(doc, ~s([data-test="devices-scope"])))

      assert doc |> LazyHTML.query("#devices-list") |> LazyHTML.text() =~
               "Only installations on this list can connect to this CYFR through its link; " <>
                 "an installation is the CYFR app on one device. A computer can stand here twice, " <>
                 "once for its own key and once for the CYFR app installed on it, each with " <>
                 "its own Remove."

      refute html =~ ~r/cop(y|ies) of the (CYFR )?app/

      refute html =~ "Revoke"
      PrismWeb.Vocabulary.refute_vocabulary(html)
    end

    # A passkey a browser offered for the account asks to be added with its
    # code. The box's own screen approves it on its shell's page, which it
    # opens with the request's public ref alone; any other surface says to
    # approve it in Settings, under Devices, in the CYFR app or on the box, in the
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
          render_component(&PrismWeb.SettingsLive.DevicesLive.devices/1,
            keys: {:ok, []},
            clients: {:ok, []},
            waiting: {:ok, [waiting]},
            shell: shell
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
                     "2026-11-14 09:00 UTC Approve it in Settings, under Devices, in the CYFR app or on " <>
                     "your CYFR box's screen."
        end

        PrismWeb.Vocabulary.refute_vocabulary(html)
      end
    end

    test "the times are the browser's to show in its own time zone, a passkey's says it is its first " <>
           "sign-in, and an unencrypted device is told what to do" do
      device = %{
        client_id: "pcl_box",
        kid: nil,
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
        kid: "sha256:passkey",
        standing: "active",
        source: "passkey",
        paired_at: "2026-11-06T22:15:00Z"
      }

      html =
        render_component(&PrismWeb.SettingsLive.DevicesLive.devices/1,
          keys: {:ok, []},
          clients: {:ok, [device, passkey]},
          waiting: {:ok, []}
        )

      doc = LazyHTML.from_fragment(html)
      times = LazyHTML.query(doc, "time[data-local]")

      assert LazyHTML.attribute(times, "datetime") == [
               "2026-11-07T09:00:00Z",
               "2026-11-08T09:00:00Z",
               "2026-11-06T22:15:00Z"
             ]

      # When each was added, and how its key is held, are under Details.
      passkey_details = LazyHTML.query(doc, ~s(details [data-details-of="pcl_passkey"]))

      assert passkey_details |> LazyHTML.text() |> String.replace(~r/\s+/, " ") =~
               "First signed in here 2026-11-06 22:15 UTC"

      assert doc
             |> LazyHTML.query(
               ~s(details [data-details-of="pcl_box"] [data-test="pairing-holder"])
             )
             |> LazyHTML.text() =~ "Unlocks with a PIN"

      for client <- Enum.to_list(LazyHTML.query(doc, ~s([data-test="pairing-client"]))),
          do: refute(LazyHTML.text(client) =~ ~r/UTC|PIN|First signed in/)

      # A warning is no detail: it stands in the row.
      assert Enum.empty?(LazyHTML.query(doc, ~s(details [data-test="pairing-storage"])))

      [storage] = Enum.to_list(LazyHTML.query(doc, ~s([data-test="pairing-storage"])))

      assert storage |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim() ==
               "This device keeps data unencrypted: whoever takes it reads what is on its " <>
                 "system disk, which is not encrypted. Keep the device where only people you " <>
                 "trust can reach it, or install its system again with disk encryption turned on."

      assert Enum.empty?(LazyHTML.query(doc, ~s([data-test="pairing-waiting"])))
    end
  end

  describe "a passkey a browser offered" do
    # A passkey the account pages made in a browser for the account
    # `identifier`, offered to the browser's own sign-in request.
    defp offered!(identifier) do
      instance = Arca.Test.SuiteBoot.instance()
      binding = {:browser, "csrf-#{System.unique_integer([:positive])}"}

      {:ok, %{request: request}} =
        Sanctum.SignIn.request(instance, :sign_in, binding, entry: :loopback)

      {pub, _priv} = :crypto.generate_key(:ecdh, :secp256r1)

      {:ok, key} =
        Prima.Identity.Key.new(
          alg: :es256,
          kind: :passkey,
          pub: pub,
          credential_id: :crypto.strong_rand_bytes(16)
        )

      answer = %Prima.SignIn.NewPasskey{
        challenge: request.challenge,
        identifier: identifier,
        key: key
      }

      assert {:ok, %{waiting: _code}} =
               Sanctum.SignIn.answer(instance, answer, binding, entry: :loopback)

      key
    end

    # The dock says one waits on any page, Settings open or closed (the
    # desktop stands beside every page, and its dock draws over Settings),
    # and says it no more once its time has ended.
    test "shows in the dock as it is offered, opens Devices, and goes as it expires",
         %{conn: conn} do
      person = test_user()
      identifier = Sanctum.TestContext.account!(person.user_id).identifier
      conn = log_in_user(conn, person)
      {desktop, _html} = mount_desktop(conn)
      {devices, _html} = mount_athanor(conn, "/settings/devices")
      refute has_element?(desktop, "#passkeys-waiting")

      key = offered!(identifier)
      notice = ~s(#canvas-dock #passkeys-waiting[href$="/settings/devices"])

      wait_until(
        fn -> has_element?(desktop, notice, "Passkey waiting") end,
        5_000,
        "the notice in the dock"
      )

      # The page itself carries no second copy of it.
      refute has_element?(devices, "#passkeys-waiting")
      code = Prima.SignIn.NewPasskey.code(key)

      wait_until(
        fn -> has_element?(devices, ~s([data-test="pairing-waiting-code"]), code) end,
        5_000,
        "the passkey on the Devices page"
      )

      # Its time ends: what the timer each view set sends is all it hears.
      instance = Arca.Test.SuiteBoot.instance()

      for {held, _waiting} <-
            Sanctum.CyfrCache.match(instance, {:sign_in_new_passkey, identifier, :_}),
          do: Sanctum.CyfrCache.invalidate(instance, held)

      for view <- [desktop, devices], do: send(view.pid, :waiting_passkeys)
      refute has_element?(desktop, "#passkeys-waiting")
      refute has_element?(devices, ~s([data-test="pairing-waiting"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # What a device says once its person approved or refused it takes the
    # notice off every open page of theirs, with no sign-in and no wait.
    test "goes from the dock and from Devices as a device decides it", %{conn: conn} do
      person = test_user()
      identifier = Sanctum.TestContext.account!(person.user_id).identifier
      conn = log_in_user(conn, person)
      {desktop, _html} = mount_desktop(conn)
      {devices, _html} = mount_athanor(conn, "/settings/devices")
      waiting = ~s([data-test="pairing-waiting"])

      offered!(identifier)
      wait_until(fn -> has_element?(desktop, "#passkeys-waiting") end, 5_000, "the notice")
      wait_until(fn -> has_element?(devices, waiting) end, 5_000, "the passkey on Devices")

      ctx = :sys.get_state(devices.pid).socket.assigns.context
      {:ok, [%{ref: ref}]} = Sanctum.SignIn.waiting(ctx, nil)

      assert {:ok, %{ref: ^ref}} =
               Sanctum.Gate.call_external("pairing", ctx, %{"action" => "settle", "ref" => ref})

      wait_until(
        fn -> not has_element?(desktop, "#passkeys-waiting") end,
        5_000,
        "the notice gone"
      )

      wait_until(fn -> not has_element?(devices, waiting) end, 5_000, "the passkey gone")
      Cyfr.Test.Sandbox.end_views()
    end
  end

  test "every label is tied to its control, and the page starts no call that could leave a press busy" do
    source =
      File.read!(
        Path.expand("../../../lib/prism_web/live/settings_live/devices_live.ex", __DIR__)
      )

    for [label] <- Regex.scan(~r/<label\b[^>]*>/s, source) do
      assert label =~ ~r/\bfor=/, "a label tied to no control: #{label}"
    end

    assert source =~ ~s(<.form_field label="Request or code" for="pairing-install-entry")
    # Every press is answered in its own reply; none runs off the event.
    refute source =~ ~r/start_async|assign_async|Task\./
  end
end
