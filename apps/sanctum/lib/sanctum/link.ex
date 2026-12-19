# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Link do
  @moduledoc """
  Who may open a connection through the link: the device list's roster,
  the requests it refused, and the link service's control channel
  (`ARCHITECTURE.md` §5, `docs` of the link: `tests/fixtures/link.json`).

  ## The roster

  A peer is an installation of the CYFR application, known by its tunnel
  public key (`Sanctum.ClientIp.peer/1`), which it makes for this CYFR
  and uses from its first packet, so the tunnel proves it holds it. Its
  reach (`reach/2`) is:

    * `{:standing, install}` for a key on the roster: the key of a
      standing install row (`Arca.PairedClients`, its id `install`);
    * `:provisional` for any other key while no person is set up here,
      which the tunnel listener serves the setup surface alone
      (`CyfrWeb.Ingress`);
    * `:joining` for any other key while this CYFR is open to joining:
      an invitation would admit someone (`Sanctum.Invitations.open?/1`),
      or the switch is on, `*` on the server allowlist
      (`Sanctum.Door.Store.wildcard/1`). The tunnel listener serves it the
      joining surface alone (`CyfrWeb.Ingress`): the account service's
      discovery and the device channel's hello, whose sign-in admits a
      newcomer only under a live code or the switch and lists the
      installation in the admission's transaction;
    * `:joining` too, whatever else is open, for a key on an install row a
      declared restore suspended, whose person the door admits
      (`Arca.PairedClients.suspended_install/2`, `returning/2`): that key
      alone, a way back after a restore for the person its row is of. Its
      device's hello with no code signs in that person alone, as the door
      admits them, their account's key read afresh, and makes that same
      row active again in the pairing's transaction (`Sanctum.SignIn`,
      `Sanctum.DeviceUnlock`); anyone else at that key is answered as at
      any joining key. No time bounds it: the row stands suspended until
      its person comes back, or is removed or blocked, which revokes it,
      and costs nothing else meanwhile. An installation made after the
      backup holds no row in it and is let in under Devices as before;
    * `:refused` for every other key.

  The roster is read server-wide by the platform actor, since reach is
  decided before any person is known. A standing reach is memoized for
  the session memo's bound (`Sanctum.Caller`), so the memo holds at most
  the roster; a refused, provisional or joining key is read afresh each
  time it is asked, and the link service's own memory of a refusal and
  its bound on questions limit how often that is.

  ## Joining's bounds

  What joining costs is bounded for each CYFR, each by a constant beside
  the code it bounds, and a bound reached refuses a newcomer and never a
  peer that stands: at most 16 keys are admitted as joining at once
  (`admit/2`), and one stays joining two minutes from its admission,
  after which the next report of the link service ends it
  (`reconcile/2`) and it may ask again as any other key. The sockets of
  joining peers are seated alike (`joining_socket/4`, `CyfrWeb.Ingress`):
  a seat is a live joining socket's alone, given back with the socket's
  end, a request never upgraded included. A device admitted gives back
  its socket's seat and its key's place at that moment (`admitted/2`),
  and a key that stands is never counted as joining (`changed/2`). Past
  either bound a newcomer is refused: at the link its app reads that
  this CYFR did not let it in, perhaps as many people are joining at
  once, and at the sockets that too many people are joining at once.
  Someone who holds a link can keep the joining places full for as long
  as they go on, and nobody already in notices: a known limit
  (`devices-guide.md`). Whether this CYFR is open to joining is one
  answer for every stranger, kept five seconds, so strangers' questions
  read the invitations once in that time however many ask; a change that
  can open it drops it (`opened/1`, `changed_all/1`), and a redemption
  reads its invitation afresh. The registry lookups of names are
  bounded beside them (`Sanctum.Invitations`). Every standing change drops the
  memo (`changed/2`, `changed_all/1`) before it closes anything, so a
  removed peer misses on its very next request. A cold read that began
  before a removal committed can still write the standing it read after
  the drop, for the memo's bound, and the open answer alike for its five
  seconds; meanwhile the store's own checks of the
  install row keep sessions and certificates from it
  (`Arca.PairedClients.install_stands/1`).

  ## Standing changes

  Each transition that changes whether an install row stands, or whether
  this CYFR is open to joining, tells the link once it commits: an
  approval and a removal (`Sanctum.Pairing`) name their peer
  (`changed/2`); an invitation's redemption and revocation
  (`Sanctum.Invitations`), an admission that lists its installation
  (`Sanctum.Newcomer`), the switch's entry removed
  (`Sanctum.Door.Store`), a denial or an allow of a person, the platform
  administrator's mark taken away (`Sanctum.Tenancy.Users`), a thread's
  change (`Sanctum.SharedThreads`), the first person's setup and a
  declared restore read every connected peer again (`changed_all/1`), so
  the peers still joining when no invitation is open and the switch is
  off are ended, by name, and nobody else. A change that can only let a
  key in, a mark given or a thread reopened, needs nothing of the link,
  which memoizes no refusal but the open answer, read again within five
  seconds; an invitation made and the switch turned on drop that at once
  (`opened/1`), and an allow-again
  leaves an installation refused until its request is approved anew.
  This server deletes no person and no athanor. An invitation's expiry
  is read afresh by the next question and the link service's next
  report, every 30 seconds, which ends a peer joining by it alone.

  ## Pending requests

  A key the control channel asks about (`admit/2`) that is refused or
  joining is kept as a pending request, so a computer of one's own can
  still be let in under Devices: at most 32, each for two minutes after it last
  asked, the least recently asked replaced first. Nothing pending is
  admitted. A person's typed code finds its request here (`resolve/2`):
  the code and check are the first 16 and the next 8 hexadecimal digits of
  SHA-256 of `cyfr join v1` and the key's 32 bytes (`code/1`), and a code
  two pending requests share resolves to neither and drops both.

  ## Sockets and the control channel

  A socket a tunnel peer opens is tracked by its peer (`track/3`, the
  tunnel listener's): when the peer is refused, its standing ended or the
  first person set up while it was provisional, every one is ended at
  once, and the link service is told to drop the peer (`drop` on every
  open control channel of its CYFR, `CyfrWeb.Ingress.LinkControl`), which neither
  waits on. A socket is tracked once its upgrade is served, and the
  standing is read once more from the store then, so a drop that landed
  between the request's reach and its tracking still ends it. A control
  channel's `peers` is reconciled the same way: each reported peer that
  is refused is dropped, and a provisional one kept (`reconcile/2`); the
  report is kept, so a change of every peer's standing reads the peers
  the service holds as well as the sockets (`changed_all/1`), and so the
  device list says the path each installation's connection takes
  (`path/2`); a report is its channel's own and ends with it. A channel
  is its admitted CYFR's (`channel_open/2`): a CYFR reads, drops through
  and shows the link of its own channels alone. The link
  the service sends when its channel opens is the value of that
  channel's registration, so it ends with the channel's process, a kill
  included: `link/1` answers the newest open channel's link, and `nil`
  once none is open, which each caller says as the link not connected
  until the service connects again and sends its current one. A new
  channel that opens before the old one ends keeps its own link through
  the old one's close.

  Everything here is this server's own memory: a restart forgets the
  pending requests and the link until the service reconnects, and tracks
  no socket the restart did not close.
  """

  use GenServer
  use Prima.InstanceParticipant

  alias Sanctum.ClientIp

  # The memo, the tracked sockets and the pending requests are each CYFR's,
  # keyed by its id, each holding the activation that wrote it: the memo
  # and the pending requests answer only the opening that wrote them, and
  # a peer's drop ends its sockets of every opening. A control channel is
  # registered under its admitted CYFR's id, so a CYFR reads, drops
  # through and shows its own channels alone.
  @memo __MODULE__.Memo
  @peers __MODULE__.Peers
  @channels __MODULE__.Channels

  @pending_max 32
  @pending_ms 120_000
  @join "cyfr join v1"

  # Joining's bounds at the link (the module doc): the keys admitted as
  # joining at once, how long one stays joining from its admission, how
  # long a key admitted keeps joining though the link service's report
  # does not name it yet (two of its reports), and how long the answer
  # whether this CYFR is open to joining is kept.
  @joining_peers 16
  @stay_ms 2 * 60 * 1000
  @report_ms 60_000
  @open_ms 5_000

  @typedoc "A peer's reach (the module doc)."
  @type reach :: {:standing, String.t()} | :provisional | :joining | :refused

  @typedoc """
  The path a peer's connection takes, as the link service reports it:
  `"direct"` while it has a direct address for the peer, `"relay"`
  otherwise, and `"away"` once it was not heard from for three minutes, as
  one whose app closed: still admitted, and not connected (`path/2`).
  """
  @type path :: String.t()

  @paths ["direct", "relay", "away"]

  @doc false
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg) do
    %{
      id: __MODULE__.Tree,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           [
             {Registry, keys: :duplicate, name: @peers},
             {Registry, keys: :duplicate, name: @channels},
             %{
               id: __MODULE__,
               start: {GenServer, :start_link, [__MODULE__, [], [name: __MODULE__]]}
             }
           ],
           [strategy: :rest_for_one, name: __MODULE__.Tree]
         ]}
    }
  end

  # ---- reach ------------------------------------------------------------------

  @doc "The reach of the peer `peer` (the module doc); `nil` reaches nothing."
  @spec reach(Prima.Instance.t(), ClientIp.peer() | nil) :: reach()
  def reach(instance, peer) do
    with :unread <- read_reach(instance, peer), do: :refused
  end

  # `reach/2`, or `:unread` when the store did not say, an opening that has
  # ended among the reasons.
  defp read_reach(instance, peer) do
    case ClientIp.peer?(peer) and memoized(instance, peer) do
      {:ok, reach} -> reach
      :error -> :unread
      false -> :refused
    end
  end

  @doc """
  The install row the tunnel entry admitted `peer` through, for a context
  on `entry` (`Sanctum.Caller`): `nil` on every other entry, the row's id
  on the tunnel entry, and `:none` there for a peer that stands on no
  install row, which no session names.
  """
  @spec via(Prima.Instance.t(), Sanctum.entry() | nil, ClientIp.peer() | nil) ::
          String.t() | nil | :none
  def via(instance, :tunnel, peer) do
    case reach(instance, peer) do
      {:standing, install} when is_binary(install) -> install
      _no_install -> :none
    end
  end

  def via(_instance, _entry, _peer), do: nil

  @doc """
  `via/3` read from the store, never the memo: for a write that must see
  an install row its own transaction made, a device paired in the same
  admission that set up its person through the tunnel
  (`Sanctum.DeviceUnlock.pair/5`). A store that does not answer is
  `:none`, which issues nothing.
  """
  @spec installed(Prima.Instance.t(), Sanctum.entry() | nil, ClientIp.peer() | nil) ::
          String.t() | nil | :none
  def installed(instance, :tunnel, peer) do
    with true <- ClientIp.peer?(peer),
         {:ok, %{id: install}} <-
           Arca.PairedClients.standing_install(
             Prima.Actor.system(instance),
             Base.decode16!(peer, case: :lower)
           ) do
      install
    else
      _none -> :none
    end
  end

  def installed(_instance, _entry, _peer), do: nil

  @doc """
  Why the peer `peer`, which does not stand, is refused a connect or a
  sign-in, as its person reads it: the door's own answer,
  `{:not_invited, name}`, when its key names an installation whose person
  the door no longer admits (`Sanctum.Door.admit_person/2`), removed or
  blocked, by their name here or none; `:unavailable` when the store did
  not say whether the peer stands, or says by now that it does, so the
  person is told to try again and never that they are not listed; else
  `:link_refused`, an installation not on the device list.
  """
  @spec refusal(Prima.Instance.t(), ClientIp.peer() | nil) ::
          {:not_invited, String.t() | nil} | :unavailable | :link_refused
  def refusal(instance, peer) do
    case read_reach(instance, peer) do
      :unread -> :unavailable
      {:standing, _install} -> :unavailable
      _unlisted -> unlisted_refusal(instance, peer)
    end
  end

  defp unlisted_refusal(instance, peer) do
    with true <- ClientIp.peer?(peer),
         {:ok, %{user_id: user_id}} <-
           Arca.PairedClients.install(
             Prima.Actor.system(instance),
             Base.decode16!(peer, case: :lower)
           ),
         {:ok, user} <- Sanctum.Tenancy.Users.get(instance, user_id),
         {:error, refused} when refused in [:denied, :not_allowed] <-
           Sanctum.Door.admit_person(instance, user) do
      {:not_invited, user[:namespace]}
    else
      {:error, why} when why in [:unavailable, :database_error, :instance_closed] -> :unavailable
      _unlisted -> :link_refused
    end
  end

  # A reach read from the store, a standing one memoized for what the
  # session memo is bound to (the module doc), or `:error` from a store
  # that does not answer.
  defp memoized(instance, peer) do
    now = System.monotonic_time(:millisecond)

    activation = instance.activation

    case lookup({instance.id, :reach, peer}) do
      {^activation, reach, until} when until > now ->
        {:ok, reach}

      _miss ->
        with {:ok, {:standing, _install} = reach} <- read(instance, peer) do
          ttl = Sanctum.Caller.memo_ttl_ms()

          if ttl > 0,
            do: :ets.insert(@memo, {{instance.id, :reach, peer}, {activation, reach, now + ttl}})

          {:ok, reach}
        end
    end
  end

  defp read(instance, peer) do
    key = Base.decode16!(peer, case: :lower)

    case Arca.PairedClients.standing_install(Prima.Actor.system(instance), key) do
      {:ok, %{id: install}} -> {:ok, {:standing, install}}
      {:ok, nil} -> suspended(instance, key)
      _unanswered -> :error
    end
  end

  # A key on an install row a declared restore suspended is joining by
  # that row alone (the module doc); any other is unlisted.
  defp suspended(instance, key) do
    case Arca.PairedClients.suspended_install(Prima.Actor.system(instance), key) do
      {:ok, %{}} -> {:ok, :joining}
      {:ok, nil} -> unlisted(instance)
      _unanswered -> :error
    end
  end

  @doc """
  The person whose install row a declared restore suspended for the peer
  `peer`, and who the door admits (the module doc's reach): `{:ok,
  user_id}`, `:none` for a peer on no such row, or `{:error,
  :unavailable}`. Read afresh from the store each time, never the memo.
  """
  @spec returning(Prima.Instance.t(), ClientIp.peer() | nil) ::
          {:ok, String.t()} | :none | {:error, :unavailable}
  def returning(instance, peer) do
    with true <- ClientIp.peer?(peer),
         {:ok, %{user_id: user_id}} <-
           Arca.PairedClients.suspended_install(
             Prima.Actor.system(instance),
             Base.decode16!(peer, case: :lower)
           ) do
      {:ok, user_id}
    else
      {:error, _unanswered} -> {:error, :unavailable}
      _none -> :none
    end
  end

  # A key on no install row: provisional while no person is set up,
  # joining while this CYFR is open to joining, refused otherwise.
  defp unlisted(instance) do
    case Sanctum.Tenancy.Users.list_by_id(instance, limit: 1) do
      {:ok, []} -> {:ok, :provisional}
      {:ok, _people} -> joining(instance)
      _unanswered -> :error
    end
  end

  defp joining(instance) do
    now = System.monotonic_time(:millisecond)
    activation = instance.activation

    case lookup({instance.id, :open}) do
      {^activation, reach, until} when until > now ->
        {:ok, reach}

      _miss ->
        with {:ok, reach} <- open(instance) do
          :ets.insert(@memo, {{instance.id, :open}, {activation, reach, now + @open_ms}})
          {:ok, reach}
        end
    end
  end

  defp open(instance) do
    with {:ok, false} <- Sanctum.Door.Store.wildcard(instance),
         {:ok, false} <- Sanctum.Invitations.open?(instance) do
      {:ok, :refused}
    else
      {:ok, true} -> {:ok, :joining}
      _unanswered -> :error
    end
  end

  @doc """
  A change that can open this CYFR to joining committed, an invitation
  made or the switch on: the answer kept for strangers is dropped, so the
  next one's question reads it afresh (the module doc's Joining's bounds).
  """
  @spec opened(Prima.Instance.t()) :: :ok
  def opened(instance) do
    :ets.delete(@memo, {instance.id, :open})
    :ok
  end

  @doc """
  Whether the link is on here: the control channel's key is configured
  (`:sanctum, :link_secret`), whether or not the link service is
  connected now (`link/1`).
  """
  @spec on?() :: boolean()
  def on?, do: is_binary(Application.get_env(:sanctum, :link_secret))

  # ---- the control channel's questions ------------------------------------------

  @doc """
  The control channel's `admit`: yes for a peer that stands or is
  provisional, yes for a joining one while fewer than #{@joining_peers}
  keys are joining (the module doc's Joining's bounds), no for any other.
  A refused or joining key is kept as a pending request. `:unread` when
  the store did not say how the key stands, an opening that has ended
  among the reasons: that is no refusal, so the key is told neither, kept
  as nothing, and asks again.
  """
  @spec admit(Prima.Instance.t(), ClientIp.peer()) :: boolean() | :unread
  def admit(instance, peer) do
    case read_reach(instance, peer) do
      :refused ->
        pend(instance, peer)
        false

      :joining ->
        pend(instance, peer)
        GenServer.call(__MODULE__, {:join, instance, peer})

      :unread ->
        :unread

      _standing_or_provisional ->
        true
    end
  end

  defp pend(instance, peer) do
    if ClientIp.peer?(peer), do: GenServer.cast(__MODULE__, {:pending, instance, peer})
  end

  @doc """
  Seat the calling process, a request of the joining peer `peer` about to
  be upgraded to a socket, among the joining surface's sockets
  (`CyfrWeb.Ingress`): `:ok` while this CYFR's joining peers hold at most
  `sockets` seats and this peer at most `per_peer`, or, seating nothing,
  `{:error, :asking_too_often}` past the peer's own and
  `{:error, :joining_full}` past all of them. A seat is the process's
  until it is given back (`unseat/2`, `admitted/2`) or the process ends,
  and a drop of the peer ends it (`track/3`'s registry).
  """
  @spec joining_socket(Prima.Instance.t(), ClientIp.peer(), pos_integer(), pos_integer()) ::
          :ok | {:error, :joining_full | :asking_too_often}
  def joining_socket(instance, peer, sockets, per_peer) do
    held = {instance.activation, :joining}
    {:ok, _owner} = Registry.register(@peers, {instance.id, peer}, held)
    id = instance.id

    all =
      Registry.count_select(@peers, [
        {{{id, :_}, :_, {:_, :joining}}, [], [true]}
      ])

    own = Registry.count_match(@peers, {id, peer}, {:_, :joining})

    cond do
      own > per_peer ->
        Registry.unregister_match(@peers, {id, peer}, held)
        {:error, :asking_too_often}

      all > sockets ->
        Registry.unregister_match(@peers, {id, peer}, held)
        {:error, :joining_full}

      true ->
        :ok
    end
  end

  @doc """
  Give back the calling process's seat among the joining sockets
  (`joining_socket/4`), if it holds one: a request that was not upgraded.
  """
  @spec unseat(Prima.Instance.t(), ClientIp.peer()) :: :ok
  def unseat(instance, peer) do
    Registry.unregister_match(@peers, {instance.id, peer}, {:_, :joining})
    :ok
  end

  @doc """
  The calling process, a socket of the joining peer `peer`, had its
  device admitted: it gives back its seat (`unseat/2`) and its key's
  place among the keys joining, at once (the module doc's Joining's
  bounds).
  """
  @spec admitted(Prima.Instance.t(), ClientIp.peer()) :: :ok
  def admitted(instance, peer) do
    :ok = unseat(instance, peer)
    GenServer.cast(__MODULE__, {:stood, instance, [peer]})
  end

  @doc """
  The pending request a person's typed code names: `{:ok, peer}` for one,
  `{:error, :no_match}` for none, and `{:error, :ambiguous}` for two or
  more, which are dropped. The code is 16 hexadecimal digits, read without
  case, spaces or dashes.
  """
  @spec resolve(Prima.Instance.t(), String.t()) ::
          {:ok, ClientIp.peer()} | {:error, :no_match | :ambiguous}
  def resolve(instance, code) when is_binary(code) do
    typed = code |> String.downcase() |> String.replace([" ", "-"], "")

    if Regex.match?(~r/\A[0-9a-f]{16}\z/, typed),
      do: GenServer.call(__MODULE__, {:resolve, instance, typed}),
      else: {:error, :no_match}
  end

  @doc """
  A key's code and check, as its installation shows them beside its
  request: the first 16 and the next 8 hexadecimal digits of SHA-256 of
  `cyfr join v1` and the key's 32 bytes.
  """
  @spec code(ClientIp.peer()) :: %{code: String.t(), check: String.t()}
  def code(peer) do
    digest = Prima.Digest.sha256_hex(@join <> Base.decode16!(peer, case: :lower))

    %{code: binary_part(digest, 0, 16), check: binary_part(digest, 16, 8)}
  end

  @doc """
  The key a request names: `cyfr-join/1/<64 hexadecimal digits>`, as an
  installation shows it, read without surrounding space.
  """
  @spec request_key(term()) :: {:ok, ClientIp.peer()} | :error
  def request_key(text) when is_binary(text) do
    case String.trim(text) do
      "cyfr-join/1/" <> key -> if ClientIp.peer?(key), do: {:ok, key}, else: :error
      _other -> :error
    end
  end

  def request_key(_text), do: :error

  @doc "The request text of `peer`."
  @spec request(ClientIp.peer()) :: String.t()
  def request(peer), do: "cyfr-join/1/" <> peer

  # ---- sockets, drops and the link --------------------------------------------

  @doc """
  Track the calling process, a socket the tunnel peer `peer` opened, so a
  change that ends the peer's standing ends it. Once it is tracked, the
  standing is read again from the store: a peer refused by then is
  ended, the calling process with it (`drop/2`).
  """
  @spec track(Prima.Instance.t(), ClientIp.peer(), pid()) :: :ok
  def track(instance, peer, pid) when pid == self() do
    {:ok, _owner} = Registry.register(@peers, {instance.id, peer}, instance.activation)

    case read(instance, peer) do
      {:ok, :refused} -> drop(instance, peer)
      :error -> drop(instance, peer)
      {:ok, _standing_or_provisional} -> :ok
    end

    :ok
  end

  @doc """
  A standing change of the peers `peers` committed: the memo is dropped,
  each that the store answers is refused now is ended (`drop/2`), each
  that reads joining now has every socket it holds that was not seated as
  a joining one ended, so a key that stood before a declared restore comes
  back through the joining surface alone, and each that stands now gives
  back its place among the keys joining. A peer the
  store did not answer for stays as it is until the next report reads it:
  a slow store throws nobody out.
  """
  @spec changed(Prima.Instance.t(), [ClientIp.peer()]) :: :ok
  def changed(instance, peers) when is_list(peers) do
    :ets.match_delete(@memo, {{instance.id, :reach, :_}, :_})

    reaches =
      for peer <- Enum.uniq(peers), ClientIp.peer?(peer), do: {peer, answered(instance, peer)}

    for {peer, :refused} <- reaches, do: drop(instance, peer)
    for {peer, :joining} <- reaches, do: narrowed(instance, peer)

    case for({peer, {:standing, _install}} <- reaches, do: peer) do
      [] -> :ok
      stood -> GenServer.cast(__MODULE__, {:stood, instance, stood})
    end
  end

  @doc """
  A change of standing committed whose peers the caller does not name
  (the module doc): the memo and the answer whether this CYFR is open to
  joining are dropped, and every peer with a tracked socket or in the
  link service's last report is read again (`changed/2`).
  """
  @spec changed_all(Prima.Instance.t()) :: :ok
  def changed_all(instance) do
    id = instance.id
    :ok = opened(instance)
    tracked = Registry.select(@peers, [{{{id, :"$1"}, :_, :_}, [], [:"$1"]}])

    reported =
      for {_opened, _text, {_number, paths}} <- open_channels(instance),
          peer <- Map.keys(paths),
          do: peer

    changed(instance, tracked ++ reported)
  end

  @doc """
  The control channel's `peers`, each reported peer with its path, from
  the channel's own process: every one that is refused is dropped, and
  every one joining longer than its stay (the module doc's Joining's
  bounds). A provisional peer, served the setup surface while no person
  is set up, is kept, and so is one the store did not answer for, until
  a report reads it. The report replaces the channel's one before it, kept with its
  link in its registration (`channel_open/2`) for `changed_all/1` and
  `path/2`, so it ends with the channel.
  """
  @spec reconcile(Prima.Instance.t(), %{ClientIp.peer() => path()}) :: :ok
  def reconcile(instance, paths) when is_map(paths) do
    paths = Map.filter(paths, fn {peer, path} -> ClientIp.peer?(peer) and path in @paths end)

    keep_report(instance, paths)
    reaches = for {peer, _path} <- paths, do: {peer, answered(instance, peer)}
    for {peer, :refused} <- reaches, do: drop(instance, peer)

    joining = for {peer, :joining} <- reaches, do: peer

    for peer <- GenServer.call(__MODULE__, {:stayed, instance, joining}),
        do: drop(instance, peer)

    :ok
  end

  # The calling channel's report replaces its last one. Its registration
  # is a duplicate key's, which takes no update in place: the new one is
  # registered before the old one, named by its own number, is removed,
  # so the channel is never absent. A process that is no open channel
  # keeps no report.
  defp keep_report(instance, paths) do
    key = channel_key(instance)

    case for(
           {pid, {_o, _t, {_n, _p}} = held} <- Registry.lookup(@channels, key),
           pid == self(),
           do: held
         ) do
      [{opened, text, {number, _paths}} | _rest] ->
        {:ok, _owner} =
          Registry.register(@channels, key, {opened, text, {System.unique_integer(), paths}})

        Registry.unregister_match(@channels, key, {opened, text, {number, :_}})

      [] ->
        :ok
    end
  end

  @doc """
  The path the connection of the peer `peer` takes, as the newest open
  control channel of `instance`'s CYFR last reported it (`t:path/0`), or `nil`: not
  connected, for a peer that report did not carry or named away, for every peer before
  that channel's first report, and while no channel is open.
  """
  @spec path(Prima.Instance.t(), ClientIp.peer()) :: path() | nil
  def path(%Prima.Instance{} = instance, peer) do
    case newest_channel(instance) do
      {_opened, _text, {_number, paths}} -> if paths[peer] != "away", do: paths[peer]
      nil -> nil
    end
  end

  # The reach of a peer read from the store for a change to act on:
  # `:unread` when the store does not answer, which ends nothing.
  defp answered(instance, peer) do
    case read(instance, peer) do
      {:ok, reach} -> reach
      :error -> :unread
    end
  end

  # The sockets of a peer that reads joining now and were not seated as
  # joining ones (`joining_socket/4`), served the surface of a standing
  # or a provisional key, end; its joining ones stay.
  defp narrowed(instance, peer) do
    held = Registry.lookup(@peers, {instance.id, peer})
    seated = for {pid, {_activation, :joining}} <- held, do: pid

    for pid <- Enum.uniq(for {pid, _value} <- held, do: pid),
        pid not in seated,
        do: Process.exit(pid, :kill)

    :ok
  end

  # A peer is ended: the link service told to drop it on every open
  # control channel of the CYFR, then each socket it opened. The service is told
  # first, since a socket that ends itself (`track/3`) is among them.
  defp drop(instance, peer) do
    Registry.dispatch(@channels, channel_key(instance), fn channels ->
      for {pid, _value} <- channels, do: send(pid, {:link_drop, peer})
    end)

    for {pid, _value} <- Registry.lookup(@peers, {instance.id, peer}),
        do: Process.exit(pid, :kill)
  end

  @doc """
  Register the calling process as an open control channel of
  `instance`'s CYFR, the one its connection was admitted to, holding the
  link it received, and its peers' report once it sends one
  (`reconcile/2`), for as long as the process lives. A channel receives
  one link (`CyfrWeb.Ingress.LinkControl`); a new link comes with a new
  channel, which has reported nothing yet.
  """
  @spec channel_open(Prima.Instance.t(), String.t()) :: :ok
  def channel_open(%Prima.Instance{} = instance, link) when is_binary(link) do
    {:ok, _owner} =
      Registry.register(
        @channels,
        channel_key(instance),
        {System.unique_integer([:monotonic]), link, {System.unique_integer(), %{}}}
      )

    :ok
  end

  @doc """
  The link of the newest open control channel of `instance`'s CYFR, or
  `nil` while none of its is open.
  """
  @spec link(Prima.Instance.t()) :: String.t() | nil
  def link(%Prima.Instance{} = instance) do
    case newest_channel(instance) do
      {_opened, text, _paths} -> text
      nil -> nil
    end
  end

  # The open control channels, each when it opened, its link and its last
  # report. The registry removes an ended process's entry after it ends,
  # not as it does, so a channel counts only while it lives.
  defp open_channels(instance) do
    for {pid, {_opened, _text, {_number, _paths}} = channel} <-
          Registry.lookup(@channels, channel_key(instance)),
        Process.alive?(pid),
        do: channel
  end

  defp channel_key(%Prima.Instance{id: id}), do: {:control, id}

  defp newest_channel(instance) do
    case open_channels(instance) do
      [] -> nil
      open -> Enum.max_by(open, fn {opened, _text, _paths} -> opened end)
    end
  end

  @doc """
  Whether `secret` is the control channel's key (`:sanctum, :link_secret`),
  compared in constant time; with none configured, nothing is.
  """
  @spec secret?(term()) :: boolean()
  def secret?(secret) do
    case Application.get_env(:sanctum, :link_secret) do
      held when is_binary(held) and is_binary(secret) -> Plug.Crypto.secure_compare(held, secret)
      _none -> false
    end
  end

  defp lookup(key) do
    case :ets.lookup(@memo, key) do
      [{^key, value}] -> value
      [] -> nil
    end
  end

  # ---- the server: the memo's owner and the pending requests ---------------------

  # The pending requests, by CYFR id: the activation that kept them, and
  # each key with when it last asked, in an order that breaks a tie, and
  # its code, found once as the request is kept. Another activation's
  # requests are none to a read; a keep replaces them.

  @impl GenServer
  def init([]) do
    _memo = :ets.new(@memo, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{pending: %{}, joining: %{}}}
  end

  @impl GenServer
  def handle_cast({:stood, instance, peers}, state) do
    joining = state |> joiners(instance) |> Map.drop(peers)
    {:noreply, keep_joiners(state, instance, joining)}
  end

  def handle_cast({:pending, instance, peer}, state) do
    now = System.monotonic_time(:millisecond)
    asked = {now, System.unique_integer([:monotonic]), code(peer).code}
    pending = state |> pending(instance) |> live(now) |> Map.put(peer, asked)

    pending =
      if map_size(pending) > @pending_max do
        {oldest, _asked} = Enum.min_by(pending, fn {_peer, {_at, order, _code}} -> order end)
        Map.delete(pending, oldest)
      else
        pending
      end

    {:noreply, keep(state, instance, pending)}
  end

  # A joining key's admission: one already joining keeps the stay it
  # began; another is admitted while fewer than the bound are joining.
  @impl GenServer
  def handle_call({:join, instance, peer}, _from, state) do
    now = System.monotonic_time(:millisecond)
    joining = state |> joiners(instance) |> staying(now)

    {yes, joining} =
      cond do
        Map.has_key?(joining, peer) -> {true, joining}
        map_size(joining) < @joining_peers -> {true, Map.put(joining, peer, now)}
        true -> {false, joining}
      end

    {:reply, yes, keep_joiners(state, instance, joining)}
  end

  # A report's joining peers are the ones joining now, each keeping the
  # stay it began, beside the ones admitted since its last report or the
  # one before, which it may not name yet; the ones whose stay has ended
  # are answered, to be dropped, and forgotten.
  def handle_call({:stayed, instance, peers}, _from, state) do
    now = System.monotonic_time(:millisecond)
    held = joiners(state, instance)
    recent = Map.filter(held, fn {_peer, since} -> now - since < @report_ms end)
    joining = Map.merge(recent, Map.new(peers, &{&1, Map.get(held, &1, now)}))
    {ended, staying} = Map.split_with(joining, fn {_peer, since} -> now - since >= @stay_ms end)
    {:reply, Map.keys(ended), keep_joiners(state, instance, staying)}
  end

  def handle_call({:resolve, instance, typed}, _from, state) do
    pending = state |> pending(instance) |> live(System.monotonic_time(:millisecond))

    {reply, pending} =
      case for({peer, {_at, _order, ^typed}} <- pending, do: peer) do
        [peer] -> {{:ok, peer}, pending}
        [] -> {{:error, :no_match}, pending}
        many -> {{:error, :ambiguous}, Map.drop(pending, many)}
      end

    {:reply, reply, keep_own(state, instance, pending)}
  end

  defp pending(state, %Prima.Instance{id: id, activation: activation}) do
    case state.pending do
      %{^id => {^activation, pending}} -> pending
      _none_or_ended -> %{}
    end
  end

  defp keep(state, %Prima.Instance{id: id, activation: activation}, pending),
    do: %{state | pending: Map.put(state.pending, id, {activation, pending})}

  # A resolve rewrites only its own opening's requests, never another's.
  defp keep_own(state, %Prima.Instance{id: id, activation: activation} = instance, pending) do
    case state.pending do
      %{^id => {other, _pending}} when other != activation -> state
      _own_or_none -> keep(state, instance, pending)
    end
  end

  # The keys joining, each with when its stay began.
  defp joiners(state, %Prima.Instance{id: id, activation: activation}) do
    case state.joining do
      %{^id => {^activation, joining}} -> joining
      _none_or_ended -> %{}
    end
  end

  defp keep_joiners(state, %Prima.Instance{id: id, activation: activation}, joining),
    do: %{state | joining: Map.put(state.joining, id, {activation, joining})}

  defp staying(joining, now),
    do: Map.reject(joining, fn {_peer, since} -> now - since >= @stay_ms end)

  defp live(pending, now),
    do: Map.reject(pending, fn {_peer, {at, _order, _code}} -> now - at > @pending_ms end)
end
