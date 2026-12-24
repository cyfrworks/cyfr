# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.TestContext do
  @moduledoc """
  Permissive Context helpers for the suite. It lives in `test/support`,
  which only `MIX_ENV=test` compiles, so no other build holds it.

  Production code must build contexts via `Sanctum.Context.build/1`
  (with a real namespace claimed via cyfr.run) or use
  `Sanctum.system_context/0` for platform-scope tasks.
  """

  alias Arca.Test.SuiteBoot
  alias Sanctum.Context

  # The athanor every permissive test context works in. Tenant rows carry
  # no foreign key, so most fixtures need no row; the standing-channel
  # gates (API keys, webhooks, schedules) do read the athanor's status, so
  # the suite seeds the well-known test athanors once (`seed_athanors!/1`)
  # and `athanor!/0` returns this one.
  @athanor_id "ath_test"

  @doc "The athanor id `local/0` contexts carry."
  def athanor_id, do: @athanor_id

  @doc """
  Insert the well-known test athanor rows into `instance`'s file
  (idempotent): the suite's seed (`Arca.Test.SuiteBoot.boot!/1`'s
  `:seed`), called bound to `instance`.

  The roster is `Arca.Test.Actor`'s: an `athanors` row is the persistence
  layer's, and both suites name the same ids.
  """
  defdelegate seed_athanors!(instance), to: Arca.Test.Actor

  @doc """
  Hand Sanctum `instance`'s values (`Sanctum.open/2`) from the suite's
  configuration, as an owner hands them at opening: the private address
  the umbrella's suite gives its CYFR (the development tunnel key's, on
  port 4002, `Cyfr.RuntimeConfig.resolve_link/3`), the browser
  address (`{kind, origin}` from `:browser` and `:browser_address`, `nil`
  when either names none), the private exposure, the keyring and the
  setup token.
  """
  @spec open_values!(Prima.Instance.t()) :: :ok
  def open_values!(%Prima.Instance{} = instance) do
    browser =
      case {Application.get_env(:sanctum, :browser, :none),
            Application.get_env(:sanctum, :browser_address)} do
        {:none, _address} -> nil
        {_kind, nil} -> nil
        {kind, address} -> {kind, address}
      end

    :ok =
      Sanctum.open(instance, %{
        addresses: %{
          private: "http://h-xeypbemm44chehc5.localhost:4002",
          browser: browser
        },
        exposure: :private,
        keyring: Application.fetch_env!(:sanctum, :crypto_keyring)
      })
  end

  @doc """
  The CYFR the calling process is bound to (`Arca.Instance.binding/0`), or
  the suite's when it is bound to none: the one the people helpers
  (`Sanctum.Test.People`) and `account!/2` act in, so a person made inside
  another CYFR's binding is that CYFR's.
  """
  @spec bound_instance() :: Prima.Instance.t()
  def bound_instance do
    case Arca.Instance.binding() do
      {:ok, %Prima.Instance{} = instance, _role} -> instance
      _none -> SuiteBoot.instance()
    end
  end

  @doc """
  Apply `change`, a function of the opening's values (`Sanctum.Values.t()`)
  answering new ones, to `instance`'s opening for the calling test: hand
  Sanctum the changed values again, as a restart under that description
  would, after registering the restore of the values it found, so one
  test's changes unwind in reverse order when it exits. An opening that
  ended meanwhile is no one's and is left alone. The suite's opening is
  the BEAM's: a test that changes it runs with `async: false`.
  """
  @spec change_values!(Prima.Instance.t(), (Sanctum.Values.t() -> Sanctum.Values.t())) :: :ok
  def change_values!(%Prima.Instance{} = instance \\ SuiteBoot.instance(), change)
      when is_function(change, 1) do
    {:ok, found} = Sanctum.Values.fetch(instance)

    ExUnit.Callbacks.on_exit(fn ->
      if match?({:ok, _}, Sanctum.Values.fetch(instance)),
        do: :ok = Sanctum.open(instance, found)
    end)

    :ok = Sanctum.open(instance, change.(found))
  end

  @setup_keys ["setup_current", "setup_spent"]

  @doc """
  Make `token` (or nil, none) `instance`'s current setup token for the
  calling test, as its file holds it (`Sanctum.Newcomer.put_setup_token/2`):
  a token the file admits until it is spent. The setup rows it found
  (`setup_current`, `setup_spent`) are put back when the test exits, so a
  test outside the sandbox, or one that spends the token, leaves the file
  as it was. An opening that ended meanwhile is left alone.
  """
  @spec setup_token!(Prima.Instance.t(), String.t() | nil) :: :ok
  def setup_token!(%Prima.Instance{} = instance \\ SuiteBoot.instance(), token) do
    import Ecto.Query, only: [from: 2]

    found =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.all(from(m in Arca.Schemas.ServerMeta, where: m.key in @setup_keys, select: m))
      end)

    ExUnit.Callbacks.on_exit(fn ->
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.delete_all(from(m in Arca.Schemas.ServerMeta, where: m.key in @setup_keys))

        Arca.Repo.insert_all(
          Arca.Schemas.ServerMeta,
          Enum.map(found, &Map.take(&1, [:key, :value, :updated_at]))
        )
      end)
    end)

    :ok = Sanctum.Newcomer.put_setup_token(instance, token)
  end

  @doc "Two contexts working in different athanors."
  @spec two_contexts() :: {Context.t(), Context.t()}
  def two_contexts do
    {context_in("ath_a", "user_a"), context_in("ath_b", "user_b")}
  end

  defp context_in(athanor_id, user_id) do
    Context.build(
      instance: SuiteBoot.instance(),
      user_id: user_id,
      namespace: user_id,
      athanor_id: athanor_id,
      permissions: [:*],
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end

  @doc """
  Mark `athanor_id` filled, as a fill's last write marks it, and nothing
  more — what a test says when it roots a run, which `Opus.run_root/4`
  admits only in a ready athanor (`Sanctum.Provisioning.ready/1`). The
  row is made first when the test named an athanor no fixture made.
  It copies no shipped tree in.
  """
  def ready!(athanor_id) when is_binary(athanor_id) do
    Arca.Test.Actor.ensure_athanor_row(athanor_id)
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get(SuiteBoot.instance(), athanor_id)

    case athanor.provisioned_at do
      nil ->
        {:ok, filled} = mark_provisioned(athanor)
        filled

      _ ->
        athanor
    end
  end

  @doc """
  Record `athanor` provisioned and forget any failure on its row, as a
  settled fill writes it (`Sanctum.Provisioning`), with no claim behind
  it: a fixture's, never a server's. Its person's open views hear of it.
  """
  def mark_provisioned(%{id: id}) do
    instance = SuiteBoot.instance()
    now = DateTime.utc_now()

    with :ok <-
           Arca.Athanors.set(Prima.Actor.in_athanor(instance, id),
             provisioned_at: now,
             provisioning_failed_at: nil,
             provisioning_failure: nil,
             updated_at: now
           ),
         {:ok, updated} <- Sanctum.Tenancy.Athanors.get(instance, id) do
      Sanctum.Notify.broadcast(instance, id, :athanor_changed, %{name: updated.name})
      {:ok, updated}
    end
  end

  @doc """
  Mark the person `user_id` the platform administrator with no admission
  behind it: a fixture's operator, the mark written straight onto their
  row in the sandbox. The product's one mark is the installation's first
  person's (`Sanctum.Newcomer`, `Sanctum.Test.People.first!/1`).
  Idempotent: answers the person's row as it stands.
  """
  def ensure_platform(user_id) when is_binary(user_id) do
    require Ecto.Query

    Arca.Repo.update_all(
      Ecto.Query.from(u in Arca.Schemas.User,
        where: u.id == ^user_id and is_nil(u.platform_admin_at)
      ),
      set: [platform_admin_at: DateTime.utc_now()]
    )

    Sanctum.Tenancy.Users.get(SuiteBoot.instance(), user_id)
  end

  @doc """
  Leave `port` (`Sanctum.Consent.Entries`, `Sanctum.Proxy`) with no
  implementation installed, as a boot that installed none leaves it.
  """
  def uninstall_port(port) when port in [Sanctum.Consent.Entries, Sanctum.Proxy] do
    :persistent_term.erase({port, :impl})
    :ok
  end

  @doc """
  The tasks `Sanctum.RunningTasks` holds registered for `request_id` in
  `instance`'s opening (the suite's by default): its rows are keyed by the
  CYFR's id and activation beside the request id.
  """
  def running_pids(
        %Prima.Instance{id: id, activation: activation} \\ SuiteBoot.instance(),
        request_id
      )
      when is_binary(request_id) do
    key = {id, activation, request_id}
    for {^key, pid} <- :ets.lookup(Sanctum.RunningTasks, key), do: pid
  end

  @doc """
  Copy every shipped unit the athanor lacks into `athanor_id` — the
  shipped Aqua tree and the bundle — without marking it provisioned.
  """
  def shipped!(athanor_id) when is_binary(athanor_id) do
    ctx =
      Sanctum.Context.internal(SuiteBoot.instance(),
        user_id: "_seed",
        athanor_id: athanor_id,
        scope: :athanor,
        via: :system
      )

    for root <- Arca.Storage.overlay_roots() do
      {:ok, _copied} = Arca.Overlay.materialize_shipped(Sanctum.Context.actor(ctx), root)
    end

    :ok
  end

  @doc """
  Ensure the athanor row behind `local/0` exists and return it.
  """
  def athanor! do
    case Sanctum.Tenancy.Athanors.get(SuiteBoot.instance(), @athanor_id) do
      {:ok, athanor} ->
        athanor

      {:error, :not_found} ->
        {:ok, athanor} =
          Sanctum.Tenancy.Athanors.create(SuiteBoot.instance(), %{
            id: @athanor_id,
            name: "Test",
            slug: "test",
            owner_user_id: Arca.Test.Actor.owner_id(),
            created_by: "system"
          })

        athanor
    end
  end

  @doc """
  The person `athanor!/0`'s athanor belongs to (`Arca.Test.Actor.owner_id/0`):
  their row, admission `open` with the namespace `local/0` carries, and
  their account (`account!/1`), written into the caller's sandbox the first
  time it is asked for. The person a test signs in as when its fixtures
  live in the test athanor. Answers the row as `Sanctum.Tenancy.Users.get/2`
  reads it.
  """
  def owner! do
    id = Arca.Test.Actor.owner_id()
    instance = SuiteBoot.instance()
    _athanor = athanor!()

    case Sanctum.Tenancy.Users.get(instance, id) do
      {:ok, user} ->
        user

      {:error, :not_found} ->
        now = DateTime.utc_now()

        {:ok, _person} =
          Arca.Test.People.mint(
            Prima.Actor.system(instance),
            %{
              id: id,
              namespace: local().namespace,
              prefs: "{}",
              first_seen_at: now,
              last_seen_at: now,
              created_at: now,
              updated_at: now
            },
            also: fn person ->
              _account = account!(person.id)
              :ok
            end
          )

        {:ok, user} = Sanctum.Tenancy.Users.get(instance, id)
        user
    end
  end

  @doc """
  The athanor archived as its person's denial archives it: its standing
  moved (`Arca.Test.Actor.archive!/1`) and its archival announced
  (`Sanctum.Tenancy.Athanors.announce_archived/3`), which drops its
  people's context memos and stops work running in it. Answers the row.
  """
  def archive!(athanor_id) when is_binary(athanor_id) do
    athanor = Arca.Test.Actor.archive!(athanor_id)
    members = Map.new([{athanor_id, List.wrap(athanor.owner_user_id)}])

    :ok =
      Sanctum.Tenancy.Athanors.announce_archived(SuiteBoot.instance(), [athanor_id], %{
        member_user_ids: members,
        athanors: [athanor]
      })

    athanor
  end

  @doc "The athanor reopened as its person's allow reopens it."
  def reopen!(athanor_id) when is_binary(athanor_id), do: Arca.Test.Actor.reopen!(athanor_id)

  @doc """
  Build a permissive single-user test Context with namespace `"testns"`,
  working in the `"ath_test"` athanor.

  Impersonates a logged-in user (`auth_method: :session`) so tests exercise
  the same authorization path production does.
  Use this in tests, factories and fixtures.
  """
  def local do
    ns = "testns"

    Context.build(
      instance: SuiteBoot.instance(),
      user_id: "local|local|#{ns}",
      provider: "local",
      namespace: ns,
      athanor_id: @athanor_id,
      permissions: Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end

  # The admission path a case models, the origin each one gives the
  # context it builds (`Prima.Origin`), whatever credential is behind it,
  # and the door its calls come in by (`Prima.Via`).
  @admission_paths %{
    prism: {:interactive, :screen},
    device: {:interactive, :device},
    api: {:programmatic, :api},
    mcp: {:programmatic, :mcp},
    schedule: {:schedule, :schedule},
    webhook: {:webhook, :webhook}
  }

  @doc """
  `local/0` admitted through `path` (`via/2`): the context a run started
  there carries.
  """
  @spec local(atom() | nil) :: Context.t()
  def local(path), do: via(local(), path)

  @doc """
  `ctx` as the admission path `path` builds it: `:prism` and `:device`
  give `interactive`, `:api` and `:mcp` give `programmatic`, `:schedule`
  and `:webhook` give their own, each with its door (`:prism`'s is
  `screen`, every other path's its own name). The origin is the path's,
  never the credential's, so the context's authentication is left as it
  is. `nil` is a context with no origin, for the cases a missing origin
  must refuse; it keeps the context's door.

  `local/0` names no path, so a root a case runs without saying how it
  was admitted is refused, as it is in production.
  """
  @spec via(Context.t(), atom() | nil) :: Context.t()
  def via(%Context{} = ctx, nil), do: %{ctx | origin: nil}

  def via(%Context{} = ctx, path) when is_map_key(@admission_paths, path) do
    {origin, door} = Map.fetch!(@admission_paths, path)
    %{ctx | origin: origin, via: door}
  end

  def via(%Context{}, path),
    do:
      raise(
        ArgumentError,
        "no admission path #{inspect(path)}: one of #{inspect(Map.keys(@admission_paths))}"
      )

  @doc """
  The context's identity signed in: the person `ctx.user_id`, read as the
  identity key of a linked sign-in method, names (made the first time,
  `Sanctum.Test.People.linked/1`), and the context re-named by the
  person's own id — what every request carries after admission. Returns
  the context and the row.
  """
  def person!(%Context{} = ctx, attrs \\ %{}) do
    {:ok, user} =
      Sanctum.Test.People.linked(
        Map.merge(
          %{
            id: ctx.user_id,
            provider: ctx.provider || "local",
            email: ctx.email,
            verified: true
          },
          attrs
        )
      )

    {%{ctx | user_id: user.id}, user}
  end

  @doc """
  The generations the context's person and athanor stand at, read from
  their rows (`Sanctum.Tenancy.generation_snapshot/3`): what a fixture
  that builds an issuing context by hand passes as `generation_snapshot:`
  to `Sanctum.Session.create/2` or `Sanctum.ApiKey.create/3`. The
  issuance still locks and rereads both rows.
  """
  def snapshot!(%Context{instance: instance, user_id: user_id, athanor_id: athanor_id}) do
    {:ok, snapshot} = Sanctum.Tenancy.generation_snapshot(instance, user_id, athanor_id)
    snapshot
  end

  @doc """
  `Sanctum.Session.create/2` for a context a fixture built by hand, with
  the `generation_snapshot:` its rows stand at now (`snapshot!/1`), made
  at `address` (the private address of the context's CYFR by default, the
  loopback entry's).
  """
  def create_session(%Context{} = ctx),
    do: create_session(ctx, Sanctum.private_address(ctx.instance))

  def create_session(%Context{} = ctx, address),
    do: Sanctum.Session.create(ctx, generation_snapshot: snapshot!(ctx), address: address)

  @doc """
  `Sanctum.ApiKey.create/3` for a context a fixture built by hand, with
  the `generation_snapshot:` its rows stand at now (`snapshot!/1`), and the
  fresh confirmation minting a key needs (`confirmed/3`). The context
  names a person from here on, as `confirmed/3` answers it.
  """
  def create_key(%Context{} = ctx, attrs) do
    ctx = confirmed(ctx, :credential_issuance, key_creation(attrs))
    Sanctum.ApiKey.create(ctx, attrs, generation_snapshot: snapshot!(ctx))
  end

  @doc """
  The change minting a key with `attrs` asks to be confirmed, as
  `Sanctum.ApiKey.creation/1` defines it; for attrs that make no key, the
  bare change, which `Sanctum.ApiKey.create/3` refuses before it asks.
  """
  def key_creation(attrs) do
    with %{name: name} when is_binary(name) <- attrs,
         {:ok, change} <- Sanctum.ApiKey.creation(attrs) do
      change
    else
      _no_key -> %{operation: "key.create", arguments: attrs, resource: attrs[:name]}
    end
  end

  # ---------------------------------------------------------------------------
  # Fresh confirmation
  # ---------------------------------------------------------------------------

  @doc """
  `ctx` holding a proven confirmation of the sensitive change `change`
  (`t:Sanctum.Consent.Authz.change/0`), which confirms `action`: the
  context the deciding site then consumes it under, `confirmation_id`
  naming the record.

  The change must be exactly the one the deciding site passes: its
  operation, its arguments as the call passes them, and its resource
  and details, since the record binds them all. The proof is real, and
  goes through production code alone:

    * the context is given a real person when it names none
      (`person!/2`);
    * the person is given an account (`account!/1`): a log at the suite's
      test directory listing the person's software passkey
      (`Sanctum.TestContext.Authenticator`), whose head this CYFR has
      read, and the person's identity row naming it;
    * the record is opened by `Sanctum.Consent.Authz.check/3` under
      `ctx`, so `ctx`'s own credential is its opener and alone repeats
      the change, and confirmed by the passkey's answer to the record's
      `confirm` request (`Sanctum.SignIn`), whatever surface `ctx` itself
      is: a key's context repeats the change it asked for once its person
      proved it.

  A person without standing (no athanor, or no longer a person here)
  can prove nothing: the context is answered without a confirmation, and
  the deciding site refuses them as it would, which is what a test of
  their ejection asserts.
  """
  @spec confirmed(Context.t(), atom(), map()) :: Context.t()
  def confirmed(%Context{} = ctx, action, change) do
    ctx = %{person_ctx!(ctx) | confirmation_id: nil}
    _account = account!(ctx.user_id, instance: ctx.instance)

    case Sanctum.Consent.Authz.check(ctx, action, change) do
      {:error, {:confirmation_required, %{id: id}}} ->
        case prove(ctx, id) do
          {:ok, _row} -> %{ctx | confirmation_id: id}
          {:error, :no_standing} -> ctx
        end

      {:error, _refused} ->
        ctx

      other ->
        raise "confirmed/3: #{change.operation} asked no confirmation: #{inspect(other)}"
    end
  end

  @doc """
  The change `Sanctum.Pairing.remove/2` confirms for the context person's
  paired client `client_id`: the client named as the person sees it and
  the kind it is, read from the store.
  """
  def pairing_revocation(%Context{} = ctx, client_id) do
    {:ok, rows} =
      Arca.PairedClients.list(Context.actor(ctx), user_id: ctx.user_id, standing: :all)

    kind =
      case Enum.find(rows, &(&1.id == client_id)) do
        %{source_kind: "device_cert"} -> "device"
        %{source_kind: "install"} -> "CYFR app"
        _signs_in_again -> "passkey"
      end

    %{
      operation: "pairing.remove",
      details: %{"kind" => kind},
      arguments: %{"client_id" => client_id},
      resource:
        Enum.find_value(rows, fn row ->
          row.id == client_id and
            Prima.Identity.Encoding.text?(row.display_name, Prima.Confirmation.Preview.max_text()) and
            row.display_name
        end)
    }
  end

  @doc """
  Run `fun` under `ctx`, made a person's as `confirmed/3` makes it, and
  when it answers the confirmation signal, prove that record as
  `confirmed/3` proves one (`prove!/3`) and run `fun` once more naming
  it: the person confirming in Prism and the page repeating its change.
  For a change reached through a provider or a surface, whose exact
  arguments the provider builds; any other answer is `fun`'s own.
  """
  @spec confirming(Context.t(), (Context.t() -> term())) :: term()
  def confirming(%Context{} = ctx, fun) when is_function(fun, 1) do
    ctx = %{person_ctx!(ctx) | confirmation_id: nil}
    _account = account!(ctx.user_id, instance: ctx.instance)

    case fun.(ctx) do
      {:error, {:confirmation_required, %{id: id}}} ->
        prove!(ctx, id)
        fun.(%{ctx | confirmation_id: id})

      other ->
        other
    end
  end

  # The action each credential site this suite confirms decides under
  # (`Sanctum.Pairing`'s table of actions).
  @confirmed_actions %{
    "webhook.create" => :credential_issuance,
    "key.create" => :credential_issuance,
    "key.rotate" => :credential_issuance,
    "webhook.rotate" => :credential_issuance,
    "vault.create" => :credential_entry,
    "vault.rotate" => :credential_entry
  }

  @doc """
  `confirmed/3` for the change the deciding site of `operation`
  (`tool.action`) passes for `arguments`, naming `resource`, under the
  action that site decides. Every credential site names its resource by
  name (the entry, the key, the webhook, the OAuth provider).
  """
  @spec confirmed_change(Context.t(), String.t(), map(), String.t() | nil) :: Context.t()
  def confirmed_change(%Context{} = ctx, "key.create", arguments, _resource),
    do: confirmed(ctx, :credential_issuance, key_creation(arguments))

  def confirmed_change(%Context{} = ctx, "oauth.set_client", arguments, _resource) do
    {:ok, change} =
      Sanctum.ProviderCredentials.set_change(
        ctx,
        arguments.provider,
        arguments.client_id,
        arguments.client_secret
      )

    confirmed(ctx, :credential_entry, change)
  end

  def confirmed_change(%Context{} = ctx, "vault.create", arguments, resource) do
    # The change is the vault's own to build: its preview shows the binding.
    case Sanctum.Vault.create_change(arguments) do
      {:ok, change} ->
        confirmed(ctx, :credential_entry, change)

      {:error, _refused_before_asking} ->
        confirmed(ctx, :credential_entry, %{
          operation: "vault.create",
          arguments: arguments,
          resource: resource
        })
    end
  end

  def confirmed_change(
        %Context{} = ctx,
        "webhook.create",
        %{name: _, target_ref: _, function: _} = arguments,
        _resource
      ),
      do: confirmed(ctx, :credential_issuance, Sanctum.Webhook.creation(arguments))

  def confirmed_change(%Context{} = ctx, "vault.authorize", arguments, resource) do
    case Sanctum.Vault.OAuthGrant.authorize_change(ctx, arguments) do
      {:ok, change} ->
        confirmed(ctx, :credential_entry, change)

      {:error, _refused_before_asking} ->
        change = %{operation: "vault.authorize", arguments: arguments, resource: resource}
        confirmed(ctx, :credential_entry, change)
    end
  end

  def confirmed_change(%Context{} = ctx, operation, arguments, resource) do
    action = Map.fetch!(@confirmed_actions, operation)

    confirmed(ctx, action, %{operation: operation, arguments: arguments, resource: resource})
  end

  # ---------------------------------------------------------------------------
  # The credential sites, each under the confirmation its change needs
  # ---------------------------------------------------------------------------

  @doc "`Sanctum.ApiKey.rotate/3` under the confirmation it needs (`confirmed_change/4`)."
  def rotate_key(%Context{} = ctx, name, issuance \\ []) do
    ctx |> confirmed_rotation(name) |> Sanctum.ApiKey.rotate(name, issuance)
  end

  @doc "`ctx` under the confirmation a rotation of the key `name` names now needs."
  def confirmed_rotation(%Context{} = ctx, name) do
    id =
      case Sanctum.ApiKey.get(ctx, name) do
        {:ok, %{id: id}} -> id
        {:error, _none} -> nil
      end

    confirmed_change(ctx, "key.rotate", %{name: name, key_id: id}, name)
  end

  @doc """
  `Sanctum.ApiKey.revoke/3` of the live key `name` names now, by its id: a
  revoke names its key, and this reads which one it is first.
  """
  def revoke_key(%Context{} = ctx, name) do
    case Sanctum.ApiKey.get(ctx, name) do
      {:ok, %{id: id}} -> Sanctum.ApiKey.revoke(ctx, name, id)
      {:error, _} = refused -> refused
    end
  end

  @doc "`Sanctum.Webhook.create/2` under the confirmation it needs (`confirmed_change/4`)."
  def create_webhook(%Context{} = ctx, opts) do
    ctx
    |> confirmed_change("webhook.create", opts, opts[:name])
    |> Sanctum.Webhook.create(opts)
  end

  @doc "`Sanctum.Webhook.rotate/2` under the confirmation it needs (`confirmed_change/4`)."
  def rotate_webhook(%Context{} = ctx, name) do
    ctx
    |> confirmed_change("webhook.rotate", %{name: name}, name)
    |> Sanctum.Webhook.rotate(name)
  end

  @doc """
  Enter a key for `ref` as a person does: a new vault entry holding
  `fields` that fits the reagent's declared `api_key` need, so the card
  for its credential line offers it and a turn on it reads ready. The
  entry is created disclosed (`disclose: true`), to `opts[:destination]`
  or the hosts the need calls, labelled with the provider it names,
  named `opts[:name]` or a fresh name. Answers the entry.
  """
  def key!(%Context{} = ctx, ref, fields, opts \\ []) when is_map(fields) do
    {:ok, cref} = Prima.EntryRef.parse(ref)
    {:ok, row} = Sanctum.Consent.Entries.get_latest(ctx, cref.name, cref.namespace, cref.kind)
    {:ok, manifest} = Prima.Manifest.decode_strict(Map.get(row, :manifest))
    need = Enum.find(Prima.Manifest.Needs.from_manifest(manifest), &(&1.name == "api_key"))

    {:ok, entry} =
      create_vault(ctx, %{
        name: Keyword.get(opts, :name, "key #{System.unique_integer([:positive])}"),
        kind: "api_key",
        provider_hint: need.qualifier,
        fields: fields,
        destination:
          Keyword.get(opts, :destination, %{"hosts" => need.hosts, "scheme" => "https"}),
        disclose: true
      })

    entry
  end

  @doc "`Sanctum.Vault.create/2` under the confirmation it needs (`confirmed_change/4`)."
  def create_vault(%Context{} = ctx, params) do
    ctx
    |> confirmed_change("vault.create", params, params[:name])
    |> Sanctum.Vault.create(params)
  end

  @doc """
  `Sanctum.Vault.rotate/2` under the confirmation it needs
  (`confirmed_change/4`), naming the entry as the vault names it.
  """
  def rotate_vault(%Context{} = ctx, %{id: id} = params) do
    ctx
    |> confirmed_change("vault.rotate", params, entry_name(ctx, id))
    |> Sanctum.Vault.rotate(params)
  end

  @doc """
  `Sanctum.Vault.OAuthGrant.authorize_url/2` under the confirmation it
  needs (`confirmed_change/4`), naming the entry as the grant names it:
  the new entry's name, or the entry re-authorized.
  """
  def authorize_vault(%Context{} = ctx, params) do
    name =
      case params do
        %{entry_id: id} -> entry_name(ctx, id)
        _new -> params[:name]
      end

    ctx
    |> confirmed_change("vault.authorize", params, name)
    |> Sanctum.Vault.OAuthGrant.authorize_url(params)
  end

  @doc """
  `Sanctum.ProviderCredentials.put/4` under the confirmation it needs
  (`confirmed_change/4`).
  """
  def put_provider_credentials(%Context{} = ctx, provider, client_id, client_secret \\ nil) do
    ctx
    |> confirmed_change(
      "oauth.set_client",
      %{provider: provider, client_id: client_id, client_secret: client_secret},
      provider
    )
    |> Sanctum.ProviderCredentials.put(provider, client_id, client_secret)
  end

  @doc """
  The stored client of `provider` in the context's athanor, its sealed
  copy altered by one bit, as damage or a key this CYFR no longer holds
  leaves it: it no longer unseals.
  """
  def unreadable_provider_credentials!(%Context{} = ctx, provider) do
    require Ecto.Query

    query =
      Ecto.Query.from(c in Arca.Schemas.OauthProviderCredential,
        where: c.athanor_id == ^ctx.athanor_id and c.provider == ^provider
      )

    [%{payload_ciphertext: sealed}] = Arca.Repo.all(query)
    size = byte_size(sealed) - 1
    <<head::binary-size(^size), last>> = sealed
    altered = head <> <<Bitwise.bxor(last, 1)>>
    {1, _} = Arca.Repo.update_all(query, set: [payload_ciphertext: altered])
    :ok
  end

  defp entry_name(ctx, id) do
    case Arca.VaultStorage.get(Context.actor(ctx), id) do
      {:ok, %{name: name}} -> name
      _missing -> nil
    end
  end

  # The context as a person's: an IdP identity key signed in (`person!/2`),
  # a person id a fixture made up minted as that person with their
  # account (`account!/1`), a person already here as they are.
  defp person_ctx!(%Context{user_id: user_id} = ctx) do
    cond do
      not Prima.PersonId.person?(user_id) ->
        # A fixture's bare name reads as a local door's identity.
        key =
          if match?([_, _, _], String.split(user_id, "|", parts: 3)),
            do: user_id,
            else: "local|local|" <> user_id

        {person, _user} = person!(%{ctx | user_id: key})
        person

      match?({:ok, _person}, Sanctum.Tenancy.Users.get(ctx.instance, user_id)) ->
        ctx

      true ->
        now = DateTime.utc_now()

        {:ok, _person} =
          Arca.Test.People.mint(
            Prima.Actor.system(ctx.instance),
            %{
              id: user_id,
              prefs: "{}",
              first_seen_at: now,
              last_seen_at: now,
              created_at: now,
              updated_at: now
            },
            also: fn person ->
              _account = account!(person.id, instance: ctx.instance)
              :ok
            end
          )

        ctx
    end
  end

  @doc """
  Remove `ctx`'s person's stored registry credential for one
  `(registry, namespace_slug)`, as losing it would.
  """
  def drop_registry_credential!(%Context{user_id: user_id}, registry, namespace_slug) do
    require Ecto.Query

    {1, _} =
      Ecto.Query.from(t in Arca.Schemas.RegistryToken,
        where:
          t.user_id == ^user_id and t.registry == ^registry and
            t.namespace_slug == ^namespace_slug
      )
      |> Arca.Repo.delete_all()

    :ok
  end

  @doc """
  The invoke-budget count of `authority`'s root (or of a bare budget) in
  the suite's CYFR: its slots held and its cap, read from the slot table
  (`Sanctum.Authority.BudgetCounter.in_flight/2`).
  """
  def invoke_budget(%Prima.Authority{budget: budget}), do: invoke_budget(budget)

  def invoke_budget(%Prima.Authority.Budget{id: id, cap: cap}),
    do: %{
      in_flight: Sanctum.Authority.BudgetCounter.in_flight(SuiteBoot.instance_id(), id),
      cap: cap
    }

  # The directory the suite's accounts live at: what their passkeys'
  # assertions name as origin and host. No request reaches it: this CYFR
  # holds each account's head as read.
  @test_directory "https://dir.example"

  @doc """
  Prove the pending confirmation whose secret `id` the signal answered
  (or, given a `cnr_` ref, the record it names) of `ctx`'s person with the
  passkey of their account (`account!/1`): this CYFR mints the record's
  `confirm` request and the passkey's answer to it confirms the record
  (`Sanctum.SignIn`), from the person's interactive surface in `ctx`'s
  athanor. Answers the confirmed record. The third argument is no longer
  read.
  """
  def prove!(%Context{} = ctx, id, _authenticator \\ nil) do
    case prove(ctx, id) do
      {:ok, row} -> row
      {:error, reason} -> raise "prove!/3: the confirmation was not proven: #{inspect(reason)}"
    end
  end

  defp prove(%Context{} = ctx, id) do
    account = account!(ctx.user_id, instance: ctx.instance)
    ref = if Prima.Confirmation.ref?(id), do: id, else: Prima.Confirmation.ref(id)
    binding = {:channel, "test-context-proof"}
    entry = if Sanctum.address(ctx.instance, :loopback), do: :loopback, else: :proxy

    case Sanctum.SignIn.request(ctx.instance, :confirm, binding,
           ctx: interactive(ctx),
           ref: ref,
           identifier: account.identifier,
           entry: entry
         ) do
      {:ok, %{request: request}} ->
        answer =
          Sanctum.TestContext.Authenticator.answer(
            account.authenticator,
            request,
            account.identifier
          )

        with {:ok, %{purpose: :confirm}} <-
               Sanctum.SignIn.answer(ctx.instance, answer, binding, entry: entry) do
          Arca.PendingConfirmations.get(Context.actor(ctx), ref)
        end

      {:error, :unauthenticated} ->
        {:error, :no_standing}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The person's own interactive surface, in the same athanor, from the
  # authenticated context that asked: where a confirmation is proven,
  # whatever surface asked for it.
  defp interactive(%Context{} = ctx),
    do: %{ctx | auth_method: :session, client_id: nil, plane: :external}

  @doc """
  The person `user_id`'s account, made once and the same in every process
  of a test: a genesis at the suite's test directory signed by a recovery
  key, and the person's software passkey
  (`Sanctum.TestContext.Authenticator.for_person/1`) the recovery key
  added, both derived from the person's id. This CYFR caches the account's
  head as a first read leaves it, and the person's identity row names the
  account in place of any row they held, the door admitting it as an
  admission leaves it (its allow, unless a deny of it stands) when that
  row is written. Answers `%{identifier, authenticator, head}`.

  `instance:` names the CYFR the head and the identity row are held in
  (by default the one the process is bound to, `bound_instance/0`).

  With `device: pub`, an Ed25519 device key the recovery key added after
  the passkey, so a device paired here under that key gives the person's
  own proof: the head cached here and the person's identity row are
  replaced by this longer log's.
  """
  def account!(user_id, opts \\ []) when is_binary(user_id) and is_list(opts) do
    alias Prima.Identity
    alias Prima.Identity.{Entry, Key}

    authenticator = Sanctum.TestContext.Authenticator.for_person(user_id)

    {recovery_pub, recovery_priv} =
      :crypto.generate_key(
        :eddsa,
        :ed25519,
        :crypto.hash(:sha256, ["cyfr-test-recovery|", user_id])
      )

    signer = Identity.recovery_signer(recovery_pub)
    at = 1_700_000_000_000

    {:ok, genesis} =
      Entry.new(
        kind: :genesis,
        seq: 0,
        at: at,
        signer: signer,
        directory: @test_directory,
        recovery: [recovery_pub]
      )

    genesis = Identity.sign(genesis, recovery_priv)

    {:ok, key} =
      Key.new(
        alg: :es256,
        kind: :passkey,
        pub: authenticator.public_key,
        credential_id: authenticator.credential_id
      )

    {:ok, added} =
      Entry.new(
        kind: :add_key,
        prev: Identity.hash(genesis),
        seq: 1,
        at: at,
        signer: signer,
        key: key
      )

    added = Identity.sign(added, recovery_priv)
    entries = with_device([genesis, added], Keyword.get(opts, :device), signer, recovery_priv)
    {:ok, state} = Identity.verify_chain(entries)
    if Keyword.has_key?(opts, :device), do: forget_held!(user_id, state.identifier)
    held!(Keyword.get_lazy(opts, :instance, &bound_instance/0), user_id, state, entries)
    %{identifier: state.identifier, authenticator: authenticator, head: state.head}
  end

  defp with_device(entries, nil, _signer, _recovery_priv), do: entries

  defp with_device([_genesis, added] = entries, pub, signer, recovery_priv) do
    alias Prima.Identity
    alias Prima.Identity.{Entry, Key}

    {:ok, key} = Key.new(alg: :ed25519, kind: :device, pub: pub)

    {:ok, device} =
      Entry.new(
        kind: :add_key,
        prev: Identity.hash(added),
        seq: 2,
        at: added.at,
        signer: signer,
        key: key
      )

    entries ++ [Identity.sign(device, recovery_priv)]
  end

  # The account's cached head and the person's identity row, removed so a
  # longer log of the same account is cached in their place.
  defp forget_held!(user_id, identifier) do
    import Ecto.Query, only: [from: 2]

    Arca.Repo.delete_all(from(p in Arca.Schemas.PersonIdentity, where: p.user_id == ^user_id))

    Arca.Repo.delete_all(
      from(h in Arca.Schemas.DirectoryHead, where: h.identifier == ^identifier)
    )
  end

  # The account's head cached here and the person's identity row naming
  # it, unless both already stand.
  defp held!(instance, user_id, state, [genesis | _] = entries) do
    import Ecto.Query, only: [from: 2]

    system = Prima.Actor.system(instance)

    case Arca.DirectoryHeads.put(system, %{
           identifier: state.identifier,
           genesis: Prima.Identity.canonical(genesis),
           directory_url: @test_directory,
           head_hash: state.head,
           state: state |> Prima.Identity.State.encode() |> Jason.encode!(),
           keys_added: Sanctum.IdentityFreshness.keys_added(entries)
         }) do
      {:ok, _head} -> :ok
      {:error, :exists} -> :ok
    end

    case Arca.PersonIdentities.get(system, user_id) do
      {:ok, %{identifier: identifier}} when identifier == state.identifier ->
        :ok

      _other ->
        # The rows replaced are `instance`'s, whichever CYFR the caller is
        # bound to.
        Arca.Instance.bind(instance, fn ->
          held_out!(user_id)

          Arca.Repo.delete_all(
            from(p in Arca.Schemas.PersonIdentity, where: p.user_id == ^user_id)
          )
        end)

        {:ok, _row} =
          Arca.PersonIdentities.create(system, %{
            user_id: user_id,
            identifier: state.identifier,
            directory_url: @test_directory,
            head_hash: state.head
          })

        case Arca.Doors.insert(system, %{
               kind: "identifier",
               value: state.identifier,
               effect: "allow",
               status: "allowed",
               added_by: user_id
             }) do
          {:ok, _allow} -> :ok
          {:error, :already_exists} -> :ok
        end
    end
  end

  @doc """
  Take away the allow a fixture admitted the person `user_id`'s account
  by (this module's `account!/2`, `Sanctum.Test.People`,
  `Sanctum.Test.DirectoryServer`), before their identity row names
  another account: an allow no one holds would wait at the door.
  """
  def held_out!(user_id) when is_binary(user_id) do
    import Ecto.Query, only: [from: 2]

    held =
      from(p in Arca.Schemas.PersonIdentity, where: p.user_id == ^user_id, select: p.identifier)

    Arca.Repo.delete_all(
      from(e in Arca.Schemas.ServerAllowlistEntry,
        where:
          e.kind == "identifier" and e.effect == "allow" and e.added_by in [^user_id, "suite"] and
            e.value in subquery(held)
      )
    )

    :ok
  end

  @doc """
  The person `user_id`'s software passkey, the one their account lists
  (`account!/1`). Answers the authenticator.
  """
  def passkey!(user_id) when is_binary(user_id), do: account!(user_id).authenticator

  @doc """
  A context loaded from a new session of the person `user_id`, as the
  console holds one: `provider` (default `"local"`) is the door the
  session records, which the first-method rule reads, and `athanor_id`
  (default none) the athanor it is focused on, one the person stands in.
  """
  def session!(user_id, provider \\ "local", athanor_id \\ nil) when is_binary(user_id) do
    base =
      Context.build(
        instance: SuiteBoot.instance(),
        user_id: user_id,
        provider: provider,
        athanor_id: athanor_id,
        permissions: Context.person_permissions(),
        auth_method: :session,
        via: :screen
      )

    {:ok, session} = create_session(base)
    {:ok, loaded} = Sanctum.Session.load(base.instance, session.token, :screen)
    %{loaded | entry: :loopback}
  end

  @doc """
  The token of a new session of a new person (`Sanctum.Test.People.linked/1`),
  in their own athanor, made at the screen: what the console's cookie
  session holds, which `Sanctum.Caller.establish/3` reads.
  """
  def session_token! do
    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "local|local|session-#{System.unique_integer([:positive])}",
        provider: "local"
      })

    ctx =
      Context.build(
        instance: SuiteBoot.instance(),
        user_id: user.id,
        provider: "local",
        athanor_id: Sanctum.Test.People.athanor!(user).id,
        permissions: Context.person_permissions(),
        auth_method: :session,
        via: :screen
      )

    {:ok, %{token: token}} = create_session(ctx)
    token
  end

  @doc """
  A new API key of a new person (`Sanctum.Test.People.linked/1`), in their
  own athanor, holding every permission a key may hold
  (`Sanctum.ApiKey.permissions/0`), made as the API Keys page makes one
  (`create_key/2`): what a client presents to `/mcp` as its bearer.
  """
  def key! do
    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "local|local|key-#{System.unique_integer([:positive])}",
        provider: "local"
      })

    ctx =
      Context.build(
        instance: SuiteBoot.instance(),
        user_id: user.id,
        provider: "local",
        athanor_id: Sanctum.Test.People.athanor!(user).id,
        permissions: Context.person_permissions(),
        auth_method: :session,
        via: :screen
      )

    scope = Enum.map(Sanctum.ApiKey.permissions(), &elem(&1, 0))
    {:ok, %{api_key: key}} = create_key(signed_in!(ctx), %{name: "client", scope: scope})
    key
  end

  @doc """
  `ctx`'s person signed in on the screen, as a console sign-in signs them
  in: a session made for `ctx` at its CYFR's private address
  (`create_session/1`), established through `Sanctum.Caller.establish/3`
  at the loopback entry. The context a person on the API Keys page mints
  a key from.
  """
  def signed_in!(%Context{} = ctx) do
    {:ok, %{token: token}} = create_session(ctx)

    {:ok, signed_in} =
      Sanctum.Caller.establish(ctx.instance, {:session, token}, entry: :loopback, via: :screen)

    signed_in
  end

  defmodule Authenticator do
    @moduledoc """
    A software WebAuthn authenticator for the suite: an ES256 key pair and
    a credential id, derived from a seed so every process of a test finds
    the same one for the same person. It answers a registration with
    attestation `none`, and an assertion over any challenge, with user
    presence and verification set unless told otherwise. Its counter is
    `0` unless a test gives one: an authenticator that keeps no counter.
    """

    defstruct [:credential_id, :private_key, :public_key]

    @doc "The authenticator a seed derives."
    def new(seed) when is_binary(seed) do
      private = :crypto.hash(:sha256, ["cyfr-test-authenticator|", seed])
      {public, private} = :crypto.generate_key(:ecdh, :secp256r1, private)
      credential_id = binary_part(:crypto.hash(:sha256, ["cyfr-test-credential|", seed]), 0, 16)
      %__MODULE__{credential_id: credential_id, private_key: private, public_key: public}
    end

    @doc "The person `user_id`'s authenticator."
    def for_person(user_id), do: new("person|" <> user_id)

    @doc """
    The browser's answer to a registration's `options`. `opts`: `:origin`, `:rp_id`, `:uv`
    (default `true`), `:backup_eligible` (default `false`: a credential
    that may sync), `:count` (default `0`), `:challenge` (in place of the
    options').
    """
    def registration(
          %__MODULE__{} = auth,
          %{public_key: public_key, registration: token},
          opts \\ []
        ) do
      challenge = Keyword.get(opts, :challenge, public_key["challenge"])
      rp_id = Keyword.get(opts, :rp_id, public_key["rp"]["id"])

      client_data =
        Jason.encode!(%{
          "type" => "webauthn.create",
          "challenge" => challenge,
          "origin" => Keyword.get(opts, :origin, "https://dir.example"),
          "crossOrigin" => false
        })

      <<4, x::binary-size(32), y::binary-size(32)>> = auth.public_key
      cose = cbor(%{1 => 2, 3 => -7, -1 => 1, -2 => {:bytes, x}, -3 => {:bytes, y}})

      auth_data =
        :crypto.hash(:sha256, rp_id) <>
          <<flags(opts, 0x40)::8, Keyword.get(opts, :count, 0)::32>> <>
          <<0::128>> <> <<byte_size(auth.credential_id)::16>> <> auth.credential_id <> cose

      attestation =
        cbor(%{"fmt" => "none", "attStmt" => %{}, "authData" => {:bytes, auth_data}})

      %{
        "id" => b64(auth.credential_id),
        "rawId" => b64(auth.credential_id),
        "type" => "public-key",
        "registration" => token,
        "response" => %{
          "clientDataJSON" => b64(client_data),
          "attestationObject" => b64(attestation)
        }
      }
    end

    @doc """
    The account pages' answer to `request` (`Prima.SignIn`) by this
    passkey, of the account `identifier`: an assertion over the request's
    digest at the suite's test directory, with user presence and
    verification.
    """
    def answer(%__MODULE__{} = auth, %Prima.SignIn{} = request, identifier) do
      digest = Prima.SignIn.digest(request)

      client_data =
        Jason.encode!(%{
          "type" => "webauthn.get",
          "challenge" => b64(digest),
          "origin" => "https://dir.example"
        })

      authenticator_data = :crypto.hash(:sha256, "dir.example") <> <<0x05, 0::32>>

      signature =
        :crypto.sign(
          :ecdsa,
          :sha256,
          authenticator_data <> :crypto.hash(:sha256, client_data),
          [auth.private_key, :secp256r1]
        )

      %Prima.SignIn.PasskeyAnswer{
        challenge: request.challenge,
        identifier: identifier,
        credential_id: auth.credential_id,
        authenticator_data: authenticator_data,
        client_data: client_data,
        signature: signature
      }
    end

    @doc """
    The browser's answer to a request whose challenge is `challenge`
    (raw bytes). `opts`: `:origin`, `:rp_id` (default the test directory's), `:uv`
    (default `true`), `:count` (default `0`), `:type` (default
    `"webauthn.get"`).
    """
    def assertion(%__MODULE__{} = auth, challenge, opts \\ []) when is_binary(challenge) do
      client_data =
        Jason.encode!(%{
          "type" => Keyword.get(opts, :type, "webauthn.get"),
          "challenge" => b64(challenge),
          "origin" => Keyword.get(opts, :origin, "https://dir.example"),
          "crossOrigin" => false
        })

      auth_data =
        :crypto.hash(:sha256, Keyword.get(opts, :rp_id, "dir.example")) <>
          <<flags(opts, 0)::8, Keyword.get(opts, :count, 0)::32>>

      signature =
        :crypto.sign(
          :ecdsa,
          :sha256,
          auth_data <> :crypto.hash(:sha256, client_data),
          [auth.private_key, :secp256r1]
        )

      %{
        "id" => b64(auth.credential_id),
        "rawId" => b64(auth.credential_id),
        "type" => "public-key",
        "response" => %{
          "clientDataJSON" => b64(client_data),
          "authenticatorData" => b64(auth_data),
          "signature" => b64(signature)
        }
      }
    end

    # User presence always; user verification unless `uv: false`; backup
    # eligibility when asked; and the attested-credential flag a
    # registration adds.
    defp flags(opts, extra) do
      uv = if Keyword.get(opts, :uv, true), do: 0x04, else: 0
      be = if Keyword.get(opts, :backup_eligible, false), do: 0x08, else: 0
      0x01 |> Bitwise.bor(uv) |> Bitwise.bor(be) |> Bitwise.bor(extra)
    end

    defp b64(bytes), do: Base.url_encode64(bytes, padding: false)

    # The CBOR the two answers need: integers, text, `{:bytes, _}` byte
    # strings and maps.
    defp cbor(value) when is_integer(value) and value >= 0, do: head(0, value)
    defp cbor(value) when is_integer(value), do: head(1, -1 - value)
    defp cbor({:bytes, bytes}), do: head(2, byte_size(bytes)) <> bytes
    defp cbor(text) when is_binary(text), do: head(3, byte_size(text)) <> text

    defp cbor(map) when is_map(map) do
      Enum.reduce(map, head(5, map_size(map)), fn {key, value}, acc ->
        acc <> cbor(key) <> cbor(value)
      end)
    end

    defp head(major, n) when n < 24, do: <<major::3, n::5>>
    defp head(major, n) when n < 0x100, do: <<major::3, 24::5, n::8>>
    defp head(major, n) when n < 0x10000, do: <<major::3, 25::5, n::16>>
    defp head(major, n), do: <<major::3, 26::5, n::32>>
  end

  @doc """
  The context as an issuer: its identity signed in (`person!/2`) unless it
  already names a person — and then focused on that person's own athanor,
  since a credential is issued only into the person's own — the test
  athanor's row present when it works there, and the binding an admitted sign-in carries
  (`t:Sanctum.Context.credential_binding/0`, `source_kind: :identity`) stamped from
  `snapshot!/1` — the suite's one hand-bound issuer, for the tests that
  issue through a tool rather than by calling the issuer.
  """
  def issuer!(%Context{} = ctx, attrs \\ %{}) do
    ctx =
      if Prima.PersonId.person?(ctx.user_id),
        do: ctx,
        else: own(person!(ctx, attrs))

    if ctx.athanor_id == @athanor_id, do: athanor!()
    snapshot = snapshot!(ctx)

    %{
      ctx
      | credential_binding: %{
          source_kind: :identity,
          source_id: nil,
          user_generation: snapshot.user_generation,
          athanor_generation: snapshot.athanor_generation
        }
    }
  end

  defp own({%Context{} = ctx, user}),
    do: %{ctx | athanor_id: Sanctum.Test.People.athanor!(user).id}

  @doc """
  Build a platform-scope test Context through the one sanctioned
  construction path (`Sanctum.Context.internal/2`) — `build/1` refuses
  `scope: :platform` from anywhere else.

  It acts in `opts[:instance]` (the suite's CYFR by default) and comes in
  by `opts[:via]` (`system` by default, CYFR's own work). Defaults
  are `internal/2`'s (`user_id: "system"`, `auth_method: :system`,
  the four system permissions); fixtures that need the wildcard pass
  `permissions: [:*]`, and `platform_admin: true` marks the operator
  capability on the returned struct.
  """
  def platform(opts \\ []) do
    {admin?, opts} = Keyword.pop(opts, :platform_admin, false)
    {instance, opts} = Keyword.pop_lazy(opts, :instance, &SuiteBoot.instance/0)
    ctx = Context.internal(instance, Keyword.put_new(opts, :via, :system))
    %{ctx | platform_admin: admin? == true}
  end
end
