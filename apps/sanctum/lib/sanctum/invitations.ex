# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Invitations do
  @moduledoc """
  Invitations to become a person at this CYFR (`Arca.Invitations`): who
  may issue and revoke one, the links it travels as, what the invitation
  page shows of one, and the checks its redemption makes by the account
  that redeems it, in the invitation admission's transaction for a new
  person (`Sanctum.Newcomer`, `{:invitation, hash}`) or in its own for a
  person this CYFR holds.

  ## Issuing

  An invitation is to this CYFR. The platform administrator issues one
  naming no thread. Anyone, the administrator included, issues one naming
  a shared thread they sit in while it is active: the invitation seats
  its newcomer there, which is the thread's people's act, and the
  administrator's capability is over the instance, never a seat. To a
  caller not seated there a thread answers as a missing one does; a pair
  takes none, since its two people were set when it opened. An invitation
  may name the one person it is for, by their @name (Redeeming); a name
  nobody holds yet may be named, and reserves nothing. The code is 32
  random bytes, given to the issuer once as base64url without padding;
  only the lowercase hex SHA-256 of the bytes is stored. It expires seven
  days after it is issued.

  `create/3` is the one function that makes an invitation, for every
  caller, and answers its links with its code, given once (`t:issued/0`),
  and `unheld` where the registry answers that nobody holds the name it
  names yet, so the inviter asks them to get it first:
  this CYFR's link with `/invite#<code>` (`Sanctum.Link.link/1`), which
  the CYFR app opens, while the link service is connected, and its
  browser address with `/invite#<code>`, which a browser opens, when it
  has one. The code is one: whichever opens it first spends it. With
  neither, the private address names this computer alone (`local_only`);
  while the link is on and not connected and there is no browser address,
  no invitation is made (`:link_unavailable`), since its link would open
  nowhere.

  ## Revoking and listing

  The issuer, or the platform administrator, revokes an invitation that
  is still open. The administrator lists every invitation, anyone else the
  ones they issued; to anyone else another's invitation answers as a
  missing one does. Each shows its state (`pending`, `redeemed`, `revoked`
  or `expired`), its expiry, the name of whom it is for when it names
  one, and the thread it names when it names one, whose title only a
  viewer seated there reads. An open invitation bound to an app's request
  before invitations were one link is revoked at an opening
  (`retire_bound/1`) and listed as revoked.

  ## Redeeming

  An account redeems an invitation, by its identifier: the browser or the
  app that brings the code hands this CYFR its hash (`code_hash/1`),
  which the request it signs holds, never the code.
  `redeemable_hash/2` is the check: the hash's invitation exists and is
  unexpired, unredeemed and unrevoked; its issuer is still an active
  person here (a door deny marks them denied) at the standing they issued
  it under, their `security_generation` still the one the invitation
  recorded (`Arca.Invitations`), so a denial, an allow or a declared
  restore since retires it and restored authority never redeems; one
  naming a thread needs the thread still active and the issuer still
  seated there, and one naming none needs the issuer still the platform
  administrator. Any failure is `:invitation_invalid`, one answer for all,
  so a code reveals nothing of why. `lookup/2` makes exactly that check
  for the invitation page from the code, and reads only. `open?/1` asks
  whether any invitation would admit now, which a tunnel peer's reach
  reads (`Sanctum.Link`).

  An invitation that names a person binds them (`named/3`): before
  anything is redeemed, outside any transaction, and only for one that
  can still be spent, this CYFR asks its own registry for that name
  afresh (`Sanctum.Handle.holder/2`), within a bound of 60 lookups a
  minute for the CYFR that only a bearer of an unspent named code spends,
  and takes the answer only where it
  names exactly the account that signed, its identifier and its directory
  both. Another account, no one holding the name, an answer that did not
  come in time or one that does not read refuse in words that say which
  (`{:invitation_for, name, why}`), with the invitation unspent, and no
  other way in is tried in its place. One naming no one admits whoever
  redeems it first. The registry is trusted for names here as it is when
  an administrator allows someone by name.

  `redeem_hash/4` redeems it for a new person, in the admission's
  transaction (`Sanctum.Newcomer`), and `redeem_for/5` for a person this
  CYFR already knows, in a transaction of its own, which leaves one
  naming no thread unspent when the door admits that person already and
  no installation comes with it. Each marks the invitation redeemed by
  one conditional write that lands only while the row is open and
  unexpired, so of two who race one gets in and the other reads that the
  link was used; then writes, in that transaction, the seat the
  invitation names, under the thread's lock with its issuer's standing
  and seat read there once more (`issuer_seated/2`), the thread's people
  cap counted there too (`Sanctum.SharedThreads.seat_invited/5`); the
  installation of the CYFR app the answer came through, when it came
  through a tunnel peer that stands on no install row, as an install row
  in the redeemer's athanor (`installed/3`), so that app stands on the
  link from the commit; and the identifier's allow
  (`Sanctum.Door.Store.allow_unless_denied/5`), the row `door.allow`
  writes, added by the issuer, noting the invitation, labelled with the
  person's name here when they have one. A browser at a browser address
  spends the same code and installs nothing. A deny of the identifier,
  even one committed a moment before, refuses the allow, and a deny of
  the person or the identifier read again before the commit refuses it
  too: either rolls the redemption back with the invitation unspent and
  no seat, and the person is refused `{:door, :denied}`. Later sign-ins
  are admitted by that allow, which any later deny outranks. Each
  redemption and revocation, once it commits, has the link read every
  connected peer again (`Sanctum.Link.changed_all/1`): the redeemer's
  installation stands, and a peer that was joining while no other
  invitation is open is ended.
  """

  alias Sanctum.{Context, SharedThreads}
  alias Sanctum.Tenancy.Users

  @lifetime_ms 7 * 24 * 60 * 60 * 1000
  @code_bytes 32

  # How many open invitations `open?/1` reads a page, the latest to expire
  # first, until one admits or none is left.
  @open_page 64

  # Registry lookups a named redemption makes, per CYFR, in a minute
  # (`named/3`): each asks the registry once, outside any transaction. The
  # names looked up only to be said have a bound of their own (`names?/1`),
  # so that strangers refused at the door never spend a named invitee's.
  @lookups 60
  @names 60

  # How long Create link waits on the registry to say nobody holds the
  # name it binds before it shows the link without that note.
  @unheld_ms 2_000

  @typedoc """
  An invitation as its issuer or the administrator sees it: `name` is
  whom it is for.
  """
  @type view :: %{
          required(:id) => String.t(),
          required(:state) => String.t(),
          required(:issued_by) => String.t(),
          required(:expires_at) => DateTime.t(),
          required(:made_at) => DateTime.t(),
          optional(:used_by) => String.t(),
          optional(:used_at) => DateTime.t(),
          optional(:thread_id) => String.t(),
          optional(:thread_title) => String.t(),
          optional(:name) => String.t()
        }

  @typedoc """
  What `create/3` answers: the invitation, its code, given once, and its
  links (the module doc's Issuing). `link` is the one to send: the app's
  when the link is connected, else the browser's, else the private
  address's, which `local_only` marks. `browser_link` is the browser's
  beside an app's `link`.
  """
  @type issued :: %{
          required(:invitation) => view(),
          required(:code) => String.t(),
          required(:link) => String.t(),
          optional(:browser_link) => String.t(),
          optional(:local_only) => true,
          optional(:unheld) => true
        }

  @typedoc """
  What the invitation page shows: who invited, to which thread, until
  when, and whom it is for.
  """
  @type shown :: %{
          required(:inviter) => String.t(),
          required(:expires_at) => DateTime.t(),
          optional(:thread) => String.t(),
          optional(:name) => String.t()
        }

  @typedoc """
  Why a named invitation refused the account that signed (`named/3`):
  another account holds the name, no one does, the registry did not
  answer in time, its answer did not read, or this CYFR asked it as often
  as it may this minute.
  """
  @type unnamed ::
          {:invitation_for, String.t(),
           {:another, String.t() | nil} | :unheld | :unchecked | :malformed | :busy}

  @doc """
  Issue an invitation naming the shared thread `thread_id`, or none
  (`nil`), for the person whose @name is `name`, or anyone (`nil`), a name
  by `Sanctum.Newcomer.name/1` with or without its `@` (the module doc's
  Issuing). Answers the invitation, its code, given once and never
  stored, and its links (`t:issued/0`).
  """
  @spec create(Context.t(), String.t() | nil, String.t() | nil) ::
          {:ok, issued()} | {:error, term()}
  def create(%Context{user_id: user_id} = ctx, thread_id, name \\ nil)
      when is_binary(user_id) do
    name = name && String.trim_leading(name, "@")

    with :ok <- offered(name),
         :ok <- not_blocked(ctx.instance, name),
         :ok <- issuable(ctx, thread_id),
         {:ok, links} <- links(ctx.instance) do
      bytes = :crypto.strong_rand_bytes(@code_bytes)

      attrs = %{
        code_hash: Prima.Digest.sha256_hex(bytes),
        issued_by: user_id,
        lifetime_ms: @lifetime_ms,
        thread_id: thread_id,
        name: name
      }

      case Arca.Invitations.insert(server(ctx.instance), attrs) do
        {:ok, row} ->
          :ok = Sanctum.Link.opened(ctx.instance)
          :ok = Sanctum.Notify.people_changed(ctx.instance)
          code = encode(bytes)

          {:ok,
           links
           |> Map.new(fn {key, origin} -> {key, origin <> "/invite#" <> code} end)
           |> Map.merge(%{invitation: view(row, seats(ctx.instance, user_id), %{}), code: code})
           |> local(links)
           |> unheld(ctx.instance, name)}

        {:error, reason} ->
          {:error, unavailable(reason)}
      end
    end
  end

  # An invitation for an @name that is blocked would admit nobody while the
  # block stands, so it is not made: the person here by that name who is
  # blocked, or a block written by that @name.
  defp not_blocked(_instance, nil), do: :ok

  defp not_blocked(instance, name) do
    with {:ok, by_person} <- blocked_person(instance, name),
         {:ok, by_name} <- blocked_name(instance, name) do
      if by_person or by_name,
        do:
          {:error,
           {:invalid_argument, "@#{name} is blocked here. Unblock them first, then invite them."}},
        else: :ok
    else
      # Unread, no invitation is made: one that may name a blocked @name
      # waits for a read that answers.
      :unread ->
        refusal = Sanctum.Refusals.classify({:unavailable, "The blocks"})

        {:error,
         %{
           refusal
           | message:
               "CYFR could not check whether @#{name} is blocked just now, so no link was " <>
                 "made. Try again in a moment."
         }}
    end
  end

  defp blocked_person(instance, name) do
    case Users.get_by_namespace(instance, name) do
      {:ok, %{status: "denied"}} ->
        {:ok, true}

      {:ok, person} ->
        case Sanctum.Door.admit_person(instance, person) do
          {:error, :denied} -> {:ok, true}
          {:error, :unavailable} -> :unread
          _admitted_or_not -> {:ok, false}
        end

      {:error, :not_found} ->
        {:ok, false}

      {:error, _unread} ->
        :unread
    end
  end

  defp blocked_name(instance, name) do
    case Sanctum.Door.Store.list(instance) do
      {:ok, entries} -> {:ok, Enum.any?(entries, &match?(%{effect: "deny", label: ^name}, &1))}
      {:error, _unread} -> :unread
    end
  end

  # The origins an invitation's links open at (the module doc's Issuing):
  # `link` the one to send, `browser_link` a browser's beside an app's.
  defp links(instance) do
    case {Sanctum.Link.link(instance), Sanctum.browser_address(instance)} do
      {app, nil} when is_binary(app) -> {:ok, %{link: app}}
      {app, browser} when is_binary(app) -> {:ok, %{link: app, browser_link: browser}}
      {nil, browser} when is_binary(browser) -> {:ok, %{link: browser}}
      {nil, nil} -> private(instance)
    end
  end

  defp private(instance) do
    case {Sanctum.Link.on?(), Sanctum.private_address(instance)} do
      {false, private} when is_binary(private) -> {:ok, %{private: private}}
      _off_or_none -> {:error, :link_unavailable}
    end
  end

  defp local(issued, %{private: _private}) do
    issued |> Map.delete(:private) |> Map.put(:link, issued.private) |> Map.put(:local_only, true)
  end

  defp local(issued, _links), do: issued

  # The inviter is told where the registry answers that nobody holds the
  # name yet: the person gets it first. A registry that does not answer
  # within two seconds, or the bound spent, says nothing and stops nothing.
  defp unheld(issued, _instance, nil), do: issued

  defp unheld(issued, instance, name) do
    if names?(instance) and Sanctum.Handle.holder(name, @unheld_ms) == {:error, :not_found},
      do: Map.put(issued, :unheld, true),
      else: issued
  end

  @doc """
  Revoke the invitation `id`, as its issuer or the platform administrator.
  Once it commits the link reads every connected peer again: one that was
  joining by it alone is ended (`Sanctum.Link.changed_all/1`).
  """
  @spec revoke(Context.t(), String.t()) :: {:ok, view()} | {:error, term()}
  def revoke(%Context{user_id: user_id} = ctx, id) when is_binary(user_id) and is_binary(id) do
    with {:ok, _row} <- visible(ctx, id) do
      case Arca.Invitations.revoke(server(ctx.instance), id) do
        {:ok, row} ->
          :ok = Sanctum.Link.changed_all(ctx.instance)
          :ok = Sanctum.Notify.people_changed(ctx.instance)
          thread_told(ctx.instance, row)
          {:ok, view(row, seats(ctx.instance, user_id), %{})}

        {:error, :redeemed} ->
          {:error,
           {:invalid_argument, "That invitation was used meanwhile, so it was not cancelled"}}

        {:error, :not_found} ->
          {:error, {:not_found, "Invitation", id}}

        {:error, reason} ->
          {:error, unavailable(reason)}
      end
    end
  end

  @doc """
  Revoke every open invitation for the @name `name`, whoever issued it:
  what a block of that name takes with it (`Sanctum.Providers.Door`).
  Answers how many went, or `{:error, :unavailable}`.
  """
  @spec revoke_named(Prima.Instance.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, :unavailable}
  def revoke_named(%Prima.Instance{} = instance, name) when is_binary(name) do
    case Arca.Invitations.revoke_named(server(instance), name) do
      {:ok, []} ->
        {:ok, 0}

      {:ok, revoked} ->
        :ok = Sanctum.Link.changed_all(instance)

        for thread_id <- revoked |> Enum.map(&elem(&1, 1)) |> Enum.uniq(),
            do: thread_told(instance, %{thread_id: thread_id})

        {:ok, length(revoked)}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  @doc """
  An opening's step before it admits anyone: every open invitation bound
  to an app's request before invitations were one link is revoked
  (`Arca.Invitations.revoke_bound/1`), and listed so, and every invited
  row an older add left in a shared thread, which seats nobody, is
  removed (`Arca.SharedThreadMembers.retire_invited/1`): whoever added
  somebody adds them again, which makes the link. Answers the ids
  revoked, or `{:error, :unavailable}` when the store cannot answer.
  """
  @spec retire_bound(Prima.Instance.t()) :: {:ok, [String.t()]} | {:error, :unavailable}
  def retire_bound(%Prima.Instance{} = instance) do
    with {:ok, ids} <- Arca.Invitations.revoke_bound(server(instance)),
         {:ok, _removed} <- Arca.SharedThreadMembers.retire_invited(server(instance)) do
      {:ok, ids}
    else
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc """
  The invitations the caller sees, newest first: every one for the
  platform administrator, the ones they issued for anyone else.
  """
  @spec list(Context.t()) :: {:ok, [view()]} | {:error, term()}
  def list(%Context{user_id: user_id} = ctx, opts \\ []) when is_binary(user_id) do
    opts =
      if(admin?(ctx), do: [], else: [issued_by: user_id]) ++
        Keyword.take(opts, [:pending])

    case Arca.Invitations.list(server(ctx.instance), opts) do
      {:ok, rows} ->
        seats = seats(ctx.instance, user_id)
        # Who used each is read once for all of them.
        names =
          Users.public_names(ctx.instance, for(%{redeemed_by: by} <- rows, is_binary(by), do: by))

        {:ok, Enum.map(rows, &view(&1, seats, names))}

      {:error, reason} ->
        {:error, unavailable(reason)}
    end
  end

  @doc """
  What the invitation page shows of the invitation `code` opens: who
  invited (`Sanctum.Tenancy.Users.public_name/2`, never an address), the
  thread's title when it names one, its expiry, and whom it is for when
  it names someone; or `:invitation_invalid` under exactly the check
  redemption makes (`redeemable_hash/2`). Reads only.
  """
  @spec lookup(Prima.Instance.t(), term()) ::
          {:ok, shown()} | {:error, :invitation_invalid | :unavailable}
  def lookup(%Prima.Instance{} = instance, code) do
    with {:ok, code_hash} <- code_hash(code),
         {:ok, %{row: row, issuer: issuer, title: title}} <- standing(instance, code_hash) do
      shown = %{inviter: Users.public_name(instance, issuer), expires_at: row.expires_at}
      shown = if is_binary(title), do: Map.put(shown, :thread, title), else: shown
      {:ok, if(is_binary(row.name), do: Map.put(shown, :name, row.name), else: shown)}
    end
  end

  @doc """
  Whether the invitation the code's hash (`code_hash/1`) names would admit
  an account now (the module doc): `:ok`, `{:error, :invitation_invalid}`,
  or `{:error, :unavailable}` when the store cannot answer. A value that
  is no hash opens nothing. Reads only, so it runs as the invitation
  admission's `verify:`.
  """
  @spec redeemable_hash(Prima.Instance.t(), term()) ::
          :ok | {:error, :invitation_invalid | :unavailable}
  def redeemable_hash(%Prima.Instance{} = instance, code_hash) do
    with :ok <- hash(code_hash), {:ok, _standing} <- standing(instance, code_hash), do: :ok
  end

  @doc """
  Whether some invitation would admit an account now, as
  `redeemable_hash/2` reads one: `{:ok, true}` keeps this CYFR open to
  joining through its link (`Sanctum.Link`), `{:ok, false}` does not,
  and `{:error, :unavailable}` is a store that cannot answer. It reads
  the open invitations a page at a time, those that expire last first,
  until one admits or none is left.
  """
  @spec open?(Prima.Instance.t()) :: {:ok, boolean()} | {:error, :unavailable}
  def open?(%Prima.Instance{} = instance), do: open_after(instance, nil)

  defp open_after(instance, cursor) do
    case Arca.Invitations.open(server(instance), @open_page, cursor) do
      {:ok, []} -> {:ok, false}
      {:ok, rows} -> admitting(instance, rows, rows)
      {:error, reason} -> {:error, unavailable(reason)}
    end
  end

  # The first open invitation that admits answers; a store that does not
  # answer for one answers for all; a page with none reads the next.
  defp admitting(instance, [], page) do
    last = List.last(page)

    if length(page) < @open_page,
      do: {:ok, false},
      else: open_after(instance, {last.expires_at, last.id})
  end

  defp admitting(instance, [row | rows], page) do
    case checked(instance, row) do
      {:ok, _standing} -> {:ok, true}
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _invalid} -> admitting(instance, rows, page)
    end
  end

  @doc """
  Whether the account that signed, by its identifier and the directory
  its head names, is the one the invitation `code_hash` names, asked of
  the registry afresh (the module doc's Redeeming): `:ok` for one naming
  no one or naming exactly that account, and for one that can no longer
  be spent, which the redemption answers for itself, so a spent one's
  lost answer is finished without the registry; `{:error, t:unnamed/0}`
  otherwise, `:invitation_invalid` for a hash that names no invitation and
  `:unavailable` for a store that does not answer. Writes nothing; asked
  before any transaction.
  """
  @spec named(Prima.Instance.t(), String.t(), %{
          required(:identifier) => String.t(),
          required(:directory_url) => String.t(),
          optional(atom()) => term()
        }) :: :ok | {:error, unnamed() | :invitation_invalid | :unavailable}
  def named(%Prima.Instance{} = instance, code_hash, %{
        identifier: identifier,
        directory_url: directory
      })
      when is_binary(code_hash) do
    with {:ok, row} <- invitation(instance, code_hash) do
      case {row, checked(instance, row)} do
        {%{name: name}, {:ok, _standing}} when is_binary(name) ->
          holds(instance, name, identifier, directory)

        {_row, {:error, :unavailable}} ->
          {:error, :unavailable}

        {_for_anyone_or_spent, _standing} ->
          :ok
      end
    end
  end

  defp holds(instance, name, identifier, directory) do
    if Prima.RateLimiter.check({__MODULE__, :named, instance.id}, @lookups, 60_000) == :ok do
      case Sanctum.Handle.holder(name) do
        {:ok, %Prima.HandleAnswer{identifier: ^identifier, directory: ^directory}} ->
          :ok

        {:ok, %Prima.HandleAnswer{}} ->
          {:error, {:invitation_for, name, {:another, signed_as(instance, identifier, name)}}}

        {:error, :not_found} ->
          {:error, {:invitation_for, name, :unheld}}

        {:error, :malformed_answer} ->
          {:error, {:invitation_for, name, :malformed}}

        {:error, _late_or_unreachable} ->
          {:error, {:invitation_for, name, :unchecked}}
      end
    else
      {:error, {:invitation_for, name, :busy}}
    end
  end

  # The @name the account that signed holds, for the refusal it reads,
  # asked within the bound of names said; none when the registry does not
  # say, or says the invitation's own, which another directory's account
  # holds.
  defp signed_as(instance, identifier, invited) do
    with true <- names?(instance),
         {:ok, %Prima.HandleAnswer{handle: name}} when name != invited <-
           Sanctum.Handle.name_of(identifier) do
      name
    else
      _unsaid -> nil
    end
  end

  @doc """
  Whether this CYFR may ask its registry for one more name to say this
  minute: the @name a refusal says, at the door and to an invitation's
  wrong account, and the inviter's note that nobody holds a name count in
  a bound of #{@names} a minute of their own, apart from the named
  invitation's checks (the module doc); past it the sentence names
  nobody.
  """
  @spec names?(Prima.Instance.t()) :: boolean()
  def names?(%Prima.Instance{id: id}),
    do: Prima.RateLimiter.check({__MODULE__, :names, id}, @names, 60_000) == :ok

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
  Redeem the invitation `code_hash` names for the person `user_id`, whom
  this CYFR already knows by their identifier, through the tunnel peer
  `peer` or none (the module doc): after `redeemable_hash/2` agreed, in
  one transaction, the conditional write `Arca.Invitations.redeem/3`
  makes, then the seat, the installation, the allow and the deny read
  once more (the module doc). Answers the redeemed invitation. One closed
  meanwhile, or by another redemption first, is `:invitation_invalid`; a
  deny is `{:door, :denied}`; either writes nothing.

  An invitation naming no thread admits a person and seats no one, so a
  person the door already admits, through a browser or an installation
  already listed, gains nothing by it: it is left unspent for the one it
  was meant for, and the answer is `{:ok, :unspent}`.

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

    with :ok <- redeemable_hash(instance, code_hash),
         {:ok, person} <- known(instance, user_id),
         :spend <- spent_by(instance, code_hash, person, peer) do
      case Arca.Invitations.redeem_for(server(instance), code_hash, user_id,
             also: fn row ->
               with :ok <- seat_and_allow(instance, row, person, peer), do: also.()
             end
           ) do
        {:ok, row} ->
          :ok = Sanctum.Link.changed_all(instance)
          thread_told(instance, row)
          :ok = Sanctum.Notify.people_changed(instance)
          {:ok, row}

        {:error, :not_found} ->
          invalid()

        {:error, reason} ->
          {:error, unavailable(reason)}
      end
    end
  end

  # Whether the redemption spends the invitation: one naming a thread
  # seats the person there, and one that lists the installation it came
  # through spends it whoever redeems it; one naming neither is left for
  # whom it was meant when the door admits the person already.
  defp spent_by(instance, code_hash, %{user_id: user_id}, peer) do
    case Arca.Invitations.by_code_hash(server(instance), code_hash) do
      {:ok, %{thread_id: thread_id}} when is_binary(thread_id) ->
        :spend

      {:ok, _no_thread} ->
        if installing?(instance, peer), do: :spend, else: admitted_already(instance, user_id)

      {:error, :not_found} ->
        invalid()

      {:error, reason} ->
        {:error, unavailable(reason)}
    end
  end

  defp admitted_already(instance, user_id) do
    case Sanctum.Door.admit_person(instance, %{id: user_id}) do
      {:ok, :allowed} -> {:ok, :unspent}
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _not_admitted} -> :spend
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
  the admission is making, through the tunnel peer `peer` or none, in the
  admission's transaction after `redeemable_hash/2` agreed (the module
  doc): the conditional write, then the seat, the installation, the allow
  and the deny read once more. Answers `:ok`; one closed meanwhile is
  `:invitation_invalid` and a deny `{:door, :denied}`, each rolling the
  admission back.
  """
  @spec redeem_hash(Prima.Instance.t(), String.t(), redeemer(), Sanctum.ClientIp.peer() | nil) ::
          :ok | {:error, term()}
  def redeem_hash(instance, code_hash, %{user_id: user_id} = person, peer)
      when is_binary(code_hash) do
    case Arca.Invitations.redeem(server(instance), code_hash, user_id) do
      {:ok, row} -> seat_and_allow(instance, row, person, peer)
      {:error, :not_found} -> invalid()
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Whether the invitation `code_hash` names was spent by the person
  `user_id`: their own redemption, whose answer may have been lost.
  """
  @spec spent_by?(Prima.Instance.t(), String.t(), String.t()) :: boolean()
  def spent_by?(instance, code_hash, user_id) when is_binary(code_hash) and is_binary(user_id) do
    match?(
      {:ok, %{redeemed_by: ^user_id}},
      Arca.Invitations.by_code_hash(server(instance), code_hash)
    )
  end

  @doc """
  The shared thread the invitation `code_hash` names, whatever its state,
  or `nil` for one naming none or no invitation: where a person already
  here who opens its link is sent (`PrismWeb.InviteLive`). Reads only.
  """
  @spec thread_of(Prima.Instance.t(), String.t()) ::
          {:ok, String.t() | nil} | {:error, :unavailable}
  def thread_of(instance, code_hash) when is_binary(code_hash) do
    case Arca.Invitations.by_code_hash(server(instance), code_hash) do
      {:ok, row} -> {:ok, row.thread_id}
      {:error, :not_found} -> {:ok, nil}
      {:error, _unanswered} -> {:error, :unavailable}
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
      {:ok, row} -> thread_told(instance, row)
      {:error, _unread} -> :ok
    end
  end

  # The people of the thread an invitation names hear it was used or taken
  # back.
  defp thread_told(instance, %{thread_id: thread_id}) when is_binary(thread_id),
    do: SharedThreads.invitation_changed(instance, thread_id)

  defp thread_told(_instance, _invitation), do: :ok

  # What a redemption writes in its transaction, after the invitation's
  # conditional write (the module doc): the identifier's allow, which puts
  # the person in this CYFR, the door's deny read once more, then the seat
  # the invitation names, when it names one, which takes only a person in
  # it, and the installation it came through.
  defp seat_and_allow(
         instance,
         invitation,
         %{user_id: user_id, identifier: identifier} = person,
         peer
       ) do
    with :ok <- allowed(instance, invitation, person),
         :ok <- not_denied(instance, user_id, identifier),
         :ok <- invited_seat(instance, invitation, user_id),
         do: installed(instance, peer, user_id)
  end

  defp not_denied(instance, user_id, identifier) do
    case Sanctum.Door.Store.denied(instance, user_id, identifier) do
      {:ok, false} -> :ok
      {:ok, true} -> {:error, {:door, :denied}}
      {:error, :unavailable} -> {:error, :unavailable}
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

  # Whether a redemption through `peer` lists its installation: a tunnel
  # peer that stands on no install row, read from the store.
  defp installing?(instance, peer),
    do: is_binary(peer) and Sanctum.Link.installed(instance, :tunnel, peer) == :none

  @doc """
  The installation of the CYFR app an admission came through, the tunnel
  peer `peer`, on the person `user_id`'s device list in their athanor, in
  the caller's transaction (`Arca.PairedClients.record_install/3`), when
  it stands on no install row: from the commit the link serves it. A peer
  that stands already, or none, writes nothing. An installation removed
  here, or listed for someone else meanwhile, refuses the admission,
  which writes nothing.
  """
  @spec installed(Prima.Instance.t(), Sanctum.ClientIp.peer() | nil, String.t()) ::
          :ok | {:error, term()}
  def installed(instance, peer, user_id) when is_binary(user_id) do
    if installing?(instance, peer) do
      with {:ok, %{id: athanor_id}} <-
             Arca.Athanors.get_by_owner(Prima.Actor.system(instance), user_id),
           {:ok, _row} <-
             Arca.PairedClients.record_install(Prima.Actor.in_athanor(instance, athanor_id), %{
               user_id: user_id,
               tunnel_key: Base.decode16!(peer, case: :lower)
             }) do
        :ok
      else
        {:error, :removed} -> {:error, :install_removed}
        {:error, :conflict} -> {:error, :install_listed}
        {:error, :not_found} -> {:error, :not_standing}
        {:error, :database_error} -> {:error, :unavailable}
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  @doc """
  The seat the invitation `invitation` names for the person `user_id`,
  when it names a thread, in the caller's transaction: a row of the
  thread's people, under the thread's lock, its issuer read there once
  more (`issuer_seated/2`). A person seated there already keeps the seat
  they hold. An invitation naming no thread seats no one. A chat full
  already refuses the whole redemption, the invitation unspent
  (`:chat_full`).
  """
  @spec invited_seat(Prima.Instance.t(), map(), String.t()) :: :ok | {:error, term()}
  def invited_seat(_instance, %{thread_id: nil}, _user_id), do: :ok

  def invited_seat(instance, %{thread_id: thread_id, issued_by: issuer} = invitation, user_id) do
    case SharedThreads.seat_invited(instance, thread_id, user_id, issuer, fn ->
           issuer_seated(instance, invitation)
         end) do
      :ok -> :ok
      {:error, reason} when reason in [:not_found, :archived, :not_member, :pair] -> invalid()
      {:error, {:limit_reached, :max_people_per_thread, _cap}} -> {:error, :chat_full}
      {:error, reason} -> {:error, reason}
    end
  end

  # ---- issuing ---------------------------------------------------------------

  defp offered(nil), do: :ok
  defp offered(name), do: Sanctum.Newcomer.name(name)

  @doc """
  Whether the context person may issue an invitation naming the shared
  thread `thread_id`, or none (`nil`), the check `create/3` makes (the
  module doc's Issuing): `:ok`, or the refusal `create/3` answers.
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
      {:ok, threads} -> Map.new(threads, &{&1.id, &1.name})
      {:error, _unanswered} -> %{}
    end
  end

  # When it was made tells two links of one kind apart; one used says by
  # whom and when, by the name its person is shown by.
  defp view(row, seats, names) do
    %{
      id: row.id,
      state: state(row, DateTime.utc_now()),
      issued_by: row.issued_by,
      expires_at: row.expires_at,
      made_at: row.inserted_at
    }
    |> offered(row.name)
    |> titled(row.thread_id, seats)
    |> used(row, names)
  end

  defp used(view, %{redeemed_at: %DateTime{} = at, redeemed_by: by}, names) do
    Map.merge(view, %{used_at: at, used_by: Map.get(names, by, "someone")})
  end

  defp used(view, _row, _names), do: view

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
  defp standing(instance, code_hash) do
    with {:ok, row} <- invitation(instance, code_hash), do: checked(instance, row)
  end

  defp checked(instance, row) do
    with :ok <- open(row),
         {:ok, issuer} <- issuer(instance, row),
         {:ok, title} <- named_place(instance, row) do
      {:ok, %{row: row, issuer: issuer, title: title}}
    end
  end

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

  # ---- shared ----------------------------------------------------------------

  defp admin?(%Context{platform_admin: admin}), do: admin == true

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)

  defp invalid, do: {:error, :invitation_invalid}

  defp unavailable(:database_error), do: :unavailable
  defp unavailable(reason), do: reason

  defp server(instance), do: Prima.Actor.system(instance)
end
