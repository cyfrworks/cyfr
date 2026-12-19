# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.SignInTest do
  @moduledoc """
  Sign-in, confirmation and registry signatures by a request this CYFR
  mints (`Sanctum.SignIn`), against a scripted directory serving the
  account's log. A request is held for its challenge, bound to the
  browser or channel that asked, and spent on the first answer: a
  replayed answer, an answer from another browser and an answer past the
  request's expiry each sign no one in. A passkey's answer signs in the
  person its identifier names, or admits a new one under the setup token,
  an invitation or the door, and the session is bound to the key that
  signed and the head it was verified under. A `confirm` answer confirms
  only the person's own record; a `registry` answer is the signed
  request; a device answers over its channel.
  """

  # The directory seam, the setup token, the public URL and the directory
  # setting are process-wide.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.{Session, User}
  alias Prima.SignIn.DeviceAnswer
  alias Sanctum.SignIn
  alias Sanctum.Tenancy.Users
  alias Sanctum.Test.{DirectoryServer, RegistryStub}

  @token String.duplicate("5e", 32)
  @origin "https://cyfr.example"
  @browser {:browser, "csrf-of-this-browser"}

  setup_all do
    %{tls: DirectoryServer.tls()}
  end

  setup %{tls: tls} = tags do
    Arca.Test.Sandbox.setup!(tags)
    Prima.Test.RateLimiter.reset!()
    DirectoryServer.listen!()
    DirectoryServer.seam!(tls)
    dir = DirectoryServer.start!(tls)

    Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)

    Sanctum.TestContext.change_values!(
      &%{put_in(&1.addresses.browser, {:domain, @origin}) | exposure: :public}
    )

    Sanctum.TestContext.setup_token!(@token)

    # The installation holds no person inside this test's transaction: the
    # first person is setup's question.
    Arca.Repo.delete_all(User)

    account = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
    %{dir: dir, account: account}
  end

  # This CYFR answers at its browser address here (`@origin`): a request
  # is minted, and its answer taken, at the proxy entry unless a test
  # names another.
  defp requested(purpose, binding, opts \\ []),
    do: SignIn.request(instance(), purpose, binding, Keyword.put_new(opts, :entry, :proxy))

  defp answered(answer, binding, opts \\ []),
    do: SignIn.answer(instance(), answer, binding, Keyword.put_new(opts, :entry, :proxy))

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp passkey!(account, dir), do: DirectoryServer.add_passkey!(dir.dir, account)

  defp minted(purpose, binding, opts \\ []) do
    {:ok, %{request: request, url: url}} = requested(purpose, binding, opts)
    {request, url}
  end

  defp answer(request, account, opts \\ []),
    do: DirectoryServer.passkey_answer(request, account, hd(account.passkeys), opts)

  # The account's first person, made by setup through a sign-in.
  defp first!(account) do
    {request, _url} = minted(:sign_in, @browser, admission: {:setup, @token})
    {:ok, %{user: user}} = answered(answer(request, account), @browser)
    user
  end

  # The person's own context, as their session establishes it.
  defp person_context(user, athanor_id, session) do
    Sanctum.Context.build(
      instance: instance(),
      user_id: user.id,
      athanor_id: athanor_id,
      provider: "passkey",
      auth_method: :session,
      authenticated: true,
      session_token_hash: session.token_hash,
      permissions: Sanctum.Context.person_permissions(),
      via: :screen
    )
  end

  defp sessions(user_id),
    do: Arca.Repo.all(from(s in Session, where: s.user_id == ^user_id))

  describe "the request" do
    test "is this CYFR's, returns to its sign-in page, and sends a browser to the account pages",
         %{dir: dir} do
      {request, url} = minted(:sign_in, @browser)

      assert request.purpose == :sign_in
      assert request.audience == @origin
      assert request.return == @origin <> "/login"
      assert byte_size(request.challenge) == 32
      assert url == dir.url <> "/account/sign#" <> Prima.SignIn.fragment(request)

      {new, new_url} = minted(:sign_in, @browser, page: {:new, "mira"})

      assert new_url ==
               dir.url <> "/account/new#name=mira&request=" <> Prima.SignIn.fragment(new)
    end

    test "a channel's request names the account it speaks for, and has no page", %{
      account: account
    } do
      assert {:error, {:invalid_argument, _}} = requested(:sign_in, {:channel, "pcl_1"})

      assert {:ok, %{url: nil}} =
               requested(:sign_in, {:channel, "pcl_1"}, identifier: account.identifier)
    end
  end

  describe "a sign-in" do
    test "a request minted at the private address is refused at the browser address, and the " <>
           "reverse; each is taken at its own",
         %{account: account} do
      user = first!(account)
      before = length(sessions(user.id))

      {private, _url} = minted(:sign_in, @browser, entry: :loopback)
      assert private.audience == Sanctum.private_address(instance())
      assert private.return == Sanctum.private_address(instance()) <> "/login"

      assert {:error, :answer_refused} =
               answered(answer(private, account), @browser, entry: :proxy)

      {browser, _url} = minted(:sign_in, @browser, entry: :proxy)
      assert browser.audience == @origin

      assert {:error, :answer_refused} =
               answered(answer(browser, account), @browser, entry: :loopback)

      assert length(sessions(user.id)) == before

      {private, _url} = minted(:sign_in, @browser, entry: :loopback)

      assert {:ok, %{purpose: :sign_in}} =
               answered(answer(private, account), @browser, entry: :loopback)

      {browser, _url} = minted(:sign_in, @browser, entry: :proxy)

      assert {:ok, %{purpose: :sign_in}} =
               answered(answer(browser, account), @browser, entry: :proxy)

      # Each session records the address it was made at.
      assert user.id |> sessions() |> Enum.map(& &1.address) |> Enum.frequencies() ==
               Map.new([
                 {Sanctum.private_address(instance()), 1},
                 {@origin, 1 + before}
               ])
    end

    test "a request at no entry, or at the proxy entry of a server with no browser address, " <>
           "is not minted" do
      assert {:error, :unavailable} = SignIn.request(instance(), :sign_in, @browser, [])
      Sanctum.TestContext.change_values!(&put_in(&1.addresses.browser, nil))

      assert {:error, :unavailable} =
               SignIn.request(instance(), :sign_in, @browser, entry: :proxy)
    end

    test "setup's admits the first person, bound to the key and head, and then opens nothing", %{
      account: account
    } do
      user = first!(account)

      assert user.admission == "setup"
      assert user.platform_admin_at
      assert {:ok, identifier} = Users.identifier(instance(), user.id)
      assert identifier == account.identifier

      [session] = sessions(user.id)
      assert session.kid == Prima.Identity.Key.kid(hd(account.passkeys).pub)
      assert session.head == DirectoryServer.head(account)

      # The door admits the first account by the allow setup wrote.
      assert {:ok, true} =
               Sanctum.Door.Store.allowed(instance(), "identifier", account.identifier)
    end

    test "a person this CYFR holds signs in again by any passkey their log lists", %{
      dir: dir,
      account: account
    } do
      user = first!(account)
      account = passkey!(account, dir)
      second = List.last(account.passkeys)

      {request, _url} = minted(:sign_in, @browser)

      assert {:ok, %{purpose: :sign_in, user: %{id: same}, session_token: token}} =
               answered(
                 DirectoryServer.passkey_answer(request, account, second),
                 @browser
               )

      assert same == user.id
      assert is_binary(token)
    end

    test "a passkey removed and added again signs in on the head that lists it again, and the session stands",
         %{dir: dir, account: account} do
      user = first!(account)
      [before] = sessions(user.id)
      passkey = hd(account.passkeys)

      {:ok, key} =
        Prima.Identity.Key.new(
          alg: :es256,
          kind: :passkey,
          pub: passkey.pub,
          credential_id: passkey.credential_id
        )

      # Both entries land while this CYFR's cached head is fresh and still
      # lists the passkey from before its removal.
      account = DirectoryServer.remove_key!(dir.dir, account, Prima.Identity.Key.kid(passkey.pub))
      account = DirectoryServer.extend!(account, kind: :add_key, key: key)
      DirectoryServer.publish(dir.dir, account.identifier, account.log)

      {request, _url} = minted(:sign_in, @browser)

      assert {:ok, %{purpose: :sign_in, user: %{id: same}, session_token: token}} =
               answered(answer(request, account), @browser)

      assert same == user.id
      hash = Sanctum.Session.token_hash(token)
      kid = Prima.Identity.Key.kid(passkey.pub)
      head = DirectoryServer.head(account)

      # The session from before the removal is retired; the new one is
      # bound to the head that lists the passkey again.
      assert [%{token_hash: ^hash, kid: ^kid, head: ^head}] = sessions(user.id)
      refute before.token_hash == hash

      # A refresh past the bound reads nothing after that head.
      Arca.Repo.update_all(Arca.Schemas.DirectoryHead,
        set: [verified_at: ~U[2000-01-01 00:00:00Z]]
      )

      assert {:ok, %{head_hash: ^head}} =
               Sanctum.IdentityFreshness.fresh?(instance(), account.identifier)

      assert [%{token_hash: ^hash, kid: ^kid, head: ^head}] = sessions(user.id)
    end

    test "a browser's sign-in records the browser and system its user agent names", %{
      dir: dir,
      account: account
    } do
      user = first!(account)
      account = passkey!(account, dir)
      {request, _url} = minted(:sign_in, @browser)

      safari =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 " <>
          "(KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1"

      assert {:ok, %{purpose: :sign_in, session_token: token}} =
               answered(
                 DirectoryServer.passkey_answer(request, account, List.last(account.passkeys)),
                 @browser,
                 user_agent: safari
               )

      hash = Sanctum.Session.token_hash(token)
      [session] = Enum.filter(sessions(user.id), &(&1.token_hash == hash))
      assert {session.browser, session.system} == {"Safari", "iOS"}
    end

    # Refused, the account reads that it is not invited, by its @name when
    # the registry says it.
    test "a new account is admitted by the door's * alone, and refused without it", %{
      dir: dir,
      account: account
    } do
      first = first!(account)
      stranger = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)

      {request, _url} = minted(:sign_in, @browser)

      assert {:error, {:not_invited, nil}} =
               answered(answer(request, stranger), @browser)

      {:ok, _entry} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      {request, _url} = minted(:sign_in, @browser)

      assert {:ok, %{user: %{admission: "open"}}} =
               answered(answer(request, stranger), @browser)
    end

    # Back in after a block, the private chat it closed is in both lists
    # again, with its lines, with nothing to press.
    test "a person who signs in again after a block has their private chats open again, for both",
         %{dir: dir, account: account} do
      first = first!(account)
      una = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
      {:ok, _entry} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      {request, _url} = minted(:sign_in, @browser)
      {:ok, %{user: %{id: una_id}}} = answered(answer(request, una), @browser)

      {:ok, %{id: pair}} = Sanctum.SharedThreads.pair(instance(), first.id, una_id)
      {:ok, row} = Sanctum.Tenancy.Users.get(instance(), una_id)
      {:ok, denied} = Sanctum.Tenancy.Users.deny(instance(), row)
      {:ok, _} = Sanctum.Tenancy.Users.allow(instance(), denied)

      listed = fn who ->
        {:ok, threads} = Sanctum.SharedThreads.list(instance(), who)
        Enum.any?(threads, &(&1.id == pair and &1.status == "active"))
      end

      refute listed.(first.id)

      {request, _url} = minted(:sign_in, @browser)
      assert {:ok, %{user: %{id: ^una_id}}} = answered(answer(request, una), @browser)

      assert listed.(first.id)
      assert listed.(una_id)
    end

    # Unblock lifts the block and lets nobody in, whichever way the block
    # named them: the person's row sends their id, the @name field the
    # identifier it stands for. The old row is the one an older door wrote
    # for an id, beside the allow it left.
    for road <- [:person, :identifier, :old_row] do
      test "a person blocked (#{road}) and unblocked is not in until an invitation or the " <>
             "switch lets them in",
           %{dir: dir, account: account} do
        first = first!(account)
        una = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
        {:ok, _entry} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
        {request, _url} = minted(:sign_in, @browser)
        {:ok, %{user: %{id: una_id}}} = answered(answer(request, una), @browser)
        :ok = Sanctum.Door.Store.switch_off(instance())
        admin = first.id |> Sanctum.TestContext.session!() |> Map.put(:platform_admin, true)
        door = &Sanctum.Provider.handle("door", admin, &1)

        here? = fn ->
          {:ok, %{people: people}} = door.(%{"action" => "list"})
          Enum.any?(people, &(&1.user_id == una_id))
        end

        signed_in = fn opts ->
          {request, _url} = minted(:sign_in, @browser, opts)
          answered(answer(request, una), @browser)
        end

        block_and_unblock = fn ->
          assert here?.()

          case unquote(road) do
            :person -> {:ok, _} = door.(%{"action" => "deny", "value" => una_id})
            :identifier -> {:ok, _} = door.(%{"action" => "deny", "value" => una.identifier})
            :old_row -> old_block!(una_id, first.id)
          end

          assert {:error, {:not_invited, _name}} = signed_in.([])

          {:ok, %{blocked: [%{id: deny, person: ^una_id}]}} = door.(%{"action" => "list"})

          assert {:ok, %{restored: 1, standing: "not_allowed"}} =
                   door.(%{"action" => "remove", "id" => deny, "effect" => "deny"})

          # Nothing of theirs is left at the door, and nobody is blocked.
          assert {:ok, %{blocked: [], waiting: []}} = door.(%{"action" => "list"})
          {:ok, entries} = Sanctum.Door.Store.list(instance())
          refute Enum.any?(entries, &(&1.value in [una_id, una.identifier]))
          refute here?.()
          assert {:error, {:not_invited, _name}} = signed_in.([])
          assert sessions(una_id) == []
        end

        block_and_unblock.()

        {:ok, %{code: code}} = Sanctum.Invitations.create(admin, nil)
        {:ok, hash} = Sanctum.Invitations.code_hash(code)

        assert {:ok, %{user: %{id: ^una_id}}} = signed_in.(admission: {:invitation, hash})
        block_and_unblock.()

        {:ok, _entry} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
        assert {:ok, %{user: %{id: ^una_id}}} = signed_in.([])
        assert here?.()
      end
    end

    # What an older door's block of a person's id left: a deny of the id,
    # the allow of their account beside it, and the person denied.
    defp old_block!(user_id, by) do
      {:ok, _deny} =
        Arca.Doors.insert(Prima.Actor.system(instance()), %{
          kind: "person",
          value: user_id,
          effect: "deny",
          status: "allowed",
          added_by: by
        })

      {:ok, row} = Users.get(instance(), user_id)
      {:ok, _denied} = Users.deny(instance(), row)
    end

    # Removed, then back in while anyone may join: the sign-in writes
    # their own allow, so the switch going off keeps them; one removed
    # who did not come back holds none and is out.
    test "a removed person who signs in again while anyone may join stays when the switch " <>
           "goes off, and one who did not come back stays out",
         %{dir: dir, account: account} do
      first = first!(account)
      una = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
      sol = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
      {:ok, _entry} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      {request, _url} = minted(:sign_in, @browser)
      {:ok, %{user: %{id: una_id}}} = answered(answer(request, una), @browser)
      {request, _url} = minted(:sign_in, @browser)
      {:ok, %{user: %{id: sol_id}}} = answered(answer(request, sol), @browser)
      :ok = Sanctum.Door.Store.switch_off(instance())

      {:ok, entries} = Sanctum.Door.Store.list(instance())

      for %{effect: "allow", value: value, id: id} <- entries,
          value in [una.identifier, sol.identifier] do
        {:ok, _} = Sanctum.Door.Store.remove(instance(), id, "allow", %{open: false})
      end

      {:ok, _entry} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      {request, _url} = minted(:sign_in, @browser)
      assert {:ok, %{user: %{id: ^una_id}}} = answered(answer(request, una), @browser)

      assert :ok = Sanctum.Door.Store.switch_off(instance())
      assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), %{id: una_id})
      assert {:error, :not_allowed} = Sanctum.Door.admit_person(instance(), %{id: sol_id})
    end

    test "the setup token admits no second account", %{dir: dir, account: account} do
      _first = first!(account)
      stranger = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)

      {request, _url} = minted(:sign_in, @browser, admission: {:setup, @token})

      assert {:error, :setup_closed} = answered(answer(request, stranger), @browser)
    end
  end

  # A token re-issued once people exist (`Sanctum.Newcomer.put_setup_token/2`):
  # the account that opens it becomes the CYFR's administrator, once, an
  # account the CYFR holds and a new one alike.
  describe "a setup token re-issued" do
    @reissued String.duplicate("6f", 32)
    @replacement String.duplicate("7a", 32)

    setup %{dir: dir, account: account} do
      first = first!(account)
      {:ok, _entry} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      held = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
      {request, _url} = minted(:sign_in, @browser)
      {:ok, %{user: person}} = answered(answer(request, held), @browser)
      refute person.platform_admin_at
      :ok = Sanctum.Newcomer.put_setup_token(instance(), @reissued)
      %{held: held, person: person}
    end

    defp admin?(user_id), do: not is_nil(Arca.Repo.get!(User, user_id).platform_admin_at)

    test "makes an account this CYFR holds its administrator as it signs in, once", %{
      dir: dir,
      held: held,
      person: person
    } do
      {request, _url} = minted(:sign_in, @browser, admission: {:setup, @reissued})

      assert {:ok, %{user: %{id: id}, session_token: token}} =
               answered(answer(request, held), @browser)

      assert id == person.id
      assert is_binary(token)
      assert admin?(person.id)

      # Spent: the same link refuses an account held and a new one, and
      # signs no one in by it.
      another = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)

      for account <- [held, another] do
        {request, _url} = minted(:sign_in, @browser, admission: {:setup, @reissued})
        assert {:error, :setup_closed} = answered(answer(request, account), @browser)
      end

      assert {:error, :not_found} = Users.get_by_identifier(instance(), another.identifier)
    end

    test "makes a new account the administrator of a CYFR that has people, once", %{dir: dir} do
      newcomer = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
      {request, _url} = minted(:sign_in, @browser, admission: {:setup, @reissued})

      assert {:ok, %{user: %{id: id, admission: "setup"}}} =
               answered(answer(request, newcomer), @browser)

      assert admin?(id)

      later = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
      {request, _url} = minted(:sign_in, @browser, admission: {:setup, @reissued})
      assert {:error, :setup_closed} = answered(answer(request, later), @browser)
    end

    test "a sign-in that read the token before its replacement is refused after it, and grants no role",
         %{dir: dir, held: held, person: person} do
      {in_flight, _url} = minted(:sign_in, @browser, admission: {:setup, @reissued})
      newcomer = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
      {in_flight_new, _url} = minted(:sign_in, @browser, admission: {:setup, @reissued})

      :ok = Sanctum.Newcomer.put_setup_token(instance(), @replacement)

      assert {:error, :setup_closed} = answered(answer(in_flight, held), @browser)
      refute admin?(person.id)
      assert {:error, :setup_closed} = answered(answer(in_flight_new, newcomer), @browser)
      assert {:error, :not_found} = Users.get_by_identifier(instance(), newcomer.identifier)

      # The replacement admits in its new form.
      assert :ok = Sanctum.Newcomer.setup_open(instance(), @replacement)
      {request, _url} = minted(:sign_in, @browser, admission: {:setup, @replacement})
      assert {:ok, %{user: %{id: id}}} = answered(answer(request, held), @browser)
      assert id == person.id
      assert admin?(person.id)
    end

    test "the request holds the token's digest, never the token" do
      {request, _url} = minted(:sign_in, @browser, admission: {:setup, @reissued})
      {:ok, digest} = Sanctum.Newcomer.setup_digest(@reissued)

      assert {:ok, %{admission: {:setup, ^digest}} = held} =
               Sanctum.CyfrCache.get(instance(), {:sign_in_request, request.challenge})

      refute inspect(held, limit: :infinity, printable_limit: :infinity) =~ @reissued
    end
  end

  # Get your @name on the setup and invitation pages sends the browser
  # to the new page offered a name; the answer records it as the person's
  # name only once the registry names the answering account by it.
  describe "a name offered at the new page" do
    test "is recorded once the registry names the account that answered by it", %{
      account: account,
      dir: dir
    } do
      RegistryStub.handles!(%{"mira" => account.identifier}, dir.url)

      {request, url} =
        minted(:sign_in, @browser, admission: {:setup, @token}, page: {:new, "mira"})

      assert url =~ "/account/new#name=mira&request="

      assert {:ok, %{purpose: :sign_in, user: %{id: id, namespace: "mira"}}} =
               answered(answer(request, account), @browser)

      assert {:ok, %{namespace: "mira"}} = Users.get(instance(), id)
      assert_received {:registry_request, %{path: "/v1/handles/mira"}}
    end

    test "records nothing when the registry names another account, none, or does not answer; the sign-in stands",
         %{account: account, dir: dir} do
      first = first!(account)
      {:ok, _entry} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      stranger = DirectoryServer.account!(dir.dir, dir.url)
      RegistryStub.handles!(%{"taken" => stranger.identifier, "lost" => :close}, dir.url)

      for name <- ["taken", "unheld", "lost"] do
        newcomer = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
        {request, _url} = minted(:sign_in, @browser, page: {:new, name})

        assert {:ok, %{purpose: :sign_in, user: user, session_token: token}} =
                 answered(answer(request, newcomer), @browser),
               name

        assert is_binary(token)
        assert {:ok, %{namespace: nil}} = Users.get(instance(), user.id), name
      end
    end

    test "a sign-in that offered none learns the account's name from the registry, by its identifier",
         %{account: account, dir: dir} do
      RegistryStub.handles!(%{"mira" => account.identifier}, dir.url)
      {request, url} = minted(:sign_in, @browser, admission: {:setup, @token}, page: {:new, nil})
      assert url =~ "/account/new#name=&request="

      assert {:ok, %{purpose: :sign_in, user: %{id: id, namespace: "mira"}}} =
               answered(answer(request, account), @browser)

      assert {:ok, %{namespace: "mira"}} = Users.get(instance(), id)
      assert_received {:registry_request, %{path: "/v1/identities/" <> rest}}
      assert rest == account.identifier <> "/handle"
      refute_received {:registry_request, %{path: "/v1/handles/" <> _}}

      # Recorded once: the next sign-in asks nothing.
      {again, _url} = minted(:sign_in, @browser)

      assert {:ok, %{user: %{namespace: "mira"}}} =
               answered(answer(again, account), @browser)

      refute_received {:registry_request, _}
    end

    test "an account holding no name, or a registry that does not answer, records nothing; the sign-in stands",
         %{account: account, dir: dir} do
      RegistryStub.handles!(%{}, dir.url)
      {request, _url} = minted(:sign_in, @browser, admission: {:setup, @token}, page: {:new, nil})

      assert {:ok, %{purpose: :sign_in, user: user, session_token: token}} =
               answered(answer(request, account), @browser)

      assert is_binary(token)
      assert {:ok, %{namespace: nil}} = Users.get(instance(), user.id)
      assert_received {:registry_request, %{path: "/v1/identities/" <> _}}

      RegistryStub.start!(fn _ -> :close end)
      {again, _url} = minted(:sign_in, @browser)

      capture_log(fn ->
        assert {:ok, %{user: %{namespace: nil}}} = answered(answer(again, account), @browser)
      end)
    end
  end

  describe "an answer" do
    test "replayed, it meets a spent request", %{account: account} do
      _first = first!(account)
      {request, _url} = minted(:sign_in, @browser)
      answered = answer(request, account)

      assert {:ok, _signed_in} = answered(answered, @browser)
      assert {:error, :answer_refused} = answered(answered, @browser)
    end

    test "from another browser signs no one in, and spends the request", %{account: account} do
      user = first!(account)
      {request, _url} = minted(:sign_in, @browser)
      answered = answer(request, account)
      before = length(sessions(user.id))

      assert {:error, :answer_refused} =
               answered(answered, {:browser, "csrf-of-another-browser"})

      assert {:error, :answer_refused} =
               answered(answered, {:session, :crypto.strong_rand_bytes(32)})

      assert {:error, :answer_refused} = answered(answered, @browser)
      assert length(sessions(user.id)) == before
    end

    test "past its request's expiry signs no one in", %{account: account} do
      user = first!(account)
      {request, _url} = minted(:sign_in, @browser)
      before = length(sessions(user.id))

      assert {:error, :answer_refused} =
               answered(answer(request, account), @browser, now: request.expires_at)

      assert length(sessions(user.id)) == before
    end

    test "to a request this CYFR minted for another audience signs no one in", %{
      account: account
    } do
      user = first!(account)
      {request, _url} = minted(:sign_in, @browser)
      before = length(sessions(user.id))

      # The same request held, while this CYFR now answers at another origin:
      # the request's audience is no longer this CYFR's.
      Sanctum.TestContext.change_values!(
        &put_in(&1.addresses.browser, {:domain, "https://another.example"})
      )

      assert {:error, :answer_refused} = answered(answer(request, account), @browser)
      assert length(sessions(user.id)) == before
    end

    test "as the fragment the account pages return, in its one spelling", %{account: account} do
      _first = first!(account)
      {request, _url} = minted(:sign_in, @browser)
      fragment = request |> answer(account) |> Prima.SignIn.fragment()

      assert {:error, :answer_refused} = answered(fragment <> "=", @browser)
      assert {:ok, %{purpose: :sign_in}} = answered(fragment, @browser)
    end

    test "by a passkey at another origin, without user verification, or of another account, is refused",
         %{dir: dir, account: account} do
      _first = first!(account)
      stranger = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)

      for opts <- [
            [origin: "https://elsewhere.example"],
            [host: "elsewhere.example"],
            [flags: 0x01],
            [identifier: stranger.identifier]
          ] do
        {request, _url} = minted(:sign_in, @browser)

        assert {:error, :answer_refused} =
                 answered(answer(request, account, opts), @browser),
               inspect(opts)
      end
    end

    test "of an account gone at its directory is refused gone", %{dir: dir, account: account} do
      _first = first!(account)
      DirectoryServer.tombstone(dir.dir, account.identifier)

      Arca.Repo.update_all(Arca.Schemas.DirectoryHead,
        set: [verified_at: ~U[2000-01-01 00:00:00Z]]
      )

      {request, _url} = minted(:sign_in, @browser)
      assert {:error, :identity_gone} = answered(answer(request, account), @browser)
    end
  end

  describe "a passkey for an account a browser holds none of" do
    # The person this CYFR holds, whose account is left with its box's
    # device key alone, and their own context; and another browser.
    setup %{dir: dir, account: account} do
      user = first!(account)
      {:ok, %{id: athanor_id}} = Sanctum.Tenancy.Athanors.get_by_owner(instance(), user.id)
      [session] = sessions(user.id)
      [passkey] = account.passkeys
      account = DirectoryServer.remove_key!(dir.dir, account, Prima.Identity.Key.kid(passkey.pub))

      %{
        account: %{account | passkeys: []},
        ctx: person_context(user, athanor_id, session),
        other: {:browser, "csrf-of-another-browser"}
      }
    end

    # A passkey the account pages made for `account`, and their answer
    # offering it to `request`.
    defp offer(request, account) do
      {pub, priv} = :crypto.generate_key(:ecdh, :secp256r1)
      credential_id = :crypto.strong_rand_bytes(16)

      {:ok, key} =
        Prima.Identity.Key.new(
          alg: :es256,
          kind: :passkey,
          pub: pub,
          credential_id: credential_id
        )

      answer = %Prima.SignIn.NewPasskey{
        challenge: request.challenge,
        identifier: account.identifier,
        key: key
      }

      {answer, %{pub: pub, priv: priv, credential_id: credential_id}}
    end

    # The box's device key adds `key` to the account's log, as its shell
    # does once the person approved its code.
    defp added_by_device!(dir, account, key) do
      {pub, priv} = hd(account.devices)
      head = List.last(account.log)

      {:ok, entry} =
        Prima.Identity.Entry.new(
          kind: :add_key,
          prev: Prima.Identity.hash(head),
          seq: head.seq + 1,
          at: System.os_time(:millisecond),
          signer: Prima.Identity.Key.kid(pub),
          key: key
        )

      account = %{account | log: account.log ++ [Prima.Identity.sign(entry, priv)]}
      DirectoryServer.publish(dir.dir, account.identifier, account.log)
      account
    end

    test "waits for a device of the account, which adds it; the browser then signs in with it", %{
      dir: dir,
      account: account,
      ctx: ctx,
      other: other
    } do
      assert [%{kind: :device}] = DirectoryServer.cached!(account) |> state!() |> Map.get(:keys)

      {request, _url} = minted(:sign_in, other)
      {answer, passkey} = offer(request, account)
      code = binary_part(answer.key.kid, 7, 16)

      # Returned as the account pages return it, the fragment of /login.
      assert {:ok, %{purpose: :sign_in, waiting: ^code}} =
               answered(Prima.SignIn.fragment(answer), [other])

      assert {:ok, [%{ref: ref, identifier: identifier, key: key, code: ^code} = waiting]} =
               SignIn.waiting(ctx, nil)

      assert identifier == account.identifier
      assert key == answer.key
      assert {:ok, [^waiting]} = SignIn.waiting(ctx, ref)
      assert {:ok, []} = SignIn.waiting(ctx, "another-ref")

      # As the person's devices read it, over the pairing tool.
      asked_at = waiting.asked_at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

      offered = Sanctum.Providers.Pairing.handle(ctx, %{"action" => "waiting", "ref" => ref})

      # A waiting passkey is held to the entry `pairing.waiting` declares.
      Prima.Test.Answers.assert_answer(Sanctum.Provider, "pairing", "waiting", "waiting", offered)

      assert offered ==
               {:ok,
                %{
                  waiting: [
                    %{
                      ref: ref,
                      code: code,
                      key: Prima.Identity.Key.encode(key),
                      asked_at: asked_at
                    }
                  ]
                }}

      assert {:error, {:invalid_argument, _}} =
               Sanctum.Providers.Pairing.handle(ctx, %{"action" => "waiting", "ref" => 7})

      # Never approved, the passkey signs no one in, and its holder is told
      # it waits; an answer naming it that its key did not sign is told
      # nothing. The log lists only the device.
      {unapproved, _url} = minted(:sign_in, other)

      assert {:error, :passkey_waiting} =
               answered(answer(unapproved, %{account | passkeys: [passkey]}), other)

      {forged, _url} = minted(:sign_in, other)
      {_pub, not_its_key} = :crypto.generate_key(:ecdh, :secp256r1)

      assert {:error, :answer_refused} =
               answered(
                 answer(forged, %{account | passkeys: [%{passkey | priv: not_its_key}]}),
                 other
               )

      assert length(DirectoryServer.log(dir.dir, account.identifier)) == length(account.log)

      # The device adds it: the owner's list, which reads the log, no
      # longer shows it, and the browser signs in with it.
      account = added_by_device!(dir, %{account | passkeys: [passkey]}, key)
      assert {:ok, []} = SignIn.waiting(ctx, nil)
      {again, _url} = minted(:sign_in, other)

      assert {:ok, %{purpose: :sign_in, user: %{id: user_id}, session_token: token}} =
               answered(answer(again, account), other)

      assert user_id == ctx.user_id
      assert is_binary(token)
      assert {:ok, []} = SignIn.waiting(ctx, nil)
    end

    test "one a device decided is listed no more, and still counts against the bound",
         %{account: account, ctx: ctx, other: other} do
      refs =
        for _ <- 1..SignIn.max_waiting() do
          {request, _url} = minted(:sign_in, other)
          {answer, _passkey} = offer(request, account)
          assert {:ok, %{waiting: code}} = answered(answer, other)
          {:ok, waiting} = SignIn.waiting(ctx, nil)
          Enum.find(waiting, &(&1.code == code)).ref
        end

      [decided | _] = refs
      assert :ok = SignIn.settle(ctx, decided)
      assert :ok = SignIn.settle(ctx, decided)
      assert :ok = SignIn.settle(ctx, "another-ref")
      assert {:ok, []} = SignIn.waiting(ctx, decided)
      {:ok, left} = SignIn.waiting(ctx, nil)
      assert Enum.sort(Enum.map(left, & &1.ref)) == Enum.sort(refs -- [decided])

      {request, _url} = minted(:sign_in, other)
      {answer, _passkey} = offer(request, account)
      assert {:error, :too_many_waiting} = answered(answer, other)
    end

    test "a device that adds another waiting passkey than the browser's page showed signs that browser in nowhere",
         %{dir: dir, account: account, ctx: ctx, other: other} do
      {first, _url} = minted(:sign_in, other)
      {shown, shown_passkey} = offer(first, account)
      {:ok, %{waiting: shown_code}} = answered(shown, other)

      stranger_browser = {:browser, "csrf-of-a-stranger"}
      {second, _url} = minted(:sign_in, stranger_browser)
      {approved, approved_passkey} = offer(second, account)
      {:ok, %{waiting: approved_code}} = answered(approved, stranger_browser)
      refute shown_code == approved_code

      # The device adds the passkey whose code the page did not show.
      account = added_by_device!(dir, account, approved.key)

      {again, _url} = minted(:sign_in, other)

      assert {:error, :passkey_waiting} =
               answered(answer(again, %{account | passkeys: [shown_passkey]}), other)

      {theirs, _url} = minted(:sign_in, stranger_browser)

      assert {:ok, %{purpose: :sign_in}} =
               answered(
                 answer(theirs, %{account | passkeys: [approved_passkey]}),
                 stranger_browser
               )

      # The one never added still waits, until its request's lifetime ends.
      assert {:ok, [%{code: ^shown_code}]} = SignIn.waiting(ctx, nil)
    end

    test "at most three wait for an account at once, for any account", %{
      dir: dir,
      account: account,
      ctx: ctx
    } do
      stranger = DirectoryServer.account!(dir.dir, dir.url)

      for named <- [account, stranger] do
        for n <- 1..(SignIn.max_waiting() + 1) do
          browser = {:browser, "csrf-#{n}-#{named.identifier}"}
          {request, _url} = minted(:sign_in, browser)
          {answer, _passkey} = offer(request, named)
          result = answered(answer, browser)

          if n <= SignIn.max_waiting(),
            do: assert({:ok, %{purpose: :sign_in, waiting: _code}} = result),
            else: assert(result == {:error, :too_many_waiting})
        end
      end

      assert {:ok, waiting} = SignIn.waiting(ctx, nil)
      assert length(waiting) == SignIn.max_waiting()
    end

    # What an outsider sees of the bound depends on time alone: copying a
    # passkey the account already lists, from its public log, into every
    # place the bound allows tells nothing when its owner signs in here.
    test "a sign-in clears no waiting passkey: the bound stays full, and the owner's list leaves out what the log lists",
         %{dir: dir, account: account, ctx: ctx, other: other} do
      # A passkey of the account's, its key public in the account's log.
      {pub, priv} = :crypto.generate_key(:ecdh, :secp256r1)

      {:ok, listed} =
        Prima.Identity.Key.new(alg: :es256, kind: :passkey, pub: pub, credential_id: "listed")

      account = added_by_device!(dir, account, listed)
      account = %{account | passkeys: [%{pub: pub, priv: priv, credential_id: "listed"}]}

      offer_listed = fn n ->
        browser = {:browser, "csrf-outsider-#{n}"}
        {request, _url} = minted(:sign_in, browser)

        answered(
          %Prima.SignIn.NewPasskey{
            challenge: request.challenge,
            identifier: account.identifier,
            key: listed
          },
          browser
        )
      end

      for n <- 1..SignIn.max_waiting(), do: assert({:ok, %{waiting: _}} = offer_listed.(n))
      assert offer_listed.(:fourth) == {:error, :too_many_waiting}
      assert {:ok, []} = SignIn.waiting(ctx, nil)

      # The owner signs in with that passkey: the bound is as full as before.
      {request, _url} = minted(:sign_in, other)

      assert {:ok, %{purpose: :sign_in, user: %{id: user_id}}} =
               answered(answer(request, account), other)

      assert user_id == ctx.user_id
      assert offer_listed.(:after_the_sign_in) == {:error, :too_many_waiting}
      assert {:ok, []} = SignIn.waiting(ctx, nil)
    end

    test "is waited for only by the account it names, and the same code shows for any account", %{
      dir: dir,
      ctx: ctx,
      other: other
    } do
      stranger = DirectoryServer.account!(dir.dir, dir.url)
      {request, _url} = minted(:sign_in, other)
      {answer, _passkey} = offer(request, stranger)
      code = binary_part(answer.key.kid, 7, 16)

      assert {:ok, %{purpose: :sign_in, waiting: ^code}} = answered(answer, other)
      assert {:ok, []} = SignIn.waiting(ctx, nil)

      assert {:error, :unauthenticated} =
               SignIn.waiting(%{ctx | user_id: nil}, nil)
    end

    test "answers only a browser's own sign-in, once, before its request expires", %{
      account: account,
      ctx: ctx,
      other: other
    } do
      # From another browser: refused, and the request is spent.
      {request, _url} = minted(:sign_in, other)
      {answer, _passkey} = offer(request, account)
      assert {:error, :answer_refused} = answered(answer, @browser)
      assert {:error, :answer_refused} = answered(answer, other)

      # Past the request's expiry.
      {late, _url} = minted(:sign_in, other)
      {answer, _passkey} = offer(late, account)

      assert {:error, :answer_refused} =
               answered(answer, other, now: late.expires_at)

      # To any request but a sign-in: here a registry signature the
      # person's own session asked for.
      session = {:session, ctx.session_token_hash}

      {registry, _url} =
        minted(:registry, session,
          ctx: ctx,
          operation: "policy.accept",
          body: %{"policy_version" => "2026-09"}
        )

      {answer, _passkey} = offer(registry, account)
      assert {:error, :answer_refused} = answered(answer, session)

      # To a request this CYFR minted under another address.
      {elsewhere, _url} = minted(:sign_in, other)

      Sanctum.TestContext.change_values!(
        &put_in(&1.addresses.browser, {:domain, "https://other.example"})
      )

      {answer, _passkey} = offer(elsewhere, account)
      assert {:error, :answer_refused} = answered(answer, other)
      Sanctum.TestContext.change_values!(&put_in(&1.addresses.browser, {:domain, @origin}))

      assert {:ok, []} = SignIn.waiting(ctx, nil)
    end
  end

  defp state!(head) do
    {:ok, state} = Sanctum.IdentityFreshness.state(head)
    state
  end

  describe "a confirmation" do
    setup %{account: account} do
      user = first!(account)
      {:ok, %{id: athanor_id}} = Sanctum.Tenancy.Athanors.get_by_owner(instance(), user.id)
      [session] = sessions(user.id)

      ctx = person_context(user, athanor_id, session)

      {:ok, record} =
        Prima.Confirmation.new(
          id: Prima.Confirmation.ref("cnf_" <> Base.url_encode64(:crypto.strong_rand_bytes(32))),
          home: @origin,
          rp_id: "cyfr.example",
          athanor: athanor_id,
          person: user.id,
          operation: "vault.create",
          args_digest: Prima.Digest.sha256("args"),
          action: "credential_entry",
          preview: %{home: @origin, athanor: "Home", operation: "vault.create"},
          challenge: :crypto.strong_rand_bytes(32),
          expires_at: System.system_time(:millisecond) + 300_000
        )

      {:ok, row} =
        Arca.PendingConfirmations.open(Sanctum.Context.actor(ctx), %{
          record: record,
          opener: "session:test",
          asker: %{"kind" => "session"}
        })

      %{ctx: ctx, row: row, binding: {:session, session.token_hash}}
    end

    test "names the record's digest, and a passkey of the person confirms it by its key and head",
         %{ctx: ctx, row: row, binding: binding, account: account} do
      {request, _url} =
        minted(:confirm, binding,
          ctx: ctx,
          ref: row.ref,
          title: "Add the credential",
          back: "/a/x/vault"
        )

      assert request.subject == row.digest

      assert {:ok, %{purpose: :confirm, ref: ref, back: "/a/x/vault"}} =
               answered(answer(request, account), binding)

      assert ref == row.ref

      assert {:ok, %{state: "confirmed", proof: "passkey", kid: kid, head: head}} =
               Arca.PendingConfirmations.get(Sanctum.Context.actor(ctx), row.ref)

      assert kid == Prima.Identity.Key.kid(hd(account.passkeys).pub)
      assert head == DirectoryServer.head(account)
    end

    test "is refused for another person's answer, and the record stays pending", %{
      ctx: ctx,
      row: row,
      binding: binding,
      dir: dir
    } do
      stranger = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)

      {request, _url} =
        minted(:confirm, binding, ctx: ctx, ref: row.ref, title: "Add the credential")

      assert {:error, :answer_refused} = answered(answer(request, stranger), binding)

      assert {:ok, %{state: "pending"}} =
               Arca.PendingConfirmations.get(Sanctum.Context.actor(ctx), row.ref)
    end

    test "a device of the person confirms over its own channel", %{
      ctx: ctx,
      row: row,
      account: account
    } do
      {pub, priv} = hd(account.devices)
      binding = {:channel, "pcl_device"}

      {request, nil} =
        minted(:confirm, binding, ctx: ctx, ref: row.ref, identifier: account.identifier)

      answer = DeviceAnswer.sign(request, Prima.Identity.Key.kid(pub), priv)

      # The proof names its client, which this test never paired: the store
      # holds a device's proof to its standing client.
      assert {:error, :revoked} = answered(answer, binding)
    end

    test "a request names only the context's own pending record", %{binding: binding, ctx: ctx} do
      assert {:error, {:not_found, "confirmation", "cnf_absent"}} =
               requested(:confirm, binding, ctx: ctx, ref: "cnf_absent")

      assert {:error, :unauthenticated} =
               requested(:confirm, binding, ctx: %{ctx | athanor_id: nil}, ref: "cnf_absent")
    end
  end

  describe "a registry signature" do
    setup %{account: account} do
      Prima.Test.Env.put_app_env(:sanctum, :registry_url, "registry.example")
      user = first!(account)
      {:ok, %{id: athanor_id}} = Sanctum.Tenancy.Athanors.get_by_owner(instance(), user.id)
      [session] = sessions(user.id)

      %{
        user: user,
        ctx: person_context(user, athanor_id, session),
        binding: {:session, session.token_hash},
        channel: {:channel, "pcl_terminal"}
      }
    end

    @accept %{"policy_version" => "2026-09"}

    # A `:registry` request for the policy acceptance, minted for `ctx`.
    defp registry(binding, ctx, opts \\ []) do
      minted(:registry, binding, [ctx: ctx, operation: "policy.accept", body: @accept] ++ opts)
    end

    # The registry request a terminal signs with the device key `device`,
    # as its signed JSON, read back.
    defp signed_by({pub, priv}, registry) do
      {:ok, bytes} =
        Prima.RegistryRequest.sign(%{registry | signer: Prima.Identity.Key.kid(pub)}, priv)

      {:ok, signed} = bytes |> Jason.decode!() |> Prima.RegistryRequest.decode()
      {signed, bytes}
    end

    # The registry's own check of `bytes`, under the account's log at its
    # directory.
    defp registry_verifies(bytes, account) do
      {:ok, state} = Prima.Identity.verify_chain(account.log)

      Prima.RegistryRequest.verify(
        bytes,
        state,
        %{host: "registry.example", directory: account.url},
        System.system_time(:millisecond)
      )
    end

    test "is composed for the caller's account and expires with the request that carries it",
         %{ctx: ctx, binding: binding, account: account, dir: dir} do
      {request, url} = registry(binding, ctx, back: "/a/x/registry")

      assert url == dir.url <> "/account/sign#" <> Prima.SignIn.fragment(request)

      assert %Prima.RegistryRequest{
               registry: "registry.example",
               operation: "policy.accept",
               identifier: identifier,
               signer: nil,
               sig: nil,
               body: @accept,
               nonce: nonce,
               expires_at: expires_at
             } = request.registry_request

      assert identifier == account.identifier
      assert byte_size(nonce) == 16
      assert expires_at <= request.expires_at
      assert request.expires_at - expires_at < 1_000
    end

    test "a passkey of the caller's account signs it, and the registry takes the bytes", %{
      ctx: ctx,
      user: user,
      binding: binding,
      account: account
    } do
      {request, _url} = registry(binding, ctx, back: "/a/x/registry")

      assert {:ok,
              %{
                purpose: :registry,
                user_id: user_id,
                signed: signed,
                back: "/a/x/registry",
                registry_request: registry_request
              }} = answered(answer(request, account), binding)

      assert user_id == user.id
      assert registry_request == request.registry_request
      assert {:ok, %{"signer" => signer, "sig" => %{}}} = Jason.decode(signed)
      assert signer == Prima.Identity.Key.kid(hd(account.passkeys).pub)
      assert {:ok, %Prima.RegistryRequest{body: @accept}} = registry_verifies(signed, account)
    end

    test "a terminal answers with the request it signed, found by its nonce, taken once", %{
      ctx: ctx,
      channel: channel,
      account: account
    } do
      {request, nil} = registry(channel, ctx, identifier: account.identifier)
      {signed, bytes} = signed_by(hd(account.devices), request.registry_request)

      assert {:ok, %{purpose: :registry, signed: ^bytes, registry_request: held}} =
               answered(signed, channel, operation: "policy.accept", body: @accept)

      assert held == request.registry_request
      assert {:ok, _request} = registry_verifies(bytes, account)

      # Replayed, it meets a spent request.
      assert {:error, :answer_refused} = answered(signed, channel)
    end

    test "a terminal's request that is not the one held, or under another channel, or late, is refused and spends it",
         %{ctx: ctx, channel: channel, account: account, dir: dir} do
      stranger = DirectoryServer.account!(dir.dir, dir.url)

      for change <- [
            &%{&1 | identifier: stranger.identifier},
            &%{&1 | body: %{"policy_version" => "2026-10"}},
            &%{&1 | operation: "tokens.mint", body: %{"label" => "laptop"}},
            &%{&1 | expires_at: &1.expires_at + 1}
          ] do
        {request, nil} = registry(channel, ctx, identifier: account.identifier)
        {signed, _bytes} = signed_by(hd(account.devices), change.(request.registry_request))
        assert {:error, :answer_refused} = answered(signed, channel)

        # The nonce found the request, which is spent.
        {signed, _bytes} = signed_by(hd(account.devices), request.registry_request)
        assert {:error, :answer_refused} = answered(signed, channel)
      end

      {request, nil} = registry(channel, ctx, identifier: account.identifier)
      {signed, _bytes} = signed_by(hd(account.devices), request.registry_request)
      assert {:error, :answer_refused} = answered(signed, {:channel, "pcl_another"})
      assert {:error, :answer_refused} = answered(signed, channel)

      {request, nil} = registry(channel, ctx, identifier: account.identifier)
      {signed, _bytes} = signed_by(hd(account.devices), request.registry_request)

      assert {:error, :answer_refused} =
               answered(signed, channel, now: request.expires_at)
    end

    test "an answer for another operation or body than the caller names does nothing", %{
      ctx: ctx,
      binding: binding,
      channel: channel,
      account: account
    } do
      {request, _url} = registry(binding, ctx)

      assert {:error, :answer_refused} =
               answered(answer(request, account), binding,
                 operation: "policy.accept",
                 body: %{"policy_version" => "2026-10"}
               )

      {request, nil} = registry(channel, ctx, identifier: account.identifier)
      {signed, _bytes} = signed_by(hd(account.devices), request.registry_request)

      assert {:error, :answer_refused} =
               answered(signed, channel, operation: "tokens.mint", body: @accept)

      # A sign-in's answer is no registry signature.
      {request, _url} = minted(:sign_in, @browser)

      assert {:error, :answer_refused} =
               answered(answer(request, account), @browser,
                 operation: "policy.accept",
                 body: @accept
               )
    end

    test "a passkey of another account, under another session, or past the expiry signs nothing",
         %{ctx: ctx, binding: binding, account: account, dir: dir} do
      stranger = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)

      {request, _url} = registry(binding, ctx)
      assert {:error, :answer_refused} = answered(answer(request, stranger), binding)

      {request, _url} = registry(binding, ctx)

      assert {:error, :answer_refused} =
               answered(answer(request, account), {:session, :crypto.strong_rand_bytes(32)})

      assert {:error, :answer_refused} = answered(answer(request, account), binding)

      {request, _url} = registry(binding, ctx)

      assert {:error, :answer_refused} =
               answered(answer(request, account), binding, now: request.expires_at)

      # A device's answer to the request's digest is no registry signature.
      {request, nil} = registry({:channel, "pcl_device"}, ctx, identifier: account.identifier)
      {pub, priv} = hd(account.devices)

      assert {:error, :answer_refused} =
               answered(
                 %DeviceAnswer{
                   challenge: request.challenge,
                   kid: Prima.Identity.Key.kid(pub),
                   sig: :crypto.sign(:eddsa, :none, <<0::256>>, [priv, :ed25519])
                 },
                 {:channel, "pcl_device"}
               )
    end

    test "names a registry, an operation the protocol knows and a body it takes", %{
      ctx: ctx,
      binding: binding
    } do
      assert {:error, {:invalid_argument, _}} =
               requested(:registry, binding,
                 ctx: ctx,
                 operation: "handle.rename",
                 body: %{}
               )

      assert {:error, {:invalid_argument, _}} =
               requested(:registry, binding,
                 ctx: ctx,
                 operation: "publisher.claim",
                 body: %{"slug" => "no-dot"}
               )
    end

    test "binds a device to its channel and a browser to its session; nothing else asks", %{
      ctx: ctx,
      account: account
    } do
      device = %{
        ctx
        | auth_method: :device,
          client_id: "pcl_1",
          session_token_hash: nil,
          entry: :loopback
      }

      assert {:ok, {:channel, "pcl_1"}, [identifier: identifier, entry: :loopback]} =
               SignIn.binding(device)

      assert identifier == account.identifier

      assert {:ok, {:session, hash}, [entry: :proxy]} = SignIn.binding(%{ctx | entry: :proxy})
      assert hash == ctx.session_token_hash

      assert {:error, :unauthenticated} =
               SignIn.binding(%{ctx | session_token_hash: nil, auth_method: :api_key})

      assert {:error, :unauthenticated} =
               SignIn.binding(%{device | user_id: "usr_" <> String.duplicate("0", 26)})
    end
  end

  test "record_namespace/3 lands the claim on the users row and refuses a slug another identity holds",
       %{dir: dir, account: account} do
    %{id: uid} = first!(account)

    assert {:ok, user} = SignIn.record_namespace(instance(), uid, "user6ns")
    assert user.namespace == "user6ns"
    assert {:ok, %{id: ^uid}} = Users.get_by_namespace(instance(), "user6ns")
    assert Sanctum.Namespace.lookup(instance(), uid) == "user6ns"

    # Idempotent; a different slug from the registry keeps the recorded one.
    assert {:ok, %{namespace: "user6ns"}} = SignIn.record_namespace(instance(), uid, "user6ns")
    assert {:ok, %{namespace: "user6ns"}} = SignIn.record_namespace(instance(), uid, "user6other")

    # Another person cannot take it, and a malformed slug is refused.
    {:ok, _entry} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", uid)
    other = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
    {request, _url} = minted(:sign_in, @browser)
    {:ok, %{user: %{id: jid}}} = answered(answer(request, other), @browser)

    assert {:error, :namespace_owned_by_another_identity} =
             SignIn.record_namespace(instance(), jid, "user6ns")

    assert {:error, :invalid_slug} = SignIn.record_namespace(instance(), jid, "Not A Slug")
    assert {:error, :not_found} = SignIn.record_namespace(instance(), "usr_ghost", "ghost")
  end
end
