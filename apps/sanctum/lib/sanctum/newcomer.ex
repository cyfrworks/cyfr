# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Newcomer do
  @moduledoc """
  The one path that makes a person here (`admit/3`): an account this CYFR
  admits by its identifier (`ARCHITECTURE.md` §9.1). The person is the
  CYFR's own fact, a `users` row, the account's identity row (its
  identifier, its directory and the head this CYFR read, never a key) and
  an athanor; nothing is written at the directory. The caller verified a
  signature by a key of the account against that head first: a browser's
  answer to a sign-in request (`Sanctum.SignIn`) or a device's `hello`.

  | Admission | Checked | Makes |
  |---|---|---|
  | `{:setup, token}` | the token equals the configured setup token (constant-time); in the mint's transaction, under the installation claims' order row, no person exists | the person, their athanor, the platform administrator's mark, and their identifier's allow |
  | `{:invitation, hash}` | the invitation the code hash names (`Sanctum.Invitations.code_hash/1`) is redeemable, before the transaction and again inside it, no deny names the identifier, then the mint rate and the athanor cap | the person, their athanor, the invitation redeemed, the seat it names and their identifier's allow (`Sanctum.Invitations.redeem_hash/3`) |
  | `:open` | the door admits the identifier (`Sanctum.Door.sign_in_identifier/1`: `*` or an allow naming it, and no deny), then the mint rate and the athanor cap in the mint's transaction | the person and their athanor |

  The installation's first person is its platform administrator: the mint
  that writes them writes the mark on their row (`users.platform_admin_at`),
  under the order row and the member slot (`Arca.Users.mint/3`), and no
  other admission writes it; the mark is audited once it commits (`[:cyfr,
  :sanctum, :tenancy, :platform_admin_bootstrap]`). Later an administrator
  marks another person (`Sanctum.Tenancy.Users.mark_platform_admin/3`). Only setup makes the
  first person; any other admission onto an empty installation is refused
  `:not_set_up`.

  ## The name

  Once the account reads, the admission asks the registry which name the
  account holds (`Sanctum.Handle.name_of/1`). The name labels the
  identifier allow that setup or an invitation writes and the request a
  refusal at the open door leaves. It is also the person's namespace from
  their first row, so their athanor's slug and name, when no person here
  holds it, which the mint decides under the order every mint serializes
  on (`Arca.Users.mint/3`'s `namespace:`): a person whose name another
  holds, or loses it to an admission at the same moment, is admitted
  without a namespace and keeps the name as their labels. A lookup that
  fails admits the person unnamed.

  ## The setup token

  The setup token binds the installation to the first account and then
  opens nothing: once any person exists here it is `:setup_closed`,
  whoever presents it. Setup writes the first account's identifier as an
  allow, as an invitation's redemption does, so the door admits them at
  every later sign-in. A token that is not the configured one, a missing
  one, or a CYFR with none configured, opens nothing either.

  ## The invitation

  The invitation is the admitting act, so the door's allow rule is not
  asked, but a deny of the identifier still wins: the redemption writes
  the identifier's allow only where no deny stands, and reads the deny
  again before the commit, so a deny committed meanwhile rolls the whole
  admission back, makes no person and leaves the invitation unspent.
  Every refusal of the invitation itself is `:invitation_invalid`. Its
  athanor caps are the open admission's. The seat's announcement follows
  the commit.

  ## One transaction

  The person's row, their identity row, their athanor
  (`Sanctum.Provisioning.mint_personal/2`) and what the admission writes
  commit together or not at all: a process killed mid-admission and a
  member whose slot was lost leave no row. The caps are counted in the
  same transaction before the person's row
  (`Sanctum.Provisioning.personal_admissible/1`), so one refused at a cap
  writes none. An identifier another admission made a person of first is
  `:conflict`. The athanor's fill, the identifier's pending shared-thread
  invitations and the invitation's announcement follow the commit.

  Refusals: `:setup_closed`, `:not_set_up`, `:invitation_invalid`,
  `{:door, reason}`, `:conflict`, a cap's `{:limit_reached, key, cap}` or
  `{:cap_unverifiable, key}`, the invited seat's own refusals,
  `:not_owner` (this member no longer holds its slot), `:unavailable`,
  and `{:invalid_argument, sentence}` for an admission or account that
  does not read.
  """

  require Logger

  alias Prima.Identity.Encoding
  alias Sanctum.Tenancy.Users

  @typedoc """
  The account a person is made for: its identifier, the directory its
  genesis names and the head this CYFR verified the caller's signature
  under.
  """
  @type account :: %{
          required(:identifier) => String.t(),
          required(:directory_url) => String.t(),
          required(:head_hash) => String.t()
        }

  @typedoc """
  What admits a new person: the setup token, an invitation's code hash,
  or the door's verdict on the identifier.
  """
  @type admission :: {:setup, String.t()} | {:invitation, String.t()} | :open

  @typedoc "The admitted person."
  @type admitted :: %{required(:person) => Users.user()}

  @doc """
  Make a person for `account` under `admission` (the module doc).
  `opts[:also]`, a function of the
  person's row, runs last in the admission's transaction and answers `:ok`
  or `{:error, reason}`, which rolls the whole admission back: a device's
  hello admits its person, pairs the device and issues its first
  certificate together (`Sanctum.DeviceUnlock`). `opts[:peer]` is the
  tunnel peer the admission came through (`Sanctum.ClientIp.peer/1`): a
  private invitation admits through its installation alone
  (`Sanctum.Invitations.redeemable_hash/3`), and the first
  person's admission writes that installation's install row in their
  athanor before `also`, so the link serves it from the commit on
  (`Arca.PairedClients.record_install/3`). Every setup, through the
  tunnel or not, ends at its commit what was provisional on the link
  (`Sanctum.Link.changed_all/1`): from then on only the roster reaches.
  """
  @spec admit(Prima.Instance.t(), admission(), account(), keyword()) ::
          {:ok, admitted()} | {:error, term()}
  def admit(%Prima.Instance{} = instance, admission, account, opts \\ []) when is_list(opts) do
    with :ok <- taken(admission, account),
         name = account_name(account),
         :ok <- admissible(instance, admission, account, name, Keyword.get(opts, :peer)),
         {:ok, person} <-
           mint(
             instance,
             admission,
             account,
             name,
             Keyword.get(opts, :also),
             Keyword.get(opts, :peer)
           ) do
      committed(instance, admission, person)
    end
  end

  @doc """
  Whether `value` is a name a person may take: `Prima.EntryRef`'s
  personal grammar, refused with the sentence a person reads.
  """
  @spec name(term()) :: :ok | {:error, {:invalid_argument, String.t()}}
  def name(value) do
    if Prima.EntryRef.valid_personal_slug?(value),
      do: :ok,
      else:
        {:error,
         {:invalid_argument,
          "A name is lowercase letters and digits joined by single hyphens, at most 39 " <>
            "characters."}}
  end

  @doc """
  Whether `token` opens setup now: it is the CYFR's setup token and
  this CYFR holds no person yet (`Arca.InstallationClaims.setup/1`). The
  setup page asks before it sends the browser to the account pages, so a
  link that is not valid, or a CYFR set up already, starts nothing; the
  admission decides again in its transaction. One refusal for both, as
  the admission answers, so a guesser learns nothing from it.
  """
  @spec setup_open(Prima.Instance.t(), term()) :: :ok | {:error, :setup_closed | :unavailable}
  def setup_open(instance, token) when is_binary(token) do
    with :ok <- admissible(instance, {:setup, token}, :none, nil, nil) do
      case Arca.InstallationClaims.setup(Prima.Actor.system(instance)) do
        {:ok, :first} -> :ok
        {:ok, :closed} -> {:error, :setup_closed}
        {:error, _unanswered} -> {:error, :unavailable}
      end
    end
  end

  def setup_open(_instance, _token), do: {:error, :setup_closed}

  @doc """
  Whether `token` is spelled as a setup token is
  (`Prima.Device.setup_token?/1`) and is the one the CYFR's opening
  handed over (`Sanctum.open/2`), compared in
  constant time, whether or not setup is still open.
  """
  @spec setup_token?(Prima.Instance.t(), term()) :: boolean()
  def setup_token?(instance, token),
    do:
      Prima.Device.setup_token?(token) and
        admissible(instance, {:setup, token}, :none, nil, nil) == :ok

  # ---- before the transaction ----------------------------------------------

  defp taken({:setup, token}, account) when is_binary(token), do: account(account)
  defp taken({:setup, _token}, _account), do: {:error, :setup_closed}
  defp taken({:invitation, hash}, account) when is_binary(hash), do: account(account)
  defp taken({:invitation, _hash}, _account), do: {:error, :invitation_invalid}
  defp taken(:open, account), do: account(account)

  defp taken(_admission, _account),
    do:
      {:error,
       {:invalid_argument, "A new person comes in by setup, an invitation or the open door"}}

  defp account(%{identifier: identifier, directory_url: directory, head_hash: head}) do
    if Encoding.identifier?(identifier) and Encoding.directory_url?(directory) and
         Encoding.digest?(head),
       do: :ok,
       else: {:error, {:invalid_argument, "An account is its identifier, directory and head"}}
  end

  defp account(_account),
    do: {:error, {:invalid_argument, "An account is its identifier, directory and head"}}

  # The name the account holds at the registry, asked by its identifier
  # once its signature is verified: the label of the person's allow and of
  # the request a refusal leaves, and their namespace where it is free (the
  # mint decides). A lookup that fails admits them unnamed, and the sign-in
  # asks again later (`Sanctum.SignIn`).
  defp account_name(%{identifier: identifier}) do
    case Sanctum.Handle.name_of(identifier) do
      {:ok, %Prima.HandleAnswer{handle: name}} -> name
      {:error, _unnamed} -> nil
    end
  end

  defp admissible(instance, {:setup, token}, _account, _name, _peer) do
    case Sanctum.setup_token(instance) do
      configured when is_binary(configured) and byte_size(configured) == byte_size(token) ->
        if Plug.Crypto.secure_compare(configured, token), do: :ok, else: {:error, :setup_closed}

      _none_or_other ->
        {:error, :setup_closed}
    end
  end

  # A deny outranks the invitation, as it outranks every allow; the
  # invitation that admits no one starts nothing.
  defp admissible(instance, {:invitation, hash}, %{identifier: identifier}, _name, peer) do
    case Sanctum.Door.Store.denied(instance, nil, identifier) do
      {:ok, false} -> Sanctum.Invitations.redeemable_hash(instance, hash, peer)
      {:ok, true} -> {:error, {:door, :denied}}
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  defp admissible(instance, :open, %{identifier: identifier}, name, _peer) do
    with {:ok, :allowed} <- Sanctum.Door.sign_in_identifier(instance, identifier, name), do: :ok
  end

  # ---- the transaction ------------------------------------------------------

  defp mint(instance, admission, account, name, also, peer) do
    now = DateTime.utc_now()

    user_attrs = %{
      id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
      prefs: Jason.encode!(%{}),
      first_seen_at: now,
      last_seen_at: now,
      created_at: now,
      updated_at: now
    }

    Arca.Users.mint(
      Prima.Actor.system(instance),
      user_attrs,
      [
        admission: kind(admission),
        namespace: name,
        also: &also(instance, admission, account, name, {also, peer}, &1)
      ] ++
        verify(instance, admission, peer)
    )
    |> case do
      {:ok, person} -> {:ok, person}
      {:error, :database_error} -> {:error, :unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp kind({:setup, _token}), do: "setup"
  defp kind({:invitation, _hash}), do: "invitation"
  defp kind(:open), do: "open"

  # Inside the mint's transaction, before the person's row: the caps, and
  # an invitation's own check before them. The installation's first
  # person is minted past them.
  defp verify(instance, :open, _peer),
    do: [verify: fn -> Sanctum.Provisioning.personal_admissible(instance) end]

  defp verify(instance, {:invitation, hash}, peer),
    do: [
      verify: fn ->
        with :ok <- Sanctum.Invitations.redeemable_hash(instance, hash, peer),
             do: Sanctum.Provisioning.personal_admissible(instance)
      end
    ]

  defp verify(_instance, _admission, _peer), do: []

  # Inside the mint's transaction, after the person's row and the first
  # person's grant: the account's identity row and the athanor, then what
  # the admission writes.
  defp also(instance, admission, account, name, {also, peer}, %{id: user_id} = person) do
    case Arca.PersonIdentities.create(Prima.Actor.system(instance), %{
           user_id: user_id,
           identifier: account.identifier,
           directory_url: account.directory_url,
           head_hash: account.head_hash
         }) do
      {:ok, _row} ->
        with {:ok, athanor_id} <- athanor(instance, person),
             :ok <- admitted(instance, admission, account, name, user_id),
             :ok <- installed(instance, admission, peer, athanor_id, user_id),
             do: last(also, person)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp last(nil, _person), do: :ok
  defp last(also, person) when is_function(also, 1), do: also.(person)

  # Setup's account and an invitation's are allowed by identifier from
  # here on, where no deny stands, labelled with the account's name; the
  # open door admits by the entry that already admitted them.
  defp admitted(instance, {:setup, _token}, %{identifier: identifier}, name, user_id) do
    case Sanctum.Door.Store.allow_unless_denied(instance, "identifier", identifier, user_id,
           note: "setup",
           label: name
         ) do
      {:ok, _entry} -> :ok
      {:error, :denied} -> {:error, {:door, :denied}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp admitted(instance, {:invitation, hash}, %{identifier: identifier}, name, user_id),
    do:
      Sanctum.Invitations.redeem_hash(instance, hash, %{
        user_id: user_id,
        identifier: identifier,
        label: name
      })

  defp admitted(_instance, :open, _account, _name, _user_id), do: :ok

  defp athanor(instance, person) do
    case Sanctum.Provisioning.mint_personal(instance, person) do
      {:ok, %{id: athanor_id}} -> {:ok, athanor_id}
      {:error, reason} -> {:error, reason}
    end
  end

  # The installation the first person was set up through, on the device
  # list from the admission's commit. Only setup writes one: every other
  # admission comes in by an installation already listed, or an
  # invitation that names its own.
  defp installed(instance, {:setup, _token}, peer, athanor_id, user_id) when is_binary(peer) do
    case Arca.PairedClients.record_install(Prima.Actor.in_athanor(instance, athanor_id), %{
           user_id: user_id,
           tunnel_key: Base.decode16!(peer, case: :lower)
         }) do
      {:ok, _row} -> :ok
      {:error, :database_error} -> {:error, :unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp installed(_instance, _admission, _peer, _athanor_id, _user_id), do: :ok

  # ---- after the commit -----------------------------------------------------

  defp committed(instance, admission, person) do
    unlinked(instance, admission)
    granted(instance, admission, person)
    announced(instance, admission, person)
    filled(instance, person)

    case Users.get(instance, person.id) do
      {:ok, user} -> {:ok, %{person: user}}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # Setup ends the link's provisional reach: every peer not on the roster
  # is refused from this commit, and what it holds open is closed.
  defp unlinked(instance, {:setup, _token}), do: Sanctum.Link.changed_all(instance)

  # A private invitation's installation stands on the newcomer's install
  # row from this commit, which the link reads afresh before the
  # admission's session is made through it.
  defp unlinked(instance, {:invitation, _hash}), do: Sanctum.Link.changed(instance, [])
  defp unlinked(_instance, :open), do: :ok

  # The widest grant in the system, written once: audited when it is.
  defp granted(instance, {:setup, _token}, %{id: user_id}) do
    :telemetry.execute([:cyfr, :sanctum, :tenancy, :platform_admin_bootstrap], %{count: 1}, %{
      instance: instance,
      user_id: user_id,
      admission: "setup"
    })
  end

  defp granted(_instance, _admission, _person), do: :ok

  # The thread an invitation seated the person in is told of its new
  # member, and the shared-thread seats their identifier was invited to
  # activate.
  defp announced(instance, admission, person) do
    seated(instance, admission, person)

    case Sanctum.SharedThreads.activate_invited(instance, person) do
      {:ok, _n} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[Sanctum.Newcomer] an invitation's activation failed for #{person.id}: " <>
            Prima.LoggerContext.shape(reason)
        )
    end
  end

  defp seated(instance, {:invitation, hash}, person),
    do: Sanctum.Invitations.announce(instance, hash, person.id)

  defp seated(_instance, _admission, _person), do: :ok

  defp filled(instance, person), do: Sanctum.Provisioning.after_sign_in(instance, person.id)
end
