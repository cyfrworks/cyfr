# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Provisioning do
  @moduledoc """
  Filling an athanor's Compendium: the seed bundle copied into its
  `entries/` and registered as rows, and the published entries the
  bundle depends on pulled from the registry. The seed tree is the
  shipped default: what a release ships later is offered, never pushed,
  save a shipped canvas the athanor never changed, which follows the
  release (`sync_seeds/1`); a reset copies it in again. The athanor's
  Aqua is seeded by Aqua itself, at its first read.

  The registry pull runs as the person whose sign-in caused it, or as the
  seed context; either carries no token (`Compendium.Pull`).

  ## Who asks, and who answers

  The athanor's claim, the readiness and failure writes on the row and
  the person's own athanor are the identity domain's
  (`Sanctum.Provisioning`), which this module calls down into. It never
  reads a tenancy row itself. A fill registers entries and mints no
  consent: what a run may reach is its manifest, and the host asks the
  person at each guarded call.

  Identity asks for a fill through the entry-facts port
  (`Sanctum.Consent.Entries.fill/4`, implemented by
  `Compendium.ConsentFacts`), and `request/4` here answers it. The
  answer is synchronous for the explicit `provision` verb — a person is
  holding the request open and gets the attempt's own answer — and
  backgrounded for the first-need hook, which no request path may wait
  on. A sign-in runs the fill's local half in its own request, then asks
  for the whole fill in the background. A background attempt runs under
  `Compendium.ProvisioningSupervisor`, the task supervisor that owns
  every fill and pull this module starts.

  ## The local half and the registry half

  A fill is a local half and then a registry half. The local half reads
  and writes only what this server holds: the athanor's roots and the
  seed bundle copied in and scanned into rows. The registry half pulls
  the bundle's published closure and marks the athanor ready.

  A sign-in runs the local half in its own request, before the person's
  session exists, so the athanor a person first reaches already holds the
  shipped entries, the shipped canvas among them, however slow or
  unreachable the registry is. That request waits on no registry. A local
  half that fails is recorded on the row like any failed fill, and the
  sign-in goes on.

  Every attempt ends in a state the athanor's claim and row can name. A
  step that fails, a pull cut at its deadline and an attempt that raises
  are recorded on the row as a failure (`Sanctum.Provisioning.record_failure/4`),
  which is what the explicit verb answers with and what a reader backs
  off from; a claim lost to a successor writes nothing and the athanor is
  the successor's. An attempt killed where it stands runs no code: its
  claim's keeper gives the athanor back, and the next request fills it.

  Required dependency pulls run under one deadline per attempt
  (`:provisioning_required_pull_budget_ms`); optional pulls under a
  shorter fixed one. A walk cut short stops where it is: what landed stays
  registered, the failure is recorded on the row, and the next attempt
  finds what is still missing by reading every installed entry's
  manifest. A pull runs beside the attempt rather than inside it, so it is
  started and stopped by the athanor's claim
  (`Sanctum.Provisioning.bounded_work/3`) and never outlives it.

  ## A close during a fill

  A background fill holds a ticket of its opening for its whole attempt,
  so an idle close of that opening answers busy while it runs. An
  operator's close ends it (`quiesce/1`): each of that opening's fill
  tasks is killed where it stands, its claim's keeper gives the athanor
  back once the attempt's pull has stopped, and the next opening's first
  need fills the athanor again.
  """

  use Prima.InstanceParticipant

  require Logger

  alias Compendium.{AutoIndexer, EntryPath, Pull}
  alias Sanctum.Context
  alias Sanctum.Provisioning, as: Athanor

  @typedoc "An athanor's row, as the plain map the tenancy facade answers."
  @type athanor :: %{required(:id) => String.t(), optional(atom()) => term()}

  # How long a boot's seed sync waits for an athanor another attempt holds.
  @sync_wait_ms 30_000
  @sync_poll_ms 250

  # The bundle's optional dependencies are pulled as a courtesy with a
  # budget of their own.
  @optional_pull_budget_ms 10_000

  # ---------------------------------------------------------------------------
  # The filler
  # ---------------------------------------------------------------------------

  @doc """
  The entry-facts port's fill (`Sanctum.Consent.Entries.fill/4`).
  `provision` is the explicit verb: the attempt runs here, in the asking
  process, and this answers with its outcome. `sign_in` runs the fill's
  local half here, then starts the whole fill as a hook does, and answers
  `:ok`. Every other entry kind is a hook: the attempt is started under
  `Compendium.ProvisioningSupervisor` and this answers `:ok` at once — a
  request path must never wait on a registry.
  """
  @spec request(Prima.Instance.t(), athanor(), Context.t() | nil, String.t()) ::
          :ok | {:ok, athanor()} | {:error, term()}
  def request(%Prima.Instance{} = instance, athanor, ctx, "provision"),
    do: provision(instance, athanor, ctx)

  def request(%Prima.Instance{} = instance, athanor, ctx, "sign_in"),
    do: sign_in(instance, athanor, ctx)

  def request(%Prima.Instance{} = instance, athanor, ctx, entry_kind) when is_binary(entry_kind),
    do: background(instance, fn -> attempt(instance, athanor, ctx, entry_kind) end)

  # A sign-in's fill. The local half runs in this request, under the
  # athanor's claim, which the hold gives back when the half ends, or its
  # keeper when this request dies mid-way; the whole fill then runs in the
  # background under a claim of its own, where the local half repeats over
  # what is already there. A local half that failed was recorded on the
  # row and starts nothing more, as a failed fill does, and so does a claim
  # whose keeper could not be started, given back with nothing run under it
  # (`Sanctum.Provisioning`'s "Giving the athanor back"). A member that does
  # not hold its slot starts nothing. A claim another attempt holds means
  # the athanor is being filled already and the sign-in goes on, even when
  # that attempt is a second sign-in answered at the same moment whose
  # local half has not yet landed.
  defp sign_in(instance, %{id: athanor_id} = athanor, ctx) do
    with true <- Arca.ControlPlane.held?(instance),
         :local_done <-
           Athanor.under_claim(
             instance,
             athanor_id,
             "sign_in",
             &fill(instance, &1, athanor, ctx, :local)
           ) do
      background(instance, fn -> attempt(instance, athanor, ctx, "sign_in") end)
    end

    :ok
  end

  # Run `fun` off the caller's process, while this opening of `instance`
  # holds its slot (`Arca.ControlPlane.held?/1`, a table read and a
  # monotonic comparison — no query, so it is safe on this path), under a
  # ticket of the opening that the task takes as it starts
  # (`Cyfr.Instances.Gate.held/2`). Elsewhere, or refused the ticket while
  # the CYFR closes, it does not run, and the next read on a holder asks
  # again. `not_started` runs when the work will not: what a caller took
  # for it beforehand is given back. The task names its opening in its
  # label before it asks for the ticket, so an operator's close finds
  # every task that may hold one (`quiesce/1`).
  defp background(instance, fun, not_started \\ fn -> :ok end) do
    if Arca.ControlPlane.held?(instance) do
      logger_metadata = Prima.LoggerContext.capture()

      task_fun = fn ->
        Process.set_label({__MODULE__, :fill, instance})
        Prima.LoggerContext.restore(logger_metadata)

        with {:error, _closing_or_closed} <- Cyfr.Instances.Gate.held(instance, fun),
             do: not_started.()
      end

      case start_background(task_fun) do
        {:ok, _pid} ->
          :ok

        {:error, reason} ->
          # A retry the supervisor could not start is only a deferral: the
          # next sign-in (or the person's athanor.provision) tries again.
          Logger.error("[Provisioning] background provisioning not started: #{inspect(reason)}")

          not_started.()
          :ok
      end
    else
      not_started.()
      :ok
    end
  end

  # A supervisor not yet started (a request during boot) or already gone
  # (one during shutdown) exits the caller instead of answering; either is
  # a fill that did not start.
  defp start_background(task_fun) do
    Task.Supervisor.start_child(Compendium.ProvisioningSupervisor, task_fun)
  catch
    :exit, reason -> {:error, {:supervisor_down, reason}}
  end

  @doc """
  At an operator's close of the opening `instance`
  (`Prima.InstanceParticipant`), kill each of its background fill tasks
  where it stands, and answer once every one has ended. Each ticket goes
  back by its holder's exit; the claim's keeper stops the attempt's pull
  and then gives the athanor back, which the close waits for as the
  keeper's outstanding work (`Sanctum.Outstanding`). A fill of another
  opening of the CYFR, or of another CYFR, runs on.
  """
  @impl Prima.InstanceParticipant
  def quiesce(%Prima.Instance{} = instance) do
    killed =
      for pid <- fill_tasks(),
          {__MODULE__, :fill, held} <- [:proc_lib.get_label(pid)],
          Prima.Instance.same?(held, instance) do
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)
        {pid, ref}
      end

    for {pid, ref} <- killed, do: receive(do: ({:DOWN, ^ref, :process, ^pid, _} -> :ok))
    :ok
  end

  defp fill_tasks do
    Task.Supervisor.children(Compendium.ProvisioningSupervisor)
  catch
    # A supervisor not yet started or already gone runs no fill.
    :exit, _reason -> []
  end

  @doc """
  Fill an athanor: register the bundle (the scan walking the seed overlay)
  → pull the dependency closure → mark provisioned.
  `acting_ctx` is the person's context focused on the athanor; `nil`
  provisions as the server. Returns
  the row either way; a failure is recorded on it and logged.

  Single-flighted per athanor: the fill is idempotent but the closure
  pull is not free, so two callers finding a fresh athanor at once would
  each walk it.
  """
  @spec provision(Prima.Instance.t(), athanor(), Context.t() | nil) ::
          {:ok, athanor()} | {:error, term()}
  def provision(%Prima.Instance{}, %{provisioned_at: %DateTime{}} = athanor, _ctx),
    do: {:ok, athanor}

  def provision(%Prima.Instance{} = instance, athanor, acting_ctx),
    do: attempt(instance, athanor, acting_ctx, "provision")

  defp attempt(instance, %{id: athanor_id} = athanor, acting_ctx, entry_kind) do
    Athanor.under_claim(
      instance,
      athanor_id,
      entry_kind,
      &fill(instance, &1, athanor, acting_ctx)
    )
  end

  # One attempt under a claim already taken — what every filling entry
  # point runs once it holds the athanor: the whole fill, or a sign-in's
  # local half (`:local`), which answers `:local_done` when it stood.
  @spec fill(Prima.Instance.t(), Athanor.claim(), athanor(), Context.t() | nil, :whole | :local) ::
          {:ok, athanor()} | :local_done | {:error, term()}
  defp fill(instance, claim, %{id: athanor_id} = athanor, acting_ctx, steps \\ :whole) do
    # Re-read under the claim: the attempt that just held it may have been
    # filling this very athanor.
    case Athanor.athanor(instance, athanor_id) do
      {:ok, %{provisioned_at: %DateTime{}} = filled} -> {:ok, filled}
      {:ok, fresh} -> run(steps, instance, claim, fresh, acting_ctx)
      _ -> run(steps, instance, claim, athanor, acting_ctx)
    end
  rescue
    e -> interrupted(instance, claim, athanor, {:raised, e.__struct__})
  catch
    :exit, _reason -> interrupted(instance, claim, athanor, :exited)
    :throw, _value -> interrupted(instance, claim, athanor, :thrown)
  end

  # An attempt that raised is a failure like any step's, recorded on the
  # row under the claim it still holds: left unrecorded, the next reader
  # would start the same attempt at once and it would raise again. What is
  # recorded names how it ended, never the exception's words, which may
  # carry a credential or a path.
  defp interrupted(instance, claim, athanor, how) do
    Logger.error("[Provisioning] #{athanor.id}: the attempt ended abnormally (#{inspect(how)})")
    Athanor.record_failure(instance, claim, athanor, :interrupted, how)
  end

  defp run(:whole, instance, claim, athanor, acting_ctx),
    do: do_fill(instance, claim, athanor, acting_ctx)

  defp run(:local, instance, claim, %{id: athanor_id} = athanor, _acting_ctx) do
    case local_half(instance, claim, athanor_id) do
      :ok -> :local_done
      failure -> failed(instance, claim, athanor, failure)
    end
  end

  defp do_fill(instance, claim, %{id: athanor_id} = athanor, acting_ctx) do
    ctx = acting_ctx || Athanor.seed_ctx(instance, athanor_id)

    with :ok <- local_half(instance, claim, athanor_id),
         {:ok, closure} <- pull_required_deps(ctx, claim),
         optional <- pull_optional_deps(ctx, claim),
         :ok <- Athanor.settle(instance, athanor_id, claim, "ready", nil) do
      Logger.info(
        "[Provisioning] #{athanor_id} provisioned " <>
          "(pulled #{length(closure.pulled)} required and #{optional} optional)"
      )

      Athanor.mark_filled(instance, athanor)
    else
      failure -> failed(instance, claim, athanor, failure)
    end
  end

  # The fill's local half: what it does from what this server holds, and
  # nothing that waits on a registry.
  defp local_half(instance, claim, athanor_id) do
    with :ok <- Arca.ensure_roots(Context.actor(Athanor.seed_ctx(instance, athanor_id))),
         {:ok, _scan} <- register_bundle(instance, athanor_id, claim) do
      :ok
    end
  end

  # Where an attempt stopped, recorded on the row under the claim it
  # holds; a claim a successor took records nothing.
  defp failed(_instance, _claim, %{id: athanor_id}, {:error, :claim_lost}),
    do: Athanor.lost(athanor_id)

  defp failed(instance, claim, athanor, {:error, {:closure, detail}}),
    do: Athanor.record_failure(instance, claim, athanor, :closure, detail)

  defp failed(instance, claim, athanor, {:error, reason}),
    do: Athanor.record_failure(instance, claim, athanor, :seed, reason)

  # ---------------------------------------------------------------------------
  # Installing one shipped version
  # ---------------------------------------------------------------------------

  @doc """
  Copy a shipped entry's version into the context's athanor — a newer
  version a release brought, or one the athanor lacks — and register it,
  as the first fill did for what shipped then.
  A `local` ref names what the server ships; a versionless ref takes the
  newest shipped version. Answers what `Compendium.Pull.pull_shipped/2`
  does: `{:error, :not_shipped}` for a version the seed does not carry.
  """
  @spec install_shipped(Context.t(), String.t()) ::
          {:ok, %{status: String.t(), entry_ref: String.t()}} | {:error, term()}
  def install_shipped(%Context{athanor_id: athanor_id, instance: instance} = ctx, reference)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(reference) do
    # The same claim every other filler takes: the copy writes into the
    # athanor's tree, and a background fill or a boot sync copying at the
    # same moment would interleave two writers over it. Tried once — a
    # person is holding this request open, and a refusal they can retry
    # beats queueing behind a fill. Released with no verdict on readiness.
    Athanor.under_claim(instance, athanor_id, "install_shipped", fn claim ->
      case Pull.pull_shipped(ctx, reference, claim: fence(claim)) do
        {:error, :claim_lost} -> Athanor.lost(athanor_id)
        other -> other
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # The boot's seed sync
  # ---------------------------------------------------------------------------

  @doc """
  Make every provisioned athanor whole against the seed media a release
  shipped — without changing what the athanor chose. A shipped version a
  row names but the tree no longer holds is copied back, and the bundle's
  published dependencies are re-pulled. A shipped canvas the athanor
  holds only older versions of and never changed follows the release
  (`Compendium.Canvas.follows/2`): its newest shipped version is pulled
  as Update pulls it, and the shell's trial moves the person onto it at
  the next showing. Every other newer shipped version is NOT copied in:
  it reads as available until a person pulls it. A version a release stops shipping
  is not taken away either: the athanor's copy stays registered, wherever
  its layout placed it, and is the athanor's own from then on, which its
  person deletes plainly.

  Runs for `instance` at boot (`Cyfr.SeedOffer`); a failure logs and
  moves on — a sync must never take the server down or block another
  athanor's.
  """
  @spec sync_seeds(Prima.Instance.t()) :: :ok
  def sync_seeds(%Prima.Instance{} = instance) do
    for athanor <- Athanor.filled_athanors(instance) do
      # The same claim every fill takes, so a boot healing an athanor and an
      # install or a retry cannot walk one athanor at once. Not `provision/3`:
      # this runs on athanors that are already filled, which is exactly what
      # that function short-circuits. The sync has no one to answer to, so
      # it waits out an attempt in progress — within a bound, since one
      # held athanor must not keep the boot from the next.
      case Athanor.await_claim(
             instance,
             athanor.id,
             "seed_sync",
             @sync_wait_ms,
             @sync_poll_ms,
             &sync_seed(instance, athanor, &1)
           ) do
        {:error, reason} ->
          Logger.warning("[Provisioning] #{athanor.id}: seed sync skipped — #{inspect(reason)}")

        _ ->
          :ok
      end
    end

    :ok
  end

  defp sync_seed(instance, athanor, claim) do
    ctx = Athanor.seed_ctx(instance, athanor.id)

    case Arca.ensure_roots(Context.actor(ctx)) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[Provisioning] #{athanor.id}: roots — #{inspect(reason)}")
    end

    heal_shipped(ctx, athanor.id, claim)
    follow_canvases(ctx, athanor.id, claim)

    case AutoIndexer.scan(ctx: ctx) do
      {:ok, %{registered: registered}} when registered > 0 ->
        Logger.info("[Provisioning] #{athanor.id}: registered #{registered} bundle version(s)")

      {:ok, %{errors: errors}} when errors > 0 ->
        Logger.warning("[Provisioning] #{athanor.id}: bundle sync hit #{errors} error(s)")

      {:ok, _scan} ->
        :ok

      {:error, reason} ->
        Logger.warning("[Provisioning] #{athanor.id}: bundle sync skipped — #{inspect(reason)}")
    end

    # Deps retry every boot, not only when the scan registered something
    # — a transient registry outage at the previous sync must not leave
    # the closure missing until the next release. Both pulls are cheap
    # no-ops when nothing is missing.
    case pull_required_deps(ctx, claim) do
      {:ok, _closure} ->
        :ok

      {:error, {:closure, detail}} ->
        Logger.warning(
          "[Provisioning] #{athanor.id}: dep pull after sync failed: #{inspect(detail)}"
        )
    end

    _ = pull_optional_deps(ctx, claim)

    :ok
  end

  # What the athanor already chose, restored: a shipped version its rows
  # name but its tree lacks. A newer shipped version with no row is left
  # available.
  # Each copy is the sync's, published only under its claim and slot, and
  # an install: a unit the athanor holds anything of by the time the copy
  # lands — a damaged copy included — is left as it stands.
  defp heal_shipped(ctx, athanor_id, claim) do
    actor = Context.actor(ctx)

    with {:ok, statuses} <- Arca.Overlay.unit_statuses(actor, EntryPath.root()),
         {:ok, rows} <- Arca.EntryStorage.list_entries(actor, limit: :none) do
      registered =
        MapSet.new(rows, fn row ->
          EntryPath.version_dir(
            row.kind,
            EntryPath.normalize_publisher(row.publisher),
            row.name,
            row.version
          )
        end)

      for {unit, :available} <- statuses, MapSet.member?(registered, unit) do
        case Arca.Overlay.pull_shipped(actor, unit, claim: fence(claim), if_absent: true) do
          :ok ->
            Logger.info("[Provisioning] #{athanor_id}: restored shipped #{Enum.join(unit, "/")}")

          {:error, reason} ->
            Logger.warning(
              "[Provisioning] #{athanor_id}: shipped #{Enum.join(unit, "/")} not restored: " <>
                inspect(reason)
            )
        end
      end
    else
      {:error, reason} ->
        Logger.warning("[Provisioning] #{athanor_id}: heal skipped — #{inspect(reason)}")
    end

    :ok
  end

  # The shipped canvases this athanor holds older and never changed, each
  # pulled under the sync's claim as Update pulls it. The canvas's versions
  # are asked again as the copy commits (`Compendium.Canvas.unchanged/3`),
  # so a version written or a restore made since the decision keeps the
  # copy out. A copy already there is `:exists`, so a second start pulls nothing
  # twice; a copy cut off holds nothing, and the next start makes it.
  defp follow_canvases(ctx, athanor_id, claim) do
    with {:ok, rows} <-
           Arca.EntryStorage.list_entries(Context.actor(ctx), kind: "t", limit: :none),
         {:ok, %{follow: follow, unread: unread}} <- Compendium.Canvas.follows(ctx, rows) do
      for {%{name: name}, reason} <- unread do
        Logger.warning(
          "[Provisioning] #{athanor_id}: canvas #{name} not followed, its versions unread: " <>
            inspect(reason)
        )
      end

      for {offer, revision} <- follow, do: follow_canvas(ctx, athanor_id, claim, offer, revision)
    else
      {:error, reason} ->
        Logger.warning("[Provisioning] #{athanor_id}: canvases not followed — #{inspect(reason)}")
    end

    :ok
  end

  defp follow_canvas(ctx, athanor_id, claim, %{ref: ref, name: name, version: version}, revision) do
    case Pull.pull_shipped(ctx, ref,
           claim: fence(claim),
           verify: fn -> Compendium.Canvas.unchanged(ctx, name, revision) end
         ) do
      {:ok, _pulled} ->
        Logger.info(
          "[Provisioning] #{athanor_id}: canvas #{name} follows the release to #{version}"
        )

      {:error, :exists} ->
        :ok

      {:error, :changed} ->
        Logger.info("[Provisioning] #{athanor_id}: canvas #{name} changed meanwhile; kept")

      {:error, reason} ->
        Logger.warning(
          "[Provisioning] #{athanor_id}: canvas #{name} not followed — #{inspect(reason)}"
        )
    end
  end

  # ---------------------------------------------------------------------------
  # The bundle and its closure
  # ---------------------------------------------------------------------------

  # The bundle copied in and registered as rows: every shipped version
  # directory the athanor does not hold is copied from the seed
  # (`Arca.Overlay.materialize_shipped/3`) under the attempt's claim and
  # slot, then the scan walks the athanor's `entries/` and mints a row
  # per version directory. An install without its bundle cannot provision
  # anyone; say so rather than minting an empty athanor.
  defp register_bundle(instance, athanor_id, claim) do
    ctx = Athanor.seed_ctx(instance, athanor_id)
    actor = Context.actor(ctx)

    with :ok <- bundle_present(actor),
         {:ok, _copied} <-
           Arca.Overlay.materialize_shipped(actor, EntryPath.root(), claim: fence(claim)) do
      # An entry that fails registration is logged by the scan and
      # skipped. A discovery outage
      # is the scan's own typed error and fails the provisioning step
      # loudly.
      AutoIndexer.scan(ctx: ctx)
    end
  end

  defp bundle_present(actor) do
    case Arca.list_recursive(actor, Arca.Storage.seed_prefix(EntryPath.root())) do
      {:ok, [_ | _]} -> :ok
      {:ok, []} -> {:error, :bundle_missing}
      {:error, reason} -> {:error, {:bundle_unreadable, reason}}
    end
  end

  # The attempt's fence as every write it makes for the athanor names it:
  # the claim's owner and fence, and the member slot the claim was taken
  # under — never a slot read again since.
  defp fence(claim), do: %{owner: claim.owner, fence: claim.fence, slot: claim.slot}

  # The bundle's required dependencies — everything a local entry
  # declares it cannot run without — pulled under the attempt's deadline.
  # A pull that fails, times out or exits is a provisioning failure at the
  # closure step, retried by the next attempt.
  defp pull_required_deps(ctx, claim) do
    budget_ms = Application.fetch_env!(:cyfr, :provisioning_required_pull_budget_ms)

    with {:ok, required} <- missing_bundle_deps(ctx, :required) do
      case bounded_pull(ctx, required, budget_ms, claim) do
        {:ok, %{failed: []} = closure} -> {:ok, closure}
        {:ok, %{failed: failed}} -> {:error, {:closure, failed}}
        :timeout -> {:error, {:closure, {:timeout, budget_ms}}}
        {:exit, reason} -> {:error, {:closure, {:exit, reason}}}
      end
    end
  end

  # The bundle's optional dependencies are pulled from the registry as a
  # courtesy with a budget: a registry that is slow or unreachable leaves
  # the athanor provisioned on what the bundle ships, its activations
  # covering what is there. An optional dependency that fails to pull is
  # never a provisioning failure.
  defp pull_optional_deps(ctx, claim) do
    optional =
      with {:ok, all} <- missing_bundle_deps(ctx, :all),
           {:ok, required} <- missing_bundle_deps(ctx, :required) do
        all -- required
      else
        _unreadable -> []
      end

    case bounded_pull(ctx, optional, @optional_pull_budget_ms, claim) do
      {:ok, %{pulled: pulled, failed: []}} ->
        length(pulled)

      {:ok, %{pulled: pulled, failed: failed}} ->
        Logger.warning(
          "[Provisioning] #{length(failed)} optional dependencies not pulled " <>
            "(#{inspect(Enum.map(failed, &elem(&1, 0)))}); the athanor provisions without them"
        )

        length(pulled)

      :timeout ->
        Logger.warning(
          "[Provisioning] optional dependencies not pulled within " <>
            "#{@optional_pull_budget_ms} ms; the athanor provisions without them"
        )

        0

      {:exit, reason} ->
        Logger.warning(
          "[Provisioning] optional dependency pull exited (#{Prima.LogFilter.inspect_reason(reason)}); " <>
            "the athanor provisions without them"
        )

        0
    end
  end

  # Pull `refs` and their closure with `budget_ms` as the deadline for the
  # whole walk, in a task of the provisioning supervisor's. Past the
  # deadline the task is killed where it is — under the claim, so the
  # attempt has stopped before the claim settles. The
  # entries it registered before the cut stay, and `missing_bundle_deps/2`
  # lists what is installed, so the next attempt finds what is still
  # missing below them. A task that exits is reported, never the caller's
  # crash: a seed sync at boot must not take the server down.
  #
  # The task is the athanor's claim's (`Sanctum.Provisioning.bounded_work/3`),
  # not this process's: unlinked so its crash stays its own, it would
  # otherwise outlive an attempt killed where it stands and go on writing
  # into an athanor a successor already holds. The claim's keeper starts it
  # and stops it before the claim goes back. Each unit it pulls commits
  # under the attempt's claim and the slot that claim was taken under, so
  # a pull that outlives the attempt's hold on either publishes nothing.
  defp bounded_pull(_ctx, [], _budget_ms, _claim),
    do: {:ok, %{pulled: [], failed: [], present: []}}

  defp bounded_pull(ctx, refs, budget_ms, claim) do
    Athanor.bounded_work(Compendium.ProvisioningSupervisor, budget_ms, fn ->
      Pull.ensure_published_deps(ctx, refs, claim: fence(claim))
    end)
  end

  # Every static dependency the athanor's entries declare that is not
  # present; `include: :required` names those the bundle cannot run
  # without, `:all` adds the optional ones, and `:optional` names the
  # optional ones alone, each as an entry declares it.
  #
  # Every entry, not only the seeded ones: `Compendium.Pull` walks a
  # closure by recursion and treats an already-present ref as done, so a
  # pull cut short between an entry and its own dependency would leave
  # that dependency undiscoverable — the entry is present, and nothing
  # would re-read its manifest. Listing what is installed, whoever
  # published it, is what makes an interrupted closure heal on the next
  # attempt.
  # An entry whose dependencies do not read, or a listing the store
  # cannot answer, leaves the closure unknown: `{:error, {:closure, ...}}`,
  # never "nothing missing".
  defp missing_bundle_deps(ctx, include) do
    case Arca.EntryStorage.list_entries(Context.actor(ctx), limit: :none) do
      {:ok, rows} ->
        rows
        |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
          case Pull.missing_deps(ctx, row, include: include) do
            {:ok, refs} -> {:cont, {:ok, acc ++ refs}}
            {:error, reason} -> {:halt, {:error, {:closure, {:unreadable, reason}}}}
          end
        end)
        |> then(fn
          {:ok, refs} -> {:ok, Enum.uniq(refs)}
          error -> error
        end)

      {:error, reason} ->
        {:error, {:closure, {:unreadable, reason}}}
    end
  end
end
