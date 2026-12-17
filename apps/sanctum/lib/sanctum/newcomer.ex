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
  | `{:setup, digest}` | in the mint's transaction, the token's digest is the CYFR's current one and not spent (`Arca.InstallationClaims`) | the person, their athanor, the platform administrator's mark, the token spent, and their identifier's allow |
  | `{:invitation, hash}` | the invitation the code hash names (`Sanctum.Invitations.code_hash/1`) is redeemable, before the transaction and again inside it, no deny names the identifier, then the mint rate and the athanor cap | the person, their athanor, the invitation redeemed, the seat it names, the installation it came through and their identifier's allow (`Sanctum.Invitations.redeem_hash/4`) |
  | `:open` | the door admits the identifier (`Sanctum.Door.sign_in_identifier/2`: `*` or an allow naming it, and no deny), then the mint rate and the athanor cap in the mint's transaction | the person, their athanor, the installation it came through and their identifier's allow |

  A person setup admits is the CYFR's platform administrator: the mint
  that writes them writes the mark on their row (`users.platform_admin_at`),
  under the order row and the member slot (`Arca.Users.mint/3`), and no
  other admission writes it; the mark is audited once it commits (`[:cyfr,
  :sanctum, :tenancy, :platform_admin_bootstrap]`). An administrator marks
  another person (`Sanctum.Tenancy.Users.mark_platform_admin/3`), and the
  setup token marks a person this CYFR already holds (`promote/3`). Only
  setup makes the first person; any other admission onto an empty
  installation is refused `:not_set_up`.

  ## The name

  Once the account reads, the admission asks the registry which name the
  account holds (`Sanctum.Handle.name_of/1`). The name labels the
  identifier allow every admission writes. It is also the person's namespace from
  their first row, so their athanor's slug and name, when no person here
  holds it, which the mint decides under the order every mint serializes
  on (`Arca.Users.mint/3`'s `namespace:`): a person whose name another
  holds, or loses it to an admission at the same moment, is admitted
  without a namespace and keeps the name as their labels. A lookup that
  fails admits the person unnamed.

  ## The setup token

  A CYFR has one current setup token, and a valid unspent token makes the
  account that opens it an administrator, once: a new account by this
  admission, one this CYFR holds by `promote/3`. The first such opening
  sets the CYFR up. The token is a credential: from its first boundary
  (`setup_digest/1`) only its digest travels, and the CYFR's file keeps
  the current token's digest and the last spent one's
  (`Arca.InstallationClaims`), read and spent inside the admission's own
  transaction. Setup writes the account's identifier as an allow, as an
  invitation's redemption does, so the door admits them at every later
  sign-in. A token that is not the current one, a spent one, or a CYFR with
  none, opens nothing: `:setup_closed`.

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
  `:conflict`. The athanor's fill and the invitation's announcement follow
  the commit.

  Refusals: `:setup_closed`, `:not_set_up`, `:invitation_invalid`,
  `{:door, reason}`, `:conflict`, a cap's `{:limit_reached, key, cap}` or
  `{:cap_unverifiable, key}`, the invited seat's own refusals,
  `:not_owner` (this member no longer holds its slot), `:unavailable`,
  and `{:invalid_argument, sentence}` for an admission or account that
  does not read.
  """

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

  @typedoc "A setup token's digest (`setup_digest/1`): 64 lowercase hexadecimal digits."
  @type digest :: String.t()

  @typedoc "The admitted person."
  @type admitted :: %{required(:person) => Users.user()}

  @doc """
  Make a person for `account` under `admission` (the module doc).
  `opts[:also]`, a function of the
  person's row, runs last in the admission's transaction and answers `:ok`
  or `{:error, reason}`, which rolls the whole admission back: a device's
  hello admits its person, pairs the device and issues its first
  certificate together (`Sanctum.DeviceUnlock`). `opts[:peer]` is the
  tunnel peer the admission came through (`Sanctum.ClientIp.peer/1`):
  every admission through a peer that stands on no install row writes
  that installation's install row in the person's athanor before `also`,
  so the link serves it from the commit on
  (`Arca.PairedClients.record_install/3`,
  `Sanctum.Invitations.installed/3`). Every setup, through the tunnel or
  not, ends at its commit what was provisional on the link, and every
  invitation's redemption ends what was joining by it alone
  (`Sanctum.Link.changed_all/1`).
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
  The digest of `token` when it is spelled as a setup token is
  (`Prima.Device.setup_token?/1`): the one form of a setup token past the
  boundary that receives it. A token spelled otherwise opens nothing.
  """
  @spec setup_digest(term()) :: {:ok, digest()} | {:error, :setup_closed}
  def setup_digest(token) do
    if Prima.Device.setup_token?(token),
      do: {:ok, Prima.Digest.sha256_hex(token)},
      else: {:error, :setup_closed}
  end

  @doc """
  Whether `token` opens setup now: its digest is the CYFR's current one
  and not spent (`Arca.InstallationClaims.admits/2`). The setup page and a
  device's hello ask before they start anything; the admission decides
  again in its transaction. One refusal for every token that does not
  admit, so a guesser learns nothing from it.
  """
  @spec setup_open(Prima.Instance.t(), term()) :: :ok | {:error, :setup_closed | :unavailable}
  def setup_open(%Prima.Instance{} = instance, token) do
    with {:ok, digest} <- setup_digest(token), do: open_digest(instance, digest)
  end

  defp open_digest(instance, digest) do
    case Arca.InstallationClaims.admits(Prima.Actor.system(instance), digest) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :setup_closed}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc """
  The CYFR's setup token as its file holds it: `:open` while its current
  token is unspent, `:spent` once it is spent, `:none` with none
  (`Arca.InstallationClaims.state/1`).
  """
  @spec setup_state(Prima.Instance.t()) :: {:ok, :open | :spent | :none} | {:error, :unavailable}
  def setup_state(%Prima.Instance{} = instance) do
    case Arca.InstallationClaims.state(Prima.Actor.system(instance)) do
      {:ok, state} -> {:ok, state}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc """
  Make `token` the CYFR's current setup token, at once, or with `nil`
  leave it none (`Arca.InstallationClaims.put_current/2`): a token
  replaced admits nothing from the replacement's commit, and a sign-in
  that read it before then is refused in its transaction. The opening
  writes its description's token (`Cyfr.Instances.Owner`), and an operator
  a new one (`Cyfr.Instances.put_setup_token/2`). A token not spelled as
  one is refused naming no value.
  """
  @spec put_setup_token(Prima.Instance.t(), String.t() | nil) ::
          :ok | {:error, :invalid_token | :unavailable}
  def put_setup_token(%Prima.Instance{} = instance, token) do
    with {:ok, digest} <- put_digest(token) do
      case Arca.InstallationClaims.put_current(Prima.Actor.system(instance), digest) do
        :ok -> :ok
        {:error, _unwritten} -> {:error, :unavailable}
      end
    end
  end

  defp put_digest(nil), do: {:ok, nil}

  defp put_digest(token) do
    case setup_digest(token) do
      {:ok, digest} -> {:ok, digest}
      {:error, :setup_closed} -> {:error, :invalid_token}
    end
  end

  @doc """
  Make the active person `user`, whom this CYFR holds, its platform
  administrator under the setup token whose digest is `digest`, once
  (the module doc): in one transaction the token is spent, the mark
  written (a mark the person holds already stays) and their identifier
  allowed (`Arca.Users.set_platform_admin/4`), audited once it commits.
  Refusals: `:setup_closed` for a token that does not admit, `{:door,
  :denied}` for a person this CYFR no longer admits or a deny of their
  identifier, `:unavailable`.
  """
  @spec promote(Prima.Instance.t(), Users.user(), digest()) ::
          {:ok, Users.user()} | {:error, term()}
  def promote(%Prima.Instance{} = instance, %{id: user_id}, digest) when is_binary(digest) do
    with {:ok, identifier} <- identifier(instance, user_id),
         {:ok, user} <-
           Arca.Users.set_platform_admin(Prima.Actor.system(instance), user_id, true,
             by: {:setup, digest},
             also: &setup_allowed(instance, &1, identifier)
           )
           |> promoted() do
      Sanctum.Link.changed_all(instance)
      granted(instance, {:setup, digest}, user)
      :ok = Sanctum.Notify.people_changed(instance)
      {:ok, user}
    end
  end

  defp identifier(instance, user_id) do
    case Users.identifier(instance, user_id) do
      {:ok, identifier} -> {:ok, identifier}
      {:error, :not_found} -> {:error, {:door, :denied}}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp promoted({:ok, user}), do: {:ok, user}
  defp promoted({:error, :setup_closed}), do: {:error, :setup_closed}
  defp promoted({:error, {:door, _reason} = refused}), do: {:error, refused}

  defp promoted({:error, reason}) when reason in [:not_active, :not_found],
    do: {:error, {:door, :denied}}

  defp promoted({:error, _unwritten}), do: {:error, :unavailable}

  # The promoted person's identifier is allowed where no deny stands, as
  # setup allows a new person's; a deny of the person or the identifier
  # refuses the promotion.
  defp setup_allowed(instance, %{id: user_id} = user, identifier) do
    with {:ok, false} <- Sanctum.Door.Store.denied(instance, user_id, nil),
         {:ok, _entry} <-
           Sanctum.Door.Store.allow_unless_denied(instance, "identifier", identifier, user_id,
             note: "setup",
             label: user[:namespace]
           ) do
      :ok
    else
      {:ok, true} -> {:error, {:door, :denied}}
      {:error, :denied} -> {:error, {:door, :denied}}
      {:error, reason} -> {:error, reason}
    end
  end

  # ---- before the transaction ----------------------------------------------

  defp taken({:setup, digest}, account) when is_binary(digest), do: account(account)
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
  # once its signature is verified: the label of the person's allow, and
  # their namespace where it is free (the
  # mint decides). A lookup that fails admits them unnamed, and the sign-in
  # asks again later (`Sanctum.SignIn`).
  defp account_name(%{identifier: identifier}) do
    case Sanctum.Handle.name_of(identifier) do
      {:ok, %Prima.HandleAnswer{handle: name}} -> name
      {:error, _unnamed} -> nil
    end
  end

  defp admissible(instance, {:setup, digest}, _account, _name, _peer),
    do: open_digest(instance, digest)

  # A deny outranks the invitation, as it outranks every allow; the
  # invitation that admits no one starts nothing.
  defp admissible(instance, {:invitation, hash}, %{identifier: identifier}, _name, _peer) do
    case Sanctum.Door.Store.denied(instance, nil, identifier) do
      {:ok, false} -> Sanctum.Invitations.redeemable_hash(instance, hash)
      {:ok, true} -> {:error, {:door, :denied}}
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  defp admissible(instance, :open, %{identifier: identifier}, _name, _peer) do
    with {:ok, :allowed} <- Sanctum.Door.sign_in_identifier(instance, identifier), do: :ok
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
  # an invitation's own check before them.
  defp verify(instance, :open, _peer),
    do: [verify: fn -> Sanctum.Provisioning.personal_admissible(instance) end]

  defp verify(instance, {:invitation, hash}, _peer),
    do: [
      verify: fn ->
        with :ok <- Sanctum.Invitations.redeemable_hash(instance, hash),
             do: Sanctum.Provisioning.personal_admissible(instance)
      end
    ]

  # A setup mint spends its token in the guard (`Arca.Users.mint/3`'s
  # `setup:`), past the caps.
  defp verify(_instance, {:setup, digest}, _peer), do: [setup: digest]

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
             :ok <- admitted(instance, admission, account, name, {user_id, peer}),
             :ok <- installed(instance, admission, peer, athanor_id, user_id),
             do: last(also, person)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp last(nil, _person), do: :ok
  defp last(also, person) when is_function(also, 1), do: also.(person)

  # Every account a person comes in by is allowed by its identifier from
  # here on, where no deny stands, labelled with the account's name: setup's,
  # an invitation's (`Sanctum.Invitations.redeem_hash/4`) and the switch's,
  # so the switch turned off later puts out nobody who is in.
  defp admitted(instance, {:setup, _token}, account, name, {user_id, _peer}),
    do: allowed(instance, account, name, user_id, "setup")

  # The door is asked again inside the admission's transaction, the
  # switch with the rest, as the allow reads a deny: a switch turned off
  # before this commits refuses the newcomer its earlier read let in, and
  # one turned off after it finds them here and keeps them
  # (`Arca.Doors.switch_off/2`).
  defp admitted(instance, :open, %{identifier: identifier} = account, name, {user_id, _peer}) do
    case Sanctum.Door.admit_identifier(instance, identifier) do
      {:ok, :allowed} ->
        allowed(instance, account, name, user_id, "came in while anyone could join")

      {:error, :unavailable} ->
        {:error, :unavailable}

      {:error, reason} ->
        {:error, {:door, reason}}
    end
  end

  defp admitted(instance, {:invitation, hash}, %{identifier: identifier}, name, {user_id, peer}),
    do:
      Sanctum.Invitations.redeem_hash(
        instance,
        hash,
        %{user_id: user_id, identifier: identifier, label: name},
        peer
      )

  defp allowed(instance, %{identifier: identifier}, name, user_id, note) do
    case Sanctum.Door.Store.allow_unless_denied(instance, "identifier", identifier, user_id,
           note: note,
           label: name
         ) do
      {:ok, _entry} -> :ok
      {:error, :denied} -> {:error, {:door, :denied}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp athanor(instance, person) do
    case Sanctum.Provisioning.mint_personal(instance, person) do
      {:ok, %{id: athanor_id}} -> {:ok, athanor_id}
      {:error, reason} -> {:error, reason}
    end
  end

  # The installation the person came in through, on the device list from
  # the admission's commit: the first person's setup, through a
  # provisional peer, and an open admission through a joining one, while
  # the switch is on. An invitation's redemption writes its own
  # (`Sanctum.Invitations.redeem_hash/4`).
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

  defp installed(instance, :open, peer, _athanor_id, user_id),
    do: Sanctum.Invitations.installed(instance, peer, user_id)

  defp installed(_instance, _admission, _peer, _athanor_id, _user_id), do: :ok

  # ---- after the commit -----------------------------------------------------

  defp committed(instance, admission, person) do
    unlinked(instance, admission)
    granted(instance, admission, person)
    announced(instance, admission, person)
    filled(instance, person)
    :ok = Sanctum.Notify.people_changed(instance)

    case Users.get(instance, person.id) do
      {:ok, user} -> {:ok, %{person: user}}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # Setup ends the link's provisional reach: every peer not on the roster
  # is refused from this commit, and what it holds open is closed.
  defp unlinked(instance, {:setup, _token}), do: Sanctum.Link.changed_all(instance)

  # The installation an invitation came through stands from this commit,
  # and a peer joining by that invitation alone is ended.
  defp unlinked(instance, {:invitation, _hash}), do: Sanctum.Link.changed_all(instance)
  defp unlinked(_instance, :open), do: :ok

  # The widest grant in the system: audited each time setup writes it.
  defp granted(instance, {:setup, _digest}, %{id: user_id}) do
    :telemetry.execute([:cyfr, :sanctum, :tenancy, :platform_admin_bootstrap], %{count: 1}, %{
      instance: instance,
      user_id: user_id,
      admission: "setup"
    })
  end

  defp granted(_instance, _admission, _person), do: :ok

  # The thread an invitation seated the person in is told of its new
  # member.
  defp announced(instance, admission, person), do: seated(instance, admission, person)

  defp seated(instance, {:invitation, hash}, person),
    do: Sanctum.Invitations.announce(instance, hash, person.id)

  defp seated(_instance, _admission, _person), do: :ok

  defp filled(instance, person), do: Sanctum.Provisioning.after_sign_in(instance, person.id)
end
