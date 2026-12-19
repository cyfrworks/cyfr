# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.NewcomerTest do
  @moduledoc """
  A person is made here only by an admission of an account by its
  identifier (`Sanctum.Newcomer.admit/4`), with the account's identity
  row (identifier, directory, head, no key) and an athanor in one
  transaction. The setup token, current and unspent, makes the account
  that opens it the CYFR's administrator, once, a new person or one the
  CYFR holds, and writes their identifier's allow; the first such opening
  makes the installation's first person.
  An invitation admits without the door's allow rule, unless a deny names
  the identifier, redeeming the invitation and writing the identifier's
  allow in the admission's transaction. The open door admits an
  identifier `*` or an allow names. An admission onto an empty
  installation other than setup is refused; an identifier already a
  person here is a conflict.
  """

  # The setup token and the directory seam are process-wide.
  use ExUnit.Case, async: false

  alias Arca.Schemas.{Invitation, PersonIdentity, User}
  alias Sanctum.Door.Store
  alias Sanctum.Newcomer
  alias Sanctum.Test.{DirectoryServer, RegistryStub}

  @token String.duplicate("5e", 32)
  @digest Prima.Digest.sha256_hex(String.duplicate("5e", 32))
  @reissued String.duplicate("6f", 32)

  defp instance, do: Arca.Test.SuiteBoot.instance()

  setup_all do
    %{tls: DirectoryServer.tls()}
  end

  setup %{tls: tls} = tags do
    Arca.Test.Sandbox.setup!(tags)
    DirectoryServer.listen!()
    DirectoryServer.seam!(tls)
    dir = DirectoryServer.start!(tls)
    Sanctum.TestContext.setup_token!(@token)

    # The installation holds no person inside this test's transaction.
    Arca.Repo.delete_all(User)
    %{dir: dir}
  end

  # An account at the scripted directory, its head read and cached here as
  # the caller's verification leaves it.
  defp account!(dir) do
    account = DirectoryServer.account!(dir.dir, dir.url)
    head = DirectoryServer.cached!(account)
    %{identifier: account.identifier, directory_url: dir.url, head_hash: head.head_hash}
  end

  defp people, do: Arca.Repo.aggregate(User, :count)

  defp first!(dir) do
    account = account!(dir)
    {:ok, %{person: person}} = Newcomer.admit(instance(), {:setup, @digest}, account)
    {person, account}
  end

  describe "setup" do
    test "makes the first person, their account's row, athanor and allow, and then admits no one",
         %{dir: dir} do
      assert :ok = Newcomer.setup_open(instance(), @token)
      {person, account} = first!(dir)

      assert person.admission == "setup"
      assert person.platform_admin_at
      identifier = account.identifier

      assert %{identifier: ^identifier} =
               Arca.Repo.get_by!(PersonIdentity, user_id: person.id)

      assert {:ok, %{owner_user_id: owner}} =
               Sanctum.Tenancy.Athanors.get_by_owner(instance(), person.id)

      assert owner == person.id
      assert {:ok, true} = Store.allowed(instance(), "identifier", identifier)

      assert {:error, :setup_closed} = Newcomer.setup_open(instance(), @token)

      assert {:error, :setup_closed} =
               Newcomer.admit(instance(), {:setup, @digest}, account!(dir))

      assert people() == 1
    end

    test "a token that is not the configured one, or none configured, opens nothing", %{
      dir: dir
    } do
      assert {:error, :setup_closed} =
               Newcomer.admit(instance(), {:setup, String.duplicate("00", 32)}, account!(dir))

      assert {:error, :setup_closed} = Newcomer.setup_open(instance(), "short")
      assert {:error, :setup_closed} = Newcomer.setup_digest(String.upcase(@token))
      Sanctum.TestContext.setup_token!(nil)

      assert {:error, :setup_closed} =
               Newcomer.admit(instance(), {:setup, @digest}, account!(dir))

      assert {:error, :setup_closed} = Newcomer.setup_open(instance(), @token)
      assert people() == 0
    end

    test "a token re-issued makes a new account the administrator of a CYFR that has people, once",
         %{dir: dir} do
      {first, _account} = first!(dir)
      :ok = Newcomer.put_setup_token(instance(), @reissued)
      {:ok, reissued} = Newcomer.setup_digest(@reissued)

      account = account!(dir)
      assert {:ok, %{person: person}} = Newcomer.admit(instance(), {:setup, reissued}, account)
      assert person.admission == "setup"
      assert person.platform_admin_at
      assert {:ok, true} = Store.allowed(instance(), "identifier", account.identifier)

      assert {:error, :setup_closed} =
               Newcomer.admit(instance(), {:setup, reissued}, account!(dir))

      assert people() == 2
      assert Arca.Repo.get!(User, first.id).platform_admin_at
    end

    test "a token re-issued makes a person the CYFR holds its administrator, once, allows " <>
           "them and says so to the open People pages",
         %{dir: dir} do
      {first, _account} = first!(dir)
      account = account!(dir)
      {:ok, _} = Store.allow(instance(), "identifier", account.identifier, first.id)
      {:ok, %{person: held}} = Newcomer.admit(instance(), :open, account)
      refute held.platform_admin_at
      :ok = Newcomer.put_setup_token(instance(), @reissued)
      {:ok, reissued} = Newcomer.setup_digest(@reissued)

      # Every open People page hears of the administrator made.
      test = self()
      handler = "newcomer-promote-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :sanctum, :notify],
          fn _event, _measurements, %{kind: kind}, _ -> send(test, {:notified, kind}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, %{id: id, platform_admin_at: %DateTime{}}} =
               Newcomer.promote(instance(), held, reissued)

      assert_received {:notified, :people_changed}
      assert id == held.id
      assert Arca.Repo.get!(User, held.id).platform_admin_at
      assert {:error, :setup_closed} = Newcomer.promote(instance(), held, reissued)
      assert {:error, :setup_closed} = Newcomer.setup_open(instance(), @reissued)
    end

    test "a person the door denies is not promoted, and the token stays unspent", %{dir: dir} do
      {first, _account} = first!(dir)
      account = account!(dir)
      {:ok, _} = Store.allow(instance(), "identifier", account.identifier, first.id)
      {:ok, %{person: held}} = Newcomer.admit(instance(), :open, account)
      {:ok, _deny} = Store.deny(instance(), "identifier", account.identifier, first.id)
      :ok = Newcomer.put_setup_token(instance(), @reissued)
      {:ok, reissued} = Newcomer.setup_digest(@reissued)

      assert {:error, {:door, :denied}} = Newcomer.promote(instance(), held, reissued)
      refute Arca.Repo.get!(User, held.id).platform_admin_at
      assert :ok = Newcomer.setup_open(instance(), @reissued)
    end
  end

  describe "the open door" do
    test "admits nobody onto an empty installation", %{dir: dir} do
      {:ok, _} = Store.allow(instance(), "wildcard", "*", nil)
      assert {:error, :not_set_up} = Newcomer.admit(instance(), :open, account!(dir))
      assert people() == 0
    end

    test "admits an identifier * or an allow names, and a deny wins", %{dir: dir} do
      {first, _account} = first!(dir)

      stranger = account!(dir)
      assert {:error, {:door, :not_allowed}} = Newcomer.admit(instance(), :open, stranger)

      {:ok, _} = Store.allow(instance(), "identifier", stranger.identifier, first.id)
      assert {:ok, %{person: %{admission: "open"}}} = Newcomer.admit(instance(), :open, stranger)

      denied = account!(dir)
      {:ok, _} = Store.allow(instance(), "wildcard", "*", first.id)
      {:ok, _} = Store.deny(instance(), "identifier", denied.identifier, first.id)
      assert {:error, {:door, :denied}} = Newcomer.admit(instance(), :open, denied)
    end

    test "a switch turned off after the door's first read and before the admission commits " <>
           "refuses the newcomer, who is made nowhere",
         %{dir: dir} do
      {first, _account} = first!(dir)
      {:ok, _} = Store.allow(instance(), "wildcard", "*", first.id)
      late = account!(dir)

      # Right after the admission's read of the switch, before its
      # transaction, the switch goes off.
      handler = "newcomer-switch-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measurements, metadata, admitting ->
            if self() == admitting and metadata[:source] == "server_allowlist" and
                 "*" in (metadata[:params] || []) and Process.get(:switched) != true do
              Process.put(:switched, true)

              :ok =
                Task.async(fn -> Store.switch_off(instance()) end)
                |> Task.await(30_000)
            end
          end,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:error, {:door, :not_allowed}} = Newcomer.admit(instance(), :open, late)
      :telemetry.detach(handler)
      assert {:ok, false} = Store.wildcard(instance())
      assert people() == 1
    end

    test "an identifier already a person here is a conflict", %{dir: dir} do
      {first, account} = first!(dir)
      {:ok, _} = Store.allow(instance(), "wildcard", "*", first.id)

      assert {:error, :conflict} = Newcomer.admit(instance(), :open, account)
      assert people() == 1
    end
  end

  describe "an invitation" do
    setup %{dir: dir} do
      {first, _account} = first!(dir)
      ctx = Sanctum.TestContext.session!(first.id) |> Map.put(:platform_admin, true)
      {:ok, %{invitation: invitation, code: code}} = Sanctum.Invitations.create(ctx, nil)
      {:ok, hash} = Sanctum.Invitations.code_hash(code)
      %{first: first, invitation: invitation, hash: hash}
    end

    test "admits by its hash without the door, redeems it once and allows the identifier", %{
      dir: dir,
      invitation: invitation,
      hash: hash
    } do
      account = account!(dir)

      assert {:ok, %{person: %{admission: "invitation", id: user_id}}} =
               Newcomer.admit(instance(), {:invitation, hash}, account)

      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Invitation, invitation.id)
      assert {:ok, true} = Store.allowed(instance(), "identifier", account.identifier)

      assert {:error, :invitation_invalid} =
               Newcomer.admit(instance(), {:invitation, hash}, account!(dir))
    end

    # What the setting's sentence on the Platform page says: new people
    # per hour counts an invited newcomer too, with the door closed.
    test "is bounded by the mint rate as an open join is, while the door is closed", %{
      dir: dir,
      hash: hash
    } do
      {:ok, minted} =
        Sanctum.Tenancy.Athanors.count_created_since(
          instance(),
          DateTime.add(DateTime.utc_now(), -3600)
        )

      Sanctum.Test.Settings.put("mint_per_hour", minted)

      assert {:error, {:limit_reached, :mint_per_hour, ^minted}} =
               Newcomer.admit(instance(), {:invitation, hash}, account!(dir))

      Sanctum.Test.Settings.put("mint_per_hour", minted + 1)
      assert {:ok, _admitted} = Newcomer.admit(instance(), {:invitation, hash}, account!(dir))
    end

    test "a deny of the identifier wins, and leaves the invitation unspent", %{
      dir: dir,
      first: first,
      invitation: invitation,
      hash: hash
    } do
      account = account!(dir)
      {:ok, _} = Store.deny(instance(), "identifier", account.identifier, first.id)

      assert {:error, {:door, :denied}} = Newcomer.admit(instance(), {:invitation, hash}, account)
      assert %{redeemed_by: nil} = Arca.Repo.get!(Invitation, invitation.id)
      assert people() == 1
    end

    test "a hash that names no invitation admits no one", %{dir: dir} do
      assert {:error, :invitation_invalid} =
               Newcomer.admit(instance(), {:invitation, String.duplicate("0", 64)}, account!(dir))

      assert {:error, :invitation_invalid} =
               Newcomer.admit(instance(), {:invitation, nil}, account!(dir))
    end
  end

  describe "the account's name" do
    # The registry names each account; `:close` drops the lookup unanswered.
    defp named!(names, dir), do: RegistryStub.handles!(names, dir.url)

    defp slug(user_id) do
      {:ok, athanor} = Sanctum.Tenancy.Athanors.get_by_owner(instance(), user_id)
      {athanor.slug, athanor.name}
    end

    defp entry(identifier) do
      Enum.find(elem({:ok, _} = Store.list(instance()), 1), &(&1.value == identifier))
    end

    test "is the person's namespace, their athanor's slug and name, and labels setup's allow",
         %{dir: dir} do
      account = account!(dir)
      named!(%{"mira" => account.identifier}, dir)

      {:ok, %{person: person}} = Newcomer.admit(instance(), {:setup, @digest}, account)

      assert %{namespace: "mira"} = person
      assert slug(person.id) == {"mira", "mira"}

      assert %{effect: "allow", status: "allowed", label: "mira", note: "setup"} =
               entry(account.identifier)

      assert_received {:registry_request, %{path: "/v1/identities/" <> rest}}
      assert rest == account.identifier <> "/handle"
    end

    test "labels an invitation's allow and an open admission's own allow; a refusal at the " <>
           "door leaves nothing",
         %{dir: dir} do
      {first, _account} = first!(dir)
      invited = account!(dir)
      refused = account!(dir)
      named!(%{"oren" => invited.identifier, "wren" => refused.identifier}, dir)

      ctx = Sanctum.TestContext.session!(first.id) |> Map.put(:platform_admin, true)
      {:ok, %{code: code}} = Sanctum.Invitations.create(ctx, nil)
      {:ok, hash} = Sanctum.Invitations.code_hash(code)

      {:ok, %{person: oren}} = Newcomer.admit(instance(), {:invitation, hash}, invited)
      assert %{namespace: "oren"} = oren
      assert slug(oren.id) == {"oren", "oren"}
      assert %{effect: "allow", status: "allowed", label: "oren"} = entry(invited.identifier)

      assert {:error, {:door, :not_allowed}} = Newcomer.admit(instance(), :open, refused)
      assert entry(refused.identifier) == nil

      # Come in while anyone may join, the person is let in by their own
      # allow from then on: the switch turned off keeps them.
      {:ok, _} = Store.allow(instance(), "wildcard", "*", first.id)
      {:ok, %{person: wren}} = Newcomer.admit(instance(), :open, refused)

      assert %{effect: "allow", status: "allowed", label: "wren", added_by: added_by} =
               entry(refused.identifier)

      assert added_by == wren.id
      assert :ok = Store.switch_off(instance())
      assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), wren)
    end

    test "a lookup that fails, a name the account lacks, or a name a person here holds admits the person unnamed",
         %{dir: dir} do
      {first, _account} = first!(dir)
      {:ok, _} = Store.allow(instance(), "wildcard", "*", first.id)
      {:ok, holder} = Sanctum.Tenancy.Users.get(instance(), first.id)
      {:ok, _} = Sanctum.Tenancy.Users.set_namespace(instance(), holder, "held")

      lost = account!(dir)
      unheld = account!(dir)
      twice = account!(dir)

      # The registry drops `lost`'s lookup unanswered, names `twice` by the
      # name the first person holds here, and names `unheld` by none.
      RegistryStub.start!(fn %{path: "/v1/identities/" <> rest} ->
        case String.replace_suffix(rest, "/handle", "") do
          id when id == lost.identifier -> :close
          id when id == twice.identifier -> {200, name_answer("held", id)}
          _other -> RegistryStub.refusal(:handle_not_found)
        end
      end)

      for account <- [lost, unheld, twice] do
        {:ok, %{person: person}} = Newcomer.admit(instance(), :open, account)
        assert %{namespace: nil} = person
        assert {"me" <> _, "Me"} = slug(person.id)
      end
    end

    test "of two accounts taking one name at once, the later is admitted without the namespace, never refused",
         %{dir: dir} do
      {first, _account} = first!(dir)
      {:ok, _} = Store.allow(instance(), "wildcard", "*", first.id)
      early = account!(dir)
      late = account!(dir)

      # The registry names both accounts by one name, as it does a name it
      # gave the second after the first gave it up.
      RegistryStub.start!(fn %{path: "/v1/identities/" <> rest} ->
        {200, name_answer("mira", String.replace_suffix(rest, "/handle", ""))}
      end)

      # The later admission has learned its name and reads the door; at its
      # first door read, the earlier admission is made and takes the name,
      # before the later one mints.
      test_pid = self()
      handler = "newcomer-race-#{System.unique_integer([:positive])}"

      late_task =
        Task.async(fn ->
          receive do
            :go -> Newcomer.admit(instance(), :open, late)
          end
        end)

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measurements, metadata, late_pid ->
            if self() == late_pid and metadata[:source] == "server_allowlist" and
                 Process.get(:early_made) != true do
              Process.put(:early_made, true)

              made =
                Task.async(fn -> Newcomer.admit(instance(), :open, early) end)
                |> Task.await(30_000)

              send(test_pid, {:early, made})
            end
          end,
          late_task.pid
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      send(late_task.pid, :go)

      assert {:ok, %{person: late_person}} = Task.await(late_task, 30_000)
      assert_receive {:early, {:ok, %{person: early_person}}}, 30_000

      assert %{namespace: "mira"} = early_person
      assert slug(early_person.id) == {"mira", "mira"}
      assert %{namespace: nil} = late_person
      assert {"me" <> _, "Me"} = slug(late_person.id)
    end

    test "a name a sign-in records between the mint's read and its insert admits the person without it",
         %{dir: dir} do
      {first, _account} = first!(dir)
      {:ok, _} = Store.allow(instance(), "wildcard", "*", first.id)
      late = account!(dir)

      RegistryStub.start!(fn %{path: "/v1/identities/" <> rest} ->
        {200, name_answer("mira", String.replace_suffix(rest, "/handle", ""))}
      end)

      # When the mint has read the name free, a writer outside the mints'
      # order records it for the first person, as a sign-in that learned
      # their name does (`Sanctum.Tenancy.Users.set_namespace/3`).
      handler = "newcomer-taken-#{System.unique_integer([:positive])}"
      {:ok, holder} = Sanctum.Tenancy.Users.get(instance(), first.id)

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measurements, metadata, minter ->
            if self() == minter and metadata[:source] == "users" and
                 String.contains?(metadata[:query] || "", "namespace") and
                 Process.get(:name_taken) != true do
              Process.put(:name_taken, true)
              {:ok, _} = Sanctum.Tenancy.Users.set_namespace(instance(), holder, "mira")
            end
          end,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, %{person: person}} = Newcomer.admit(instance(), :open, late)
      :telemetry.detach(handler)
      assert Process.get(:name_taken)

      assert %{namespace: nil} = person
      assert {"me" <> _, "Me"} = slug(person.id)
      assert {:ok, %{namespace: "mira"}} = Sanctum.Tenancy.Users.get(instance(), first.id)
    end

    test "a name another person here holds still labels the allows admissions write", %{
      dir: dir
    } do
      {first, _account} = first!(dir)
      {:ok, holder} = Sanctum.Tenancy.Users.get(instance(), first.id)
      {:ok, _} = Sanctum.Tenancy.Users.set_namespace(instance(), holder, "held")
      invited = account!(dir)
      refused = account!(dir)

      RegistryStub.start!(fn %{path: "/v1/identities/" <> rest} ->
        {200, name_answer("held", String.replace_suffix(rest, "/handle", ""))}
      end)

      ctx = Sanctum.TestContext.session!(first.id) |> Map.put(:platform_admin, true)
      {:ok, %{code: code}} = Sanctum.Invitations.create(ctx, nil)
      {:ok, hash} = Sanctum.Invitations.code_hash(code)

      {:ok, %{person: person}} = Newcomer.admit(instance(), {:invitation, hash}, invited)
      assert %{namespace: nil} = person
      assert %{effect: "allow", label: "held"} = entry(invited.identifier)

      {:ok, _} = Store.allow(instance(), "wildcard", "*", first.id)
      {:ok, _} = Newcomer.admit(instance(), :open, refused)
      assert %{status: "allowed", label: "held"} = entry(refused.identifier)
    end

    defp name_answer(name, identifier) do
      RegistryStub.answer(%{
        "protocol" => Prima.HandleAnswer.protocol(),
        "registry" => RegistryStub.host(),
        "handle" => name,
        "identifier" => identifier,
        "directory" => RegistryStub.directory()
      })
    end
  end

  test "an account that does not read admits no one" do
    for account <- [
          %{identifier: "per_x", directory_url: "https://dir.example", head_hash: "sha256:x"},
          :none,
          %{}
        ] do
      assert {:error, {:invalid_argument, _}} =
               Newcomer.admit(instance(), {:setup, @digest}, account)
    end

    assert people() == 0
  end
end
