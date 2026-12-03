# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.Owner do
  @moduledoc """
  One opening of one CYFR, from its description (`Cyfr.Instances.open/1`).

  ## The opening

  Its start refuses, before it registers, a description that an open
  CYFR's footprint shares (`start_link/1`, `footprint/1`). The owner then
  mints the opening's activation and starts its pieces in order under a
  supervisor of the opening's own, each a check that refuses or a process
  the opening holds, in the order today's boot made the same checks:

    1. Arca's supervisor of its file (`Arca.Instance`), which migrates a
       fresh file or checks the schema's fingerprint and the tenant roster,
       records or checks the CYFR's id, and starts the file's pools and
       write order;
    2. the lease (`Cyfr.Instances.Lease`), taken under the activation;
    3. the keyring's fingerprint against the file (`Cyfr.KeyringFingerprint`);
    4. the CYFR's own values handed to Sanctum for the activation
       (`Sanctum.open/2`): its addresses, exposure and keyring, taken back
       at the opening's end (`Sanctum.close/1`); and its setup token's
       digest written to its file (`Sanctum.Newcomer.put_setup_token/2`),
       before a declared restore spends it;
    5. the CYFR's settings, read, an unreadable store refusing
       (`Cyfr.Platform.Settings`);
    6. the sessions and device certificates of an address the CYFR no
       longer has, retired against the addresses it has
       (`Sanctum.Session.retire_elsewhere/1`);
    7. a declared restore, run (`declare_restore/1`);
    8. the storage reserve's latch, set for the filesystems of its
       database and of its storage root (`Cyfr.StorageReserve`): a
       depleted filesystem does not refuse the opening;
    9. the opening declared open (`Arca.ControlPlane.declare_open/1`):
       from here, and not before, `Arca.ControlPlane.owner/1` answers the
       activation, so no claimant acts for an opening whose checks have not
       all passed; a lease lost meanwhile answers `:lost` and refuses the
       opening before its gate starts;
    10. its gate (`Cyfr.Instances.Gate`), started open, and `:opened`
       published on `Cyfr.Bus.instances/0`, where the work that recovers at
       each opening hears it. Recovery so follows admission, as the boot's
       did: a request in between meets an ended activation's turn or
       occurrence and takes it over or waits, by the paths that exist.

  A refusal at any step stops what the opening started, in reverse order,
  and is the opening's answer. The suite's own boot leaves out the steps
  its seams turn off, as today's boot did: the lease without a claimant,
  the database checks, the declared restore and the reserve.

  ## The end

  A piece's exit ends the opening: the lease lost, the file's supervisor
  gone. The opening's supervisor then stops every piece in reverse order,
  `:closed` is published, and the owner exits, so its supervisor
  (`Cyfr.Instances.Supervisor`) starts a new opening with a new activation.
  Nothing serves the ended activation again. At the server's stop the
  owner stops the pieces in reverse order too. Either way the gate, the
  last piece, stops first, so admission ends before anything else of the
  opening stops, whatever the lease's countdown says; and the lease is
  released while the file's pools are still open.
  """

  use GenServer

  require Logger
  require Prima.TestSeam

  alias Cyfr.Instances.{Description, Gate, Lease}
  alias Cyfr.Instances.Registry, as: Openings
  alias Prima.Instance

  # The longest an owner's stop waits for its opening's pieces: the
  # lease's release and the file's pools draining.
  @stop_ms 30_000

  @doc false
  def child_spec(%Description{id: id} = description) do
    %{
      id: {__MODULE__, id},
      start: {__MODULE__, :start_link, [description]},
      # An opening that ended is opened again; one stopped on purpose is not.
      restart: :transient,
      shutdown: @stop_ms + 1_000
    }
  end

  @doc """
  Open `description`'s CYFR, registered under its id so a second caller
  joins it, with its footprint (`footprint/1`) beside the name; or
  `{:error, {:shared, field}}`, starting nothing, when an open CYFR's
  footprint shares one of its places or its browser host
  (`Cyfr.Instances.open/1`).
  """
  @spec start_link(Description.t()) :: GenServer.on_start()
  def start_link(%Description{id: id} = description) do
    footprint = footprint(description)

    # This runs in `Cyfr.Instances.Supervisor`'s own process, for a first
    # start and a restart alike, and that process starts one owner at a
    # time: no other owner registers between this check and this owner's
    # registration, which comes before its opening runs.
    with :ok <- exclusive(id, footprint) do
      GenServer.start_link(__MODULE__, description, name: Openings.via({:owner, id}, footprint))
    end
  end

  @typedoc """
  A place a CYFR writes, in its filesystem or its S3 bucket, as its path's
  segments: `{:local, ["/", "srv", "cyfr"]}`, `{{:s3, bucket}, ["cyfrs",
  "x"]}`, and `{{:s3, bucket}, []}` for the whole bucket.
  """
  @type place :: {:local | {:s3, String.t()}, [String.t()]}

  @doc """
  What of `description` no other CYFR may share: the places it writes, its
  database and its storage (the root, or the bucket and prefix), and its
  browser address's routing host. No secret is in it, since it is kept in
  the registry's table; a description names no secret's path, its keyring
  being the parsed ring.
  """
  @spec footprint(Description.t()) :: %{
          places: [{:database | :storage, place()}],
          host: String.t() | nil
        }
  def footprint(%Description{database: database, storage: storage} = description) do
    %{
      places: [database: place({:local, database}), storage: place(storage)],
      host: Description.browser_host(description)
    }
  end

  defp place({:local, path}), do: {:local, Path.split(Path.expand(path))}

  # The prefix as the S3 adapter puts it before every key, without its
  # outer slashes and then a slash: none, or slashes alone, is the whole
  # bucket.
  defp place({:s3, options}) do
    case String.trim(options[:prefix] || "", "/") do
      "" -> {{:s3, options[:bucket]}, []}
      prefix -> {{:s3, options[:bucket]}, String.split(prefix, "/")}
    end
  end

  # Exclusive by its places and its browser host against every CYFR this
  # BEAM holds a live owner for, read from the registry's table: an owner
  # that has just ended holds nothing. An owner of the same id is this
  # opening's own, whose name this start then finds taken.
  defp exclusive(id, mine) do
    Openings.live(:owner)
    |> Enum.reject(fn {other, _owner, _footprint} -> other == id end)
    |> Enum.find_value(:ok, fn {_other, _owner, theirs} ->
      case shared(mine, theirs) do
        nil -> nil
        field -> {:error, {:shared, field}}
      end
    end)
  end

  # The field of the description being opened, the one its person can
  # change, that an open CYFR's footprint shares: the first of its places
  # that equals, holds or lies inside any of that CYFR's places, whichever
  # field that one is, then its browser host.
  defp shared(mine, theirs) do
    overlapping =
      for {field, place} <- mine.places,
          {_field, other} <- theirs.places,
          overlap?(place, other),
          do: field

    case overlapping do
      [field | _] -> field
      [] when mine.host != nil and mine.host == theirs.host -> :addresses
      [] -> nil
    end
  end

  # In one filesystem or one bucket, one place's segments begin with the
  # other's: `/` and a whole bucket hold every place in them, and `/a/b`
  # does not hold `/a/bc`.
  defp overlap?({space, a}, {space, b}), do: List.starts_with?(a, b) or List.starts_with?(b, a)
  defp overlap?(_a, _b), do: false

  @doc """
  The instance `owner`'s opening serves, once it has opened: a caller that
  joined while it opened waits here for the same answer.
  """
  @spec instance(pid()) :: {:ok, Instance.t()} | {:error, term()}
  def instance(owner) do
    GenServer.call(owner, :instance, :infinity)
  catch
    :exit, {reason, _call} -> {:error, refusal(reason)}
  end

  @impl true
  def init(%Description{} = description) do
    Process.flag(:trap_exit, true)
    instance = %Instance{id: description.id, activation: Instance.new_activation()}

    opening =
      Supervisor.start_link(pieces(instance, description),
        strategy: :one_for_all,
        max_restarts: 0
      )

    case opening do
      {:ok, opening} ->
        publish(:opened, instance)
        {:ok, %{instance: instance, opening: opening}}

      {:error, reason} ->
        :ok = Sanctum.close(instance)
        {:stop, refusal(reason)}
    end
  end

  @impl true
  def handle_call(:instance, _from, state), do: {:reply, {:ok, state.instance}, state}

  @impl true
  def handle_info({:EXIT, opening, reason}, %{opening: opening} = state) do
    Logger.error(
      "[Cyfr.Instances] the opening of #{state.instance.id} ended " <>
        "(#{Prima.LogFilter.inspect_reason(reason)}); it opens again under a new activation"
    )

    publish(:closed, state.instance)
    {:stop, {:ended, reason}, %{state | opening: nil}}
  end

  def handle_info({:EXIT, _other, _reason}, state), do: {:noreply, state}

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, %{instance: instance, opening: nil}), do: Sanctum.close(instance)

  def terminate(_reason, %{instance: instance, opening: opening}) do
    try do
      Supervisor.stop(opening, :shutdown, @stop_ms)
    catch
      :exit, _gone -> :ok
    end

    :ok = Sanctum.close(instance)
    publish(:closed, instance)
    :ok
  end

  # ── the pieces ──────────────────────────────────────────────────────

  defp pieces(instance, description) do
    List.flatten([
      Supervisor.child_spec(
        {Arca.Instance, {instance, Description.target(description)}},
        shutdown: :infinity
      ),
      if(Arca.ControlPlane.claimed?(), do: [{Lease, {instance, []}}], else: []),
      if(database_checks?(),
        do: [step(:keyring, fn -> keyring(instance, description) end)],
        else: []
      ),
      step(:values, fn -> values(instance, description) end),
      step(:settings, fn -> settings(instance) end),
      if(database_checks?(), do: [step(:addresses, fn -> addresses(instance) end)], else: []),
      if(boot_work?(),
        do: [step(:declared_restore, fn -> declare_restore(instance) end)],
        else: []
      ),
      if(boot_work?(), do: [reserve(instance)], else: []),
      step(:declared_open, fn -> declare_open(instance) end),
      # Last, so every teardown, the server's stop or any piece's exit,
      # stops it first: admission ends before anything else stops.
      Supervisor.child_spec({Gate, {instance, []}}, restart: :permanent)
    ])
  end

  # The storage reserve reads the filesystem of the opening's database
  # and of its local storage root (`Arca.StorageReserve.local_roots/1`);
  # an S3 store is outside it.
  defp reserve(instance) do
    # 5 s, though it traps no exit and stops at once, a reserve file's make
    # in flight included: the next monitor to take the maker's lock clears
    # the `.part` it leaves (`Cyfr.StorageReserve`).
    Supervisor.child_spec({Cyfr.StorageReserve, instance: instance}, shutdown: 5_000)
  end

  # Every check has passed: the opening acts from here, while it holds the
  # lease it took.
  defp declare_open(%Prima.Instance{} = instance) do
    case Arca.ControlPlane.declare_open(instance) do
      :ok -> :ok
      :lost -> {:error, "its file's lease was lost while it opened"}
    end
  end

  # A step of the opening: a check run as its piece starts, which keeps no
  # process (`:ignore`) or refuses with its reason.
  defp step(id, check) do
    %{id: id, start: {__MODULE__, :run_step, [id, check]}, restart: :temporary}
  end

  @doc false
  def run_step(id, check) do
    case check.() do
      :ok -> :ignore
      {:error, reason} -> {:error, {id, reason}}
    end
  rescue
    e -> {:error, {id, Prima.LogFilter.exception_message(e)}}
  end

  defp keyring(instance, %Description{keyring: %{ring: ring, accept: accept}}),
    do: Cyfr.KeyringFingerprint.verify!(instance, ring, accept)

  # The CYFR's own values, handed to Sanctum for this activation alone
  # (`Sanctum.open/2`) and taken back at every end of it (`terminate/2`,
  # `init/1`'s refusal): its addresses, its exposure and its keyring. A
  # value Sanctum refuses names its field, never the value. Then its setup
  # token, as its file's current one.
  defp values(instance, %Description{} = description) do
    with :ok <- Sanctum.open(instance, Description.values(description)) do
      case Sanctum.Newcomer.put_setup_token(instance, description.setup_token) do
        :ok -> :ok
        {:error, _unwritten} -> {:error, "its setup token could not be written to its file"}
      end
    end
  end

  defp settings(instance), do: Cyfr.Platform.Settings.check_store!(instance)

  defp addresses(instance) do
    case Sanctum.Session.retire_elsewhere(instance) do
      {:ok, _ended} ->
        :ok

      {:error, :unavailable} ->
        {:error,
         "the sessions of an address this CYFR no longer has could not be retired: " <>
           "the database did not answer"}
    end
  end

  @doc """
  The declared restore's step (`ARCHITECTURE.md` §6.9): when `cyfr restore`
  left the marker `restore_pending`, its transition
  (`Arca.SecurityTransitions.restore/1`) runs in one transaction under this
  opening's slot, and only its commit lets the opening go on. `:ok` once it
  committed or when there was no marker. A slot this opening should hold
  and does not, a postcondition that did not hold, a store that cannot
  answer or a raise answer `{:error, {:restore_refused, class}}`: the
  marker stays for the next opening, and nothing admits work over a
  half-restored file.
  """
  @spec declare_restore(Prima.Instance.t()) :: :ok | {:error, {:restore_refused, atom()}}
  def declare_restore(%Prima.Instance{} = instance) do
    with {:ok, slot} <- restore_slot(instance),
         {:ok, change} <- Arca.SecurityTransitions.restore(instance, slot: slot) do
      restored(instance, change)
    else
      {:error, reason} -> restore_refused(reason)
    end
  rescue
    e -> restore_refused({:exception, e})
  catch
    kind, _reason -> restore_refused({:exception, kind})
  end

  # The slot this opening holds (`Arca.ControlPlane.member_slot/1`): where
  # no claimant runs there is nothing to fence and the transition runs
  # under none; an opening that should hold a slot and does not runs
  # nothing.
  defp restore_slot(instance) do
    case Arca.ControlPlane.member_slot(instance) do
      {:ok, slot} -> {:ok, slot}
      {:error, :not_owner} -> {:error, :slot_not_held}
    end
  end

  defp restored(_instance, :none), do: :ok

  defp restored(instance, %{restore_id: restore_id} = change) do
    Logger.warning(
      "[Cyfr.Instances] declared restore #{restore_id} applied: " <>
        "#{length(change.revoked_session_hashes)} sessions retired, " <>
        "#{length(change.suspended_api_key_ids)} keys, " <>
        "#{length(change.suspended_webhook_ids)} webhooks and " <>
        "#{length(change.suspended_paired_client_ids)} devices and passkeys suspended, " <>
        "#{length(change.revoked_device_certificate_ids)} device certificates revoked, " <>
        "#{length(change.failed_execution_ids)} runs and " <>
        "#{length(change.uncertain_turn_ids)} turns ended uncertain"
    )

    # The restore suspended every install row and ended every open
    # invitation, so the link's roster is empty: what the link memoized or
    # holds open is ended, and only the machine's own entry reaches.
    :ok = Sanctum.Link.changed_all(instance)

    # From the committed answer: the recipients of every share it revoked,
    # in other athanors, read what they are offered again.
    Sanctum.Shares.announce_each(
      instance,
      nil,
      :revoked,
      change.revoked_share_ids
    )

    :ok
  end

  defp restore_refused({class, %{__exception__: true, __struct__: module}}) do
    Logger.error(
      "[Cyfr.Instances] declared restore refused: #{class} (#{inspect(module)}); " <>
        "this opening admits no work"
    )

    {:error, {:restore_refused, class}}
  end

  defp restore_refused({:exception, kind}) when is_atom(kind), do: restore_refused(:exception)

  defp restore_refused(reason) when is_atom(reason) do
    Logger.error(
      "[Cyfr.Instances] declared restore refused: #{reason}; this opening admits no work"
    )

    {:error, {:restore_refused, reason}}
  end

  defp restore_refused(_reason), do: restore_refused(:exception)

  # ── the answer ──────────────────────────────────────────────────────

  # The failed piece's own reason: a step's `{step, reason}`, the lease's
  # `:held_elsewhere`, the file's refusal as Arca gives it. A piece whose
  # name another opening's piece holds is named instead of passed on: its
  # `{:already_started, pid}`, as this owner's stop reason, reads at the
  # dynamic supervisor as this owner's own name being taken, and the
  # caller would ask that other process for an instance.
  defp refusal({:shutdown, {:failed_to_start_child, id, {:already_started, _pid}}}),
    do:
      {:already_running,
       "#{Prima.LogFilter.inspect_reason(id)} is already running for another CYFR"}

  defp refusal({:shutdown, {:failed_to_start_child, _id, reason}}), do: refusal(reason)
  defp refusal({:ended, reason}), do: {:ended, reason}
  defp refusal(reason), do: reason

  defp publish(kind, instance) do
    Cyfr.Bus.broadcast_host(Cyfr.Bus.instances(), Cyfr.Bus.InstanceEvent.new(kind, instance))
  end

  # The seams of the suite's own boot (`Prima.TestSeam.value/2`): a test
  # build that turns them off leaves out the database checks, which read
  # outside any test's sandbox, and the boot work, the declared restore
  # and the reserve here and the seed offer and the no-person notice in
  # `Cyfr.Application`; a release runs them whatever its configuration
  # says.
  defp database_checks?,
    do:
      Prima.TestSeam.value(true, fn ->
        Application.get_env(:cyfr, :database_checks_enabled, true)
      end)

  @doc false
  def boot_work?,
    do:
      Prima.TestSeam.value(true, fn ->
        Application.get_env(:cyfr, :provisioning_boot_enabled, true)
      end)
end
