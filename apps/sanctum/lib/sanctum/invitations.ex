# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Invitations do
  @moduledoc """
  Invitations to become a person at this CYFR (`Arca.Invitations`): who
  may issue and revoke one, what the invitation page shows of one, and
  the checks its redemption makes by the identifier of the account that
  redeems it, in the invitation admission's transaction for a new person
  (`Sanctum.Newcomer`, `{:invitation, hash}`) or in its own for a person
  this CYFR holds.

  ## Issuing

  An invitation is to this CYFR. The platform administrator issues one
  naming no thread. Anyone, the administrator included, issues one naming
  a shared thread they sit in while it is active: the invitation seats
  its newcomer there, which is the thread's people's act, and the
  administrator's capability is over the instance, never a seat. To a
  caller not seated there a thread answers as a missing one does; a pair
  takes none, since its two people were set when it opened. An invitation
  may offer its newcomer a name, which
  their invitation page fills in; it reserves nothing, and the newcomer
  may take another. The code is 32 random bytes, given to the issuer once
  as base64url without padding; only the lowercase hex SHA-256 of the
  bytes is stored. It expires seven days after it is issued.

  ## Revoking and listing

  The issuer, or the platform administrator, revokes an invitation that
  is still open. The administrator lists every invitation, anyone else the
  ones they issued; to anyone else another's invitation answers as a
  missing one does. Each shows its state (`pending`, `redeemed`, `revoked`
  or `expired`), its expiry, the name it offers when it offers one, and
  the thread it names when it names one, whose title only a viewer seated
  there reads.

  ## Redeeming

  An account redeems an invitation, by its identifier: the browser that
  brings the code hands this CYFR its hash (`code_hash/1`),
  which the request it signs holds, never the code.
  `redeemable_hash/3` is the check: the hash's invitation exists and is
  unexpired, unredeemed and unrevoked; its issuer is still an active
  person here (a door deny marks them denied) at the standing they issued
  it under, their `security_generation` still the one the invitation
  recorded (`Arca.Invitations`), so a denial, an allow or a declared
  restore since retires it and restored authority never redeems; one
  naming a thread needs the thread still active and the issuer still
  seated there, and one naming none needs the issuer still the platform
  administrator. Any failure is `:invitation_invalid`, one answer for all,
  so a code reveals nothing of why. A private invitation, bound to one
  installation of the CYFR app, admits through that installation alone:
  on the tunnel entry, by the peer whose key it holds
  (`Sanctum.ClientIp.peer/1`, the request's peer each check is handed).
  At a browser address, on this machine's own entry, or through another
  peer it is `:invitation_invalid` too and stays unspent, so its code is
  worth nothing without that device. `lookup/3` makes exactly that check
  for the invitation page from the code, and reads only.

  `redeem_hash/3` redeems it for a new person, in the admission's
  transaction (`Sanctum.Newcomer`), and `redeem_for/5` for a person this
  CYFR already knows, in a transaction of its own, which leaves one
  naming no thread unspent when the door admits that person already. Each marks the
  invitation redeemed by one conditional write that lands only while the
  row is open and unexpired, then writes, in that transaction, the seat
  the invitation names, under the thread's lock with its issuer's
  standing and seat read there once more (`issuer_seated/2`), the
  thread's people cap counted there too
  (`Sanctum.SharedThreads.seat_invited/5`), a private invitation's
  installation as an install row in the redeemer's athanor
  (`installed/2`), and the identifier's
  allow (`Sanctum.Door.Store.allow_unless_denied/5`), the row `door.allow`
  writes, added by the issuer, noting the invitation, labelled with the
  person's name here when they have one. A deny of the identifier, even
  one committed a moment before, refuses the allow, and a deny of the
  person or the identifier read again before the commit refuses it too:
  either rolls the redemption back with the invitation unspent and no
  seat, and the person is refused `{:door, :denied}`. Later sign-ins are
  admitted by that allow, which any later deny outranks.
  """

  alias Sanctum.{Context, SharedThreads}
  alias Sanctum.Tenancy.Users

  @lifetime_ms 7 * 24 * 60 * 60 * 1000
  @code_bytes 32

  @typedoc """
  An invitation as its issuer or the administrator sees it. A private
  invitation carries `app_code`, the code the installation it is bound to
  shows beside its request (`Sanctum.Link.code/1`).
  """
  @type view :: %{
          required(:id) => String.t(),
          required(:state) => String.t(),
          required(:issued_by) => String.t(),
          required(:expires_at) => DateTime.t(),
          optional(:thread_id) => String.t(),
          optional(:thread_title) => String.t(),
          optional(:name) => String.t(),
          optional(:app_code) => String.t()
        }

  @typedoc """
  What the invitation page shows: who invited, to which thread, until
  when, and the name it offers.
  """
  @type shown :: %{
          required(:inviter) => String.t(),
          required(:expires_at) => DateTime.t(),
          optional(:thread) => String.t(),
          optional(:name) => String.t()
        }

  @doc """
  Issue an invitation naming the shared thread `thread_id`, or none
  (`nil`), offering its newcomer `name`, or none (`nil`), a name by
  `Sanctum.Newcomer.name/1`, and, for a private invitation, bound to the
  one installation of the CYFR app whose `request` it names
  (`Sanctum.Link.request_key/1`), or none (`nil`): that installation
  reaches this server through the link until the invitation is redeemed
  or closes, and its redemption puts it on the redeemer's device list
  (`Arca.PairedClients.record_install/3`). Answers the invitation and its
  code, which is given once and never stored.
  """
  @spec create(Context.t(), String.t() | nil, String.t() | nil, String.t() | nil) ::
          {:ok, %{invitation: view(), code: String.t()}} | {:error, term()}
  def create(%Context{user_id: user_id} = ctx, thread_id, name \\ nil, request \\ nil)
      when is_binary(user_id) do
    with :ok <- offered(name),
         {:ok, tunnel_key} <- bound(request),
         :ok <- issuable(ctx, thread_id) do
      bytes = :crypto.strong_rand_bytes(@code_bytes)

      attrs = %{
        code_hash: Prima.Digest.sha256_hex(bytes),
        issued_by: user_id,
        lifetime_ms: @lifetime_ms,
        thread_id: thread_id,
        name: name,
        tunnel_key: tunnel_key
      }

      case Arca.Invitations.insert(server(ctx.instance), attrs) do
        {:ok, row} ->
          :ok = relinked(ctx.instance, row)
          {:ok, %{invitation: view(row, seats(ctx.instance, user_id)), code: encode(bytes)}}

        {:error, reason} ->
          {:error, unavailable(reason)}
      end
    end
  end

  # A private invitation puts its key on the link's roster while it is
  # open: making or revoking one is a standing change of that key, which
  # the link reads afresh at once, and a revoked one's connections end.
  defp relinked(instance, %{tunnel_key: <<_::256>> = key}),
    do: Sanctum.Link.changed(instance, [Base.encode16(key, case: :lower)])

  defp relinked(_instance, _invitation), do: :ok

  defp bound(nil), do: {:ok, nil}

  defp bound(request) do
    case Sanctum.Link.request_key(request) do
      {:ok, peer} -> {:ok, Base.decode16!(peer, case: :lower)}
      :error -> {:error, :install_request_invalid}
    end
  end

  @doc "Revoke the invitation `id`, as its issuer or the platform administrator."
  @spec revoke(Context.t(), String.t()) :: {:ok, view()} | {:error, term()}
  def revoke(%Context{user_id: user_id} = ctx, id) when is_binary(user_id) and is_binary(id) do
    with {:ok, _row} <- visible(ctx, id) do
      case Arca.Invitations.revoke(server(ctx.instance), id) do
        {:ok, row} ->
          :ok = relinked(ctx.instance, row)
          {:ok, view(row, seats(ctx.instance, user_id))}

        {:error, :redeemed} ->
          {:error,
           {:invalid_argument, "That invitation was used already, so it cannot be revoked"}}

        {:error, :not_found} ->
          {:error, {:not_found, "Invitation", id}}

        {:error, reason} ->
          {:error, unavailable(reason)}
      end
    end
  end

  @doc """
  The invitations the caller sees, newest first: every one for the
  platform administrator, the ones they issued for anyone else.
  """
  @spec list(Context.t()) :: {:ok, [view()]} | {:error, term()}
  def list(%Context{user_id: user_id} = ctx) when is_binary(user_id) do
    opts = if admin?(ctx), do: [], else: [issued_by: user_id]

    case Arca.Invitations.list(server(ctx.instance), opts) do
      {:ok, rows} ->
        seats = seats(ctx.instance, user_id)
        {:ok, Enum.map(rows, &view(&1, seats))}

      {:error, reason} ->
        {:error, unavailable(reason)}
    end
  end

  @doc """
  What the invitation page shows of the invitation `code` opens: who
  invited (their display name, else their handle, else "a member of this
  CYFR", never an address), the thread's title when it names one, its
  expiry, and the name it offers when it offers one; or
  `:invitation_invalid` under exactly the check redemption makes
  (`redeemable_hash/3`), through the tunnel peer `peer` the page came by
  or none. Reads only.
  """
  @spec lookup(Prima.Instance.t(), term(), Sanctum.ClientIp.peer() | nil) ::
          {:ok, shown()} | {:error, :invitation_invalid | :unavailable}
  def lookup(%Prima.Instance{} = instance, code, peer \\ nil) do
    with {:ok, code_hash} <- code_hash(code),
         {:ok, %{row: row, issuer: issuer, title: title}} <- standing(instance, code_hash, peer) do
      shown = %{inviter: inviter(issuer), expires_at: row.expires_at}
      shown = if is_binary(title), do: Map.put(shown, :thread, title), else: shown
      {:ok, if(is_binary(row.name), do: Map.put(shown, :name, row.name), else: shown)}
    end
  end

  @doc """
  Whether the invitation the code's hash (`code_hash/1`) names would admit
  an account now, through the tunnel peer `peer` the request came by or
  none (`nil`) (the module doc): `:ok`, `{:error, :invitation_invalid}`,
  or `{:error, :unavailable}` when the store cannot answer. A value that
  is no hash opens nothing. Reads only, so it runs as the invitation
  admission's `verify:`.
  """
  @spec redeemable_hash(Prima.Instance.t(), term(), Sanctum.ClientIp.peer() | nil) ::
          :ok | {:error, :invitation_invalid | :unavailable}
  def redeemable_hash(%Prima.Instance{} = instance, code_hash, peer \\ nil) do
    with :ok <- hash(code_hash), {:ok, _standing} <- standing(instance, code_hash, peer), do: :ok
  end

  @doc """
  Whether a private invitation bound to the tunnel key `key` (32 bytes)
  would admit an account through that key's installation now, as
  `redeemable_hash/3` reads one: `{:ok,
  true}` puts the key on the device list's roster until it is redeemed
  (`Sanctum.Link`), `{:ok, false}` does not, and `{:error, :unavailable}`
  is a store that cannot answer.
  """
  @spec redeemable_key(Prima.Instance.t(), binary()) :: {:ok, boolean()} | {:error, :unavailable}
  def redeemable_key(instance, <<_::256>> = key) do
    case Arca.Invitations.by_tunnel_key(server(instance), key) do
      {:ok, rows} ->
        peer = Base.encode16(key, case: :lower)
        {:ok, Enum.any?(rows, &match?({:ok, _standing}, standing(instance, &1.code_hash, peer)))}

      {:error, reason} ->
        {:error, unavailable(reason)}
    end
  end

  @doc """
  The hash an invitation is stored under, of the code `code` as it was
  given (unpadded base64url of its 32 bytes): the lowercase hex SHA-256 of
  those bytes. Anything else is `:invitation_invalid`, as an unknown code
  is.
  """
  @spec code_hash(term()) :: {:ok, String.t()} | {:error, :invitation_invalid}
  def code_hash(code) do
    case Prima.Identity.Encoding.unb64(code, @code_bytes) do
      {:ok, bytes} -> {:ok, Prima.Digest.sha256_hex(bytes)}
      _not_a_code -> invalid()
    end
  end

  @doc """
  Whether the invitation `code_hash` names is the private one made for the
  installation whose tunnel peer is `peer`: `:ok`, or `:link_refused` for
  any other code, an unknown one among them, in one answer, so it tells
  nothing of whether a code exists; `:unavailable` when the store does not
  answer. A sign-in through a peer on no install row asks it before
  anything is redeemed (`Sanctum.SignIn`).
  """
  @spec made_for(Prima.Instance.t(), String.t(), Sanctum.ClientIp.peer()) ::
          :ok | {:error, :link_refused | :unavailable}
  def made_for(instance, code_hash, peer) when is_binary(code_hash) and is_binary(peer) do
    case Arca.Invitations.by_code_hash(server(instance), code_hash) do
      {:ok, %{tunnel_key: <<_::256>> = key}} ->
        if Base.encode16(key, case: :lower) == peer, do: :ok, else: {:error, :link_refused}

      {:ok, _browser} ->
        {:error, :link_refused}

      {:error, :not_found} ->
        {:error, :link_refused}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  @doc """
  Redeem the invitation `code_hash` names for the person `user_id`, whom
  this CYFR already knows by their identifier, through the tunnel peer
  `peer` or none (the module doc): after `redeemable_hash/3` agreed, in
  one transaction, the conditional write
  `redeem/2` makes, then the seat, the allow and the deny read once more
  (the module doc). Answers the redeemed
  invitation. One closed meanwhile, or by another redemption first, is
  `:invitation_invalid`; a deny is `{:door, :denied}`; either writes
  nothing.

  An invitation naming no thread admits a person and seats no one, so a
  person the door already admits gains nothing by it: it is left unspent
  for the one it was meant for, and the answer is `{:ok, :unspent}`.

  `opts[:also]`, a function of no arguments, runs last in the
  redemption's transaction and answers `:ok` or `{:error, reason}`, which
  rolls the whole redemption back: a device's hello pairs the device
  there (`Sanctum.SignIn`), so a pairing refused leaves the invitation
  unspent and its installation unlisted.
  """
  @spec redeem_for(
          Prima.Instance.t(),
          term(),
          String.t(),
          Sanctum.ClientIp.peer() | nil,
          keyword()
        ) ::
          {:ok, map() | :unspent}
          | {:error, :invitation_invalid | {:door, :denied} | :unavailable | term()}
  def redeem_for(%Prima.Instance{} = instance, code_hash, user_id, peer \\ nil, opts \\ [])
      when is_binary(user_id) do
    also = Keyword.get(opts, :also) || fn -> :ok end

    with :ok <- redeemable_hash(instance, code_hash, peer),
         {:ok, person} <- known(instance, user_id),
         :spend <- spent_by(instance, code_hash, person) do
      case Arca.Invitations.redeem_for(server(instance), code_hash, user_id,
             also: fn row -> with :ok <- seat_and_allow(instance, row, person), do: also.() end
           ) do
        {:ok, row} ->
          # A private invitation's installation stands on the redeemer's
          # install row from this commit, which the link reads afresh.
          :ok = Sanctum.Link.changed(instance, [])
          joined(instance, row, user_id)
          {:ok, row}

        {:error, :not_found} ->
          invalid()

        {:error, reason} ->
          {:error, unavailable(reason)}
      end
    end
  end

  # Whether the redemption spends the invitation: one naming a thread
  # seats the person there; one naming none is left for whom it was meant
  # when the door admits the person already.
  defp spent_by(instance, code_hash, %{user_id: user_id}) do
    case Arca.Invitations.by_code_hash(server(instance), code_hash) do
      {:ok, %{thread_id: thread_id}} when is_binary(thread_id) ->
        :spend

      # A private invitation lists its installation, whoever redeems it.
      {:ok, %{tunnel_key: <<_::256>>}} ->
        :spend

      {:ok, _no_thread} ->
        case Sanctum.Door.admit_person(instance, %{id: user_id}) do
          {:ok, :allowed} -> {:ok, :unspent}
          {:error, :unavailable} -> {:error, :unavailable}
          {:error, _not_admitted} -> :spend
        end

      {:error, :not_found} ->
        invalid()

      {:error, reason} ->
        {:error, unavailable(reason)}
    end
  end

  @typedoc "Who an existing identity's redemption admits: their id, identifier and name here."
  @type redeemer :: %{
          required(:user_id) => String.t(),
          required(:identifier) => String.t(),
          required(:label) => String.t() | nil
        }

  @doc """
  Redeem the invitation `code_hash` names for `person`, a remote person
  the admission is making, in the admission's transaction after
  `redeemable_hash/3` agreed (the module doc): the conditional write,
  then the seat, the allow and the deny read once more. Answers `:ok`;
  one closed meanwhile is `:invitation_invalid` and a deny `{:door,
  :denied}`, each rolling the admission back.
  """
  @spec redeem_hash(Prima.Instance.t(), String.t(), redeemer()) :: :ok | {:error, term()}
  def redeem_hash(instance, code_hash, %{user_id: user_id} = person) when is_binary(code_hash) do
    case Arca.Invitations.redeem(server(instance), code_hash, user_id) do
      {:ok, row} -> seat_and_allow(instance, row, person)
      {:error, :not_found} -> invalid()
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Tell the thread the invitation `code_hash` names of the person `user_id`
  it seated there, once the redemption committed. One naming no thread,
  or one that cannot be read, tells no one.
  """
  @spec announce(Prima.Instance.t(), String.t(), String.t()) :: :ok
  def announce(instance, code_hash, user_id) when is_binary(code_hash) and is_binary(user_id) do
    case Arca.Invitations.by_code_hash(server(instance), code_hash) do
      {:ok, row} -> joined(instance, row, user_id)
      {:error, _unread} -> :ok
    end
  end

  defp joined(instance, %{thread_id: thread_id}, _user_id) when is_binary(thread_id),
    do: SharedThreads.joined(instance, thread_id)

  defp joined(_instance, _invitation, _user_id), do: :ok

  # What a redemption by an existing identity writes in its transaction,
  # after the invitation's conditional write (the module doc): the seat
  # the invitation names, when it names one, then the identifier's allow,
  # then the door's deny read once more.
  defp seat_and_allow(instance, invitation, %{user_id: user_id, identifier: identifier} = person) do
    with :ok <- invited_seat(instance, invitation, user_id),
         :ok <- installed(instance, invitation, user_id),
         :ok <- allowed(instance, invitation, person) do
      case Sanctum.Door.Store.denied(instance, user_id, identifier) do
        {:ok, false} -> :ok
        {:ok, true} -> {:error, {:door, :denied}}
        {:error, :unavailable} -> {:error, :unavailable}
      end
    end
  end

  @doc """
  Whether the issuer of `invitation`, which names a shared thread, is
  still an active person at the standing they issued it under, seated
  there while it is active: asked again under the thread's lock by the
  seat it makes (`Sanctum.SharedThreads.seat_invited/5`), which a leave
  and a deny of the issuer take too, so the seat and a removal of the
  issuer decide in one order. `:invitation_invalid` otherwise.
  """
  @spec issuer_seated(Prima.Instance.t(), map()) ::
          :ok | {:error, :invitation_invalid | :unavailable}
  def issuer_seated(instance, %{issued_by: issuer, thread_id: thread_id} = invitation)
      when is_binary(thread_id) do
    with {:ok, _user} <- issuer(instance, invitation),
         {:ok, _thread} <- seated(instance, issuer, thread_id),
         do: :ok
  end

  # A private invitation's installation, on the redeemer's device list in
  # their athanor, in the redemption's transaction: an installation
  # already listed or removed here refuses the redemption, which writes
  # nothing.
  defp installed(instance, %{tunnel_key: <<_::256>> = key}, user_id) do
    with {:ok, %{id: athanor_id}} <-
           Arca.Athanors.get_by_owner(Prima.Actor.system(instance), user_id),
         {:ok, _row} <-
           Arca.PairedClients.record_install(Prima.Actor.in_athanor(instance, athanor_id), %{
             user_id: user_id,
             tunnel_key: key
           }) do
      :ok
    else
      {:error, :removed} -> {:error, :install_removed}
      {:error, :conflict} -> {:error, :install_listed}
      {:error, :not_found} -> {:error, :not_standing}
      {:error, :database_error} -> {:error, :unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp installed(_instance, _invitation, _user_id), do: :ok

  @doc """
  The seat the invitation `invitation` names for the person `user_id`,
  when it names a thread, in the caller's transaction: a row of the
  thread's people, under the thread's lock, its issuer read there once
  more (`issuer_seated/2`). A person seated there already keeps the seat
  they hold. An invitation naming no thread seats no one.
  """
  @spec invited_seat(Prima.Instance.t(), map(), String.t()) :: :ok | {:error, term()}
  def invited_seat(_instance, %{thread_id: nil}, _user_id), do: :ok

  def invited_seat(instance, %{thread_id: thread_id, issued_by: issuer} = invitation, user_id) do
    case SharedThreads.seat_invited(instance, thread_id, user_id, issuer, fn ->
           issuer_seated(instance, invitation)
         end) do
      :ok -> :ok
      {:error, reason} when reason in [:not_found, :archived, :not_member, :pair] -> invalid()
      {:error, reason} -> {:error, reason}
    end
  end

  # ---- issuing ---------------------------------------------------------------

  defp offered(nil), do: :ok
  defp offered(name), do: Sanctum.Newcomer.name(name)

  @doc """
  Whether the context person may issue an invitation naming the shared
  thread `thread_id`, or none (`nil`), the check `create/4` makes (the
  module doc's Issuing): `:ok`, or the refusal `create/4` answers. A page
  that shows this CYFR's link to send with a private invitation shows it
  only where this answers `:ok`, since the link carries its pre-shared key.
  """
  @spec issuable(Context.t(), String.t() | nil) :: :ok | {:error, term()}
  def issuable(ctx, nil) do
    if admin?(ctx), do: :ok, else: {:error, :platform_admin_required}
  end

  def issuable(%Context{user_id: user_id, instance: instance}, thread_id)
      when is_binary(thread_id) do
    case SharedThreads.get(instance, user_id, thread_id) do
      {:ok, %{kind: "pair"}} -> {:error, {:shared_thread, :pair}}
      {:ok, %{status: "active"}} -> :ok
      {:ok, %{}} -> {:error, {:shared_thread, :archived}}
      {:error, reason} -> {:error, reason}
    end
  end

  def issuable(_ctx, _thread_id),
    do: {:error, {:invalid_argument, "thread_id names a shared thread by its id"}}

  # ---- revoking and listing --------------------------------------------------

  # The invitation, for its issuer or the administrator; to anyone else it
  # answers as a missing one does.
  defp visible(%Context{user_id: user_id} = ctx, id) do
    case Arca.Invitations.get(server(ctx.instance), id) do
      {:ok, %{issued_by: ^user_id} = row} ->
        {:ok, row}

      {:ok, row} ->
        if admin?(ctx), do: {:ok, row}, else: {:error, {:not_found, "Invitation", id}}

      {:error, :not_found} ->
        {:error, {:not_found, "Invitation", id}}

      {:error, reason} ->
        {:error, unavailable(reason)}
    end
  end

  # The threads the viewer sits in, by id with their titles, which their
  # invitations may show. An unanswered read shows none.
  defp seats(instance, user_id) do
    case SharedThreads.list(instance, user_id) do
      {:ok, threads} -> Map.new(threads, &{&1.id, &1.title})
      {:error, _unanswered} -> %{}
    end
  end

  defp view(row, seats) do
    %{
      id: row.id,
      state: state(row, DateTime.utc_now()),
      issued_by: row.issued_by,
      expires_at: row.expires_at
    }
    |> offered(row.name)
    |> titled(row.thread_id, seats)
    |> bound_to(row.tunnel_key)
  end

  defp bound_to(view, <<_::256>> = key),
    do: Map.put(view, :app_code, Sanctum.Link.code(Base.encode16(key, case: :lower)).code)

  defp bound_to(view, _none), do: view

  defp offered(view, name) when is_binary(name), do: Map.put(view, :name, name)
  defp offered(view, _none), do: view

  defp titled(view, nil, _seats), do: view

  defp titled(view, thread_id, seats) do
    view = Map.put(view, :thread_id, thread_id)

    case Map.get(seats, thread_id) do
      title when is_binary(title) -> Map.put(view, :thread_title, title)
      _unseated -> view
    end
  end

  defp state(%{redeemed_at: %DateTime{}}, _now), do: "redeemed"
  defp state(%{revoked_at: %DateTime{}}, _now), do: "revoked"

  defp state(%{expires_at: expires_at}, now) do
    if DateTime.compare(expires_at, now) == :gt, do: "pending", else: "expired"
  end

  # ---- redeeming -------------------------------------------------------------

  # The invitation, its issuer and the title of the thread it names, when
  # every check of the module doc holds.
  defp standing(instance, code_hash, peer) do
    with {:ok, row} <- invitation(instance, code_hash),
         :ok <- open(row),
         :ok <- entered(row, peer),
         {:ok, issuer} <- issuer(instance, row),
         {:ok, title} <- named_place(instance, row) do
      {:ok, %{row: row, issuer: issuer, title: title}}
    end
  end

  # A private invitation admits through its installation alone: on the
  # tunnel entry, by the peer whose key it holds. At a browser address, on
  # this machine's own entry or through another peer it is no invitation.
  defp entered(%{tunnel_key: <<_::256>> = key}, peer) do
    if peer == Base.encode16(key, case: :lower), do: :ok, else: invalid()
  end

  defp entered(_invitation, _peer), do: :ok

  # A hash `code_hash/1` answers: 64 lowercase hex digits.
  defp hash(value) when is_binary(value) and byte_size(value) == 64 do
    if value =~ ~r/\A[0-9a-f]{64}\z/, do: :ok, else: invalid()
  end

  defp hash(_value), do: invalid()

  # The person a redemption admits, as this CYFR knows them: their
  # identifier, and their name here for the allow's label.
  defp known(instance, user_id) do
    with {:ok, %{identifier: identifier}} when is_binary(identifier) <-
           Arca.PersonIdentities.get(server(instance), user_id),
         {:ok, user} <- Users.get(instance, user_id) do
      label = if is_binary(user[:namespace]) and user[:namespace] != "", do: user.namespace
      {:ok, %{user_id: user_id, identifier: identifier, label: label}}
    else
      {:ok, _no_identifier} -> invalid()
      {:error, :not_found} -> invalid()
      {:error, reason} -> {:error, unavailable(reason)}
    end
  end

  defp allowed(instance, %{id: id, issued_by: issuer}, %{identifier: identifier, label: label}) do
    case Sanctum.Door.Store.allow_unless_denied(instance, "identifier", identifier, issuer,
           note: "invitation " <> id,
           label: label
         ) do
      {:ok, _entry} -> :ok
      {:error, :denied} -> {:error, {:door, :denied}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp invitation(instance, code_hash) do
    case Arca.Invitations.by_code_hash(server(instance), code_hash) do
      {:ok, row} -> {:ok, row}
      {:error, :not_found} -> invalid()
      {:error, reason} -> {:error, unavailable(reason)}
    end
  end

  defp open(row), do: if(state(row, DateTime.utc_now()) == "pending", do: :ok, else: invalid())

  # The issuer, still an active person here at the generation the
  # invitation recorded: any change of their standing since raised it.
  defp issuer(instance, %{issued_by: user_id, issuer_generation: generation}) do
    case Users.get(instance, user_id) do
      {:ok, %{status: "active", security_generation: ^generation} = user} -> {:ok, user}
      {:ok, _moved} -> invalid()
      {:error, :not_found} -> invalid()
      {:error, reason} -> {:error, unavailable(reason)}
    end
  end

  # One naming no thread needs its issuer still the administrator; one
  # naming a thread needs the thread still active and its issuer still
  # seated there. Answers the thread's title, or none.
  defp named_place(instance, %{thread_id: nil, issued_by: issuer}) do
    case Users.get(instance, issuer) do
      {:ok, user} ->
        if Sanctum.Tenancy.platform_admin?(instance, user), do: {:ok, nil}, else: invalid()

      {:error, :not_found} ->
        invalid()

      {:error, reason} ->
        {:error, unavailable(reason)}
    end
  end

  defp named_place(instance, %{thread_id: thread_id, issued_by: issuer}) do
    with {:ok, thread} <- seated(instance, issuer, thread_id), do: {:ok, thread.title}
  end

  # The open thread the invitation names, read through its issuer's
  # active seat in one statement, before anyone else sits there: the one
  # thread and the one issuer it names (`Sanctum.SharedThreads.get/3`).
  defp seated(instance, issuer, thread_id) do
    case SharedThreads.get(instance, issuer, thread_id) do
      {:ok, %{status: "active"} = thread} -> {:ok, thread}
      {:ok, _closed} -> invalid()
      {:error, {:not_found, _kind, _id}} -> invalid()
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # A name a person reads: never an address.
  defp inviter(%{display_name: name}) when is_binary(name) and name != "", do: name
  defp inviter(%{namespace: handle}) when is_binary(handle) and handle != "", do: "@" <> handle
  defp inviter(_issuer), do: "someone on this CYFR"

  # ---- shared ----------------------------------------------------------------

  defp admin?(%Context{platform_admin: admin}), do: admin == true

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)

  defp invalid, do: {:error, :invitation_invalid}

  defp unavailable(:database_error), do: :unavailable
  defp unavailable(reason), do: reason

  defp server(instance), do: Prima.Actor.system(instance)
end
